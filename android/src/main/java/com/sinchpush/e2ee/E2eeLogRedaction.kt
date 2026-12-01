package com.sinchpush.e2ee

/**
 * The one redaction function (R3-10): `sinch.push.enc`, `sinch.push.fetch` and `sinch.push.kid` (and
 * the fetch token value) never reach a logger or `callbacks.onLog` through a map, a string or an
 * error text. Code that wants to log a key id, a message id or a `sid` logs that value itself;
 * this function is for everything that might carry a payload.
 */
internal object E2eeLogRedaction {
    const val REDACTED = "<redacted>"

    /** A base64url run this long is an envelope, a token or a JWT, never an id (an id is <= 64). */
    private const val LONG_RUN = 80

    private val sensitiveKeys = setOf(E2eeKeys.ENC, E2eeKeys.FETCH, E2eeKeys.KID)

    // The separator class holds a backslash (N6) so an escaped JSON string (`\"sinch.push.enc\":\"...\"`)
    // is covered too.
    private val keyedValue = Regex(
        """(sinch\.push\.(?:enc|fetch|kid))(["'\\\s]*[:=]["'\\\s]*)([A-Za-z0-9_\-+/=.]+)""",
    )
    private val longRun = Regex("[A-Za-z0-9_\\-]{$LONG_RUN,}")

    /**
     * The map with the value of every sensitive key replaced; the keys stay so a log shows what was
     * present. Nested maps are walked too (N6), and lists of them.
     */
    fun redact(map: Map<String, Any?>): Map<String, Any?> =
        map.mapValues { (key, value) -> if (key in sensitiveKeys) REDACTED else redactNested(value) }

    @Suppress("UNCHECKED_CAST")
    private fun redactNested(value: Any?): Any? = when (value) {
        is Map<*, *> -> redact(value.entries.associate { (k, v) -> k.toString() to v })
        is List<*> -> value.map { redactNested(it) }
        else -> value
    }

    /**
     * [text] with every `sinch.push.{enc,fetch,kid}` value, every literal in [secrets] (an envelope text
     * or token the caller holds) and every long base64url run replaced.
     */
    fun redact(text: String, secrets: Collection<String> = emptyList()): String {
        var out = text
        for (secret in secrets) {
            if (secret.isNotEmpty()) out = out.replace(secret, REDACTED)
        }
        out = keyedValue.replace(out) { match -> match.groupValues[1] + match.groupValues[2] + REDACTED }
        return longRun.replace(out, REDACTED)
    }

    /** An error as one loggable line: its type and its redacted message, never its cause chain's values. */
    fun redact(error: Throwable, secrets: Collection<String> = emptyList()): String =
        error.javaClass.simpleName + (error.message?.let { ": " + redact(it, secrets) } ?: "")
}
