package app.linka.client.ui

import android.graphics.Color
import android.hardware.display.DisplayManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import app.linka.client.R
import app.linka.client.data.Identity
import app.linka.client.data.PairingStore
import app.linka.client.data.ProfileStore
import app.linka.client.protocol.Config
import app.linka.client.protocol.DeviceInfo
import app.linka.client.protocol.Notice
import app.linka.client.protocol.Proto
import app.linka.client.session.LinkaSession
import app.linka.client.session.SessionHub
import com.google.android.material.button.MaterialButtonToggleGroup
import java.net.InetSocketAddress
import java.net.Socket

class MainActivity : AppCompatActivity() {
    private lateinit var identity: Identity
    private lateinit var pairing: PairingStore
    private lateinit var profiles: ProfileStore

    private lateinit var statusText: TextView
    private lateinit var modeGroup: MaterialButtonToggleGroup
    private lateinit var bridgeButton: Button
    private lateinit var pairedList: LinearLayout

    @Volatile private var connecting = false
    @Volatile private var dialing: Socket? = null
    private val density get() = resources.displayMetrics.density
    private fun dp(n: Int) = (n * density).toInt()
    private lateinit var scan: Button
    private var cameraDenied = false

    @Volatile private var activeSession: LinkaSession? = null
    private var streamLaunched = false


    private fun setupHomeColumns() {
        val columns = findViewById<LinearLayout>(R.id.homeColumns)
        val modes = findViewById<LinearLayout>(R.id.homeModes)
        val connect = findViewById<LinearLayout>(R.id.homeConnect)
        val logo = findViewById<android.view.View>(R.id.linka_logo)
        var previous: Boolean? = null
        val home = findViewById<android.view.View>(R.id.home)
        home.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
            val usable = v.width - v.paddingLeft - v.paddingRight
            val wide = usable >= dp(600) && usable > v.height
            if (previous == wide) return@addOnLayoutChangeListener
            previous = wide
            columns.orientation = if (wide) LinearLayout.HORIZONTAL else LinearLayout.VERTICAL
            columns.gravity = if (wide) android.view.Gravity.CENTER else android.view.Gravity.CENTER_HORIZONTAL
            columns.setPadding(dp(24),dp(if (wide) 12 else 24),dp(24),dp(if (wide) 24 else 32))
            listOf(modes, connect).forEachIndexed { index, panel ->
                panel.layoutParams = LinearLayout.LayoutParams(if (wide) 0 else -1, -2, if (wide) 1f else 0f).apply {
                    if (wide && index == 1) marginStart = dp(32)
                }
            }
            logo.layoutParams = (logo.layoutParams as LinearLayout.LayoutParams).apply {
                width = dp(if (wide) 56 else 90)
                height = width
                topMargin = dp(if (wide) 0 else 68)
            }
            fun spacing(id: Int, margin: Int) {
                val child = findViewById<android.view.View>(id)
                child.layoutParams = (child.layoutParams as LinearLayout.LayoutParams).apply { topMargin = dp(margin) }
            }
            spacing(R.id.modeGroup, if (wide) 16 else 34)
            spacing(R.id.savedTitle, if (wide) 0 else 46)
            home.scrollTo(0,0)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        setupHomeColumns()
        fitSystemBars(findViewById(R.id.homeSafeArea), reserveBars = true)

        identity = Identity(this)
        pairing = PairingStore(this)
        profiles = ProfileStore(this)

        statusText = findViewById(R.id.statusText)
        modeGroup = findViewById(R.id.modeGroup)
        bridgeButton = findViewById(R.id.bridgeButton)
        pairedList = findViewById(R.id.pairedList)

        bridgeButton.setOnClickListener {
            if (connecting) return@setOnClickListener
            startActivity(android.content.Intent(this, BridgeActivity::class.java))
        }

        modeGroup.check(if (profiles.lastMode == Proto.APP_CONTROL) R.id.btnControl else R.id.btnExtend)
        modeGroup.addOnButtonCheckedListener { _, checkedId, isChecked ->
            if (!isChecked) return@addOnButtonCheckedListener
            profiles.lastMode = if (checkedId == R.id.btnControl) Proto.APP_CONTROL else Proto.APP_EXTEND
            updateModeHint()
        }

        scan = findViewById(R.id.scanButton)
        scan.setOnClickListener {
            if (cameraDenied) {
                startActivity(android.content.Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")))
            } else if (!connecting) {
                launchScan()
            }
        }
        updateModeHint()
        refreshPaired()
    }

    private val streamLauncher = registerForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.StartActivityForResult()
    ) { result ->
        activeSession?.close()
        activeSession = null
        streamLaunched = false
        setBusy(false)
        refreshPaired()
        if (result.resultCode == StreamActivity.RESULT_RESCAN_EXTEND) {
            profiles.lastMode = Proto.APP_EXTEND
            modeGroup.check(R.id.btnExtend)
            if (!cameraDenied) {
                android.widget.Toast.makeText(this, "Escanea el QR de la Mac para volver a Extender", android.widget.Toast.LENGTH_SHORT).show()
                launchScan()
            } else {
                statusText.visibility = android.view.View.VISIBLE
                statusText.text = "Permite la cámara para volver a Extender con el QR."
            }
        } else {
            statusText.text = "Sesión cerrada. Toca tu Mac para volver a conectar."
        }
    }

    override fun onResume() {
        super.onResume()
        if (cameraDenied && checkSelfPermission(android.Manifest.permission.CAMERA) == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            cameraDenied = false
            scan.setText(R.string.scan_qr)
            statusText.setText(R.string.status_idle)
        }
        modeGroup.check(if (profiles.lastMode == Proto.APP_CONTROL) R.id.btnControl else R.id.btnExtend)
        updateModeHint()
        refreshPaired()
        if (activeSession == null || activeSession?.isClosed() == true) {
            if (dialing == null) setBusy(false)
        }
    }

    private fun updateModeHint() {
        val control = profiles.lastMode == Proto.APP_CONTROL
        findViewById<TextView>(R.id.modeHint).text = if (control)
            "Toca la imagen para apuntar y hacer clic. Desliza en los márgenes para mover el cursor o usa dos dedos para desplazarte."
        else "Arrastra ventanas desde la Mac. Toca para hacer clic o usa dos dedos para ampliar y mover la vista."
        findViewById<android.widget.ImageView>(R.id.modeArt).setImageResource(
            if (control) R.drawable.art_control else R.drawable.art_extend)
    }

    private fun setBusy(busy: Boolean) {
        connecting = busy
        scan.isEnabled = !busy
        modeGroup.isEnabled = !busy
        bridgeButton.isEnabled = !busy
        for (i in 0 until pairedList.childCount) pairedList.getChildAt(i).isEnabled = !busy
    }

    override fun onDestroy() {
        dialing?.close()
        if (!streamLaunched) activeSession?.close()
        super.onDestroy()
    }

    private fun refreshPaired() {
        pairedList.removeAllViews()
        val hosts = pairing.pairedHosts()
        findViewById<TextView>(R.id.savedTitle).visibility = if (hosts.isEmpty()) android.view.View.GONE else android.view.View.VISIBLE
        // No saved Macs: keep the scan button airy under the mode switch
        // instead of leaving the empty paired-device header gap.
        (scan.layoutParams as LinearLayout.LayoutParams).topMargin = dp(if (hosts.isEmpty()) 36 else 16)
        for ((name, hostHex) in hosts) {
            val addr = pairing.addressForHostHex(hostHex)
            val row = TextView(this).apply {
                text = if (addr != null) name else "$name · Escanea el QR"
                setTextColor(Color.WHITE)
                textSize = 16f
                maxLines = 2
                ellipsize = android.text.TextUtils.TruncateAt.END
                gravity = android.view.Gravity.CENTER_VERTICAL
                setPadding(dp(16), dp(16), dp(16), dp(16))
                setBackgroundResource(R.drawable.panel)
                setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_monitor, 0, R.drawable.ic_next, 0)
                compoundDrawablePadding = dp(12)
                isEnabled = !connecting
                setOnClickListener {
                    if (connecting) return@setOnClickListener
                    if (addr != null) connectTo(addr.first, addr.second, Identity.hexToBytes(hostHex))
                    else scan.performClick()
                }
            }
            pairedList.addView(row, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(8) })
        }
    }

    private fun handleClient(socket: Socket, expected: ByteArray? = null, token: ByteArray? = null) {
        if (isDestroyed || isFinishing) { socket.close(); return }
        socket.tcpNoDelay = true
        val sessionRef = arrayOfNulls<LinkaSession>(1)
        val listener = object : LinkaSession.Listener {
            override fun onSasCode(code: String, confirm: (Boolean) -> Unit) {
                runOnUiThread {
                    AlertDialog.Builder(this@MainActivity)
                        .setTitle("Código de emparejamiento")
                        .setMessage("El código en tu Mac es:\n\n$code\n\n¿Coinciden?")
                        .setCancelable(false)
                        .setPositiveButton("Sí, emparejar") { _, _ -> confirm(true) }
                        .setNegativeButton("No") { _, _ -> confirm(false) }
                        .show()
                }
            }

            override fun onReady() {
                val session = sessionRef[0] ?: return
                if (expected != null) pairing.setAddress(session.hostId, socket.inetAddress.hostAddress ?: return, socket.port)
                runOnUiThread {
                    if (isDestroyed || isFinishing || session.isClosed() || activeSession !== session) return@runOnUiThread
                    if (!streamLaunched) {
                        streamLaunched = true
                        SessionHub.current = session
                        statusText.text = "Mac conectada"
                        streamLauncher.launch(android.content.Intent(this@MainActivity, StreamActivity::class.java))
                    }
                }
            }
            override fun onConfig(config: Config) {}
            override fun onVideoFrame(streamId: Long, frameId: Long, ptsUs: Long, keyframe: Boolean, data: ByteArray) {
                sessionRef[0]?.sendAck(streamId, frameId, 0)
            }
            override fun onCursorPos(x: Int, y: Int, visible: Boolean) {}
            override fun onNotice(notice: Notice) {
                runOnUiThread { if (!streamLaunched) statusText.text = notice.message }
            }
            override fun onDisconnected(reason: String) {
                runOnUiThread {
                    if (isDestroyed || streamLaunched || activeSession?.let { it !== sessionRef[0] } == true) return@runOnUiThread
                    setBusy(false)
                    refreshPaired()
                    statusText.text = when {
                        reason == "identity" || reason.contains("auth") -> "No se pudo verificar la Mac. Escanea el QR actual de Linka 2."
                        else -> "Se cerró la conexión. Comprueba que Linka 2 esté abierta en la Mac."
                    }
                }
            }
        }
        val session = LinkaSession(
            socket = socket,
            pairing = pairing,
            profiles = profiles,
            deviceId = identity.deviceId,
            deviceName = identity.deviceName,
            pairingToken = token,
            expectedHost = expected,
            listener = listener,
        )
        sessionRef[0] = session
        activeSession = session
        dialing = null
        runOnUiThread { statusText.text = "Verificando la Mac…" }
        session.start(buildDeviceInfo())
        while (!session.isClosed()) {
            try { Thread.sleep(200) } catch (_: InterruptedException) { break }
        }
        if (activeSession === session) activeSession = null
    }

    // MARK: QR pairing (the Linka 1.0 way: the Mac shows a QR, the phone scans it)

    private val scanLauncher = registerForActivityResult(androidx.activity.result.contract.ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) {
            result.data?.getStringExtra(QrScanActivity.EXTRA_CONTENTS)?.let { handleQrPayload(it) }
        } else if (result.data?.getStringExtra(QrScanActivity.EXTRA_ERROR) == "camera_denied") {
            cameraDenied = true
            scan.text = "Abrir ajustes de cámara"
            statusText.text = "Permite la cámara para leer el QR. Las Macs guardadas funcionan sin cámara."
        } else if (result.data?.getStringExtra(QrScanActivity.EXTRA_ERROR) == "camera_error") {
            statusText.text = "No se pudo abrir la cámara. Cierra otras apps que la estén usando."
        }
    }

    private fun launchScan() {
        scanLauncher.launch(android.content.Intent(this, QrScanActivity::class.java))
    }

    private fun handleQrPayload(contents: String) {
        val link = PairLink.parse(contents)
        if (link == null) {
            statusText.text = "Abre la versión actual de Linka 2 en la Mac y escanea su QR."
            return
        }
        connectTo(link.host, link.port, Identity.hexToBytes(link.id), Identity.hexToBytes(link.secret))
    }

    private fun connectTo(host: String, port: Int, expected: ByteArray?, token: ByteArray? = null) {
        if (connecting || expected == null) return
        setBusy(true)
        statusText.text = "Conectando con tu Mac…"
        val socket = Socket()
        dialing = socket
        Thread({
            try {
                socket.connect(InetSocketAddress(host, port), 6000)
                handleClient(socket, expected, token)
            } catch (e: Exception) {
                socket.close()
                dialing = null
                runOnUiThread {
                    if (isDestroyed) return@runOnUiThread
                    setBusy(false)
                    statusText.text = "Abre Linka 2 y comprueba que ambos estén en la misma red. Si cambió la IP, escanea el nuevo QR."
                }
            }
        }, "linka-connect").start()
    }

    private fun buildDeviceInfo(): DeviceInfo {
        val metrics = resources.displayMetrics
        val display = getSystemService(DisplayManager::class.java)?.getDisplay(0)
        val refresh = display?.mode?.refreshRate ?: 60f
        return DeviceInfo(
            screenW = metrics.widthPixels,
            screenH = metrics.heightPixels,
            xdpi = metrics.xdpi,
            ydpi = metrics.ydpi,
            maxRefresh = refresh,
            codecs = 1L, // H.264 via MediaCodec
            maxDecodeW = 3840,
            maxDecodeH = 3840,
            model = Build.MODEL ?: "Android",
            osVersion = Build.VERSION.RELEASE ?: "",
        )
    }
}
