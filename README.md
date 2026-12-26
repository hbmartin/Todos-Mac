# Todos Sync

A macOS 15+ menu bar app that bridges selected Apple Reminders lists to a single Automerge document. One Mac listens for paired peers. The Kotlin CLI exercises the protocol intended for Android.

## Run the app

1. Install Xcode 26 or later (Swift 6.2+), XcodeGen, Gradle and JDK 17. Select the full Xcode developer directory.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set your Apple Development team ID. This file stays local.
3. Run `xcodegen generate` at the repository root, open `TodosSync.xcodeproj` and run the TodosSync scheme with Apple Development signing. Use a consistent signing identity so macOS retains permission grants.
4. Open the checklist menu and choose **Allow Reminders**. Enable the lists to sync. The first import includes incomplete reminders. A completed reminder joins if modified after linking.
5. Use the gear to manage lists, pairing and launch at login. For transaction watching, grant Todos Sync Full Disk Access in System Settings, relaunch and check the mode. **Copy diagnostics** includes the app version, protocol capabilities, listening port, bridge mode, pending writes and last successful Reminders sync. EventKit-only mode uses change notifications and a periodic full diff.

All Apple reads and writes use EventKit. The non-sandboxed app opens the private databases read-only to check history. It stores the repo, checkpoint, selected calendars, shadow and pending creates under `~/Library/Application Support/com.hbmartin.TodosSync`. The signing key for LAN TLS lives in Keychain.

If a linked calendar disappears, reconciliation pauses until it returns or you disable the unavailable list in settings. EventKit can hide calendars when an account is offline or disabled. If Reminders rejects a write, the bridge keeps the peer change and retries it on the next pass. Ambiguous reminder creates wait for a unique match while unrelated changes continue.

Disabling a list removes it from the shared document and leaves the Apple list intact. Deleting a synced todo or list on a peer deletes it in Reminders, including iCloud. More than five Apple reminder deletions in one pass pause reconciliation. **Apply** accepts the batch and **Restore** puts the Apple values back in the document. A list deletion counts all contents, including excluded completed reminders. Removing a list from sync doesn't erase its prior CRDT history from peers.

## Pair a JVM peer

Allow Local Network access. In the gear menu choose **Pair Android device**. Select the Mac from the peer’s discovery list and enter the six-digit PIN. The window closes after two minutes, three incorrect proofs, Cancel, or success.

For Tailscale, run `"$peer" pin mac-hostname Pixel-8` to supply the address and device label directly. Add `:port` to the hostname if needed. The Mac listens on TCP 47321 by default. Set `TODOS_PORT` or run `defaults write com.hbmartin.TodosSync SyncPort -int 47322` before launch to override it. If the port is busy the menu shows the fallback port.

The CLI also accepts a bearer link through `"$peer" pair` on standard input. **Create and copy CLI pairing link…** asks for confirmation. Each link grants full access until you revoke its credential.

```sh
gradle -p jvm-peer installDist
peer=jvm-peer/build/install/todos-peer/bin/todos-peer
"$peer" pin
"$peer" list
"$peer" add LIST_UUID 'Buy milk'
"$peer" edit TODO_UUID 'Buy oat milk'
"$peer" complete TODO_UUID
"$peer" delete TODO_UUID
"$peer" sync
"$peer" watch
```

If the TLS key is missing, the Mac creates a new identity. Pair peers again to pin the new certificate. If Keychain access fails, local Reminders sync remains available. Restore access and restart the app to resume LAN sync.

The CLI opens a fresh replica per invocation. The peer reports synced when its heads match the latest heads in an incoming Mac sync frame. Pairing data is in `~/.todos-sync` (override with `TODOS_PAIR_FILE`). The peer discovers Macs with JmDNS and remembers manually supplied PIN endpoints. Set `TODOS_ENDPOINT=wss://host:port/` to supply the endpoint directly. Revoking a credential disconnects only that device’s sockets. Compatible phones also learn about revocation on reconnect, including after a Mac restart.

**Synced with Mac** confirms the Mac saved the document. A separate Reminders warning can remain until the Mac has access and retries succeed. Check the menu for unavailable calendars, failed writes or deletions awaiting review. See [Android v1 capabilities](docs/LAN-PROTOCOL.md#android-v1-capabilities).

## Verify

```sh
xcodegen generate
swift test
gradle -p jvm-peer test
scripts/interop-test.sh
```

The interop script starts a temporary Swift host without EventKit, pairs with a PIN over loopback, reconnects with the pinned certificate, changes a Swift todo from Kotlin and verifies the host's completion update with a fresh JVM replica. To refresh the CBOR fixtures run `CAPTURE=1 gradle -p jvm-peer test --rerun-tasks`.

For a signed check, toggle a real list, edit in both apps, complete a recurring reminder, check a timed alarm, pair over Bonjour, delete six synced items in one batch and exercise Restore. Revoke Full Disk Access and relaunch to verify the fallback reason. Check diagnostics if a macOS update changes the private schema.

See [Schema](docs/SCHEMA.md) and [LAN protocol](docs/LAN-PROTOCOL.md).

Run `scripts/strict-interop-test.sh` with JDK 21 and a sibling eink-todos checkout (or set `EINK_TODOS_DIR`). It runs the upstream interop script in a temporary copy of revision `db68a25614032036a70c395c2b8b84a52b0d6794` with both Android capabilities required. The Swift suite separately kills the fixture host immediately after delivery and compares recovered heads.
