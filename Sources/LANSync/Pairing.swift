import CryptoKit
import Foundation
import Security
import X509

enum LANError: Error { case identity, pairing, protocolViolation, disconnected, storage }

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

struct TLSIdentityStore {
    let identity: SecIdentity
    let fingerprint: String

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
            key = matching
            certificate = stored
        } else {
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                kSecPrivateKeyAttrs: [kSecAttrIsPermanent: !ephemeral, kSecAttrApplicationTag: tag]
                    as [CFString: Any],
            ]
            guard let generated = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                throw LANError.identity
            }
            key = generated
            let signer = try Certificate.PrivateKey(key)
            let name = try DistinguishedName { CommonName("Todos Sync") }
            let cert = try Certificate(
                version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
                notValidBefore: Date().addingTimeInterval(-300),
                notValidAfter: Date().addingTimeInterval(315_360_000),
                issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(),
                issuerPrivateKey: signer)
            certificate = try SecCertificate.makeWithCertificate(cert)
            if !ephemeral { try (SecCertificateCopyData(certificate) as Data).write(to: file, options: .atomic) }
        }
        guard let identity = SecIdentityCreate(nil, certificate, key) else { throw LANError.identity }
        self.identity = identity
        fingerprint = hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }
}

public final class PairingStore: @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private var hashes: [String: String]
    public var devices: [String] { lock.withLock { hashes.keys.sorted() } }

    public init(directory: URL) throws {
        file = directory.appendingPathComponent("devices.json")
        hashes =
            FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file)) : [:]
    }

    func issue(name: String = "CLI") throws -> String {
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }
        let label = name.prefix(40).filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        let device = (label.isEmpty ? "Phone" : label) + "-" + UUID().uuidString.prefix(8)
        try update(String(device), hex(SHA256.hash(data: Data(token.utf8))))
        return token
    }

    func update(_ id: String, _ hash: String?) throws {
        try lock.withLock {
            var updated = hashes
            updated[id] = hash
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            hashes = updated
        }
    }

    func deviceID(for header: String?) -> String? {
        guard let header, header.hasPrefix("Bearer ") else { return nil }
        let hash = hex(SHA256.hash(data: Data(header.dropFirst(7).utf8)))
        return lock.withLock { hashes.first { $0.value == hash }?.key }
    }
}
