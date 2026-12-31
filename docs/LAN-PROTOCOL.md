# Riso Todos Sync LAN protocol

The service type, link scheme, headers and `TodosSync` strings below predate the app's current name. They are part of the protocol, so peers must use them exactly as written.

The Mac advertises `_todos-sync._tcp.local.` on TCP 47321 by default, advertising the actual bound port. TXT entries are `version=1`, `name` (host display name) and `fp` (first 12 lowercase hex characters of the certificate fingerprint). Treat discovery as an address hint. Android can use NsdManager.

## PIN exchange

Pair device opens one two-minute window. Connect using a fresh TLS context, retain the actual leaf DER and send `X-Todos-Pair: 1` without authorization. This connection only accepts pairing frames. A successful proof consumes the window. Three failed proofs across sockets close it. Cancel and reopening invalidate all older challenges.

Use binary WebSocket messages and SHA-256 throughout. SRP-6a uses RFC 5054 Appendix A's 3072-bit group with generator 5. Integers are unsigned big-endian padded to 384 bytes. The identity is ASCII `TodosSync` and the password is exactly six ASCII digits, including leading zeros.

1. Client sends the device name (1–40 ASCII letters, digits or hyphens). Server returns a fresh 16-byte salt followed by SRP public B.
2. Client generates fresh public A. Both sides compute SRP shared S and transcript hash T = SHA256(salt || B || A || lowercase hex SHA256(leaf DER) || device name). Derive two 32-byte keys using HKDF-SHA256 with IKM S, salt T and UTF-8 info `TodosSync proof` and `TodosSync link`.
3. Client sends A followed by HMAC-SHA256(proof key, T). On verification the server returns the UTF-8 pairing link encrypted using AES-256-GCM with the link key, encoded as 12-byte nonce, ciphertext and 16-byte tag.
4. Authenticate the response and compare the link fingerprint to the TLS leaf before saving. Reconnect using normal pinned TLS. The CLI can also import this link directly.

## Authenticated sync

```text
todos-sync://pair?fingerprint=<64-hex>&secret=<64-hex>&document=automerge:<base58check-id>&port=<port>
```

1. Dial `wss://<resolved-address>:<port>/`. Check validity and pin the complete SHA-256 digest of the leaf certificate DER before sending the HTTP upgrade. The Mac uses a self-signed P-256 key pair.
2. Include `Authorization: Bearer <secret>` on upgrade. The host stores only SHA-256 hashes of the random 256-bit secrets. Use secure local storage on mobile.
3. Exchange one binary CBOR map per WebSocket message, up to 16 MiB. No additional length prefix. Use a unique senderId per live peer and the bare document ID on the wire.
4. Send `join` with senderId and supportedProtocolVersions (array containing string 1 or the scalar string 1). The host responds with `peer`, senderId, targetId, selectedProtocolVersion (string 1) and peerMetadata. Metadata includes storageId and isEphemeral.
5. Exchange automerge-repo v1 `request` and `sync` messages with senderId, targetId, documentId and data (Automerge binary sync message as CBOR bytes). The host can initiate sync immediately after peering. Use a separate sync state per connection and document. Only the paired document is served. Reconnect with a fresh join after disconnect.

The host accepts up to 16 established peers, with at most four per pairing credential across all sender IDs. The upgrade response includes the non-secret device ID in `X-Todos-Sync-Device`. Excess connections close before peering. Disconnecting releases capacity. A reconnect using the same sender ID and credential replaces the old connection, even at capacity. Pending handshakes have separate limits of 16 overall and four per address. Each IPv6 /64 is limited to eight pending sockets. At capacity a source may replace its own oldest unauthenticated handshake. If the source has no eligible handshake, it can replace the oldest unauthenticated handshake at least one second old in the narrowest full pool (address, /64, or global). The normal upgrade deadline is three seconds, with up to 15 seconds total to join.

Before showing the PIN or starting its countdown, the Mac checks that the login Keychain can sign with the listener’s key. A separate invocation of the same signed executable verifies unattended signing with prompts disabled. One-time approval is insufficient because pairing and subsequent sync connections require separate TLS signatures. A failed check offers Retry and keeps pairing closed.

Swift tests decode recorded peer frames in `Tests/LANSyncTests/Fixtures`. See [schema](SCHEMA.md) for operations.

Track heads in each incoming request or sync for the paired document. The first byte is 0x42 or 0x43, followed by an unsigned LEB128 count and that many 32-byte hashes. Report synced only on exact set equality with local heads. Forget remote heads on disconnect.

## Android v1 capabilities

On the authenticated upgrade send `X-Todos-Features: reminders-v1,revocation-v1`. Header names are case insensitive. The Mac trims comma-separated values and returns one header containing the intersection of exact lowercase tokens. It omits the header for legacy clients and empty intersections. The flags apply only to this socket. Android requires both, while older CLI peers can still sync.

Each connection stages incoming changes across messages, including changes waiting for dependencies. The Mac validates and atomically checkpoints the resulting document before publishing its heads. If that write fails the socket closes. Reconnect with fresh sync state and retain pending local edits.

### Reminders health

With `reminders-v1`, the next binary CBOR map after `peer` has this shape, shown in JSON.

```json
{"type":"todos-bridge-v1","documentId":"<bare-id>","state":"attention"}
```

The Mac sends subsequent transitions between `attention` and `healthy`. Start with attention until reconciliation succeeds. Pending writes, missing calendars, lost access and held deletes require attention. EventKit-only mode can be healthy. Forget the current report on disconnect. Handle these maps separately from Automerge messages. Matching heads confirm durable delivery to the Mac even while Reminders needs attention.

### Revocation

Revoking a pairing persists its digest before disconnecting all sockets for that credential. With `revocation-v1`, the Mac sends WebSocket close code 4003 and UTF-8 reason `revoked`. A reconnect with a known revoked secret and that feature gets the following response over pinned TLS, with CRLF line endings and a final blank line.

```http
HTTP/1.1 403 Forbidden
X-Todos-Revoked: 1
Content-Length: 0

```

Unknown secrets and legacy requests receive an unmarked rejection. Only the exact close or marked response signals revocation. Retain local edits for re-pairing. The Mac reads legacy device maps and atomically writes version 2 active and revoked records on the next change.

The listener handles HTTP and binary framing over Network.framework TLS. Upgraded PIN sockets have until the pairing window closes to finish the exchange. Sync join deadlines do not apply to PIN entry.
