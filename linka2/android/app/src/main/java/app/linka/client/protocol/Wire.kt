package app.linka.client.protocol

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt

object Proto {
    const val PORT = 37920
    const val SERVICE_TYPE = "_linka._tcp"
    const val MAGIC = "LNKA"
    const val SAS_INFO = "linka/2 sas"
    const val KEYS_INFO = "linka/2 keys"
    const val MAJOR = 1
    const val MINOR = 0

    const val CH_CONTROL = 0
    const val CH_VIDEO = 1
    const val CH_CURSOR = 2
    const val CH_INPUT = 3

    // Control types
    const val T_HELLO_C = 0x01
    const val T_HELLO_H = 0x02
    const val T_AUTH_H = 0x03
    const val T_AUTH_C = 0x04
    const val T_AUTH_FAIL = 0x05
    const val T_SAS_OK = 0x06
    const val T_PAIR = 0x07
    const val T_REVEAL = 0x08
    const val T_DEVICE_INFO = 0x10
    const val T_CONFIG_REQ = 0x11
    const val T_CONFIG = 0x12
    const val T_MODE_SET = 0x13
    const val T_PING = 0x14
    const val T_PONG = 0x15
    const val T_STATS = 0x16
    const val T_KEYFRAME_REQ = 0x17
    const val T_NOTICE = 0x18
    const val T_CLIPBOARD = 0x19
    const val T_BYE = 0x1A

    // Bridge (v1 minor append; older peers ignore unknown control types)
    const val T_BRIDGE_ITEM = 0x1B
    const val T_BRIDGE_CLEAR = 0x1C
    const val T_BRIDGE_SYNC_REQ = 0x1D
    const val T_BRIDGE_REJECT = 0x1E
    const val T_BRIDGE_REMOVE = 0x1F
    const val T_BRIDGE_CAPTURE_REQ = 0x22
    const val T_BRIDGE_CAPTURE_DONE = 0x23
    const val T_BRIDGE_CAPTURE_ERR = 0x24
    const val T_BRIDGE_MONITORS_REQ = 0x25
    const val T_BRIDGE_MONITORS = 0x26
    const val T_BRIDGE_RECEIPT = 0x27

    const val T_VIDEO_FRAME = 0x20
    const val T_FRAME_ACK = 0x21
    const val T_CURSOR_POS = 0x30

    const val T_TOUCH = 0x50
    const val T_KEY = 0x52
    const val T_TEXT = 0x53
    const val T_SCROLL = 0x54
    const val T_RELATIVE = 0x56
    const val CAP_SCOPED_POINTER = 32L
    const val T_MOUSE = 0x55

    const val AUTH_NONE = 0
    const val AUTH_SAS = 1
    const val AUTH_PAIRED = 2

    const val LINK_LOOPBACK = 0
    const val LINK_NETWORK = 1
    const val LINK_USB = 2

    const val APP_EXTEND = 0
    const val APP_CONTROL = 1

    const val FLAG_HIDPI = 1
    const val FLAG_CLIENT_CURSOR = 2
    const val FLAG_MIRROR = 4
}

class ByteWriter {
    private val out = ByteArrayOutputStream()
    fun u8(v: Int) = apply { out.write(v and 0xFF) }
    fun u16(v: Int) = apply { out.write(v and 0xFF); out.write((v shr 8) and 0xFF) }
    fun i16(v: Int) = u16(v and 0xFFFF)
    fun u32(v: Long) = apply { for (i in 0..3) out.write(((v shr (8 * i)) and 0xFF).toInt()) }
    fun u64(v: Long) = apply { for (i in 0..7) out.write(((v shr (8 * i)) and 0xFF).toInt()) }
    fun f32(v: Float) = u32(v.toRawBits().toLong() and 0xFFFFFFFFL)
    fun raw(b: ByteArray) = apply { out.write(b) }
    fun str(s: String): ByteWriter {
        val b = s.toByteArray(Charsets.UTF_8)
        u16(b.size)
        return raw(b)
    }
    fun blob(b: ByteArray): ByteWriter {
        u32(b.size.toLong())
        return raw(b)
    }
    fun toByteArray(): ByteArray = out.toByteArray()
}

class ByteReader(private val data: ByteArray) {
    var pos = 0
        private set
    val remaining: Int get() = data.size - pos

    private fun need(n: Int) {
        if (remaining < n) throw IndexOutOfBoundsException("truncated: need $n have $remaining")
    }
    fun u8(): Int { need(1); return data[pos++].toInt() and 0xFF }
    fun u16(): Int { need(2); val v = (data[pos].toInt() and 0xFF) or ((data[pos + 1].toInt() and 0xFF) shl 8); pos += 2; return v }
    fun i16(): Int { val v = u16(); return if (v >= 0x8000) v - 0x10000 else v }
    fun u32(): Long { need(4); var v = 0L; for (i in 0..3) v = v or ((data[pos + i].toLong() and 0xFF) shl (8 * i)); pos += 4; return v }
    fun u64(): Long = u32() or (u32() shl 32)
    fun f32(): Float {
        val bits = u32().toInt()
        return java.lang.Float.intBitsToFloat(bits)
    }
    fun raw(n: Int): ByteArray { need(n); val r = data.copyOfRange(pos, pos + n); pos += n; return r }
    fun str(): String = String(raw(u16()), Charsets.UTF_8)
    fun blob(): ByteArray = raw(u32().toInt())
}

data class Frame(val channel: Int, val type: Int, val body: ByteArray) {
    override fun equals(other: Any?): Boolean =
        other is Frame && channel == other.channel && type == other.type && body.contentEquals(other.body)
    override fun hashCode(): Int = 31 * (31 * channel + type) + body.contentHashCode()
}

object Framing {
    const val MAX_LENGTH = 33_554_432

    fun encode(frame: Frame): ByteArray {
        val buf = ByteBuffer.allocate(4 + 2 + frame.body.size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(2 + frame.body.size)
        buf.put(frame.channel.toByte())
        buf.put(frame.type.toByte())
        buf.put(frame.body)
        return buf.array()
    }
}

class FrameSplitter {
    private var buffer = ByteArray(0)

    fun feed(data: ByteArray): List<Frame> {
        buffer += data
        val frames = mutableListOf<Frame>()
        while (buffer.size >= 4) {
            val length = ByteBuffer.wrap(buffer, 0, 4).order(ByteOrder.LITTLE_ENDIAN).int
            require(length in 2..Framing.MAX_LENGTH) { "bad frame length $length" }
            if (buffer.size < 4 + length) break
            val channel = buffer[4].toInt() and 0xFF
            val type = buffer[5].toInt() and 0xFF
            val body = buffer.copyOfRange(6, 4 + length)
            frames += Frame(channel, type, body)
            buffer = buffer.copyOfRange(4 + length, buffer.size)
        }
        return frames
    }
}

fun normalize(v: Float): Int = (v * 65535f).roundToInt().coerceIn(0, 65535)
