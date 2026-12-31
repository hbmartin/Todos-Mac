import Network
import Automerge
import AutomergeRepo
import Foundation
import KeychainInteraction
import TodoDocument
import TodoModel

@AutomergeRepo private final class Files: StorageProvider {
    nonisolated let id: String
    let directory: URL
    init(directory: URL, id: String) {
        self.directory = directory
        self.id = id
    }

    func load(id: DocumentId) throws -> Data? {
        let file = directory.appendingPathComponent(id.id)
        return FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
    }
    func save(id: DocumentId, data: Data) throws {
        try data.write(to: directory.appendingPathComponent(id.id), options: .atomic)
    }
    func remove(id: DocumentId) throws {
        try FileManager.default.removeItem(at: directory.appendingPathComponent(id.id))
    }
    private func range(_ id: DocumentId, _ prefix: String) -> URL {
        directory.appendingPathComponent(id.id + "." + prefix)
    }
    func addToRange(id: DocumentId, prefix: String, data: Data) throws {
        var chunks = try loadRange(id: id, prefix: prefix)
        chunks.append(data)
        try PropertyListEncoder().encode(chunks).write(to: range(id, prefix), options: .atomic)
    }
    func loadRange(id: DocumentId, prefix: String) throws -> [Data] {
        let file = range(id, prefix)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try PropertyListDecoder().decode([Data].self, from: Data(contentsOf: file))
    }
    func removeRange(id: DocumentId, prefix: String, data: [Data]) throws {
        let removed = Set(data)
        let chunks = try loadRange(id: id, prefix: prefix).filter { !removed.contains($0) }
        try PropertyListEncoder().encode(chunks).write(to: range(id, prefix), options: .atomic)
    }
}

public enum CheckpointHistory {
    case unrelated, related, sourceAhead

    public static func isEmpty(_ checkpoint: URL) -> Bool? {
        guard let document = try? Document(Data(contentsOf: checkpoint)),
            !document.keys(obj: .ROOT).isEmpty,
            let snapshot = try? TodoDocument(document).snapshot() else { return nil }
        return snapshot == DocumentSnapshot()
    }

    // Base58Check requires at least four decoded bytes even to read the
    // checksum. A document UUID plus its checksum has at least 20 digits.
    fileprivate static func parsedID(_ name: String) -> DocumentId? {
        guard (20...32).contains(name.utf8.count), name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        return DocumentId(name)
    }

    public static func seedRepositoryIfMissing(in directory: URL, id: String) throws {
        guard parsedID(id) != nil else { return }
        let base = directory.appending(path: id)
        let range = directory.appending(path: id + ".incrChanges")
        guard !FileManager.default.fileExists(atPath: base.path) else { return }
        let data = try Data(contentsOf: directory.appending(path: "checkpoint"))
        // Compaction may leave an empty chunk array. Only a self-contained
        // range with all checkpoint changes can stand in for the base.
        if FileManager.default.fileExists(atPath: range.path) {
            let bytes = try Data(contentsOf: range)
            let changes = try Document(data).getHistory()
            let chunks = try? PropertyListDecoder().decode([Data].self, from: bytes)
            if let chunks {
                let updates = chunks.reduce(into: Data()) { $0.append($1) }
                if let stored = try? Document(updates), Set(changes).isSubset(of: stored.getHistory()) { return }
                // Deltas may require the missing base to decode.
                if (try? Document(data + updates)) != nil {
                    try data.write(to: base, options: .atomic)
                    return
                }
            }
            let backup = directory.appending(path: "Unverified-\(UUID().uuidString).incrChanges")
            try FileManager.default.moveItem(at: range, to: backup)
        }
        try data.write(to: base, options: .atomic)
    }

    private static func repository(_ id: String, in directory: URL) throws -> Document {
        let base = directory.appending(path: id)
        let range = directory.appending(path: id + ".incrChanges")
        var data = Data()
        if FileManager.default.fileExists(atPath: base.path) { data = try Data(contentsOf: base) }
        if FileManager.default.fileExists(atPath: range.path) {
            let chunks = try PropertyListDecoder().decode([Data].self, from: Data(contentsOf: range))
            for chunk in chunks { data.append(chunk) }
        }
        return try Document(data)
    }

    public static func restoredCheckpoint(in directory: URL, id: String, legacy: URL?) throws -> Data? {
        guard parsedID(id) != nil, let stored = try? repository(id, in: directory),
            !stored.keys(obj: .ROOT).isEmpty,
            (try? TodoDocument(stored).snapshot()) != nil else { return nil }
        // Neither side wins a divergent history. Keep strict descendants
        // on the normal refresh path, which also restores their side files.
        if let legacy, let source = try? Document(Data(contentsOf: legacy)),
            (try? TodoDocument(source).snapshot()) != nil {
            let local = Set(stored.getHistory())
            let previous = Set(source.getHistory())
            if !local.isDisjoint(with: previous), !local.isSubset(of: previous), !previous.isSubset(of: local) {
                try stored.merge(other: source)
            }
        }
        _ = try TodoDocument(stored).snapshot()
        return stored.save()
    }

    public static func repositoryID(in directory: URL) throws -> String? {
        let document = try Document(Data(contentsOf: directory.appending(path: "checkpoint")))
        return try repositoryID(in: directory, matching: document)
    }

    private static func repositoryID(in directory: URL, matching document: Document) throws -> String? {
        let files = FileManager.default
        let suffix = ".incrChanges"
        let names = try files.contentsOfDirectory(atPath: directory.path).map { name in
            name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
        }
        let changes = Set(document.getHistory())
        let candidates = Set(names).filter { name in
            guard parsedID(name) != nil, let stored = try? repository(name, in: directory) else { return false }
            return !changes.isDisjoint(with: stored.getHistory())
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    // Publish the ID last so an interrupted write can retry.
    public static func recoverLocalID(in directory: URL, beforeReplacement: () throws -> Void) throws {
        let data = try Data(contentsOf: directory.appending(path: "checkpoint"))
        let document = try Document(data)
        guard !document.keys(obj: .ROOT).isEmpty else { throw LANError.storage }
        _ = try TodoDocument(document).snapshot()
        let id: String
        if let existing = try repositoryID(in: directory, matching: document) {
            id = existing
        } else {
            try beforeReplacement()
            id = DocumentId().id
            try data.write(to: directory.appending(path: id), options: .atomic)
        }
        try Data(id.utf8).write(to: directory.appending(path: "document-id"), options: .atomic)
    }

    public static func compare(_ first: URL, _ second: URL) -> Self {
        if FileManager.default.contentsEqual(atPath: first.path, andPath: second.path) { return .related }
        guard let local = try? Document(Data(contentsOf: first)),
            let source = try? Document(Data(contentsOf: second)),
            (try? TodoDocument(source).snapshot()) != nil else { return .unrelated }
        let localChanges = Set(local.getHistory())
        let sourceChanges = Set(source.getHistory())
        guard !localChanges.isDisjoint(with: sourceChanges) else { return .unrelated }
        return localChanges.isStrictSubset(of: sourceChanges) ? .sourceAhead : .related
    }
}

@AutomergeRepo final class Checkpoint {
    let url: URL
    private(set) var failure: String?
    // Kept after a later save succeeds, so brief failures can still be reported.
    private var pendingErrors = [Error]()
    private static let maxPendingErrors = 16

    init(directory: URL) {
        url = directory.appendingPathComponent("checkpoint")
    }

    func save(_ document: TodoDocument) throws {
        do {
            try document.raw.fork().save().write(to: url, options: .atomic)
            failure = nil
        } catch {
            failure = "Could not save edits. Check available disk space and permissions."
            if pendingErrors.count < Self.maxPendingErrors { pendingErrors.append(error) }
            throw error
        }
    }

    func drainErrors() -> [Error] {
        let errors = pendingErrors
        pendingErrors.removeAll()
        return errors
    }
}

// Security delivers callbacks on the registering run loop. Register once on
// the app's main thread, then handle the events on the repository actor.
enum KeychainEvent: Sendable {
    case lock, unlock, addition, deletion
    static let changed = Notification.Name("TodosSyncKeychainChanged")
    @MainActor static let registered = observeKeychainEvents { change in
        let event: KeychainEvent
        switch change {
        case .lockEvent: event = .lock
        case .unlockEvent: event = .unlock
        case .addEvent: event = .addition
        case .deleteEvent: event = .deletion
        default: return
        }
        NotificationCenter.default.post(name: changed, object: event)
    }
}

@AutomergeRepo public final class RepoHost {
    private let repo: Repo
    private var listener: WebSocketListenerProvider?
    private let configuration: ListenerConfiguration
    private var bridgeHealthy = false

    private struct ListenerConfiguration: Sendable {
        let document: String
        let directory: URL
        let ephemeral: Bool
        let tag: Data
        let port: UInt16

        var usesLoginKeychain: Bool {
            !ephemeral && Bundle.main.bundleIdentifier == "me.haroldmartin.TodosSync"
        }

        var certificateURL: URL { directory.appendingPathComponent("certificate.der") }
        var hasCertificate: Bool { FileManager.default.fileExists(atPath: certificateURL.path) }

        @concurrent func loadIdentity(allowCreation: Bool) async throws -> sending TLSIdentityStore {
            // Only the cancellable authorization child may wait for a prompt.
            if usesLoginKeychain && !SigningProbe.prepareListenerProcess() {
                throw SigningFailure.denied
            }
            if !ephemeral, hasCertificate {
                do {
                    return try TLSIdentityStore(directory: directory, ephemeral: false, tag: tag, allowCreation: false)
                } catch SigningFailure.missing {
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            return try TLSIdentityStore(directory: directory, ephemeral: ephemeral, tag: tag,
                allowCreation: allowCreation)
        }
    }
    private var startupError: Error? {
        didSet {
            if let startupError { recordFailure(startupError) }
        }
    }
    private var pendingFailures = [Error]()
    private static let maxPendingFailures = 16
    private var pendingAuthorization: TLSIdentityStore.SigningCheck?
    private var listenerRetry: SigningFailure?
    private var lastBoundPort: UInt16?
    private var listenerSetup: Task<Void, Never>?
    private var firstIdentityPending = false
    private var recoveryPending = false
    private var keychainMonitor: Task<Void, Never>?
    private var observerWarning: String?
    private var startupRetry: Task<Void, Never>?
    private var keychainIssue: SigningFailure?
    private var keychainLocked = false
    private let signingKeyUnlocked: @AutomergeRepo @Sendable (TLSIdentityStore) throws -> Bool
    private let verifyStartup: (@AutomergeRepo @Sendable (Data) async throws -> Void)?
    private var canRetryListener: Bool {
        pendingAuthorization != nil || listener != nil || startupError is SigningFailure || listenerSetup != nil
    }
    private nonisolated let live: TodoDocument
    public nonisolated var document: TodoDocument.Reader { live.reader }
    public nonisolated let pairing: PairingStore
    private let storage: Checkpoint
    public var peers: Int { listener?.peeredConnections.count ?? 0 }
    public var port: UInt16? { listener?.port }
    public var failure: Error? { startupError ?? listener?.failure }

    private static func isReportableFailure(_ error: Error) -> Bool {
        if case SigningFailure.denied = error { return false }
        if case SigningFailure.singleUse = error { return false }
        if case NWError.posix(let code) = error, code == .ENETDOWN || code == .ENETUNREACH { return false }
        return true
    }

    private func recordFailure(_ error: Error) {
        guard Self.isReportableFailure(error), pendingFailures.count < Self.maxPendingFailures else { return }
        pendingFailures.append(error)
    }

    private var identityWarning: String?
    public var warning: String? {
        let lockWarning = keychainLocked ? "Unlock the Riso Todos Sync signing keychain to resume LAN connections." : nil
        let review = pairing.hasPending ? "Review paused devices in Settings to restore or revoke access." : nil
        let warnings = [lockWarning, keychainIssue?.localizedDescription, observerWarning,
            identityWarning, listener?.warning, review].compactMap { $0 }
        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }
    public var storageFailure: String? { storage.failure }
    public func drainStorageErrors() -> [Error] { storage.drainErrors() }
    public func drainFailures() -> [Error] {
        let errors = pendingFailures
        pendingFailures.removeAll()
        return errors
    }
    public var pairingStatus: (pin: String, seconds: Int)? {
        guard let current = listener?.window.current else { return nil }
        return (current.pin, Int(ContinuousClock.now.duration(to: current.deadline).components.seconds) + 1)
    }

    private var signingRequest: Process?
    private var pairingAccess = NetworkStatus.PairingAccess.idle

    public var networkStatus: NetworkStatus {
        let current = pairingStatus
        return NetworkStatus(port: port, devices: pairing.devices(connected: listener?.connectedDevices ?? []),
            canRetryIdentity: canRetryListener, pairingAccess: pairingAccess,
            pin: current?.pin, seconds: current?.seconds ?? 0, message: pendingAuthorization == nil ? (failure?.localizedDescription ?? warning)
                : "Choose Pair Android device to authorize the Mac’s signing key and resume LAN sync.",
            storageFailure: storageFailure)
    }

    public func pollStatus() -> (status: NetworkStatus, lanErrors: [Error], storageErrors: [Error]) {
        (networkStatus, drainFailures(), drainStorageErrors())
    }

    public func openPairing(replaceIdentity: Bool = false) async throws {
        try await preparePairing(replaceIdentity: replaceIdentity) { process, check in
            guard let check else { return }
            try await SigningProbe.authorize.run(process, certificate: check.certificate)
            guard signingRequest === process else { return }
            try Task.checkCancellation()
            try await SigningProbe.unattended.run(Process(), certificate: check.certificate)
        }
    }

    func preparePairing(replaceIdentity: Bool = false,
        check: @AutomergeRepo (Process, TLSIdentityStore.SigningCheck?) async throws -> Void
    ) async throws {
        guard signingRequest == nil else { return }
        // Capture consent before waiting. A background load can discover a
        // missing key after the user has already clicked Pair.
        let confirmedReplacement: Bool
        if case .failed(_, canReplaceIdentity: true) = pairingAccess {
            confirmedReplacement = replaceIdentity
        } else {
            confirmedReplacement = false
        }
        listener?.closePairing()
        var request = Process()
        signingRequest = request
        pairingAccess = .checking
        defer {
            if signingRequest === request {
                signingRequest = nil
                resumeRecoveryIfNeeded()
            }
        }
        // A background load cannot replace a missing identity. Let it finish
        // before deciding what this explicit request needs to authorize.
        if let listenerSetup {
            await listenerSetup.value
            guard signingRequest === request else { return }
            try Task.checkCancellation()
            if !confirmedReplacement, startupError as? SigningFailure == .missing {
                pairingAccess = .failure(SigningFailure.missing)
                return
            }
        }
        if let pending = pendingAuthorization {
            do {
                try await check(request, pending)
                guard signingRequest === request else { return }
                try Task.checkCancellation()
            } catch SigningFailure.missing {
                // Recheck unattended before replacing a genuinely missing key.
                guard signingRequest === request else { return }
                pendingAuthorization = nil
                startupError = SigningFailure.missing
            } catch {
                if signingRequest === request { pairingAccess = .failed(error.localizedDescription) }
                return
            }
        } else if configuration.usesLoginKeychain && startupError is SigningFailure {
            do {
                try await SigningProbe.unlock.run(request, certificate: Data())
            } catch {
                if signingRequest === request { pairingAccess = .failed(error.localizedDescription) }
                return
            }
            guard signingRequest === request else { return }
        }
        let authorized = pendingAuthorization
        if canRetryListener && (listenerSetup != nil || listenerRetry != nil || failure != nil || port == nil) {
            await startListener(allowCreation: confirmedReplacement || canCreateFirstIdentity)
        }
        guard signingRequest === request else { return }
        if let failure = listenerRetry ?? failure {
            pairingAccess = .failure(failure)
            return
        }
        guard let listener, let port = listener.port else {
            pairingAccess = .failed(SigningFailure.listener.localizedDescription)
            return
        }
        do {
            if authorized == nil {
                request = Process()
                signingRequest = request
                try await check(request, listener.identity.signingCheck)
            } else if authorized?.certificate != listener.identity.signingCheck?.certificate {
                throw SigningFailure.missing
            }
            guard signingRequest === request else { return }
            if let check = listener.identity.signingCheck {
                try await check.verifyListener(port: port)
                guard try signingKeyUnlocked(listener.identity) else {
                    keychainLocked = true
                    throw SigningFailure.denied
                }
            }
        } catch {
            guard signingRequest === request else { return }
            if case SigningFailure.listener = error { listenerRetry = .listener }
            if case SigningFailure.missing = error { listenerRetry = .missing }
            pairingAccess = .failure(error)
            return
        }
        guard signingRequest === request else { return }
        pairingAccess = .idle
        try Task.checkCancellation()
        guard self.listener === listener, listener.port == port, failure == nil else {
            pairingAccess = .failed(failure?.localizedDescription ?? SigningFailure.listener.localizedDescription)
            return
        }
        keychainLocked = false
        keychainIssue = nil
        listener.window.open()
    }

    public func closePairing() {
        if let signingRequest, signingRequest.isRunning { signingRequest.terminate() }
        signingRequest = nil
        pairingAccess = .idle
        listener?.closePairing()
        resumeRecoveryIfNeeded()
    }

    public convenience init(directory: URL, ephemeral: Bool = false, preferredPort: UInt16 = 47321) async throws {
        try await self.init(directory: directory, ephemeral: ephemeral, preferredPort: preferredPort,
            identityTag: Data("me.haroldmartin.TodosSync.tls".utf8))
    }

    init(directory: URL, ephemeral: Bool, preferredPort: UInt16, identityTag: Data,
        registerObserver: (@MainActor @Sendable () -> Bool)? = nil,
        signingKeyUnlocked: @escaping @AutomergeRepo @Sendable (TLSIdentityStore) throws -> Bool = { try $0.isUnlocked() },
        verifyStartup: (@AutomergeRepo @Sendable (Data) async throws -> Void)? = nil
    ) async throws {
        self.signingKeyUnlocked = signingKeyUnlocked
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("document-id")
        storage = Checkpoint(directory: directory)
        let exists = FileManager.default.fileExists(atPath: file.path)
        // An empty replacement document could turn a storage failure into deletes.
        if !exists && ["shadow.json", "devices.json"].contains(where: {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }) {
            throw LANError.storage
        }
        guard let id = exists ? CheckpointHistory.parsedID(try String(contentsOf: file, encoding: .utf8)) : DocumentId() else {
            throw LANError.storage
        }
        do {
            pairing = try PairingStore(directory: directory)
        } catch {
            pairing = PairingStore()
            startupError = NSError(domain: "TodosSync.LAN", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "LAN unavailable. Repair the pairing store and restart Riso Todos Sync.",
                NSUnderlyingErrorKey: error,
            ])
        }
        configuration = ListenerConfiguration(document: id.id, directory: directory, ephemeral: ephemeral,
            tag: identityTag, port: preferredPort)
        if configuration.usesLoginKeychain {
            self.verifyStartup = { certificate in
                try await SigningProbe.unattended.run(Process(), certificate: certificate)
            }
        } else {
            self.verifyStartup = verifyStartup
        }
        repo = Repo(sharePolicy: .agreeable, storage: Files(directory: directory, id: id.id),
            networks: [])
        if exists {
            let saved = try Document(Data(contentsOf: storage.url))
            try CheckpointHistory.seedRepositoryIfMissing(in: directory, id: id.id)
            let handle = try await repo.find(id: id)
            try handle.doc.merge(other: saved)
            live = try TodoDocument(handle.doc)
        } else {
            // First launch may have stopped between checkpoint and ID writes.
            // Only the initial empty document can be safely assigned a new ID.
            let fresh: TodoDocument
            if FileManager.default.fileExists(atPath: storage.url.path) {
                let saved = try Document(Data(contentsOf: storage.url))
                guard !saved.keys(obj: .ROOT).isEmpty else { throw LANError.storage }
                fresh = try TodoDocument(saved)
                guard try fresh.snapshot() == DocumentSnapshot() else { throw LANError.storage }
            } else {
                fresh = try TodoDocument()
            }
            let handle = try await repo.import(handle: DocHandle(id: id, doc: fresh.raw))
            live = try TodoDocument(handle.doc)
            try checkpoint()
            try id.id.write(to: file, atomically: true, encoding: .utf8)
        }
        if let startupError {
            recordFailure(startupError)
        } else {
            firstIdentityPending = !pairing.hasCredentials && !configuration.hasCertificate
            if configuration.usesLoginKeychain || registerObserver != nil {
                let events = NotificationCenter.default.notifications(named: KeychainEvent.changed)
                    .compactMap { $0.object as? KeychainEvent }
                let registered = await MainActor.run { registerObserver?() ?? KeychainEvent.registered }
                if !registered {
                    observerWarning = "Couldn’t monitor Keychain changes. Restart Riso Todos Sync to retry."
                }
                keychainMonitor = Task { [weak self] in
                    for await event in events {
                        guard let self, !Task.isCancelled else { return }
                        await self.keychainChanged(event)
                    }
                }
            }
            await startListener(allowCreation: firstIdentityPending)
            if pendingAuthorization == nil, let error = startupError as? SigningFailure {
                pairingAccess = .failure(error)
            }
            // One delayed attempt also covers transient item-not-found results.
            if configuration.usesLoginKeychain, startupError is SigningFailure {
                startupRetry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    await self.requestRecovery()
                }
            }
        }
    }

    // A Keychain change can arrive before a matching item is queryable.
    private func confirmMissing(_ check: @AutomergeRepo () async throws -> Void) async throws {
        do { try await check() }
        catch SigningFailure.missing {
            try await Task.sleep(for: .milliseconds(200))
            try await check()
        }
    }

    func keychainChanged(_ event: KeychainEvent) async {
        guard let listener else {
            if event == .unlock || (event == .addition && configuration.hasCertificate) {
                await refreshKeychain(unlocked: true)
            }
            return
        }
        await refreshSigningKey(listener, checkPresence: event == .deletion || event == .unlock || keychainIssue != nil)
    }

    private func refreshSigningKey(_ listener: WebSocketListenerProvider, checkPresence: Bool) async {
        do {
            var unlocked = try signingKeyUnlocked(listener.identity)
            var issue: SigningFailure?
            if unlocked && checkPresence {
                do {
                    try await confirmMissing { try await listener.identity.signingCheck?.checkPresence() }
                } catch {
                    issue = error as? SigningFailure ?? .lookup
                }
                guard self.listener === listener else { return }
                // A lock during the lookup takes precedence over a missing item.
                unlocked = try signingKeyUnlocked(listener.identity)
            }
            keychainIssue = unlocked ? issue : nil
            await refreshKeychain(unlocked: unlocked)
        } catch {
            keychainLocked = false
            keychainIssue = .lookup
        }
    }

    func refreshKeychain(unlocked: Bool) async {
        keychainLocked = !unlocked
        guard unlocked else {
            listener?.closePairing()
            return
        }
        await requestRecovery()
    }

    private var canCreateFirstIdentity: Bool {
        firstIdentityPending && !pairing.hasCredentials && !configuration.hasCertificate
    }

    private func requestRecovery() async {
        guard listener == nil else { return }
        if signingRequest != nil || listenerSetup != nil {
            recoveryPending = true
            return
        }
        guard startupError is SigningFailure else { return }
        recoveryPending = false
        await startListener(allowCreation: canCreateFirstIdentity)
    }

    private func resumeRecoveryIfNeeded() {
        guard recoveryPending, signingRequest == nil, listenerSetup == nil else { return }
        Task {
            guard recoveryPending else { return }
            await requestRecovery()
        }
    }

    // Identity creation persists a certificate even if the pairing UI closes.
    // Finish installing it once and let any subsequent Pair join the same task.
    private func startListener(allowCreation: Bool) async {
        if let listenerSetup {
            await listenerSetup.value
            return
        }
        let setup = Task {
            defer {
                listenerSetup = nil
                resumeRecoveryIfNeeded()
            }
            await installListener(allowCreation: allowCreation)
        }
        listenerSetup = setup
        await setup.value
    }

    private func installListener(allowCreation: Bool) async {
        guard !Task.isCancelled else { return }
        defer {
            if signingRequest == nil, pendingAuthorization != nil,
                case .failed(_, canReplaceIdentity: true) = pairingAccess
            {
                pairingAccess = .idle
            }
        }
        // A denied ACL can be cached for the lifetime of the process that
        // loaded the key. Repeat the child probe on every startup retry.
        if listener == nil, let verifyStartup,
            let certificate = try? Data(contentsOf: configuration.certificateURL)
        {
            do {
                try await confirmMissing { try await verifyStartup(certificate) }
            } catch SigningFailure.missing {
                guard allowCreation else {
                    pendingAuthorization = nil
                    startupError = SigningFailure.missing
                    if signingRequest == nil { pairingAccess = .failure(SigningFailure.missing) }
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                if !(error is SigningFailure) { recordFailure(error) }
                pendingAuthorization = .init(certificate: certificate, tag: configuration.tag)
                startupError = SigningFailure.denied
                return
            }
            guard !Task.isCancelled else { return }
        }
        let identity: TLSIdentityStore
        do {
            identity = try await configuration.loadIdentity(allowCreation: allowCreation)
        } catch {
            guard !Task.isCancelled else { return }
            if !(error is SigningFailure) { recordFailure(error) }
            if listener == nil {
                startupError = error as? SigningFailure ?? SigningFailure.denied
                if case SigningFailure.missing = error {
                    pendingAuthorization = nil
                    if signingRequest == nil { pairingAccess = .failure(error) }
                    return
                }
                if configuration.usesLoginKeychain,
                    let saved = try? Data(contentsOf: configuration.certificateURL)
                {
                    pendingAuthorization = .init(certificate: saved, tag: configuration.tag)
                }
            } else {
                // Report the failed replacement to Pair without disabling the live host.
                listenerRetry = error as? SigningFailure ?? .denied
            }
            return
        }
        guard !Task.isCancelled else { return }
        if let port { lastBoundPort = port }
        await listener?.disconnect()
        guard !Task.isCancelled else { return }
        listenerRetry = nil
        firstIdentityPending = false
        recoveryPending = false
        if signingRequest == nil { pairingAccess = .idle }
        pendingAuthorization = nil
        startupError = nil
        if !configuration.ephemeral && identity.generatedIdentity && pairing.hasCredentials {
            identityWarning = "The Mac’s TLS identity changed. Revoke previous pairings and pair devices again."
        }
        let listener = WebSocketListenerProvider(
            document: configuration.document, pairing: pairing, identity: identity, storage: storage)
        self.listener = listener
        listener.onFailure = { [weak self] in self?.recordFailure($0) }
        if !configuration.ephemeral {
            await refreshSigningKey(listener, checkPresence: false)
        }
        listener.attach(live, peerID: repo.peerId)
        listener.setHealthy(bridgeHealthy)
        listener.issue = { [weak self] name in
            guard let self else { throw LANError.disconnected }
            return try self.issue(name: name)
        }
        do {
            try await listener.connect(to: lastBoundPort ?? configuration.port, preferredPort: configuration.port)
            if let port = listener.port { lastBoundPort = port }
        } catch {
            if !Task.isCancelled { startupError = error }
        }
    }

    @discardableResult public func edit(
        at heads: Data? = nil,
        editingDueFor dueID: String? = nil, _ change: @Sendable (inout DocumentSnapshot) throws -> Void
    ) throws -> Data {
        let branch = try live.fork(at: heads)
        try branch.edit(editingDueFor: dueID, change)
        try publish(branch)
        return branch.heads
    }

    public func publish(_ branch: TodoDocument, expecting heads: Data? = nil) throws {
        if let heads, !document.isCurrent(heads) { throw SchemaError.stale }
        // Preserve the bridge's original branch as its reconciliation base.
        let candidate = try live.fork()
        try candidate.merge(branch)
        _ = try candidate.snapshot()
        try storage.save(candidate)
        try live.merge(candidate)
        listener?.flush()
    }

    public func checkpoint() throws {
        try storage.save(live)
    }

    public func issue(name: String = "CLI") throws -> String {
        if let failure { throw failure }
        guard let listener, let port else { throw LANError.identity }
        let token = try pairing.issue(name: name)
        return
            "todos-sync://pair?fingerprint=\(listener.identity.fingerprint)&secret=\(token)&document=automerge:\(listener.document)&port=\(port)"
    }

    public func revoke(_ id: String) async throws {
        try pairing.update(id, nil)
        listener?.revoke(id)
    }

    public func setBridgeHealthy(_ healthy: Bool) {
        bridgeHealthy = healthy
        listener?.setHealthy(healthy)
    }

    public func stop() async {
        recoveryPending = false
        startupRetry?.cancel()
        keychainMonitor?.cancel()
        closePairing()
        // A synchronous Security call can outlive cancellation. Quit must not
        // wait for it, and installListener checks cancellation before binding.
        listenerSetup?.cancel()
        await listener?.disconnect()
    }
}
