import AutomergeRepo
import CryptoKit
import Foundation
import KeychainInteraction
import Network
import Security
import Synchronization
import X509

enum LANError: Error { case identity, pairing, protocolViolation, disconnected, storage }

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

struct TLSIdentityStore {
    let identity: SecIdentity
    private let signingKey: SecKey
    let fingerprint: String
    let generatedIdentity: Bool
    let signingCheck: SigningCheck?

    struct SigningCheck: Sendable {
        let certificate: Data
        let tag: Data

        // Exercise Network.framework with the listener's live SecIdentity.
        // The child processes may have different Keychain access from the app.
        func verifyListener(port: UInt16) async throws {
            guard let endpoint = NWEndpoint.Port(rawValue: port) else { throw SigningFailure.listener }
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_tls_resumption_enabled(options, false)
            sec_protocol_options_set_verify_block(options, { [certificate] _, trust, complete in
                let peer = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(peer) as? [SecCertificate],
                    let leaf = chain.first else { return complete(false) }
                complete(SecCertificateCopyData(leaf) as Data == certificate)
            }, .global())
            let parameters = NWParameters(tls: tls)
            parameters.requiredInterfaceType = .loopback
            parameters.preferNoProxies = true
            let connection = NWConnection(host: "127.0.0.1", port: endpoint, using: parameters)
            let (ready, result) = AsyncStream<Void>.makeStream()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: result.yield(())
                case .failed, .cancelled: result.finish()
                default: break
                }
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(3))
                result.finish()
            }
            defer {
                timeout.cancel()
                connection.cancel()
                result.finish()
            }
            connection.start(queue: .global())
            for await _ in ready { return }
            throw SigningFailure.listener
        }

        private func privateKey() throws -> SecKey {
            guard let stored = SecCertificateCreateWithData(nil, certificate as CFData),
                let key = try matchingKey(for: stored, tag: tag)
            else { throw SigningFailure.missing }
            return key
        }

        @concurrent func checkPresence() async throws {
            _ = try privateKey()
        }

        func sign() throws {
            let key = try privateKey()
            let message = Data("Todos Sync signing access check".utf8)
            guard SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, nil) != nil
            else { throw SigningFailure.denied }
        }
    }

    func isUnlocked() throws -> Bool {
        var unlocked = false
        guard signingKeychainStatus(signingKey, &unlocked) == errSecSuccess else {
            throw SigningFailure.lookup
        }
        return unlocked
    }

    private static func matchingKey(for certificate: SecCertificate, tag: Data) throws -> SecKey? {
        guard let publicKey = SecCertificateCopyKey(certificate),
            let expected = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw LANError.identity }
        // A restored or recreated data directory can leave several keys under one tag.
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let keys = result as? [SecKey] else { throw LANError.identity }
        var unreadable = keys.isEmpty
        for key in keys {
            guard let candidate = SecKeyCopyPublicKey(key),
                let bytes = SecKeyCopyExternalRepresentation(candidate, nil) as Data?
            else {
                unreadable = true
                continue
            }
            if bytes == expected { return key }
        }
        guard !unreadable else { throw LANError.identity }
        return nil
    }

    init(directory: URL, ephemeral: Bool, tag: Data = Data("me.haroldmartin.TodosSync.tls".utf8),
        allowCreation: Bool = true
    ) throws {
        let file = directory.appendingPathComponent("certificate.der")
        let key: SecKey
        let certificate: SecCertificate
        if !ephemeral, FileManager.default.fileExists(atPath: file.path),
            let stored = SecCertificateCreateWithData(nil, try Data(contentsOf: file) as CFData),
            let matching = try Self.matchingKey(for: stored, tag: tag)
        {
            generatedIdentity = false
            key = matching
            certificate = stored
        } else {
            guard ephemeral || allowCreation else { throw SigningFailure.missing }
            generatedIdentity = true
            if !ephemeral, Bundle.main.bundleIdentifier == "me.haroldmartin.TodosSync",
                !defaultKeychainUnlocked() { throw SigningFailure.denied }
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                kSecPrivateKeyAttrs: [kSecAttrIsPermanent: !ephemeral, kSecAttrApplicationTag: tag, kSecAttrLabel: "Riso Todos Sync TLS"]
                    as [CFString: Any],
            ]
            guard let generated = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                throw LANError.identity
            }
            key = generated
            // Other identities can share the tag. Roll back only this key.
            var saved = false
            defer {
                if !ephemeral && !saved {
                    SecItemDelete([kSecClass: kSecClassKey, kSecValueRef: generated] as CFDictionary)
                }
            }
            let signer = try Certificate.PrivateKey(key)
            let name = try DistinguishedName { CommonName("Riso Todos Sync") }
            // The default serial initializer crashes under Thread Sanitizer on arm64.
            var serial = [UInt8](repeating: 0, count: 20)
            guard SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial) == errSecSuccess else {
                throw LANError.identity
            }
            let cert = try Certificate(
                version: .v3, serialNumber: .init(bytes: serial), publicKey: signer.publicKey,
                notValidBefore: Date().addingTimeInterval(-300),
                notValidAfter: Date().addingTimeInterval(315_360_000),
                issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(),
                issuerPrivateKey: signer)
            certificate = try SecCertificate.makeWithCertificate(cert)
            if !ephemeral { try (SecCertificateCopyData(certificate) as Data).write(to: file, options: .atomic) }
            saved = true
        }
        guard let identity = SecIdentityCreate(nil, certificate, key) else { throw LANError.identity }
        self.identity = identity
        signingKey = key
        let data = SecCertificateCopyData(certificate) as Data
        signingCheck = ephemeral ? nil : SigningCheck(certificate: data, tag: tag)
        fingerprint = hex(SHA256.hash(data: data))
    }
}

enum SigningFailure: LocalizedError {
    case missing, lookup, denied, singleUse, listener

    var errorDescription: String? {
        switch self {
        case .lookup: "Couldn’t check the Riso Todos Sync signing key. Check Keychain access and retry."
        case .listener: "Couldn’t verify the Mac’s TLS listener. Check Keychain access and retry."
        case .missing: "The Riso Todos Sync signing identity is missing. Restore it or choose Retry to create a new identity and pair devices again."
        case .denied: "Keychain couldn’t sign. Unlock your login keychain and retry. Choose Always Allow for automatic reconnections."
        case .singleUse: "Automatic signing failed. Allow works only once. Retry and choose Always Allow so your phone can reconnect."
        }
    }
}

// Only the cancellable authorization child should display Keychain UI.
// A TLS connection cannot wait on a dialog, even during a local probe.
public enum SigningProbe: String {
    case unlock = "--unlock-keychain"
    case authorize = "--authorize-signing"
    case unattended = "--verify-unattended-signing"

    static func prepareListenerProcess() -> Bool {
        disableKeychainPrompts()
    }

    public func exitCode(certificate: String) -> Int32 {
        if self == .unlock { return promptToUnlockKeychain() ? 0 : 1 }
        guard self == .authorize || disableKeychainPrompts(),
            let data = Data(base64Encoded: certificate) else { return 1 }
        let check = TLSIdentityStore.SigningCheck(certificate: data, tag: Data("me.haroldmartin.TodosSync.tls".utf8))
        do {
            try check.sign()
            return 0
        } catch SigningFailure.missing {
            if self == .authorize && !promptToUnlockKeychain() { return 1 }
            return 2
        } catch {
            return 1
        }
    }

    @AutomergeRepo func run(_ process: Process, certificate: Data) async throws {
        guard Bundle.main.bundleIdentifier == "me.haroldmartin.TodosSync",
            let executable = Bundle.main.executableURL else { throw SigningFailure.denied }
        process.executableURL = executable
        process.arguments = [rawValue, certificate.base64EncodedString()]
        let timeout = Task {
            guard self == .unattended else { return }
            try await Task.sleep(for: .seconds(10))
            if process.isRunning { process.terminate() }
        }
        defer { timeout.cancel() }
        let result: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { child in
                continuation.resume(returning: child.terminationReason == .exit ? child.terminationStatus : -1)
            }
            do { try process.run() }
            catch {
                process.terminationHandler = nil
                continuation.resume(returning: -1)
            }
        }
        switch result {
        case 0: return
        case 2: throw SigningFailure.missing
        case 1 where self == .unattended: throw SigningFailure.singleUse
        default: throw SigningFailure.denied
        }
    }
}

public final class PairingStore: Sendable {
    private let records = Mutex(Records())
    private let file: URL?

    // A malformed store must disable LAN access without replacing credentials.
    init() { file = nil }
    private struct Records: Codable, Sendable, Equatable {
        var version = 2
        var active: [String: String] = [:]
        var pending: [String: String]?
        var revoked: Set<String> = []
        var lastSeen: [String: Date]?

        func validate() throws {
            let credentials = active.merging(pending ?? [:]) { first, _ in first }
            let hashes = Set(credentials.values)
            guard version == 2, hashes.count == active.count + (pending?.count ?? 0), hashes.isDisjoint(with: revoked),
                credentials.keys.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) } }),
                hashes.union(revoked).allSatisfy({ digest in
                    digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                })
            else { throw LANError.storage }
        }
    }

    enum Authorization: Equatable {
        case active(String), revoked, unknown
    }

    public var devices: [String] { records.withLock { $0.active.keys.sorted() } }
    var hasPending: Bool { records.withLock { $0.pending?.isEmpty == false } }
    var hasCredentials: Bool { records.withLock { !$0.active.isEmpty || $0.pending?.isEmpty == false } }

    public init(directory: URL) throws {
        let file = directory.appendingPathComponent("devices.json")
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let loaded = try Self.decode(Data(contentsOf: file)).records
        records.withLock { $0 = loaded }
    }

    public static func isValid(_ data: Data) -> Bool {
        (try? decode(data)) != nil
    }

    private static func decode(_ bytes: Data) throws -> (records: Records, legacy: Bool) {
        let decoder = JSONDecoder()
        var loaded = Records()
        if let legacy = try? decoder.decode([String: String].self, from: bytes) {
            loaded.active = legacy
            try loaded.validate()
            return (loaded, true)
        }
        loaded = try decoder.decode(Records.self, from: bytes)
        try loaded.validate()
        return (loaded, false)
    }

    // A v1 omission might be a revoked credential or one added only in
    // Riso. Keep it offline until the user confirms it on this Mac.
    public enum MigrationPolicy {
        case reconcile, importActive, deferredImport, explicitRevocationsOnly, pause
    }

    public static func honorRevocations(
        in directory: URL, from previous: URL, policy: MigrationPolicy = .reconcile
    ) throws {
        let current: PairingStore
        do {
            current = try PairingStore(directory: directory)
        } catch is DecodingError {
            return
        } catch LANError.storage {
            return
        }
        let file = previous.appendingPathComponent("devices.json")
        let source = try? decode(Data(contentsOf: file))
        // Phones paired since the migration cannot appear in an archived
        // v1 store. Only explicit revocations can remove their access.
        if policy == .deferredImport && source == nil { throw LANError.storage }
        if policy == .explicitRevocationsOnly && source?.records.revoked.isEmpty == true { return }
        try current.modify { records in
            for (id, digest) in records.active {
                if source?.records.revoked.contains(digest) == true {
                    records.active[id] = nil
                    records.revoked.insert(digest)
                    records.lastSeen?[id] = nil
                } else if policy == .pause || source == nil ||
                    (policy != .deferredImport && source?.legacy == true && source?.records.active[id] != digest) {
                    records.active[id] = nil
                    records.pending = records.pending ?? [:]
                    records.pending?[id] = digest
                }
            }
            for (id, digest) in records.pending ?? [:] where source?.records.revoked.contains(digest) == true {
                records.pending?[id] = nil
                records.lastSeen?[id] = nil
                records.revoked.insert(digest)
            }
            guard policy == .importActive || policy == .deferredImport, let source else { return }
            records.revoked.formUnion(source.records.revoked)
            var known = records.revoked.union(records.active.values)
            if let pending = records.pending { known.formUnion(pending.values) }
            for (id, digest) in source.records.active where records.active[id] == nil &&
                records.pending?[id] == nil && !known.contains(digest) {
                records.active[id] = digest
            }
        }
    }

    public func restore(_ id: String) throws {
        try modify { records in
            guard let digest = records.pending?.removeValue(forKey: id) else { throw LANError.pairing }
            records.active[id] = digest
        }
    }

    func devices(connected: Set<String>) -> [PairedDevice] {
        records.withLock { records in
            let ids = Set(records.active.keys).union((records.pending ?? [:]).keys)
            return ids.sorted().map {
                PairedDevice(id: $0, connected: connected.contains($0), lastSeen: records.lastSeen?[$0],
                    needsApproval: records.pending?[$0] != nil)
            }
        }
    }

    func seen(_ id: String) {
        records.withLock { records in
            guard let file, records.active[id] != nil else { return }
            if records.lastSeen == nil { records.lastSeen = [:] }
            records.lastSeen?[id] = Date()
            // Best effort metadata. Never make sync depend on updating the display timestamp.
            try? JSONEncoder().encode(records).write(to: file, options: .atomic)
        }
    }

    func issue(name: String = "CLI") throws -> String {
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }
        let label = name.prefix(40).filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        let device = (label.isEmpty ? "Phone" : label) + "-" + UUID().uuidString.prefix(8)
        try update(String(device), hex(SHA256.hash(data: Data(token.utf8))))
        return token
    }

    func update(_ id: String, _ hash: String?) throws {
        try modify { updated in
            if let hash {
                guard updated.active[id] == nil else { throw LANError.pairing }
                updated.active[id] = hash
            } else if let retired = updated.active.removeValue(forKey: id) ?? updated.pending?.removeValue(forKey: id) {
                updated.revoked.insert(retired)
                updated.lastSeen?[id] = nil
            }
        }
    }

    private func modify(_ edit: (inout Records) throws -> Void) throws {
        try records.withLock { records in
            guard let file else { throw LANError.storage }
            var updated = records
            try edit(&updated)
            guard updated != records else { return }
            try updated.validate()
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            records = updated
        }
    }

    func authorization(for header: String?) -> Authorization {
        guard let header, header.hasPrefix("Bearer ") else { return .unknown }
        let hash = hex(SHA256.hash(data: Data(header.dropFirst(7).utf8)))
        return records.withLock { records in
            if let id = records.active.first(where: { $0.value == hash })?.key { return .active(id) }
            return records.revoked.contains(hash) ? .revoked : .unknown
        }
    }

    func deviceID(for header: String?) -> String? {
        guard case .active(let id) = authorization(for: header) else { return nil }
        return id
    }
}
