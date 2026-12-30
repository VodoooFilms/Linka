package app.linka.client.ui

import app.linka.client.session.SessionHub
import app.linka.client.protocol.Proto
import com.google.android.material.button.MaterialButtonToggleGroup
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.text.TextUtils
import android.util.LruCache
import android.view.Gravity
import android.view.DragEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import app.linka.client.R
import app.linka.client.bridge.BridgeEntry
import app.linka.client.bridge.BridgeFeed
import app.linka.client.data.Identity
import app.linka.client.data.PairingStore
import app.linka.client.data.ProfileStore
import app.linka.client.protocol.BridgeItem
import app.linka.client.protocol.BridgeMonitor
import app.linka.client.protocol.BridgeRules
import app.linka.client.protocol.Config
import app.linka.client.protocol.DeviceInfo
import app.linka.client.protocol.LinkaCrypto
import app.linka.client.protocol.Notice
import app.linka.client.session.LinkaSession
import com.google.android.material.button.MaterialButton
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetSocketAddress
import java.net.Socket
import java.util.Collections

/**
 * Native Bridge panel (Linka 1.0 parity) reached from the full-width Bridge
 * button on the home screen. It opens a Bridge-only session (autoStream=false):
 * no CONFIG_REQ is sent, so the Mac never creates a virtual display or starts
 * video capture. The Mac host owns the authoritative in-memory feed.
 */
class BridgeActivity : AppCompatActivity() {
    private data class Target(
        val host: String,
        val port: Int,
        val expectedHostId: ByteArray,
        val pairingToken: ByteArray?,
    )

    private lateinit var pairing: PairingStore
    private lateinit var profiles: ProfileStore
    private lateinit var identity: Identity
    private lateinit var feed: BridgeFeed
    private lateinit var previewCache: LruCache<String, Bitmap>

    private lateinit var scroll: ScrollView
    private lateinit var feedView: LinearLayout
    private lateinit var emptyView: TextView
    private lateinit var connectPanel: View
    private lateinit var connectStatus: TextView
    private lateinit var scanButton: MaterialButton
    private lateinit var retryButton: MaterialButton
    private lateinit var input: EditText
    private lateinit var sendButton: MaterialButton
    private lateinit var uploadButton: MaterialButton
    private lateinit var captureButton: MaterialButton
    private lateinit var clearButton: MaterialButton
    private lateinit var errorText: TextView
    private lateinit var monitorRow: View
    private lateinit var monitorButton1: MaterialButton
    private lateinit var monitorButton2: MaterialButton

    private val seenIds: MutableSet<String> = Collections.synchronizedSet(HashSet())
    private val savedHosts by lazy { pairing.pairedHosts() }
    private val density get() = resources.displayMetrics.density
    private fun dp(n: Int) = (n * density).toInt()

    @Volatile private var activeSession: LinkaSession? = null
    @Volatile private var connecting = false
    @Volatile private var connected = false
    @Volatile private var connectGeneration = 0
    private var lastTarget: Target? = null
    private var selectedDisplayId: Long? = null
    private var monitors: List<BridgeMonitor> = emptyList()
    private var capturing = false
    private var receiptsSupported = false
    private val pending = mutableSetOf<String>()
    private var cameraDenied = false
    @Volatile private var destroyed = false

    private val scanLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) {
            val contents = result.data?.getStringExtra(QrScanActivity.EXTRA_CONTENTS)
            val link = contents?.let { PairLink.parse(it) }
            if (link == null) {
                showOffline("Abre la versión actual de Linka 2 en la Mac y escanea su QR.")
            } else {
                val hostId = Identity.hexToBytes(link.id)
                val token = Identity.hexToBytes(link.secret)
                if (hostId == null || token == null) {
                    showOffline("QR no válido. Escanea el QR actual de Linka 2 en tu Mac.")
                } else {
                    connectTo(Target(link.host, link.port, hostId, token))
                }
            }
        } else {
            when (result.data?.getStringExtra(QrScanActivity.EXTRA_ERROR)) {
                "camera_denied" -> {
                    cameraDenied = true
                    scanButton.text = "Abrir ajustes de cámara"
                    showOffline("Permite la cámara para leer el QR. Las Macs guardadas funcionan sin cámara.")
                }
                "camera_error" -> showError("No se pudo abrir la cámara. Cierra otras apps que la estén usando.")
            }
        }
    }

    private var pickerGeneration = -1
    private val filePicker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri == null || pickerGeneration != connectGeneration) return@registerForActivityResult
        if (!connected) {
            showError("Bridge is offline. Reconnect before sending.")
            return@registerForActivityResult
        }
        clearError()
        pickFile(uri)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_bridge)
        fitSystemBars(findViewById(R.id.bridgeRoot))

        pairing = PairingStore(this)
        profiles = ProfileStore(this)
        identity = Identity(this)
        val dir = File(cacheDir, "bridge-feed")
        dir.deleteRecursively()
        feed = BridgeFeed(dir)
        previewCache = object : LruCache<String, Bitmap>(12 * 1024 * 1024) {
            override fun sizeOf(key: String, value: Bitmap): Int = value.byteCount
        }

        scroll = findViewById(R.id.bridgeScroll)
        feedView = findViewById(R.id.bridgeFeed)
        emptyView = findViewById(R.id.bridgeEmpty)
        connectPanel = findViewById(R.id.bridgeConnectPanel)
        connectStatus = findViewById(R.id.bridgeConnectStatus)
        scanButton = findViewById(R.id.bridgeScanButton)
        retryButton = findViewById(R.id.bridgeRetryButton)
        input = findViewById(R.id.bridgeInput)
        sendButton = findViewById(R.id.bridgeSendButton)
        uploadButton = findViewById(R.id.bridgeUploadButton)
        captureButton = findViewById(R.id.bridgeCaptureButton)
        clearButton = findViewById(R.id.bridgeClearButton)
        errorText = findViewById(R.id.bridgeError)
        monitorRow = findViewById(R.id.bridgeMonitorRow)
        monitorButton1 = findViewById(R.id.bridgeMonitor1)
        monitorButton2 = findViewById(R.id.bridgeMonitor2)

        findViewById<View>(R.id.bridgeBackButton).setOnClickListener { finish() }
        scanButton.setOnClickListener {
            if (cameraDenied) {
                startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")))
            } else {
                scanLauncher.launch(Intent(this, QrScanActivity::class.java))
            }
        }
        retryButton.setOnClickListener {
            val target = lastTarget
            if (target != null) connectTo(target)
            else scanLauncher.launch(Intent(this, QrScanActivity::class.java))
        }
        sendButton.setOnClickListener { sendText() }
        input.setOnEditorActionListener { _, actionId, _ ->
            if (actionId == EditorInfo.IME_ACTION_SEND || actionId == EditorInfo.IME_ACTION_DONE) {
                sendText()
                true
            } else false
        }
        uploadButton.setOnClickListener {
            if (!connected) return@setOnClickListener
            clearError()
            pickerGeneration = connectGeneration
            filePicker.launch(arrayOf("*/*"))
        }
        clearButton.setOnClickListener {
            if (!connected) return@setOnClickListener
            clearError()
            activeSession?.sendBridgeClear()
        }
        captureButton.setOnClickListener {
            if (!connected || capturing) return@setOnClickListener
            val session = activeSession ?: return@setOnClickListener
            clearError()
            capturing = true
            updateCaptureButton()
            session.requestBridgeCapture(selectedDisplayId)
        }
        monitorButton1.setOnClickListener { toggleMonitor(0) }
        monitorButton2.setOnClickListener { toggleMonitor(1) }

        updateComposerEnabled(false)
        updateCaptureButton()
        updateMonitorRow()
        renderFeed()
        setupComposer()
        setupDropZone()
        if (intent.getBooleanExtra("stream", false)) attachStream() else startInitialConnection()
    }

    override fun onResume() {
        super.onResume()
        if (cameraDenied && checkSelfPermission(android.Manifest.permission.CAMERA) ==
            android.content.pm.PackageManager.PERMISSION_GRANTED) {
            cameraDenied = false
            scanButton.text = "Escanear QR de la Mac"
        }
    }

    override fun onDestroy() {
        destroyed = true
        connectGeneration++
        activeSession?.let {
            if (shared) it.bridgeListener = null
            else {
                it.listener = NoOpListener
                it.close()
            }
        }
        activeSession = null
        if (::feed.isInitialized) feed.wipe()
        if (::previewCache.isInitialized) previewCache.evictAll()
        super.onDestroy()
    }

    // MARK: initial connection (saved Mac, picker, or QR scan)

    private fun startInitialConnection() {
        val hosts = savedHosts
        when {
            hosts.isEmpty() -> showScanState()
            hosts.size == 1 -> connectSaved(0)
            else -> showSavedChooser()
        }
    }

    private fun showSavedChooser() {
        val hosts = savedHosts
        val labels = hosts.map { it.first }.toTypedArray()
        AlertDialog.Builder(this)
            .setTitle("Elige tu Mac")
            .setItems(labels) { _, which -> connectSaved(which) }
            .setNegativeButton("Cancelar") { _, _ -> showScanState() }
            .setOnCancelListener { showScanState() }
            .show()
    }

    private fun connectSaved(index: Int) {
        val hosts = savedHosts
        val entry = hosts.getOrNull(index) ?: run {
            showScanState()
            return
        }
        val (name, hostHex) = entry
        val hostId = Identity.hexToBytes(hostHex)
        val addr = pairing.addressForHostHex(hostHex)
        if (hostId == null || addr == null) {
            showOffline("Escanea el QR actual de Linka 2 en tu Mac para conectar con $name.")
            return
        }
        connectTo(Target(addr.first, addr.second, hostId, null))
    }

    private fun connectTo(target: Target) {
        if (destroyed) return
        lastTarget = target
        val gen = ++connectGeneration
        connecting = true
        connected = false
        capturing = false
        activeSession?.let {
            it.listener = NoOpListener
            it.close()
        }
        activeSession = null
        pending.clear()
        receiptsSupported = false
        seenIds.clear()
        previewCache.evictAll()
        feed.clear()
        monitors = emptyList()
        selectedDisplayId = null
        updateMonitorRow()
        clearError()
        showConnectState("Conectando con tu Mac…", showScan = false, showRetry = false)
        updateCaptureButton()
        renderFeed()

        val socket = Socket()
        Thread({
            try {
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(target.host, target.port), 6000)
                if (destroyed || gen != connectGeneration) {
                    runCatching { socket.close() }
                    return@Thread
                }
                handleClient(socket, target, gen)
            } catch (e: Exception) {
                runCatching { socket.close() }
                runOnUiThread {
                    if (destroyed || gen != connectGeneration) return@runOnUiThread
                    connecting = false
                    connected = false
                    updateComposerEnabled(false)
                    showOffline("No se pudo conectar. Abre Linka 2 en la Mac y comprueba que ambos estén en la misma red. Si cambió la IP, escanea el nuevo QR.")
                }
            }
        }, "linka-bridge-connect").start()
    }

    private var shared = false

    private fun setupComposer() {
        val row = input.parent as LinearLayout
        val panel = row.parent as LinearLayout
        panel.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
            val wide = v.width >= dp(560)
            if (wide == (uploadButton.parent === row)) return@addOnLayoutChangeListener
            (uploadButton.parent as LinearLayout).removeView(uploadButton)
            val target = if (wide) row else panel
            target.addView(uploadButton, LinearLayout.LayoutParams(if (wide) -2 else -1, dp(48)).apply {
                if (wide) marginStart = dp(8) else topMargin = dp(8)
            })
        }
    }

    private fun attachStream() {
        val current = SessionHub.current
        if (current == null || current.isClosed()) { finish(); return }
        shared = true
        activeSession = current
        connected = true
        findViewById<View>(R.id.bridgeBackButton).visibility = View.GONE
        findViewById<View>(R.id.topBar).apply {
            visibility = View.VISIBLE
            layoutParams = (layoutParams as LinearLayout.LayoutParams).apply {
                setMargins(0, 0, 0, dp(4))
            }
        }
        val toggle = findViewById<MaterialButtonToggleGroup>(R.id.modeToggle)
        toggle.check(R.id.btnBridgeStream)
        toggle.addOnButtonCheckedListener { _, id, checked ->
            if (checked && id != R.id.btnBridgeStream) {
                val mode = if (id == R.id.btnControlStream) Proto.APP_CONTROL else Proto.APP_EXTEND
                setResult(RESULT_OK, Intent().putExtra("mode", mode))
                finish()
            }
        }
        findViewById<View>(R.id.closeButton).setOnClickListener {
            setResult(RESULT_OK, Intent().putExtra("mode", 0))
            finish()
        }
        current.bridgeListener = bridgeEvents(connectGeneration, arrayOf(current), null, null)
        showConnectState("Sincronizando Bridge…", showScan = false, showRetry = false)
        current.requestBridgeSync()
        current.requestBridgeMonitors()
    }

    private fun bridgeEvents(gen: Int, sessionRef: Array<LinkaSession?>, socket: Socket?, target: Target?): LinkaSession.Listener {
        fun onUi(block: () -> Unit) {
            runOnUiThread {
                if (destroyed || gen != connectGeneration) return@runOnUiThread
                val current = activeSession
                if (current != null && current !== sessionRef[0]) return@runOnUiThread
                block()
            }
        }
        return object : LinkaSession.Listener {
            override fun onSasCode(code: String, confirm: (Boolean) -> Unit) { confirm(false) }
            override fun onReady() {
                val session = sessionRef[0] ?: return
                if (socket == null || target == null) return
                val hostAddress = socket.inetAddress?.hostAddress ?: target.host
                pairing.setAddress(session.hostId, hostAddress, socket.port)
                onUi {
                    connecting = false
                    connected = true
                    lastTarget = Target(hostAddress, socket.port, session.hostId, null)
                    showConnectState("Sincronizando Bridge…", showScan = false, showRetry = false)
                    session.requestBridgeSync()
                    session.requestBridgeMonitors()
                }
            }
            override fun onConfig(config: Config) {}
            override fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {}
            override fun onCursorPos(x: Int, y: Int, visible: Boolean) {}
            override fun onNotice(notice: Notice) {}
            override fun onBridgeItem(item: BridgeItem) {
                if (destroyed || gen != connectGeneration) return
                val error = BridgeRules.errorFor(item)
                if (error != null) { onUi { showError(error) }; return }
                val idHex = Identity.bytesToHex(item.id)
                if (!seenIds.add(idHex)) return
                val entry = try {
                    feed.materialize(item)
                } catch (_: Exception) {
                    seenIds.remove(idHex)
                    onUi { showError("Could not save this item. Check available storage.") }
                    return
                }
                onUi {
                    if (feed.entries.any { it.idHex == idHex }) {
                        entry.file?.delete()
                        return@onUi
                    }
                    val evicted = feed.add(entry)
                    for (id in evicted) seenIds.remove(Identity.bytesToHex(id))
                    renderFeed()
                }
            }
            override fun onBridgeReceipt(id: ByteArray) {
                onUi {
                    if (id.isEmpty()) {
                        receiptsSupported = true
                        showConnectedUi()
                    } else if (pending.remove(Identity.bytesToHex(id))) {
                        renderFeed()
                    }
                }
            }
            override fun onBridgeClear() {
                onUi {
                    pending.clear()
                    seenIds.clear()
                    previewCache.evictAll()
                    feed.clear()
                    renderFeed()
                }
            }
            override fun onBridgeReject(id: ByteArray, message: String) {
                onUi {
                    pending.remove(Identity.bytesToHex(id))
                    seenIds.remove(Identity.bytesToHex(id))
                    if (feed.remove(id)) renderFeed()
                    showError(message)
                }
            }
            override fun onBridgeRemoved(id: ByteArray) {
                onUi {
                    pending.remove(Identity.bytesToHex(id))
                    seenIds.remove(Identity.bytesToHex(id))
                    if (feed.remove(id)) renderFeed()
                }
            }
            override fun onBridgeCaptureDone() {
                onUi {
                    capturing = false
                    updateCaptureButton()
                    Toast.makeText(this@BridgeActivity, "Screenshot captured", Toast.LENGTH_SHORT).show()
                }
            }
            override fun onBridgeCaptureError(message: String) {
                onUi {
                    capturing = false
                    updateCaptureButton()
                    showError(message)
                }
            }
            override fun onBridgeMonitors(displays: List<BridgeMonitor>) {
                onUi {
                    // Older hosts finish their initial sync with the monitor reply.
                    if (!receiptsSupported) showConnectedUi()
                    monitors = displays
                    if (selectedDisplayId != null && displays.none { it.id == selectedDisplayId }) {
                        selectedDisplayId = null
                    }
                    updateMonitorRow()
                }
            }
            override fun onDisconnected(reason: String) {
                onUi {
                    if (shared) { finish(); return@onUi }
                    connecting = false
                    connected = false
                    activeSession = null
                    capturing = false
                    updateCaptureButton()
                    updateComposerEnabled(false)
                    updateMonitorRow()
                    val message = when {
                        pending.isNotEmpty() -> "Envío sin confirmar. Reconecta y revisa el historial antes de repetirlo."
                        reason == "identity" || reason.contains("auth") ->
                            "No se pudo verificar la Mac. Escanea el QR actual de Linka 2."
                        else -> "Se cerró la conexión. Comprueba que Linka 2 siga abierto en tu Mac."
                    }
                    showOffline(message)
                }
            }
        }
    }

    private fun handleClient(socket: Socket, target: Target, gen: Int) {
        val sessionRef = arrayOfNulls<LinkaSession>(1)
        val listener = bridgeEvents(gen, sessionRef, socket, target)
        val session = LinkaSession(
            socket = socket,
            pairing = pairing,
            profiles = profiles,
            deviceId = identity.deviceId,
            deviceName = identity.deviceName,
            pairingToken = target.pairingToken,
            expectedHost = target.expectedHostId,
            listener = listener,
            autoStream = false,
        )
        sessionRef[0] = session
        runOnUiThread {
            if (destroyed || gen != connectGeneration) {
                session.listener = NoOpListener
                session.close()
            } else {
                activeSession = session
                session.start(buildDeviceInfo())
            }
        }
    }

    // MARK: UI state

    /** Plain scan prompt: just the QR button, no helper sentence above it. */
    private fun showScanState() {
        showConnectState("", showScan = true, showRetry = false)
    }

    private fun showOffline(message: String) {
        showConnectState(message, showScan = true, showRetry = lastTarget != null)
    }

    private fun showConnectState(status: String, showScan: Boolean, showRetry: Boolean) {
        connected = false
        connectStatus.text = status
        connectStatus.visibility = if (status.isBlank()) View.GONE else View.VISIBLE
        connectPanel.visibility = View.VISIBLE
        scroll.visibility = View.GONE
        emptyView.visibility = View.GONE
        scanButton.visibility = if (showScan) View.VISIBLE else View.GONE
        retryButton.visibility = if (showRetry) View.VISIBLE else View.GONE
        updateComposerEnabled(false)
        updateCaptureButton()
    }

    private fun showConnectedUi() {
        connected = true
        connectPanel.visibility = View.GONE
        scroll.visibility = View.VISIBLE
        updateComposerEnabled(true)
        updateCaptureButton()
        renderFeed()
    }

    private fun updateComposerEnabled(enabled: Boolean) {
        input.isEnabled = enabled
        sendButton.isEnabled = enabled
        uploadButton.isEnabled = enabled
        clearButton.isEnabled = enabled
        val alpha = if (enabled) 1f else 0.5f
        input.alpha = alpha
        sendButton.alpha = alpha
        uploadButton.alpha = alpha
    }

    private fun updateCaptureButton() {
        captureButton.isEnabled = connected && !capturing
        captureButton.text = if (capturing) "Capturing" else "Capture"
        captureButton.alpha = if (connected && !capturing) 1f else 0.5f
    }

    private fun updateMonitorRow() {
        val shown = monitors.take(2)
        if (shown.size <= 1) {
            monitorRow.visibility = View.GONE
            if (selectedDisplayId != null) selectedDisplayId = null
            return
        }
        monitorRow.visibility = View.VISIBLE
        val buttons = listOf(monitorButton1, monitorButton2)
        for (i in 0 until 2) {
            val button = buttons[i]
            val monitor = shown[i]
            val active = selectedDisplayId == monitor.id
            val anySelected = selectedDisplayId != null
            button.text = monitor.label
            button.backgroundTintList = ColorStateList.valueOf(
                if (active) 0xFF143E34.toInt() else 0xFF172A3D.toInt()
            )
            button.strokeColor = ColorStateList.valueOf(
                if (active) 0xFF147F64.toInt() else 0xFF263C50.toInt()
            )
            button.setTextColor(
                when {
                    active -> 0xFF60E6C8.toInt()
                    anySelected -> 0xFF8FA3B3.toInt()
                    else -> 0xFFD5E3EF.toInt()
                }
            )
        }
    }

    private fun toggleMonitor(index: Int) {
        val shown = monitors.take(2)
        val monitor = shown.getOrNull(index) ?: return
        selectedDisplayId = if (selectedDisplayId == monitor.id) null else monitor.id
        updateMonitorRow()
    }

    private fun clearError() {
        errorText.text = ""
        errorText.visibility = View.GONE
    }

    private fun showError(message: String) {
        if (message.isBlank()) return clearError()
        errorText.text = message
        errorText.visibility = View.VISIBLE
    }

    // MARK: sending (text + upload)

    private fun sendText(dropped: String? = null) {
        if (!connected) return
        val text = dropped ?: input.text?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return
        clearError()
        val item = BridgeItem(
            id = LinkaCrypto.randomBytes(16),
            source = BridgeItem.SOURCE_PHONE,
            kind = BridgeItem.KIND_TEXT,
            timestampMs = System.currentTimeMillis(),
            filename = "",
            mime = "text/plain",
            content = text.toByteArray(Charsets.UTF_8),
        )
        val error = BridgeRules.errorFor(item)
        if (error != null) {
            showError(error)
            return
        }
        val entry = feed.entryFor(item, null)
        if (sendLocalItem(item, entry) && dropped == null) {
            input.setText("")
            sendButton.post { input.requestFocus() }
        }
    }

    /** Adds an optimistic local entry and queues it to the Mac host. UI thread. */
    private fun sendLocalItem(item: BridgeItem, entry: BridgeEntry, encoded: ByteArray? = null): Boolean {
        val session = activeSession
        if (!connected || session == null || session.isClosed()) {
            entry.file?.delete()
            showError("Bridge is offline. Reconnect before sending.")
            return false
        }
        val error = BridgeRules.errorFor(item)
        if (error != null) {
            entry.file?.delete()
            showError(error)
            return false
        }
        if (!session.sendBridgeItem(encoded ?: item.encode())) {
            entry.file?.delete()
            showError("Transfer queue busy. Try again shortly.")
            return false
        }
        clearError()
        if (receiptsSupported) pending.add(entry.idHex)
        seenIds.add(entry.idHex)
        val evicted = feed.add(entry)
        for (id in evicted) seenIds.remove(Identity.bytesToHex(id))
        renderFeed()
        return true
    }

    private fun setupDropZone() {
        val zone = findViewById<View>(R.id.bridgeDropZone)
        val highlight = android.graphics.drawable.GradientDrawable().apply {
            setColor(0x1460E6C8)
            setStroke(dp(2), 0xFF60E6C8.toInt())
            cornerRadius = dp(12).toFloat()
        }
        zone.setOnDragListener { view, event ->
            when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> connected && event.clipDescription != null
                DragEvent.ACTION_DRAG_ENTERED -> { view.foreground = highlight; true }
                DragEvent.ACTION_DRAG_EXITED, DragEvent.ACTION_DRAG_ENDED -> { view.foreground = null; true }
                DragEvent.ACTION_DROP -> {
                    view.foreground = null
                    receiveDrop(event)
                }
                else -> true
            }
        }
    }

    private fun receiveDrop(event: DragEvent): Boolean {
        val data = event.clipData ?: return false
        val target = activeSession ?: return false
        if (!connected || target.isClosed()) return false
        clearError()
        val grant = requestDragAndDropPermissions(event)
        val gen = connectGeneration
        var index = 0
        // Keep the temporary read grant until the last background read completes.
        fun next() {
            if (destroyed || gen != connectGeneration || activeSession !== target ||
                target.isClosed() || index >= data.itemCount) {
                grant?.release()
                return
            }
            val item = data.getItemAt(index++)
            val uri = item.uri
            if (uri?.scheme == "content") {
                pickFile(uri, ::next)
            } else {
                val text = item.text?.toString() ?: uri?.takeIf {
                    it.scheme == "https" || it.scheme == "http"
                }?.toString()
                if (!text.isNullOrBlank()) sendText(text) else showError("Unsupported drop.")
                android.os.Handler(mainLooper).post { next() }
            }
        }
        next()
        return true
    }

    private fun pickFile(uri: Uri, done: () -> Unit = {}) {
        val gen = connectGeneration
        val target = activeSession ?: return done()
        Thread({
            var encoded: ByteArray? = null
            var error: String? = null
            var item: BridgeItem? = null
            var entry: BridgeEntry? = null
            try {
                val resolver = contentResolver
                var name = "file"
                var declaredSize: Long? = null
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (nameIdx >= 0 && !c.isNull(nameIdx)) name = c.getString(nameIdx) ?: "file"
                        val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                        if (sizeIdx >= 0 && !c.isNull(sizeIdx)) declaredSize = c.getLong(sizeIdx)
                    }
                }
                val size = declaredSize
                val rawMime = resolver.getType(uri)
                if (size != null && size > BridgeRules.MAX_ITEM_BYTES) {
                    error = tooLargeMessage(size)
                } else {
                    val bytes = readBounded(uri, BridgeRules.MAX_ITEM_BYTES)
                    when {
                        bytes == null -> error = tooLargeMessage((size ?: (BridgeRules.MAX_ITEM_BYTES + 1).toLong()))
                        bytes.isEmpty() -> error = "Empty bridge item."
                        else -> {
                            val mime = rawMime?.takeIf { it.isNotBlank() } ?: "application/octet-stream"
                            val kind = if (mime.startsWith("image/")) BridgeItem.KIND_IMAGE else BridgeItem.KIND_FILE
                            val built = BridgeItem(
                                id = LinkaCrypto.randomBytes(16),
                                source = BridgeItem.SOURCE_PHONE,
                                kind = kind,
                                timestampMs = System.currentTimeMillis(),
                                filename = name,
                                mime = mime,
                                content = bytes,
                            )
                            val err = BridgeRules.errorFor(built)
                            if (err != null) {
                                error = err
                            } else {
                                // Write the attachment to the cache off the UI thread;
                                // only metadata stays in the feed once this returns.
                                val clean = BridgeRules.sanitize(built)
                                encoded = clean.encode()
                                entry = feed.materialize(clean)
                                item = clean
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                error = "File upload failed: ${e.message ?: "unknown error"}"
            } catch (_: OutOfMemoryError) {
                error = "File is too large to load on this device."
            }
            val finalError = error
            val finalItem = item
            val finalEntry = entry
            runOnUiThread {
                if (destroyed || gen != connectGeneration || target !== activeSession) {
                    finalEntry?.file?.delete()
                    done()
                    return@runOnUiThread
                }
                when {
                    finalError != null -> showError(finalError)
                    finalItem != null && finalEntry != null -> sendLocalItem(finalItem, finalEntry, encoded)
                }
                done()
            }
        }, "linka-bridge-upload").start()
    }

    private fun tooLargeMessage(bytes: Long): String {
        val mb = bytes.toDouble() / (1024.0 * 1024.0)
        return String.format(java.util.Locale.US, "File too large (%.1fMB). Maximum is 25MB.", mb)
    }

    /** Reads an InputStream with a hard ceiling; returns null when it exceeds [limit]. */
    private fun readBounded(uri: Uri, limit: Int): ByteArray? {
        val stream = contentResolver.openInputStream(uri) ?: throw java.io.IOException("Could not open file")
        stream.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(256 * 1024)
            var total = 0
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                total += n
                if (total > limit) return null
                out.write(buffer, 0, n)
            }
            return out.toByteArray()
        }
    }

    // MARK: feed cards (Linka 1.0 Bridge look)

    private fun renderFeed() {
        if (!::feedView.isInitialized) return
        feedView.removeAllViews()
        if (!connected) {
            emptyView.visibility = View.GONE
            return
        }
        val entries = feed.entries
        emptyView.visibility = if (entries.isEmpty()) View.VISIBLE else View.GONE
        for (entry in entries) {
            val card = buildCard(entry)
            feedView.addView(card, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(8) })
        }
        if (entries.isNotEmpty()) {
            scroll.post { scroll.fullScroll(View.FOCUS_DOWN) }
        }
    }

    private fun buildCard(entry: BridgeEntry): View {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundResource(
                if (entry.source == BridgeItem.SOURCE_PHONE) R.drawable.bridge_card_phone
                else R.drawable.bridge_card_pc
            )
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        val meta = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val sourceName = if (entry.source == BridgeItem.SOURCE_PHONE) "PHONE" else "PC"
        val kindName = when (entry.kind) {
            BridgeItem.KIND_TEXT -> "TEXT"
            BridgeItem.KIND_IMAGE -> "IMAGE"
            else -> "FILE"
        }
        val source = TextView(this).apply {
            text = "$sourceName / $kindName"
            textSize = 10.5f
            setTypeface(typeface, Typeface.BOLD)
            letterSpacing = 0.08f
            setTextColor(0xFF8FA3B3.toInt())
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        meta.addView(source, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val time = TextView(this).apply {
            text = if (entry.idHex in pending) "Sending…" else BridgeRules.formatTime(entry.timestampMs)
            textSize = 10.5f
            setTypeface(typeface, Typeface.BOLD)
            setTextColor(0xFF8FA3B3.toInt())
        }
        meta.addView(time)
        card.addView(meta)

        when (entry.kind) {
            BridgeItem.KIND_TEXT -> {
                val text = entry.text.orEmpty()
                val body = TextView(this).apply {
                    this.text = text
                    textSize = 15f
                    setTextColor(0xFFECF4FA.toInt())
                    setLineSpacing(dp(3).toFloat(), 1f)
                    setTextIsSelectable(true)
                    breakStrategy = android.text.Layout.BREAK_STRATEGY_HIGH_QUALITY
                }
                card.addView(body, LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(8); bottomMargin = dp(10) })
                val copy = makeCardButton("Copy") { button ->
                    val cm = getSystemService(ClipboardManager::class.java)
                    cm?.setPrimaryClip(ClipData.newPlainText("Linka Bridge", text))
                    button.text = "Copied"
                    button.postDelayed({ if (button.isAttachedToWindow) button.text = "Copy" }, 1200)
                }
                card.addView(copy, LinearLayout.LayoutParams(dp(96), dp(38)))
            }
            BridgeItem.KIND_IMAGE -> {
                val bitmap = loadPreview(entry)
                if (bitmap != null) {
                    val image = ImageView(this).apply {
                        adjustViewBounds = true
                        scaleType = ImageView.ScaleType.FIT_CENTER
                        setBackgroundResource(R.drawable.bridge_image_bg)
                        setPadding(dp(1), dp(1), dp(1), dp(1))
                        contentDescription = "Image from $sourceName"
                        maxHeight = (resources.displayMetrics.heightPixels * 0.48f).toInt().coerceAtLeast(dp(180))
                        setImageBitmap(bitmap)
                    }
                    card.addView(image, LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply { topMargin = dp(8); bottomMargin = dp(10) })
                } else {
                    val unavailable = TextView(this).apply {
                        text = "Image preview unavailable."
                        textSize = 14f
                        setTextColor(0xFF8FA3B3.toInt())
                    }
                    card.addView(unavailable, LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply { topMargin = dp(8); bottomMargin = dp(10) })
                }
                val download = makeCardButton("Download") { downloadEntry(entry) }
                card.addView(download, LinearLayout.LayoutParams(dp(112), dp(38)))
            }
            else -> {
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                val icon = TextView(this).apply {
                    text = "\uD83D\uDCC4"
                    textSize = 24f
                }
                row.addView(icon, LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { marginEnd = dp(10) })
                val details = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
                val name = TextView(this).apply {
                    text = entry.filename.ifBlank { "file" }
                    textSize = 14.5f
                    setTypeface(typeface, Typeface.BOLD)
                    setTextColor(0xFFECF4FA.toInt())
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.MIDDLE
                }
                val size = TextView(this).apply {
                    text = BridgeRules.formatBytes(entry.size)
                    textSize = 12f
                    setTextColor(0xFF8FA3B3.toInt())
                }
                details.addView(name)
                details.addView(size)
                row.addView(details, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
                card.addView(row, LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(8); bottomMargin = dp(10) })
                val download = makeCardButton("Download") { downloadEntry(entry) }
                card.addView(download, LinearLayout.LayoutParams(dp(112), dp(38)))
            }
        }
        return card
    }

    private fun makeCardButton(label: String, onClick: (Button) -> Unit): Button {
        val button = Button(this)
        button.text = label
        button.isAllCaps = true
        button.setTextColor(0xFFB8C8D6.toInt())
        button.textSize = 11f
        button.setTypeface(Typeface.DEFAULT_BOLD)
        button.letterSpacing = 0.04f
        button.minWidth = 0
        button.minimumWidth = 0
        button.minHeight = 0
        button.minimumHeight = 0
        button.setPadding(dp(12), 0, dp(12), 0)
        button.background = ContextCompat.getDrawable(this, R.drawable.bridge_action_bg)
        button.stateListAnimator = null
        button.setOnClickListener { onClick(button) }
        return button
    }

    private fun loadPreview(entry: BridgeEntry): Bitmap? {
        val file = entry.file ?: return null
        previewCache.get(entry.idHex)?.let { return it }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        val maxSide = 640
        while (maxOf(bounds.outWidth / sample, bounds.outHeight / sample) > maxSide) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        val bitmap = try {
            BitmapFactory.decodeFile(file.absolutePath, options)
        } catch (_: OutOfMemoryError) {
            null
        } ?: return null
        previewCache.put(entry.idHex, bitmap)
        return bitmap
    }

    // MARK: downloading to Downloads (MediaStore on Android 10+)

    private fun downloadEntry(entry: BridgeEntry) {
        val file = entry.file
        if (file == null || !file.exists()) {
            showError("File is no longer available.")
            return
        }
        clearError()
        Thread({
            val error = saveToDownloads(entry, file)
            runOnUiThread {
                if (destroyed) return@runOnUiThread
                if (error == null) {
                    Toast.makeText(this, "Saved to Downloads", Toast.LENGTH_SHORT).show()
                } else {
                    showError(error)
                }
            }
        }, "linka-bridge-save").start()
    }

    private fun saveToDownloads(entry: BridgeEntry, file: File): String? {
        val name = entry.filename.ifBlank { "file" }
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, name)
                    put(MediaStore.Downloads.MIME_TYPE, entry.mime.ifBlank { "application/octet-stream" })
                    put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Linka")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val resolver = contentResolver
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: return "Could not create the download."
                try {
                    val out = resolver.openOutputStream(uri) ?: throw java.io.IOException("No output stream")
                    out.use { target -> file.inputStream().use { source -> source.copyTo(target) } }
                    val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                    resolver.update(uri, done, null, null)
                    null
                } catch (e: Exception) {
                    runCatching { resolver.delete(uri, null, null) }
                    "Download failed: ${e.message ?: "unknown error"}"
                }
            } else {
                // API 26-28: public Downloads needs WRITE_EXTERNAL_STORAGE; keep it
                // permission-free in the app's external Downloads folder instead.
                val dir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
                dir.mkdirs()
                var target = File(dir, name)
                var suffix = 1
                val base = target.nameWithoutExtension
                val ext = target.extension
                while (target.exists()) {
                    target = File(dir, "$base (${suffix++})${if (ext.isEmpty()) "" else ".$ext"}")
                }
                file.inputStream().use { input -> target.outputStream().use { input.copyTo(it) } }
                null
            }
        } catch (e: Exception) {
            "Download failed: ${e.message ?: "unknown error"}"
        }
    }

    private fun buildDeviceInfo(): DeviceInfo {
        val metrics = resources.displayMetrics
        val refresh = 60f
        return DeviceInfo(
            screenW = metrics.widthPixels,
            screenH = metrics.heightPixels,
            xdpi = metrics.xdpi,
            ydpi = metrics.ydpi,
            maxRefresh = refresh,
            codecs = 1L,
            maxDecodeW = 3840,
            maxDecodeH = 3840,
            model = Build.MODEL ?: "Android",
            osVersion = Build.VERSION.RELEASE ?: "",
        )
    }

    companion object {
        private object NoOpListener : LinkaSession.Listener {
            override fun onSasCode(code: String, confirm: (Boolean) -> Unit) = confirm(false)
            override fun onConfig(config: Config) {}
            override fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {}
            override fun onCursorPos(x: Int, y: Int, visible: Boolean) {}
            override fun onNotice(notice: Notice) {}
            override fun onDisconnected(reason: String) {}
        }
    }
}
