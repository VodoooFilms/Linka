package app.linka.client.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WireTest {
    @Test
    fun byteRoundTrip() {
        val bytes = ByteWriter()
            .u8(0xAB).u16(513).i16(-2).u32(70000L).u64(1L shl 40).f32(59.94f)
            .str("héllo").blob(byteArrayOf(1, 2, 3))
            .toByteArray()
        val r = ByteReader(bytes)
        assertEquals(0xAB, r.u8())
        assertEquals(513, r.u16())
        assertEquals(-2, r.i16())
        assertEquals(70000L, r.u32())
        assertEquals(1L shl 40, r.u64())
        assertEquals(59.94f, r.f32(), 0.001f)
        assertEquals("héllo", r.str())
        assertArrayEquals(byteArrayOf(1, 2, 3), r.blob())
        assertEquals(0, r.remaining)
    }

    @Test
    fun framingSplitAcrossFeeds() {
        val frame = Frame(1, 0x20, byteArrayOf(9, 9, 9))
        val encoded = Framing.encode(frame)
        val splitter = FrameSplitter()
        assertTrue(splitter.feed(encoded.copyOfRange(0, 3)).isEmpty())
        val frames = splitter.feed(encoded.copyOfRange(3, encoded.size))
        assertEquals(1, frames.size)
        assertEquals(frame, frames[0])
    }
}
