package app.linka.client.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.util.Size
import android.view.View
import android.widget.TextView
import androidx.annotation.OptIn
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.CameraSelector
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.zxing.BinaryBitmap
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.MultiFormatReader
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors

/** Minimal QR scanner (CameraX preview + ZXing decode) for the Mac app's pairing QR. */
class QrScanActivity : AppCompatActivity() {
    private val cameraExecutor = Executors.newSingleThreadExecutor()
    @Volatile private var done = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val previewView = PreviewView(this).apply {
            layoutParams = android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT
            )
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
        val frame = android.widget.FrameLayout(this)
        fitSystemBars(frame)
        val density = resources.displayMetrics.density
        frame.addView(previewView)
        val hint = TextView(this).apply {
            text = "Apunta al QR de la ventana de Linka en tu Mac"
            setTextColor(android.graphics.Color.WHITE)
            textSize = 16f
            setBackgroundColor(0x99000000.toInt())
            setPadding(32, 20, 32, 20)
        }
        val hintParams = android.widget.FrameLayout.LayoutParams(
            android.widget.FrameLayout.LayoutParams.WRAP_CONTENT,
            android.widget.FrameLayout.LayoutParams.WRAP_CONTENT
        ).apply { gravity = android.view.Gravity.BOTTOM or android.view.Gravity.CENTER_HORIZONTAL; bottomMargin = (32 * density).toInt() }
        hint.layoutParams = hintParams
        frame.addView(hint)
        val cancel = android.widget.ImageButton(this).apply {
            setImageResource(app.linka.client.R.drawable.ic_close)
            setBackgroundResource(app.linka.client.R.drawable.chip_bg)
            contentDescription = "Cancelar"
            setOnClickListener { finish() }
        }
        val size = (48 * density).toInt()
        frame.addView(cancel, android.widget.FrameLayout.LayoutParams(size, size).apply {
            gravity = android.view.Gravity.TOP or android.view.Gravity.END
            setMargins(0, size / 3, size / 3, 0)
        })
        setContentView(frame)

        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.CAMERA), REQUEST_CAMERA)
        } else {
            startCamera(previewView)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_CAMERA) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startCamera(findPreviewView())
            } else {
                // Tell the caller why we came back empty instead of looping silently.
                setResult(RESULT_CANCELED, Intent().putExtra(EXTRA_ERROR, "camera_denied"))
                finish()
            }
        }
    }

    private fun findPreviewView(): PreviewView {
        val root = window.decorView as android.view.ViewGroup
        fun find(v: View): PreviewView? {
            if (v is PreviewView) return v
            if (v is android.view.ViewGroup) for (i in 0 until v.childCount) find(v.getChildAt(i))?.let { return it }
            return null
        }
        return find(root)!!
    }

    private fun startCamera(previewView: PreviewView) {
        val providerFuture = ProcessCameraProvider.getInstance(this)
        providerFuture.addListener({
            if (isDestroyed || isFinishing) return@addListener
            try {
                val provider = providerFuture.get()
                val preview = Preview.Builder().build().also { it.surfaceProvider = previewView.surfaceProvider }
                val analysis = ImageAnalysis.Builder()
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .setTargetResolution(Size(1280, 720))
                    .build()
                    .also { it.setAnalyzer(cameraExecutor, QrAnalyzer { contents -> onDecoded(contents) }) }
                provider.unbindAll()
                provider.bindToLifecycle(this, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
            } catch (e: Exception) {
                setResult(RESULT_CANCELED, Intent().putExtra(EXTRA_ERROR, "camera_error"))
                finish()
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun onDecoded(contents: String) {
        if (done) return
        done = true
        runOnUiThread {
            setResult(RESULT_OK, Intent().putExtra(EXTRA_CONTENTS, contents))
            finish()
        }
    }

    override fun onDestroy() {
        cameraExecutor.shutdown()
        super.onDestroy()
    }

    private class QrAnalyzer(private val onResult: (String) -> Unit) : ImageAnalysis.Analyzer {
        private val reader = MultiFormatReader()

        @OptIn(ExperimentalGetImage::class)
        override fun analyze(image: ImageProxy) {
            try {
                // ZXing locates QR finder patterns in any orientation. Read the
                // sensor plane directly, respecting row padding instead of rotating.
                val plane = image.planes[0]
                val bytes = ByteArray(plane.buffer.remaining())
                plane.buffer.get(bytes)
                val source = PlanarYUVLuminanceSource(bytes, plane.rowStride, image.height,
                    0, 0, image.width, image.height, false)
                val bitmap = BinaryBitmap(HybridBinarizer(source))
                val result = reader.decode(bitmap)
                result.text?.let(onResult)
            } catch (_: ReaderException) {
                // Not a QR in this frame; keep scanning.
            } catch (_: Exception) {
                // Transitional frames (rotation, partial planes) — keep scanning.
            } finally {
                image.close()
            }
        }
    }

    companion object {
        const val EXTRA_CONTENTS = "qr_contents"
        const val EXTRA_ERROR = "qr_error"
        private const val REQUEST_CAMERA = 42
    }
}

