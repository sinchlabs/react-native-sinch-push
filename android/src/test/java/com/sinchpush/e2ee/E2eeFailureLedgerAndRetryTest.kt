package com.sinchpush.e2ee

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The ported native `E2eeFailureLedger` and `E2eeFetchRetry` (P3, P4), on the RN separator-delimited storage. */
class E2eeFailureLedgerAndRetryTest {

    // ---- the failure ledger (K2)

    @Test
    fun `a failure is reported once per message id, across a restart`() {
        val store = FakeTextStore()
        val first = E2eeFailureLedger(store)
        assertTrue(first.firstTime("m1"))
        assertFalse(first.firstTime("m1"))

        val restarted = E2eeFailureLedger(store)
        assertFalse("a restart does not report twice", restarted.firstTime("m1"))
        assertTrue(restarted.firstTime("m2"))
    }

    @Test
    fun `an empty id or one the format cannot hold is never reported`() {
        val ledger = E2eeFailureLedger(FakeTextStore())
        assertFalse(ledger.firstTime(""))
        assertFalse(ledger.firstTime("a\nb"))
    }

    @Test
    fun `the ledger is bounded, oldest out first, and holds ids only`() {
        val store = FakeTextStore()
        val ledger = E2eeFailureLedger(store, capacity = 3)
        for (id in listOf("a", "b", "c", "d")) assertTrue(ledger.firstTime(id))
        assertTrue("a fell out", ledger.firstTime("a"))
        assertFalse("d is still held", ledger.firstTime("d"))
        assertEquals(listOf("e2ee-reported"), store.map.keys.toList())
    }

    @Test
    fun `clear forgets every id`() {
        val store = FakeTextStore()
        val ledger = E2eeFailureLedger(store)
        ledger.firstTime("m1")
        ledger.clear()
        assertTrue(store.map.isEmpty())
        assertTrue(E2eeFailureLedger(store).firstTime("m1"))
    }

    // ---- the retry set (K10, R7, R8)

    private var now = 1_800_000_000_000L
    private val store = FakeTextStore()
    private val cipher = FakeCipher()
    private fun retry(c: com.sinchpush.socket.InstallationIdCipher = cipher, capacity: Int = 10) =
        E2eeFetchRetry(store, c, nowMs = { now }, capacity = capacity)

    private fun entry(id: String, source: String = E2eeFetchRetryEntry.SOURCE_FCM, at: Long = now, identity: String? = "user-hash") =
        E2eeFetchRetryEntry(token = "TOKEN-$id", messageId = id, subscriberId = "sub", source = source, addedAtMs = at, identityKey = identity)

    @Test
    fun `retry tokens are stored encrypted, up to ten, newest kept`() {
        val set = retry()
        for (i in 1..12) assertTrue(set.add(entry("m$i")))
        assertEquals((3..12).map { "m$it" }, set.pending().map { it.messageId })
        val stored = store.map.values.single()
        assertTrue("at rest only the wrapped form", stored.startsWith("enc("))
        assertEquals("the plaintext holds the token, the store does not show it", true, cipher.decrypt(stored).let { it is com.sinchpush.socket.DecryptResult.Ok && it.plaintext.contains("TOKEN-m12") })
    }

    @Test
    fun `an entry keeps its source and identity, and a hint of the same message id replaces the earlier one`() {
        val set = retry()
        set.add(entry("m1", source = E2eeFetchRetryEntry.SOURCE_FCM, identity = "u1"))
        set.add(entry("m2", source = E2eeFetchRetryEntry.SOURCE_RELAY, identity = null))
        set.add(entry("m1", source = E2eeFetchRetryEntry.SOURCE_RELAY, identity = "u2"))
        val pending = set.pending()
        assertEquals(listOf("m2", "m1"), pending.map { it.messageId })
        assertEquals(E2eeFetchRetryEntry.SOURCE_RELAY, pending.first { it.messageId == "m1" }.source)
        assertEquals("u2", pending.first { it.messageId == "m1" }.identityKey)
        assertEquals(null, pending.first { it.messageId == "m2" }.identityKey)
    }

    @Test
    fun `an entry older than 72 hours is dropped`() {
        val set = retry()
        set.add(entry("old", at = now - E2eeFetchRetry.MAX_AGE_MS - 1))
        set.add(entry("fresh"))
        assertEquals(listOf("fresh"), set.pending().map { it.messageId })
        assertEquals("and it is gone from storage too", listOf("fresh"), retry().pending().map { it.messageId })
    }

    @Test
    fun `remove and clear forget entries`() {
        val set = retry()
        set.add(entry("m1")); set.add(entry("m2"))
        assertFalse(set.isEmpty())
        set.remove("m1")
        assertEquals(listOf("m2"), set.pending().map { it.messageId })
        set.clear()
        assertTrue(set.isEmpty())
        assertTrue(store.map.isEmpty())
    }

    @Test
    fun `a transient Keystore failure leaves the stored list alone`() {
        val set = retry()
        set.add(entry("m1"))
        val stored = store.map.values.single()

        cipher.read = "unavailable"
        assertTrue(set.pending().isEmpty())
        assertFalse("a write is refused rather than overwriting what cannot be read", set.add(entry("m2")))
        set.remove("m1")
        assertEquals(stored, store.map.values.single())

        cipher.read = "ok"
        assertEquals(listOf("m1"), set.pending().map { it.messageId })
    }

    @Test
    fun `a list that can never be read again is replaced on the next write`() {
        val set = retry()
        set.add(entry("m1"))
        cipher.read = "missing"
        assertTrue(set.pending().isEmpty())
        assertTrue(set.add(entry("m2")))
        cipher.read = "ok"
        assertEquals(listOf("m2"), set.pending().map { it.messageId })
    }

    @Test
    fun `a device that cannot encrypt stores nothing`() {
        val set = retry(FakeCipher(canEncrypt = false))
        assertFalse(set.add(entry("m1")))
        assertTrue(set.isEmpty())
    }

    @Test
    fun `an entry the format cannot hold is not stored`() {
        val set = retry()
        assertFalse(set.add(entry("m1").copy(token = "a\u001Fb")))
        assertFalse(set.add(entry("m1").copy(messageId = "")))
        assertTrue(set.isEmpty())
    }

    @Test
    fun `a retry entry prints no token`() {
        val text = entry("m1").toString()
        assertFalse(text.contains("TOKEN"))
        assertTrue(text.contains("m1"))
    }

    @Test
    fun `the retry set has a Keystore alias of its own, so losing it never touches the key record`() {
        assertNotEquals(E2eeRuntime.WRAP_ALIAS, E2eeRuntime.RETRY_ALIAS)
        assertEquals("com.sinch.push.e2ee.retry", E2eeRuntime.RETRY_ALIAS)
    }

    @Test
    fun `the file store writes one file per key and deletes on null`() {
        val dir = File.createTempFile("e2ee", "dir").also { it.delete(); it.mkdirs() }
        try {
            val files = FileE2eeTextStore(dir)
            assertTrue(files.write("k", "v"))
            assertEquals("v", files.read("k"))
            assertTrue(files.write("k", null))
            assertEquals(null, files.read("k"))
        } finally {
            dir.deleteRecursively()
        }
    }
}
