package app.linka.client.input

import app.linka.client.protocol.TouchContact
import kotlin.math.hypot

/** Local preview transform. No zoom operation changes the desktop or the decoder size. */
class MonitorGesture(private val slop: Float, private val send: (TouchContact) -> Unit) {
    var scale = 1f
        private set
    var tx = 0f
        private set
    var ty = 0f
        private set
    private var px = 0f
    private var py = 0f
    private var span = 0f
    private var id = -1
    private var dragging = false
    private var startX = 0f
    private var startY = 0f
    private var width = 1f
    private var height = 1f

    // All input coordinates are relative to the center of the untransformed surface.
    fun pinch(x: Float, y: Float, distance: Float, w: Float, h: Float, viewportW: Int, viewportH: Int) {
        cancelFinger()
        if (span > 0 && distance > 0) {
            val next = (scale * distance / span).coerceIn(1f, 5f)
            val mx = ((w * next - viewportW) / 2).coerceAtLeast(0f)
            val my = ((h * next - viewportH) / 2).coerceAtLeast(0f)
            tx = (x - (px - tx) * next / scale).coerceIn(-mx, mx)
            ty = (y - (py - ty) * next / scale).coerceIn(-my, my)
            scale = next
        }
        px = x
        py = y
        span = distance
    }

    private fun emit(action: Int, x: Float, y: Float) {
        val nx = .5f + (x - tx) / (width * scale)
        val ny = .5f + (y - ty) / (height * scale)
        send(TouchContact(id, action, nx.coerceIn(0f, 1f), ny.coerceIn(0f, 1f), 65535, 0))
    }

    fun down(pointer: Int, x: Float, y: Float, w: Float, h: Float) {
        end()
        if (w <= 0 || h <= 0 || kotlin.math.abs(x - tx) > w * scale / 2 ||
            kotlin.math.abs(y - ty) > h * scale / 2) return
        width = w
        height = h
        startX = x
        startY = y
        id = pointer
    }

    fun move(pointer: Int, x: Float, y: Float) {
        if (id < 0 || pointer != id) return
        if (!dragging && hypot(x - startX, y - startY) > slop) {
            emit(0, startX, startY)
            dragging = true
        }
        if (dragging) emit(1, x, y)
    }

    fun up(pointer: Int, x: Float, y: Float) {
        if (id < 0 || pointer != id) return
        // Defer the press until a tap or drag is confirmed, so a pinch never clicks.
        if (!dragging) emit(0, startX, startY)
        emit(2, if (dragging) x else startX, if (dragging) y else startY)
        id = -1
        dragging = false
    }

    private fun cancelFinger() {
        if (dragging) emit(3, startX, startY)
        dragging = false
        id = -1
    }

    fun end(reset: Boolean = false) {
        cancelFinger()
        span = 0f
        if (reset) { scale = 1f; tx = 0f; ty = 0f }
    }
}
