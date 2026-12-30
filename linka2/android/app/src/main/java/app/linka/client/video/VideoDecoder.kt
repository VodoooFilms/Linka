package app.linka.client.video

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.SystemClock
import android.view.Surface
import java.util.ArrayDeque
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Hardware H.264 decoder feeding a Surface directly (no compose/copy).
 * Configured lazily from the first keyframe's in-band SPS/PPS.
 * ACKs every frame after release; drops non-keyframes under pressure.
 */
class VideoDecoder(private val listener: Listener) {
    interface Listener {
        fun onAck(streamId: Long, frameId: Long, decodeUs: Long)
        fun onFirstFrame(streamId: Long)
        fun onError()
    }

    private data class InFrame(
        val streamId: Long,
        val frameId: Long,
        val ptsUs: Long,
        val keyframe: Boolean,
        val data: ByteArray,
        val enqueuedAtNs: Long,
    )

    private val queue = ArrayBlockingQueue<InFrame>(4)
    private val pendingAcks = ArrayDeque<InFrame>()
    @Volatile private var activeStream = -1L
    @Volatile private var released = false

    @Volatile var framesDecoded: Long = 0
        private set
    @Volatile var framesDropped: Long = 0
        private set
    @Volatile private var avgDecodeUs: Long = 0

    @Volatile private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private var configured = false
    private var firstFrameNotified = false
    @Volatile private var streamW = 0
    @Volatile private var streamH = 0
    @Volatile private var running = false
    // Codec lifecycle is confined to the decoder thread (MediaCodec is not thread-safe
    // across stop/release while another thread dequeues). UI calls only set flags.
    @Volatile private var resetRequested = false
    @Volatile private var detachRequested = false
    private var thread: Thread? = null

    fun attachSurface(surface: Surface) {
        this.surface = surface
    }

    fun detachSurface() {
        detachRequested = true
        surface = null
    }

    /** New stream (mode toggle): reset so the next keyframe reconfigures. */
    fun resetStream(streamId: Long, width: Int, height: Int) {
        activeStream = streamId
        streamW = width
        streamH = height
        queue.clear()
        resetRequested = true
    }

    fun queue(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {
        if (released || activeStream != streamId) return
        val frame = InFrame(streamId, frameId, ptsUs, keyframe, data, System.nanoTime())
        if (!queue.offer(frame)) {
            drop(frame)
            return
        }
        ensureThread()
    }

    fun statsAvgDecodeUs(): Long = avgDecodeUs

    @Synchronized fun release() {
        released = true
        running = false
        thread?.interrupt()
        thread = null
    }

    // MARK: decoder thread

    @Synchronized private fun ensureThread() {
        if (running || released) return
        running = true
        thread = Thread({ loop() }, "linka-decoder").apply { start() }
    }

    private fun loop() {
        try {
            while (running) {
                if (resetRequested) {
                    resetRequested = false
                    stopCodec()
                    framesDecoded = 0
                    framesDropped = 0
                    avgDecodeUs = 0
                    firstFrameNotified = false
                }
                if (detachRequested) {
                    detachRequested = false
                    stopCodec()
                }
                val frame = try {
                    // New video wakes poll immediately. Idle screens need no per-frame polling.
                    queue.poll(if (pendingAcks.isEmpty()) 500L else 12L, TimeUnit.MILLISECONDS)
                } catch (_: InterruptedException) {
                    return
                }
                if (frame != null && frame.streamId == activeStream) {
                    if (resetRequested || detachRequested) {
                        resetRequested = false
                        detachRequested = false
                        stopCodec()
                    }
                    val surf = surface
                    if (surf == null || !surf.isValid) {
                        drop(frame)
                    } else if (!configured) {
                        if (!frame.keyframe) {
                            drop(frame)
                        } else if (!runCatching { configure(frame.data, surf) }.getOrDefault(false)) {
                            stopCodec()
                            listener.onError()
                            drop(frame)
                        } else {
                            feedAndDrain(frame)
                        }
                    } else {
                        feedAndDrain(frame)
                    }
                }
                // Drain even without new input: a static screen sends ~no frames,
                // and decoders often need a nudge (and time) to release the first one.
                if (pendingAcks.isNotEmpty()) codec?.let { c ->
                    try {
                        drain(c, maxFrames = 4)
                    } catch (e: Exception) {
                        android.util.Log.e("linka-decoder", "drain failed, resetting codec", e)
                        stopCodec()
                    }
                }
            }
        } finally {
            stopCodec()
        }
    }

    private fun feedAndDrain(frame: InFrame) {
        val c = codec ?: return
        try {
            feed(c, frame)
            drain(c, maxFrames = 4)
        } catch (e: Exception) {
            android.util.Log.e("linka-decoder", "decode failed, resetting codec", e)
            drop(frame)
            // Codec wedged (e.g. mid-stream reconfigure): drop it, next keyframe rebuilds.
            stopCodec()
        }
    }

    private fun configure(accessUnit: ByteArray, surface: Surface): Boolean {
        val (sps, pps) = extractSpsPps(accessUnit)
        if (sps == null) return false
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, streamW, streamH)
        format.setByteBuffer("csd-0", java.nio.ByteBuffer.wrap(sps))
        if (pps != null) format.setByteBuffer("csd-1", java.nio.ByteBuffer.wrap(pps))
        format.setInteger(MediaFormat.KEY_FRAME_RATE, 30)
        val created = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec = created
        created.configure(format, surface, null, 0)
        created.start()
        configured = true
        return true
    }

    private fun feed(c: MediaCodec, frame: InFrame) {
        val index = c.dequeueInputBuffer(10_000)
        if (index < 0) {
            // No input buffer free: drop non-keyframes, this keeps latency bounded.
            drop(frame)
            return
        }
        val input = c.getInputBuffer(index)!!
        input.clear()
        val toCopy = frame.data.size
        input.put(frame.data, 0, toCopy)
        c.queueInputBuffer(index, 0, toCopy, frame.ptsUs, 0)
        pendingAcks.add(frame)
    }

    private fun drain(c: MediaCodec, maxFrames: Int) {
        var count = 0
        while (count < maxFrames) {
            val info = MediaCodec.BufferInfo()
            val index = c.dequeueOutputBuffer(info, 0)
            when {
                index >= 0 -> {
                    c.releaseOutputBuffer(index, true)
                    framesDecoded++
                    val ack = pendingAcks.poll()
                    if (ack != null) {
                        val decodeUs = (System.nanoTime() - ack.enqueuedAtNs) / 1000
                        avgDecodeUs = if (avgDecodeUs == 0L) decodeUs else (avgDecodeUs * 7 + decodeUs) / 8
                        listener.onAck(ack.streamId, ack.frameId, decodeUs)
                    }
                    if (!firstFrameNotified && ack != null) {
                        firstFrameNotified = true
                        listener.onFirstFrame(ack.streamId)
                    }
                    count++
                }
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {}
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                else -> break
            }
        }
    }

    private fun drop(frame: InFrame) {
        framesDropped++
        listener.onAck(frame.streamId, frame.frameId, 0)
    }

    private fun stopCodec() {
        firstFrameNotified = false
        while (pendingAcks.isNotEmpty()) drop(pendingAcks.removeFirst())
        try {
            codec?.stop()
        } catch (_: Exception) {
        }
        try {
            codec?.release()
        } catch (_: Exception) {
        }
        codec = null
        configured = false
    }

    companion object {
        /** Split an Annex-B access unit, returning SPS/PPS NALs (with start codes). */
        fun extractSpsPps(au: ByteArray): Pair<ByteArray?, ByteArray?> {
            var sps: ByteArray? = null
            var pps: ByteArray? = null
            var i = 0
            while (i + 4 <= au.size) {
                var start = -1
                var headerLen = 4
                var j = i
                while (j + 3 < au.size) {
                    if (au[j] == 0.toByte() && au[j + 1] == 0.toByte() && au[j + 2] == 1.toByte()) {
                        start = j; headerLen = 3; break
                    }
                    if (au[j] == 0.toByte() && au[j + 1] == 0.toByte() && au[j + 2] == 0.toByte() && au[j + 3] == 1.toByte()) {
                        start = j; headerLen = 4; break
                    }
                    j++
                }
                if (start < 0 || start + headerLen >= au.size) break
                val nalType = au[start + headerLen].toInt() and 0x1F
                // Find next start code to bound the NAL.
                var end = au.size
                var k = start + headerLen + 1
                while (k + 3 < au.size) {
                    if (au[k] == 0.toByte() && au[k + 1] == 0.toByte() && (au[k + 2] == 1.toByte() || (au[k + 2] == 0.toByte() && k + 3 < au.size && au[k + 3] == 1.toByte()))) {
                        end = k
                        break
                    }
                    k++
                }
                when (nalType) {
                    7 -> if (sps == null) sps = au.copyOfRange(start, end)
                    8 -> if (pps == null) pps = au.copyOfRange(start, end)
                }
                i = end
                if (sps != null && pps != null) break
            }
            return sps to pps
        }
    }
}
