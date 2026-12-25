import AutomergeRepo
import Foundation
import Testing
import TodoModel

@testable import LANSync

struct LANTests {
    @Test(arguments: ["join", "peer", "request", "sync"])
    func jvmFrames(_ name: String) throws {
        let file = try #require(
            Bundle.module.url(forResource: name, withExtension: "cbor", subdirectory: "Fixtures"))
        let message = try RepoWireCodec.decode(Data(contentsOf: file))
        switch (name, message) {
        case ("join", .join): return
        case ("peer", .peer), ("request", .request), ("sync", .sync):
            _ = try RepoWireCodec.decode(RepoWireCodec.encode(message))
        default: Issue.record("Unexpected message")
        }
    }

    @Test func auth() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PairingStore(directory: directory)
        let token = try store.issue()
        #expect(store.deviceID(for: nil) == nil)
        #expect(store.deviceID(for: "Bearer garbage") == nil)
        #expect(store.deviceID(for: "Bearer " + token) == store.devices.first)
        try store.update(store.devices[0], nil)
        #expect(store.deviceID(for: "Bearer " + token) == nil)
    }

    @Test func reloadHost() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true)
        let list = TodoList(name: "Persist")
        try host.document.edit { $0.lists[list.id] = list }
        try host.checkpoint()
        await host.stop()
        let second = try await RepoHost(directory: directory, ephemeral: true)
        #expect(try second.document.snapshot().lists[list.id]?.name == list.name)
        await second.stop()
    }
}
