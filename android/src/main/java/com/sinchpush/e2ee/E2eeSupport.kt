package com.sinchpush.e2ee

import java.util.concurrent.Executor

/**
 * One run of the opener over a hint (or an inline envelope), with what the callers need besides the verdict: the fetched
 * envelope bytes (the relay store keeps them, R3-2, n6) and the fetch outcome (a terminal failure ends the retry).
 * Ported from the native `HintOutcome`.
 */
internal class HintOutcome(
    /** [E2eeNormalized.Opened], [E2eeNormalized.Failed] or [E2eeNormalized.Plain]; never `Fetch`. */
    val result: E2eeNormalized,
    /** The binary envelope a fetch answered; `null` for an inline envelope or a fetch that failed. */
    val envelope: ByteArray? = null,
    /** How the fetch ended; `null` when nothing was fetched. */
    val fetch: E2eeFetchOutcome? = null,
)

/**
 * The process-wide E2EE collaborators, built once ([E2eeRuntime.get]) and shared by every Android entry point: one key
 * store, one `enc` set, one failure ledger, one retry set and one fetch executor. Ported from the native `E2eeRuntime`
 * (same members, same rules); what stays RN's is how it is built (the bridge, the Keystore wiring in [E2eeRuntime]) and
 * the sinks late results go to (JS `update` events, the socket store).
 *
 * The entry points keep their own order and side effects (report DELIVERED first, show, emit); this class holds the
 * rules they share.
 */
internal class E2eeSupport(
    val keyStore: E2eeKeyStore,
    private val normalizer: E2eeNormalizer,
    private val fetcher: E2eeFetcher,
    /** One type-700 report per message id (E17), persisted. */
    val ledger: E2eeFailureLedger,
    /** Hints whose fetch failed, retried when the app comes to the foreground (K10). */
    val retry: E2eeFetchRetry,
    private val resubscribe: E2eeResubscribeFlag,
    /** Runs blocking fetches (B1): never the `SinchPushSocket` thread. */
    val fetchExecutor: Executor = E2eeFetchExecutor(),
    /** P15: the device registers a key at all (K5, K8). The re-subscribe is armed only then. */
    private val capable: () -> Boolean = { true },
    private val log: (String) -> Unit = {},
) {
    /** The identity epoch a late result captures when it starts (S6). Never the socket epoch (R3-1). */
    val identityEpoch: Long get() = IdentityEpoch.current()

    /** Delivers a foreground retry's result for a hint that came over FCM: updates the notification and JS only (K10). */
    @Volatile
    var lateFcmSink: (entry: E2eeFetchRetryEntry, opened: E2eeNormalized.Opened) -> Unit = { _, _ -> }

    /** The same for a hint that came over the relay: replaces the stored message in place, then listener and notification. */
    @Volatile
    var lateRelaySink: (entry: E2eeFetchRetryEntry, outcome: HintOutcome, identityEpoch: Long) -> Unit = { _, _, _ -> }

    /** The decision of S7: only the presence of `enc` or `fetch` makes a push sealed. */
    fun isSealed(data: Map<String, String>): Boolean =
        data.containsKey(E2eeKeys.ENC) || data.containsKey(E2eeKeys.FETCH)

    /** The data of a push that is not sealed: the wire `kid` and `dec` removed (N3), nothing else. */
    fun strip(data: Map<String, String>): Map<String, String> = data.filterKeys { it !in E2eeKeys.STRIPPED }

    /** The identity a retry entry created now belongs to (R7). */
    fun identityKey(): String? = try {
        keyStore.identityKey()
    } catch (e: Exception) {
        null
    }

    /**
     * Opens the sealed push in [data]: an inline envelope on this thread, a hint by fetching its envelope with [policy]
     * (**blocking**: run it on the FCM thread or [fetchExecutor], never on the socket worker, B1). A hint with no key
     * answers `no_key` before anything is fetched (H6). Nothing is reported or armed here: the caller does that.
     */
    fun open(data: Map<String, String>, policy: E2eeFetchPolicy, epoch: Long = IdentityEpoch.current()): HintOutcome =
        when (val normalized = normalizer.normalize(data, epoch)) {
            is E2eeNormalized.Fetch -> fetchAndOpen(normalized.data, normalized.ticket, policy, epoch)
            else -> HintOutcome(normalized)
        }

    private fun fetchAndOpen(
        visible: Map<String, String>,
        ticket: E2eeFetchTicket,
        policy: E2eeFetchPolicy,
        epoch: Long,
    ): HintOutcome =
        when (val outcome = fetcher.fetch(ticket, policy)) {
            is E2eeFetchOutcome.Envelope ->
                HintOutcome(normalizer.normalizeFetched(visible, outcome.bytes, epoch), outcome.bytes, outcome)
            else -> {
                log("fetch failed for sid=${ticket.sid}: ${if (outcome is E2eeFetchOutcome.Transient) "retryable" else "final"}")
                HintOutcome(
                    E2eeNormalized.Failed(strip(visible), E2eeCode.FETCH_FAILED, transient = outcome is E2eeFetchOutcome.Transient),
                    null,
                    outcome,
                )
            }
        }

    /**
     * An open failed. `unknown_kid` / `no_key` arm the re-subscribe flag (the JS side re-sends the `Subscribe` with the
     * key the SDK holds), at most once per hour (E17), and **only while this device registers keys at all** (P15), and
     * not when the store was merely unreadable.
     */
    fun onOpenFailure(code: E2eeCode, transient: Boolean) {
        if (transient || (code != E2eeCode.UNKNOWN_KID && code != E2eeCode.NO_KEY)) return
        if (!capable()) return
        resubscribe.arm()
    }

    /** A hint whose fetch failed is tried again when the app comes to the foreground (K10). */
    fun addToRetry(entry: E2eeFetchRetryEntry): Boolean = retry.add(entry)

    /**
     * The stored sealed copies of the relay store, opened again (R3-7): no staleness, no `enc` set, no fetch, nothing
     * reported. The keys are read **once** for the whole list. Blocks on the Keystore at worst once: not for the main
     * thread. One entry per input, `null` for a copy that does not open.
     */
    fun reopen(visible: List<Map<String, String>>): List<E2eeNormalized.Opened?> =
        try {
            normalizer.reopenAll(visible)
        } catch (e: Exception) {
            visible.map { null }
        }

    /**
     * The app came to the foreground: retry the hints whose fetch failed (K10), on [fetchExecutor], one attempt each.
     * A success is delivered through the sinks; a late result is dropped when the identity changed meanwhile (R3-1:
     * only the identity epoch is checked, never the socket's).
     */
    fun onForeground() {
        keyStore.retryRetiredKeyDeletion()
        if (retry.isEmpty()) return
        val captured = IdentityEpoch.current()
        fetchExecutor.execute {
            // An unavailable key store leaves the retry set for the next foreground.
            val identityKey = identityKey() ?: return@execute
            var entries = emptyList<E2eeFetchRetryEntry>()
            if (!IdentityEpoch.commit(captured) { entries = retry.pending() }) return@execute
            for (entry in entries) {
                if (!IdentityEpoch.isCurrent(captured)) return@execute
                // A hint of another user: its token is not ours to use (R7). An entry of unknown identity cannot be
                // proven ours either.
                if (entry.identityKey != identityKey) {
                    if (!IdentityEpoch.commit(captured) { retry.remove(entry.messageId) }) return@execute
                    continue
                }
                val payload = mapOf(
                    E2eeKeys.FETCH to entry.token,
                    E2eeKeys.MESSAGE_ID to entry.messageId,
                    E2eeKeys.SUBSCRIBER_ID to entry.subscriberId,
                    E2eeKeys.OWNER to "sinch",
                )
                val outcome = open(payload, E2eeFetchPolicy.FCM, captured)
                val committed = IdentityEpoch.commit(captured) {
                    when (val result = outcome.result) {
                        is E2eeNormalized.Opened -> {
                            retry.remove(entry.messageId)
                            deliverLate(entry, outcome, result, captured)
                        }
                        is E2eeNormalized.Failed -> if (!result.transient) retry.remove(entry.messageId)
                        else -> retry.remove(entry.messageId)
                    }
                }
                if (!committed) return@execute
            }
        }
    }

    private fun deliverLate(entry: E2eeFetchRetryEntry, outcome: HintOutcome, opened: E2eeNormalized.Opened, captured: Long) {
        try {
            if (entry.source == E2eeFetchRetryEntry.SOURCE_RELAY) {
                lateRelaySink(entry, outcome, captured)
            } else if (!opened.duplicate) {
                lateFcmSink(entry, opened)
            }
        } catch (e: Exception) {
            log("e2ee late result failed for ${entry.messageId}")
        }
    }

    /** `consumeE2eeResubscribe`: `true` while a re-send is wanted. Reading it does not end the request. */
    fun isResubscribePending(): Boolean = resubscribe.isPending()

    /** The Subscribe that answered the flag succeeded (the key's or the withdraw's confirm): the request is over (K10). */
    fun endResubscribe() = resubscribe.clear()

    /**
     * `getE2eeKey` offered no key: from a device that cannot hold one at all ([capable]) a pending re-send has nothing to
     * send, so it ends. A merely transient no-key keeps the flag, so the next foreground asks again.
     */
    fun endResubscribeIfIncapable() {
        if (!capable()) resubscribe.clear()
    }
}

/**
 * A small daemon pool of its own for blocking fetches (B1): never the socket scheduler, whose single thread runs polling,
 * reconnects and the DELIVERED flush. Idle threads end. Ported from the native `E2eeFetchExecutor`.
 */
internal class E2eeFetchExecutor(threads: Int = THREADS) : Executor {
    private val pool = java.util.concurrent.ThreadPoolExecutor(
        threads, threads, KEEP_ALIVE_SECONDS, java.util.concurrent.TimeUnit.SECONDS,
        java.util.concurrent.LinkedBlockingQueue(),
        { runnable -> Thread(runnable, "SinchE2eeFetch").apply { isDaemon = true } },
    ).apply { allowCoreThreadTimeOut(true) }

    override fun execute(command: Runnable) {
        pool.execute(command)
    }

    private companion object {
        const val THREADS = 2
        const val KEEP_ALIVE_SECONDS = 30L
    }
}
