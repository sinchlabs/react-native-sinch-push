package com.sinchpush.socket

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.WritableMap
import com.sinchpush.e2ee.Base64Url
import com.sinchpush.OtpHint
import com.sinchpush.e2ee.IdentityEpoch
import com.sinchpush.e2ee.E2eeKeys
import com.sinchpush.e2ee.E2eeNormalized
import com.sinchpush.e2ee.HintOutcome

/**
 * The JS-facing view of the socket: the messages that were delivered and the
 * current state.
 *
 * Deliberately *not* where dedupe lives. The seen set is durable state owned by
 * [SeenSet] over a [SocketStateStore], because it has to survive the process
 * death a foreground service is subject to (SB-28); this object is the
 * presentation buffer, and clearing it must not cost the client its memory of
 * what the relay already offered.
 */
internal object SinchPushSocketStore {

    data class SocketMessage(
        val id: String,
        val sinchMessageId: String,
        val ackToken: String,
        val title: String?,
        val body: String?,
        val imageUrl: String?,
        val metadata: Map<String, String>,
        val importance: Int,
        val trigger: String?,
        val enqueuedAt: Long,
        val receivedAt: Long,
        val background: Boolean,
        val shown: Boolean,
        /** E2EE (n6): the same message id again, now decrypted after a fetch hint showed the fallback. */
        val update: Boolean = false,
    ) {
        /** Whether [metadata] still carries a sealed envelope or a fetch token (`sinch.push.enc` / `fetch`). */
        val isSealed: Boolean get() = E2eeKeys.ENC in metadata || E2eeKeys.FETCH in metadata

        /** Without `enc`, `fetch`, `kid` and `dec` (S8): what a listener or the JS-readable list may see. */
        fun stripped(): SocketMessage = copy(metadata = OtpHint.withoutCode(E2eeKeys.strip(metadata)))

        /**
         * The copy that carries the opened content: the sealed `title`, `body` and `imageUrl` replace this message's
         * (an empty sealed field keeps the fallback text, K34) and the merged map becomes the metadata, without the
         * OTP code (K4). The visible metadata of this message stays under what the opener merged: a late result that
         * was opened from the ids alone (a foreground retry) must not lose it.
         */
        fun withOpened(opened: E2eeNormalized.Opened): SocketMessage {
            val merged = E2eeKeys.strip(metadata) + opened.data
            val data = OtpHint.withoutCode(merged)
            if (OtpHint.isOtp(merged) || OtpHint.isOtp(metadata)) {
                return copy(
                    imageUrl = null,
                    metadata = OtpHint.forNotification(E2eeKeys.strip(metadata) +
                        mapOf(OtpHint.KIND_KEY to OtpHint.KIND_OTP)) +
                        data.filterKeys { it == E2eeKeys.OWNER || it == E2eeKeys.SUBSCRIBER_ID },
                )
            }
            return copy(
                title = opened.title ?: title,
                body = opened.body ?: body,
                imageUrl = opened.imageUrl ?: imageUrl,
                metadata = data,
            )
        }

        // A data class prints every field: the metadata may hold the envelope or the fetch token (R3-10).
        override fun toString(): String =
            "SocketMessage(id=$id, sinchMessageId=$sinchMessageId, metadata=${OtpHint.withoutCode(E2eeKeys.strip(metadata))}, " +
                "importance=$importance, enqueuedAt=$enqueuedAt, receivedAt=$receivedAt, background=$background, shown=$shown, update=$update)"
    }

    data class SocketState(
        val status: String,
        val connectionId: String?,
        val pollIntervalMs: Int,
        val reconnectAttempts: Int,
        val lastError: String?,
    ) {
        fun toWritableMap(): WritableMap = Arguments.createMap().apply {
            putString("status", status)
            putString("transport", "native")
            if (connectionId != null) putString("connectionId", connectionId) else putNull("connectionId")
            putInt("pollIntervalMs", pollIntervalMs)
            putInt("reconnectAttempts", reconnectAttempts)
            if (lastError != null) putString("lastError", lastError) else putNull("lastError")
        }
    }

    @Volatile
    private var state: SocketState = SocketState(
        status = "idle",
        connectionId = null,
        pollIntervalMs = 0,
        reconnectAttempts = 0,
        lastError = null,
    )

    /**
     * Whether the host registered an in-app message handler (RN-012/RN-031).
     *
     * Lives here, not on the client: JS can publish it before the foreground
     * service has built a client, and a client that is replaced on reconnect
     * must not forget it. The `whenUnhandled` display rule reads it per message.
     */
    @Volatile
    var handlerRegistered: Boolean = false

    /** A stored message and the key id its envelope is sealed to (`null`: not sealed, or a hint not fetched yet). */
    private class Entry(val message: SocketMessage, val kid: String?)

    private val messages: MutableMap<String, Entry> = linkedMapOf()

    /**
     * Opens stored sealed copies again (R3-7), installed by the E2EE runtime; `null` strips only. It takes the whole list,
     * so the keys are read once per [messages] call and not once per message (R5).
     */
    @Volatile
    private var reopen: ((List<Map<String, String>>) -> List<E2eeNormalized.Opened?>)? = null

    internal fun reopenWith(reader: ((List<Map<String, String>>) -> List<E2eeNormalized.Opened?>)?) {
        reopen = reader
    }

    /**
     * Records a delivered message. The client has already decided it is not a duplicate.
     *
     * A sealed message is stored **sealed** (S2: ciphertext only, never the plaintext); [messages] returns opened,
     * stripped copies. [kid] is the key id the envelope is sealed to, which keeps that key from being deleted while
     * the entry is stored (R3-7).
     */
    @Synchronized
    fun recordMessage(message: SocketMessage, kid: String? = null) {
        if (message.id.isEmpty()) return
        val metadata = OtpHint.withoutCode(message.metadata)
        // Inline wins over a fetch hint. Once we have the envelope, keep only the envelope for reopening.
        val storedMetadata = if (E2eeKeys.ENC in metadata) metadata - E2eeKeys.FETCH else metadata
        messages[message.id] = Entry(message.copy(metadata = storedMetadata), kid)
    }

    /**
     * Replaces the stored message [message].id in place (n6: the opened content of a fetched hint is an update of the
     * same message, not a second one). `false` when nothing is stored under that id.
     */
    @Synchronized
    fun replaceMessage(message: SocketMessage, kid: String?): Boolean {
        if (message.id !in messages) return false
        messages[message.id] = Entry(message.copy(metadata = OtpHint.withoutCode(message.metadata)), kid)
        return true
    }

    /**
     * A fetched hint's envelope arrived: the stored hint [received] is replaced in place by its sealed form, the hint
     * without its token and with the envelope as inline text, so a later read opens it like any inline message (n6).
     * Needs no client: a result that lands while the relay is stopped still has to leave the hint's fallback (R3).
     * `false` when [outcome] is not an opened envelope or nothing is stored under that id.
     */
    fun replaceWithFetched(received: SocketMessage, outcome: HintOutcome): Boolean {
        val opened = outcome.result as? E2eeNormalized.Opened ?: return false
        val envelope = outcome.envelope ?: return false
        val sealedForm = received.copy(
            metadata = received.metadata.filterKeys { it != E2eeKeys.FETCH } + (E2eeKeys.ENC to Base64Url.encode(envelope)),
        )
        return replaceMessage(sealedForm, opened.kid)
    }

    /** The message as it is stored (sealed form included), for the client's own bookkeeping and the tests. */
    @Synchronized
    internal fun storedMessage(id: String): SocketMessage? = messages[id]?.message

    /** The key ids the stored sealed entries need (R3-7). */
    @Synchronized
    fun sealedKids(): Set<String> = messages.values.mapNotNullTo(linkedSetOf()) { it.kid }

    /**
     * The delivered messages, **opened** and stripped of `enc`/`fetch`/`kid` (S8); one that does not open shows its
     * fallback.
     *
     * **Call it off the main thread** when a sealed message is stored: opening reads the key file (the Keystore) once
     * and runs one HPKE open per sealed message. A hint whose envelope was never fetched is not opened at all: it has
     * nothing to open, so it shows its stripped fallback without touching a key (R5).
     */
    fun messages(): List<SocketMessage> {
        val epoch = IdentityEpoch.current()
        val stored = synchronized(this) { messages.values.map { it.message } }
        val openable = stored.filter { it.isSealed && E2eeKeys.ENC in it.metadata }
        val opened = if (openable.isEmpty()) {
            emptyList()
        } else {
            reopen?.invoke(openable.map { it.metadata })?.takeIf { it.size == openable.size }.orEmpty()
        }
        var next = 0
        if (!IdentityEpoch.isCurrent(epoch)) return emptyList()
        return stored.mapNotNull { message ->
            when {
                !message.isSealed -> message
                E2eeKeys.ENC !in message.metadata -> message.stripped()
                else -> (opened.getOrNull(next++)?.let { message.withOpened(it) } ?: message.stripped())
                    .takeUnless { OtpHint.isOtp(it.metadata) }
            }
        }
    }

    /**
     * Empties the presentation buffer.
     *
     * Only the buffer: the client's dedupe memory is durable and deliberately
     * survives this, so restarting the socket does not turn every re-offered
     * message into a second `DELIVERED` (SB-27, SB-28).
     */
    @Synchronized
    fun clear() {
        messages.clear()
    }

    @Synchronized
    fun clearSealed() {
        messages.entries.removeAll { it.value.message.isSealed }
    }

    @Synchronized
    fun setState(patch: SocketState) {
        state = patch
    }

    @Synchronized
    fun state(): SocketState = state
}

internal fun SinchPushSocketStore.SocketMessage.toWritableMap(): WritableMap =
    Arguments.createMap().apply {
        putString("id", id)
        putString("sinchMessageId", sinchMessageId)
        putString("ackToken", ackToken)
        if (title != null) putString("title", title) else putNull("title")
        if (body != null) putString("body", body) else putNull("body")
        if (imageUrl != null) putString("imageUrl", imageUrl) else putNull("imageUrl")
        val metadataMap = Arguments.createMap()
        for ((k, v) in metadata) metadataMap.putString(k, v)
        putMap("metadata", metadataMap)
        putInt("importance", importance)
        if (trigger != null) putString("trigger", trigger) else putNull("trigger")
        putDouble("enqueuedAt", enqueuedAt.toDouble())
        putDouble("receivedAt", receivedAt.toDouble())
        putBoolean("background", background)
        putBoolean("shown", shown)
        if (update) putBoolean("update", true)
    }

internal fun toWritableArray(items: List<SinchPushSocketStore.SocketMessage>): WritableArray =
    Arguments.createArray().apply {
        for (m in items) pushMap(m.toWritableMap())
    }