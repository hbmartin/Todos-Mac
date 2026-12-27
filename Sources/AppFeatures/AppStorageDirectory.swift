import Foundation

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

    // Every new writer also locks the directory so a writer starting at
    // quota still excludes later launches after disk space becomes available.
    public func claimVolume() throws -> [FileHandle]? {
        try claimVolume(
            openFile: { open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) },
            lock: { flock($0, LOCK_EX | LOCK_NB) })
    }

    func claimVolume(openFile: (String) -> Int32, lock: (Int32) -> Int32) throws -> [FileHandle]? {
        var locks = [FileHandle]()
        func acquire(_ fd: Int32) throws -> Bool {
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if lock(fd) == 0 {
                locks.append(handle)
                return true
            }
            let failure = errno
            if failure == EWOULDBLOCK { return false }
            if [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL, ENOLCK].contains(failure) { return true }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        guard try acquire(open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) else {
            return nil
        }
        // Keep honoring the file lock used by earlier Riso releases.
        let fd = openFile(directory.appending(path: "instance.lock").path)
        if fd < 0 && (errno == ENOSPC || errno == EDQUOT) { return locks }
        guard try acquire(fd) else { return nil }
        return locks
    }

    private static let marker = Data("Migrated to Riso Todos\n".utf8)

    private func importFiles(into destination: URL, repairing: Bool) throws {
        let files = FileManager.default
        var folder: ObjCBool = false
        if files.fileExists(atPath: legacy.path, isDirectory: &folder), !folder.boolValue {
            guard try Data(contentsOf: legacy) == Self.marker else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        let entries: [URL]
        do {
            entries = try files.contentsOfDirectory(at: legacy, includingPropertiesForKeys: [.isSymbolicLinkKey])
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        // Earlier builds could skip every linked file and create a new
        // document. Never attach the old shadow or devices to that document.
        let currentID = destination.appending(path: "document-id")
        let oldID = legacy.appending(path: "document-id")
        if repairing, files.fileExists(atPath: currentID.path) {
            guard files.fileExists(atPath: oldID.path),
                try Data(contentsOf: currentID) == Data(contentsOf: oldID) else { return }
        }
        let dataFiles: Set<String> = ["checkpoint", "document-id", "shadow.json", "devices.json",
            "certificate.der", "menu-drafts.json"]
        for entry in entries where entry.lastPathComponent != "instance.lock" {
            let target = destination.appending(path: entry.lastPathComponent)
            let linked = try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
            if repairing && (!linked || files.fileExists(atPath: target.path)) { continue }
            let source = entry.resolvingSymlinksInPath()
            let required = dataFiles.contains(entry.lastPathComponent)
            if linked && !required && !files.fileExists(atPath: source.path) { continue }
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
        let files = FileManager.default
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
        try importFiles(into: staging, repairing: false)
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        let defaults = UserDefaults.standard
        let oldKey = "retiredMenuDrafts." + legacy.appending(path: "menu-drafts.json").standardizedFileURL.path
        let newKey = "retiredMenuDrafts." + directory.appending(path: "menu-drafts.json").standardizedFileURL.path
        defaults.set(defaults.data(forKey: oldKey), forKey: newKey)
        try files.moveItem(at: staging, to: directory)
    }

    // Run with both locks held. A regular file at the old path prevents
    // previous builds from opening stale pairings or starting a fresh repo.
    public func retireLegacy(legacyRunning: () -> Bool) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: legacy.path, isDirectory: &isDirectory) else {
            try Self.marker.write(to: legacy, options: .withoutOverwriting)
            return
        }
        guard isDirectory.boolValue else {
            guard try Data(contentsOf: legacy) == Self.marker else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try importFiles(into: directory, repairing: true)
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
        let archive = directory.appending(path: "Legacy-\(UUID().uuidString)")
        try Self.marker.write(to: archive, options: .withoutOverwriting)
        if renamex_np(archive.path, legacy.path, UInt32(RENAME_SWAP)) != 0 {
            let failure = errno
            try files.removeItem(at: archive)
            guard [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(failure) else {
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            try files.moveItem(at: legacy, to: archive)
            try Self.marker.write(to: legacy, options: .withoutOverwriting)
        }
        guard !legacyRunning() else { throw MigrationError.anotherCopyRunning }
    }
}
