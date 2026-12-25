import Automerge
import AutomergeRepo
import Foundation
import TodoDocument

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

@AutomergeRepo public final class RepoHost {
    private let repo: Repo
    private let listener: WebSocketListenerProvider
    public nonisolated let document: TodoDocument
    public nonisolated let pairing: PairingStore
    private nonisolated let checkpointURL: URL
    public var peers: Int { listener.peeredConnections.count }
    public var port: UInt16? { listener.port }
    public var failure: Error? { listener.failure }

    public init(directory: URL, ephemeral: Bool = false) async throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("document-id")
        checkpointURL = directory.appendingPathComponent("checkpoint")
        let exists = FileManager.default.fileExists(atPath: file.path)
        // An empty replacement document could turn a storage failure into deletes.
        if !exists && FileManager.default.fileExists(atPath: directory.appendingPathComponent("shadow.json").path)
        {
            throw LANError.storage
        }
        guard let id = exists ? DocumentId(try String(contentsOf: file, encoding: .utf8)) : DocumentId() else {
            throw LANError.storage
        }
        pairing = try PairingStore(directory: directory)
        let identity = try TLSIdentityStore(directory: directory, ephemeral: ephemeral)
        listener = WebSocketListenerProvider(document: id.id, pairing: pairing, identity: identity)
        repo = Repo(sharePolicy: .agreeable, storage: Files(directory: directory, id: id.id), networks: [listener])
        if exists {
            let saved = try Document(Data(contentsOf: checkpointURL))
            let handle = try await repo.find(id: id)
            try handle.doc.merge(other: saved)
            document = try TodoDocument(handle.doc)
        } else {
            let fresh = try TodoDocument()
            let handle = try await repo.import(handle: DocHandle(id: id, doc: fresh.raw))
            document = try TodoDocument(handle.doc)
            try checkpoint()
            try id.id.write(to: file, atomically: true, encoding: .utf8)
        }
        try await listener.connect(to: 0)
    }

    public nonisolated func checkpoint() throws {
        try document.raw.fork().save().write(to: checkpointURL, options: .atomic)
    }

    public func issue() throws -> String {
        let token = try pairing.issue()
        return
            "todos-sync://pair?fingerprint=\(listener.identity.fingerprint)&secret=\(token)&document=automerge:\(listener.document)"
    }

    public func revoke(_ id: String) async throws {
        try pairing.update(id, nil)
        await listener.dropConnections()
    }

    public func stop() async { await listener.disconnect() }
}
