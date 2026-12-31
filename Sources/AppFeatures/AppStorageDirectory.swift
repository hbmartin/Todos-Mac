import Foundation
import LANSync
import RemindersBridge
import Security

public struct AppStorageDirectory: Sendable {
    public enum MigrationError: Error { case anotherCopyRunning }
    public let directory: URL
    private let legacy: URL

    public init(root: URL = .applicationSupportDirectory) {
        directory = root.appending(path: "me.haroldmartin.RisoTodos", directoryHint: .isDirectory)
        legacy = root.appending(path: "me.haroldmartin.TodosSync", directoryHint: .isDirectory)
    }

    // Use Darwin's persistent per-user local directory, outside temp cleanup.
    public static func claimInstance() throws -> FileHandle? {
        try claimLocalLock(_CS_DARWIN_USER_DIR)
    }

    // Versions that already use the Riso folder check only this local lock.
    public static func claimCompatibilityLock() throws -> FileHandle? {
        try claimLocalLock(_CS_DARWIN_USER_TEMP_DIR)
    }

    private static func claimLocalLock(_ location: Int32) throws -> FileHandle? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(location, &path, path.count)
        guard length > 0, length <= path.count else { throw CocoaError(.fileNoSuchFile) }
        let root = FileManager.default.string(withFileSystemRepresentation: path, length: length - 1)
        let lock = URL(filePath: root).appending(path: "me.haroldmartin.RisoTodos.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // Only local volumes can rely on a directory lock at quota. NFS can
    // report success without enforcing it and SMB can reject it outright.
    public func claimVolume() throws -> [FileHandle]? {
        try claimVolume(
            openFile: { open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) },
            lock: { flock($0, LOCK_EX | LOCK_NB) },
            local: directory.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true)
    }

    func claimVolume(openFile: (String) -> Int32, lock: (Int32) -> Int32, local: Bool = true) throws -> [FileHandle]? {
        var locks = [FileHandle]()
        func acquire(_ fd: Int32, directoryLock: Bool = false) throws -> Bool {
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if lock(fd) == 0 {
                locks.append(handle)
                return true
            }
            let failure = errno
            if failure == EWOULDBLOCK { return false }
            if directoryLock && (failure == EISDIR || failure == ENOLCK) { return true }
            if (directoryLock || local) && [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(failure) { return true }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        guard try acquire(open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
            directoryLock: true) else {
            return nil
        }
        // Keep honoring the file lock used by earlier Riso releases.
        let fd = openFile(directory.appending(path: "instance.lock").path)
        if fd < 0 && (errno == ENOSPC || errno == EDQUOT) && local && !locks.isEmpty { return locks }
        guard try acquire(fd) else { return nil }
        return locks
    }

    // Compared with the file earlier versions left on disk. Keep this text when
    // the app is renamed, or migrated Macs can't start.
    private static let marker = Data("Migrated to Riso Todos\n".utf8)

    private var pending: URL { directory.appending(path: ".upgrade-pending") }
    private var repairPending: URL { directory.appending(path: ".repair-pending") }
    private var deferredPairings: URL { directory.appending(path: ".upgrade-pairings") }
    private var ready: URL { directory.appending(path: ".upgrade-ready") }
    private var files: FileManager { .default }

    private func legacyEntries() throws -> [URL]? {
        do {
            let attributes = try files.attributesOfItem(atPath: legacy.path)
            if attributes[.type] as? FileAttributeType == .typeRegular {
                guard try Data(contentsOf: legacy) == Self.marker else { throw CocoaError(.fileWriteFileExists) }
                return nil
            }
            return try files.contentsOfDirectory(at: legacy.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isSymbolicLinkKey])
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func documentID(in folder: URL) throws -> String? {
        guard try files.contentsOfDirectory(atPath: folder.resolvingSymlinksInPath().path).contains("document-id") else { return nil }
        return try String(contentsOf: folder.appending(path: "document-id"), encoding: .utf8)
    }

    private func isDataFile(_ name: String, id: String?) -> Bool {
        let fixed: Set<String> = ["checkpoint", "document-id", "shadow.json", "devices.json",
            "certificate.der", "menu-drafts.json"]
        return fixed.contains(name) || id.map { name == $0 || name.hasPrefix($0 + ".") } == true
    }

    private enum CopyMode { case initial, refresh, repair }
    private static let optionalFiles: Set<String> = ["certificate.der", "menu-drafts.json", "devices.json"]

    private func copyFiles(_ entries: [URL], into destination: URL, id: String?, mode: CopyMode) throws {
        for entry in entries {
            let name = entry.lastPathComponent
            guard name != "instance.lock", name != ".repair-pending", !name.hasPrefix(".upgrade-") else { continue }
            let target = destination.appending(path: name)
            if mode == .repair && files.fileExists(atPath: target.path) { continue }
            let folder = entry.deletingLastPathComponent()
            let fromLegacy = folder.path != directory.path
            if fromLegacy && name == "devices.json" && offlineCertificate(in: folder) { continue }
            let required = isDataFile(name, id: id)
            if mode == .refresh && !required { continue }
            let linked = try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
            if mode == .repair && !linked && name != "document-id" { continue }
            let source = entry.resolvingSymlinksInPath()
            if linked && !files.fileExists(atPath: source.path) {
                guard required && !Self.optionalFiles.contains(name) else { continue }
                throw CocoaError(.fileReadNoSuchFile)
            }
            guard try files.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular else {
                if required { throw CocoaError(.fileReadUnknown) }
                continue
            }
            let temporary = destination.appending(path: ".import-\(UUID().uuidString)")
            defer { try? files.removeItem(at: temporary) }
            try files.copyItem(at: source, to: temporary)
            if name == "certificate.der", validCertificate(temporary) == nil { continue }
            // Preserve a corrupt first store so LAN reports the repair error.
            if fromLegacy, name == "devices.json", mode != .initial,
                !PairingStore.isValid(try Data(contentsOf: temporary)) { continue }
            try files.moveItem(at: temporary, to: target)
        }
    }

    // Publish only a complete copy. Interrupted upgrades retry before sync.
    public func prepare(legacyRunning: () -> Bool) throws {
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        if files.fileExists(atPath: directory.path) {
            guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try files.setAttributes(permissions, ofItemAtPath: directory.path)
            return
        }
        let staging = directory.deletingLastPathComponent().appending(path: ".riso-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: permissions)
        defer { try? files.removeItem(at: staging) }
        if let entries = try legacyEntries(), !entries.isEmpty {
            try copyFiles(entries, into: staging, id: documentID(in: legacy), mode: .initial)
            try Data().write(to: staging.appending(path: ".upgrade-pending"))
        }
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        let defaults = UserDefaults.standard
        let oldKey = "retiredMenuDrafts." + legacy.appending(path: "menu-drafts.json").standardizedFileURL.path
        let newKey = "retiredMenuDrafts." + directory.appending(path: "menu-drafts.json").standardizedFileURL.path
        defaults.set(defaults.data(forKey: oldKey), forKey: newKey)
        try files.moveItem(at: staging, to: directory)
    }

    private func retireDevices(in directory: URL) throws {
        let devices = directory.appending(path: "devices.json")
        if files.fileExists(atPath: devices.path) {
            try files.moveItem(at: devices, to: directory.appending(path: "Unverified-\(UUID().uuidString).json"))
        }
    }

    private func snapshotMatches(_ entries: [URL], id: String?) throws -> Bool {
        let current = try files.contentsOfDirectory(atPath: directory.path).filter { isDataFile($0, id: id) }
        let sources = entries.filter { isDataFile($0.lastPathComponent, id: id) }
        guard Set(current) == Set(sources.map(\.lastPathComponent)) else { return false }
        return sources.allSatisfy { entry in
            let source = entry.resolvingSymlinksInPath()
            let target = directory.appending(path: entry.lastPathComponent)
            return files.contentsEqual(atPath: source.path, andPath: target.path)
        }
    }

    private func restoreCheckpoint(_ checkpoint: URL, id: String, temporary: URL) throws -> URL {
        let previousID = try? documentID(in: legacy)
        let source = legacy.appending(path: "checkpoint")
        let sameDocument = previousID == id || previousID == nil
        guard let data = try CheckpointHistory.restoredCheckpoint(in: directory, id: id,
            legacy: sameDocument ? source : nil) else { return checkpoint }

        // Publish the checkpoint last. A crash or quota failure before
        // the shadow is durable must retry recovery on the next launch.
        try data.write(to: temporary)
        // Stage the strict descendant with the original mappings. Publishing
        // the older repository first would discard newer shadow heads.
        if sameDocument && CheckpointHistory.compare(temporary, source) == .sourceAhead {
            return temporary
        }
        let local = directory.appending(path: "shadow.json")
        let useLegacy = sameDocument && !files.fileExists(atPath: local.path)
        let mapping = useLegacy ? legacy.appending(path: "shadow.json") : local
        try Shadow.recover(from: mapping, checkpoint: temporary, into: local)
        try files.moveItem(at: temporary, to: checkpoint)
        return checkpoint
    }

    private func stageUpgrade(_ entries: [URL], fresh: Bool) throws {
        // A bare archive name from an older build is ambiguous for task
        // freshness, but its copied credentials still need verification.
        let copied = files.fileExists(atPath: pending.path)
        var currentID = try documentID(in: directory)
        var checkpoint = directory.appending(path: "checkpoint")
        let temporary = directory.appending(path: ".checkpoint-\(UUID().uuidString)")
        defer { try? files.removeItem(at: temporary) }
        if !files.fileExists(atPath: checkpoint.path), let currentID {
            checkpoint = try restoreCheckpoint(checkpoint, id: currentID, temporary: temporary)
        }
        let hasLocal = files.fileExists(atPath: checkpoint.path)
        let sourceCheckpoint = legacy.appending(path: "checkpoint")
        let hasSource = files.fileExists(atPath: sourceCheckpoint.path)
        var oldID: String?
        var sourceEntries = entries
        let history = hasLocal && hasSource ? CheckpointHistory.compare(checkpoint, sourceCheckpoint) : .unrelated
        let sourceAhead = history == .sourceAhead
        do {
            oldID = try documentID(in: legacy)
        } catch CocoaError.fileReadNoSuchFile where hasLocal {
            oldID = nil
        }
        if hasSource && oldID == nil && (!hasLocal || history != .unrelated) {
            // Select the matching repository before refresh filters its files.
            let recovered = try CheckpointHistory.repositoryID(in: legacy)
            if let recovered, !hasLocal || recovered == currentID {
                oldID = recovered
                sourceEntries.removeAll { $0.lastPathComponent == "document-id" }
            }
        }
        let inferredIdentity = oldID == nil && history != .unrelated
        if inferredIdentity {
            if currentID == nil {
                try recoverLocalDocument()
                currentID = try documentID(in: directory)
            }
            oldID = currentID
            // Shared edits establish ancestry, not the identity phones use.
            sourceEntries.removeAll { ["document-id", "devices.json", "certificate.der"].contains($0.lastPathComponent) }
            sourceEntries.append(directory.appending(path: "document-id"))
        }

        if let currentID, currentID != oldID {
            // Revocations apply to tokens even when documents differ.
            try reconcileDevices(entries, policy: copied ? .pause : .explicitRevocationsOnly)
            return
        }
        let hasSyncState = ["devices.json", "shadow.json"].contains {
            files.fileExists(atPath: directory.appending(path: $0).path)
        }
        let replacePlaceholder = !hasSyncState && currentID == nil && oldID != nil && history == .unrelated &&
            CheckpointHistory.isEmpty(checkpoint) == true && CheckpointHistory.isEmpty(sourceCheckpoint) == false
        if hasLocal && currentID == nil && history == .unrelated && !replacePlaceholder {
            try recoverLocalDocument()
            return
        }
        if hasLocal && !hasSource {
            try reconcileDevices(entries, copied: copied)
            return
        }
        if !hasLocal && oldID != nil && !hasSource {
            throw CocoaError(.fileReadNoSuchFile)
        }

        for name in ["certificate.der", "menu-drafts.json"] {
            if fresh && name == "menu-drafts.json" && !entries.contains(where: { $0.lastPathComponent == name }) {
                continue
            }
            let local = directory.appending(path: name)
            if !files.fileExists(atPath: legacy.appending(path: name).path) && files.fileExists(atPath: local.path) {
                sourceEntries.removeAll { $0.lastPathComponent == name }
                sourceEntries.append(local)
            }
        }
        // An unpublished copy can be refreshed, but never assemble a new
        // checkpoint with range files or a shadow from a different snapshot.
        let incomplete = sourceEntries.contains { entry in
            let name = entry.lastPathComponent
            return !Self.optionalFiles.contains(name) && isDataFile(name, id: oldID) &&
                !files.fileExists(atPath: entry.path)
        }
        if (fresh || replacePlaceholder || sourceAhead || (!hasLocal && hasSource)) && !incomplete {
            if try snapshotMatches(sourceEntries, id: oldID) {
                try ensureRepository(in: directory)
                return
            }
            let staging = directory.appending(path: ".upgrade-\(UUID().uuidString)")
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            if inferredIdentity {
                try reconcileDevices(entries, copied: copied || sourceAhead)
                for name in ["devices.json", "certificate.der"] {
                    let local = directory.appending(path: name)
                    sourceEntries.removeAll { $0.lastPathComponent == name }
                    if files.fileExists(atPath: local.path) { sourceEntries.append(local) }
                }
            } else if replacePlaceholder {
                // The placeholder's certificate cannot authenticate legacy phones.
                if validCertificate(legacy.appending(path: "certificate.der")) == nil {
                    sourceEntries.removeAll { Self.pairingFiles.contains($0.lastPathComponent) }
                }
            } else {
                try preservePairings(in: staging, entries: &sourceEntries, fresh: fresh, verify: copied || sourceAhead)
            }
            // A strict descendant shares the local document's history. A
            // missing legacy shadow must not turn linked lists into new ones.
            let shadow = directory.appending(path: "shadow.json")
            if sourceAhead || (!hasLocal && currentID != nil && CheckpointHistory.isEmpty(sourceCheckpoint) == false) {
                sourceEntries.removeAll { $0.lastPathComponent == shadow.lastPathComponent }
                try Shadow.stage(from: legacy.appending(path: "shadow.json"), fallback: shadow,
                    checkpoint: sourceCheckpoint, into: staging.appending(path: "shadow.json"))
            }
            let drafts = directory.appending(path: "menu-drafts.json")
            if !fresh && files.fileExists(atPath: drafts.path) {
                sourceEntries.removeAll { $0.lastPathComponent == drafts.lastPathComponent }
                sourceEntries.append(drafts)
            }
            try copyFiles(sourceEntries, into: staging, id: oldID, mode: .refresh)
            try ensureRepository(in: staging)
            try files.moveItem(at: staging, to: ready)
            return
        }
        if incomplete && (!hasLocal || checkpoint == temporary || replacePlaceholder) { throw CocoaError(.fileReadNoSuchFile) }
        if hasLocal && currentID == nil, let oldID {
            // An earlier Riso build may have edited the checkpoint before
            // losing the ID. Recover the identity without replacing its edits.
            try Data(oldID.utf8).write(to: directory.appending(path: "document-id"), options: .atomic)
        }
        if !incomplete && (!hasLocal || files.contentsEqual(atPath: checkpoint.path, andPath: sourceCheckpoint.path)) {
            let repair = sourceEntries.filter { entry in
                oldID == nil || !Self.pairingFiles.contains(entry.lastPathComponent)
            }
            try copyFiles(repair, into: directory, id: oldID, mode: .repair)
        }
        if !inferredIdentity && oldID != nil && history != .unrelated {
            try restorePairingFiles(from: legacy)
        }
        try reconcileDevices(entries, copied: copied || sourceAhead)
        try ensureRepository(in: directory)
    }

    private func ensureRepository(in folder: URL) throws {
        let checkpoint = folder.appending(path: "checkpoint")
        guard files.fileExists(atPath: checkpoint.path) else { return }
        guard let id = try documentID(in: folder) else {
            try CheckpointHistory.recoverLocalID(in: folder) {
                try retireDevices(in: folder)
            }
            return
        }
        try CheckpointHistory.seedRepositoryIfMissing(in: folder, id: id)
    }

    private func recoverLocalDocument() throws {
        try PairingStore.honorRevocations(in: directory, from: legacy, policy: .pause)
        // Restoring an old token cannot change the document ID on a phone.
        try CheckpointHistory.recoverLocalID(in: directory) { try retireDevices(in: directory) }
    }

    private static let pairingFiles = ["certificate.der", "devices.json"]

    private func validCertificate(_ file: URL) -> Data? {
        guard let bytes = try? Data(contentsOf: file),
            SecCertificateCreateWithData(nil, bytes as CFData) != nil else { return nil }
        return bytes
    }

    private func offlineCertificate(in folder: URL) -> Bool {
        let file = folder.appending(path: "certificate.der")
        return validCertificate(file) == nil && (files.fileExists(atPath: file.path) ||
            (try? files.destinationOfSymbolicLink(atPath: file.path)) != nil)
    }

    private func sameCertificate(as source: URL) -> Bool {
        let local = directory.appending(path: "certificate.der")
        let previous = source.appending(path: "certificate.der")
        guard let certificate = validCertificate(local) else { return false }
        return certificate == (try? Data(contentsOf: previous))
    }

    // Read and validate a single snapshot before publishing credentials.
    // A failed retry must leave newly paired phones and the marker intact.
    private func restorePairingFiles(from source: URL, deferred: Bool = false) throws {
        let certificate = source.appending(path: "certificate.der")
        let devices = source.appending(path: "devices.json")
        let localCertificate = directory.appending(path: "certificate.der")
        let localDevices = directory.appending(path: "devices.json")
        guard let data = validCertificate(certificate) else {
            if deferred { throw CocoaError(.fileReadCorruptFile) }
            return
        }
        let hasLocal = files.fileExists(atPath: localDevices.path)
        if deferred { _ = try PairingStore(directory: directory) }
        let bytes = try? Data(contentsOf: devices)
        if bytes.map(PairingStore.isValid) != true {
            if deferred { throw CocoaError(.fileReadCorruptFile) }
            if files.fileExists(atPath: devices.path) || (try? files.destinationOfSymbolicLink(atPath: devices.path)) != nil {
                return
            }
        }
        if validCertificate(localCertificate) == nil || (!hasLocal && bytes != nil) {
            try data.write(to: localCertificate, options: .atomic)
        }
        guard let bytes else { return }
        if !hasLocal {
            try bytes.write(to: localDevices, options: .atomic)
        } else if sameCertificate(as: source) {
            try PairingStore.honorRevocations(in: directory, from: source,
                policy: deferred ? .deferredImport : .importActive)
        } else if deferred {
            _ = try PairingStore(directory: source)
            try PairingStore.honorRevocations(in: directory, from: source, policy: .explicitRevocationsOnly)
        }
    }

    private struct PairingRetry: Codable {
        let archive: String
        let targets: [String: URL]
    }

    // The archive preserves the link text, including for upgrades from
    // earlier builds. Resolve external targets relative to the original
    // folder, and internal targets relative to the relocated archive.
    private func archivedFile(_ name: String, in archive: URL, beforeMove: Bool = false) -> URL {
        let root = beforeMove ? legacy.resolvingSymlinksInPath() : legacy
        let prefix = root.path + "/"
        var target = root.appending(path: name)
        // Resolve each hop even when the final volume is offline.
        for _ in 0..<40 {
            let internalPath = target.path.hasPrefix(prefix)
            let file = internalPath && !beforeMove
                ? archive.appending(path: String(target.path.dropFirst(prefix.count))) : target
            guard let link = try? files.destinationOfSymbolicLink(atPath: file.path) else {
                return internalPath ? archive.appending(path: String(target.path.dropFirst(prefix.count))) : target
            }
            let parent = URL(fileURLWithPath: target.deletingLastPathComponent().path, isDirectory: true)
            target = URL(fileURLWithPath: link, relativeTo: parent).standardizedFileURL
        }
        return archive.appending(path: name)
    }

    private func retryDeferredPairings() throws {
        guard files.fileExists(atPath: deferredPairings.path) else { return }
        let data = try Data(contentsOf: deferredPairings)
        let retry = try? JSONDecoder().decode(PairingRetry.self, from: data)
        let name = retry?.archive ?? String(decoding: data, as: UTF8.self)
        guard name.hasPrefix("Legacy-"), UUID(uuidString: String(name.dropFirst(7))) != nil else { return }
        let archive = directory.appending(path: name)
        func source(_ file: String) -> URL {
            retry?.targets[file] ?? archivedFile(file, in: archive)
        }
        let id: String?
        if files.fileExists(atPath: source("document-id").path) {
            id = try String(contentsOf: source("document-id"), encoding: .utf8)
        } else {
            id = try CheckpointHistory.repositoryID(in: archive)
        }
        guard let id, try documentID(in: directory) == id else { return }
        let staging = directory.appending(path: ".upgrade-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        for file in Self.pairingFiles {
            let bytes = try Data(contentsOf: source(file))
            try bytes.write(to: staging.appending(path: file))
        }
        try restorePairingFiles(from: staging, deferred: true)
        try files.removeItem(at: deferredPairings)
    }

    private func preservePairings(in staging: URL, entries: inout [URL], fresh: Bool, verify: Bool) throws {
        let devices = directory.appending(path: "devices.json")
        guard files.fileExists(atPath: devices.path) else {
            if offlineCertificate(in: legacy) {
                entries.removeAll { $0.lastPathComponent == "devices.json" }
            }
            return
        }
        let sourceExists = files.fileExists(atPath: legacy.appending(path: "devices.json").path)
        if fresh && sourceExists && validCertificate(legacy.appending(path: "certificate.der")) != nil,
            (try? PairingStore(directory: legacy)) != nil { return }

        // Retain the local TLS identity with its credentials. Apply legacy
        // revocations to the staged copy before it can reach the listener.
        let hasStore = entries.contains { $0.lastPathComponent == "devices.json" }
        for name in ["devices.json", "certificate.der"] {
            let file = directory.appending(path: name)
            guard files.fileExists(atPath: file.path) else { continue }
            if name == "certificate.der", validCertificate(file) == nil { continue }
            entries.removeAll { $0.lastPathComponent == name }
            try files.copyItem(at: file, to: staging.appending(path: name))
        }
        if verify || hasStore {
            let adoptsCertificate = validCertificate(directory.appending(path: "certificate.der")) == nil
                && validCertificate(legacy.appending(path: "certificate.der")) != nil
            let policy: PairingStore.MigrationPolicy = adoptsCertificate || sameCertificate(as: legacy)
                ? .importActive : .reconcile
            try PairingStore.honorRevocations(in: staging, from: legacy, policy: policy)
        }
    }

    private func reconcileDevices(
        _ entries: [URL], copied: Bool = false, policy: PairingStore.MigrationPolicy = .reconcile
    ) throws {
        guard copied || policy == .pause || entries.contains(where: { $0.lastPathComponent == "devices.json" }),
            files.fileExists(atPath: directory.appending(path: "devices.json").path) else { return }
        try PairingStore.honorRevocations(in: directory, from: legacy, policy: policy)
    }

    // The directory and instance.lock must keep their inodes throughout.
    // Once legacy is retired, finish an interrupted install before opening
    // the listener. Save the prior files before replacing any of them.
    private func installUpgrade() throws {
        if files.fileExists(atPath: ready.path) {
            let installing = ready.appending(path: ".installing")
            let contents = try files.contentsOfDirectory(atPath: ready.path)
            if !contents.isEmpty && !files.fileExists(atPath: installing.path) {
                try Data().write(to: ready.appending(path: ".backing-up"))
                let id = try documentID(in: ready)
                let backup = directory.appending(path: "Previous-\(UUID().uuidString)")
                try files.createDirectory(at: backup, withIntermediateDirectories: false)
                for name in try files.contentsOfDirectory(atPath: directory.path) where isDataFile(name, id: id) {
                    try files.moveItem(at: directory.appending(path: name), to: backup.appending(path: name))
                }
                try Data().write(to: installing)
            }
            for name in contents where name != ".installing" && name != ".backing-up" {
                try files.moveItem(at: ready.appending(path: name), to: directory.appending(path: name))
            }
            // Unpublish the directory atomically before removing either marker.
            let finished = directory.appending(path: ".upgrade-done-\(UUID().uuidString)")
            try files.moveItem(at: ready, to: finished)
            try? files.removeItem(at: finished)
        }
        if files.fileExists(atPath: pending.path) { try files.removeItem(at: pending) }
        if files.fileExists(atPath: repairPending.path) { try files.removeItem(at: repairPending) }
    }

    public func retireLegacy(legacyRunning: () -> Bool) throws {
        if files.fileExists(atPath: ready.appending(path: ".installing").path) ||
            files.fileExists(atPath: ready.appending(path: ".backing-up").path) {
            guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
            try installUpgrade()
        }
        var fresh = files.fileExists(atPath: pending.path)
        // Repairs can have newer local edits even when both document IDs match.
        let journal = fresh ? pending : repairPending
        // The fallback rename can finish before the marker is published.
        // Only the exact recorded archive proves the source was retired.
        let interrupted = files.fileExists(atPath: journal.path)
        if interrupted {
            let record = try String(contentsOf: journal, encoding: .utf8)
            // Older builds wrote a bare archive name for both modes.
            // Without proof of a first copy, prefer the live checkpoint.
            let firstCopy = record.hasPrefix("initial:")
            if !record.isEmpty && !firstCopy { fresh = false }
            let name = firstCopy ? String(record.dropFirst("initial:".count)) : record
            var folder: ObjCBool = false
            if name.hasPrefix("Legacy-"), UUID(uuidString: String(name.dropFirst(7))) != nil,
                files.fileExists(atPath: directory.appending(path: name).path, isDirectory: &folder),
                folder.boolValue {
                guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
                if files.fileExists(atPath: legacy.path, isDirectory: &folder), folder.boolValue {
                    try files.moveItem(at: legacy, to: directory.appending(path: "Legacy-\(UUID().uuidString)"))
                }
                if !files.fileExists(atPath: legacy.path) {
                    try Self.marker.write(to: legacy, options: .withoutOverwriting)
                }
                guard try Data(contentsOf: legacy) == Self.marker else { throw CocoaError(.fileWriteFileExists) }
                try installUpgrade()
                return
            }
        }
        guard let entries = try legacyEntries() else {
            if !files.fileExists(atPath: legacy.path) {
                if interrupted { try retireDevices(in: directory) }
                let stagedDevices = ready.appending(path: "devices.json")
                if files.fileExists(atPath: stagedDevices.path) { try files.removeItem(at: stagedDevices) }
                try Self.marker.write(to: legacy, options: .withoutOverwriting)
            }
            try installUpgrade()
            // Archived links are optional and may still be inaccessible.
            try? retryDeferredPairings()
            return
        }
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        if files.fileExists(atPath: ready.path) { try files.removeItem(at: ready) }
        try stageUpgrade(entries, fresh: fresh)
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        let archive = directory.appending(path: "Legacy-\(UUID().uuidString)")
        if entries.contains(where: {
            guard Self.pairingFiles.contains($0.lastPathComponent) else { return false }
            if $0.lastPathComponent == "certificate.der" {
                return validCertificate($0) == nil
            }
            return (try? PairingStore.isValid(Data(contentsOf: $0))) != true
        }) {
            var targets: [String: URL] = [:]
            for name in Self.pairingFiles + ["document-id"] {
                let target = archivedFile(name, in: archive, beforeMove: true)
                if !target.path.hasPrefix(archive.path + "/") { targets[name] = target }
            }
            let retry = PairingRetry(archive: archive.lastPathComponent, targets: targets)
            try JSONEncoder().encode(retry).write(to: deferredPairings, options: .atomic)
        }
        // Both swap and fallback move the link one level deeper. Convert
        // a relative link atomically while it still resolves at the old path.
        if let link = try? files.destinationOfSymbolicLink(atPath: legacy.path), !link.hasPrefix("/") {
            let absolute = legacy.resolvingSymlinksInPath()
            let replacement = directory.appending(path: ".upgrade-link-\(UUID().uuidString)")
            try files.createSymbolicLink(at: replacement, withDestinationURL: absolute)
            defer { try? files.removeItem(at: replacement) }
            guard rename(replacement.path, legacy.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try Self.marker.write(to: archive, options: .withoutOverwriting)
        if renamex_np(archive.path, legacy.path, UInt32(RENAME_SWAP)) != 0 {
            let failure = errno
            try files.removeItem(at: archive)
            guard [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(failure) else {
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            let record = (fresh ? "initial:" : "") + archive.lastPathComponent
            try Data(record.utf8).write(to: journal, options: .atomic)
            try files.moveItem(at: legacy, to: archive)
            try Self.marker.write(to: legacy, options: .withoutOverwriting)
        }
        try installUpgrade()
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
    }
}
