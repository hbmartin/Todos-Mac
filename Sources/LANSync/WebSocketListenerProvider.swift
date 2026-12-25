import Automerge
import AutomergeRepo
import CryptoKit
import Foundation
import Network
import Security
import TodoDocument

struct PendingHandshakes {
    private struct Entry {
        let id: UUID
        let source: NWEndpoint.Host
        let started: ContinuousClock.Instant
    }
    private var entries = [Entry]()

    private func address(_ source: NWEndpoint.Host) -> NWEndpoint.Host {
        guard case .ipv6(let ip) = source else { return source }
        if ip.isIPv4Mapped, let v4 = ip.asIPv4 { return .ipv4(v4) }
        return .ipv6(IPv6Address(ip.rawValue)!)
    }

    // Return the socket to cancel, including the arrival itself when every
    // candidate has already authenticated and is waiting for its join.
    mutating func admit(
        _ id: UUID, from host: NWEndpoint.Host, authenticated: Set<UUID> = [],
        now: ContinuousClock.Instant = .now
    ) -> UUID? {
        let source = address(host)
        let local = entries.filter { $0.source == source }
        // Eviction must free a slot in the narrowest saturated pool.
        var pool = entries.count >= 16 ? entries : []
        if case .ipv6(let ip) = source {
            let subnet = entries.filter { entry in
                guard case .ipv6(let other) = entry.source else { return false }
                return ip.rawValue.prefix(8) == other.rawValue.prefix(8)
            }
            if subnet.count >= 8 { pool = subnet }
        }
        if local.count >= 4 { pool = local }

        var evicted: UUID?
        if !pool.isEmpty {
            // Prefer replacing the caller's own handshake. Give other devices
            // a second to authenticate even when addresses rotate rapidly.
            let own = local.first { !authenticated.contains($0.id) }
            guard let oldest = own ?? pool.first(where: {
                !authenticated.contains($0.id) && $0.started.duration(to: now) >= .seconds(1)
            }) else { return id }
            evicted = oldest.id
            remove(oldest.id)
        }
        entries.append(Entry(id: id, source: source, started: now))
        return evicted
    }

    mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }
}

@AutomergeRepo
final class WebSocketListenerProvider {
    private var live: TodoDocument?
    private var local = ""
    private var listener: NWListener?
    private var pending = PendingHandshakes()
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var sockets: [UUID: NWConnection] = [:]
    private static let maxPeers = 16
    private static let maxPeersPerDevice = 4
    private nonisolated static let deviceHeader = "X-Todos-Sync-Device"
    private var peers: [UUID: (info: PeerConnectionInfo, deviceID: String, state: SyncState)] = [:]
    var peeredConnections: [PeerConnectionInfo] { peers.values.map(\.info) }
    let checkpointURL: URL
    let document: String
    let pairing: PairingStore
    let identity: TLSIdentityStore
    var port: UInt16? { listener?.port?.rawValue }
    var failure: Error?
    let window = PairingWindow()
    var issue: ((String) throws -> String)?
    private var challenges = [UUID: PinPairing]()
    private nonisolated static let windowHeader = "X-Todos-Window"

    init(document: String, pairing: PairingStore, identity: TLSIdentityStore, checkpointURL: URL) {
        self.checkpointURL = checkpointURL
        self.document = document
        self.pairing = pairing
        self.identity = identity
    }

    func attach(_ live: TodoDocument, peerID: String) {
        self.live = live
        local = peerID
    }

    func connect(to port: UInt16) async throws {
        let tls = NWProtocolTLS.Options()
        guard let key = sec_identity_create(identity.identity) else { throw LANError.identity }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, key)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.setClientRequestHandler(.global()) { [pairing, window] _, headers in
            let auth = headers.first { $0.name.lowercased() == "authorization" }?.value
            if auth == nil, let current = window.current,
                headers.contains(where: { $0.name.lowercased() == "x-todos-pair" && $0.value == "1" })
            {
                return .init(status: .accept, subprotocol: nil,
                    additionalHeaders: [(Self.windowHeader, current.id.uuidString)])
            }
            guard let deviceID = pairing.deviceID(for: auth) else {
                return .init(status: .reject, subprotocol: nil)
            }
            // Network exposes our own response on the connection after upgrade.
            return .init(status: .accept, subprotocol: nil, additionalHeaders: [(Self.deviceHeader, deviceID)])
        }
        // Detect silently lost Wi-Fi connections even while the document is idle.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        self.listener = listener
        let host = Host.current().localizedName ?? "Todos Sync"
        listener.service = .init(
            name: host, type: "_todos-sync._tcp",
            txtRecord: NWTXTRecord(["version": "1", "name": host, "fp": String(identity.fingerprint.prefix(12))]))
        listener.newConnectionHandler = { [weak self] socket in
            Task { @AutomergeRepo in self?.accept(socket) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            if case .failed(let error) = state {
                Task { @AutomergeRepo in
                    guard let self, let listener, self.listener === listener else { return }
                    self.failure = error
                }
            }
        }
        failure = nil
        listener.start(queue: .global())
        for _ in 0..<150 {
            switch listener.state {
            case .ready: return
            case .failed(let error), .waiting(let error):
                listener.cancel()
                throw error
            default: try await Task.sleep(for: .milliseconds(20))
            }
        }
        listener.cancel()
        throw LANError.disconnected
    }

    func disconnect() async {
        window.close()
        listener?.cancel()
        listener = nil
        await dropConnections()
    }

    func dropConnections() async {
        for id in Array(sockets.keys) { close(id) }
    }

    private func finishHandshake(_ id: UUID) {
        challenges[id] = nil
        pending.remove(id)
        deadlines.removeValue(forKey: id)?.cancel()
    }

    private func close(_ id: UUID) {
        finishHandshake(id)
        sockets.removeValue(forKey: id)?.cancel()
        peers[id] = nil
    }

    private func accept(_ socket: NWConnection) {
        guard case .hostPort(let source, _) = socket.endpoint else {
            socket.cancel()
            return
        }
        let id = UUID()
        let authenticated = Set(deadlines.keys.filter { candidate in
            header(Self.deviceHeader, on: candidate) != nil
        })
        if let rejected = pending.admit(id, from: source, authenticated: authenticated) {
            guard rejected != id else {
                socket.cancel()
                return
            }
            finishHandshake(rejected)
            sockets.removeValue(forKey: rejected)?.cancel()
        }
        sockets[id] = socket
        socket.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: Task { @AutomergeRepo in self?.receive(id) }
            case .failed: Task { @AutomergeRepo in self?.close(id) }
            default: break
            }
        }
        deadlines[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
                // Only authenticated upgrades receive extra time to join.
                if self?.header(Self.deviceHeader, on: id) != nil {
                    try await Task.sleep(for: .seconds(12))
                }
                guard !Task.isCancelled, self?.peers[id] == nil else { return }
                self?.close(id)
            } catch { /* Joined, disconnected or evicted. */ }
        }
        socket.start(queue: .global())
    }

    private func receive(_ id: UUID) {
        guard let socket = sockets[id] else { return }
        // The upgrade response is available once ready. Bound credential-free
        // reads to the current SRP frame and reject incomplete messages.
        if let windowID = header(Self.windowHeader, on: id) {
            let limit = challenges[id] == nil ? 40 : 416
            socket.receive(minimumIncompleteLength: 1, maximumLength: limit) {
                [weak self] data, context, complete, error in
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                Task { @AutomergeRepo in
                    guard let self, self.sockets[id] != nil else { return }
                    do {
                        guard error == nil, complete, meta?.opcode == .binary, let data else {
                            throw LANError.pairing
                        }
                        try self.pair(data, id: id, windowID: windowID)
                        if self.challenges[id] != nil { self.receive(id) }
                    } catch { self.close(id) }
                }
            }
            return
        }
        guard header(Self.deviceHeader, on: id) != nil else {
            close(id)
            return
        }
        socket.receiveMessage { [weak self] data, context, _, error in
            let meta =
                context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            Task { @AutomergeRepo in
                guard let self else { return }
                do {
                    guard error == nil, meta?.opcode != .close else { throw LANError.disconnected }
                    if let data, meta?.opcode == .binary {
                        try self.handle(RepoWireCodec.decode(data), id: id)
                    }
                    self.receive(id)
                } catch { self.close(id) }
            }
        }
    }

    private func header(_ field: String, on id: UUID) -> String? {
        let metadata = sockets[id]?.metadata(definition: NWProtocolWebSocket.definition)
            as? NWProtocolWebSocket.Metadata
        return metadata?.additionalServerHeaders?.first {
            $0.0.caseInsensitiveCompare(field) == .orderedSame
        }?.1
    }

    private func pair(_ data: Data, id: UUID, windowID: String) throws {
        guard let current = window.current, current.id.uuidString == windowID else { throw LANError.pairing }
        if let attempt = challenges.removeValue(forKey: id) {
            let key: SymmetricKey
            do { key = try attempt.verify(data, fingerprint: identity.fingerprint) }
            catch {
                window.reject(current.id)
                throw error
            }
            guard window.current?.id == attempt.windowID, let issue else { throw LANError.pairing }
            window.close()
            let link = try issue(attempt.name)
            guard let sealed = try AES.GCM.seal(Data(link.utf8), using: key).combined else {
                throw LANError.pairing
            }
            send(sealed, id: id, final: true)
        } else {
            let attempt = try PinPairing(window: current, hello: data)
            challenges[id] = attempt
            send(attempt.challenge, id: id)
        }
    }

    private func handle(_ message: SyncV1Msg, id: UUID) throws {
        guard let connection = sockets[id] else { return }
        if case .join(let join) = message, peers[id] == nil, join.senderId != local {
            // Recheck at join because several sockets can upgrade concurrently.
            guard let deviceID = header(Self.deviceHeader, on: id), pairing.devices.contains(deviceID)
            else { throw LANError.protocolViolation }
            if let previous = peers.first(where: { $0.value.info.peerId == join.senderId }) {
                guard previous.value.deviceID == deviceID else { throw LANError.protocolViolation }
                close(previous.key)
            }
            guard peers.count < Self.maxPeers,
                peers.values.filter({ $0.deviceID == deviceID }).count < Self.maxPeersPerDevice
            else { throw LANError.protocolViolation }
            let peer = PeerConnectionInfo(
                peerId: join.senderId, peerMetadata: join.peerMetadata,
                endpoint: String(describing: connection.endpoint), initiated: false, peered: true)
            finishHandshake(id)
            peers[id] = (peer, deviceID, SyncState())
            send(
                message: .peer(
                    .init(
                        senderId: local, targetId: join.senderId,
                        storageId: document, ephemeral: false)), id: id)
            flush()
            return
        }
        guard let live, let peer = peers[id] else { throw LANError.protocolViolation }
        let data: Data
        switch message {
        case .request(let msg)
        where msg.senderId == peer.info.peerId && msg.targetId == local && msg.documentId == document:
            data = msg.data
        case .sync(let msg)
        where msg.senderId == peer.info.peerId && msg.targetId == local && msg.documentId == document:
            data = msg.data
        case .unknown, .unavailable: return
        default: throw LANError.protocolViolation
        }
        // Reject invalid rows before they can interrupt the bridge. A bad
        // frame closes this socket and discards its advanced sync state.
        let branch = try live.fork()
        try branch.raw.receiveSyncMessage(state: peer.state, message: data)
        if branch.heads != live.heads {
            _ = try branch.snapshot()
            // Never advertise incoming heads until restart can recover them.
            try branch.raw.save().write(to: checkpointURL, options: .atomic)
            try live.merge(branch)
        }
        flush()
    }

    // AutomergeRepo 0.3.2 retains sync state by sender ID after disconnect.
    // Scope the single document's state to the socket instead.
    func flush() {
        guard let live else { return }
        for (id, peer) in peers {
            guard let data = live.raw.generateSyncMessage(state: peer.state) else { continue }
            send(message: .sync(.init(documentId: document, senderId: local,
                targetId: peer.info.peerId, sync_message: data)), id: id)
        }
    }

    private func send(message: SyncV1Msg, id: UUID) {
        guard let data = try? RepoWireCodec.encode(message) else { return }
        send(data, id: id)
    }

    private func send(_ data: Data, id: UUID, final: Bool = false) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "repo", metadata: [meta])
        sockets[id]?.send(
            content: data, contentContext: context, isComplete: true,
            completion: .contentProcessed { [weak self] error in
                if final || error != nil { Task { @AutomergeRepo in self?.close(id) } }
            })
    }
}
