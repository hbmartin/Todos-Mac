import Automerge
import AutomergeRepo
import CryptoKit
import Foundation
import Testing
import TodoDocument
import TodoModel

@testable import LANSync

private final class Pin: NSObject, URLSessionDelegate {
    let expected: String
    init(_ fingerprint: String) { expected = fingerprint }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let trust = challenge.protectionSpace.serverTrust,
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
            SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                .map({ String(format: "%02x", $0) }).joined() == expected
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

struct LoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func establishedLimitsAndReuse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true)
        var credentials: [String] = []
        for _ in 0..<5 { credentials.append(try await host.issue()) }
        for _ in 0..<100 {
            if await host.port != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let port = await host.port
        let url = URL(string: "wss://127.0.0.1:\(try #require(port))/")!
        var sessions: [URLSession] = []
        defer { sessions.forEach { $0.invalidateAndCancel() } }

        func join(_ credential: String, sender: String = newID()) async throws -> URLSessionWebSocketTask {
            let fields = URLComponents(string: credential)!.queryItems!
            let pin = fields.first { $0.name == "fingerprint" }!.value!
            let secret = fields.first { $0.name == "secret" }!.value!
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 3
            let session = URLSession(configuration: config, delegate: Pin(pin), delegateQueue: nil)
            sessions.append(session)
            var request = URLRequest(url: url)
            request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            request.setValue(newID(), forHTTPHeaderField: "X-Todos-Sync-Device")
            let socket = session.webSocketTask(with: request)
            socket.resume()
            let frame = SyncV1Msg.JoinMsg(senderId: sender)
            try await socket.send(.data(RepoWireCodec.encode(.join(frame))))
            guard case .data(let data) = try await socket.receive(),
                case .peer = try RepoWireCodec.decode(data)
            else { throw LANError.protocolViolation }
            return socket
        }

        let sender = newID()
        _ = try await join(credentials[0], sender: sender)
        for _ in 1..<4 { _ = try await join(credentials[0]) }
        await #expect(throws: (any Error).self) { try await join(credentials[0]) }
        #expect(await host.peers == 4)
        for credential in credentials[1...3] {
            for _ in 0..<4 { _ = try await join(credential) }
        }
        await #expect(throws: (any Error).self) { try await join(credentials[4]) }
        #expect(await host.peers == 16)
        await #expect(throws: (any Error).self) { try await join(credentials[4], sender: sender) }
        let replacement = try await join(credentials[0], sender: sender)
        #expect(await host.peers == 16)
        replacement.cancel(with: .normalClosure, reason: nil)
        for _ in 0..<100 {
            if await host.peers == 15 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await host.peers == 15)
        _ = try await join(credentials[0])
        #expect(await host.peers == 16)
        await host.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func handshakeAndSync() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true)
        let list = TodoList(name: "Shared")
        try await host.edit { $0.lists[list.id] = list }
        let pairing = try await host.issue()
        let fields = Dictionary(
            uniqueKeysWithValues: URLComponents(string: pairing)!.queryItems!.map { ($0.name, $0.value!) })
        for _ in 0..<100 {
            if await host.port != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let port = await host.port
        let url = URL(string: "wss://127.0.0.1:\(try #require(port))/")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config, delegate: Pin(fields["fingerprint"]!), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let denied = session.webSocketTask(with: url)
        denied.resume()
        await #expect(throws: (any Error).self) { try await denied.receive() }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + fields["secret"]!, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel() }
        let repo = Repo(sharePolicy: .agreeable)
        let id = try #require(DocumentId(String(fields["document"]!.dropFirst("automerge:".count))))
        let handle = try await repo.create(id: id)
        let frame = SyncV1Msg.JoinMsg(senderId: repo.peerId)
        try await socket.send(.data(RepoWireCodec.encode(.join(frame))))
        func receive() async throws -> SyncV1Msg {
            guard case .data(let data) = try await socket.receive() else { throw LANError.protocolViolation }
            return try RepoWireCodec.decode(data)
        }
        guard case .peer(let peer) = try await receive() else { throw LANError.protocolViolation }
        let sync = SyncState()
        for _ in 0..<8 {
            guard case .sync(let message) = try await receive() else { throw LANError.protocolViolation }
            try handle.doc.receiveSyncMessage(state: sync, message: message.data)
            if let reply = handle.doc.generateSyncMessage(state: sync) {
                let response = SyncV1Msg.SyncMsg(
                    documentId: id.id, senderId: repo.peerId,
                    targetId: peer.senderId, sync_message: reply)
                try await socket.send(.data(RepoWireCodec.encode(.sync(response))))
            }
            if !handle.doc.keys(obj: .ROOT).isEmpty { break }
        }
        #expect(try TodoDocument(handle.doc).snapshot().lists[list.id]?.name == "Shared")
        await host.stop()
    }
}
