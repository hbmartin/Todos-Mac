import com.fasterxml.jackson.core.JsonToken
import com.fasterxml.jackson.dataformat.cbor.CBORFactory
import org.automerge.ChangeHash
import org.automerge.repo.AutomergeUrl
import org.automerge.repo.Dialer
import org.automerge.repo.Transport

// Automerge sync v1/v2 start with a type byte, then a LEB128 count
// and that many 32-byte change hashes. The remainder belongs to Automerge.
internal fun readHeads(data: ByteArray): Set<List<Byte>> {
    require(data.first().toInt() in 0x42..0x43)
    var offset = 1
    var count = 0
    var shift = 0
    do {
        require(offset < data.size && shift <= 21)
        val byte = data[offset++].toInt()
        count = count or ((byte and 127) shl shift)
        shift += 7
    } while (byte and 128 != 0)
    require(count <= (data.size - offset) / 32)
    return buildSet {
        repeat(count) {
            add(data.copyOfRange(offset, offset + 32).toList())
            offset += 32
        }
        require(size == count)
    }
}

class SyncStatus(document: AutomergeUrl) {
    private val documentId = document.toString().removePrefix("automerge:")
    private val cbor = CBORFactory()
    @Volatile private var remote: Set<List<Byte>>? = null

    fun synced(heads: Array<ChangeHash>) = remote == heads.map { it.bytes.toList() }.toSet()

    fun receive(frame: ByteArray) {
        cbor.createParser(frame).use { parser ->
            require(parser.nextToken() == JsonToken.START_OBJECT)
            var type: String? = null
            var id: String? = null
            var data: ByteArray? = null
            while (parser.nextToken() == JsonToken.FIELD_NAME) {
                val name = parser.currentName()
                parser.nextToken()
                when (name) {
                    "type" -> type = parser.text
                    "documentId" -> id = parser.text
                    "data" -> data = parser.binaryValue
                    else -> parser.skipChildren()
                }
            }
            if (id == documentId && (type == "sync" || type == "request")) {
                remote = readHeads(requireNotNull(data))
            }
        }
    }

    fun observe(dialer: Dialer) = object : Dialer {
        override fun getUrl() = dialer.url
        override fun connect() = dialer.connect().thenApply { wire ->
            remote = null
            val transport = Transport({ frame ->
                wire.send(frame).whenComplete { _, error -> if (error != null) wire.close() }
            }, { remote = null; wire.close() })
            wire.connect({ frame ->
                runCatching { receive(frame) }.onFailure { remote = null }
                transport.onMessage(frame)
            }, { remote = null; transport.onClose() })
            transport
        }
    }
}
