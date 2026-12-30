package app.linka.client.bridge

import app.linka.client.protocol.BridgeItem
import app.linka.client.protocol.BridgeMonitor
import app.linka.client.protocol.BridgeMonitors
import app.linka.client.protocol.BridgeReject
import app.linka.client.protocol.BridgeRules
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class BridgeTest {
    private val hex = "000102030405060708090a0b0c0d0e0f00000068e5cf8b01000000000a00746578742f706c61696e04000000686f6c61"
    private fun unhex(s: String) = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    @Test fun limitsFilenameByBytesWithoutBreakingUnicode() {
        val name = BridgeRules.sanitizeFilename("📎".repeat(100) + ".pdf", BridgeItem.KIND_FILE)
        assertTrue(name.endsWith(".pdf"))
        assertTrue(name.toByteArray().size <= 180)
        assertEquals(name, String(name.toByteArray()))
        assertTrue(BridgeRules.sanitizeFilename("a." + "b".repeat(300), BridgeItem.KIND_FILE).toByteArray().size <= 180)
    }

    @Test fun itemVectorMatchesSwift() {
        val item = BridgeItem(ByteArray(16) { it.toByte() }, BridgeItem.SOURCE_PHONE, BridgeItem.KIND_TEXT,
            1_700_000_000_000L, "", "text/plain", "hola".toByteArray())
        assertEquals(hex, item.encode().joinToString("") { "%02x".format(it) })
        val decoded = BridgeItem.decode(unhex(hex))
        assertArrayEquals(item.id, decoded.id)
        assertEquals(BridgeItem.SOURCE_PHONE, decoded.source)
        assertEquals(BridgeItem.KIND_TEXT, decoded.kind)
        assertEquals(1_700_000_000_000L, decoded.timestampMs)
        assertEquals("text/plain", decoded.mime)
        assertArrayEquals("hola".toByteArray(), decoded.content)
        // Trailing fields from a future minor version are ignored.
        assertEquals("hola", String(BridgeItem.decode(unhex(hex) + byteArrayOf(1, 2, 3)).content))
        val badSource = unhex(hex).also { it[17] = 9 }
        assertTrue(runCatching { BridgeItem.decode(badSource) }.isFailure)
    }

    @Test fun rejectAndMonitorsRoundTrip() {
        val id = ByteArray(16) { 7 }
        val reject = BridgeReject.decode(BridgeReject(id, "File too large").encode())
        assertArrayEquals(id, reject.id)
        assertEquals("File too large", reject.message)
        val monitors = BridgeMonitors(listOf(BridgeMonitor(3, "Monitor 1"), BridgeMonitor(50, "Monitor 2")))
        assertEquals(monitors.displays, BridgeMonitors.decode(monitors.encode()).displays)
    }

    @Test fun rulesValidationAndSanitize() {
        assertEquals(25 * 1024 * 1024, BridgeRules.MAX_ITEM_BYTES)
        val id = ByteArray(16) { 1 }
        fun item(kind: Int, content: ByteArray, filename: String = "f", mime: String = "m") =
            BridgeItem(id, BridgeItem.SOURCE_PHONE, kind, 1, filename, mime, content)
        assertNull(BridgeRules.errorFor(item(BridgeItem.KIND_TEXT, "hola".toByteArray())))
        assertEquals("Empty bridge item.", BridgeRules.errorFor(item(BridgeItem.KIND_FILE, ByteArray(0))))
        assertEquals("File too large (25.0MB). Maximum is 25MB.",
            BridgeRules.errorFor(item(BridgeItem.KIND_FILE, ByteArray(BridgeRules.MAX_ITEM_BYTES + 1))))
        assertEquals("Invalid text message.",
            BridgeRules.errorFor(item(BridgeItem.KIND_TEXT, byteArrayOf(0xFF.toByte(), 0xFE.toByte()))))
        assertEquals("passwd", BridgeRules.sanitizeFilename("../../etc/passwd", BridgeItem.KIND_FILE))
        assertEquals("foto.png", BridgeRules.sanitizeFilename("C:\\Users\\a\\foto.png", BridgeItem.KIND_IMAGE))
        assertEquals("image.png", BridgeRules.sanitizeFilename("   ", BridgeItem.KIND_IMAGE))
        assertEquals("file", BridgeRules.sanitizeFilename("", BridgeItem.KIND_FILE))
        val cleanText = BridgeRules.sanitize(item(BridgeItem.KIND_TEXT, "hi".toByteArray(), "x.exe", "text/html"))
        assertEquals("", cleanText.filename)
        assertEquals("text/plain", cleanText.mime)
    }

    private fun entry(n: Int, size: Int, dir: File): BridgeEntry {
        val id = ByteArray(16) { n.toByte() }
        val file = File(dir, "%02x".format(n)).apply { writeBytes(ByteArray(4)) }
        return BridgeEntry(id, BridgeItem.SOURCE_PC, BridgeItem.KIND_FILE, n.toLong(), "f$n.bin",
            "application/octet-stream", size, null, file)
    }

    @Test fun feedMaterializesBoundAndEvicts() {
        val dir = Files.createTempDirectory("linka-bridge-test").toFile()
        val feed = BridgeFeed(dir)
        val item = BridgeItem(ByteArray(16) { 3 }, BridgeItem.SOURCE_PHONE, BridgeItem.KIND_IMAGE, 10,
            "foto.png", "image/png", byteArrayOf(1, 2, 3))
        val entry = feed.materialize(item)
        assertEquals(3, entry.size)
        assertTrue(entry.isImage)
        assertTrue(entry.file!!.exists())
        assertArrayEquals(byteArrayOf(1, 2, 3), entry.file!!.readBytes())
        feed.add(entry)
        assertEquals(1, feed.entries.size)
        assertEquals(3, feed.totalBytes)

        val text = feed.materialize(BridgeItem(ByteArray(16) { 4 }, BridgeItem.SOURCE_PC, BridgeItem.KIND_TEXT, 11,
            "", "text/plain", "hola".toByteArray()))
        assertNull(text.file)
        assertEquals("hola", text.text)
        feed.add(text)

        // 30-item cap evicts the oldest and deletes its cached file.
        val d2 = Files.createTempDirectory("linka-bridge-test2").toFile()
        val second = BridgeFeed(d2)
        for (i in 1..BridgeRules.MAX_ITEMS) second.add(entry(i, 4, d2))
        assertEquals(30, second.entries.size)
        val oldestFile = second.entries.first().file!!
        val evicted = second.add(entry(31, 4, d2))
        assertEquals(1, evicted.size)
        assertArrayEquals(ByteArray(16) { 1 }, evicted[0])
        assertFalse(oldestFile.exists())
        assertEquals(30, second.entries.size)
        assertArrayEquals(ByteArray(16) { 2 }, second.entries.first().id)

        // 64 MiB total cap evicts oldest even under the item count.
        val d3 = Files.createTempDirectory("linka-bridge-test3").toFile()
        val big = BridgeFeed(d3)
        val mb = 1024 * 1024
        big.add(entry(1, 25 * mb, d3))
        big.add(entry(2, 25 * mb, d3))
        val ev = big.add(entry(3, 15 * mb, d3))
        assertArrayEquals(ByteArray(16) { 1 }, ev[0])
        assertEquals(2, big.entries.size)
        assertEquals(40 * mb, big.totalBytes)
        val secondId = ByteArray(16) { 2 }
        assertTrue(big.remove(secondId))
        assertEquals(1, big.entries.size)
        assertFalse(big.remove(ByteArray(16) { 9 }))
        big.clear()
        assertEquals(0, big.entries.size)
        assertEquals(0, big.totalBytes)
        assertNotNull(feed.entries.firstOrNull())
        feed.wipe()
        assertFalse(dir.exists())
        d2.deleteRecursively(); d3.deleteRecursively()
    }
}
