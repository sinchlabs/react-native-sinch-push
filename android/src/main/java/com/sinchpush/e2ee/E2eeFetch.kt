package com.sinchpush.e2ee

import com.sinchpush.socket.OkHttpReportHttp
import com.sinchpush.socket.ReportHttp
import com.sinchpush.socket.ReportWire
import java.net.URI
import java.net.URL
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

/** What fetching a hint's envelope came to (CONTRACT E13). */
internal sealed interface E2eeFetchOutcome {
    /** The server answered with the binary envelope. It still has to open (E17). */
    class Envelope(val bytes: ByteArray) : E2eeFetchOutcome

    /**
     * Final (H15): `NOT_FOUND` (expired, never existed, unknown or malformed token), every other gRPC code that is not
     * in the retryable set, and an HTTP 4xx. Never retried, not in this call and not from the retry set.
     */
    data object Terminal : E2eeFetchOutcome

    /**
     * Retryable (H15): `DEADLINE_EXCEEDED` (4), `RESOURCE_EXHAUSTED` (8), `UNAVAILABLE` (14), an HTTP 5xx, a transport
     * error (no route, DNS, TLS, timeout) and a malformed response.
     */
    data object Transient : E2eeFetchOutcome
}

/**
 * `SdkService/GetSealedMessage`, as bytes (CONTRACT E13): the one RPC that carries **no Chat JWT**, the
 * fetch token is the credential. Hand-encoded like [ReportWire] (the Wire output covers the socket
 * protos only; the message is one string in, bytes and an int64 out):
 *
 *     GetSealedMessageRequest  { string fetch_token = 1; }
 *     GetSealedMessageResponse { bytes envelope = 1; int64 expires_at_unix_seconds = 2; }
 *
 * Framed as gRPC-web over an HTTPS POST: `0x00`, a big-endian length, the protobuf. The token is a
 * bearer secret: it is in the body of this one request and nowhere else (never a header, a URL or a log).
 */
internal object E2eeFetchWire {
    const val SERVICE_PATH = "sinch.push.sdk.v1beta1.SdkService/GetSealedMessage"

    fun endpoint(baseUrl: String): URL? {
        val base = baseUrl.trim().trimEnd('/')
        return try {
            val uri = URI(base)
            if (!"https".equals(uri.scheme, ignoreCase = true) || uri.host.isNullOrEmpty() ||
                uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null
            ) return null
            URI("$base/$SERVICE_PATH").toURL()
        } catch (_: Exception) {
            null
        }
    }

    /** No `authorization` header: this call is not authenticated. */
    fun headers(): Map<String, String> = linkedMapOf(
        "content-type" to ReportWire.CONTENT_TYPE,
        "accept" to ReportWire.CONTENT_TYPE,
        "x-grpc-web" to "1",
    )

    fun requestBody(token: String): ByteArray {
        val raw = token.toByteArray(Charsets.UTF_8)
        val message = java.io.ByteArrayOutputStream()
        message.write(0x0A) // field 1, length-delimited
        writeVarint(message, raw.size.toLong())
        message.write(raw, 0, raw.size)
        val body = message.toByteArray()
        val frame = java.io.ByteArrayOutputStream()
        frame.write(0x00)
        frame.write(body.size ushr 24 and 0xFF)
        frame.write(body.size ushr 16 and 0xFF)
        frame.write(body.size ushr 8 and 0xFF)
        frame.write(body.size and 0xFF)
        frame.write(body, 0, body.size)
        return frame.toByteArray()
    }

    /**
     * What a finished call means, by the one rule every platform shares (H15):
     *
     * - retryable: `DEADLINE_EXCEEDED` (4), `RESOURCE_EXHAUSTED` (8), `UNAVAILABLE` (14), HTTP 5xx and 429, a transport error
     *   (`response == null`) and a malformed response (not gRPC-web, a damaged frame, a success with no envelope);
     * - final: `NOT_FOUND` (5), every other gRPC code and every HTTP 4xx except 429 (a rate limit, retryable like 8).
     */
    fun outcome(response: com.sinchpush.socket.ReportHttpResponse?): E2eeFetchOutcome {
        if (response == null) return E2eeFetchOutcome.Transient
        if (response.status !in 200..299) {
            return if (response.status in 500..599 || response.status == 429) E2eeFetchOutcome.Transient else E2eeFetchOutcome.Terminal
        }
        if (!ReportWire.isGrpc(response.contentType)) return E2eeFetchOutcome.Transient
        val body = response.body ?: ByteArray(0)
        val status = ReportWire.grpcStatus(response.grpcStatusHeader, body)
        return when (status) {
            null, 0 -> {
                val envelope = envelopeOf(body)
                if (envelope == null || envelope.isEmpty()) E2eeFetchOutcome.Transient else E2eeFetchOutcome.Envelope(envelope)
            }
            4, 8, 14 -> E2eeFetchOutcome.Transient // DEADLINE_EXCEEDED, RESOURCE_EXHAUSTED, UNAVAILABLE
            else -> E2eeFetchOutcome.Terminal // NOT_FOUND and every other code
        }
    }

    /** The `envelope` bytes of the first data frame, or `null` when there is none or it is damaged. */
    internal fun envelopeOf(body: ByteArray): ByteArray? {
        var offset = 0
        while (body.size - offset >= 5) {
            val flag = body[offset].toInt() and 0xFF
            var length = 0L
            for (i in 1..4) length = (length shl 8) or (body[offset + i].toLong() and 0xFF)
            offset += 5
            if (length < 0 || offset + length > body.size) return null
            if (flag and 0x80 == 0) return parseResponse(body, offset, offset + length.toInt())
            offset += length.toInt()
        }
        return null
    }

    private fun parseResponse(bytes: ByteArray, start: Int, end: Int): ByteArray? {
        var i = start
        var envelope: ByteArray? = null
        while (i < end) {
            val tag = readVarint(bytes, i, end) ?: return null
            i = tag.second
            val field = (tag.first ushr 3).toInt()
            when ((tag.first and 7).toInt()) {
                0 -> i = readVarint(bytes, i, end)?.second ?: return null
                2 -> {
                    val len = readVarint(bytes, i, end) ?: return null
                    i = len.second
                    if (len.first < 0 || i + len.first > end) return null
                    if (field == 1) envelope = bytes.copyOfRange(i, i + len.first.toInt())
                    i += len.first.toInt()
                }
                1 -> i += 8
                5 -> i += 4
                else -> return null
            }
            if (i > end) return null
        }
        return envelope
    }

    private fun readVarint(bytes: ByteArray, start: Int, end: Int): Pair<Long, Int>? {
        var result = 0L
        var shift = 0
        var i = start
        while (i < end && shift < 64) {
            val b = bytes[i++].toInt() and 0xFF
            result = result or ((b and 0x7F).toLong() shl shift)
            if (b and 0x80 == 0) return result to i
            shift += 7
        }
        return null
    }

    private fun writeVarint(out: java.io.ByteArrayOutputStream, value: Long) {
        var v = value
        while (v >= 0x80) {
            out.write(((v and 0x7F) or 0x80).toInt())
            v = v ushr 7
        }
        out.write(v.toInt())
    }
}

/** How long and how often one fetch tries (E13): the relay path and the FCM service differ. */
internal class E2eeFetchPolicy(val attempts: Int, val perCallMs: Long, val totalMs: Long) {
    companion object {
        /** Relay path: up to 3 attempts of 10 s, stopping at 20 s in all. */
        val RELAY = E2eeFetchPolicy(attempts = 3, perCallMs = 10_000, totalMs = 20_000)

        /** The FCM service and the foreground retry: one attempt of about 6 s (FCM allows about 10 s in all). */
        val FCM = E2eeFetchPolicy(attempts = 1, perCallMs = 6_000, totalMs = 6_000)
    }
}

/**
 * Fetches a hint's envelope by its token, **blocking** (callers pick the thread: never the socket
 * worker, B1). Two copies of one hint (relay and provider) fetch once: the second caller waits for the
 * first caller's result (in-flight map keyed by the token), and both then meet the `enc` dedupe.
 */
internal class E2eeFetcher(
    /** The push API base URL (the mirrored report session's `reportBaseURL`), or `null` without one. */
    private val baseUrl: () -> String?,
    // The fetch token is a bearer secret. This transport rejects both same-scheme and cross-scheme redirects.
    private val http: ReportHttp = OkHttpReportHttp,
    private val nowMs: () -> Long = System::currentTimeMillis,
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
) {
    private val inFlight = HashMap<String, FutureTask<E2eeFetchOutcome>>()

    fun fetch(ticket: E2eeFetchTicket, policy: E2eeFetchPolicy): E2eeFetchOutcome {
        val token = ticket.token
        val task: FutureTask<E2eeFetchOutcome>
        val owner: Boolean
        synchronized(inFlight) {
            val existing = inFlight[token]
            if (existing != null) {
                task = existing
                owner = false
            } else {
                task = FutureTask { attempt(token, policy) }
                inFlight[token] = task
                owner = true
            }
        }
        if (owner) {
            try {
                task.run()
            } finally {
                synchronized(inFlight) { inFlight.remove(token) }
            }
        }
        return try {
            task.get(policy.totalMs + WAIT_SLACK_MS, TimeUnit.MILLISECONDS)
        } catch (_: Exception) {
            E2eeFetchOutcome.Transient
        }
    }

    private fun attempt(token: String, policy: E2eeFetchPolicy): E2eeFetchOutcome {
        // No mirrored session yet (or no usable base URL): the same as no route; the retry set tries again later.
        val url = baseUrl()?.let(E2eeFetchWire::endpoint) ?: return E2eeFetchOutcome.Transient
        val deadline = nowMs() + policy.totalMs
        val body = E2eeFetchWire.requestBody(token)
        var last: E2eeFetchOutcome = E2eeFetchOutcome.Transient
        for (n in 0 until policy.attempts) {
            val left = deadline - nowMs()
            if (left <= 0) break
            val outcome = E2eeFetchWire.outcome(
                http.post(url, E2eeFetchWire.headers(), body, minOf(policy.perCallMs, left).toInt()),
            )
            if (outcome !is E2eeFetchOutcome.Transient) return outcome
            last = outcome
            if (n < policy.attempts - 1) sleep(minOf(RETRY_PAUSE_MS, maxOf(0L, deadline - nowMs())))
        }
        return last
    }

    private companion object {
        const val RETRY_PAUSE_MS = 500L
        const val WAIT_SLACK_MS = 1_000L
    }
}

/**
 * The persisted "re-send the Subscribe" flag of E17: set on `unknown_kid` / `no_key` (never when the
 * store was merely unreadable), at most once an hour.
 *
 * The JS side only **reads** it ([isPending]); it ends ([clear]) when the Subscribe that answered it succeeded (the key's
 * or the withdraw's confirm), so a Subscribe that failed is asked for again at the next foreground. Clearing keeps the
 * hour: a flag that was lost with a failed Subscribe could not be re-armed for an hour.
 */
internal class E2eeResubscribeFlag(
    private val storage: Storage,
    private val nowSeconds: () -> Long,
) {
    interface Storage {
        fun read(): Pair<Boolean, Long>

        fun write(pending: Boolean, lastSetAtSeconds: Long)
    }

    /** Arms the flag unless it was armed within the last hour. */
    @Synchronized
    fun arm() {
        val (_, last) = storage.read()
        val now = nowSeconds()
        if (last != 0L && now - last in 0 until MIN_INTERVAL_SECONDS) return
        storage.write(true, now)
    }

    /** `true` from [arm] until [clear]; reading it changes nothing. */
    @Synchronized
    fun isPending(): Boolean = storage.read().first

    /** The Subscribe that answered the flag succeeded: ends the request and keeps the hour. */
    @Synchronized
    fun clear() {
        val (pending, last) = storage.read()
        if (pending) storage.write(false, last)
    }

    @Synchronized
    fun reset() = storage.write(false, 0)

    companion object {
        const val MIN_INTERVAL_SECONDS = 3600L
    }
}
