import AutomergeRepo
import Foundation
import Network
import Security

struct PendingHandshakes {
    private var entries: [(id: UUID, source: NWEndpoint.Host)] = []

    private func network(_ source: NWEndpoint.Host) -> NWEndpoint.Host {
        guard case .ipv6(let ip) = source else { return source }
        if ip.isIPv4Mapped, let v4 = ip.asIPv4 { return .ipv4(v4) }
        let prefix = ip.rawValue.prefix(8) + Data(repeating: 0, count: 8)
        return .ipv6(IPv6Address(prefix)!)
    }

    // Return the socket to cancel, including the arrival itself when every
    // candidate has already authenticated and is waiting for its join.
    mutating func admit(
        _ id: UUID, from host: NWEndpoint.Host, authenticated: Set<UUID> = []
    ) -> UUID? {
        let source = network(host)
        let local = entries.filter { $0.source == source }
        var evicted: UUID?
        if local.count >= 4 || entries.count >= 16 {
            let candidates = local.count >= 4 ? local : entries
            guard let oldest = candidates.first(where: { !authenticated.contains($0.id) }) else {
                return id
            }
            evicted = oldest.id
            remove(oldest.id)
        }
        entries.append((id, source))
        return evicted
    }

    mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }
}

@AutomergeRepo
final class WebSocketListenerProvider: NetworkProvider {
    let name = "Todos Sync"
    private var delegate: (any NetworkEventReceiver)?
    private var local = ""
    private var listener: NWListener?
    private var pending = PendingHandshakes()
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var sockets: [UUID: NWConnection] = [:]
    private static let maxPeers = 16
    private static let maxPeersPerDevice = 4
    private nonisolated static let deviceHeader = "X-Todos-Sync-Device"
    private var peers: [UUID: (info: PeerConnectionInfo, deviceID: String)] = [:]
    var peeredConnections: [PeerConnectionInfo] { peers.values.map(\.info) }
    let document: String
    let pairing: PairingStore
    let identity: TLSIdentityStore
    var port: UInt16? { listener?.port?.rawValue }
    var failure: Error?

    init(document: String, pairing: PairingStore, identity: TLSIdentityStore) {
        self.document = document
        self.pairing = pairing
        self.identity = identity
    }

    func setDelegate(_ delegate: any NetworkEventReceiver, as peer: PEER_ID, with metadata: PeerMetadata?) {
        self.delegate = delegate
        local = peer
    }

    func connect(to port: UInt16) async throws {
        let tls = NWProtocolTLS.Options()
        guard let key = sec_identity_create(identity.identity) else { throw LANError.identity }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, key)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.setClientRequestHandler(.global()) { [pairing] _, headers in
            let auth = headers.first { $0.name.lowercased() == "authorization" }?.value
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
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { Task { @AutomergeRepo in self?.failure = error } }
        }
        listener.start(queue: .global())
    }

    func disconnect() async {
        listener?.cancel()
        listener = nil
        await dropConnections()
    }

    func dropConnections() async {
        for id in Array(sockets.keys) { await close(id) }
    }

    private func finishHandshake(_ id: UUID) {
        pending.remove(id)
        deadlines.removeValue(forKey: id)?.cancel()
    }

    private func close(_ id: UUID) async {
        finishHandshake(id)
        sockets.removeValue(forKey: id)?.cancel()
        if let peer = peers.removeValue(forKey: id) {
            await delegate?.receiveEvent(event: .peerDisconnect(payload: .init(peerId: peer.info.peerId)))
        }
    }

    private func accept(_ socket: NWConnection) {
        guard case .hostPort(let source, _) = socket.endpoint else {
            socket.cancel()
            return
        }
        let id = UUID()
        let authenticated = Set(deadlines.keys.filter { candidate in
            if case .ready = sockets[candidate]?.state { return true }
            return false
        })
        if let rejected = pending.admit(id, from: source, authenticated: authenticated) {
            guard rejected != id else {
                socket.cancel()
                return
            }
            deadlines.removeValue(forKey: rejected)?.cancel()
            sockets.removeValue(forKey: rejected)?.cancel()
        }
        sockets[id] = socket
        socket.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @AutomergeRepo in await self?.close(id) } }
        }
        deadlines[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
                // Ready means TLS and the authenticated WebSocket upgrade completed.
                if case .ready = self?.sockets[id]?.state {
                    try await Task.sleep(for: .seconds(12))
                }
                guard !Task.isCancelled, self?.peers[id] == nil else { return }
                await self?.close(id)
            } catch { /* Joined, disconnected or evicted. */ }
        }
        socket.start(queue: .global())
        receive(id)
    }

    private func receive(_ id: UUID) {
        sockets[id]?.receiveMessage { [weak self] data, context, _, error in
            let meta =
                context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            Task { @AutomergeRepo in
                guard let self else { return }
                do {
                    guard error == nil, meta?.opcode != .close else { throw LANError.disconnected }
                    if let data, meta?.opcode == .binary {
                        try await self.handle(RepoWireCodec.decode(data), id: id)
                    }
                    self.receive(id)
                } catch { await self.close(id) }
            }
        }
    }

    private func handle(_ message: SyncV1Msg, id: UUID) async throws {
        guard let connection = sockets[id] else { return }
        if case .join(let join) = message, peers[id] == nil, join.senderId != local {
            // Recheck at join because several sockets can upgrade concurrently.
            let metadata = connection.metadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            guard let deviceID = metadata?.additionalServerHeaders?.first(where: {
                $0.0.caseInsensitiveCompare(Self.deviceHeader) == .orderedSame
            })?.1 else { throw LANError.protocolViolation }
            if let previous = peers.first(where: { $0.value.info.peerId == join.senderId }) {
                guard previous.value.deviceID == deviceID else { throw LANError.protocolViolation }
                await close(previous.key)
                // Disconnect notification can yield to another join or a revocation.
                guard sockets[id] != nil, !peers.values.contains(where: { $0.info.peerId == join.senderId })
                else { throw LANError.disconnected }
            }
            guard peers.count < Self.maxPeers,
                peers.values.filter({ $0.deviceID == deviceID }).count < Self.maxPeersPerDevice
            else { throw LANError.protocolViolation }
            let peer = PeerConnectionInfo(
                peerId: join.senderId, peerMetadata: join.peerMetadata,
                endpoint: String(describing: connection.endpoint), initiated: false, peered: true)
            finishHandshake(id)
            peers[id] = (peer, deviceID)
            await send(
                message: .peer(
                    .init(
                        senderId: local, targetId: join.senderId,
                        storageId: document, ephemeral: false)), to: join.senderId)
            await delegate?.receiveEvent(event: .ready(payload: peer))
            return
        }
        guard let peer = peers[id] else { throw LANError.protocolViolation }
        switch message {
        case .request(let msg)
        where msg.senderId == peer.info.peerId && msg.targetId == local && msg.documentId == document:
            break
        case .sync(let msg)
        where msg.senderId == peer.info.peerId && msg.targetId == local && msg.documentId == document:
            break
        case .unknown, .unavailable: return
        default: throw LANError.protocolViolation
        }
        await delegate?.receiveEvent(event: .message(payload: message))
    }

    func send(message: SyncV1Msg, to target: PEER_ID?) async {
        guard let data = try? RepoWireCodec.encode(message) else { return }
        for (id, peer) in peers where target == nil || target == peer.info.peerId {
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            let context = NWConnection.ContentContext(identifier: "repo", metadata: [meta])
            sockets[id]?.send(
                content: data, contentContext: context, isComplete: true,
                completion: .contentProcessed { [weak self] error in
                    if error != nil { Task { @AutomergeRepo in await self?.close(id) } }
                })
        }
    }
}
