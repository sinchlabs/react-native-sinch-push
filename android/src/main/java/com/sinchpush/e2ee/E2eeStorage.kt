package com.sinchpush.e2ee

import java.io.File

/**
 * Where the E2EE state that is not a key record lives (the failure ledger, the retry set): a tiny
 * key-to-text store. Ported from the native SDK's `TextStore` seam, so the two ported classes below
 * (`E2eeFailureLedger`, `E2eeFetchRetry`) are the native ones line for line; only the file format
 * differs (RN has no kotlinx.serialization, so they write separator-delimited text).
 */
internal interface E2eeTextStore {
    /** The text stored under [key], or `null` when there is none or it cannot be read. */
    fun read(key: String): String?

    /** Stores [value] (`null` deletes). `false` when it did not reach storage. */
    fun write(key: String, value: String?): Boolean
}

/**
 * One file per key under [dir] (`noBackupFilesDir/sinch-e2ee`, excluded from backup and device transfer, n3), written
 * through a temp file so a kill never leaves half a file.
 */
internal class FileE2eeTextStore(private val dir: File) : E2eeTextStore {
    override fun read(key: String): String? = try {
        val file = File(dir, "$key.txt")
        if (file.isFile) file.readText(Charsets.UTF_8) else null
    } catch (e: java.io.IOException) {
        null
    }

    override fun write(key: String, value: String?): Boolean = try {
        val file = File(dir, "$key.txt")
        if (value == null) {
            file.delete()
            true
        } else {
            atomicWrite(file, value.toByteArray(Charsets.UTF_8))
            true
        }
    } catch (e: java.io.IOException) {
        false
    }
}

/**
 * The identity generation, in memory only: the one mechanism that keeps work started for one identity from landing on
 * the next one. Ported from the native `IdentityEpoch`; in RN the identity is JS's, so the generation advances where
 * the native key material is wiped (another user, a withdraw, a logout: [E2eeKeyStore]'s `onWipe`).
 *
 * Work that belongs to an identity captures [current] when it starts (a fetch, a foreground retry) and checks
 * [isCurrent] at the point of use, right before any write, event or notification. [lock] is held by a wipe while it
 * advances, and by whoever must check the generation and write in one step, so a wipe never lands between the two.
 */
internal object IdentityEpoch {
    val lock = Any()

    private val epoch = java.util.concurrent.atomic.AtomicLong(0)

    fun current(): Long = epoch.get()

    fun isCurrent(captured: Long): Boolean = epoch.get() == captured

    fun advance(): Long = synchronized(lock) { epoch.incrementAndGet() }

    inline fun commit(captured: Long, block: () -> Unit): Boolean = synchronized(lock) {
        if (!isCurrent(captured)) return@synchronized false
        block()
        true
    }

    internal fun resetForTesting() {
        synchronized(lock) { epoch.set(0L) }
    }
}
