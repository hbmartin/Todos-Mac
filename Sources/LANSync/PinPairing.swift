import CryptoKit
import Foundation
import OpenSSL
import Synchronization

// A replacement window invalidates every earlier challenge.
final class PairingWindow: Sendable {
    struct Window: Sendable {
        let id = UUID()
        let pin: String
        let deadline: ContinuousClock.Instant

        init(code: Int = Int.random(in: 0..<1_000_000), now: ContinuousClock.Instant = .now) {
            pin = String(format: "%06d", code)
            deadline = now.advanced(by: .seconds(120))
        }
        var failures = 0
    }
    private let window = Mutex<Window?>(nil)

    var current: Window? {
        window.withLock { window in
            if let current = window, current.deadline <= .now { window = nil }
            return window
        }
    }

    func open(now: ContinuousClock.Instant = .now) { window.withLock { $0 = Window(now: now) } }
    func close() { window.withLock { $0 = nil } }
    func reject(_ id: UUID) {
        window.withLock { window in
            guard window?.id == id else { return }
            window?.failures += 1
            if window?.failures == 3 { window = nil }
        }
    }
}

// SRP-6a, RFC 5054 Appendix A (3072 bits, g=5). The modulus is RFC 3526
// group 15. All integers on the wire and in hashes are padded to 384 bytes.
private final class Group {
    let context: OpaquePointer
    let modulus: OpaquePointer
    init() throws {
        guard let context = BN_CTX_secure_new() else { throw LANError.pairing }
        BN_CTX_start(context)
        guard let n = BN_CTX_get(context), BN_get_rfc3526_prime_3072(n) != nil else {
            BN_CTX_free(context)
            throw LANError.pairing
        }
        self.context = context
        modulus = n
    }
    deinit {
        BN_CTX_end(context)
        BN_CTX_free(context)
    }

    func number(_ data: Data = Data()) throws -> OpaquePointer {
        guard let value = BN_CTX_get(context) else { throw LANError.pairing }
        if !data.isEmpty {
            let success = data.withUnsafeBytes {
                BN_bin2bn($0.bindMemory(to: UInt8.self).baseAddress, Int32(data.count), value) != nil
            }
            guard success else { throw LANError.pairing }
        }
        return value
    }

    func padded(_ value: OpaquePointer) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 384)
        guard BN_bn2binpad(value, &bytes, 384) == 384 else { throw LANError.pairing }
        return Data(bytes)
    }

    func power(_ base: OpaquePointer, _ exponent: OpaquePointer) throws -> OpaquePointer {
        let result = try number()
        guard BN_mod_exp_mont_consttime(result, base, exponent, modulus, context, nil) == 1 else {
            throw LANError.pairing
        }
        return result
    }
}

private func digest(_ bytes: Data) -> Data { Data(CryptoKit.SHA256.hash(data: bytes)) }

struct PinPairing {
    let windowID: UUID
    let name: String
    let challenge: Data
    private let group: Group
    private let verifier: OpaquePointer
    private let secret: OpaquePointer

    init(window: PairingWindow.Window, hello: Data) throws {
        guard (1...40).contains(hello.count), let name = String(data: hello, encoding: .ascii),
            name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        else { throw LANError.pairing }
        self.name = name
        windowID = window.id
        let group = try Group()
        self.group = group
        let g = try group.number(Data([5]))
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let x = try group.number(digest(salt + digest(Data("TodosSync:\(window.pin)".utf8))))
        let k = try group.number(digest(group.padded(group.modulus) + group.padded(g)))
        verifier = try group.power(g, x)
        secret = try group.number(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        let gb = try group.power(g, secret)
        let b = try group.number()
        guard BN_mod_mul(b, k, verifier, group.modulus, group.context) == 1,
            BN_mod_add(b, b, gb, group.modulus, group.context) == 1
        else { throw LANError.pairing }
        challenge = try salt + group.padded(b)
    }

    func verify(_ response: Data, fingerprint: String) throws -> SymmetricKey {
        guard response.count == 416 else { throw LANError.pairing }
        let client = response.prefix(384)
        let a = try group.number(client)
        guard BN_num_bits(a) > 1, BN_cmp(a, group.modulus) < 0 else { throw LANError.pairing }
        let u = try group.number(digest(client + challenge.suffix(384)))
        let base = try group.power(verifier, u)
        guard BN_mod_mul(base, base, a, group.modulus, group.context) == 1 else { throw LANError.pairing }
        let shared = try group.padded(group.power(base, secret))
        let transcript = digest(challenge + client + Data((fingerprint + name).utf8))
        func derive(_ label: String) -> SymmetricKey {
            HKDF<CryptoKit.SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared),
                salt: transcript, info: Data(label.utf8), outputByteCount: 32)
        }
        guard CryptoKit.HMAC<CryptoKit.SHA256>.isValidAuthenticationCode(
            response.suffix(32), authenticating: transcript, using: derive("TodosSync proof"))
        else { throw LANError.pairing }
        return derive("TodosSync link")
    }
}
