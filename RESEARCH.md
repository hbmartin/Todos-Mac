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

