package app.linka.client.ui

import android.content.Intent
import android.content.pm.ActivityInfo
import android.view.OrientationEventListener
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.speech.RecognizerIntent
import android.text.InputType
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import app.linka.client.R
import app.linka.client.data.ProfileStore
import app.linka.client.input.TrackpadEngine
import app.linka.client.protocol.Config
import app.linka.client.protocol.Notice
import app.linka.client.protocol.Proto
import app.linka.client.session.LinkaSession
import app.linka.client.session.SessionHub
import app.linka.client.video.VideoDecoder
import com.google.android.material.button.MaterialButtonToggleGroup
import java.util.HashMap

class StreamActivity : AppCompatActivity() {
    private lateinit var session: LinkaSession
    private lateinit var profiles: ProfileStore
    private lateinit var pad: View
    private lateinit var cursor: View
    private lateinit var handle: View
    private lateinit var surfaceView: SurfaceView
    private lateinit var topBar: LinearLayout
    private lateinit var modeToggle: MaterialButtonToggleGroup
    // (stats text removed from topnav by user request — telemetry still sent)
    private lateinit var connectingText: TextView

    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var decoder: VideoDecoder
    private val monitor by lazy {
        app.linka.client.input.MonitorGesture(android.view.ViewConfiguration.get(this).scaledTouchSlop.toFloat()) { contact ->
            currentConfig?.let { c ->
                if (c.appMode == Proto.APP_EXTEND && c.hostCaps and 1L != 0L && c.flags and 4 == 0 &&
                    session.inputNotice.isEmpty() && session.blockingNotice == null) {
                    session.sendTouch(listOf(contact), c.scopedId())
                }
            }
        }
    }

    private fun Config.scopedId() = streamId.takeIf { hostCaps and Proto.CAP_SCOPED_POINTER != 0L }

    private lateinit var engine: TrackpadEngine

    @Volatile private var requestedMode: Int = Proto.APP_CONTROL
    @Volatile private var currentConfig: Config? = null
    @Volatile private var applyingConfig = false
    private val lastPos = HashMap<Int, Pair<Float, Float>>()
    private var bytesReceived: Long = 0

    private val hideBarRunnable = Runnable { hideBar() }

    private fun hideBar() {
        topBar.visibility = View.GONE
        handle.visibility = View.VISIBLE
    }
    private val statsRunnable: Runnable = object : Runnable {
        override fun run() {
            if (isFinishing) return
            val config = currentConfig
            if (config != null) {
                session.sendStats(decoder.framesDecoded, decoder.framesDropped, decoder.statsAvgDecodeUs(), 0, bytesReceived)
            }
            mainHandler.postDelayed(this, 1000)
        }
    }
    private val momentumRunnable: Runnable = object : Runnable {
        override fun run() {
            if (engine.momentumActive && engine.tick(SystemClock.uptimeMillis())) {
                mainHandler.postDelayed(this, 16)
            }
        }
    }

    private var switchingToExtend = false
    private var waitingForPortrait = false
    private val posture by lazy {
        object : OrientationEventListener(this) {
            override fun onOrientationChanged(degrees: Int) {
                // Start upright even if Trackpad was selected in landscape.
                // Once held upright the user can freely rotate the device.
                if (waitingForPortrait && upright(degrees)) followSensor()
            }
        }
    }

    private fun followSensor() {
        waitingForPortrait = false
        posture.disable()
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
    }

    private fun orientFor(mode: Int) {
        if (mode != Proto.APP_CONTROL) {
            followSensor()
            return
        }
        waitingForPortrait = true
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
        if (hasWindowFocus()) posture.enable()
    }

    override fun onResume() {
        super.onResume()
        if (waitingForPortrait) posture.enable()
    }

    private val bridgeLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) {
            val next = result.data?.getIntExtra("mode", 0)
            if (next == 0) finish()
            else modeToggle.check(if (next == Proto.APP_CONTROL) R.id.btnControlStream else R.id.btnExtendStream)
        }
        if (!isFinishing) showBar()
    }

    private val speechLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) {
            val text = result.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()
            if (!text.isNullOrBlank()) session.sendText(text)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_stream)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        fitSystemBars(findViewById(R.id.streamRoot))
        androidx.core.view.WindowCompat.getInsetsController(window, window.decorView).apply {
            systemBarsBehavior = androidx.core.view.WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(androidx.core.view.WindowInsetsCompat.Type.systemBars())
        }

        val s = SessionHub.current
        if (s == null) {
            finish()
            return
        }
        session = s
        profiles = ProfileStore(this)

        pad = findViewById(R.id.pad)
        cursor = findViewById(R.id.cursor)
        handle = findViewById(R.id.handle)
        handle.setOnClickListener { showBar() }
        findViewById<View>(R.id.closeButton).setOnClickListener { finish() }
        surfaceView = findViewById(R.id.surfaceView)
        topBar = findViewById(R.id.topBar)
        modeToggle = findViewById(R.id.modeToggle)
        connectingText = findViewById(R.id.connectingText)

        engine = TrackpadEngine(object : TrackpadEngine.Sink {
            override fun mouse(action: Int, button: Int, nx: Float, ny: Float) {
                val stream = currentConfig?.scopedId()
                if (stream == null || engine.direct) session.sendMouse(action, button, nx, ny)
                else session.sendRelative(stream, action, button, 0f, 0f)
            }

            override fun motion(dx: Float, dy: Float, nx: Float, ny: Float) {
                val stream = currentConfig?.scopedId()
                if (stream == null) session.sendMouse(0, 0, nx, ny)
                else session.sendRelative(stream, 0, 0, dx, dy)
                drawCursor()
            }
            override fun scroll(nx: Float, ny: Float, dx: Int, dy: Int, phase: Int) {
                session.sendScroll(nx, ny, dx, dy, phase)
            }
        }, baseGain = profiles.trackpadGain)

        decoder = VideoDecoder(object : VideoDecoder.Listener {
            override fun onAck(streamId: Long, frameId: Long, decodeUs: Long) {
                session.sendAck(streamId, frameId, decodeUs)
            }
            override fun onFirstFrame(streamId: Long) {
                runOnUiThread {
                    if (currentConfig?.streamId == streamId && session.blockingNotice == null) {
                        connectingText.visibility = View.GONE
                        drawCursor()
                    }
                }
            }
            override fun onError() {
                runOnUiThread {
                    connectingText.text = "No se pudo mostrar la imagen. Vuelve a conectar la Mac guardada."
                    connectingText.visibility = View.VISIBLE
                }
            }
        })

        topBar.isClickable = true
        session.listener = object : LinkaSession.Listener {
            override fun onSasCode(code: String, confirm: (Boolean) -> Unit) {
                confirm(false)
            }
            override fun onModeRequested(mode: Int) {
                runOnUiThread {
                    modeToggle.check(if (mode == Proto.APP_CONTROL) R.id.btnControlStream else R.id.btnExtendStream)
                }
            }
            override fun onConfig(config: Config) {
                runOnUiThread { applyConfig(config) }
            }
            override fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {
                if (streamId != currentConfig?.streamId || !surfaceView.holder.surface.isValid) {
                    session.sendAck(streamId, frameId, 0)
                    return
                }
                bytesReceived += data.size
                decoder.queue(streamId, frameId, ptsUs, keyframe, data)
            }
            override fun onCursorPos(x: Int, y: Int, visible: Boolean) {
                runOnUiThread { updateCursor(x, y) }
            }
            override fun onNotice(notice: Notice) {
                runOnUiThread { showNotices() }
            }
            override fun onDisconnected(reason: String) {
                runOnUiThread {
                    if (!isFinishing) {
                        Toast.makeText(this@StreamActivity, "Conexión cerrada", Toast.LENGTH_SHORT).show()
                        finish()
                    }
                }
            }
        }

        surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                decoder.attachSurface(holder.surface as Surface)
                session.sendKeyframeRequest()
            }
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                updateGeometry()
            }
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                cancelGesture()
                decoder.detachSurface()
            }
        })
        pad.setOnTouchListener { _, ev -> onVideoTouch(ev) }
        pad.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
            currentConfig?.let { layoutSurfaceFor(it) }
            updateGeometry()
        }

        val initialMode = session.currentConfig?.appMode ?: profiles.lastMode
        requestedMode = initialMode
        orientFor(initialMode)
        applyingConfig = true
        modeToggle.check(if (initialMode == Proto.APP_CONTROL) R.id.btnControlStream else R.id.btnExtendStream)
        applyingConfig = false
        modeToggle.addOnButtonCheckedListener { _, checkedId, isChecked ->
            if (!isChecked || applyingConfig) return@addOnButtonCheckedListener
            if (checkedId == R.id.btnBridgeStream) {
                cancelGesture()
                applyingConfig = true
                modeToggle.check(if (requestedMode == Proto.APP_CONTROL) R.id.btnControlStream else R.id.btnExtendStream)
                applyingConfig = false
                bridgeLauncher.launch(Intent(this, BridgeActivity::class.java).putExtra("stream", true))
                return@addOnButtonCheckedListener
            }
            val mode = if (checkedId == R.id.btnControlStream) Proto.APP_CONTROL else Proto.APP_EXTEND
            cancelGesture()
            switchingToExtend = mode == Proto.APP_EXTEND && currentConfig?.appMode == Proto.APP_CONTROL
            requestedMode = mode
            cursor.visibility = View.GONE
            surfaceView.visibility = View.INVISIBLE
            connectingText.text = "Cambiando de modo…"
            connectingText.visibility = View.VISIBLE
            session.requestMode(mode)
            orientFor(mode)
            showBar()
        }

        session.currentConfig?.let { applyConfig(it) }
        showNotices()
        if (session.isClosed()) { finish(); return }
        showBar()
        pad.post { announceSize() }
        mainHandler.post(statsRunnable)
    }


    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        if (!::session.isInitialized) return
        cancelGesture()
        pad.post {
            currentConfig?.let { layoutSurfaceFor(it) }
            updateGeometry()
            announceSize()
        }
    }

    private var announcedSize: Pair<Int, Int>? = null
    private fun announceSize() {
        if (session.isClosed()) return
        val info = buildDeviceInfo()
        val size = info.screenW to info.screenH
        if (announcedSize == size) return
        announcedSize = size
        session.sendDeviceInfo(info)
    }

    private fun buildDeviceInfo(): app.linka.client.protocol.DeviceInfo {
        val metrics = resources.displayMetrics
        val landscape = resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        val longSide = maxOf(metrics.widthPixels, metrics.heightPixels)
        val shortSide = minOf(metrics.widthPixels, metrics.heightPixels)
        val display = getSystemService(android.hardware.display.DisplayManager::class.java)
            ?.getDisplay(0)
        val refresh = display?.mode?.refreshRate ?: 60f
        return app.linka.client.protocol.DeviceInfo(
            screenW = if (landscape) longSide else shortSide,
            screenH = if (landscape) shortSide else longSide,
            xdpi = metrics.xdpi,
            ydpi = metrics.ydpi,
            maxRefresh = refresh,
            codecs = 1L,
            maxDecodeW = 3840,
            maxDecodeH = 3840,
            model = android.os.Build.MODEL ?: "Android",
            osVersion = android.os.Build.VERSION.RELEASE ?: "",
        )
    }

    override fun onPause() {
        if (waitingForPortrait) posture.disable()
        if (::engine.isInitialized) {
            cancelGesture()
        }
        super.onPause()
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        if (::decoder.isInitialized) decoder.release()
        if (isFinishing && ::session.isInitialized) {
            session.listener = NoOpListener
            session.close()
        }
        super.onDestroy()
    }

    // MARK: config / geometry

    private fun applyConfig(config: Config) {
        if (config.streamId == currentConfig?.streamId || config.appMode != requestedMode) return
        cancelGesture()
        decoder.resetStream(config.streamId, config.width, config.height)
        currentConfig = config
        switchingToExtend = false
        surfaceView.visibility = View.VISIBLE
        layoutSurfaceFor(config)
        updateGeometry()
        connectingText.text = "Preparando la vista…"
        connectingText.visibility = View.VISIBLE
        session.position?.let { updateCursor(it.first, it.second) }
        showNotices()
        session.sendKeyframeRequest()
    }

    private fun showNotices() {
        if (isFinishing || isDestroyed) return
        val blocked = session.blockingNotice
        if (blocked != null) {
            if (extendSetupNotice(blocked.code)) {
                // Setup is in progress on the Mac. Do not rescan the QR or
                // fall back to Trackpad; a CONFIG will resume Extend.
                switchingToExtend = false
                if (requestedMode == Proto.APP_EXTEND) showBar()
            } else {
                if (scanForExtend(blocked.code, requestedMode, currentConfig?.appMode, switchingToExtend)) {
                    switchingToExtend = false
                    setResult(RESULT_RESCAN_EXTEND)
                    finish()
                    return
                }
                if (resumeTrackpad(blocked.code, requestedMode, currentConfig?.appMode)) {
                    // The checked listener sends exactly one new configuration request.
                    modeToggle.check(R.id.btnControlStream)
                    Toast.makeText(this, "Extender no disponible. Volviendo a Trackpad.", Toast.LENGTH_SHORT).show()
                    return
                }
                if (blocked.code == 3 && requestedMode == Proto.APP_EXTEND) showBar()
            }
            connectingText.text = blocked.message
            connectingText.visibility = View.VISIBLE
            surfaceView.visibility = View.INVISIBLE
            cursor.visibility = View.GONE
        }
    }

    private fun updateCursor(x: Int, y: Int) {
        val config = currentConfig ?: return
        if (config.width > 0 && config.height > 0) {
            engine.setCursor(x.toFloat() / config.width, y.toFloat() / config.height)
            drawCursor()
        }
    }

    private fun drawCursor() {
        // Intent (plan §2): the finger drives the Mac's own cursor, which is
        // visible inside the reference video itself. No cursor on the phone.
        cursor.visibility = View.GONE
    }

    /** Size the SurfaceView to the stream aspect (letterboxed), never stretched. */
    private fun layoutSurfaceFor(config: Config) {
        if (config.width <= 0 || config.height <= 0) return
        if (pad.width == 0 || pad.height == 0) return
        val scale = minOf(pad.width.toFloat() / config.width, pad.height.toFloat() / config.height)
        val lp = surfaceView.layoutParams as? FrameLayout.LayoutParams ?: FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT
        )
        lp.width = (config.width * scale).toInt().coerceAtLeast(1)
        lp.height = (config.height * scale).toInt().coerceAtLeast(1)
        lp.gravity = Gravity.CENTER
        surfaceView.layoutParams = lp
        surfaceView.holder.setFixedSize(config.width, config.height)
        surfaceView.requestLayout()
    }

    private fun updateGeometry() {
        val config = currentConfig ?: return
        if (pad.width == 0 || pad.height == 0) return
        engine.setGeometry(pad.width.toFloat(), pad.height.toFloat(), config.width, config.height)
        drawCursor()
    }

    private fun onVideoTouch(ev: MotionEvent): Boolean {
        if (currentConfig?.appMode != requestedMode) return true
        if (requestedMode == Proto.APP_EXTEND) {
            if (connectingText.visibility != View.VISIBLE && surfaceView.visibility == View.VISIBLE)
                handleDirectTouch(ev)
            return true
        }
        if (ev.actionMasked == MotionEvent.ACTION_DOWN) {
            if (connectingText.visibility == View.VISIBLE || surfaceView.visibility != View.VISIBLE) return true
            mainHandler.removeCallbacks(momentumRunnable)
            hideBar()
        }

        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                val pid = ev.getPointerId(0)
                engine.setPreview(surfaceView.x, surfaceView.y, surfaceView.width.toFloat(), surfaceView.height.toFloat())
                engine.down(pid, ev.getX(0), ev.getY(0), ev.eventTime)
                lastPos[pid] = ev.getX(0) to ev.getY(0)
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                val i = ev.actionIndex
                val pid = ev.getPointerId(i)
                engine.down(pid, ev.getX(i), ev.getY(i), ev.eventTime)
                lastPos[pid] = ev.getX(i) to ev.getY(i)
            }
            MotionEvent.ACTION_MOVE -> {
                for (h in 0..ev.historySize) {
                    val prev = HashMap(lastPos)
                    for (i in 0 until ev.pointerCount) {
                        val pid = ev.getPointerId(i)
                        val hx = if (h < ev.historySize) ev.getHistoricalX(i, h) else ev.getX(i)
                        val hy = if (h < ev.historySize) ev.getHistoricalY(i, h) else ev.getY(i)
                        engine.move(pid, hx, hy)
                        lastPos[pid] = hx to hy
                    }
                    val t = if (h < ev.historySize) ev.getHistoricalEventTime(h) else ev.eventTime
                    engine.commitMove(t, prev)
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                val pid = ev.getPointerId(ev.actionIndex)
                engine.up(pid, ev.eventTime)
                lastPos.remove(pid)
                if (engine.momentumActive) mainHandler.post(momentumRunnable)
            }
            MotionEvent.ACTION_CANCEL -> {
                cancelGesture()
            }
        }
        return true
    }

    private fun cancelGesture() {
        mainHandler.removeCallbacks(momentumRunnable)
        engine.cancel()
        lastPos.clear()
        monitor.end(reset = true)
        applyZoom()
    }

    private fun applyZoom() {
        surfaceView.scaleX = monitor.scale
        surfaceView.scaleY = monitor.scale
        surfaceView.translationX = monitor.tx
        surfaceView.translationY = monitor.ty
    }

    private fun handleDirectTouch(ev: MotionEvent) {
        val w = surfaceView.width.toFloat()
        val h = surfaceView.height.toFloat()
        val x = ev.x - surfaceView.left - w / 2
        val y = ev.y - surfaceView.top - h / 2
        val id = ev.getPointerId(0)
        when {
            ev.actionMasked == MotionEvent.ACTION_DOWN -> {
                hideBar()
                monitor.down(id, x, y, w, h)
            }
            ev.actionMasked == MotionEvent.ACTION_CANCEL ||
                ev.actionMasked == MotionEvent.ACTION_POINTER_UP || ev.pointerCount > 2 -> monitor.end()
            ev.pointerCount == 2 -> {
                val dx = ev.getX(1) - ev.x
                val dy = ev.getY(1) - ev.y
                monitor.pinch(x + dx / 2, y + dy / 2, kotlin.math.hypot(dx, dy), w, h, pad.width, pad.height)
                applyZoom()
            }
            ev.actionMasked == MotionEvent.ACTION_MOVE -> monitor.move(id, x, y)
            ev.actionMasked == MotionEvent.ACTION_UP -> monitor.up(id, x, y)
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val device = event.device
        val isExternalKeyboard = device != null &&
            event.isFromSource(android.view.InputDevice.SOURCE_KEYBOARD) &&
            device.isVirtual.not()
        if (isExternalKeyboard) {
            val usage = hidUsage(event.keyCode) ?: return super.dispatchKeyEvent(event)
            val modifiers = when {
                event.isCtrlPressed -> 1
                else -> 0
            } or when {
                event.isShiftPressed -> 2
                else -> 0
            } or when {
                event.isAltPressed -> 4
                else -> 0
            } or when {
                event.isMetaPressed -> 8
                else -> 0
            }
            val action = if (event.action == KeyEvent.ACTION_DOWN) 1 else 0
            session.sendKey(action, usage, modifiers)
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    // MARK: phone keyboard / voice → TEXT into the focused Mac window

    private fun showKeyboardDialog() {
        val edit = EditText(this).apply {
            hint = "Escribe y se envía a tu Mac…"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            minLines = 2
        }
        AlertDialog.Builder(this)
            .setTitle("Escribir en el Mac")
            .setView(edit)
            .setPositiveButton("Enviar") { _, _ ->
                val text = edit.text.toString()
                if (text.isNotEmpty()) session.sendText(text)
            }
            .setNegativeButton("Cancelar", null)
            .show()
    }

    private fun startVoice() {
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_PROMPT, "Habla… se escribirá en tu Mac")
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, false)
        }
        try {
            speechLauncher.launch(intent)
        } catch (e: Exception) {
            Toast.makeText(this, "Dictado por voz no disponible: ${e.message}", Toast.LENGTH_SHORT).show()
        }
    }

    // MARK: top bar

    private fun showBar() {
        handle.visibility = View.GONE
        topBar.visibility = View.VISIBLE
        mainHandler.removeCallbacks(hideBarRunnable)
        mainHandler.postDelayed(hideBarRunnable, 4000)
    }

    companion object {
        const val RESULT_RESCAN_EXTEND = RESULT_FIRST_USER + 1
        private object NoOpListener : LinkaSession.Listener {
            override fun onSasCode(code: String, confirm: (Boolean) -> Unit) = confirm(false)
            override fun onConfig(config: Config) {}
            override fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {}
            override fun onCursorPos(x: Int, y: Int, visible: Boolean) {}
            override fun onNotice(notice: Notice) {}
            override fun onDisconnected(reason: String) {}
        }

        /** Android keycode → USB HID usage (subset). */
        fun hidUsage(keyCode: Int): Int? = when (keyCode) {
            KeyEvent.KEYCODE_A -> 0x04; KeyEvent.KEYCODE_B -> 0x05; KeyEvent.KEYCODE_C -> 0x06
            KeyEvent.KEYCODE_D -> 0x07; KeyEvent.KEYCODE_E -> 0x08; KeyEvent.KEYCODE_F -> 0x09
            KeyEvent.KEYCODE_G -> 0x0A; KeyEvent.KEYCODE_H -> 0x0B; KeyEvent.KEYCODE_I -> 0x0C
            KeyEvent.KEYCODE_J -> 0x0D; KeyEvent.KEYCODE_K -> 0x0E; KeyEvent.KEYCODE_L -> 0x0F
            KeyEvent.KEYCODE_M -> 0x10; KeyEvent.KEYCODE_N -> 0x11; KeyEvent.KEYCODE_O -> 0x12
            KeyEvent.KEYCODE_P -> 0x13; KeyEvent.KEYCODE_Q -> 0x14; KeyEvent.KEYCODE_R -> 0x15
            KeyEvent.KEYCODE_S -> 0x16; KeyEvent.KEYCODE_T -> 0x17; KeyEvent.KEYCODE_U -> 0x18
            KeyEvent.KEYCODE_V -> 0x19; KeyEvent.KEYCODE_W -> 0x1A; KeyEvent.KEYCODE_X -> 0x1B
            KeyEvent.KEYCODE_Y -> 0x1C; KeyEvent.KEYCODE_Z -> 0x1D
            KeyEvent.KEYCODE_1 -> 0x1E; KeyEvent.KEYCODE_2 -> 0x1F; KeyEvent.KEYCODE_3 -> 0x20
            KeyEvent.KEYCODE_4 -> 0x21; KeyEvent.KEYCODE_5 -> 0x22; KeyEvent.KEYCODE_6 -> 0x23
            KeyEvent.KEYCODE_7 -> 0x24; KeyEvent.KEYCODE_8 -> 0x25; KeyEvent.KEYCODE_9 -> 0x26
            KeyEvent.KEYCODE_0 -> 0x27
            KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> 0x28
            KeyEvent.KEYCODE_ESCAPE -> 0x29
            KeyEvent.KEYCODE_DEL -> 0x2A
            KeyEvent.KEYCODE_TAB -> 0x2B
            KeyEvent.KEYCODE_SPACE -> 0x2C
            KeyEvent.KEYCODE_MINUS -> 0x2D
            KeyEvent.KEYCODE_EQUALS -> 0x2E
            KeyEvent.KEYCODE_LEFT_BRACKET -> 0x2F
            KeyEvent.KEYCODE_RIGHT_BRACKET -> 0x30
            KeyEvent.KEYCODE_BACKSLASH -> 0x31
            KeyEvent.KEYCODE_SEMICOLON -> 0x33
            KeyEvent.KEYCODE_APOSTROPHE -> 0x34
            KeyEvent.KEYCODE_GRAVE -> 0x35
            KeyEvent.KEYCODE_COMMA -> 0x36
            KeyEvent.KEYCODE_PERIOD -> 0x37
            KeyEvent.KEYCODE_SLASH -> 0x38
            KeyEvent.KEYCODE_CAPS_LOCK -> 0x39
            KeyEvent.KEYCODE_MOVE_HOME -> 0x4A
            KeyEvent.KEYCODE_PAGE_UP -> 0x4B
            KeyEvent.KEYCODE_MOVE_END -> 0x4D
            KeyEvent.KEYCODE_PAGE_DOWN -> 0x4E
            KeyEvent.KEYCODE_DPAD_RIGHT -> 0x4F
            KeyEvent.KEYCODE_DPAD_LEFT -> 0x50
            KeyEvent.KEYCODE_DPAD_DOWN -> 0x51
            KeyEvent.KEYCODE_DPAD_UP -> 0x52
            KeyEvent.KEYCODE_FORWARD_DEL -> 0x4C
            else -> null
        }
    }
}
