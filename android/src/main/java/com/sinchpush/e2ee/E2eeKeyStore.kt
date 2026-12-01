package com.sinchpush.e2ee

import com.sinchpush.socket.DecryptResult
import com.sinchpush.socket.InstallationIdCipher
import java.io.File
import java.security.MessageDigest

/** What reading the persisted key records found. */
internal sealed interface E2eeStorageRead {
    data class Records(val records: List<E2eeKeyRecord>) : E2eeStorageRead

    /** Nothing was ever stored (or it was deleted). */
    data object Empty : E2eeStorageRead

    /** The record is there but can never be read again (corrupt, Keystore key gone). Regenerate. */
    data object Unreadable : E2eeStorageRead

    /** Not readable right now (locked or busy Keystore). Change nothing. */
    data object Unavailable : E2eeStorageRead
}

internal interface E2eeRecordStorage {
    fun read(): E2eeStorageRead

    /** `false` when the records could not be stored (no Keystore key below API 23, a failed write). */
    fun write(records: List<E2eeKeyRecord>): Boolean

    fun delete()

    fun retryPendingDeletion() = Unit
}

/** The two withdraw markers of F9, kept outside the key record so wiping keys never loses them. */
internal data class E2eeMarkers(
    /** Set when a Subscribe carrying a key first succeeded. */
    val registeredOnce: Boolean = false,
    /** Set when `registeredOnce` and the device lost the capability to decrypt in the background. */
    val withdrawPending: Boolean = false,
)

internal interface E2eeMarkerStorage {
    fun read(): E2eeMarkers

    fun write(markers: E2eeMarkers)
}

/** What `getE2eeKey` hands the bridge. The private key is never part of it. */
internal sealed interface E2eeKeyOffer {
    class Key(val publicKey: ByteArray, val keyId: String, val createdAtSeconds: Long) : E2eeKeyOffer

    /** Send `encryption_key` present with an empty `public_key`, then call [E2eeKeyStore.confirmWithdraw]. */
    data object Withdraw : E2eeKeyOffer

    /** This installation registers no key (K8, M9), or the store cannot be used right now. */
    data object None : E2eeKeyOffer
}

/**
 * The key lifecycle of CONTRACT E14, E15 and F5, F9 for one installation. Pure logic over an
 * injected store, clock and key generator, so the whole of it runs in JVM tests; the bridge
 * (`bindE2eeIdentity`, `getE2eeKey`, `confirmE2eeKey`, `confirmE2eeWithdraw`, `clearE2eeKeys`) is a
 * thin call into it (slice R4).
 *
 * - One key per record `{kid, sk, state, created_at, registered_at, app_id, installation_id, user_hash}`.
 *   At most one `current`, one `previous` and one `pending`: **unregistered keys never stack**.
 * - A new key is `pending` until a Subscribe carrying its kid succeeded ([confirmKey]); age and grace
 *   count from that success (`registered_at`), never from generation. Rotation at 30 days, the old key
 *   stays 14 days after its successor's `registered_at`. **The last acknowledged key is never deleted.**
 * - A record for another `app_id`, `installation_id` (K7) or user is discarded.
 * - Withdraw (F9) is driven by the two markers; keys are wiped only by [confirmWithdraw]; an unreadable
 *   store while the capability holds is a regenerate, never a withdraw; logout ([clear]) never
 *   withdraws.
 */
internal class E2eeKeyStore(
    private val storage: E2eeRecordStorage,
    private val markers: E2eeMarkerStorage,
    private val nowSeconds: () -> Long,
    /** The installation id of this install; `null` when it cannot be read (no key then). */
    private val installationId: () -> String?,
    /** K8: the device can decrypt in the background and the platform has stock HPKE. */
    private val capable: () -> Boolean,
    private val generatePrivateKey: () -> ByteArray = E2eeHpke::generatePrivateKey,
    /** Clears what is sealed for the previous user (the `enc` set, the failure ledger, the retry set). */
    private val onWipe: () -> Unit = {},
    /**
     * The kids of the stored sealed entries (R3-7, ported from native `neededKids`): a `previous` key one of them is
     * still sealed to is never deleted, grace or not, or the relay store could not open it again.
     */
    private val neededKids: () -> Set<String> = { emptySet() },
    /** A monotonic clock in milliseconds, for the record cache only. */
    private val monotonicMs: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    private var boundAppId: String? = null
    private var boundUserHash: String? = null

    /**
     * The decoded key records, kept for [CACHE_TTL_MS] (ported from the native `E2eeKeyManager`): the relay's inline
     * open runs once per sealed frame on the socket thread, and each read of the key file is an AES-GCM unwrap under the
     * Keystore. It holds what the key file holds and nothing more, and it is dropped on **every** write, delete and
     * wipe, so a key a message needs is never listed by the cache after this class dropped it.
     */
    private var cache: List<E2eeKeyRecord>? = null
    private var cachedAtMs = 0L

    /**
     * An unreadable or unavailable store, kept for [NEGATIVE_CACHE_TTL_MS]: a failing Keystore is not asked again for
     * every inline frame. Dropped with [cache].
     */
    private var failed: E2eeStorageRead? = null
    private var failedAtMs = 0L

    private fun invalidate() {
        // The records handed out are copies, so the cached private keys can be zeroed here (logout, user switch).
        cache?.forEach { java.util.Arrays.fill(it.sk, 0) }
        cache = null
        failed = null
    }

    /** Every write goes through here, so the cache cannot outlive a change. */
    private fun persist(records: List<E2eeKeyRecord>): Boolean {
        invalidate()
        return storage.write(records)
    }

    private fun erase() {
        invalidate()
        storage.delete()
    }

    fun retryRetiredKeyDeletion() = storage.retryPendingDeletion()

    /** A read that skips the cache: the lifecycle operations decide on what the store holds now. */
    private fun readFresh(): E2eeStorageRead {
        invalidate()
        return storage.read()
    }

    /** The read of [heldKeys] and [identityKey]: at most one Keystore read per TTL (30 s, 5 s after a failure). */
    private fun readCached(): E2eeStorageRead {
        val now = monotonicMs()
        cache?.let { if (now - cachedAtMs in 0 until CACHE_TTL_MS) return E2eeStorageRead.Records(it) }
        cache = null
        failed?.let { if (now - failedAtMs in 0 until NEGATIVE_CACHE_TTL_MS) return it }
        failed = null
        val read = storage.read()
        when (read) {
            is E2eeStorageRead.Records -> {
                cache = read.records
                cachedAtMs = now
            }
            // Nothing stored yet: cheap, nothing to protect.
            is E2eeStorageRead.Empty -> Unit
            is E2eeStorageRead.Unreadable, is E2eeStorageRead.Unavailable -> {
                failed = read
                failedAtMs = now
            }
        }
        return read
    }

    /**
     * `bindE2eeIdentity`: remembers the identity and wipes every key (and the markers) when the
     * stored `user_hash` is another user's (M7). Returns `true` when it wiped.
     */
    fun bindIdentity(appId: String, userId: String): Boolean = synchronized(IdentityEpoch.lock) {
        bindLocked(appId, userId)
    }

    @Synchronized
    private fun bindLocked(appId: String, userId: String): Boolean {
        val hash = userHash(appId, userId)
        val read = readFresh()
        val mismatch = (boundUserHash != null && boundUserHash != hash) ||
            (read is E2eeStorageRead.Records && read.records.any { it.userHash != hash })
        if (mismatch) wipe()
        // While unreadable, heldKeys will also check the bound hash once the store becomes readable.
        boundAppId = appId
        boundUserHash = hash
        return mismatch
    }

    /**
     * Every key the opener may try: pending, current, previous (E17 step 5). Each call hands out **fresh copies** of the
     * private keys, which the caller zeroes after use ([E2eeOpener] does); the cache keeps its own.
     */
    @Synchronized
    fun heldKeys(): E2eeHeldKeys = when (val read = readCached()) {
        is E2eeStorageRead.Records -> E2eeHeldKeys.Keys(
            purged(read.records).filter { boundUserHash == null || it.userHash == boundUserHash }
                .map { it.copy(sk = it.sk.copyOf()) },
        )
        is E2eeStorageRead.Empty, is E2eeStorageRead.Unreadable -> E2eeHeldKeys.Keys(emptyList())
        is E2eeStorageRead.Unavailable -> E2eeHeldKeys.Unavailable
    }

    /**
     * The identity the keys on this device belong to: the `user_hash` of the stored records (they share one, any other
     * is wiped by [bindIdentity]), or `null` when none is stored or the store cannot be read. Persisted with the keys,
     * so a cold FCM process knows it without the bridge having bound anything. A hint is only fetched when a key is
     * held (H6), so the retry set's entries always have one.
     */
    @Synchronized
    fun identityKey(): String? =
        (readCached() as? E2eeStorageRead.Records)?.let { purged(it.records) }
            ?.firstOrNull { boundUserHash == null || it.userHash == boundUserHash }?.userHash

    /**
     * `getE2eeKey`: the pending key if there is one, else the current key unless it is 30 days past
     * its `registered_at` (then a new pending key), else a first pending key.
     */
    @Synchronized
    fun getKey(appId: String): E2eeKeyOffer {
        if (!capable()) {
            val state = markers.read()
            if (!state.registeredOnce) return E2eeKeyOffer.None
            if (!state.withdrawPending) markers.write(state.copy(withdrawPending = true))
            return E2eeKeyOffer.Withdraw
        }
        // The capability is back: a withdraw nobody sent is moot, the next Subscribe carries a key.
        val state = markers.read()
        if (state.withdrawPending) markers.write(state.copy(withdrawPending = false))

        val installation = installationId() ?: return E2eeKeyOffer.None
        val hash = boundUserHash
        if (boundAppId != appId || hash == null) return E2eeKeyOffer.None

        val stored = when (val read = readFresh()) {
            is E2eeStorageRead.Unavailable -> return E2eeKeyOffer.None
            is E2eeStorageRead.Records -> read.records
            // Nothing there, or unreadable while K8 holds: regenerate (F9), never withdraw.
            is E2eeStorageRead.Empty, is E2eeStorageRead.Unreadable -> emptyList()
        }
        val now = nowSeconds()
        var records = purged(stored).filter { it.appId == appId && it.installationId == installation && it.userHash == hash }

        // At most one pending (native `prepare`): the newest is offered, a second one (a damaged file) is dropped.
        val pending = records.filter { it.state == E2eeKeyState.PENDING }.maxByOrNull { it.createdAtSeconds }
        records = records.filter { it.state != E2eeKeyState.PENDING || it === pending }
        val current = records.firstOrNull { it.state == E2eeKeyState.CURRENT }
        val offered = when {
            pending != null -> pending
            current != null && !isDueForRotation(current, now) -> current
            else -> {
                val created = newPending(appId, installation, hash, now)
                records = records + created
                created
            }
        }
        if (records != stored) {
            if (!persist(records)) return E2eeKeyOffer.None
        }
        return E2eeKeyOffer.Key(E2eeHpke.publicKey(offered.sk), offered.kid, offered.createdAtSeconds)
    }

    /**
     * `confirmE2eeKey`: the Subscribe carrying [kid] succeeded. `pending` becomes `current` with
     * `registered_at = now`, the old `current` becomes `previous`, an older `previous` is deleted.
     */
    @Synchronized
    fun confirmKey(kid: String): Boolean {
        val read = readFresh() as? E2eeStorageRead.Records ?: return false
        val now = nowSeconds()
        val records = purged(read.records)
        val target = records.firstOrNull { it.kid == kid && it.state == E2eeKeyState.PENDING } ?: return false
        val needed = neededKids()
        val promoted = records.mapNotNull { record ->
            when {
                record.kid == target.kid -> record.copy(state = E2eeKeyState.CURRENT, registeredAtSeconds = now)
                record.state == E2eeKeyState.CURRENT -> record.copy(state = E2eeKeyState.PREVIOUS)
                // The older previous goes, unless a stored entry is still sealed to it (R3-7).
                record.state == E2eeKeyState.PREVIOUS -> if (record.kid in needed) record else null
                else -> record
            }
        }
        if (!persist(promoted)) return false
        markers.write(markers.read().copy(registeredOnce = true))
        return true
    }

    /** `confirmE2eeWithdraw`: the withdraw Subscribe succeeded: wipe keys, seen set, ledger, markers. */
    fun confirmWithdraw() = synchronized(IdentityEpoch.lock) {
        synchronized(this) { wipe() }
    }

    /** `clearE2eeKeys` (logout): wipe everything. **Never** arms or sends a withdraw (F9). */
    fun clear() = synchronized(IdentityEpoch.lock) {
        synchronized(this) {
            boundAppId = null
            boundUserHash = null
            wipe()
        }
    }

    @Synchronized
    fun markers(): E2eeMarkers = markers.read()

    private fun wipe() {
        IdentityEpoch.advance()
        try {
            erase()
        } finally {
            markers.write(E2eeMarkers())
            onWipe()
        }
    }

    private fun newPending(appId: String, installation: String, hash: String, now: Long): E2eeKeyRecord {
        val sk = generatePrivateKey()
        return E2eeKeyRecord(
            kid = Base64Url.encode(E2eeHpke.kid(E2eeHpke.publicKey(sk))),
            sk = sk,
            state = E2eeKeyState.PENDING,
            createdAtSeconds = now,
            registeredAtSeconds = null,
            appId = appId,
            installationId = installation,
            userHash = hash,
        )
    }

    private fun isDueForRotation(current: E2eeKeyRecord, now: Long): Boolean {
        val registered = current.registeredAtSeconds ?: return false
        return now - registered >= ROTATE_AFTER_SECONDS
    }

    /**
     * Drops what the rules delete: a `previous` key 14 days after its successor's `registered_at`, unless a stored
     * entry is still sealed to it (R3-7). A `previous` with no `current` is the last acknowledged key and stays.
     * (Unregistered keys never stack because [getKey] returns the existing pending key instead of making another.)
     */
    private fun purged(records: List<E2eeKeyRecord>): List<E2eeKeyRecord> {
        val now = nowSeconds()
        val current = records.firstOrNull { it.state == E2eeKeyState.CURRENT }
        val successor = current?.registeredAtSeconds
        val expired = records.filter { record ->
            record.state == E2eeKeyState.PREVIOUS && successor != null && now - successor >= PREVIOUS_GRACE_SECONDS
        }
        if (expired.isEmpty()) return records
        val needed = neededKids()
        return records.filter { it !in expired || it.kid in needed }
    }

    companion object {
        const val ROTATE_AFTER_SECONDS = 30L * 24 * 3600
        const val PREVIOUS_GRACE_SECONDS = 14L * 24 * 3600

        /** How long [heldKeys] may reuse the decoded records. */
        const val CACHE_TTL_MS = 30_000L

        /** How long [heldKeys] reuses a failed read (unreadable or unavailable store) before asking the Keystore again. */
        const val NEGATIVE_CACHE_TTL_MS = 5_000L

        /** Lowercase hex `SHA-256(app_id || 0x00 || user_id)` (F5). */
        fun userHash(appId: String, userId: String): String {
            val digest = MessageDigest.getInstance("SHA-256")
            digest.update(appId.toByteArray(Charsets.UTF_8))
            digest.update(0)
            digest.update(userId.toByteArray(Charsets.UTF_8))
            return digest.digest().joinToString("") { "%02x".format(it) }
        }
    }
}

/** Text form of the key records, one line per key. Anything it cannot parse is `Unreadable`. */
internal object E2eeRecordCodec {
    private const val HEADER = "e2ee-keys-v1"

    fun encode(records: List<E2eeKeyRecord>): String = buildString {
        append(HEADER).append('\n')
        for (r in records) {
            append(
                listOf(
                    r.kid, r.sk.toHex(), r.state.wire, r.createdAtSeconds.toString(),
                    r.registeredAtSeconds?.toString() ?: "-",
                    Base64Url.encode(r.appId.toByteArray(Charsets.UTF_8)),
                    Base64Url.encode(r.installationId.toByteArray(Charsets.UTF_8)),
                    r.userHash,
                ).joinToString("|"),
            ).append('\n')
        }
    }

    fun decode(text: String): List<E2eeKeyRecord>? {
        val lines = text.split('\n').filter { it.isNotEmpty() }
        if (lines.firstOrNull() != HEADER) return null
        val records = ArrayList<E2eeKeyRecord>()
        for (line in lines.drop(1)) {
            val f = line.split('|')
            if (f.size != 8) return null
            val sk = f[1].fromHex()?.takeIf { it.size == 32 } ?: return null
            val state = E2eeKeyState.fromWire(f[2]) ?: return null
            val created = f[3].toLongOrNull() ?: return null
            val registered = if (f[4] == "-") null else f[4].toLongOrNull() ?: return null
            val app = Base64Url.decode(f[5])?.toString(Charsets.UTF_8) ?: return null
            val installation = Base64Url.decode(f[6])?.toString(Charsets.UTF_8) ?: return null
            records += E2eeKeyRecord(f[0], sk, state, created, registered, app, installation, f[7])
        }
        return records
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

    private fun String.fromHex(): ByteArray? {
        if (length % 2 != 0) return null
        val out = ByteArray(length / 2)
        for (i in out.indices) {
            val hi = Character.digit(this[2 * i], 16)
            val lo = Character.digit(this[2 * i + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = (hi shl 4 or lo).toByte()
        }
        return out
    }
}

/**
 * The records in one file under `noBackupFilesDir` (n3: excluded from backup and device transfer, so a
 * restored file never meets a Keystore key that did not come along), the text wrapped by the Keystore
 * AES-GCM cipher the installation id already uses ([InstallationIdCipher]). API 21-22 have no such
 * key: [write] fails and the install registers no key (K8).
 */
internal class KeystoreE2eeRecordStorage(
    private val file: File,
    private val cipher: InstallationIdCipher,
) : E2eeRecordStorage {
    /**
     * The last read found no Keystore key (ported from native `KeystoreE2eeKeyStore`, R2): a replacement must not be
     * encrypted under a key that contradicts that. A binder fault can report "key missing" for a key that exists, and
     * minting a new one would overwrite a registered record. Ends with a successful [write] or a readable [read].
     */
    @Volatile
    private var expectNoKey = false

    private val invalidation = File(file.parentFile, "${file.name}.retired")
    private var deletionPending = false

    @Synchronized
    override fun read(): E2eeStorageRead {
        if (!retryDeletion()) return E2eeStorageRead.Unavailable
        if (!file.isFile) return E2eeStorageRead.Empty
        val payload = try {
            file.readText(Charsets.UTF_8)
        } catch (e: java.io.IOException) {
            return E2eeStorageRead.Unavailable
        }
        return when (val result = cipher.decrypt(payload)) {
            is DecryptResult.Ok -> {
                // The Keystore key answered: an earlier "missing" was a fault, so the guard is off.
                expectNoKey = false
                E2eeRecordCodec.decode(result.plaintext)
                    ?.let { E2eeStorageRead.Records(it) } ?: E2eeStorageRead.Unreadable
            }
            is DecryptResult.Undecryptable -> E2eeStorageRead.Unreadable
            is DecryptResult.KeyMissing -> {
                expectNoKey = true
                E2eeStorageRead.Unreadable
            }
            is DecryptResult.Unavailable -> E2eeStorageRead.Unavailable
        }
    }

    @Synchronized
    override fun write(records: List<E2eeKeyRecord>): Boolean {
        if (!retryDeletion()) return false
        val payload = cipher.encrypt(E2eeRecordCodec.encode(records), expectNoKey) ?: return false
        return try {
            atomicWrite(file, payload.toByteArray(Charsets.UTF_8))
            expectNoKey = false
            true
        } catch (e: java.io.IOException) {
            false
        }
    }

    /** The `expectNoKey` guard is kept (native `clear`): it says what the Keystore reported, not what the file holds. */
    @Synchronized
    override fun delete() {
        deletionPending = true
        atomicWrite(invalidation, byteArrayOf(1))
        if (!retryDeletion()) throw java.io.IOException("Could not delete the retired E2EE keys")
    }

    @Synchronized
    override fun retryPendingDeletion() {
        retryDeletion()
    }

    private fun retryDeletion(): Boolean {
        if (!deletionPending && !invalidation.exists()) return true
        if (!file.delete() && file.exists()) return false
        if (!invalidation.delete() && invalidation.exists()) return false
        deletionPending = false
        return true
    }
}

/** The markers as two plain lines in their own file (no secret in them). */
internal class FileE2eeMarkerStorage(private val file: File) : E2eeMarkerStorage {
    override fun read(): E2eeMarkers = try {
        val lines = if (file.isFile) file.readLines() else emptyList()
        E2eeMarkers(
            registeredOnce = "e2ee_registered_once=1" in lines,
            withdrawPending = "e2ee_withdraw_pending=1" in lines,
        )
    } catch (e: java.io.IOException) {
        E2eeMarkers()
    }

    override fun write(markers: E2eeMarkers) {
        try {
            if (!markers.registeredOnce && !markers.withdrawPending) {
                file.delete()
                return
            }
            val lines = buildList {
                if (markers.registeredOnce) add("e2ee_registered_once=1")
                if (markers.withdrawPending) add("e2ee_withdraw_pending=1")
            }
            atomicWrite(file, lines.joinToString("\n").toByteArray(Charsets.UTF_8))
        } catch (e: java.io.IOException) {
            // Best effort: a lost marker only delays a withdraw to the next launch.
        }
    }
}
