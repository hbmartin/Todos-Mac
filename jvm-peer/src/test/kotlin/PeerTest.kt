import com.fasterxml.jackson.databind.ObjectMapper
import com.fasterxml.jackson.dataformat.cbor.CBORFactory
import org.automerge.*
import org.automerge.repo.*
import java.io.File
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.util.*
import java.util.concurrent.*
import kotlin.test.*

class PeerTest {
    @Test fun pin() {
        val bytes = "certificate".toByteArray()
        val trust = PinnedTrust(HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes)))
        trust.verify(bytes)
        assertFailsWith<CertificateException> { trust.verify(byteArrayOf(0)) }
    }

    @Test fun dueDates() {
        val day = java.time.LocalDate.parse("2026-03-08")
        val time = java.time.LocalTime.of(2, 30)
        assertEquals("2026-03-08T02:30", dueString(day, time, "+04:00"))
        assertEquals("2026-03-08T02:30", dueString(day, time, "Invalid/Zone"))
        assertEquals("2026-03-08T02:30[America/Phoenix]", dueString(day, time, "America/Phoenix"))
    }

    @Test fun twoRepos() {
        val list = UUID.randomUUID().toString()
        val doc = Document()
        doc.startTransaction().use {
            it.set(ObjectId.ROOT, "schemaVersion", 1)
            val lists = it.set(ObjectId.ROOT, "lists", ObjectType.MAP)
            val row = it.set(lists, list, ObjectType.MAP)
            it.set(row, "name", "Inbox")
            it.set(row, "createdAt", Date())
            it.set(row, "ext", ObjectType.MAP)
            it.set(ObjectId.ROOT, "todos", ObjectType.MAP)
            it.commit()
        }
        val id = doc.applyCommand(listOf("add", list, "example"))
        doc.applyCommand(listOf("edit", id, "𝄞 example"))
        doc.applyCommand(listOf("edit", id, "𝄞 update"))
        assertTrue(doc.items().single().endsWith("𝄞 update"))
        doc.applyCommand(listOf("edit", id, "example"))
        val before = doc.heads.toSet()
        assertFails { doc.applyCommand(listOf("due", id, "2026-02-30")) }
        assertFails { doc.applyCommand(listOf("priority", id, "4")) }
        assertEquals(before, doc.heads.toSet())
        val row = doc.map(doc.map(ObjectId.ROOT, "todos"), id)
        doc.startTransaction().use {
            it.set(row, "due", "2026-03-08T02:30[UTC]")
            it.commit()
        }
        doc.applyCommand(listOf("priority", id, "2"))
        assertEquals("2026-03-08T02:30[UTC]", (doc.get(row, "due").get() as AmValue.Str).value)
        val editing = doc.beginTextEdit(id)
        val mac = doc.fork()
        mac.applyCommand(listOf("edit", id, "Mac example"))
        doc.merge(mac)
        mac.free()
        editing.commit(doc, "example phone")
        assertTrue(doc.items().single().endsWith("Mac example phone"))
        doc.applyCommand(listOf("edit", id, "example"))
        val frames = ConcurrentHashMap<String, ByteArray>()
        val mapper = ObjectMapper(CBORFactory())
        fun record(bytes: ByteArray) {
            val type = mapper.readTree(bytes)["type"].asText()
            frames.putIfAbsent(type, bytes)
        }
        // Force find() to request the document before the host sends sync frames.
        val config = RepoConfig.builder()
            .announcePolicy { _, _ -> CompletableFuture.completedFuture(false) }
            .build()
        Repo.load(config).use { host ->
            val original = host.create(doc.save()).get()
            val acceptor = host.makeAcceptor("memory://test")
            Repo.load().use { client ->
                client.dial(object : Dialer {
                    override fun getUrl() = "memory://test"
                    override fun connect(): CompletableFuture<Transport> {
                        lateinit var left: Transport
                        val right = Transport({ record(it); left.onMessage(it) }, {})
                        left = Transport({ record(it); right.onMessage(it) }, {})
                        acceptor.accept(right)
                        return CompletableFuture.completedFuture(left)
                    }
                }).onEstablished().get(10, TimeUnit.SECONDS)
                val copy = client.find(original.url).get(10, TimeUnit.SECONDS).get()
                copy.withDocument {
                    assertTrue(it.items().single().endsWith("example"))
                    it.applyCommand(listOf("edit", id, "updated"))
                    it.applyCommand(listOf("complete", id))
                }.get()
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
                while (!original.withDocument { it.items().single().endsWith("true\tupdated") }.get()) {
                    check(System.nanoTime() < deadline)
                    Thread.sleep(20)
                }
                copy.withDocument {
                    it.applyCommand(listOf("delete", id))
                    assertTrue(it.items().isEmpty())
                }.get()
            }
        }
        for (name in listOf("join", "peer", "request", "sync")) {
            val data = frames.getValue(name)
            val file = File("../Tests/LANSyncTests/Fixtures/$name.cbor")
            if (!file.exists() || System.getenv("CAPTURE") == "1") file.writeBytes(data)
        }
    }
}
