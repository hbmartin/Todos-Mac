import AutomergeRepo
import Foundation
import PotentCBOR

enum RepoWireCodec {
    static func bridge(document: String, healthy: Bool) throws -> Data {
        try CBOREncoder().encode([
            "type": "todos-bridge-v1", "documentId": document,
            "state": healthy ? "healthy" : "attention",
        ])
    }

    static func decode(_ bytes: Data) throws -> SyncV1Msg {
        let map = try CBORSerialization.cbor(from: bytes)
        guard let type = map["type"]?.utf8StringValue, let sender = map["senderId"]?.utf8StringValue,
            !sender.isEmpty
        else { throw LANError.protocolViolation }
        if type == "join" {
            let versions = map["supportedProtocolVersions"]
            guard versions?.utf8StringValue == "1" || versions?.arrayValue?.contains("1") == true else {
                throw LANError.protocolViolation
            }
            let metadata = PeerMetadata(
                storageId: map["peerMetadata"]?["storageId"]?.utf8StringValue,
                isEphemeral: map["peerMetadata"]?["isEphemeral"]?.booleanValue ?? true)
            return .join(.init(senderId: sender, metadata: metadata))
        }
        if type == "leave" { return .leave(.init(senderId: sender)) }
        guard let target = map["targetId"]?.utf8StringValue else { throw LANError.protocolViolation }
        if type == "peer", map["selectedProtocolVersion"] == "1" {
            return .peer(.init(senderId: sender, targetId: target, storageId: nil))
        }
        guard let id = map["documentId"]?.utf8StringValue else { throw LANError.protocolViolation }
        if type == "doc-unavailable" {
            return .unavailable(.init(documentId: id, senderId: sender, targetId: target))
        }
        guard let data = map["data"]?.bytesStringValue else { throw LANError.protocolViolation }
        switch type {
        case "request":
            return .request(.init(documentId: id, senderId: sender, targetId: target, sync_message: data))
        case "sync": return .sync(.init(documentId: id, senderId: sender, targetId: target, sync_message: data))
        default: return .unknown(bytes)
        }
    }

    static func encode(_ message: SyncV1Msg) throws -> Data {
        let encoder = CBOREncoder()
        switch message {
        case .join(let join): return try encoder.encode(join)
        case .peer(let peer): return try encoder.encode(peer)
        case .sync(let sync): return try encoder.encode(sync)
        case .request(let request): return try encoder.encode(request)
        case .unavailable(let unavailable): return try encoder.encode(unavailable)
        case .leave(let leave): return try encoder.encode(leave)
        default: throw LANError.protocolViolation
        }
    }
}
