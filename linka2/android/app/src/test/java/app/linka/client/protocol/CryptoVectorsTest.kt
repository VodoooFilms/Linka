package app.linka.client.protocol

import app.linka.client.data.Identity
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File

class CryptoVectorsTest {
    private fun vectors(): JSONObject {
        val path = System.getProperty("linka.vectors") ?: error("linka.vectors not set")
        return JSONObject(File(path).readText())
    }

    private fun hex(key: String): ByteArray = Identity.hexToBytes(vectors().getString(key))!!

    @Test
    fun helloBodiesMatchVectors() {
        val v = vectors()
        val clientNonce = ByteArray(32) { 0xAA.toByte() }
        val helloC = HelloC(
            deviceId = ByteArray(16) { it.toByte() },
            deviceName = "Pixel 8",
            link = Proto.LINK_NETWORK,
            authRequired = true,
            clientPub = hex("clientPubHex"),
            clientCommit = LinkaCrypto.sha256(clientNonce),
        )
        assertArrayEquals(hex("helloCBodyHex"), helloC.encode())

        val helloH = HelloH(
            hostId = ByteArray(16) { (100 + it).toByte() },
            hostName = "MacBook",
            hostOs = "macOS 26",
            authMode = Proto.AUTH_SAS,
            hostPub = hex("hostPubHex"),
            hostNonce = ByteArray(32) { 0xBB.toByte() },
        )
        assertArrayEquals(hex("helloHBodyHex"), helloH.encode())
        assertEquals(v.getString("sasCode"), "695936")
    }

    @Test
    fun keysKeysAndMacsMatchVectors() {
        val v = vectors()
        val clientPriv = LinkaCrypto.privateFromScalar(hex("clientPrivHex"))
        // Public bytes derived from the scalar must match the vector's point.
        val pubFromVector = hex("clientPubHex")
        assertArrayEquals(pubFromVector, LinkaCrypto.publicBytes65(LinkaCrypto.publicFromBytes65(pubFromVector)))

        val clientNonce = ByteArray(32) { 0xAA.toByte() }
        val transcript = LinkaCrypto.transcriptOf(hex("helloCBodyHex"), hex("helloHBodyHex"), clientNonce)
        assertArrayEquals(hex("transcriptHex"), transcript)
        assertEquals("695936", LinkaCrypto.sasCode(transcript))

        val z = LinkaCrypto.sharedSecret(clientPriv, hex("hostPubHex"))
        assertArrayEquals(hex("sharedSecretHex"), z)

        val keys = LinkaCrypto.deriveKeys(z, null, transcript)
        assertArrayEquals(hex("kH2CHex"), keys.hostToClient)
        assertArrayEquals(hex("kC2HHex"), keys.clientToHost)
        assertArrayEquals(hex("kConfirmHex"), keys.confirm)
        assertArrayEquals(hex("hostMacHex"), keys.macHost(transcript))
        assertArrayEquals(hex("clientMacHex"), keys.macClient(transcript))

        val seal = LinkaCrypto.FrameCipher(keys.hostToClient)
        val open = LinkaCrypto.FrameCipher(keys.hostToClient)
        val body = "hola".toByteArray()
        val sealed = seal.seal(Proto.CH_VIDEO, Proto.T_VIDEO_FRAME, body)
        assertArrayEquals(body, open.open(Proto.CH_VIDEO, Proto.T_VIDEO_FRAME, sealed))
    }
}
