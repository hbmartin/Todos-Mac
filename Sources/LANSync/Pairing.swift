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

    init(directory: URL, ephemeral: Bool) throws {
        let file = directory.appendingPathComponent("certificate.der")
        let tag = Data("com.hbmartin.TodosSync.tls".utf8)
        let key: SecKey
        let certificate: SecCertificate
        if !ephemeral && FileManager.default.fileExists(atPath: file.path) {
            let query: [CFString: Any] = [
                kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
                kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecReturnRef: true,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                let result, let stored = SecCertificateCreateWithData(nil, try Data(contentsOf: file) as CFData)
            else { throw LANError.identity }
            key = result as! SecKey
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

    func issue() throws -> String {
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }
        try update(String(UUID().uuidString.prefix(8)), hex(SHA256.hash(data: Data(token.utf8))))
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
