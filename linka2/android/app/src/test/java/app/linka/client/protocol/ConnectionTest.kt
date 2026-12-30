package app.linka.client.protocol

import app.linka.client.ui.PairLink
import app.linka.client.video.VideoDecoder
import org.junit.Assert.*
import org.junit.Test

class ConnectionTest {
    private val link = "linka://pair?h=192.168.1.24&p=37920&id=" + "ab".repeat(16) + "&t=" + "cd".repeat(32)

    @Test fun acceptsOnlyLinkaPairPayloads() {
        assertEquals("192.168.1.24", PairLink.parse(link)?.host)
        for (bad in listOf(link.dropLast(1), link.replace("pair", "other"), link.replace("37920","65536"),
            link.replace("192.", "450."), "linka:not-a-url", "https://example.org", link.replace("ab", "g0"))) {
            assertNull(PairLink.parse(bad))
        }
    }

    @Test fun qrSecretStaysOffWire() {
        val secret = ByteArray(32) { 90 }
        val handshake = ClientHandshake(ByteArray(16), "Phone", Proto.LINK_NETWORK, pairingToken = secret)
        val body = handshake.start().body
        assertArrayEquals("QR2".toByteArray(), body.takeLast(3).toByteArray())
        assertFalse(body.toList().windowed(32).contains(secret.toList()))
        val hello = HelloH(ByteArray(16), "Mac", "macOS", Proto.AUTH_SAS, ByteArray(65), ByteArray(32))
        assertTrue(handshake.onHelloH(hello.encode()).any { it is ClientHandshake.Event.Failed })
    }

    @Test fun avcParameterSetsSupportBothStartCodeLengths() {
        for (prefix in listOf(byteArrayOf(0,0,1), byteArrayOf(0,0,0,1))) {
            val sps = prefix + byteArrayOf(103, 12, 2)
            val pps = prefix + byteArrayOf(104, 23)
            val actual = VideoDecoder.extractSpsPps(sps + pps + prefix + byteArrayOf(101, 1))
            assertArrayEquals(sps, actual.first)
            assertArrayEquals(pps, actual.second)
        }
    }
}
