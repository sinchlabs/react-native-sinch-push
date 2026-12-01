package com.sinchpush.e2ee

import com.sinchpush.socket.BoundedLru
import java.io.File

/** Where the `enc` set lives between process starts. */
internal interface E2eeEncStorage {
    /** The persisted entries, oldest first; empty when there are none or they cannot be read. */
    fun load(): List<String>

    fun save(entries: List<String>)

    fun delete()
}

/**
 * The persisted set of the last 256 `enc` values (CONTRACT E16, F8): the 32-byte encapsulated key
 * of E5, unique per envelope and identical in the relay copy and the provider copy of one
 * envelope, so both copies show once. `sid` is not the key.
 *
 * **An entry is written only after a successful open** (the caller's rule: [insert] is called with
 * the `enc` of an envelope that opened). A forged `enc` cannot poison the set, and a failed open
 * may be reported twice, which is accepted. The set holds public ciphertext bytes, no plaintext
 * and no secret. Android keeps it in app storage; the iOS NSE/app share a file instead.
 *
 * **The storage is the truth, not this instance (S5).** Every operation reloads the entries under one
 * process-wide lock, so two instances over the same storage (the FCM service and the socket path each
 * build their own) cannot overwrite each other's entries with a stale snapshot.
 */
internal class E2eeSeenSet(
    private val storage: E2eeEncStorage,
    private val capacity: Int = CAPACITY,
) {
    private val entries = BoundedLru<String, Boolean>(capacity)

    /** Replaces the in-memory view with what the storage holds now. Call under [LOCK]. */
    private fun reload() {
        entries.restore(storage.load().takeLast(capacity)) { true }
    }

    /** `true` when [enc] was not in the set (it is now); `false` for a duplicate. */
    fun insert(enc: ByteArray): Boolean = synchronized(LOCK) {
        reload()
        val fresh = entries.put(Base64Url.encode(enc), true)
        if (fresh) storage.save(entries.keys())
        fresh
    }

    fun contains(enc: ByteArray): Boolean = synchronized(LOCK) {
        reload()
        entries.containsKey(Base64Url.encode(enc))
    }

    fun size(): Int = synchronized(LOCK) {
        reload()
        entries.size()
    }

    /** Identity change, withdraw or logout: nothing sealed for the previous user stays. */
    fun clear() = synchronized(LOCK) {
        entries.clear()
        storage.delete()
    }

    companion object {
        const val CAPACITY = 256

        /** One monitor for every instance in the process: the file is shared, so the lock is too. */
        private val LOCK = Any()
    }
}

/** One text line per entry, written through a temp file so a kill never leaves half a file. */
internal class FileE2eeEncStorage(private val file: File) : E2eeEncStorage {
    override fun load(): List<String> = try {
        if (file.isFile) file.readLines().filter { it.isNotEmpty() } else emptyList()
    } catch (e: java.io.IOException) {
        emptyList()
    }

    override fun save(entries: List<String>) {
        try {
            atomicWrite(file, entries.joinToString("\n").toByteArray(Charsets.UTF_8))
        } catch (e: java.io.IOException) {
            // Best effort: the in-memory set still dedupes this process; a lost write only means a
            // duplicate may show again after a restart.
        }
    }

    override fun delete() {
        file.delete()
    }
}

internal fun atomicWrite(file: File, bytes: ByteArray) {
    file.parentFile?.mkdirs()
    val temp = File(file.parentFile, file.name + ".tmp")
    temp.outputStream().use { it.write(bytes) }
    if (!temp.renameTo(file)) {
        file.delete()
        if (!temp.renameTo(file)) throw java.io.IOException("could not replace ${file.name}")
    }
}
