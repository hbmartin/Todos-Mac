**Use the official [automerge-java](https://github.com/automerge/automerge-java) repository (which includes an automerge-kotlin module and Android bindings) for JVM/Android, or check community Kotlin Multiplatform bindings if you need shared iOS/JVM code.** \[[1](https://github.com/automerge/automerge-java), [2](https://github.com/automerge/automerge-java/blob/main/CHANGELOG.md), [3](https://klibs.io/package/com.yeh35/automerge-kmp)\]

Available Libraries

* **Official JVM & Android (org.automerge):** The [automerge-java repo](https://github.com/automerge/automerge-java) wraps Automerge's Rust core via JNI and ships sub-packages for automerge-kotlin (Kotlin helper functions), org.automerge.repo(document lifecycle & storage wiring), websocket (wire-compatible sync with JS automerge-reposervers), and android. \[[1](https://github.com/automerge/automerge-java/blob/main/CHANGELOG.md), [2](https://github.com/automerge/automerge-java)\]  
* **Community Kotlin Multiplatform (KMP):** If you want a single Kotlin codebase targeting Android, iOS, JVM, and Linux without Java Optional wrappers, third-party bindings like [com.yeh35:automerge-kmp](https://klibs.io/package/com.yeh35/automerge-kmp)and com.dgmltn.automerge:automerge-kmp exist on Maven/Klibs, though they are early-stage (0.1.x).\[[1](https://github.com/automerge/automerge-java/issues/2), [2](https://mvnrepository.com/artifact/com.dgmltn.automerge/automerge-kmp/used-by), [3](https://klibs.io/package/com.yeh35/automerge-kmp)\]

Modeling a To-Do List in automerge-java (Kotlin)

Automerge handles nested maps, lists, and collaborative text inside transactions (startTransaction().use { ... }): \[[1](https://github.com/automerge/automerge), [2](https://github.com/automerge/automerge-java)\]

kotlin  
import org.automerge.Document  
import org.automerge.ObjectId  
import org.automerge.ObjectType

fun main() {  
    val doc \= Document()

    // 1\. Initialize root "todos" map keyed by task UUID  
    val todosMapId \= doc.startTransaction().use { tx \-\>  
        val mapId \= tx.set(ObjectId.ROOT, "todos", ObjectType.MAP)  
        tx.commit()  
        mapId  
    }

    // 2\. Add a task (Map with collaborative Text title \+ boolean done flag)  
    val taskId \= "task-101"  
    doc.startTransaction().use { tx \-\>  
        val taskObj \= tx.set(todosMapId, taskId, ObjectType.MAP)  
        val titleText \= tx.set(taskObj, "title", ObjectType.TEXT)  
        tx.spliceText(titleText, 0, 0, "Ship Kotlin CRDT sync")  
        tx.set(taskObj, "done", false)  
        tx.commit()  
    }

    // 3\. Serialize to bytes for local persistence or sync  
    val savedBytes: ByteArray \= doc.save()

    // 4\. Concurrent edit on another replica & merge  
    val replica \= Document.load(savedBytes)  
    replica.startTransaction().use { tx \-\>  
        val taskObj \= replica.get(todosMapId, taskId).get() // ObjectId of task  
        // Toggle done state cleanly without clobbering concurrent title edits  
        tx.set(taskObj as ObjectId, "done", true)  
        tx.commit()  
    }

    doc.merge(replica)  
}

Use code with caution.

Key Kotlin / JVM Tips

* **Use .use { } on transactions:** Transaction implements AutoCloseable—wrapping mutations in doc.startTransaction().use { tx \-\> ... tx.commit() } prevents leaked native Rust pointers if an exception is thrown.  
* **Store tasks in a MAP by UUID, plus an OBJECT\_TYPE.LIST of IDs for ordering:** Putting task objects in a map keyed by UUID lets two devices toggle done and edit title concurrently without index shifts, while a separate LIST of task UUIDs handles drag-and-drop ordering.  
* **Interop with JS backends:** Because the websocket module in automerge-java speaks the same protocol as @automerge/automerge-repo, a Kotlin/Android client can sync directly with a standard Node/TypeScript Automerge sync server. \[[1](https://github.com/automerge/automerge-repo), [2](https://github.com/automerge/automerge-java), [3](https://github.com/automerge/automerge-java/blob/main/CHANGELOG.md)\]

If you'd like to dive deeper, let me know:

* **Target platform** (Android/Compose, JVM backend, or Kotlin Multiplatform with iOS)  
* **Sync setup** (syncing with an existing JS automerge-repo server, SQLite/Room persistence, or offline-first peer sync)

I can share the Gradle setup, Repo \+ WebSocket wiring, or a Room/SQLite storage adapter example.

**You don't actually write manual merge rules in** [Automerge](https://automerge.com/)**—its data types handle conflict resolution automatically, so your job is structuring your schema into separate maps, lists, and text objects so independent edits don't overwrite each other.**

In Automerge, every MAP key, LIST slot, and TEXT character has a unique internal Lamport timestamp and actor ID. When you call doc.merge(otherDoc), Automerge replays the operation history from both devices and resolves conflicts using built-in rules based on the container type you chose.

---

1\. How Automerge Merges Each To-Do Action

Instead of writing if (remote.updatedAt \> local.updatedAt) logic, you pick the right Automerge container for each piece of data:

| To-Do Action | Automerge Structure | Automatic Merge Rule |
| ----- | ----- | ----- |
| **Editing done vs. title at the same time** | Separate keys inside a task MAP ("done", "title") | **Per-key isolation:** Both changes survive because they touch different map keys. |
| **Two devices toggling doneoffline** | Boolean property on a MAPkey | **Last-Write-Wins (LWW):** Automerge picks one winner deterministically (using Lamport timestamps \+ actor ID tie-breaker). Both devices always agree. |
| **Two devices editing the task title** | ObjectType.TEXT (not a plain String) | **Character-level sequence merge:** Typing "Buy milk" on Device A and " and eggs" on Device B merges into "Buy milk and eggs" instead of one overwriting the other. |
| **Deleting a task while another device edits it** | tx.delete(todosMapId, taskId) | **Observed-Remove:** The deletion wins for the map entry. *(Tip: check doc.get(todosMapId, taskId) before editing so you don't crash on a deleted ObjectId.)* |
| **Reordering tasks concurrently** | ObjectType.LIST holding task UUIDs | **RGA sequence merge:** Inserting or moving items preserves relative order without index corruption. |

1\. How Automerge Merges Each To-Do Action

---

2\. Why Schema Design *Is* Your Merge Rule

If you store a task as a single serialized JSON string or overwrite the whole task map on every edit, a done \= true toggle will wipe out a concurrent title edit. By mutating **only the exact field that changed**, Automerge merges them cleanly:

kotlin  
import org.automerge.AmValue  
import org.automerge.Document  
import org.automerge.ObjectId  
import org.automerge.ObjectType

// Helper to safely read an ObjectId from a map  
fun Document.getObjId(parent: ObjectId, key: String): ObjectId? \=  
    (get(parent, key).orElse(null) as? AmValue.ObjId)?.id

fun main() {  
    // Device A creates a task  
    val deviceA \= Document()  
    var todosId: ObjectId \= ObjectId.ROOT  
    var orderListId: ObjectId \= ObjectId.ROOT  
    val taskId \= "task-1"

    deviceA.startTransaction().use { tx \-\>  
        todosId \= tx.set(ObjectId.ROOT, "todos", ObjectType.MAP)  
        orderListId \= tx.set(ObjectId.ROOT, "order", ObjectType.LIST)

        val taskMap \= tx.set(todosId, taskId, ObjectType.MAP)  
        val titleText \= tx.set(taskMap, "title", ObjectType.TEXT)  
        tx.spliceText(titleText, 0, 0, "Buy milk")  
        tx.set(taskMap, "done", false)

        tx.insert(orderListId, 0, taskId)  
        tx.commit()  
    }

    // Device B receives the initial state  
    val deviceB \= Document.load(deviceA.save())

    // OFFLINE EDIT 1 (Device A): Appends " and eggs" to the title  
    deviceA.startTransaction().use { tx \-\>  
        val taskMap \= deviceA.getObjId(todosId, taskId)\!\!  
        val titleText \= deviceA.getObjId(taskMap, "title")\!\!  
        tx.spliceText(titleText, 8, 0, " and eggs")  
        tx.commit()  
    }

    // OFFLINE EDIT 2 (Device B): Checks off the task as done  
    deviceB.startTransaction().use { tx \-\>  
        val taskMap \= deviceB.getObjId(todosId, taskId)\!\!  
        tx.set(taskMap, "done", true)  
        tx.commit()  
    }

    // MERGE: Both devices converge with title \= "Buy milk and eggs" AND done \= true  
    deviceA.merge(deviceB)  
    deviceB.merge(deviceA)

    val mergedTask \= deviceA.getObjId(todosId, taskId)\!\!  
    val mergedTitle \= deviceA.text(deviceA.getObjId(mergedTask, "title")\!\!).get()  
    val mergedDone \= (deviceA.get(mergedTask, "done").get() as AmValue.Bool).value

    println("Title: \$mergedTitle \| Done: \$mergedDone")  
    // Output: Title: Buy milk and eggs \| Done: true  
}

Use code with caution.  
---

3\. The Two Edge Cases You *Do* Handle in Your App Code

While Automerge merges the data automatically, your Kotlin UI/domain layer needs two small guards when reading the merged document:

**Duplicate UUIDs in the order list after concurrent moves:**  
If Device A and Device B move the *same* task to two different positions while offline, an ObjectType.LIST of task IDs can temporarily contain that task ID twice after merging. When mapping the order list to your UI list, deduplicate it:  
kotlin  
// Keep the first occurrence of each taskId and ignore any IDs deleted from \`todos\`  
val seen \= mutableSetOf\<String\>()  
val cleanIds \= rawOrderList.filter { id \-\>  
    doc.getObjId(todosId, id) \!= null && seen.add(id)  
}

1. Use code with caution.  
2. **Dangling IDs after a delete:**  
   If Device A deletes "task-1" from the todos map while Device B reorders "task-1" in the order list, "task-1" will still exist in order after merging. Filtering against doc.getObjId(todosId, id) \!= null(as shown above) hides deleted tasks cleanly, and you can lazily remove stale IDs from order on the next write transaction.

If you'd like to see a specific piece of this in action, let me know:

**Drag-and-drop reordering** (how to write the transaction for moving a task up/down)**Mapping to Kotlin data classes** (reading an Automerge Document into an immutable List\<Todo\> for Compose or SwiftUI)**Syncing changes over the network** (using doc.saveIncremental() vs. Repo sync messages)

You can build a two-way sync this way, but it has to be **asymmetric**: you can watch and read from the SQLite database to pull changes *into* your CRDT, but you should **never write directly to the SQLite file** to push changes back *out*.

### **1\. The Read Path (Reminders → CRDT)**

You can't hook into `remindd`'s live SQLite transaction callbacks from an external process without code injection (which SIP blocks), but you can get near-real-time change detection cleanly:

* **Watch the WAL file:** Use `FSEvents` or `DispatchSource.makeFileSystemObjectSource` on the `Data-<UUID>.sqlite-wal` file in the `Stores/` directory. Every time `remindd` commits a local edit or pulls a CloudKit sync, the `-wal` file is modified.  
* **Use Core Data's built-in transaction log:** Because Reminders uses `NSPersistentCloudKitContainer`, Core Data's Persistent History Tracking is enabled. The database contains `ZATRANSACTION` and `ZACHANGE` tables that log every transaction with a monotonically increasing `Z_PK`. You can store a high-water mark (`lastSeenTransactionPK`) and only query rows touched since your last pass.  
* **Diff against a shadow state:** Because `ZACHANGE` primarily tells you *which* entity changed rather than giving you clean field-level diffs, maintain a local "last-synced snapshot" (shadow copy) of each reminder. When a row changes, diff the new SQLite row against your shadow copy and emit the corresponding CRDT operations (LWW-register updates, set adds/removes for tags, etc.).

### **2\. The Write Path (CRDT → Reminders)**

⚠️ **WARNING: Do Not Write Directly to the Reminders SQLite Database** Writing to `Data-<UUID>.sqlite` directly bypasses `remindd` and `NSPersistentCloudKitContainer`. Your writes will not generate CloudKit sync metadata, will likely be silently overwritten by iCloud, and can corrupt the store or trigger database lock errors.

Instead, push CRDT changes back into Apple Reminders through **EventKit** (`EKEventStore`):

* **Map stable IDs:** Store the reminder's `ZCKIDENTIFIER` (or `EKReminder.calendarItemIdentifier`) inside your CRDT entity so both sides share a stable primary key.  
* **The EventKit ceiling:** You can read *everything* from SQLite (tags, subtasks, flags, sections), but when writing back via EventKit, you are limited to what EventKit exposes (title, notes, due/start dates, priority, completion, alarms, recurrence, list). If your CRDT modifies a tag or subtask, there is no safe public API to push that specific mutation back into Apple Reminders.

### **3\. Handling Echo Loops**

When your sync daemon writes a CRDT update to Apple Reminders via EventKit, `remindd` will commit it to SQLite, immediately firing your `-wal` file watcher.

To avoid an infinite sync loop:

* Update your **shadow state** immediately after a successful EventKit write.  
* When the `-wal` watcher fires and reads the updated SQLite row, compare it against the shadow state. If the field values match what you just wrote, ignore the change and advance your `ZATRANSACTION` high-water mark without emitting a new CRDT operation.

For two devices on the same network to sync an Automerge to-do list ad hoc, combine local service discovery (mDNS/DNS-SD or Nearby Connections), an encrypted point-to-point transport (TLS with trust-on-first-use or Noise), and Automerge's stateful SyncState message loop.

Automerge's sync protocol is transport-agnostic—it just produces and consumes ByteArray frames—so you pair a discovery layer with a secure socket and pass Automerge bytes over it.

---

1\. Choose Your Discovery \+ Transport Stack

| Approach | Best For | Discovery Mechanism | Security & Transport |
| ----- | ----- | ----- | ----- |
| **mDNS / DNS-SD \+ TLS Sockets***(Recommended cross-platform)* | Android, JVM desktop, iOS (via Bonjour) on the same Wi-Fi LAN | Advertise \_mytodo.\_tcpvia Android [NsdManager](https://developer.android.com/develop/connectivity/wifi/use-nsd)or JmDNS on JVM | Open a TCP/WebSocket connection wrapped in TLS 1.3 (or Noise Protocol) using a shared pairing secret or QR-verified public key |
| **Google Nearby Connections** | Android-to-Android (or Android-to-iOS on shared Wi-Fi) without managing sockets | Built-in startAdvertising() / startDiscovery() over Wi-Fi LAN & BLE | Built-in encrypted Payload.fromBytes(...) channel \+ 4-digit auth token verification during handshake |

1\. Choose Your Discovery \+ Transport Stack

---

2\. Securing an Ad-Hoc LAN Connection

Because local peers don't have domain names for standard Certificate Authorities, you need to prevent a third device on the same Wi-Fi from spoofing your to-do peer:

* **QR Code / PIN Pairing (Trust on First Use):** On first pair, Device A generates a temporary QR code (or 6-digit PIN) containing its self-signed TLS certificate fingerprint (or Ed25519/X25519 public key) plus a shared groupId / docId.  
* **Filter Discovery by Group:** Put a truncated hash of the shared groupId in the mDNS TXT record (never the raw secret) so devices only attempt connections with peers belonging to the same to-do list.  
* **Mutual Authentication:** Once connected over TLS (or Noise XX handshake), both peers verify each other's pinned public key against their saved trusted-peers store before exchanging any Automerge bytes.

---

3\. Running the Automerge Sync Protocol Over the Socket

Never broadcast doc.save() over the network on every edit. Instead, maintain one SyncState object per paired peer and exchange compact binary deltas via generateSyncMessage and receiveSyncMessage: \[[1](https://github.com/automerge/automerge-classic/pull/458), [2](https://automerge.org/automerge-swift/documentation/automerge/sync/)\]

kotlin  
import org.automerge.Document  
import org.automerge.SyncState  
import java.io.DataInputStream  
import java.io.DataOutputStream

// Maintain one SyncState per known peer (persist syncState.encode() between sessions)  
class PeerSyncSession(  
    private val doc: Document,  
    private val syncState: SyncState \= SyncState()  
) {  
    // 1\. Call on connection open AND whenever the local doc commits a transaction  
    @Synchronized  
    fun pushLocalChanges(out: DataOutputStream) {  
        while (true) {  
            val msg: ByteArray \= doc.generateSyncMessage(syncState).orElse(null) ?: break  
            out.writeInt(msg.size)  
            out.write(msg)  
            out.flush()  
        }  
    }

    // 2\. Call in a background reader loop whenever a frame arrives from the peer  
    @Synchronized  
    fun onReceiveFrame(frame: ByteArray, out: DataOutputStream) {  
        doc.receiveSyncMessage(syncState, frame)  
        // Immediately reply with any missing changes or acknowledgments  
        pushLocalChanges(out)  
    }  
}

Use code with caution.

Practical Tips for Reliable Peer Sync

* **Length-prefix your frames:** Automerge sync messages are raw ByteArray blobs, so prefix each message with a 4-byte length (writeInt / readFully) when streaming over raw TLS sockets.  
* **Persist SyncState per peer:** Save syncState.encode() to disk keyed by the peer's public key. When the two devices meet on Wi-Fi later, they immediately exchange only new changes instead of re-hashing the whole history.  
* **Avoid simultaneous duplicate sockets:** When two peers discover each other at the exact same millisecond, compare their public keys lexicographically—only the peer with the smaller key initiates the outbound socket while the other acts as the server. \[[1](https://automerge.org/automerge-swift/documentation/automerge/syncstate/), [2](https://posit-dev.github.io/automerge-r/articles/sync-protocol.html)\]

If you'd like concrete code for one of these layers, let me know:

* **Platform mix** (Android-only, Android \+ JVM desktop, or Android \+ iOS)  
* **Pairing UX** (QR code scan, 6-digit PIN, or pre-shared key)

I can write out the NsdManager \+ TLS socket setup or the Nearby Connections Payload wrapper.

Yes—the official Swift library is [automerge-swift](https://github.com/automerge/automerge-swift), which wraps Automerge's Rust core via UniFFI and ships as a Swift Package with an XCFramework for iOS, macOS, and Mac Catalyst. \[[1](https://github.com/automerge/automerge-swift/blob/main/CONTRIBUTING.md), [2](https://automerge.org/automerge-swift/documentation/automerge/fiveminutequickstart/)\]

Official Swift Packages

* **Core library ([automerge-swift](https://github.com/automerge/automerge-swift)):** Provides Document, SyncState, AutomergeText (designed specifically to avoid colliding with SwiftUI's Text), Counter, and Codable encoding/decoding for mapping Swift structs directly to Automerge schemas. It supports Swift 6 language mode and is binary-compatible with automerge-java and JS Automerge documents. \[[1](https://github.com/automerge/automerge-swift), [2](https://swiftpackageindex.com/automerge/automerge-swift), [3](https://automerge.org/automerge-swift/documentation/automerge/automergetext/)\]  
* **Networking & storage layer ([automerge-repo-swift](https://github.com/automerge/automerge-repo-swift/)):** An official companion package that coordinates multiple documents and includes built-in providers for WebSockets as well as Apple's Network.framework peer-to-peer (Bonjour) syncing. \[[1](https://forums.swift.org/t/automerge-repo-swift-edition/71467), [2](https://github.com/automerge/automerge-repo-swift/)\]

Quick Example in Swift

Add https\://github.com/automerge/automerge-swift.git in Xcode or Package.swift: \[[1](https://automerge.org/automerge-swift/documentation/automerge/fiveminutequickstart/)\]

swift  
import Automerge

let doc \= Document()  
let todos \= try doc.putObject(obj: .ROOT, key: "todos", ty: .Map)  
let task \= try doc.putObject(obj: todos, key: "task-1", ty: .Map)

// Use AutomergeText for collaborative string edits  
let title \= try doc.putObject(obj: task, key: "title", ty: .Text)  
try doc.spliceText(obj: title, start: 0, delete: 0, value: "Buy milk")  
try doc.put(obj: task, key: "done", value: .Boolean(false))

// Serialize to Data for persistence or network sync  
let bytes: Data \= doc.save()

Use code with caution.

Cross-Platform Sync with Kotlin / Android

* **Wire compatibility:** doc.generateSyncMessage(state:) and doc.receiveSyncMessage(state:message:) emit and consume the exact same binary sync frames as automerge-java.  
* **Local discovery:** On Apple platforms, you can use NWBrowser and NWListener (Network.framework) with Bonjour (\_mytodo.\_tcp) and TLS 1.3—the exact counterpart to Android's NsdManager—to sync directly between iOS/macOS and Android devices over the same LAN. \[[1](https://swiftpackageindex.com/automerge/automerge-swift)\]

If you'd like to explore the Swift side further, let me know:

**SwiftUI / Codable mapping** (binding AutomergeText and Codable models to SwiftUI views)**Apple Network.framework peer-to-peer setup** (advertising/browsing \_mytodo.\_tcp with TLS alongside your Kotlin/Android peer)

You can build a two-way sync this way, but it has to be **asymmetric**: you can watch and read from the SQLite database to pull changes *into* your CRDT, but you should **never write directly to the SQLite file** to push changes back *out*.

### **1\. The Read Path (Reminders → CRDT)**

You can't hook into `remindd`'s live SQLite transaction callbacks from an external process without code injection (which SIP blocks), but you can get near-real-time change detection cleanly:

* **Watch the WAL file:** Use `FSEvents` or `DispatchSource.makeFileSystemObjectSource` on the `Data-<UUID>.sqlite-wal` file in the `Stores/` directory. Every time `remindd` commits a local edit or pulls a CloudKit sync, the `-wal` file is modified.  
* **Use Core Data's built-in transaction log:** Because Reminders uses `NSPersistentCloudKitContainer`, Core Data's Persistent History Tracking is enabled. The database contains `ZATRANSACTION` and `ZACHANGE` tables that log every transaction with a monotonically increasing `Z_PK`. You can store a high-water mark (`lastSeenTransactionPK`) and only query rows touched since your last pass.  
* **Diff against a shadow state:** Because `ZACHANGE` primarily tells you *which* entity changed rather than giving you clean field-level diffs, maintain a local "last-synced snapshot" (shadow copy) of each reminder. When a row changes, diff the new SQLite row against your shadow copy and emit the corresponding CRDT operations (LWW-register updates, set adds/removes for tags, etc.).

### **2\. The Write Path (CRDT → Reminders)**

⚠️ **WARNING: Do Not Write Directly to the Reminders SQLite Database** Writing to `Data-<UUID>.sqlite` directly bypasses `remindd` and `NSPersistentCloudKitContainer`. Your writes will not generate CloudKit sync metadata, will likely be silently overwritten by iCloud, and can corrupt the store or trigger database lock errors.

Instead, push CRDT changes back into Apple Reminders through **EventKit** (`EKEventStore`):

* **Map stable IDs:** Store the reminder's `ZCKIDENTIFIER` (or `EKReminder.calendarItemIdentifier`) inside your CRDT entity so both sides share a stable primary key.  
* **The EventKit ceiling:** You can read *everything* from SQLite (tags, subtasks, flags, sections), but when writing back via EventKit, you are limited to what EventKit exposes (title, notes, due/start dates, priority, completion, alarms, recurrence, list). If your CRDT modifies a tag or subtask, there is no safe public API to push that specific mutation back into Apple Reminders.

### **3\. Handling Echo Loops**

When your sync daemon writes a CRDT update to Apple Reminders via EventKit, `remindd` will commit it to SQLite, immediately firing your `-wal` file watcher.

To avoid an infinite sync loop:

* Update your **shadow state** immediately after a successful EventKit write.  
* When the `-wal` watcher fires and reads the updated SQLite row, compare it against the shadow state. If the field values match what you just wrote, ignore the change and advance your `ZATRANSACTION` high-water mark without emitting a new CRDT operation.

