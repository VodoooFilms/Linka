package app.linka.client.data

import android.content.Context
import app.linka.client.protocol.Proto

/** Per-device product profile (PLAN §4): last mode, placement, trackpad feel. */
class ProfileStore(context: Context) {
    private val prefs = context.getSharedPreferences("linka_profile", Context.MODE_PRIVATE)

    var lastMode: Int
        get() = prefs.getInt("mode_v3", Proto.APP_CONTROL)
        set(value) {
            prefs.edit().putInt("mode_v3", value).apply()
        }

    var side: String
        get() = prefs.getString("side", "right") ?: "right"
        set(value) {
            prefs.edit().putString("side", value).apply()
        }

    var trackpadGain: Float
        get() = prefs.getFloat("trackpad_gain", 1.25f)
        set(value) {
            prefs.edit().putFloat("trackpad_gain", value).apply()
        }
}
