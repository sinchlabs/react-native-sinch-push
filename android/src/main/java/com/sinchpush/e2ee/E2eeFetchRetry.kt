package com.sinchpush.e2ee

import com.sinchpush.socket.DecryptResult
import com.sinchpush.socket.InstallationIdCipher

/** A hint whose fetch failed, waiting for the app to come to the foreground (CONTRACT E13, K10). */
internal data class E2eeFetchRetryEntry(
    /** The fetch token: a bearer capability for one stored ciphertext. Never logged; stored encrypted only. */
    val token: String,
    val messageId: String,
    val subscriberId: String,
    /** [SOURCE_FCM] or [SOURCE_RELAY]: where a successful retry delivers its result. */
    val source: String,
    val addedAtMs: Long,
    /**
     * The identity the hint arrived for ([E2eeKeyStore.identityKey]: the `user_hash` of the keys it was sealed to), or
     * `null` when there was none. A foreground retry under a different identity drops the entry (R7): the token belongs
     * to the previous user.
     */
    val identityKey: String? = null,
) {
    override fun toString(): String = "E2eeFetchRetryEntry(messageId=$messageId, source=$source)"

    companion object {
        const val SOURCE_FCM = "fcm"
        const val SOURCE_RELAY = "relay"
    }
}

/**
 * The fetch hints to retry when the app comes to the foreground (K10): at most [capacity] tokens, [maxAgeMs] old (the
 * fetch entry lives 72 h). No WorkManager. Ported from the native `E2eeFetchRetry`.
 *
 * The tokens are stored encrypted with the Keystore cipher ([cipher]), as one delimited list: a token is a bearer
 * capability and `noBackupFilesDir` is not secret. Reading decrypts, so [pending] and [add] must not run on a caller's
 * thread that cannot block (the FCM thread is fine; the socket thread and the main thread are not).
 *
 * **The cipher must have an alias of its own** (R8), never the key record's: a lost retry set costs a few tokens, and
 * a key minted here under the key record's alias could make that record undecryptable. For the same reason a missing
 * Keystore key is simply replaced by [cipher] on the next write.
 */
internal class E2eeFetchRetry(
    private val store: E2eeTextStore,
    private val cipher: InstallationIdCipher,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val capacity: Int = DEFAULT_CAPACITY,
    private val maxAgeMs: Long = MAX_AGE_MS,
) {
    /** Cheap, no decryption: whether anything is stored at all (the foreground check). */
    fun isEmpty(): Boolean = store.read(KEY).isNullOrEmpty()

    /** Adds [entry] (a hint of the same message id is replaced). `false` when it could not be stored. */
    @Synchronized
    fun add(entry: E2eeFetchRetryEntry): Boolean {
        if (!storable(entry)) return false
        val list = (readAll() ?: return false).filter { it.messageId != entry.messageId } + entry
        return write(list.takeLast(capacity))
    }

    /** The entries that are not too old. A list that cannot be read is empty (and dropped when it never can be). */
    @Synchronized
    fun pending(): List<E2eeFetchRetryEntry> {
        val all = readAll() ?: return emptyList()
        val cutoff = nowMs() - maxAgeMs
        val fresh = all.filter { it.addedAtMs >= cutoff }
        if (fresh.size != all.size) write(fresh)
        return fresh
    }

    @Synchronized
    fun remove(messageId: String) {
        val all = readAll() ?: return
        if (all.any { it.messageId == messageId }) write(all.filter { it.messageId != messageId })
    }

    /** `removeIdentity`: the tokens belong to the user who is gone. */
    @Synchronized
    fun clear() {
        store.write(KEY, null)
    }

    /** `null` when the stored list cannot be read right now (a transient Keystore failure: leave it alone). */
    private fun readAll(): List<E2eeFetchRetryEntry>? {
        val stored = store.read(KEY)
        if (stored.isNullOrEmpty()) return emptyList()
        return when (val decrypted = cipher.decrypt(stored)) {
            is DecryptResult.Ok -> decode(decrypted.plaintext)
            // Gone for good: the tokens are lost, and a stale blob would block every write.
            DecryptResult.Undecryptable, DecryptResult.KeyMissing -> emptyList()
            DecryptResult.Unavailable -> null
        }
    }

    private fun write(list: List<E2eeFetchRetryEntry>): Boolean {
        if (list.isEmpty()) return store.write(KEY, null)
        val encrypted = cipher.encrypt(encode(list)) ?: return false
        return store.write(KEY, encrypted)
    }

    /** The two separators never appear in an id, a token or an identity key; an entry that holds one is not stored. */
    private fun storable(entry: E2eeFetchRetryEntry): Boolean =
        listOfNotNull(entry.token, entry.messageId, entry.subscriberId, entry.source, entry.identityKey)
            .none { RECORD_SEP in it || FIELD_SEP in it } && entry.token.isNotEmpty() && entry.messageId.isNotEmpty()

    private fun encode(list: List<E2eeFetchRetryEntry>): String = list.joinToString(RECORD_SEP) { e ->
        listOf(e.token, e.messageId, e.subscriberId, e.source, e.addedAtMs.toString(), e.identityKey.orEmpty())
            .joinToString(FIELD_SEP)
    }

    private fun decode(text: String): List<E2eeFetchRetryEntry> = text.split(RECORD_SEP).mapNotNull { record ->
        val f = record.split(FIELD_SEP)
        if (f.size != 6 || f[0].isEmpty() || f[1].isEmpty()) return@mapNotNull null
        E2eeFetchRetryEntry(
            token = f[0],
            messageId = f[1],
            subscriberId = f[2],
            source = f[3],
            addedAtMs = f[4].toLongOrNull() ?: return@mapNotNull null,
            identityKey = f[5].ifEmpty { null },
        )
    }

    companion object {
        const val DEFAULT_CAPACITY = 10
        const val MAX_AGE_MS = 72L * 3600 * 1000
        private const val KEY = "e2ee-retry"
        private const val RECORD_SEP = "\u001E"
        private const val FIELD_SEP = "\u001F"
    }
}
