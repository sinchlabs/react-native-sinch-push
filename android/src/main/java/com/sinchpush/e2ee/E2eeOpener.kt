package com.sinchpush.e2ee

/** One key record (CONTRACT E14, F5). The private key never leaves the native layer. */
internal data class E2eeKeyRecord(
    /** base64url(SHA-256(public_key)[0:8]), 11 chars. */
    val kid: String,
    /** The 32-byte X25519 private key. */
    val sk: ByteArray,
    val state: E2eeKeyState,
    val createdAtSeconds: Long,
    /** Set when a Subscribe carrying this kid succeeded; `null` while pending. */
    val registeredAtSeconds: Long?,
    val appId: String,
    val installationId: String,
    /** Lowercase hex `SHA-256(app_id || 0x00 || user_id)`. */
    val userHash: String,
) {
    // Records are values for the store's logic; the key array is compared by content.
    override fun equals(other: Any?): Boolean = other is E2eeKeyRecord && kid == other.kid &&
        sk.contentEquals(other.sk) && state == other.state && createdAtSeconds == other.createdAtSeconds &&
        registeredAtSeconds == other.registeredAtSeconds && appId == other.appId &&
        installationId == other.installationId && userHash == other.userHash

    override fun hashCode(): Int = kid.hashCode()

    /** Never prints the key: a record that reaches a log shows only its public facts. */
    override fun toString(): String = "E2eeKeyRecord(kid=$kid, state=${state.wire})"
}

internal enum class E2eeKeyState(val wire: String) {
    PENDING("pending"),
    CURRENT("current"),
    PREVIOUS("previous");

    companion object {
        fun fromWire(value: String): E2eeKeyState? = values().firstOrNull { it.wire == value }
    }
}

/** What the opener may use: every key the device holds, or "cannot be read right now". */
internal sealed interface E2eeHeldKeys {
    data class Keys(val records: List<E2eeKeyRecord>) : E2eeHeldKeys

    /** Before first unlock, a busy Keystore: the fallback stays, nothing is learned about the server. */
    data object Unavailable : E2eeHeldKeys
}

/** A successfully opened envelope. [enc] is what the dedupe set keys on (E16). */
internal class E2eeOpened(
    val content: E2eeSealedContent,
    val enc: ByteArray,
    val sid: String,
    val kid: String,
)

/**
 * The opener of CONTRACT E17: one function, one code per step, stops at the first failure.
 *
 * | step | check | code |
 * |---|---|---|
 * | 1 text | base64url alphabet, not empty, length not 1 mod 4, at least 2 bytes | `bad_envelope` |
 * | 2 ver, 3 suite | known | `unsupported_version` |
 * | 4 length / sid | long enough, sid 1..64 of `[A-Za-z0-9_.~-]` | `bad_envelope` |
 * | 5 kid | one of any held key (pending, current, previous) | `unknown_kid`, `no_key` when none |
 * | 6 AEAD | HPKE open over `info` | `decrypt_failed` |
 * | 7 proto | strict `SealedContent` | `malformed_content` |
 * | 8 staleness | `now - sealed_at > 259 800 s` | `stale` |
 *
 * `info` is built from the matching record's own `app_id` / `installation_id` and the header bytes
 * of the envelope. The dedupe set is the caller's concern ([E2eeNormalizer]): an entry is written
 * only after this function returned, never for a failure (F8).
 */
internal class E2eeOpener(
    private val keys: () -> E2eeHeldKeys,
    /** Unix seconds; the vectors fix this clock. */
    private val nowSeconds: () -> Long,
    /**
     * The installation id of this install when it is known (E15, N4): a held key of another
     * installation is never used. `null` (the default) filters nothing.
     */
    private val installationId: () -> String? = { null },
    /**
     * `true` when [keys] hands out **fresh copies** of the private keys on every call ([E2eeKeyStore.heldKeys] does):
     * the opener zeroes them as soon as it is done. A source that shares one list (a test) leaves this `false`.
     */
    private val ownsKeys: Boolean = false,
) {
    /**
     * Runs [block] over the keys step 5 may use, or throws the reason there are none: `no_key` transient when the store
     * cannot be read right now, `no_key` when it holds nothing for this installation. The key copies are zeroed in a
     * `finally` when this opener [ownsKeys].
     */
    private fun <T> withUsableKeys(block: (List<E2eeKeyRecord>) -> T): T {
        val result = keys()
        try {
            val held = when (result) {
                is E2eeHeldKeys.Unavailable -> throw E2eeException(E2eeCode.NO_KEY, transient = true)
                is E2eeHeldKeys.Keys -> result.records
            }
            val installation = installationId()
            val usable = if (installation == null) held else held.filter { it.installationId == installation }
            if (usable.isEmpty()) throw E2eeException(E2eeCode.NO_KEY)
            return block(usable)
        } finally {
            if (ownsKeys) zero(result)
        }
    }

    /**
     * H6: a fetch hint is only worth following when a key could open what comes back. Throws `no_key`
     * (transient when the store is unavailable) before anything is fetched.
     */
    fun requireKey() {
        withUsableKeys { }
    }

    /**
     * @param checkStaleness `false` re-opens an envelope the SDK already accepted (R3-7: a re-open
     *   skips the staleness check and never reports).
     * @throws E2eeException with one of the E17 codes.
     */
    fun open(text: String, checkStaleness: Boolean = true): E2eeOpened =
        open(E2eeEnvelope.parse(text), checkStaleness) // steps 1-4

    /**
     * The same opener for an envelope that arrived as bytes (a fetched one). More than
     * [E2eeEnvelope.MAX_BINARY_LENGTH] bytes is `bad_envelope`, decided before anything is parsed (H6).
     */
    fun open(envelopeBytes: ByteArray, checkStaleness: Boolean = true): E2eeOpened =
        open(E2eeEnvelope.parse(envelopeBytes), checkStaleness)

    private fun open(envelope: E2eeEnvelope, checkStaleness: Boolean): E2eeOpened {
        val kidText = envelope.kidText
        // Steps 5 and 6: the key copies live only for the AEAD open.
        val plaintext = withUsableKeys { held ->
            val record = held.firstOrNull { it.kid == kidText } ?: throw E2eeException(E2eeCode.UNKNOWN_KID)
            val info = E2eeInfo.build(record.appId, record.installationId, envelope.header)
            E2eeHpke.open(record.sk, envelope.enc, envelope.ciphertext, info)
        }

        val content = E2eeSealedContentReader.read(plaintext) // step 7

        if (checkStaleness && content.sealedAtUnixSeconds < nowSeconds() - MAX_ENVELOPE_AGE_SECONDS) { // step 8
            throw E2eeException(E2eeCode.STALE)
        }
        return E2eeOpened(content, envelope.enc, envelope.sid, kidText)
    }

    /**
     * Runs [block] with an opener over the keys as they are **now**, read once: for a list of stored copies (R5), so the
     * Keystore is asked one time and not once per message. The key copies are zeroed in a `finally` when this opener
     * [ownsKeys]; the snapshot opener must not be used after [block] returns.
     */
    fun <T> withSnapshot(block: (E2eeOpener) -> T): T {
        val held = keys()
        try {
            return block(E2eeOpener({ held }, nowSeconds, installationId))
        } finally {
            if (ownsKeys) zero(held)
        }
    }

    private fun zero(held: E2eeHeldKeys) {
        if (held is E2eeHeldKeys.Keys) held.records.forEach { java.util.Arrays.fill(it.sk, 0.toByte()) }
    }

    companion object {
        /** 72 h + 10 min of skew (E8, M1); hard-coded, not a server value. */
        const val MAX_ENVELOPE_AGE_SECONDS = 259_800L
    }
}
