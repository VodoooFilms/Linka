package app.linka.client.input

import app.linka.client.protocol.InputBodies
import app.linka.client.protocol.TouchContact
import org.junit.Assert.*
import org.junit.Test

class MonitorGestureTest {
    private val contacts = mutableListOf<TouchContact>()
    private val g = MonitorGesture(8f) { contacts.add(it) }
    private fun pinch(x: Float, span: Float) = g.pinch(x, 0f, span, 800f, 400f, 800, 400)

    @Test fun zoomAtFingerThenPanAndTap() {
        g.down(1, 50f, 0f, 800f, 400f)
        pinch(100f, 100f)
        pinch(100f, 200f)
        assertEquals(-100f, g.tx, .01f)
        pinch(140f, 200f)
        g.end()
        g.up(1, 20f, 0f)
        assertTrue(contacts.isEmpty())
        g.down(2, 140f, 0f, 800f, 400f)
        g.up(2, 141f, 0f)
        assertEquals(listOf(0, 2), contacts.map { it.action })
        assertEquals(.625f, contacts.first().nx, .0001f)
    }

    @Test fun ignoreMarginsAndReleaseOnPinch() {
        g.down(0, 0f, 201f, 800f, 400f)
        g.up(0, 0f, 0f)
        assertTrue(contacts.isEmpty())
        g.down(0, 0f, 0f, 800f, 400f)
        g.move(0, 900f, 0f)
        pinch(0f, 50f)
        assertEquals(listOf(0, 1, 3), contacts.map { it.action })
        assertEquals(1f, contacts[1].nx, 0f)
    }

    @Test fun boundedZoomAndResetAfterRotation() {
        pinch(0f, 10f)
        pinch(9000f, 150f)
        assertEquals(5f, g.scale, 0f)
        assertEquals(1600f, g.tx, 0f)
        g.end(reset = true)
        assertEquals(1f, g.scale, 0f)
        assertEquals(0f, g.tx, 0f)
    }

    @Test fun scopedPackets() {
        val touch = listOf(TouchContact(1, 0, .5f, .25f, 65535, 0))
        assertArrayEquals(InputBodies.touch(touch) + byteArrayOf(42,0,0,0), InputBodies.touch(touch,42))
        assertArrayEquals(byteArrayOf(42,0,0,0,0,0,0,0,0,62,0,0,-128,-66),
            InputBodies.relative(42,0,0,.125f,-.25f))
    }
}
