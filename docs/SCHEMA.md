# Todos Sync schema v1

One Automerge document has a signed integer `schemaVersion` of 1 and two maps, `lists` and `todos`. Keys are lowercase UUID strings. Each value is a map. Update individual fields and preserve unknown extension entries. Only the Mac initializes the root maps.

| List key | Value |
| --- | --- |
| name | scalar string |
| createdAt | timestamp |
| ext | map |

| Todo key | Value |
| --- | --- |
| title, notes | separate Automerge Text objects, including when empty |
| completed | boolean |
| completedAt | timestamp or null |
| due | atomic string or null |
| priority | signed integer, 0 none, 1 low, 2 medium, 3 high |
| listId | list UUID string |
| createdAt, updatedAt | timestamps |
| ext | map, with optional `apple.reminders` external identifier string maintained by the Mac |

Timestamps use Automerge milliseconds since the Unix epoch. Due strings use Gregorian local components, for example `2026-02-01`, `2026-02-01T13:45` or `2026-02-01T13:45[America/Phoenix]`. Only include a recognized IANA region ID. For fixed offsets or unknown zones keep the local wall time. A timed due date gets a matching absolute alarm. Recurrence stays in Reminders.

Set updatedAt on edits. Delete a todo by removing its map key. Delete a list and its member keys together. Move a todo by changing listId. Peers splice text in place so concurrent edits share a common text object.

The bridge compares the last synced snapshot with EventKit and the document per field. A deletion wins over an edit. Concurrent title or notes changes fork from the shadow heads, apply the Apple edit and merge. Other conflicting todo values use the later of EventKit lastModifiedDate and updatedAt, with ties going to the document. EventKit calendars have no modification timestamp, so simultaneous list renames use the document name. The Mac journals pending creates before calling EventKit and checks newly appearing matching objects after interruption. Ambiguous reminder matches defer that create. Ambiguous list recovery pauses the pass.

Capture a Kotlin `TextEdit` with `beginTextEdit` when typing starts. Commit on the serialized document executor. The code-point splice runs at the captured heads and a follow-up transaction sets `updatedAt`.
