# Todos Sync LAN protocol

The Mac advertises `_todos-sync._tcp.local.` at a dynamically assigned port. TXT entries are `version=1`, `name` (host display name) and `fp` (first 12 lowercase hex characters of the certificate fingerprint). Treat discovery as an address hint. Android can use NsdManager.

The menu generates one credential per device. Scan the QR or transfer the link privately.

```text
todos-sync://pair?fingerprint=<64-hex>&secret=<64-hex>&document=automerge:<base58check-id>
```

1. Dial `wss://<resolved-address>:<port>/`. Check validity and pin the complete SHA-256 digest of the leaf certificate DER before sending the HTTP upgrade. The Mac uses a self-signed P-256 key pair.
2. Include `Authorization: Bearer <secret>` on upgrade. The host stores only SHA-256 hashes of the random 256-bit secrets. Use secure local storage on mobile.
3. Exchange one binary CBOR map per WebSocket message, up to 16 MiB. No additional length prefix. Use a unique senderId per live peer and the bare document ID on the wire.
4. Send `join` with senderId and supportedProtocolVersions (array containing string 1 or the scalar string 1). The host responds with `peer`, senderId, targetId, selectedProtocolVersion (string 1) and peerMetadata. Metadata includes storageId and isEphemeral.
5. Exchange automerge-repo v1 `request` and `sync` messages with senderId, targetId, documentId and data (Automerge binary sync message as CBOR bytes). The host can initiate sync immediately after peering. Use a separate sync state per connection and document. Only the paired document is served. Reconnect with a fresh join after disconnect.

The host accepts up to 16 established peers, with at most four per pairing credential across all sender IDs. The upgrade response includes the non-secret device ID in `X-Todos-Sync-Device`. Excess connections close before peering. Disconnecting releases capacity. A reconnect using the same sender ID and credential replaces the old connection, even at capacity. Pending handshakes have separate limits of 16 overall and four per IPv4 address or IPv6 /64. The oldest unauthenticated socket in the saturated group is evicted. If all candidates have authenticated, the new arrival is rejected. The upgrade deadline is three seconds, with up to 15 seconds total to join.

The Kotlin peer uses automerge-java 0.0.9 Repo and WebSocketDialer. Its in-memory two-repo test records actual frames in `Tests/LANSyncTests/Fixtures`. See [schema](SCHEMA.md) for operations.
