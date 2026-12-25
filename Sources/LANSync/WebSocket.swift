import AutomergeRepo
import CryptoKit
import Foundation
import Network
import os

struct Upgrade {
    static let reminders = "reminders-v1"
    static let revocation = "revocation-v1"
    let features: [String]
    let authorization: String?
    let pairing: Bool
    private let accept: String

    init(_ bytes: Data) throws {
        guard let text = String(data: bytes, encoding: .ascii) else { throw LANError.protocolViolation }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "GET / HTTP/1.1" else { throw LANError.protocolViolation }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty,
                parts[0].allSatisfy({ !$0.isWhitespace }) else { throw LANError.protocolViolation }
            let name = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if name == "x-todos-features" || name == "connection" {
                fields[name, default: ""] += "," + value
            } else if fields.updateValue(value, forKey: name) != nil {
                throw LANError.protocolViolation
            }
        }
        func tokens(_ name: String) -> [String] {
            (fields[name] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard fields["host"]?.isEmpty == false, fields["upgrade"]?.lowercased() == "websocket",
            tokens("connection").contains(where: { $0.lowercased() == "upgrade" }),
            fields["sec-websocket-version"] == "13", fields["transfer-encoding"] == nil,
            fields["content-length"] ?? "0" == "0",
            let key = fields["sec-websocket-key"], Data(base64Encoded: key)?.count == 16
        else { throw LANError.protocolViolation }
        // RFC 6455 section 4.2.2. TLS authenticates the server.
        let challenge = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
        authorization = fields["authorization"]
        pairing = fields["x-todos-pair"] == "1" && authorization == nil
        let requested = tokens("x-todos-features")
        features = [Self.reminders, Self.revocation].filter(requested.contains)
    }

    func response(device: String? = nil) -> Data {
        var lines = ["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade",
                     "Sec-WebSocket-Accept: " + accept]
        if let device {
            lines.append("X-Todos-Sync-Device: " + device)
            if !features.isEmpty { lines.append("X-Todos-Features: " + features.joined(separator: ",")) }
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    static func forbidden(revoked: Bool) -> Data {
        let marker = revoked ? "X-Todos-Revoked: 1\r\n" : ""
        return Data("HTTP/1.1 403 Forbidden\r\n\(marker)Content-Length: 0\r\n\r\n".utf8)
    }
}

// Network's WebSocket rejection is always an unmarked 400. Keep TLS on
// NWConnection and process the HTTP upgrade and binary frames on one stream.
@AutomergeRepo final class WebSocket {
    let connection: NWConnection
    nonisolated private static let chunkSize = 65536
    private var buffer = Data()
    var device: String?
    var features: [String] = []
    var windowID: UUID?
    var closing = false
    private let pending = OSAllocatedUnfairLock(initialState: (bytes: 0, frames: 0))

    init(_ connection: NWConnection) { self.connection = connection }

    private func fill() async throws {
        let chunk: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? LANError.disconnected)
                }
            }
        }
        guard !closing else { throw LANError.disconnected }
        buffer.append(chunk)
    }

    func request() async throws -> Upgrade {
        let end = Data("\r\n\r\n".utf8)
        while buffer.count < 16384 {
            try await fill()
            if let range = buffer.range(of: end) {
                guard range.lowerBound <= 16384 else { break }
                let request = try Upgrade(buffer[..<range.lowerBound])
                Self.consume(range.upperBound, from: &buffer)
                return request
            }
        }
        throw LANError.protocolViolation
    }

    // Data.removeFirst advances the slice without releasing its prefix.
    // Compact once per chunk at most, even for bursts of tiny frames.
    nonisolated static func consume(_ size: Int, from buffer: inout Data) {
        if size == buffer.count {
            buffer = Data()
        } else {
            buffer.removeFirst(size)
            if buffer.startIndex >= chunkSize { buffer = Data(buffer) }
        }
    }

    private func read(_ size: Int) async throws -> Data {
        while buffer.count < size { try await fill() }
        defer { Self.consume(size, from: &buffer) }
        return buffer.prefix(size)
    }

    func message(limit: Int) async throws -> Data {
        var result = Data()
        var fragmented = false
        while !closing {
            let header = try await read(2)
            let first = header.first!
            let opcode = first & 15
            let final = first & 128 != 0
            let length = header.last! & 127
            guard first & 112 == 0, header.last! & 128 != 0,
                opcode == (fragmented ? 0 : 2) || (8...10).contains(opcode),
                opcode < 8 || (final && length <= 125)
            else { throw LANError.protocolViolation }
            var count = UInt64(length)
            if length >= 126 {
                let bytes = try await read(length == 126 ? 2 : 8)
                count = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard count >= (length == 126 ? 126 : 65536) else { throw LANError.protocolViolation }
            }
            guard opcode >= 8 || count <= UInt64(limit - result.count) else { throw LANError.protocolViolation }
            let mask = Array(try await read(4))
            var payload = try await read(Int(count))
            payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for index in bytes.indices { bytes[index] ^= mask[index % 4] }
            }
            switch opcode {
            case 8:
                guard count != 1 else { throw LANError.protocolViolation }
                write(Self.frame(Data(), opcode: 8), final: true)
                throw LANError.disconnected
            case 9: write(Self.frame(payload, opcode: 10))
            case 10: continue
            default:
                result.append(payload)
                if final { return result }
                fragmented = true
            }
        }
        throw LANError.disconnected
    }

    static func frame(_ payload: Data, opcode: UInt8 = 2) -> Data {
        var bytes = Data([128 | opcode])
        switch payload.count {
        case 0..<126: bytes.append(UInt8(payload.count))
        case 126...65535:
            bytes.append(126)
            bytes.append(contentsOf: withUnsafeBytes(of: UInt16(payload.count).bigEndian, Array.init))
        default:
            bytes.append(127)
            bytes.append(contentsOf: withUnsafeBytes(of: UInt64(payload.count).bigEndian, Array.init))
        }
        bytes.append(payload)
        return bytes
    }

    func write(_ bytes: Data, final: Bool = false) {
        guard !closing else { return }
        let count = bytes.count
        let accepted = pending.withLock { queue in
            guard final || (queue.frames < 256 && queue.bytes + count <= 32 * 1024 * 1024) else {
                return false
            }
            queue.bytes += count
            queue.frames += 1
            return true
        }
        guard accepted else {
            closing = true
            connection.cancel()
            return
        }
        closing = final
        connection.send(content: bytes, completion: .contentProcessed { [pending, connection] error in
            // Buffered reads can keep the repo actor busy across many sends.
            // Release capacity immediately on the network callback queue.
            pending.withLock { queue in
                queue.bytes -= count
                queue.frames -= 1
            }
            if final || error != nil { connection.cancel() }
        })
        if final {
            Task { [connection] in
                try? await Task.sleep(for: .seconds(1))
                connection.cancel()
            }
        }
    }
}
