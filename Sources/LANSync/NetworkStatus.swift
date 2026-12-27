import Darwin
import Foundation
import SystemConfiguration

public struct PairedDevice: Identifiable, Equatable, Sendable {
    public let id: String
    public let connected: Bool
    public let lastSeen: Date?
    public let needsApproval: Bool

    public var name: String {
        // PairingStore adds a random eight-character suffix to distinguish credentials.
        guard id.count > 9, id.dropLast(8).last == "-", id.suffix(8).allSatisfy(\.isHexDigit) else { return id }
        return String(id.dropLast(9))
    }
}

public struct NetworkStatus: Equatable, Sendable {
    public let port: UInt16?
    public let devices: [PairedDevice]
    public enum PairingAccess: Equatable, Sendable {
        case idle, checking, failed(String, canReplaceIdentity: Bool = false)

        static func failure(_ error: Error) -> Self {
            .failed(error.localizedDescription, canReplaceIdentity: error as? SigningFailure == .missing)
        }
    }
    public let canRetryIdentity: Bool
    public let pairingAccess: PairingAccess
    public let pin: String?
    public let seconds: Int
    public let message: String?
    public let storageFailure: String?
    public static let capabilities = [Upgrade.reminders, Upgrade.revocation]
}

public struct ManualAddress: Hashable, Sendable {
    public let network: String
    public let address: String

    static func endpoint(interface: String, host: String, port: UInt16) -> ManualAddress? {
        guard !host.contains("%"), host != "0.0.0.0", host != "::", host != "::1",
            !host.hasPrefix("127."), !host.hasPrefix("169.254.") else { return nil }
        let ipv6 = host.contains(":")
        if ipv6, let first = UInt16(host.prefix(while: { $0 != ":" }), radix: 16),
            first & 0xffc0 == 0xfe80 { return nil }
        let vpn = ["utun", "tun", "ipsec", "ppp", "wg", "tailscale"].contains { interface.hasPrefix($0) }
        guard vpn || interface.hasPrefix("en") || interface.hasPrefix("bridge") else { return nil }
        let literal = ipv6 ? "[\(host)]" : host
        return ManualAddress(network: vpn ? "VPN" : "Local network", address: "\(literal):\(port)")
    }

    public static func current(port: UInt16) -> [ManualAddress] {
        var result: [ManualAddress] = []
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? {
            result.append(ManualAddress(network: "Local network", address: "\(name).local:\(port)"))
        }
        var start: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&start) == 0, let start else { return result }
        defer { freeifaddrs(start) }
        var current: UnsafeMutablePointer<ifaddrs>? = start
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.ifa_addr,
                [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                nil, 0, NI_NUMERICHOST) == 0,
                let endpoint = endpoint(interface: String(cString: entry.ifa_name),
                    host: String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self),
                    port: port),
                !result.contains(endpoint) else { continue }
            result.append(endpoint)
        }
        return result.sorted { $0.network < $1.network }
    }
}
