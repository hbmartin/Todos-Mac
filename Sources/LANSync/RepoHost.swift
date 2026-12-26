import Network
import Automerge
import AutomergeRepo
import Foundation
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

@AutomergeRepo final class Checkpoint {
    let url: URL
    private(set) var failure: String?

    init(directory: URL) {
        url = directory.appendingPathComponent("checkpoint")
    }

    func save(_ document: TodoDocument) throws {
        do {
            try document.raw.fork().save().write(to: url, options: .atomic)
            failure = nil
        } catch {
            failure = "Could not save edits. Check available disk space and permissions."
            throw error
        }
    }
}

@AutomergeRepo public final class RepoHost {
    private let repo: Repo
    private let listener: WebSocketListenerProvider?
    private var startupError: Error?
    private nonisolated let live: TodoDocument
    public nonisolated var document: TodoDocument.Reader { live.reader }
    public nonisolated let pairing: PairingStore
    private let storage: Checkpoint
    public var peers: Int { listener?.peeredConnections.count ?? 0 }
    public var port: UInt16? { listener?.port }
    public var failure: Error? { startupError ?? listener?.failure }

    private var identityWarning: String?
    public var warning: String? {
        if signingRequest != nil { return "Checking the Todos Sync signing key. Respond to the Keychain prompt if it appears." }
        let warnings = [identityWarning, listener?.warning].compactMap { $0 }
        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }
    public var storageFailure: String? { storage.failure }
    public var pairingStatus: (pin: String, seconds: Int)? {
        guard let current = listener?.window.current else { return nil }
        return (current.pin, Int(ContinuousClock.now.duration(to: current.deadline).components.seconds) + 1)
    }

    public var networkStatus: NetworkStatus {
        let current = pairingStatus
        return NetworkStatus(port: port, devices: pairing.devices(connected: listener?.connectedDevices ?? []),
            pin: current?.pin, seconds: current?.seconds ?? 0, message: failure?.localizedDescription ?? warning,
            storageFailure: storageFailure)
    }

    private var signingRequest: UUID?

    public func openPairing() async throws {
        guard signingRequest == nil else { return }
        if let failure { throw failure }
        guard let listener, listener.port != nil else { throw LANError.disconnected }
        listener.closePairing()
        if let check = listener.identity.signingCheck {
            let request = UUID()
            signingRequest = request
            defer { if signingRequest == request { signingRequest = nil } }
            try await check.run()
            try Task.checkCancellation()
            guard signingRequest == request else { return }
            guard listener.port != nil else { throw LANError.disconnected }
        }
        listener.window.open()
    }

    public func closePairing() {
        signingRequest = nil
        listener?.closePairing()
    }

    public convenience init(directory: URL, ephemeral: Bool = false, preferredPort: UInt16 = 47321) async throws {
        try await self.init(directory: directory, ephemeral: ephemeral, preferredPort: preferredPort,
            identityTag: Data("com.hbmartin.TodosSync.tls".utf8))
    }

    init(directory: URL, ephemeral: Bool, preferredPort: UInt16, identityTag: Data) async throws {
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
        guard let id = exists ? DocumentId(try String(contentsOf: file, encoding: .utf8)) : DocumentId() else {
            throw LANError.storage
        }
        do {
            pairing = try PairingStore(directory: directory)
        } catch {
            pairing = PairingStore()
            startupError = NSError(domain: "TodosSync.LAN", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "LAN unavailable. Repair the pairing store and restart Todos Sync.",
                NSUnderlyingErrorKey: error,
            ])
        }
        if startupError != nil {
            listener = nil
        } else {
            do {
                let identity = try TLSIdentityStore(directory: directory, ephemeral: ephemeral, tag: identityTag)
                if !ephemeral && identity.generatedIdentity && !pairing.devices.isEmpty {
                    identityWarning = "The Mac’s TLS identity changed. Revoke previous pairings and pair devices again."
                }
                listener = WebSocketListenerProvider(
                    document: id.id, pairing: pairing, identity: identity, storage: storage)
            } catch {
                listener = nil
                startupError = NSError(
                    domain: "TodosSync.LAN", code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "LAN unavailable. Check Keychain access and restart Todos Sync.", NSUnderlyingErrorKey: error])
            }
        }
        repo = Repo(sharePolicy: .agreeable, storage: Files(directory: directory, id: id.id),
            networks: [])
        if exists {
            let saved = try Document(Data(contentsOf: storage.url))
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
        listener?.attach(live, peerID: repo.peerId)
        listener?.issue = { [weak self] name in
            guard let self else { throw LANError.disconnected }
            return try self.issue(name: name)
        }
        do { try await listener?.connect(to: preferredPort) }
        catch { startupError = error }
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

    public func setBridgeHealthy(_ healthy: Bool) { listener?.setHealthy(healthy) }

    public func stop() async {
        signingRequest = nil
        await listener?.disconnect()
    }
}
