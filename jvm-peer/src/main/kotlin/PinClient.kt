import org.automerge.repo.websocket.WebSocketClientTransportConfig
import org.automerge.repo.websocket.WebSocketDialer
import java.net.URI
import java.net.URLEncoder
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit.SECONDS
import javax.jmdns.JmDNS
import javax.net.ssl.SSLContext

fun selectMac(): String = JmDNS.create().use { dns ->
    val services = dns.list("_todos-sync._tcp.local.", 4500).filter { it.inetAddresses.isNotEmpty() }
    require(services.isNotEmpty()) { "No Mac found. Supply HOST[:PORT] to pin." }
    services.forEachIndexed { i, service -> System.err.println("${i + 1}. ${service.name}") }
    System.err.print("Mac number: ")
    val service = services[readln().toInt() - 1]
    URI("wss", null, service.inetAddresses.first().hostAddress, service.port, "/", null, null).toString()
}

fun pairWithPin(address: String, device: String, pin: String, remember: Boolean): String {
    val uri = URI(if (address.contains("://")) address else "wss://$address")
    require(uri.scheme == "wss" && uri.host != null && uri.userInfo == null)
    val port = if (uri.port == -1) 47321 else uri.port
    require(port in 1..65535)
    val endpoint = URI("wss", null, uri.host, port, "/", null, null)
    // Only this credential-free socket accepts the as-yet unknown certificate.
    val leaf = object : LeafTrust() {
        @Volatile lateinit var der: ByteArray
        override fun verify(bytes: ByteArray) { der = bytes }
    }
    val context = SSLContext.getInstance("TLS")
    context.init(null, arrayOf(leaf), null)
    val dialer = WebSocketDialer(WebSocketClientTransportConfig.builder(endpoint)
        .sslContext(context).header("X-Todos-Pair", "1").build())
    return dialer.connect().get(10, SECONDS).use { socket ->
        val exchange = PinPairing(device, leaf.der)
        val frames = LinkedBlockingQueue<ByteArray>(3)
        socket.connect({ frames.offer(it) }, { frames.offer(byteArrayOf()) })
        fun exchangeFrame(bytes: ByteArray): ByteArray {
            socket.send(bytes).get(5, SECONDS)
            return frames.poll(5, SECONDS)?.takeIf { it.isNotEmpty() }
                ?: error("Pairing failed. Check the PIN and pairing window.")
        }
        val response = exchange.respond(pin, exchangeFrame(exchange.hello))
        val link = exchange.finish(exchangeFrame(response))
        require(Pairing(link).port == port)
        if (!remember) return link
        link + "&endpoint=" + URLEncoder.encode(endpoint.toString(), Charsets.UTF_8)
    }
}
