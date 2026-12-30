package app.linka.client.bridge

import app.linka.client.protocol.BridgeItem
import app.linka.client.protocol.BridgeRules
import java.io.File

/** UI-facing Bridge entry. Media bytes live in cache files, never as huge byte arrays in RAM. */
data class BridgeEntry(
    val id: ByteArray,
    val source: Int,
    val kind: Int,
    val timestampMs: Long,
    val filename: String,
    val mime: String,
    val size: Int,
    val text: String?,
    val file: File?,
) {
    val idHex: String get() = id.joinToString("") { "%02x".format(it) }
    val isText: Boolean get() = kind == BridgeItem.KIND_TEXT
    val isImage: Boolean get() = kind == BridgeItem.KIND_IMAGE
}

/**
 * Bounded local mirror of the host's Bridge feed (30 items / 64 MiB). Media
 * payloads are materialized into `dir` so only metadata stays in memory.
 * Mutations are expected on the UI thread; [materialize]/[storeFile] may run
 * on a worker thread before the entry is posted back.
 */
class BridgeFeed(private val dir: File) {
    private val _entries = mutableListOf<BridgeEntry>()
    val entries: List<BridgeEntry> get() = _entries.toList()
    var totalBytes: Int = 0
        private set

    init { dir.mkdirs() }

    fun fileFor(id: ByteArray): File = File(dir, id.joinToString("") { "%02x".format(it) })

    fun storeFile(id: ByteArray, content: ByteArray): File {
        dir.mkdirs()
        val file = fileFor(id)
        file.writeBytes(content)
        return file
    }

    fun entryFor(item: BridgeItem, file: File?): BridgeEntry {
        val clean = BridgeRules.sanitize(item)
        return if (clean.kind == BridgeItem.KIND_TEXT) {
            BridgeEntry(clean.id, clean.source, clean.kind, clean.timestampMs, "", "text/plain",
                clean.content.size, String(clean.content, Charsets.UTF_8), null)
        } else {
            BridgeEntry(clean.id, clean.source, clean.kind, clean.timestampMs, clean.filename, clean.mime,
                clean.content.size, null, file)
        }
    }

    /** Writes image/file payloads to the cache directory; safe off the UI thread. */
    fun materialize(item: BridgeItem): BridgeEntry {
        val clean = BridgeRules.sanitize(item)
        val file = if (clean.kind == BridgeItem.KIND_TEXT) null else storeFile(clean.id, clean.content)
        return entryFor(clean, file)
    }

    /** Appends an entry, evicting oldest until 30 items / 64 MiB hold. */
    fun add(entry: BridgeEntry): List<ByteArray> {
        if (_entries.any { it.id.contentEquals(entry.id) }) return emptyList()
        _entries.add(entry)
        totalBytes += entry.size
        val evicted = mutableListOf<ByteArray>()
        while (_entries.size > BridgeRules.MAX_ITEMS || totalBytes > BridgeRules.MAX_TOTAL_BYTES) {
            val old = _entries.removeAt(0)
            totalBytes -= old.size
            old.file?.delete()
            evicted += old.id
        }
        return evicted
    }

    fun remove(id: ByteArray): Boolean {
        val index = _entries.indexOfFirst { it.id.contentEquals(id) }
        if (index < 0) return false
        val old = _entries.removeAt(index)
        totalBytes -= old.size
        old.file?.delete()
        return true
    }

    fun clear() {
        _entries.forEach { it.file?.delete() }
        _entries.clear()
        totalBytes = 0
    }

    fun wipe() {
        clear()
        dir.deleteRecursively()
    }
}
