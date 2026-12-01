package com.sinchpush.e2ee

/**
 * The message ids a decrypt failure was already reported for (CONTRACT E17: once per message id), a small persisted
 * set so a restart does not report twice. Oldest out first. Holds ids only: never a fetch token, key id or content.
 *
 * Ported from the native `E2eeFailureLedger`. It is what stops a message that was already reported as `fetch_failed`
 * from getting a second type-700 report when a later retry fails to open (K2).
 */
internal class E2eeFailureLedger(
    private val store: E2eeTextStore,
    private val capacity: Int = DEFAULT_CAPACITY,
) {
    private val ids = ArrayDeque<String>().apply { load().forEach { addLast(it) } }

    /** `true` the first time [messageId] is seen (record it and report), `false` for every later one. */
    @Synchronized
    fun firstTime(messageId: String): Boolean {
        if (messageId.isEmpty() || SEPARATOR in messageId || messageId in ids) return false
        ids.addLast(messageId)
        while (ids.size > capacity) ids.removeFirst()
        store.write(KEY, ids.joinToString(SEPARATOR))
        return true
    }

    /** `removeIdentity`. */
    @Synchronized
    fun clear() {
        ids.clear()
        store.write(KEY, null)
    }

    private fun load(): List<String> {
        val text = store.read(KEY)?.takeIf { it.isNotEmpty() } ?: return emptyList()
        return text.split(SEPARATOR).filter { it.isNotEmpty() }.takeLast(capacity)
    }

    companion object {
        const val DEFAULT_CAPACITY = 256
        private const val KEY = "e2ee-reported"
        private const val SEPARATOR = "\n"
    }
}
