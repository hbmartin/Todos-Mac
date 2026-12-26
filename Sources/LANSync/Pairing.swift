import CryptoKit
import Foundation
import Security
import Synchronization
import X509

enum LANError: Error { case identity, pairing, protocolViolation, disconnected, storage }

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

struct TLSIdentityStore {
    let identity: SecIdentity
    let fingerprint: String
    let generatedIdentity: Bool

    // Resolve the persistent key off the repo actor. Keychain UI may wait
    // for user input, so do this before starting the PIN window.
    struct SigningCheck: Sendable {
        let certificate: Data
        let tag: Data

        @concurrent func run() async throws {
            let message = Data("Todos Sync TLS signing check".utf8)
            guard let stored = SecCertificateCreateWithData(nil, certificate as CFData),
                let key = try matchingKey(for: stored, tag: tag),
                SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, nil) != nil
            else {
                throw NSError(domain: "TodosSync.LAN", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Couldn’t sign with the Todos Sync key. Check Keychain access and try pairing again."
                ])
            }
        }
    }

    let signingCheck: SigningCheck?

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

    init(directory: URL, ephemeral: Bool, tag: Data = Data("com.hbmartin.TodosSync.tls".utf8)) throws {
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
            generatedIdentity = true
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                kSecPrivateKeyAttrs: [kSecAttrIsPermanent: !ephemeral, kSecAttrApplicationTag: tag, kSecAttrLabel: "Todos Sync TLS"]
                    as [CFString: Any],
            ]
            guard let generated = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                throw LANError.identity
            }
            key = generated
            let signer = try Certificate.PrivateKey(key)
            let name = try DistinguishedName { CommonName("Todos Sync") }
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
        }
        guard let identity = SecIdentityCreate(nil, certificate, key) else { throw LANError.identity }
        self.identity = identity
        signingCheck = ephemeral ? nil : SigningCheck(certificate: SecCertificateCopyData(certificate) as Data, tag: tag)
        fingerprint = hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }
}

public final class PairingStore: Sendable {
    private let records = Mutex(Records())
    private let file: URL?

    // A malformed store must disable LAN access without replacing credentials.
    init() { file = nil }
    private struct Records: Codable, Sendable {
        var version = 2
        var active: [String: String] = [:]
        var revoked: Set<String> = []
        var lastSeen: [String: Date]?

        func validate() throws {
            let hashes = Set(active.values)
            guard version == 2, hashes.count == active.count, hashes.isDisjoint(with: revoked),
                active.keys.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) } }),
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

    public init(directory: URL) throws {
        let file = directory.appendingPathComponent("devices.json")
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let bytes = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        var loaded = Records()
        if let legacy = try? decoder.decode([String: String].self, from: bytes) {
            loaded.active = legacy
        } else {
            loaded = try decoder.decode(Records.self, from: bytes)
        }
        try loaded.validate()
        records.withLock { $0 = loaded }
    }

    func devices(connected: Set<String>) -> [PairedDevice] {
        records.withLock { records in
            records.active.keys.sorted().map {
                PairedDevice(id: $0, connected: connected.contains($0), lastSeen: records.lastSeen?[$0])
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
        try records.withLock { records in
            guard let file else { throw LANError.storage }
            var updated = records
            if let hash {
                guard updated.active[id] == nil else { throw LANError.pairing }
                updated.active[id] = hash
            } else if let retired = updated.active.removeValue(forKey: id) {
                updated.revoked.insert(retired)
                updated.lastSeen?[id] = nil
            } else {
                return
            }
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
