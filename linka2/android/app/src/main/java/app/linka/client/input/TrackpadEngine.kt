package app.linka.client.input

import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.roundToInt

/** Touch inside the preview is absolute. Gestures starting in its margins remain relative. */
class TrackpadEngine(
    private val sink: Sink,
    private val touchSlopPx: Float = 12f,
    private val baseGain: Float = 1.25f,
) {
    interface Sink {
        fun motion(dx: Float, dy: Float, nx: Float, ny: Float) = mouse(ACTION_MOVE, BUTTON_LEFT, nx, ny)
        fun mouse(action: Int, button: Int, nx: Float, ny: Float)
        fun scroll(nx: Float, ny: Float, dx: Int, dy: Int, phase: Int)
    }

    private class Finger(var x: Float, var y: Float, val startX: Float, val startY: Float, val startMs: Long)

    private val fingers = LinkedHashMap<Int, Finger>()
    private var rectW = 1f
    private var rectH = 1f
    private var streamW = 1f
    private var streamH = 1f

    var cursorX = 0.5f
        private set
    var cursorY = 0.5f
        private set

    private var maxFingers = 0
    private var moved = false
    private var scrolling = false
    private var dragging = false
    private var pendingDrag = false
    private var frozen = false
    private var lastTapUpMs = -10_000L
    private var lastMoveMs = 0L
    private var gestureStartMs = 0L

    private var velX = 0f
    private var velY = 0f
    private var momentum = false
    private var momentumLastMs = 0L
    private var fracX = 0f
    private var fracY = 0f

    val momentumActive: Boolean get() = momentum

    fun setGeometry(rectWidth: Float, rectHeight: Float, streamWidth: Int, streamHeight: Int) {
        rectW = rectWidth.coerceAtLeast(1f)
        rectH = rectHeight.coerceAtLeast(1f)
        streamW = streamWidth.coerceAtLeast(1).toFloat()
        streamH = streamHeight.coerceAtLeast(1).toFloat()
    }

    var direct = false
        private set
    private var left = 0f
    private var top = 0f
    private var width = 0f
    private var height = 0f

    fun setPreview(x: Float, y: Float, w: Float, h: Float) {
        left = x
        top = y
        width = w
        height = h
    }

    private fun point(x: Float, y: Float) {
        cursorX = ((x - left) / width).coerceIn(0f, 1f)
        cursorY = ((y - top) / height).coerceIn(0f, 1f)
        sink.mouse(ACTION_MOVE, BUTTON_LEFT, cursorX, cursorY)
    }

    fun down(id: Int, x: Float, y: Float, timeMs: Long) {
        if (fingers.isEmpty()) {
            stopMomentum()
            direct = width > 0 && height > 0 && x >= left && x < left + width && y >= top && y < top + height
            if (direct) point(x, y)
            gestureStartMs = timeMs
            maxFingers = 0
            moved = false
            scrolling = false
            dragging = false
            frozen = false
            pendingDrag = timeMs - lastTapUpMs < DOUBLE_TAP_MS
        }
        fingers[id] = Finger(x, y, x, y, timeMs)
        maxFingers = maxOf(maxFingers, fingers.size)
        if (fingers.size > 1) pendingDrag = false
        lastMoveMs = timeMs
    }

    fun move(id: Int, x: Float, y: Float) {
        fingers[id]?.let { it.x = x; it.y = y }
    }

    /** Call after updating every pointer of one MotionEvent sample with [move]. */
    fun commitMove(timeMs: Long, previous: Map<Int, Pair<Float, Float>>) {
        val dtMs = (timeMs - lastMoveMs).coerceAtLeast(1).toFloat()
        val dt = dtMs / 1000f
        lastMoveMs = timeMs
        when {
            fingers.size == 1 && maxFingers == 1 && !frozen -> {
                val (id, f) = fingers.entries.first()
                val prev = previous[id] ?: return
                if (!moved && hypot(f.x - f.startX, f.y - f.startY) > touchSlopPx) {
                    moved = true
                    if (pendingDrag) {
                        dragging = true
                        sink.mouse(ACTION_MOVE_DOWN, BUTTON_LEFT, cursorX, cursorY)
                    }
                }
                if (!moved) return
                if (direct) {
                    point(f.x, f.y)
                    return
                }
                val dx = f.x - prev.first
                val dy = f.y - prev.second
                val speed = hypot(dx, dy) / dtMs // px per ms
                val gain = baseGain * (1f + speed.coerceAtMost(4f) * ACCEL)
                cursorX = (cursorX + dx / rectW * gain).coerceIn(0f, 1f)
                cursorY = (cursorY + dy / rectH * gain).coerceIn(0f, 1f)
                sink.motion(dx / rectW * gain, dy / rectH * gain, cursorX, cursorY)
            }
            fingers.size == 2 -> {
                var dx = 0f; var dy = 0f; var sx = 0f; var sy = 0f
                for ((id, f) in fingers) {
                    val p = previous[id] ?: return
                    dx += (f.x - p.first) / 2f; dy += (f.y - p.second) / 2f
                    sx += (f.x - f.startX) / 2f; sy += (f.y - f.startY) / 2f
                }
                if (!moved && hypot(sx, sy) > touchSlopPx) {
                    moved = true
                    scrolling = true
                    velX = 0f; velY = 0f; fracX = 0f; fracY = 0f
                    sink.scroll(cursorX, cursorY, 0, 0, PHASE_BEGIN)
                }
                if (!scrolling) return
                val sdx = dx * streamW / rectW
                val sdy = dy * streamH / rectH
                velX = 0.6f * velX + 0.4f * (sdx / dt)
                velY = 0.6f * velY + 0.4f * (sdy / dt)
                emitScroll(sdx, sdy, PHASE_CHANGE)
            }
        }
    }

    fun up(id: Int, timeMs: Long) {
        if (fingers.remove(id) == null) return
        if (scrolling && fingers.size < 2) {
            scrolling = false
            frozen = true
            sink.scroll(cursorX, cursorY, 0, 0, PHASE_END)
            if (timeMs - lastMoveMs < 80 && hypot(velX, velY) > MOMENTUM_MIN_START) {
                momentum = true
                momentumLastMs = timeMs
            }
        }
        if (fingers.isNotEmpty()) return
        val duration = timeMs - gestureStartMs
        when {
            dragging -> {
                dragging = false
                sink.mouse(ACTION_MOVE_UP, BUTTON_LEFT, cursorX, cursorY)
            }
            !moved && duration < TAP_MS && maxFingers == 1 -> {
                click(BUTTON_LEFT)
                lastTapUpMs = timeMs
                return
            }
            !moved && duration < TAP_MS && maxFingers == 2 -> click(BUTTON_RIGHT)
        }
        lastTapUpMs = -10_000L
    }

    fun cancel() {
        if (dragging) sink.mouse(ACTION_MOVE_UP, BUTTON_LEFT, cursorX, cursorY)
        if (scrolling) sink.scroll(cursorX, cursorY, 0, 0, PHASE_END)
        fingers.clear()
        lastTapUpMs = -10_000L
        scrolling = false
        dragging = false
        stopMomentum()
    }

    /** Advances scroll momentum; returns true while more ticks are needed. */
    fun tick(timeMs: Long): Boolean {
        if (!momentum) return false
        val dt = ((timeMs - momentumLastMs).coerceAtLeast(1)) / 1000f
        momentumLastMs = timeMs
        val decay = exp(-dt / MOMENTUM_TAU_S)
        velX *= decay; velY *= decay
        if (hypot(velX, velY) < MOMENTUM_MIN_KEEP) {
            stopMomentum()
            return false
        }
        emitScroll(velX * dt, velY * dt, PHASE_MOMENTUM)
        return true
    }

    private fun stopMomentum() {
        if (!momentum) return
        momentum = false
        sink.scroll(cursorX, cursorY, 0, 0, PHASE_MOMENTUM)
    }

    private fun emitScroll(dx: Float, dy: Float, phase: Int) {
        fracX += dx; fracY += dy
        val ix = fracX.roundToInt()
        val iy = fracY.roundToInt()
        if (ix == 0 && iy == 0 && phase == PHASE_MOMENTUM) return
        fracX -= ix; fracY -= iy
        if (ix != 0 || iy != 0 || phase == PHASE_MOMENTUM) sink.scroll(cursorX, cursorY, ix, iy, phase)
    }

    private fun click(button: Int) {
        sink.mouse(ACTION_MOVE_DOWN, button, cursorX, cursorY)
        sink.mouse(ACTION_MOVE_UP, button, cursorX, cursorY)
    }

    /** Host cursor feedback; ignored mid-gesture so local motion is never fought. */
    fun setCursor(nx: Float, ny: Float) {
        if (fingers.isNotEmpty()) return
        cursorX = nx.coerceIn(0f, 1f)
        cursorY = ny.coerceIn(0f, 1f)
    }

    companion object {
        const val ACTION_MOVE = 0
        const val ACTION_MOVE_DOWN = 1
        const val ACTION_MOVE_UP = 2
        const val BUTTON_LEFT = 0
        const val BUTTON_RIGHT = 1
        const val PHASE_BEGIN = 0
        const val PHASE_CHANGE = 1
        const val PHASE_END = 2
        const val PHASE_MOMENTUM = 3

        const val TAP_MS = 250L
        const val DOUBLE_TAP_MS = 300L
        const val ACCEL = 0.35f
        const val MOMENTUM_TAU_S = 0.35f
        const val MOMENTUM_MIN_START = 250f
        const val MOMENTUM_MIN_KEEP = 20f
    }
}
