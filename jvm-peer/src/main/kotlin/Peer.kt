import org.automerge.repo.*
import org.automerge.repo.websocket.*
import java.net.*
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.HexFormat
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit.SECONDS
import javax.jmdns.JmDNS
import javax.net.ssl.*

class PinnedTrust(private val fingerprint: String) : LeafTrust() {
    override fun verify(bytes: ByteArray) {
        val hash = MessageDigest.getInstance("SHA-256").digest(bytes)
        if (!MessageDigest.isEqual(hash, HexFormat.of().parseHex(fingerprint))) {
            throw CertificateException("Unexpected Todos Sync certificate")
        }
    }
}

abstract class LeafTrust : X509ExtendedTrustManager() {
    abstract fun verify(bytes: ByteArray)
    override fun checkServerTrusted(chain: Array<X509Certificate>, auth: String) {
        chain.first().checkValidity()
        verify(chain.first().encoded)
    }
    override fun checkServerTrusted(c: Array<X509Certificate>, a: String, s: Socket) = checkServerTrusted(c, a)
    override fun checkServerTrusted(c: Array<X509Certificate>, a: String, e: SSLEngine) = checkServerTrusted(c, a)
    override fun checkClientTrusted(c: Array<X509Certificate>, a: String): Unit = throw CertificateException()
    override fun checkClientTrusted(c: Array<X509Certificate>, a: String, s: Socket) = checkClientTrusted(c, a)
    override fun checkClientTrusted(c: Array<X509Certificate>, a: String, e: SSLEngine) = checkClientTrusted(c, a)
    override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
}

class Pairing(value: String) {
    private val uri = URI(value)
    private val fields = uri.rawQuery.split("&").associate {
        it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), Charsets.UTF_8)
    }
    val document = AutomergeUrl.parse(fields.getValue("document"))
    val fingerprint = fields.getValue("fingerprint")

    init {
        require(uri.scheme == "todos-sync" && uri.host == "pair")
        require(fingerprint.matches(Regex("[0-9a-f]{64}")))
        require(fields.getValue("secret").matches(Regex("[0-9a-f]{64}")))
    }

    val port = fields["port"]?.toInt()?.also { require(it in 1..65535) } ?: 47321

    fun dialer(): WebSocketDialer {
        val endpoint = System.getenv("TODOS_ENDPOINT") ?: fields["endpoint"] ?: JmDNS.create().use { dns ->
            val service = dns.list("_todos-sync._tcp.local.", 4500).first {
                it.getPropertyString("fp") == fingerprint.take(12)
            }
            URI("wss", null, service.inetAddresses.first().hostAddress, service.port, "/", null, null).toString()
        }
        require(URI(endpoint).scheme == "wss")
        val context = SSLContext.getInstance("TLS")
        context.init(null, arrayOf(PinnedTrust(fingerprint)), null)
        return WebSocketDialer(WebSocketClientTransportConfig.builder(URI(endpoint))
            .sslContext(context).header("Authorization", "Bearer " + fields.getValue("secret")).build())
    }
}

private fun confirm(handle: DocHandle, status: SyncStatus) {
    val deadline = System.nanoTime() + SECONDS.toNanos(10)
    while (System.nanoTime() < deadline) {
        if (handle.withDocument { status.synced(it.heads) }.get(5, SECONDS)) return
        Thread.sleep(100)
    }
    error("Mac has not confirmed these document heads")
}

fun main(args: Array<String>) {
    val file = Path.of(System.getenv("TODOS_PAIR_FILE") ?: System.getProperty("user.home") + "/.todos-sync")
    if (args.first() == "pair" || args.first() == "pin") {
        val value = if (args.first() == "pin") {
            val manual = args.getOrNull(1) ?: System.getenv("TODOS_ENDPOINT")
            val address = manual ?: selectMac()
            val pin = System.console()?.readPassword("PIN: ")?.concatToString() ?: readln()
            pairWithPin(address, args.getOrNull(2) ?: "JVM", pin, remember = manual != null)
        } else args.getOrNull(1) ?: readln()
        Pairing(value)
        val temp = Files.createTempFile(file.toAbsolutePath().parent, ".pair", ".tmp",
            PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------")))
        Files.writeString(temp, value)
        Files.move(temp, file, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
        return
    }
    val pairing = Pairing(Files.readString(file).trim())
    do {
        runCommand(pairing, args)
        if (args.first() != "watch") return
        System.err.println("Host disconnected. Reconnecting…")
        Thread.sleep(1000)
    } while (true)
}

private fun runCommand(pairing: Pairing, args: Array<String>) {
    Repo.load().use { repo ->
        val dialer = pairing.dialer()
        val status = SyncStatus(pairing.document)
        val connection = repo.dial(status.observe(dialer))
        connection.onEstablished().get(15, SECONDS)
        val handle = repo.find(pairing.document).get(20, SECONDS).orElseThrow()
        fun show() = handle.withDocument { doc ->
            doc.keys(doc.map(org.automerge.ObjectId.ROOT, "lists")).get().forEach { println("list\t$it") }
            doc.items().forEach(::println)
        }.get(5, SECONDS)
        when (args.first()) {
            "list" -> show()
            "sync" -> {
                confirm(handle, status)
                println("synced")
                show()
            }
            "watch" -> {
                val events = LinkedBlockingQueue<Boolean>()
                handle.addChangeListener { events.offer(true) }
                show()
                while (connection.isConnected) {
                    if (events.poll(1, SECONDS) == true) show()
                }
            }
            else -> {
                val id = handle.withDocument { it.applyCommand(args.toList()) }.get(5, SECONDS)
                confirm(handle, status)
                println(id)
            }
        }
    }
}
