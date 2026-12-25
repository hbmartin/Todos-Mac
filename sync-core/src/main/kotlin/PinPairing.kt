import org.bouncycastle.crypto.agreement.srp.SRP6Client
import org.bouncycastle.crypto.agreement.srp.SRP6StandardGroups
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.util.BigIntegers
import java.math.BigInteger
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// One instance per TLS socket. The transport supplies the observed leaf DER,
// never the fingerprint from the Bonjour advertisement.
class PinPairing(deviceName: String, certificate: ByteArray) {
    val hello = deviceName.replace(Regex("[^a-zA-Z0-9-]"), "-").take(40).ifEmpty { "Phone" }.toByteArray()
    private val fingerprint = sha256(certificate).joinToString("") { "%02x".format(it) }
    private var linkKey: ByteArray? = null

    fun respond(pin: String, challenge: ByteArray): ByteArray {
        require(pin.matches(Regex("[0-9]{6}")) && challenge.size == 400)
        check(linkKey == null)
        val group = SRP6StandardGroups.rfc5054_3072
        val server = BigInteger(1, challenge.copyOfRange(16, 400))
        require(server > BigInteger.ONE && server < group.n)
        val client = SRP6Client()
        client.init(group, SHA256Digest(), SecureRandom())
        val public = client.generateClientCredentials(
            challenge.copyOf(16), "TodosSync".toByteArray(), pin.toByteArray())
        val a = BigIntegers.asUnsignedByteArray(384, public)
        val shared = BigIntegers.asUnsignedByteArray(384, client.calculateSecret(server))
        val transcript = sha256(challenge + a + fingerprint.toByteArray() + hello)
        // RFC 5869 extract and one SHA-256 expansion block per label.
        val prk = hmac(transcript, shared)
        fun expand(label: String) = hmac(prk, label.toByteArray() + byteArrayOf(1))
        linkKey = expand("TodosSync link")
        return a + hmac(expand("TodosSync proof"), transcript)
    }

    fun finish(sealed: ByteArray): String {
        require(sealed.size in 29..2048)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(checkNotNull(linkKey), "AES"),
            GCMParameterSpec(128, sealed.copyOf(12)))
        linkKey = null
        val link = cipher.doFinal(sealed, 12, sealed.size - 12).decodeToString()
        require(link.startsWith("todos-sync://pair?fingerprint=$fingerprint&"))
        require(link.count { it == '?' } == 1 && !link.contains("&fingerprint="))
        return link
    }

    private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    private fun hmac(key: ByteArray, bytes: ByteArray) = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256"))
        doFinal(bytes)
    }
}
