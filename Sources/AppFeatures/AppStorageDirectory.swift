import Foundation
import LANSync

public struct AppStorageDirectory: Sendable {
    public enum MigrationError: Error { case anotherCopyRunning }
    public let directory: URL
    private let legacy: URL

    public init(root: URL = .applicationSupportDirectory) {
        directory = root.appending(path: "com.hbmartin.RisoTodos", directoryHint: .isDirectory)
        legacy = root.appending(path: "com.hbmartin.TodosSync", directoryHint: .isDirectory)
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
        let lock = URL(filePath: root).appending(path: "com.hbmartin.RisoTodos.lock")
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

    private static let marker = Data("Migrated to Riso Todos\n".utf8)

    private var pending: URL { directory.appending(path: ".upgrade-pending") }
    private var repairPending: URL { directory.appending(path: ".repair-pending") }
    private var ready: URL { directory.appending(path: ".upgrade-ready") }
    private var files: FileManager { .default }

    private func legacyEntries() throws -> [URL]? {
        do {
            let attributes = try files.attributesOfItem(atPath: legacy.path)
            if attributes[.type] as? FileAttributeType == .typeRegular {
                guard try Data(contentsOf: legacy) == Self.marker else { throw CocoaError(.fileWriteFileExists) }
                return nil
            }
            return try files.contentsOfDirectory(at: legacy, includingPropertiesForKeys: [.isSymbolicLinkKey])
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func documentID(in folder: URL) throws -> String? {
        guard try files.contentsOfDirectory(atPath: folder.path).contains("document-id") else { return nil }
        return try String(contentsOf: folder.appending(path: "document-id"), encoding: .utf8)
    }

    private func isDataFile(_ name: String, id: String?) -> Bool {
        let fixed: Set<String> = ["checkpoint", "document-id", "shadow.json", "devices.json",
            "certificate.der", "menu-drafts.json"]
        return fixed.contains(name) || id.map { name == $0 || name.hasPrefix($0 + ".") } == true
    }

    private enum CopyMode { case initial, refresh, repair }

    private func copyFiles(_ entries: [URL], into destination: URL, id: String?, mode: CopyMode) throws {
        for entry in entries {
            let name = entry.lastPathComponent
            guard name != "instance.lock", !name.hasPrefix(".upgrade-") else { continue }
            let target = destination.appending(path: name)
            if mode == .repair && files.fileExists(atPath: target.path) { continue }
            let required = isDataFile(name, id: id)
            if mode == .refresh && !required { continue }
            let linked = try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
            if mode == .repair && !linked && name != "document-id" { continue }
            var source = entry.resolvingSymlinksInPath()
            if linked && !files.fileExists(atPath: source.path) {
                guard required else { continue }
                // A previously copied file can outlive the link it came from.
                guard mode == .refresh else { throw CocoaError(.fileReadNoSuchFile) }
                if name == "devices.json" { continue }
                source = directory.appending(path: name)
            }
            guard try files.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular else {
                if required { throw CocoaError(.fileReadUnknown) }
                continue
            }
            let temporary = destination.appending(path: ".import-\(UUID().uuidString)")
            defer { try? files.removeItem(at: temporary) }
            try files.copyItem(at: source, to: temporary)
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

    private func retireDevices() throws {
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

    private func stageUpgrade(_ entries: [URL], fresh: Bool) throws {
        let currentID = try documentID(in: directory)
        let oldID: String?
        do {
            oldID = try documentID(in: legacy)
        } catch CocoaError.fileReadNoSuchFile where currentID != nil &&
            files.fileExists(atPath: directory.appending(path: "checkpoint").path) {
            // No reliable source identity. Keep the complete local document.
            try retireDevices()
            return
        }
        if let currentID, currentID != oldID {
            if fresh || oldID == nil { try retireDevices() }
            return
        }

        let checkpoint = directory.appending(path: "checkpoint")
        let missingID = currentID == nil && files.fileExists(atPath: checkpoint.path)
        if missingID && !entries.contains(where: { $0.lastPathComponent == "checkpoint" }) {
            try retireDevices()
            return
        }
        if fresh || (missingID && oldID != nil) {
            if try snapshotMatches(entries, id: oldID) { return }
            // Rebuild the entire unpublished snapshot. A later legacy edit
            // can change every file, including the document's range files.
            let staging = directory.appending(path: ".upgrade-\(UUID().uuidString)")
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            try copyFiles(entries, into: staging, id: oldID, mode: .refresh)
            if currentID != nil && files.fileExists(atPath: checkpoint.path)
                && !files.fileExists(atPath: staging.appending(path: "checkpoint").path) {
                throw CocoaError(.fileReadNoSuchFile)
            }
            try files.moveItem(at: staging, to: ready)
        } else {
            let hadDevices = files.fileExists(atPath: directory.appending(path: "devices.json").path)
            try copyFiles(entries, into: directory, id: oldID, mode: .repair)
            if hadDevices && files.fileExists(atPath: legacy.appending(path: "devices.json").path) {
                try PairingStore.honorRevocations(in: directory, from: legacy)
            } else if hadDevices {
                try retireDevices()
            }
        }
    }

    // The directory and instance.lock must keep their inodes throughout.
    // Once legacy is retired, finish an interrupted install before opening
    // the listener. Save the prior files before replacing any of them.
    private func installUpgrade() throws {
        if files.fileExists(atPath: ready.path) {
            let installing = ready.appending(path: ".installing")
            if !files.fileExists(atPath: installing.path) {
                let id = try documentID(in: ready)
                let backup = directory.appending(path: "Previous-\(UUID().uuidString)")
                try files.createDirectory(at: backup, withIntermediateDirectories: false)
                for name in try files.contentsOfDirectory(atPath: directory.path) where isDataFile(name, id: id) {
                    try files.moveItem(at: directory.appending(path: name), to: backup.appending(path: name))
                }
                try Data().write(to: installing)
            }
            for name in try files.contentsOfDirectory(atPath: ready.path) where name != ".installing" {
                try files.moveItem(at: ready.appending(path: name), to: directory.appending(path: name))
            }
            try files.removeItem(at: ready)
        }
        if files.fileExists(atPath: pending.path) { try files.removeItem(at: pending) }
        if files.fileExists(atPath: repairPending.path) { try files.removeItem(at: repairPending) }
    }

    public func retireLegacy(legacyRunning: () -> Bool) throws {
        let fresh = files.fileExists(atPath: pending.path)
        // Repairs can have newer local edits even when both document IDs match.
        let journal = fresh ? pending : repairPending
        // The fallback rename can finish before the marker is published.
        // Only the exact recorded archive proves the source was retired.
        let interrupted = files.fileExists(atPath: journal.path)
        if interrupted {
            let name = try String(contentsOf: journal, encoding: .utf8)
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
                if interrupted { try retireDevices() }
                let stagedDevices = ready.appending(path: "devices.json")
                if files.fileExists(atPath: stagedDevices.path) { try files.removeItem(at: stagedDevices) }
                try Self.marker.write(to: legacy, options: .withoutOverwriting)
            }
            try installUpgrade()
            return
        }
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        if files.fileExists(atPath: ready.path) { try files.removeItem(at: ready) }
        try stageUpgrade(entries, fresh: fresh)
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        let archive = directory.appending(path: "Legacy-\(UUID().uuidString)")
        try Self.marker.write(to: archive, options: .withoutOverwriting)
        if renamex_np(archive.path, legacy.path, UInt32(RENAME_SWAP)) != 0 {
            let failure = errno
            try files.removeItem(at: archive)
            guard [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(failure) else {
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            try Data(archive.lastPathComponent.utf8).write(to: journal, options: .atomic)
            try files.moveItem(at: legacy, to: archive)
            try Self.marker.write(to: legacy, options: .withoutOverwriting)
        }
        try installUpgrade()
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
    }
}
