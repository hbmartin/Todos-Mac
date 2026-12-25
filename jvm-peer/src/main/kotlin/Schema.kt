import org.automerge.*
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

fun Document.applyCommand(args: List<String>): String {
    require((get(ObjectId.ROOT, "schemaVersion").get() as AmValue.Int).value == 1L)
    val todos = map(ObjectId.ROOT, "todos")
    val command = args.first()
    val id = if (command == "add") UUID.randomUUID().toString() else args[1]
    val now = Date()
    startTransaction().use { tx ->
        when (command) {
            "add" -> {
                val lists = tx.map(ObjectId.ROOT, "lists")
                tx.map(lists, args[1])
                val row = tx.set(todos, id, ObjectType.MAP)
                val title = tx.set(row, "title", ObjectType.TEXT)
                tx.spliceText(title, 0, 0, args.drop(2).joinToString(" "))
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
            "delete" -> tx.delete(todos, id)
            "complete", "edit" -> {
                val row = tx.map(todos, id)
                if (command == "complete") {
                    tx.set(row, "completed", true)
                    tx.set(row, "completedAt", now)
                } else {
                    val title = tx.textId(row, "title")
                    val old = tx.text(title).get()
                    val next = args.drop(2).joinToString(" ")
                    val prefix = old.commonPrefixWith(next).length
                    val suffix = old.drop(prefix).commonSuffixWith(next.drop(prefix)).length
                    // Automerge indexes Unicode scalars. Kotlin String uses UTF-16.
                    val start = old.codePointCount(0, prefix)
                    val removed = old.codePointCount(prefix, old.length - suffix)
                    tx.spliceText(title, start.toLong(), removed.toLong(),
                        next.substring(prefix, next.length - suffix))
                }
                tx.set(row, "updatedAt", now)
            }
            else -> error("Expected add, complete, edit or delete")
        }
        tx.commit()
    }
    return id
}
