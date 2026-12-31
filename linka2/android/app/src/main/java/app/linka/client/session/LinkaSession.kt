package app.linka.client.session

import app.linka.client.data.PairingStore
import app.linka.client.data.ProfileStore
import app.linka.client.protocol.BridgeItem
import app.linka.client.protocol.BridgeMonitor
import app.linka.client.protocol.BridgeMonitors
import app.linka.client.protocol.BridgeReject
import app.linka.client.protocol.ByteReader
import app.linka.client.protocol.ByteWriter
import app.linka.client.protocol.ClientHandshake
import app.linka.client.protocol.Config
import app.linka.client.protocol.ConfigReq
import app.linka.client.protocol.DeviceInfo
import app.linka.client.protocol.Frame
import app.linka.client.protocol.Framing
import app.linka.client.protocol.InputBodies
import app.linka.client.protocol.LinkaCrypto
import app.linka.client.protocol.Notice
import app.linka.client.protocol.PingPong
import app.linka.client.protocol.Proto
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket
import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

object SessionHub {
    @Volatile var current: LinkaSession? = null
}

/**
 * One client session over TCP: handshake, then encrypted channels with a
 * priority writer (control > input > cursor > video) so trackpad input is
 * never stuck behind a video frame.
 */
class LinkaSession(
    private val socket: Socket,
    private val pairing: PairingStore,
    private val profiles: ProfileStore,
    private val deviceId: ByteArray,
    private val deviceName: String,
    private val pairingToken: ByteArray? = null,
    @Volatile var listener: Listener,
    private val expectedHost: ByteArray? = null,
    /** Bridge-only sessions skip the initial MODE_SET/CONFIG_REQ, so the Mac
     *  never creates a virtual display or capture pipeline just for Bridge. */
    private val autoStream: Boolean = true,
) {
    @Volatile var bridgeListener: Listener? = null

    interface Listener {
        /** Block until the user confirms the code, then call [confirm]. */
        fun onSasCode(code: String, confirm: (Boolean) -> Unit)
        fun onReady() {}
        fun onModeRequested(mode: Int) {}
        fun onConfig(config: Config)
        fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray)
        fun onCursorPos(x: Int, y: Int, visible: Boolean)
        fun onNotice(notice: Notice)
        fun onDisconnected(reason: String)
        // Bridge (default no-ops so streaming listeners stay unchanged)
        fun onBridgeItem(item: BridgeItem) {}
        fun onBridgeClear() {}
        fun onBridgeReceipt(id: ByteArray) {}
        fun onBridgeReject(id: ByteArray, message: String) {}
        fun onBridgeRemoved(id: ByteArray) {}
        fun onBridgeCaptureDone() {}
        fun onBridgeCaptureError(message: String) {}
        fun onBridgeMonitors(displays: List<BridgeMonitor>) {}
    }

    private val input: InputStream = socket.getInputStream()
    private val output: OutputStream = socket.getOutputStream()

    @Volatile private var closed = false
    @Volatile private var encrypted = false
    private var encCipher: LinkaCrypto.FrameCipher? = null
    private var decCipher: LinkaCrypto.FrameCipher? = null
    @Volatile var blockingNotice: Notice? = null
        private set
    @Volatile var inputNotice: String = ""
        private set
    @Volatile var position: Pair<Int, Int>? = null
        private set
    private var deviceInfo: DeviceInfo? = null

    private val lock = Object()
    private val controlQ = ArrayDeque<Frame>()
    private val inputQ = ArrayDeque<Frame>()
    private val cursorQ = ArrayDeque<Frame>()
    private val videoQ = ArrayDeque<Frame>()

    private var readerThread: Thread? = null
    private var writerThread: Thread? = null
    private var pingThread: Thread? = null
    private var pingSeq = 0L
    @Volatile var currentConfig: Config? = null
        private set
    @Volatile var hostId: ByteArray = ByteArray(0)
        private set

    fun start(info: DeviceInfo) {
        deviceInfo = info
        readerThread = Thread({ runSession() }, "linka-session").apply { start() }
    }

    // MARK: handshake (plain), then encrypted session loop

    private fun runSession() {
        try {
            val hs = ClientHandshake(
                deviceId = deviceId,
                deviceName = deviceName,
                link = Proto.LINK_NETWORK,
                pairSecretForHost = { pairing.secretForHostId(it) },
                pairingToken = pairingToken,
            )
            socket.soTimeout = 15000
            writePlain(hs.start())

            // HELLO_H
            val helloH = readFrame()
            if (helloH.type == Proto.T_AUTH_FAIL) { disconnect("auth fail"); return }
            var pairToSend: ByteArray? = null
            var completedKeys: LinkaCrypto.SessionKeys? = null
            val helloEvents = hs.onHelloH(helloH.body)
            if (expectedHost != null && (!expectedHost.contentEquals(hs.hostId) || hs.authMode != Proto.AUTH_PAIRED)) {
                disconnect("identity")
                return
            }
            for (event in helloEvents) {
                when (event) {
                    is ClientHandshake.Event.Send -> writePlain(event.frame)
                    is ClientHandshake.Event.NeedSas -> {
                        val latch = CountDownLatch(1)
                        var ok = false
                        listener.onSasCode(event.code) { result -> ok = result; latch.countDown() }
                        latch.await(120, TimeUnit.SECONDS)
                        for (e2 in hs.userConfirmed(ok)) {
                            if (e2 is ClientHandshake.Event.Send) writePlain(e2.frame)
                            if (e2 is ClientHandshake.Event.Failed) { disconnect("sas rejected"); return }
                        }
                    }
                    is ClientHandshake.Event.Failed -> { disconnect("handshake failed"); return }
                    else -> {}
                }
            }
            // AUTH_H (skip a possible SAS_OK arriving first — host sends SAS_OK plain before AUTH_H;
            // our client sends SAS_OK on confirm, host's SAS_OK is informational for us)
            var authH = readFrame()
            while (authH.type == Proto.T_SAS_OK || authH.type == Proto.T_PING) {
                if (authH.type == Proto.T_PING) {
                    val ping = PingPong.decode(authH.body)
                    writePlain(Frame(Proto.CH_CONTROL, Proto.T_PONG, ping.encode()))
                }
                authH = readFrame()
            }
            if (authH.type != Proto.T_AUTH_H) { disconnect("expected AUTH_H"); return }
            for (event in hs.onAuthH(authH.body)) {
                when (event) {
                    is ClientHandshake.Event.Send -> writePlain(event.frame)
                    is ClientHandshake.Event.Completed -> {
                        completedKeys = event.keys
                        pairToSend = event.pairSecretToSend
                        hostId = event.hostId

                    }
                    is ClientHandshake.Event.Failed -> { disconnect("auth failed"); return }
                    else -> {}
                }
            }
            val keys = completedKeys ?: run { disconnect("handshake incomplete"); return }
            // Client direction: encrypt with k_c2h, decrypt with k_h2c.
            encCipher = LinkaCrypto.FrameCipher(keys.clientToHost)
            decCipher = LinkaCrypto.FrameCipher(keys.hostToClient)
            encrypted = true

            writerThread = Thread({ writerLoop() }, "linka-writer").apply { start() }
            pingThread = Thread({ pingLoop() }, "linka-ping").apply { start() }

            if (pairToSend != null) {
                enqueue(Frame(Proto.CH_CONTROL, Proto.T_PAIR, pairToSend))
            }
            deviceInfo?.let { enqueue(Frame(Proto.CH_CONTROL, Proto.T_DEVICE_INFO, it.encode())) }
            if (autoStream) {
                val mode = profiles.lastMode
                enqueue(Frame(Proto.CH_CONTROL, Proto.T_MODE_SET, byteArrayOf(mode.toByte())))
                enqueue(Frame(Proto.CH_CONTROL, Proto.T_CONFIG_REQ, configReqFor(mode).encode()))
            }

            socket.soTimeout = 10000
            // Wait for the first authenticated host response before saving a
            // pairing or enabling Bridge. PING also arrives in Bridge-only mode.
            sessionLoop {
                if (pairToSend != null) pairing.setSecret(hostId, pairToSend)
                pairing.setHostName(hostId, hs.hostName)
                listener.onReady()
            }
        } catch (e: Exception) {
            if (!closed) disconnect("error: ${e.message}")
        }
    }

    private fun sessionLoop(ready: () -> Unit) {
        var connected = false
        while (!closed) {
            val frame = readFrame()
            val plain = if (encrypted) {
                try {
                    decCipher!!.open(frame.channel, frame.type, frame.body)
                } catch (e: Exception) {
                    disconnect("decrypt failed")
                    return
                }
            } else frame.body
            if (!connected) {
                connected = true
                ready()
            }
            dispatch(frame.channel, frame.type, plain)
        }
    }

    private fun dispatch(channel: Int, type: Int, body: ByteArray) {
        when (channel) {
            Proto.CH_CONTROL -> when (type) {
                Proto.T_MODE_SET -> {
                    val mode = body.singleOrNull()?.toInt()
                    if (mode == Proto.APP_CONTROL || mode == Proto.APP_EXTEND) listener.onModeRequested(mode)
                }
                Proto.T_CONFIG -> {
                    val config = Config.decode(body)
                    blockingNotice = null
                    position = null
                    profiles.lastMode = config.appMode
                    currentConfig = config
                    listener.onConfig(config)
                }
                Proto.T_PING -> {
                    val ping = PingPong.decode(body)
                    enqueue(Frame(Proto.CH_CONTROL, Proto.T_PONG, ping.encode()))
                }
                Proto.T_NOTICE -> {
                    val notice = Notice.decode(body)
                    when (notice.code) {
                        2, 3, 7 -> blockingNotice = notice
                        5 -> inputNotice = notice.message
                        6 -> return
                    }
                    listener.onNotice(notice)
                }
                Proto.T_BRIDGE_ITEM -> try {
                    (bridgeListener ?: listener).onBridgeItem(BridgeItem.decode(body))
                } catch (_: Exception) {
                    // Malformed bridge item ignored, like an unknown type.
                }
                Proto.T_BRIDGE_RECEIPT -> if (body.isEmpty() || body.size == 16) (bridgeListener ?: listener).onBridgeReceipt(body)
                Proto.T_BRIDGE_CLEAR -> (bridgeListener ?: listener).onBridgeClear()
                Proto.T_BRIDGE_REJECT -> try {
                    val reject = BridgeReject.decode(body)
                    (bridgeListener ?: listener).onBridgeReject(reject.id, reject.message)
                } catch (_: Exception) {}
                Proto.T_BRIDGE_REMOVE -> if (body.size >= 16) (bridgeListener ?: listener).onBridgeRemoved(body.copyOf(16))
                Proto.T_BRIDGE_CAPTURE_DONE -> (bridgeListener ?: listener).onBridgeCaptureDone()
                Proto.T_BRIDGE_CAPTURE_ERR -> try {
                    (bridgeListener ?: listener).onBridgeCaptureError(ByteReader(body).str())
                } catch (_: Exception) {}
                Proto.T_BRIDGE_MONITORS -> try {
                    (bridgeListener ?: listener).onBridgeMonitors(BridgeMonitors.decode(body).displays)
                } catch (_: Exception) {}
                Proto.T_BYE -> disconnect("bye")
                Proto.T_AUTH_FAIL -> disconnect("auth fail")
                else -> {}
            }
            Proto.CH_VIDEO -> when (type) {
                Proto.T_VIDEO_FRAME -> {
                    val r = app.linka.client.protocol.ByteReader(body)
                    val streamId = r.u32(); val frameId = r.u32(); val pts = r.u64(); val flags = r.u8()
                    val data = body.copyOfRange(17, body.size)
                    listener.onVideoFrame(streamId, frameId, pts, flags and 1 != 0, data)
                }
                else -> {}
            }
            Proto.CH_CURSOR -> when (type) {
                Proto.T_CURSOR_POS -> {
                    val r = app.linka.client.protocol.ByteReader(body)
                    val x = r.i16()
                    val y = r.i16()
                    val visible = r.u8() != 0
                    position = if (visible) x to y else null
                    listener.onCursorPos(x, y, visible)
                }
                else -> {}
            }
            else -> {}
        }
    }

    // MARK: framing IO

    private fun readFrame(): Frame {
        val header = readFully(4)
        val length = (header[0].toLong() and 0xFF) or ((header[1].toLong() and 0xFF) shl 8) or
            ((header[2].toLong() and 0xFF) shl 16) or ((header[3].toLong() and 0xFF) shl 24)
        require(length in 2..Framing.MAX_LENGTH.toLong()) { "bad length $length" }
        val tag = readFully(2)
        return Frame(tag[0].toInt() and 0xFF, tag[1].toInt() and 0xFF, readFully(length.toInt() - 2))
    }

    private fun readFully(n: Int): ByteArray {
        val buf = ByteArray(n)
        var off = 0
        while (off < n) {
            val read = input.read(buf, off, n - off)
            if (read < 0) throw java.io.EOFException("socket closed")
            off += read
        }
        return buf
    }

    @Synchronized
    private fun writePlain(frame: Frame) {
        output.write(Framing.encode(frame))
        output.flush()
    }

    private fun enqueue(frame: Frame) {
        synchronized(lock) {
            if (closed) return
            // Consecutive absolute move samples supersede one another. Preserve button edges.
            fun Frame.move() = channel == Proto.CH_INPUT && type == Proto.T_MOUSE && body.firstOrNull() == 0.toByte()
            if (frame.move() && inputQ.peekLast()?.move() == true) inputQ.removeLast()
            when (frame.channel) {
                Proto.CH_CONTROL -> controlQ.add(frame)
                Proto.CH_INPUT -> inputQ.add(frame)
                Proto.CH_CURSOR -> cursorQ.add(frame)
                else -> videoQ.add(frame)
            }
            lock.notifyAll()
        }
    }

    private fun writerLoop() {
        while (!closed) {
            val frame: Frame
            synchronized(lock) {
                while (!closed && controlQ.isEmpty() && inputQ.isEmpty() && cursorQ.isEmpty() && videoQ.isEmpty()) {
                    lock.wait(500)
                }
                if (closed) return
                frame = when {
                    !controlQ.isEmpty() -> controlQ.removeFirst()
                    !inputQ.isEmpty() -> inputQ.removeFirst()
                    !cursorQ.isEmpty() -> cursorQ.removeFirst()
                    else -> videoQ.removeFirst()
                }
            }
            val wire = if (encrypted) {
                Frame(frame.channel, frame.type, encCipher!!.seal(frame.channel, frame.type, frame.body))
            } else frame
            try {
                synchronized(this) {
                    if (wire.channel == Proto.CH_CONTROL && wire.type == Proto.T_BRIDGE_ITEM) {
                        output.write(ByteWriter().u32(2L + wire.body.size).u8(wire.channel).u8(wire.type).toByteArray())
                        output.write(wire.body)
                    } else output.write(Framing.encode(wire))
                    output.flush()
                }
            } catch (e: Exception) {
                disconnect("write failed")
                return
            }
        }
    }

    private fun pingLoop() {
        while (!closed) {
            try {
                Thread.sleep(1000)
            } catch (_: InterruptedException) {
                return
            }
            if (closed) return
            val nowUs = System.currentTimeMillis() * 1000
            enqueue(Frame(Proto.CH_CONTROL, Proto.T_PING, PingPong(pingSeq++, nowUs).encode()))
        }
    }

    // MARK: public send API (used by StreamActivity)

    fun configReqFor(mode: Int): ConfigReq = if (mode == Proto.APP_CONTROL) {
        // 360p reference: 640 box (host fits main-display aspect inside), 15 fps.
        ConfigReq(640, 640, 15, 1, 420, 45, Proto.FLAG_CLIENT_CURSOR, Proto.APP_CONTROL)
    } else {
        ConfigReq(0, 0, 30, 1, 0, 75, Proto.FLAG_HIDPI, Proto.APP_EXTEND)
    }

    fun requestMode(mode: Int) {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_MODE_SET, byteArrayOf(mode.toByte())))
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_CONFIG_REQ, configReqFor(mode).encode()))
    }

    fun sendTouch(contacts: List<app.linka.client.protocol.TouchContact>, stream: Long? = null) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_TOUCH, InputBodies.touch(contacts, stream)))
    }

    fun sendRelative(stream: Long, action: Int, button: Int, dx: Float, dy: Float) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_RELATIVE, InputBodies.relative(stream, action, button, dx, dy)))
    }

    fun sendMouse(action: Int, button: Int, nx: Float, ny: Float) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_MOUSE, InputBodies.mouse(action, button, nx, ny)))
    }

    fun sendScroll(nx: Float, ny: Float, dx: Int, dy: Int, phase: Int) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_SCROLL, InputBodies.scroll(nx, ny, dx, dy, phase)))
    }

    fun sendKey(action: Int, hidUsage: Int, modifiers: Int) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_KEY, InputBodies.key(action, hidUsage, modifiers)))
    }

    fun sendText(text: String) {
        enqueue(Frame(Proto.CH_INPUT, Proto.T_TEXT, InputBodies.text(text)))
    }

    /** Re-announce screen metrics (e.g. after rotation) so grants use fresh sizes. */
    fun sendDeviceInfo(info: DeviceInfo) {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_DEVICE_INFO, info.encode()))
    }

    fun sendKeyframeRequest() {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_KEYFRAME_REQ, ByteArray(0)))
    }

    fun sendAck(streamId: Long, frameId: Long, decodeUs: Long) {
        enqueue(Frame(Proto.CH_VIDEO, Proto.T_FRAME_ACK, InputBodies.frameAck(streamId, frameId, decodeUs)))
    }

    fun sendStats(decoded: Long, dropped: Long, avgDecodeUs: Long, rttUs: Long, bytes: Long) {
        val body = ByteWriter()
            .u32(decoded).u32(dropped).u32(avgDecodeUs).u32(rttUs).u32(bytes).toByteArray()
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_STATS, body))
    }

    // MARK: Bridge (phone side)

    fun sendBridgeItem(encoded: ByteArray): Boolean = synchronized(lock) {
        if (closed || controlQ.sumOf { it.body.size.toLong() } + encoded.size > 32L * 1024 * 1024) {
            false
        } else {
            enqueue(Frame(Proto.CH_CONTROL, Proto.T_BRIDGE_ITEM, encoded))
            true
        }
    }

    /** Marks this session as attached to Bridge; host replies with stored items. */
    fun requestBridgeSync() {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_BRIDGE_SYNC_REQ, ByteArray(0)))
    }

    fun sendBridgeClear() {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_BRIDGE_CLEAR, ByteArray(0)))
    }

    fun requestBridgeCapture(displayId: Long? = null) {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_BRIDGE_CAPTURE_REQ, ByteWriter().u32(displayId ?: 0L).toByteArray()))
    }

    fun requestBridgeMonitors() {
        enqueue(Frame(Proto.CH_CONTROL, Proto.T_BRIDGE_MONITORS_REQ, ByteArray(0)))
    }

    fun disconnect(reason: String) {
        synchronized(lock) {
            if (closed) return
            closed = true
            lock.notifyAll()
        }
        try { socket.close() } catch (_: Exception) {}
        if (SessionHub.current === this) SessionHub.current = null
        bridgeListener?.onDisconnected(reason)
        listener.onDisconnected(reason)
    }

    fun close() {
        disconnect("closed")
    }

    fun isClosed(): Boolean = closed
}
