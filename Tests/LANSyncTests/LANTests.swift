import AutomergeRepo
import Foundation
import Security
import Network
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

    @Test func pendingNetworksAndEviction() {
        var pending = PendingHandshakes()
        let ids = (0..<16).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            let address = NWEndpoint.Host("2001:db8:\(index / 4)::\(index + 1)")
            #expect(pending.admit(id, from: address) == nil)
        }
        let arrival = UUID()
        #expect(pending.admit(arrival, from: "192.0.2.1", authenticated: Set(ids)) == arrival)
        #expect(pending.admit(UUID(), from: "2001:db8:2::ff") == ids[8])
        #expect(pending.admit(UUID(), from: "192.0.2.1", authenticated: [ids[0]]) == ids[1])
        pending.remove(ids[0])
        #expect(pending.admit(UUID(), from: "192.0.2.2") == nil)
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

    @Test func certificateSelectsMatchingKey() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tag = Data(newID().utf8)
        let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag, kSecMatchLimit: kSecMatchLimitAll]
        defer {
            SecItemDelete(query as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        func load() throws -> TLSIdentityStore {
            try TLSIdentityStore(directory: directory, ephemeral: false, tag: tag)
        }
        let first = try load()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("certificate.der"))
        let second = try load()
        #expect(first.fingerprint != second.fingerprint)
        let restored = try load()
        #expect(restored.fingerprint == second.fingerprint)
        var expected: SecKey?
        var actual: SecKey?
        #expect(SecIdentityCopyPrivateKey(second.identity, &expected) == errSecSuccess)
        #expect(SecIdentityCopyPrivateKey(restored.identity, &actual) == errSecSuccess)
        #expect(CFEqual(expected, actual))
        #expect(SecItemDelete(query as CFDictionary) == errSecSuccess)
        let replacement = try load()
        #expect(replacement.fingerprint != second.fingerprint)
        #expect(try load().fingerprint == replacement.fingerprint)
    }

    @Test func localDocumentSurvivesIdentityFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("certificate.der"), withIntermediateDirectories: true)
        let host = try await RepoHost(directory: directory)
        #expect(await host.failure != nil)
        #expect(await host.port == nil)
        await #expect(throws: (any Error).self) { try await host.issue() }
        let list = TodoList(name: "Offline")
        try await host.edit { $0.lists[list.id] = list }
        #expect(try host.document.snapshot().lists[list.id]?.name == list.name)
        await host.stop()
    }

    @Test func reloadHost() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true)
        let list = TodoList(name: "Persist")
        try await host.edit { $0.lists[list.id] = list }
        await host.stop()
        let second = try await RepoHost(directory: directory, ephemeral: true)
        #expect(try second.document.snapshot().lists[list.id]?.name == list.name)
        await second.stop()
    }
}
