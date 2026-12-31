# Riso Todos Sync

Quit previous copies before upgrading. Riso Todos Sync migrates data to `~/Library/Application Support/com.hbmartin.RisoTodos` and archives the previous folder inside it. Leave the marker at `~/Library/Application Support/com.hbmartin.TodosSync` in place. It blocks older builds from syncing stale reminders or accepting revoked devices.

This app was previously named Riso Todos. The new name installs beside `Riso Todos.app` instead of replacing it, so quit and delete the old app. If **Launch at login** was on, turn it off and on again in Settings. The bundle ID and data folder keep their earlier names, so data, permissions and paired devices carry over.

A macOS 15+ menu bar app that bridges selected Apple Reminders lists to a single Automerge document. One Mac listens for paired peers.

## Run the app

1. Install Xcode 26 or later (Swift 6.2+) and XcodeGen. Select the full Xcode developer directory.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set your Apple Development team ID. This file stays local.
3. Run `xcodegen generate` at the repository root, open `RisoTodosSync.xcodeproj` and run the RisoTodosSync scheme with Apple Development signing. Use a consistent signing identity so macOS retains permission grants.
4. Open the checklist menu, choose **Grant access**, then **Choose Lists…**. The first import includes incomplete reminders. A completed reminder joins if modified after linking.
5. Use the dots or ⌘1–7 to switch lists. Right-click a dot to pin it. The overflow menu includes additional lists and pin controls. Active reminders appear newest first. Hover a row and click the info button to edit details.
6. Right-click the menu bar icon for **Sync now**, **Copy diagnostics** and **Settings…**. Settings manages lists, pairing and launch at login. For transaction watching, grant Riso Todos Sync Full Disk Access in System Settings, relaunch and check the mode. **Copy diagnostics** includes the app version, protocol capabilities, listening port, bridge mode, pending writes and last successful Reminders sync. EventKit-only mode uses change notifications and a periodic full diff.

All Apple reads and writes use EventKit. The non-sandboxed app opens the private databases read-only to check history. It stores the repo, checkpoint, selected calendars, shadow and pending creates in the private Riso Todos Sync data folder. The signing key for LAN TLS lives in Keychain.

If a linked calendar disappears, reconciliation pauses until it returns or you disable the unavailable list in settings. EventKit can hide calendars when an account is offline or disabled. If Reminders rejects a write, the bridge keeps the peer change and retries it on the next pass. Ambiguous reminder creates wait for a unique match while unrelated changes continue.

Disabling a list removes it from the shared document and leaves the Apple list intact. Deleting a synced todo or list on a peer deletes it in Reminders, including iCloud. More than five Apple reminder deletions in one pass pause reconciliation. **Apply** accepts the batch and **Restore** puts the Apple values back in the document. A list deletion counts all contents, including excluded completed reminders. Removing a list from sync doesn't erase its prior CRDT history from peers.

## Pair an Android device

Allow Local Network access. In the gear menu choose **Pair Android device**. Select the Mac from the peer’s discovery list and enter the six-digit PIN. The window closes after two minutes, three incorrect proofs, Cancel, or success.

For Tailscale, enter the Mac’s hostname and port manually. The Mac listens on TCP 47321 by default. Set `TODOS_PORT` or run `defaults write com.hbmartin.TodosSync SyncPort -int 47322` before launch to override it. If the port is busy the menu shows the fallback port.

**Create and copy CLI pairing link…** asks for confirmation. Each link grants full access until you revoke its credential.

If the TLS key is missing, the Mac creates a new identity. Pair peers again to pin the new certificate. If Keychain access fails, local Reminders sync remains available. Restore access and restart the app to resume LAN sync.

**Synced with Mac** confirms the Mac saved the document. A separate Reminders warning can remain until the Mac has access and retries succeed. Check the menu for unavailable calendars, failed writes or deletions awaiting review. See [Android v1 capabilities](docs/LAN-PROTOCOL.md#android-v1-capabilities).

## Verify

```sh
xcodegen generate
swift test
swift test --sanitize=thread
```

For a signed check, toggle a real list, edit in both apps, complete a recurring reminder, check a timed alarm, pair over Bonjour, delete six synced items in one batch and exercise Restore. Revoke Full Disk Access and relaunch to verify the fallback reason. Check diagnostics if a macOS update changes the private schema.

## Crash and error reports

Release builds send crashes, app hangs and sync, network, storage and startup errors to Sentry. A report holds error types and codes, stack traces, the app and macOS versions, the Mac model and a random installation ID. The app removes error messages, reminder text, list and device names and folder paths before sending. Turn off **Share crash and error reports** in Settings to stop.

Local builds send nothing. To test reporting, launch one with the `SENTRY_DSN` environment variable set. Crash and hang reporting are off while a debugger is attached.

## Release

Riso Todos Sync ships as a notarized disk image. TestFlight and the Mac App Store require App Sandbox, which blocks the Reminders databases used for transaction watching and the child process that checks the signing key.

Set up once:

1. Create a Developer ID Application certificate. Only the Apple Developer account holder can do this.
2. Create an App Store Connect API key and save it with `xcrun notarytool store-credentials riso-todos`.
3. Create a Sentry project and an auth token that can upload debug files. Turn on **Prevent Storing of IP Addresses** in the project’s security settings.
4. Install the tools with `brew install xcodegen getsentry/tools/sentry-cli@3`. Version 4 is a different tool that prefers a saved login over the token.
5. Copy `Config/Release.env.example` to `Config/Release.env` and fill it in. This file stays local. The release script runs any `$(command)` in it, so keep it as private as a script. Use a direct lookup such as `$(op read ...)` so the script can detect failures. Bash uses the outer command’s exit status, so `$(printf "%s" "$(false)")` can succeed with an empty value. Backticks stay literal. The example lists supported expansions and reserved names.

Then build from a clean checkout:

```sh
scripts/release.sh 1.1                  # notarized disk image in build/release
scripts/release.sh 1.1 --draft-release  # also drafts a GitHub release
scripts/release.sh 1.1 --dry-run        # checks the process without credentials
```

The version comes from the command and the build number from the commit count. Test the disk image before publishing the draft. To confirm macOS still asks for Reminders access, run `tccutil reset Reminders com.hbmartin.TodosSync`, open the app and choose **Grant access**. Moving from a development build to a release can prompt again for Reminders, Full Disk Access and Keychain access.

The **Release** workflow drafts the same release from `main`. It builds in one job without secrets, then signs in another. Restrict the GitHub `release` environment’s deployment branches to `main` (if you add required reviewers, approve within 24 hours before the archive artifact expires), add the secrets to the `release` environment, and add the variables to the repository:

| Environment secrets | Repository variables |
| --- | --- |
| `DEVELOPER_ID_P12` (certificate and private key, base64) | `APPLE_TEAM_ID` |
| `DEVELOPER_ID_P12_PASSWORD` | `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` |
| `NOTARY_KEY` (contents of the `.p8` file) | `SENTRY_DSN`, `SENTRY_ORG`, `SENTRY_PROJECT` |
| `SENTRY_AUTH_TOKEN` | |

See [Schema](docs/SCHEMA.md) and [LAN protocol](docs/LAN-PROTOCOL.md).
