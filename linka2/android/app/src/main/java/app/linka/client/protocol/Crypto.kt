package app.linka.client.protocol

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object LinkaCrypto {
    private val ecParams: ECParameterSpec by lazy {
        val params = AlgorithmParameters.getInstance("EC")
        params.init(ECGenParameterSpec("secp256r1"))
        params.getParameterSpec(ECParameterSpec::class.java)
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hmacSha256(salt, ikm)
        var out = ByteArray(0)
        var block = ByteArray(0)
        var counter = 1
        while (out.size < length) {
            block = hmacSha256(prk, block + info + byteArrayOf(counter.toByte()))
            out += block
            counter++
        }
        return out.copyOf(length)
    }

    fun sasCode(transcript: ByteArray): String {
        val digest = sha256(Proto.SAS_INFO.toByteArray(Charsets.US_ASCII) + transcript)
        var value = 0L
        for (i in 0..3) value = value or ((digest[i].toLong() and 0xFF) shl (8 * i))
        return String.format("%06d", value % 1_000_000)
    }

    class SessionKeys(val hostToClient: ByteArray, val clientToHost: ByteArray, val confirm: ByteArray) {
        fun macHost(transcript: ByteArray): ByteArray =
            hmacSha256(confirm, "host".toByteArray(Charsets.US_ASCII) + transcript)
        fun macClient(transcript: ByteArray): ByteArray =
            hmacSha256(confirm, "client".toByteArray(Charsets.US_ASCII) + transcript)
    }

    fun deriveKeys(sharedSecretZ: ByteArray, pairSecret: ByteArray?, transcript: ByteArray): SessionKeys {
        val ikm = if (pairSecret != null) sharedSecretZ + pairSecret else sharedSecretZ
        val okm = hkdfSha256(ikm, transcript, Proto.KEYS_INFO.toByteArray(Charsets.US_ASCII), 96)
        return SessionKeys(okm.copyOfRange(0, 32), okm.copyOfRange(32, 64), okm.copyOfRange(64, 96))
    }

    /// Per-direction AES-256-GCM frame cipher (nonce = u64 seq LE || 4 zero bytes).
    class FrameCipher(key: ByteArray) {
        private val keySpec = SecretKeySpec(key, "AES")
        var seq: Long = 0
            private set

        private fun nonceFor(s: Long): ByteArray {
            val nonce = ByteArray(12)
            for (i in 0..7) nonce[i] = ((s shr (8 * i)) and 0xFF).toByte()
            return nonce
        }

        fun seal(channel: Int, type: Int, body: ByteArray): ByteArray {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, keySpec, GCMParameterSpec(128, nonceFor(seq)))
            cipher.updateAAD(byteArrayOf(channel.toByte(), type.toByte()))
            val sealed = cipher.doFinal(body)
            seq++
            return sealed
        }

        fun open(channel: Int, type: Int, body: ByteArray): ByteArray {
            require(body.size >= 16) { "frame too short to decrypt" }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, keySpec, GCMParameterSpec(128, nonceFor(seq)))
            cipher.updateAAD(byteArrayOf(channel.toByte(), type.toByte()))
            val plain = cipher.doFinal(body)
            seq++
            return plain
        }
    }

    fun newKeyPair(): KeyPair {
        val gen = KeyPairGenerator.getInstance("EC")
        gen.initialize(ECGenParameterSpec("secp256r1"), SecureRandom())
        return gen.generateKeyPair()
    }

    fun publicBytes65(publicKey: PublicKey): ByteArray {
        val ecPublic = publicKey as java.security.interfaces.ECPublicKey
        val out = ByteArray(65)
        out[0] = 0x04
        writePadded32(ecPublic.w.affineX, out, 1)
        writePadded32(ecPublic.w.affineY, out, 33)
        return out
    }

    private fun writePadded32(value: BigInteger, out: ByteArray, offset: Int) {
        val bytes = value.toByteArray()
        val srcPos = maxOf(0, bytes.size - 32)
        val len = minOf(32, bytes.size - srcPos)
        System.arraycopy(bytes, srcPos, out, offset + (32 - len), len)
    }

    fun publicFromBytes65(bytes: ByteArray): PublicKey {
        require(bytes.size == 65 && bytes[0].toInt() == 4) { "bad uncompressed point" }
        val x = BigInteger(1, bytes.copyOfRange(1, 33))
        val y = BigInteger(1, bytes.copyOfRange(33, 65))
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), ecParams))
    }

    fun privateFromScalar(scalar: ByteArray): PrivateKey =
        KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, scalar), ecParams))

    fun sharedSecret(privateKey: PrivateKey, peerPublicBytes: ByteArray): ByteArray {
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(privateKey)
        agreement.doPhase(publicFromBytes65(peerPublicBytes), true)
        val secret = agreement.generateSecret()
        // JCA returns the X coordinate; normalize to exactly 32 bytes.
        return when {
            secret.size == 32 -> secret
            secret.size > 32 -> secret.copyOfRange(secret.size - 32, secret.size)
            else -> ByteArray(32 - secret.size) + secret
        }
    }

    fun randomBytes(n: Int): ByteArray = ByteArray(n).also { SecureRandom().nextBytes(it) }

    fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

    fun transcriptOf(helloCBody: ByteArray, helloHBody: ByteArray, revealBody: ByteArray): ByteArray =
        sha256(helloCBody + helloHBody + revealBody)
}
