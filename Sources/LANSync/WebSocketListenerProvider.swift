import Automerge
import AutomergeRepo
import CryptoKit
import Foundation
import Network
import OSLog
import Security
import TodoDocument

private let pairingLog = Logger(subsystem: "com.hbmartin.TodosSync", category: "Pairing")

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
    private var sockets: [UUID: WebSocket] = [:]
    private static let maxPeers = 16
    private static let maxPeersPerDevice = 4
    private var healthy = false
    private var peers: [UUID: (info: PeerConnectionInfo, deviceID: String, state: SyncState, staging: TodoDocument)] = [:]
    var connectedDevices: Set<String> { Set(peers.values.map(\.deviceID)) }
    var peeredConnections: [PeerConnectionInfo] { peers.values.map(\.info) }
    let storage: Checkpoint
    let document: String
    let pairing: PairingStore
    let identity: TLSIdentityStore
    var port: UInt16? { listener?.port?.rawValue }
    private var fallbackFrom: UInt16?
    var warning: String? {
        guard let fallbackFrom, let port else { return nil }
        return "Port \(fallbackFrom) unavailable. Use port \(port) for VPN sync."
    }
    private(set) var failure: Error?
    let window = PairingWindow()
    var issue: ((String) throws -> String)?
    private var challenges = [UUID: PinPairing]()

    init(document: String, pairing: PairingStore, identity: TLSIdentityStore, storage: Checkpoint) {
        self.storage = storage
        self.document = document
        self.pairing = pairing
        self.identity = identity
    }

    func attach(_ live: TodoDocument, peerID: String) {
        self.live = live
        local = peerID
    }

    func connect(to port: UInt16) async throws {
        do { try start(port) }
        catch NWError.posix(.EADDRINUSE) where port != 0 {
            fallbackFrom = port
            try start(0)
        }
        // Don't block local startup on a permission prompt. All transitions,
        // including a late bind failure, are handled by the state callback.
        for _ in 0..<150 {
            if failure != nil { return }
            if case .ready = listener?.state { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .ready = listener?.state { return }
        if failure == nil { failure = LANError.disconnected }
    }

    private var stopped: AsyncStream<Void>?

    private func start(_ port: UInt16) throws {
        let tls = NWProtocolTLS.Options()
        guard let key = sec_identity_create(identity.identity) else { throw LANError.identity }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, key)
        // Detect silently lost Wi-Fi connections even while the document is idle.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        self.listener = listener
        let host = Host.current().localizedName ?? "Todos Sync"
        listener.service = .init(
            name: host, type: "_todos-sync._tcp",
            txtRecord: NWTXTRecord(["version": "1", "name": host, "fp": String(identity.fingerprint.prefix(12))]))
        listener.newConnectionHandler = { [weak self, weak listener] socket in
            Task { @AutomergeRepo in
                guard let self, let listener, self.listener === listener else {
                    socket.cancel()
                    return
                }
                self.accept(socket)
            }
        }
        let (shutdown, continuation) = AsyncStream<Void>.makeStream()
        stopped = shutdown
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            if case .cancelled = state { continuation.finish() }
            Task { @AutomergeRepo in
                guard let self, let listener, self.listener === listener else { return }
                switch listener.state {
                case .failed(.posix(.EADDRINUSE)) where port != 0:
                    listener.cancel()
                    self.fallbackFrom = port
                    do { try self.start(0) }
                    catch { self.failure = error }
                case .ready: self.failure = nil
                case .waiting(let error), .failed(let error): self.failure = error
                default: break
                }
            }
        }
        failure = nil
        listener.start(queue: .global())
    }

    func disconnect() async {
        window.close()
        let shutdown = stopped
        stopped = nil
        listener?.cancel()
        listener = nil
        await dropConnections()
        // A new host can immediately request the same fixed port.
        if let shutdown { for await _ in shutdown {} }
    }

    func dropConnections() async {
        for id in Array(sockets.keys) { close(id) }
    }

    private func finishHandshake(_ id: UUID) {
        challenges[id] = nil
        pending.remove(id)
        deadlines.removeValue(forKey: id)?.cancel()
    }

    private func close(_ id: UUID, sending final: Data? = nil) {
        finishHandshake(id)
        if let peer = peers.removeValue(forKey: id), !connectedDevices.contains(peer.deviceID) {
            pairing.seen(peer.deviceID)
        }
        guard let socket = sockets.removeValue(forKey: id) else { return }
        if let final {
            socket.write(final, final: true)
        } else {
            if !socket.closing { socket.connection.cancel() }
            socket.closing = true
        }
    }

    func revoke(_ device: String) {
        for (id, socket) in sockets where socket.device == device {
            let signal = socket.features.contains(Upgrade.revocation)
            let payload = Data([0x0f, 0xa3]) + Data("revoked".utf8)
            close(id, sending: signal ? WebSocket.frame(payload, opcode: 8) : nil)
        }
    }

    func closePairing(except winner: UUID? = nil) {
        window.close()
        for (id, socket) in sockets where socket.windowID != nil && id != winner { close(id) }
    }

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(let source, _) = connection.endpoint else {
            connection.cancel()
            return
        }
        let id = UUID()
        let authenticated = Set(deadlines.keys.filter { sockets[$0]?.device != nil })
        if let rejected = pending.admit(id, from: source, authenticated: authenticated) {
            guard rejected != id else {
                connection.cancel()
                return
            }
            close(rejected)
        }
        let socket = WebSocket(connection)
        sockets[id] = socket
        let pairingWindow = window.current
        deadlines[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
                // A replaced app may need user approval for the TLS signature.
                // Extend only the TLS phase, and only during this PIN window.
                if let pairingWindow, self?.window.current?.id == pairingWindow.id,
                    case .preparing = connection.state
                {
                    pairingLog.notice("Waiting for TLS during pairing. Check for a Keychain prompt.")
                    let limit = min(pairingWindow.deadline, ContinuousClock.now.advanced(by: .seconds(27)))
                    while case .preparing = connection.state, ContinuousClock.now < limit,
                        self?.window.current?.id == pairingWindow.id
                    {
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    if case .ready = connection.state {
                        try await Task.sleep(for: .seconds(3))
                    }
                }
                if socket.device != nil {
                    try await Task.sleep(for: .seconds(12))
                } else if let window = self?.window.current, socket.windowID == window.id {
                    try await Task.sleep(until: window.deadline, clock: .continuous)
                }
                if !Task.isCancelled { self?.close(id) }
            } catch { /* Joined or disconnected. */ }
        }
        connection.start(queue: .global())
        Task { [weak self] in
            defer { self?.close(id) }
            do {
                let request = try await socket.request()
                guard self?.upgrade(request, socket: socket, id: id) == true else { return }
                while !socket.closing, self != nil {
                    if let windowID = socket.windowID {
                        let limit = self?.challenges[id] == nil ? 40 : 416
                        let data = try await socket.message(limit: limit)
                        try self?.pair(data, id: id, windowID: windowID.uuidString)
                    } else {
                        let data = try await socket.message(limit: 16 * 1024 * 1024)
                        try self?.handle(RepoWireCodec.decode(data), id: id)
                    }
                }
            } catch { /* Invalid frames and transport failures end only this socket. */ }
        }
    }

    private func upgrade(_ request: Upgrade, socket: WebSocket, id: UUID) -> Bool {
        guard sockets[id] === socket else { return false }
        if request.pairing, let current = window.current {
            pairingLog.notice("Pairing WebSocket accepted")
            socket.windowID = current.id
            socket.write(request.response())
            return true
        }
        let authorization = pairing.authorization(for: request.authorization)
        guard case .active(let device) = authorization else {
            let mark = authorization == .revoked && request.features.contains(Upgrade.revocation)
            close(id, sending: Upgrade.forbidden(revoked: mark))
            return false
        }
        socket.device = device
        socket.features = request.features
        socket.write(request.response(device: device))
        return true
    }

    private func pair(_ data: Data, id: UUID, windowID: String) throws {
        guard let current = window.current, current.id.uuidString == windowID else { throw LANError.pairing }
        if let attempt = challenges.removeValue(forKey: id) {
            let key: SymmetricKey
            do { key = try attempt.verify(data, fingerprint: identity.fingerprint) }
            catch {
                pairingLog.error("Pairing proof rejected")
                window.reject(current.id)
                if window.current == nil { closePairing() }
                throw error
            }
            guard window.current?.id == attempt.windowID, let issue else { throw LANError.pairing }
            closePairing(except: id)
            let link = try issue(attempt.name)
            pairingLog.notice("Pairing credential saved")
            guard let sealed = try AES.GCM.seal(Data(link.utf8), using: key).combined else {
                throw LANError.pairing
            }
            close(id, sending: WebSocket.frame(sealed))
        } else {
            let attempt = try PinPairing(window: current, hello: data)
            pairingLog.notice("Pairing challenge prepared")
            challenges[id] = attempt
            send(attempt.challenge, id: id)
        }
    }

    private func handle(_ message: SyncV1Msg, id: UUID) throws {
        guard let connection = sockets[id], let live else { return }
        if case .join(let join) = message, peers[id] == nil, join.senderId != local {
            // Recheck at join because several sockets can upgrade concurrently.
            guard let deviceID = connection.device, pairing.devices.contains(deviceID)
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
                endpoint: String(describing: connection.connection.endpoint), initiated: false, peered: true)
            finishHandshake(id)
            let firstConnection = !connectedDevices.contains(deviceID)
            peers[id] = (peer, deviceID, SyncState(), try live.fork())
            if firstConnection { pairing.seen(deviceID) }
            send(
                message: .peer(
                    .init(
                        senderId: local, targetId: join.senderId,
                        storageId: document, ephemeral: false)), id: id)
            report(to: id)
            flush()
            return
        }
        guard let peer = peers[id], pairing.devices.contains(peer.deviceID) else { throw LANError.protocolViolation }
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
        // Automerge can queue a change until a later frame supplies its dependencies.
        let branch = peer.staging
        try branch.merge(live)
        try branch.raw.receiveSyncMessage(state: peer.state, message: data)
        flush()
    }

    // A change from another socket can supply a missing dependency too.
    // Settle all newly unblocked changes before generating acknowledgments.
    private func settle(_ live: TodoDocument) {
        var advanced: Bool
        repeat {
            advanced = false
            for (id, peer) in peers {
                do {
                    let branch = peer.staging
                    try branch.merge(live)
                    guard branch.heads != live.heads else { continue }
                    _ = try branch.snapshot()
                    try storage.save(branch)
                    try live.merge(branch)
                    advanced = true
                } catch { close(id) }
            }
        } while advanced
    }

    func flush() {
        guard let live else { return }
        settle(live)
        for (id, peer) in peers {
            guard let data = peer.staging.raw.generateSyncMessage(state: peer.state) else { continue }
            send(message: .sync(.init(documentId: document, senderId: local,
                targetId: peer.info.peerId, sync_message: data)), id: id)
        }
    }

    private func send(message: SyncV1Msg, id: UUID) {
        guard let data = try? RepoWireCodec.encode(message) else { return }
        send(data, id: id)
    }

    private func send(_ data: Data, id: UUID) {
        guard data.count <= 16 * 1024 * 1024 else {
            close(id)
            return
        }
        sockets[id]?.write(WebSocket.frame(data))
        if sockets[id]?.closing == true { close(id) }
    }

    func setHealthy(_ value: Bool) {
        guard healthy != value else { return }
        healthy = value
        for id in peers.keys { report(to: id) }
    }

    private func report(to id: UUID) {
        guard sockets[id]?.features.contains(Upgrade.reminders) == true else { return }
        do { send(try RepoWireCodec.bridge(document: document, healthy: healthy), id: id) }
        catch { close(id) }
    }
}
