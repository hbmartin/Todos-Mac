import org.automerge.*
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Date
import java.util.UUID

fun Read.map(parent: ObjectId, key: String) = (get(parent, key).get() as AmValue.Map).id
fun Read.textId(parent: ObjectId, key: String) = (get(parent, key).get() as AmValue.Text).id

fun Document.items(): List<String> {
    val todos = map(ObjectId.ROOT, "todos")
    return keys(todos).get().map { id ->
        val row = map(todos, id)
        val done = (get(row, "completed").get() as AmValue.Bool).value
        val list = (get(row, "listId").get() as AmValue.Str).value
        val title = text(textId(row, "title")).get()
        "$id\t$list\t$done\t$title"
    }
}

private fun validId(value: String) = UUID.fromString(value).toString() == value

private val regions = ZoneId.getAvailableZoneIds().filterTo(mutableSetOf()) {
    '/' in it && !it.startsWith("SystemV/")
}

fun dueString(date: LocalDate, time: LocalTime? = null, zone: String? = null): String {
    require(date.year in 1..9999)
    if (time == null) return date.toString()
    val local = date.toString() + "T" + time.format(DateTimeFormatter.ofPattern("HH:mm", java.util.Locale.ROOT))
    return if (zone in regions) "$local[$zone]" else local
}

private fun normalizeDue(input: String): String {
    val local = input.substringBefore('[')
    val zone = if ('[' in input) {
        require(input.endsWith(']'))
        input.substringAfter('[').dropLast(1)
    } else null
    val date = LocalDate.parse(local.substringBefore('T'))
    if ('T' !in local) {
        require(zone == null)
        return dueString(date)
    }
    require(local.length == 16)
    return dueString(date, LocalTime.parse(local.substringAfter('T')), zone)
}

private fun Read.validateTodo(id: String) {
    require(validId(id))
    val row = map(map(ObjectId.ROOT, "todos"), id)
    fun field(key: String) = get(row, key).get()
    val list = (field("listId") as AmValue.Str).value
    require(validId(list))
    map(map(ObjectId.ROOT, "lists"), list)
    textId(row, "title")
    textId(row, "notes")
    map(row, "ext")
    require(field("createdAt") is AmValue.Timestamp && field("updatedAt") is AmValue.Timestamp)
    require(field("completed") is AmValue.Bool)
    require(field("completedAt") is AmValue.Timestamp || field("completedAt") is AmValue.Null)
    require((field("priority") as AmValue.Int).value in 0L..3L)
    val due = field("due")
    // Older Macs stored aliases such as UTC. Only new due writes require
    // canonical region IDs. Other edits preserve the existing scalar.
    require(due is AmValue.Null || due is AmValue.Str)
    if (due is AmValue.Str) normalizeDue(due.value)
}

// Capture this value when the editor opens. A remote edit may arrive before commit.
class TextEdit internal constructor(
    private val id: String, private val field: String, private val row: ObjectId,
    private val text: ObjectId, private val heads: Array<ChangeHash>, private val old: String
) {
    fun commit(doc: Document, next: String) {
        require(next.toByteArray().decodeToString() == next)
        require((doc.get(ObjectId.ROOT, "schemaVersion").get() as AmValue.Int).value == 1L)
        doc.validateTodo(id)
        require(doc.map(doc.map(ObjectId.ROOT, "todos"), id) == row && doc.textId(row, field) == text)
        if (old == next) return
        val prefix = old.commonPrefixWith(next).length
        val suffix = old.drop(prefix).commonSuffixWith(next.drop(prefix)).length
        val start = old.codePointCount(0, prefix)
        val removed = old.codePointCount(prefix, old.length - suffix)
        val patches = PatchLog()
        try {
            doc.startTransactionAt(patches, heads).use { tx ->
                tx.spliceText(text, start.toLong(), removed.toLong(), next.substring(prefix, next.length - suffix))
                tx.commit()
            }
        } finally {
            patches.free()
        }
        doc.startTransaction().use { tx ->
            tx.set(row, "updatedAt", Date())
            tx.commit()
        }
    }
}

fun Document.beginTextEdit(id: String, field: String = "title"): TextEdit {
    require(field == "title" || field == "notes")
    require((get(ObjectId.ROOT, "schemaVersion").get() as AmValue.Int).value == 1L)
    validateTodo(id)
    val row = map(map(ObjectId.ROOT, "todos"), id)
    val target = textId(row, field)
    return TextEdit(id, field, row, target, heads, text(target).get())
}

fun Document.applyCommand(args: List<String>): String {
    require(args.size >= 2 && validId(args[1]))
    require((get(ObjectId.ROOT, "schemaVersion").get() as AmValue.Int).value == 1L)
    val todos = map(ObjectId.ROOT, "todos")
    val command = args.first()
    val id = if (command == "add") UUID.randomUUID().toString() else args[1]
    val value = args.drop(2).joinToString(" ")
    require(value.toByteArray().decodeToString() == value)
    if (command == "edit" || command == "notes") {
        require(args.size >= 3)
        beginTextEdit(id, if (command == "edit") "title" else "notes").commit(this, value)
        return id
    }
    val now = Date()
    startTransaction().use { tx ->
        when (command) {
            "add" -> {
                require(args.size >= 3)
                val lists = tx.map(ObjectId.ROOT, "lists")
                tx.map(lists, args[1])
                val row = tx.set(todos, id, ObjectType.MAP)
                val title = tx.set(row, "title", ObjectType.TEXT)
                tx.spliceText(title, 0, 0, value)
                tx.set(row, "notes", ObjectType.TEXT)
                tx.set(row, "completed", false)
                tx.setNull(row, "completedAt")
                tx.setNull(row, "due")
                tx.set(row, "priority", 0)
                tx.set(row, "listId", args[1])
                tx.set(row, "createdAt", now)
                tx.set(row, "updatedAt", now)
                tx.set(row, "ext", ObjectType.MAP)
            }
            "delete" -> {
                tx.map(todos, id)
                tx.delete(todos, id)
            }
            "complete", "priority", "due" -> {
                val row = tx.map(todos, id)
                when (command) {
                    "complete" -> {
                        tx.set(row, "completed", true)
                        tx.set(row, "completedAt", now)
                    }
                    "priority" -> tx.set(row, "priority", value.toInt().also { require(it in 0..3) })
                    "due" -> if (value == "clear") tx.setNull(row, "due") else tx.set(row, "due", normalizeDue(value))
                }
                tx.set(row, "updatedAt", now)
            }
            else -> error("Unknown todo command")
        }
        if (command != "delete") tx.validateTodo(id)
        tx.commit()
    }
    return id
}
