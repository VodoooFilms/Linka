package app.linka.client.data

import android.content.Context
import android.os.Build
import app.linka.client.protocol.LinkaCrypto

/** Stable per-install device identity (persisted locally). */
class Identity(context: Context) {
    private val prefs = context.getSharedPreferences("linka_identity", Context.MODE_PRIVATE)

    val deviceId: ByteArray by lazy {
        val hex = prefs.getString("device_id_hex", null)
        val existing = hex?.let { hexToBytes(it) }
        if (existing != null && existing.size == 16) {
            existing
        } else {
            val generated = LinkaCrypto.randomBytes(16)
            prefs.edit().putString("device_id_hex", bytesToHex(generated)).apply()
            generated
        }
    }

    var deviceName: String
        get() = prefs.getString("device_name", null) ?: Build.MODEL ?: "Android"
        set(value) {
            prefs.edit().putString("device_name", value).apply()
        }

    companion object {
        fun bytesToHex(bytes: ByteArray): String = bytes.joinToString("") { "%02x".format(it) }
        fun hexToBytes(hex: String): ByteArray? {
            if (hex.length % 2 != 0) return null
            return try {
                ByteArray(hex.length / 2) { i ->
                    hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
                }
            } catch (e: Exception) {
                null
            }
        }
    }
}
