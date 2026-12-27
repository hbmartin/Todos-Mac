import Foundation

public struct AppStorageDirectory {
    public let directory: URL
    private let legacy: URL

    public init(root: URL = .applicationSupportDirectory) {
        directory = root.appending(path: "com.hbmartin.RisoTodos", directoryHint: .isDirectory)
        legacy = root.appending(path: "com.hbmartin.TodosSync", directoryHint: .isDirectory)
    }

    // Darwin supplies a local, private directory per user, independent of
    // network home mounts and of TMPDIR overrides set by individual launchers.
    public static func claimInstance() throws -> FileHandle? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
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

    // Coordinate Macs sharing one home when the volume implements flock.
    // Only unsupported locking can fall back to the per-user local lock.
    public func claimVolume() throws -> FileHandle? {
        let path = directory.appending(path: "instance.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return handle }
        let failure = errno
        if failure == EWOULDBLOCK { return nil }
        if [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(failure) { return handle }
        throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
    }

    // Publish only a complete copy. Older binaries keep their own checkpoint
    // even if the app cannot finish saving edits during a conflicting launch.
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
        let entries: [URL]
        do {
            entries = try files.contentsOfDirectory(at: legacy, includingPropertiesForKeys: [.isRegularFileKey])
        } catch CocoaError.fileReadNoSuchFile {
            entries = []
        }
        for entry in entries where entry.lastPathComponent != "instance.lock" {
            guard try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try files.copyItem(at: entry, to: staging.appending(path: entry.lastPathComponent))
        }
        guard !legacyRunning() else { throw CocoaError(.fileWriteFileExists) }
        let defaults = UserDefaults.standard
        let oldKey = "retiredMenuDrafts." + legacy.appending(path: "menu-drafts.json").standardizedFileURL.path
        let newKey = "retiredMenuDrafts." + directory.appending(path: "menu-drafts.json").standardizedFileURL.path
        defaults.set(defaults.data(forKey: oldKey), forKey: newKey)
        try files.moveItem(at: staging, to: directory)
    }
}
