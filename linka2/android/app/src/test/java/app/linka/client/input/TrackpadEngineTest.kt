package app.linka.client.input

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TrackpadEngineTest {
    private class Recorder : TrackpadEngine.Sink {
        val events = mutableListOf<String>()
        override fun mouse(action: Int, button: Int, nx: Float, ny: Float) {
            events += "mouse a=$action b=$button x=$nx y=$ny"
        }
        override fun scroll(nx: Float, ny: Float, dx: Int, dy: Int, phase: Int) {
            events += "scroll p=$phase dx=$dx dy=$dy"
        }
    }

    private fun engine(rec: Recorder): TrackpadEngine =
        TrackpadEngine(rec).apply { setGeometry(1000f, 1000f, 640, 360) }

    @Test
    fun dragMovesVirtualCursorRelatively() {
        val rec = Recorder()
        val e = engine(rec)
        e.down(1, 100f, 100f, 0)
        e.move(1, 200f, 100f)
        e.commitMove(16, mapOf(1 to (100f to 100f)))
        assertTrue("cursor moved right", e.cursorX > 0.5f)
        assertTrue(rec.events.any { it.startsWith("mouse a=0") })
        e.up(1, 32)
    }

    @Test
    fun tapClicksAtCurrentCursor() {
        val rec = Recorder()
        val e = engine(rec)
        e.down(1, 300f, 300f, 0)
        e.up(1, 100)
        // down + up pair for left button at the untouched cursor position (0.5, 0.5)
        assertEquals(2, rec.events.size)
        assertTrue(rec.events[0].contains("a=1"))
        assertTrue(rec.events[1].contains("a=2"))
        assertEquals(0.5f, e.cursorX, 0.001f)
    }

    @Test
    fun twoFingerDragScrolls() {
        val rec = Recorder()
        val e = engine(rec)
        e.down(1, 100f, 100f, 0)
        e.down(2, 200f, 100f, 10)
        e.move(1, 100f, 200f)
        e.move(2, 200f, 200f)
        e.commitMove(26, mapOf(1 to (100f to 100f), 2 to (200f to 100f)))
        assertTrue("scroll begin emitted", rec.events.any { it.contains("p=0") })
        assertTrue("scroll change emitted", rec.events.any { it.contains("p=1") })
    }

    @Test fun doubleTapDragReleasesOnceAndIgnoresLateFeedback() {
        val rec = Recorder()
        val e = engine(rec)
        e.down(1, 30f, 900f, 0)
        e.up(1, 40)
        e.down(2, 30f, 900f, 90)
        e.setCursor(0f, 0f)
        e.move(2, 90f, 900f)
        e.commitMove(115, mapOf(2 to (30f to 900f)))
        assertTrue(e.cursorX > 0.5f)
        e.up(2, 135)
        e.cancel()
        assertEquals(listOf(1,2,1,0,2), rec.events.map { it.substringAfter("a=").first().digitToInt() })
    }

    @Test fun previewTapUsesImageCoordinates() {
        val r = Recorder()
        val e = engine(r)
        e.setPreview(0f, 300f, 800f, 400f)
        e.down(1, 200f, 600f, 0)
        assertEquals("mouse a=0 b=0 x=0.25 y=0.75", r.events.single())
        e.up(1, 80)
        assertEquals(3, r.events.size)
        assertTrue(r.events.all { it.endsWith("x=0.25 y=0.75") })
    }

    @Test fun landscapeTracksFingerAndMarginsStayRelative() {
        val r = Recorder()
        val e = engine(r)
        e.setPreview(100f, 0f, 800f, 400f)
        e.down(1, 20f, 200f, 0)
        assertTrue(r.events.isEmpty())
        e.cancel()
        e.down(2, 500f, 100f, 200)
        e.move(2, 700f, 200f)
        e.commitMove(216, mapOf(2 to (500f to 100f)))
        assertEquals("mouse a=0 b=0 x=0.75 y=0.5", r.events.last())
    }
}
