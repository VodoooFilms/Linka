package app.linka.client.data

import android.content.Context

/** Paired Macs: hostId → (pair secret, display name). Local only. */
class PairingStore(context: Context) {
    private val prefs = context.getSharedPreferences("linka_pairing", Context.MODE_PRIVATE)

    fun secretForHostId(hostId: ByteArray): ByteArray? {
        val hex = prefs.getString(secretKey(hostId), null) ?: return null
        return Identity.hexToBytes(hex)
    }

    fun setSecret(hostId: ByteArray, secret: ByteArray) {
        prefs.edit().putString(secretKey(hostId), Identity.bytesToHex(secret)).apply()
    }

    fun setHostName(hostId: ByteArray, name: String) {
        prefs.edit().putString(nameKey(hostId), name).apply()
    }

    /** (display name, hostId hex) pairs for the home screen. */
    fun pairedHosts(): List<Pair<String, String>> {
        return prefs.all.entries
            .filter { it.key.startsWith("name_") }
            .map { entry ->
                val hostHex = entry.key.removePrefix("name_")
                (entry.value as? String ?: hostHex) to hostHex
            }
            .sortedBy { it.first }
    }

    /** Last known address (ip:port) for tap-to-reconnect from the home screen. */
    fun setAddress(hostId: ByteArray, host: String, port: Int) {
        prefs.edit().putString(addressKey(hostId), "$host:$port").apply()
    }

    fun addressForHostHex(hostHex: String): Pair<String, Int>? {
        val raw = prefs.getString("addr_$hostHex", null) ?: return null
        val parts = raw.split(":")
        if (parts.size != 2) return null
        val port = parts[1].toIntOrNull() ?: return null
        return parts[0] to port
    }

    private fun secretKey(hostId: ByteArray) = "secret_" + Identity.bytesToHex(hostId)
    private fun nameKey(hostId: ByteArray) = "name_" + Identity.bytesToHex(hostId)
    private fun addressKey(hostId: ByteArray) = "addr_" + Identity.bytesToHex(hostId)
}
