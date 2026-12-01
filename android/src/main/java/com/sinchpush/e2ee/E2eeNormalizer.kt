package com.sinchpush.e2ee

/** The visible data keys of CONTRACT E11 the normaliser reads, and the ones it must never let through. */
internal object E2eeKeys {
    const val ENC = "sinch.push.enc"
    const val FETCH = "sinch.push.fetch"
    const val KID = "sinch.push.kid"
    const val SID = "sinch.push.sid"
    const val E2EE = "sinch.push.e2ee"

    /** Informational, set by the iOS NSE; never consulted, and a wire-supplied one is removed (S7). */
    const val DEC = "sinch.push.dec"
    const val MESSAGE_ID = "sinch.push.message_id"
    const val SUBSCRIBER_ID = "sinch.push.subscriber_id"
    const val OWNER = "owner"
    const val APS = "aps"

    /** Removed from every map that leaves native code (S8). */
    val STRIPPED = setOf(ENC, FETCH, KID, DEC)

    /** [data] without the keys of [STRIPPED]. */
    fun strip(data: Map<String, String>): Map<String, String> = data.filterKeys { it !in STRIPPED }

    /**
     * Never taken from `SealedContent.metadata`: reserved key names, the ids that must come from the
     * visible push, and the visible text fields (H8: sealed metadata never overrides the visible
     * `title`, `body` or `imageUrl`; the sealed ones travel as `SealedContent.title` etc.). `aps` is the iOS payload
     * root (H17, native parity): the normalised map is shared with the relay and reporting paths, so sealed metadata
     * may not set it on any platform.
     *
     * `sinch.push.dec` is reserved here too, but unlike native Android the normaliser neither sets nor keeps it:
     * RN strips it from every map that reaches JS (D11, `docs/e2ee-native-contract.md`), and the example app's
     * `e2eeLab` reports a `dec` in JS data as a leak. That is the one deliberate difference from native `normalise`.
     */
    val NOT_FROM_CONTENT = setOf(
        ENC, FETCH, KID, SID, E2EE, DEC, MESSAGE_ID, SUBSCRIBER_ID, OWNER, "title", "body", "imageUrl", APS,
    )

    /** The `sinch.push.env.` prefix is reserved for the SDK's own envelope keys (S3). */
    const val RESERVED_PREFIX = "sinch.push.env."

    /** The keys sealed metadata exists to carry; only these may replace a value the visible push already has. */
    fun isContentKey(key: String): Boolean =
        key == "protobufPayload" || key == "protobufType" || key == "uuid" ||
            key == "sinch.push.kind" || key.startsWith("sinch.push.otp.")

    /**
     * Whether a sealed metadata entry may be merged into [visible] (native `normalise`): never a reserved key, and a
     * key the visible map also holds wins only when it is a content key.
     */
    fun mergeable(key: String, visible: Map<String, String>): Boolean =
        key !in NOT_FROM_CONTENT && !key.startsWith(RESERVED_PREFIX) && (key !in visible || isContentKey(key))
}

/** What a hint needs to fetch its envelope later (E13): a bearer secret, never logged, never emitted. */
internal class E2eeFetchTicket(val token: String, val sid: String) {
    override fun toString(): String = "E2eeFetchTicket(sid=$sid)"
}

/** The result of [E2eeNormalizer.normalize]; every `data` map is free of `enc`, `fetch`, `kid` and `dec`. */
internal sealed interface E2eeNormalized {
    /** No `sinch.push.enc` and no `sinch.push.fetch`: the input, untouched (E23: an old server's push). */
    data class Plain(val data: Map<String, String>) : E2eeNormalized

    /**
     * The envelope opened. [data] is the visible map with `SealedContent.metadata` merged in (content
     * keys win over a visible key of the same name, any other metadata key only fills a gap; `owner`,
     * `sinch.push.message_id`, `sinch.push.subscriber_id`, `aps`, the `sinch.push.env.` prefix
     * and the visible `title`, `body` and `imageUrl` are never overridden). [title], [body] and [imageUrl] are `null` when the sealed value was empty: the fallback
     * text stays for that field (K34), an empty image means no image.
     *
     * [duplicate] is `true` when this `enc` was opened before (the relay copy and the provider copy
     * of one envelope): the caller suppresses only the presentation, the message still goes on (F8).
     */
    class Opened(
        val data: Map<String, String>,
        val title: String?,
        val body: String?,
        val imageUrl: String?,
        val sid: String,
        val kid: String,
        val duplicate: Boolean,
    ) : E2eeNormalized

    /** A hint: the visible map and the ticket to fetch the envelope with. */
    class Fetch(val data: Map<String, String>, val ticket: E2eeFetchTicket) : E2eeNormalized

    /** The envelope did not open; the visible map (stripped) keeps the fallback text. One report per message. */
    class Failed(val data: Map<String, String>, val code: E2eeCode, val transient: Boolean) : E2eeNormalized
}

/**
 * `normalize(data) -> data'` (CONTRACT E7, part 4 section 2.4): one idempotent function that decides
 * on the **presence of `sinch.push.enc` or `sinch.push.fetch` only (S7)**; `sinch.push.dec` is never
 * consulted. With `enc` it opens the envelope; with `fetch` only it returns a ticket; otherwise the
 * input is returned untouched. `enc`, `fetch`, `kid` (and a wire `dec`) are stripped from every result.
 *
 * Reporting (DELIVERED first, `FAILED e2ee:<code>` after), the fetch itself and the OTP branch are the
 * callers' (R2, R4): this function opens and decides, and records the `enc` in [seen] only after a
 * successful open (F8).
 */
internal class E2eeNormalizer(
    private val opener: E2eeOpener,
    private val seen: E2eeSeenSet,
) {
    fun normalize(data: Map<String, String>, epoch: Long = IdentityEpoch.current()): E2eeNormalized {
        val enc = data[E2eeKeys.ENC]
        val fetch = data[E2eeKeys.FETCH]
        // A wire `kid` and `dec` are removed on every path (N3); with neither `enc` nor `fetch` nothing else changes.
        val visible = data.filterKeys { it !in E2eeKeys.STRIPPED }
        if (enc == null && fetch == null) return E2eeNormalized.Plain(visible)

        if (enc != null) return openInto(visible, epoch) { opener.open(enc) }
        // H6: no usable key means nothing fetched could be opened, so say `no_key` before fetching anything
        // (transient when the store cannot be read right now).
        try {
            opener.requireKey()
        } catch (e: E2eeException) {
            return E2eeNormalized.Failed(visible, e.code, e.transient)
        }
        // A hint with an empty token cannot be fetched: the one failure it can have.
        if (fetch!!.isEmpty()) return E2eeNormalized.Failed(visible, E2eeCode.FETCH_FAILED, transient = false)
        return E2eeNormalized.Fetch(visible, E2eeFetchTicket(fetch, data[E2eeKeys.SID].orEmpty()))
    }

    /**
     * The result of a fetch (E13): [envelope] is the binary envelope the server answered, opened by
     * the same opener as an inline one (E17, `stale` included) and merged into [visible], the map of
     * the hint (already stripped). Same [E2eeNormalized.Opened] / [E2eeNormalized.Failed] as [normalize]; the
     * `enc` is recorded only after a successful open (F8), so a second copy of the same hint that
     * fetched the same envelope reads `duplicate`.
     */
    fun normalizeFetched(
        visible: Map<String, String>,
        envelope: ByteArray,
        epoch: Long = IdentityEpoch.current(),
    ): E2eeNormalized = openInto(E2eeKeys.strip(visible), epoch) { opener.open(envelope) }

    /**
     * R3-7: the stored sealed copies opened again, for the relay store's read. The keys are read **once** for the whole
     * list; no staleness check, nothing recorded in [seen], no fetch, nothing reported. One entry per input: the opened
     * copy (`duplicate` is always `false`), or `null` for a map that is not sealed, holds no inline `enc` (a hint that
     * was never fetched has nothing to open) or does not open: the caller then shows the stripped fallback.
     */
    fun reopenAll(visible: List<Map<String, String>>): List<E2eeNormalized.Opened?> {
        if (visible.none { it.containsKey(E2eeKeys.ENC) }) return visible.map { null }
        // The snapshot's key copies are zeroed when the list is done (A4).
        return opener.withSnapshot { reader ->
            visible.map { map ->
                val enc = map[E2eeKeys.ENC] ?: return@map null
                try {
                    merged(map.filterKeys { it !in E2eeKeys.STRIPPED }, reader.open(enc, checkStaleness = false), duplicate = false)
                } catch (e: E2eeException) {
                    null
                }
            }
        }
    }

    private fun openInto(visible: Map<String, String>, epoch: Long, open: () -> E2eeOpened): E2eeNormalized = try {
        val opened = open()
        var duplicate = false
        if (IdentityEpoch.commit(epoch) { duplicate = !seen.insert(opened.enc) }) {
            merged(visible, opened, duplicate)
        } else {
            E2eeNormalized.Failed(visible, E2eeCode.NO_KEY, transient = true)
        }
    } catch (e: E2eeException) {
        E2eeNormalized.Failed(visible, e.code, e.transient)
    }

    private fun merged(visible: Map<String, String>, opened: E2eeOpened, duplicate: Boolean): E2eeNormalized.Opened {
        val merged = LinkedHashMap(visible)
        for ((key, value) in opened.content.metadata) {
            if (!E2eeKeys.mergeable(key, visible)) continue
            merged[key] = value
        }
        if (com.sinchpush.OtpHint.isOtp(visible)) merged[com.sinchpush.OtpHint.KIND_KEY] = com.sinchpush.OtpHint.KIND_OTP
        return E2eeNormalized.Opened(
            data = merged,
            title = opened.content.title.ifEmpty { null },
            body = opened.content.body.ifEmpty { null },
            imageUrl = opened.content.imageUrl.ifEmpty { null },
            sid = opened.sid,
            kid = opened.kid,
            duplicate = duplicate,
        )
    }
}
