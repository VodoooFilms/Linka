package app.linka.client.protocol

data class HelloC(
    val deviceId: ByteArray,
    val deviceName: String,
    val link: Int,
    val authRequired: Boolean,
    val clientPub: ByteArray,
    val clientCommit: ByteArray,
    /** Optional public QR2 marker, never the secret. */
    val pairingMarker: ByteArray? = null,
) {
    fun encode(): ByteArray {
        val w = ByteWriter()
            .raw(Proto.MAGIC.toByteArray(Charsets.US_ASCII))
            .u16(Proto.MAJOR).u16(Proto.MINOR)
            .raw(deviceId).str(deviceName).u8(link).u8(if (authRequired) 1 else 0)
            .raw(clientPub).raw(clientCommit)
        pairingMarker?.let { w.raw(it) }
        return w.toByteArray()
    }

    companion object {
        fun decode(body: ByteArray): HelloC {
            val r = ByteReader(body)
            require(String(r.raw(4), Charsets.US_ASCII) == Proto.MAGIC) { "bad magic" }
            require(r.u16() == Proto.MAJOR) { "bad major" }
            r.u16()
            return HelloC(r.raw(16), r.str(), r.u8(), r.u8() != 0, r.raw(65), r.raw(32))
        }
    }
}

data class HelloH(
    val hostId: ByteArray,
    val hostName: String,
    val hostOs: String,
    val authMode: Int,
    val hostPub: ByteArray,
    val hostNonce: ByteArray,
) {
    fun encode(): ByteArray = ByteWriter()
        .raw(Proto.MAGIC.toByteArray(Charsets.US_ASCII))
        .u16(Proto.MAJOR).u16(Proto.MINOR)
        .raw(hostId).str(hostName).str(hostOs).u8(authMode)
        .raw(hostPub).raw(hostNonce)
        .toByteArray()

    companion object {
        fun decode(body: ByteArray): HelloH {
            val r = ByteReader(body)
            require(String(r.raw(4), Charsets.US_ASCII) == Proto.MAGIC) { "bad magic" }
            require(r.u16() == Proto.MAJOR) { "bad major" }
            r.u16()
            return HelloH(r.raw(16), r.str(), r.str(), r.u8(), r.raw(65), r.raw(32))
        }
    }
}

data class DeviceInfo(
    val screenW: Int, val screenH: Int,
    val xdpi: Float, val ydpi: Float, val maxRefresh: Float,
    val codecs: Long,
    val maxDecodeW: Int, val maxDecodeH: Int,
    val model: String, val osVersion: String,
) {
    fun encode(): ByteArray = ByteWriter()
        .u16(screenW).u16(screenH).f32(xdpi).f32(ydpi).f32(maxRefresh)
        .u32(codecs).u16(maxDecodeW).u16(maxDecodeH).str(model).str(osVersion)
        .toByteArray()
}

data class ConfigReq(
    val width: Int, val height: Int, val refreshHz: Int, val codec: Int,
    val bitrateKbps: Long, val quality: Int, val flags: Int, val appMode: Int,
) {
    fun encode(): ByteArray = ByteWriter()
        .u16(width).u16(height).u16(refreshHz).u8(codec).u32(bitrateKbps)
        .u8(quality).u8(flags).u8(appMode)
        .toByteArray()

    companion object {
        fun decode(body: ByteArray): ConfigReq {
            val r = ByteReader(body)
            return ConfigReq(r.u16(), r.u16(), r.u16(), r.u8(), r.u32(), r.u8(), r.u8(), r.u8())
        }
    }
}

data class Config(
    val streamId: Long,
    val width: Int, val height: Int, val refreshHz: Int, val codec: Int,
    val bitrateKbps: Long, val flags: Int, val appMode: Int,
    val logicalW: Int, val logicalH: Int, val hostCaps: Long,
) {
    companion object {
        fun decode(body: ByteArray): Config {
            val r = ByteReader(body)
            return Config(r.u32(), r.u16(), r.u16(), r.u16(), r.u8(), r.u32(), r.u8(), r.u8(), r.u16(), r.u16(), r.u32())
        }
    }
}

data class PingPong(val seq: Long, val timeUs: Long) {
    fun encode(): ByteArray = ByteWriter().u32(seq).u64(timeUs).toByteArray()
    companion object {
        fun decode(body: ByteArray): PingPong {
            val r = ByteReader(body)
            return PingPong(r.u32(), r.u64())
        }
    }
}

data class Notice(val code: Int, val message: String) {
    companion object {
        fun decode(body: ByteArray): Notice {
            val r = ByteReader(body)
            return Notice(r.u16(), r.str())
        }
    }
}

/** One temporary Bridge item (text, image or file). Content is raw bytes. */
data class BridgeItem(
    val id: ByteArray,
    val source: Int,      // 0 phone, 1 pc
    val kind: Int,        // 0 text, 1 image, 2 file
    val timestampMs: Long,
    val filename: String,
    val mime: String,
    val content: ByteArray,
) {
    fun encode(): ByteArray = ByteWriter()
        .raw(id).u8(source).u8(kind).u64(timestampMs)
        .str(filename).str(mime).blob(content)
        .toByteArray()

    companion object {
        const val SOURCE_PHONE = 0
        const val SOURCE_PC = 1
        const val KIND_TEXT = 0
        const val KIND_IMAGE = 1
        const val KIND_FILE = 2

        fun decode(body: ByteArray): BridgeItem {
            val r = ByteReader(body)
            val id = r.raw(16)
            val source = r.u8()
            val kind = r.u8()
            require(source == SOURCE_PHONE || source == SOURCE_PC) { "bad source" }
            require(kind in KIND_TEXT..KIND_FILE) { "bad kind" }
            return BridgeItem(id, source, kind, r.u64(), r.str(), r.str(), r.blob())
        }
    }
}

data class BridgeReject(val id: ByteArray, val message: String) {
    fun encode(): ByteArray = ByteWriter().raw(id).str(message).toByteArray()
    companion object {
        fun decode(body: ByteArray): BridgeReject {
            val r = ByteReader(body)
            return BridgeReject(r.raw(16), r.str())
        }
    }
}

data class BridgeMonitor(val id: Long, val label: String)

data class BridgeMonitors(val displays: List<BridgeMonitor>) {
    fun encode(): ByteArray {
        val w = ByteWriter().u8(minOf(displays.size, 8))
        for (d in displays.take(8)) w.u32(d.id).str(d.label)
        return w.toByteArray()
    }
    companion object {
        fun decode(body: ByteArray): BridgeMonitors {
            val r = ByteReader(body)
            val n = minOf(r.u8(), 8)
            return BridgeMonitors((0 until n).map { BridgeMonitor(r.u32(), r.str()) })
        }
    }
}

data class TouchContact(
    val id: Int,
    val action: Int, // 0 down, 1 move, 2 up, 3 cancel
    val nx: Float,
    val ny: Float,
    val pressure: Int,
    val size: Int,
)

object InputBodies {
    const val ACTION_MOVE = 0
    const val ACTION_DOWN = 1
    const val ACTION_UP = 2
    const val BUTTON_LEFT = 0
    const val BUTTON_RIGHT = 1
    const val BUTTON_MIDDLE = 2
    const val PHASE_BEGIN = 0
    const val PHASE_CHANGE = 1
    const val PHASE_END = 2
    const val PHASE_MOMENTUM = 3

    fun relative(stream: Long, action: Int, button: Int, dx: Float, dy: Float): ByteArray =
        ByteWriter().u32(stream).u8(action).u8(button).f32(dx).f32(dy).toByteArray()

    fun touch(contacts: List<TouchContact>, stream: Long? = null): ByteArray {
        val w = ByteWriter()
        w.u8(contacts.size)
        for (c in contacts) {
            w.u8(c.id).u8(c.action).u16(normalize(c.nx)).u16(normalize(c.ny))
                .u16(c.pressure.coerceIn(0, 65535)).u16(c.size.coerceIn(0, 65535))
        }
        if (stream != null) w.u32(stream)
        return w.toByteArray()
    }

    fun mouse(action: Int, button: Int, nx: Float, ny: Float): ByteArray =
        ByteWriter().u8(action).u8(button).u16(normalize(nx)).u16(normalize(ny)).toByteArray()

    fun scroll(nx: Float, ny: Float, dx: Int, dy: Int, phase: Int): ByteArray =
        ByteWriter().u16(normalize(nx)).u16(normalize(ny)).i16(dx).i16(dy).u8(phase).toByteArray()

    fun key(action: Int, hidUsage: Int, modifiers: Int): ByteArray =
        ByteWriter().u8(action).u16(hidUsage).u16(modifiers).toByteArray()

    fun text(text: String): ByteArray = ByteWriter().str(text).toByteArray()

    fun frameAck(streamId: Long, frameId: Long, decodeUs: Long): ByteArray =
        ByteWriter().u32(streamId).u32(frameId).u32(decodeUs).toByteArray()
}
