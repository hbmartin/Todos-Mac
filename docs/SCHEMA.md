# Riso Todos Sync schema v1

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

## Reminders list colors

The Mac writes an optional Automerge scalar string at `lists[id].ext["apple.reminders.color"]`. The dots belong to one literal key. The stable names are `red`, `orange`, `yellow`, `green`, `light-blue`, `blue`, `indigo`, `purple`, `pink`, `rose`, `brown` and `gray`. Each device chooses the display shade locally.

The Mac writes only recognized presets. EventKit cannot distinguish a custom color from a preset with different RGB values on another OS version. Both cases preserve the last known name, as does an unavailable color. If there is no previous name the key stays absent. Readers use their default presentation for absent, unknown or malformed values and preserve the extension on edits. This remains schema v1 and uses the existing Automerge sync and checkpoint paths.

JVM clients decode exact tokens into a nullable `TodoList.color` in sync-core. Include color in snapshot equality so a color-only sync refreshes Android list controls and editor destinations. Keep the original Automerge extension through edits and reloads, including unrecognized values. The CLI keeps its existing output format.
