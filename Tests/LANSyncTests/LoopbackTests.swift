import Network
import PotentCBOR
import Automerge
import AutomergeRepo
import CryptoKit
import Foundation
import Testing
import TodoDocument
import TodoModel

@testable import LANSync

private extension URLSessionWebSocketTask {
    // The SDK's generated async receive thunk races its completion handler
    // under Thread Sanitizer. Use the callback API with a checked continuation.
    func receiveMessage() async throws -> Message {
        try await withCheckedThrowingContinuation { continuation in
            receive { continuation.resume(with: $0) }
        }
    }
}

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
            guard case .data(let data) = try await socket.receiveMessage(),
                case .peer = try RepoWireCodec.decode(data)
            else { throw LANError.protocolViolation }
            return socket
        }

        let sender = newID()
        _ = try await join(credentials[0], sender: sender)
        for _ in 1..<4 { _ = try await join(credentials[0]) }
        await #expect(throws: (any Error).self) { try await join(credentials[0]) }
        #expect(await host.peers == 4)
        let devices = await host.networkStatus.devices
        #expect(devices.filter(\.connected).count == 1)
        #expect(devices.first(where: \.connected)?.lastSeen != nil)
        for credential in credentials[1...3] {
            for _ in 0..<4 { _ = try await join(credential) }
        }
        await #expect(throws: (any Error).self) { try await join(credentials[4]) }
        #expect(await host.peers == 16)
        await #expect(throws: (any Error).self) { try await join(credentials[4], sender: sender) }
        let replacement = try await join(credentials[0], sender: sender)
        #expect(await host.peers == 16)
        guard case .data(let fresh) = try await replacement.receiveMessage(),
            case .sync = try RepoWireCodec.decode(fresh)
        else { throw LANError.protocolViolation }
        replacement.cancel(with: .normalClosure, reason: nil)
        for _ in 0..<100 {
            if await host.peers == 15 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await host.peers == 15)
        _ = try await join(credentials[0])
        #expect(await host.peers == 16)
        let stopping = Date()
        await host.stop()
        let offline = try PairingStore(directory: directory).devices(connected: [])
        #expect(offline.filter { ($0.lastSeen ?? .distantPast) >= stopping }.count == 4)
    }

    @Test(.timeLimit(.minutes(1)))
    func pairingIsIsolatedAndClosesAfterThreeFailures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let port = try #require(await host.port)
        let credential = try await host.issue()
        let fingerprint = URLComponents(string: credential)!.queryItems!.first { $0.name == "fingerprint" }!.value!
        let session = URLSession(configuration: .ephemeral, delegate: Pin(fingerprint), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(port)/")!)
        request.setValue("1", forHTTPHeaderField: "X-Todos-Pair")
        try await host.openPairing()
        let cancelled = session.webSocketTask(with: request)
        cancelled.resume()
        try await cancelled.send(.data(Data("Pixel-8".utf8)))
        _ = try await cancelled.receiveMessage()
        await host.closePairing()
        await #expect(throws: (any Error).self) { try await cancelled.receiveMessage() }
        try await host.openPairing()
        let oversized = session.webSocketTask(with: request)
        oversized.resume()
        try await oversized.send(.data(Data(repeating: 65, count: 8192)))
        await #expect(throws: (any Error).self) { try await oversized.receiveMessage() }
        let invalid = session.webSocketTask(with: request)
        invalid.resume()
        try await invalid.send(.data(RepoWireCodec.encode(.join(.init(senderId: newID())))))
        await #expect(throws: (any Error).self) { try await invalid.receiveMessage() }
        #expect(await host.peers == 0)
        for attempt in 0..<3 {
            #expect(await host.pairingStatus != nil)
            let socket = session.webSocketTask(with: request)
            socket.resume()
            try await socket.send(.data(Data("Pixel-8".utf8)))
            guard case .data(let bytes) = try await socket.receiveMessage(), bytes.count == 400 else {
                throw LANError.protocolViolation
            }
            if attempt == 0 { try await Task.sleep(for: .milliseconds(3200)) }
            try await socket.send(.data(Data(repeating: 1, count: 416)))
            await #expect(throws: (any Error).self) { try await socket.receiveMessage() }
        }
        #expect(await host.pairingStatus == nil)
        #expect(host.pairing.devices.count == 1)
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
        await #expect(throws: (any Error).self) { try await denied.receiveMessage() }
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
            guard case .data(let data) = try await socket.receiveMessage() else { throw LANError.protocolViolation }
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

        // Deliver two real Automerge changes out of order, as can happen
        // after a false positive in the receiver's Bloom filter.
        let replica = handle.doc
        try replica.put(obj: .ROOT, key: "extra", value: .Int(1))
        let parent = try #require(replica.heads().first)
        try replica.put(obj: .ROOT, key: "extra", value: .Int(2))
        let child = try #require(replica.heads().first)
        func sendChange(_ hash: ChangeHash) async throws {
            let change = try #require(replica.change(hash: hash))
            // V1 sync type, one head, empty need/have, one length-prefixed change.
            var packet = Data([0x42, 1]) + replica.heads().raw() + Data([0, 0, 1])
            var length = change.bytes.count
            while length >= 128 {
                packet.append(UInt8(length & 127) | 128)
                length >>= 7
            }
            packet.append(UInt8(length))
            packet.append(change.bytes)
            let frame = SyncV1Msg.SyncMsg(documentId: id.id, senderId: repo.peerId,
                targetId: peer.senderId, sync_message: packet)
            try await socket.send(.data(RepoWireCodec.encode(.sync(frame))))
        }
        try await sendChange(child)
        try await sendChange(parent)
        for _ in 0..<100 {
            if try host.document.fork().heads == replica.heads().raw() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try host.document.fork().heads == replica.heads().raw())
        let persisted = try Document(Data(contentsOf: directory.appendingPathComponent("checkpoint")))
        #expect(persisted.heads() == replica.heads())

        // A directory in place of the checkpoint makes even an atomic rename fail.
        let file = directory.appendingPathComponent("checkpoint")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try replica.put(obj: .ROOT, key: "extra", value: .Int(3))
        try await sendChange(#require(replica.heads().first))
        for _ in 0..<100 {
            if await host.storageFailure != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.storageFailure != nil)
        #expect(await host.peers == 0)
        #expect(try host.document.fork().heads == persisted.heads().raw())
        try FileManager.default.removeItem(at: file)
        try await host.checkpoint()
        #expect(await host.storageFailure == nil)
        let (_, _, storageErrors) = await host.pollStatus()
        #expect(storageErrors.count == 1)
        #expect(await host.drainStorageErrors().isEmpty)
        await host.stop()
    }
}

extension LoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func negotiatedReportsAndTargetedRevocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let port = try #require(await host.port)
        func fields(_ link: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: URLComponents(string: link)!.queryItems!.map { ($0.name, $0.value!) })
        }
        let first = fields(try await host.issue())
        let device = try #require(host.pairing.devices.first)
        let second = fields(try await host.issue())
        let document = String(first["document"]!.dropFirst("automerge:".count))
        let session = URLSession(configuration: .ephemeral, delegate: Pin(first["fingerprint"]!), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let both = "reminders-v1,revocation-v1"

        func open(_ credential: [String: String], _ features: String?) -> URLSessionWebSocketTask {
            var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(port)/")!)
            request.setValue("Bearer " + credential["secret"]!, forHTTPHeaderField: "Authorization")
            request.setValue(features, forHTTPHeaderField: "x-Todos-FEATURES")
            let socket = session.webSocketTask(with: request)
            socket.resume()
            return socket
        }
        func receive(_ socket: URLSessionWebSocketTask) async throws -> Data {
            guard case .data(let data) = try await socket.receiveMessage() else { throw LANError.protocolViolation }
            return data
        }
        func report(_ socket: URLSessionWebSocketTask, healthy: Bool) async throws {
            let bytes = try await receive(socket)
            let map = try CBORDecoder().decode([String: String].self, from: bytes)
            #expect(map == ["type": "todos-bridge-v1", "documentId": document, "state": healthy ? "healthy" : "attention"])
        }
        func join(_ socket: URLSessionWebSocketTask, expected: String?, healthy: Bool = false) async throws {
            try await socket.send(.data(RepoWireCodec.encode(.join(.init(senderId: newID())))))
            guard case .peer = try RepoWireCodec.decode(try await receive(socket)) else {
                throw LANError.protocolViolation
            }
            let response = socket.response as? HTTPURLResponse
            #expect(response?.value(forHTTPHeaderField: "X-Todos-Features") == expected)
            if expected?.contains("reminders-v1") == true { try await report(socket, healthy: healthy) }
            guard case .sync = try RepoWireCodec.decode(try await receive(socket)) else {
                throw LANError.protocolViolation
            }
        }
        let phone = open(first, "revocation-v1, other, reminders-v1,reminders-v1")
        try await join(phone, expected: both)
        let sibling = open(first, "revocation-v1")
        try await join(sibling, expected: "revocation-v1")
        let legacy = open(first, "REMINDERS-V1,unknown")
        try await join(legacy, expected: nil)
        let other = open(second, "reminders-v1")
        try await join(other, expected: "reminders-v1")
        for state in [true, true, false, true] { await host.setBridgeHealthy(state) }
        for state in [true, false, true] {
            try await report(phone, healthy: state)
            try await report(other, healthy: state)
        }
        func ping(_ socket: URLSessionWebSocketTask) async throws {
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error { completion.resume(throwing: error) }
                    else { completion.resume() }
                }
            }
        }
        let pending = open(first, both)
        try await ping(pending)
        try await host.revoke(device)
        #expect(await host.networkStatus.devices.map(\.id).contains(device) == false)
        for socket in [phone, sibling, pending, legacy] {
            await #expect(throws: (any Error).self) { try await socket.receiveMessage() }
            if socket === legacy {
                #expect(socket.closeCode.rawValue != 4003)
            } else {
                #expect(socket.closeCode.rawValue == 4003)
                #expect(socket.closeReason == Data("revoked".utf8))
            }
        }
        #expect(await host.peers == 1)
        try await ping(other)
        try await join(open(second, both), expected: both, healthy: true)
        await host.setBridgeHealthy(false)
        try await report(other, healthy: false)
        await host.stop()
    }
}

extension KeychainTests {
    @Test(.timeLimit(.minutes(1)))
    func offlineRejectionAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        let tag = Data(newID().utf8)
        defer {
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let first = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0, identityTag: tag)
        let link = try await first.issue()
        let fields = try #require(URLComponents(string: link)?.queryItems)
        let token = try #require(fields.first { $0.name == "secret" }?.value)
        let pin = try #require(fields.first { $0.name == "fingerprint" }?.value)
        let port = try #require(await first.port)
        try await first.revoke(first.pairing.devices[0])
        await first.stop()
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: port, identityTag: tag)
        try #require(await host.port == port)

        func rejection(_ secret: String, features: String) async throws -> String {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, verify in
                let server = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(server) as? [SecCertificate]
                let digest = chain?.first.map { SHA256.hash(data: SecCertificateCopyData($0) as Data) }
                verify(digest?.map { String(format: "%02x", $0) }.joined() == pin)
            }, .global())
            let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!,
                using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
            connection.start(queue: .global())
            defer { connection.cancel() }
            let request = [
                "GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13",
                "Authorization: Bearer " + secret, "X-Todos-Features: " + features, "", "",
            ].joined(separator: "\r\n")
            connection.send(content: Data(request.utf8), completion: .idempotent)
            var bytes = Data()
            while bytes.count < 1024 && bytes.range(of: Data("\r\n\r\n".utf8)) == nil {
                let part: Data = try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                        if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: LANError.disconnected) }
                    }
                }
                bytes.append(part)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        let generic = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"
        #expect(try await rejection("unknown", features: "revocation-v1") == generic)
        #expect(try await rejection(token, features: "reminders-v1") == generic)
        let response = try await rejection(token, features: "reminders-v1, revocation-v1")
        #expect(response == "HTTP/1.1 403 Forbidden\r\nX-Todos-Revoked: 1\r\nContent-Length: 0\r\n\r\n")
        await host.stop()
    }
}

extension LoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func strictDeliverySurvivesCrash() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = Process()
        let products = Bundle(for: Pin.self).bundleURL.deletingLastPathComponent()
        host.executableURL = products.appendingPathComponent("todos-sync-host")
        host.arguments = [directory.path]
        let input = Pipe()
        host.standardInput = input
        try host.run()
        defer { if host.isRunning { host.terminate() } }
        let port = directory.appendingPathComponent("port")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: port.path) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let link = try String(contentsOf: directory.appendingPathComponent("pair"), encoding: .utf8)
        let fields = Dictionary(uniqueKeysWithValues: URLComponents(string: link)!.queryItems!.map {
            ($0.name, $0.value!)
        })
        let id = String(fields["document"]!.dropFirst("automerge:".count))
        let session = URLSession(configuration: .ephemeral, delegate: Pin(fields["fingerprint"]!), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(fields["port"]!)/")!)
        let required = "reminders-v1,revocation-v1"
        request.setValue(required, forHTTPHeaderField: "X-Todos-Features")
        request.setValue("Bearer " + fields["secret"]!, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            socket.sendPing { error in
                if let error { completion.resume(throwing: error) }
                else { completion.resume() }
            }
        }
        let response = try #require(socket.response as? HTTPURLResponse)
        try #require(response.value(forHTTPHeaderField: "X-Todos-Features") == required)
        func receive() async throws -> Data {
            guard case .data(let data) = try await socket.receiveMessage() else { throw LANError.protocolViolation }
            return data
        }
        let sender = newID()
        try await socket.send(.data(RepoWireCodec.encode(.join(.init(senderId: sender)))))
        guard case .peer(let peer) = try RepoWireCodec.decode(try await receive()) else {
            throw LANError.protocolViolation
        }
        let report = try CBORDecoder().decode([String: String].self, from: try await receive())
        #expect(report["state"] == "attention")
        let replica = Document()
        let sync = SyncState()
        var expected: Data?
        for _ in 0..<10 {
            guard case .sync(let message) = try RepoWireCodec.decode(try await receive()) else {
                throw LANError.protocolViolation
            }
            // The fixture has one head. Kill immediately after the Mac reports that head.
            if let expected, message.data.dropFirst().starts(with: Data([1]) + expected) {
                kill(host.processIdentifier, SIGKILL)
                host.waitUntilExit()
                let recovered = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
                #expect(try recovered.document.fork().heads == expected)
                #expect(try recovered.document.snapshot().todos.values.first?.title == "Durable")
                #expect(try await recovered.issue().contains("document=automerge:" + id + "&"))
                await recovered.stop()
                return
            }
            try replica.receiveSyncMessage(state: sync, message: message.data)
            if expected == nil, !replica.keys(obj: .ROOT).isEmpty {
                let doc = try TodoDocument(replica)
                let item = try #require(doc.snapshot().todos.keys.first)
                try doc.edit { $0.todos[item]?.title = "Durable" }
                expected = doc.heads
            }
            if let data = replica.generateSyncMessage(state: sync) {
                let reply = SyncV1Msg.SyncMsg(documentId: id, senderId: sender, targetId: peer.senderId,
                    sync_message: data)
                try await socket.send(.data(RepoWireCodec.encode(.sync(reply))))
            }
        }
        Issue.record("Missing delivery confirmation")
    }
}

extension LoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func completedWritesReleaseCapacityDuringBurst() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let link = try await host.issue()
        let fields = Dictionary(uniqueKeysWithValues: URLComponents(string: link)!.queryItems!.map {
            ($0.name, $0.value!)
        })
        let session = URLSession(configuration: .ephemeral, delegate: Pin(fields["fingerprint"]!), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(fields["port"]!)/")!)
        request.setValue("Bearer " + fields["secret"]!, forHTTPHeaderField: "Authorization")
        request.setValue("reminders-v1", forHTTPHeaderField: "X-Todos-Features")
        var sockets = [URLSessionWebSocketTask]()
        for _ in 0..<3 {
            let socket = session.webSocketTask(with: request)
            socket.resume()
            try await socket.send(.data(RepoWireCodec.encode(.join(.init(senderId: newID())))))
            for _ in 0..<3 { _ = try await socket.receiveMessage() } // peer, health, initial sync
            sockets.append(socket)
        }

        // Keep the repo actor busy while Network.framework processes sends.
        @AutomergeRepo func broadcast() {
            for i in 0..<300 { host.setBridgeHealthy(i.isMultiple(of: 2)) }
        }
        await broadcast()
        try #require(await host.peers == 3)
        for socket in sockets {
            for i in 0..<300 {
                guard case .data(let bytes) = try await socket.receiveMessage() else { throw LANError.protocolViolation }
                let report = try CBORDecoder().decode([String: String].self, from: bytes)
                try #require(report["state"] == (i.isMultiple(of: 2) ? "healthy" : "attention"))
            }
        }
        await host.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func failureDrainReportsInitErrorsAndFiltersExpectedStates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        await initial.stop()

        // Expected Keychain denial remains visible to the UI without queuing a crash report.
        try Data([1]).write(to: directory.appendingPathComponent("certificate.der"))
        let denied = try await RepoHost(
            directory: directory, ephemeral: true, preferredPort: 0,
            identityTag: Data("test".utf8),
            verifyStartup: { _ in throw SigningFailure.denied }
        )
        #expect(await denied.failure as? SigningFailure == .denied)
        #expect(await denied.drainFailures().isEmpty)
        await denied.stop()

        // Unexpected startup errors are still queued even when UI maps them to SigningFailure.denied.
        let unexpected = try await RepoHost(
            directory: directory, ephemeral: true, preferredPort: 0,
            identityTag: Data("test".utf8),
            verifyStartup: { _ in throw LANError.identity }
        )
        #expect(await unexpected.failure as? SigningFailure == .denied)
        let unexpectedErrors = await unexpected.drainFailures()
        #expect(unexpectedErrors.count == 1)
        #expect(unexpectedErrors.first as? LANError == .identity)
        await unexpected.stop()

        // A broken pairing store set during init still queues once for reporting.
        try Data("{".utf8).write(to: directory.appendingPathComponent("devices.json"))
        let broken = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let (_, lanErrors, _) = await broken.pollStatus()
        #expect(lanErrors.count == 1)
        #expect((try #require(lanErrors.first) as NSError).domain == "TodosSync.LAN")
        #expect(await broken.drainFailures().isEmpty)
        await broken.stop()
    }
}
