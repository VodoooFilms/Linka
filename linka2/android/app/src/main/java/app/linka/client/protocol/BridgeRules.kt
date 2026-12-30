package app.linka.client.protocol

import java.util.Locale

/** Validation and limits shared by the phone Bridge UI (mirrors Swift BridgeStore). */
object BridgeRules {
    /** 5x the Linka 1.0 limit; raw bytes fit one encrypted 32 MiB frame. */
    const val MAX_ITEM_BYTES = 25 * 1024 * 1024
    const val MAX_ITEMS = 30
    const val MAX_TOTAL_BYTES = 64 * 1024 * 1024

    fun errorFor(item: BridgeItem): String? {
        if (item.id.size != 16) return "Invalid bridge item."
        if (item.content.isEmpty()) return "Empty bridge item."
        if (item.content.size > MAX_ITEM_BYTES) {
            val mb = item.content.size.toDouble() / (1024.0 * 1024.0)
            return "File too large (${String.format(Locale.US, "%.1f", mb)}MB). Maximum is 25MB."
        }
        if (item.kind == BridgeItem.KIND_TEXT) {
            val decoder = Charsets.UTF_8.newDecoder()
            try {
                decoder.decode(java.nio.ByteBuffer.wrap(item.content))
            } catch (_: Exception) {
                return "Invalid text message."
            }
        }
        return null
    }

    fun sanitize(item: BridgeItem): BridgeItem {
        if (item.kind == BridgeItem.KIND_TEXT) {
            return item.copy(filename = "", mime = "text/plain")
        }
        val name = sanitizeFilename(item.filename, item.kind)
        val mime = item.mime.trim()
        val cleanMime = if (mime.isEmpty() || mime.toByteArray().size > 100)
            (if (item.kind == BridgeItem.KIND_IMAGE) "image/png" else "application/octet-stream") else mime
        return item.copy(filename = name, mime = cleanMime)
    }

    fun sanitizeFilename(raw: String, kind: Int): String {
        var name = raw.replace('\\', '/')
        val slash = name.lastIndexOf('/')
        if (slash >= 0) name = name.substring(slash + 1)
        name = name.filter { !it.isISOControl() }.trim()
        if (name.isEmpty() || name == "." || name == "..") {
            name = if (kind == BridgeItem.KIND_IMAGE) "image.png" else "file"
        }
        if (name.toByteArray().size > 180) {
            val dot = name.lastIndexOf('.')
            val suffix = if (dot > 0 && dot < name.length - 1)
                name.substring(dot).takeIf { it.toByteArray().size <= 33 }.orEmpty() else ""
            val room = 180 - suffix.toByteArray().size
            var end = 0
            var used = 0
            while (end < name.length) {
                val cp = name.codePointAt(end)
                used += when { cp < 128 -> 1; cp < 2048 -> 2; cp < 65536 -> 3; else -> 4 }
                if (used > room) break
                end += Character.charCount(cp)
            }
            name = name.substring(0, end) + suffix
            if (name == "." || name == "..") name = "file"
        }
        return name
    }

    fun formatBytes(bytes: Int): String = when {
        bytes < 1024 -> "$bytes B"
        bytes < 1024 * 1024 -> String.format(Locale.US, "%.1f KB", bytes / 1024.0)
        else -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
    }

    fun formatTime(timestampMs: Long): String {
        val format = java.text.SimpleDateFormat("HH:mm", Locale.getDefault())
        return format.format(java.util.Date(if (timestampMs > 0) timestampMs else System.currentTimeMillis()))
    }
}
