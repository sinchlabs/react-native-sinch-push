package com.sinchpush.e2ee

import com.sinchpush.PushDedupe
import com.sinchpush.PushMessageHandler
import com.sinchpush.socket.EmittedEvents
import com.sinchpush.socket.InMemorySocketStateStore
import com.sinchpush.socket.ReportHttpResponse
import com.sinchpush.socket.ReportKey
import com.sinchpush.socket.ReportOutbox
import com.sinchpush.socket.ReportWire
import com.sinchpush.socket.SeenSet
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The FCM entry point around a real key store, opener and normaliser (stock Tink), with a fake HTTP for the fetch: the
 * port of the native `PushNotificationHandlerE2eeTest`. H12 (claim order), H14 (fetch first, show once), the failure
 * ledger (K2), the retry set and the late FCM result, the OTP intake (P13) and the no-leak rule.
 */
class E2eeAndroidIntegrationTest {

    private val rig = E2eeRig()
    private val support get() = rig.support

    @After
    fun tearDown() = rig.release()

    private inner class Fcm(
        val seen: SeenSet = SeenSet(InMemorySocketStateStore(), 100),
        e2ee: E2eeSupport? = support,
        val appVisible: Boolean = false,
        val emittedEvents: EmittedEvents = EmittedEvents(),
    ) {
        val outbox = ReportOutbox(InMemorySocketStateStore())
        val emitted = mutableListOf<Triple<Map<String, String>, String?, String?>>()
        val shown = mutableListOf<Triple<String?, String?, Map<String, String>>>()
        val failures = mutableListOf<Triple<String, String, E2eeCode>>()
        val hints = mutableListOf<String>()
        val order = mutableListOf<String>()
        val handler = PushMessageHandler(
            dedupe = PushDedupe(seen, outbox),
            emit = { d, t, b -> order.add("emit"); emitted.add(Triple(d, t, b)) },
            show = { t, b, d, _, _ -> order.add("show"); shown.add(Triple(t, b, d)) },
            otpHint = { hints.add(it) },
            appVisible = { appVisible },
            e2ee = e2ee,
            reportFailure = { m, s, c -> order.add("failure"); failures.add(Triple(m, s, c)) },
            nowMs = { rig.now * 1000 },
            emitted = emittedEvents,
        )
        val delivered get() = outbox.snapshot().map { it.messageId to it.eventType }

        private fun base(id: String) = mapOf(
            "sinch.push.message_id" to id,
            "sinch.push.subscriber_id" to "sub-1",
            "owner" to "sinch",
            "sinch.push.kid" to rig.kid,
        )

        /** A renderable copy: the fallback text is in `data`. */
        fun push(extra: Map<String, String>, id: String = "m1") = handler.handle(
            "fcm-1",
            base(id) + mapOf("title" to "New message", "body" to "Open the app to read it") + extra,
            null, null,
        )

        /** A data-only copy that shows nothing before it is opened: no `title`, no `body`, no notification block. */
        fun pushDataOnly(extra: Map<String, String>, id: String = "m1") = handler.handle("fcm-1", base(id) + extra, null, null)
    }

    private val hintToken = "TOKEN-ABCDEFGHIJKLMNOP"

    private fun hint(sid: String = "sid-h") = mapOf("sinch.push.fetch" to hintToken, "sinch.push.sid" to sid)

    // ------------------------------------------------------------------ inline

    @Test
    fun `an inline envelope opens - DELIVERED is queued first and the sealed text replaces the fallback`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to rig.seal(metadata = mapOf("k" to "v"))))

        assertEquals(listOf("m1" to 300), fcm.delivered)
        val (data, title, body) = fcm.emitted.single()
        assertEquals("Sealed title", title)
        assertEquals("Sealed body", body)
        assertEquals("v", data["k"])
        for (key in listOf("sinch.push.enc", "sinch.push.fetch", "sinch.push.kid", "sinch.push.dec")) {
            assertFalse("$key is stripped before JS", data.containsKey(key))
        }
        assertEquals("Sealed title", fcm.shown.single().first)
        assertEquals(listOf("emit", "show"), fcm.order)
        assertTrue(fcm.failures.isEmpty())
    }

    @Test
    fun `the same envelope again is a message-id duplicate - nothing shown twice`() {
        val fcm = Fcm()
        val enc = rig.seal()
        fcm.push(mapOf("sinch.push.enc" to enc))
        fcm.push(mapOf("sinch.push.enc" to enc))
        assertEquals(1, fcm.emitted.size)
        assertEquals(1, fcm.shown.size)
    }

    @Test
    fun `an enc already opened (the other copy of another message id) shows no second notification but still reaches JS`() {
        val fcm = Fcm()
        val enc = rig.seal()
        fcm.push(mapOf("sinch.push.enc" to enc), id = "m1")
        fcm.push(mapOf("sinch.push.enc" to enc), id = "m2")
        assertEquals("F8: the enc set stops only the presentation", 2, fcm.emitted.size)
        assertEquals(1, fcm.shown.size)
    }

    @Test
    fun `an empty sealed title keeps the fallback title`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to rig.seal(title = "", body = "Only a body")))
        val (data, title, body) = fcm.emitted.single()
        assertEquals("Only a body", body)
        assertNull("the sealed title is empty: no sealed title replaces it", title)
        assertEquals("the visible fallback title stays in the data the notification reads", "New message", data["title"])
    }

    @Test
    fun `an envelope the device cannot open keeps the fallback and queues one type-700 report after the DELIVERED`() {
        val fcm = Fcm()
        // Sealed to another key: the kid in the header is unknown to this device.
        val other = CountingKeys().also { it.next() }.next()
        val foreign = TestSealer.seal(
            E2eeHpke.publicKey(other), "app", rig.installation, "sid-9", Proto.content(title = "x", sealedAt = rig.now),
        )
        fcm.push(mapOf("sinch.push.enc" to foreign))

        assertEquals(listOf("m1" to 300), fcm.delivered)
        assertEquals(listOf(Triple("m1", "sub-1", E2eeCode.UNKNOWN_KID)), fcm.failures)
        assertEquals("New message", fcm.emitted.single().first["title"])
        assertEquals("New message", fcm.emitted.single().first["title"])
        assertEquals("the fallback renders as today", 1, fcm.shown.size)
        assertEquals(listOf("emit", "show", "failure").sorted(), fcm.order.sorted())
        assertTrue("an unknown kid arms the re-subscribe", support.isResubscribePending())
        assertTrue("reading it does not end it: the Subscribe may fail", support.isResubscribePending())
        support.endResubscribe()
        assertFalse("it ends with the Subscribe that succeeded", support.isResubscribePending())
    }

    @Test
    fun `P15 - an unknown key arms the re-subscribe only while the device registers keys`() {
        val off = E2eeRig(capable = false)
        try {
            val fcm = Fcm(e2ee = off.support)
            val foreign = TestSealer.seal(
                E2eeHpke.publicKey(CountingKeys().also { it.next() }.next()), "app", off.installation, "s",
                Proto.content(title = "x", sealedAt = off.now),
            )
            fcm.push(mapOf("sinch.push.enc" to foreign))
            assertEquals("no key is held on a device that registers none", E2eeCode.NO_KEY, fcm.failures.single().third)
            assertFalse("not capable: nothing to re-send", off.support.isResubscribePending())
        } finally {
            off.release()
        }
    }

    @Test
    fun `a failure is reported once per message id, across a restart of the ledger`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to "AAAA"), id = "m1")
        assertEquals(1, fcm.failures.size)

        // The second copy of a message is dropped as a duplicate; even when it gets through (another seen set, a
        // restart), the persisted ledger holds the id back (K2).
        val again = Fcm(seen = SeenSet(InMemorySocketStateStore(), 100), e2ee = E2eeSupport(
            keyStore = rig.keyStore,
            normalizer = E2eeNormalizer(rig.opener, rig.seenEnc),
            fetcher = E2eeFetcher({ "https://push.test" }, rig.http, sleep = {}),
            ledger = E2eeFailureLedger(rig.texts), // a new instance over the same storage
            retry = rig.retry,
            resubscribe = E2eeResubscribeFlag(rig.flagStorage, { rig.now }),
            fetchExecutor = rig.executor,
        ))
        again.push(mapOf("sinch.push.enc" to "AAAA"), id = "m1")
        assertTrue("already reported for m1", again.failures.isEmpty())
        again.push(mapOf("sinch.push.enc" to "AAAA"), id = "m2")
        assertEquals(1, again.failures.size)
    }

    @Test
    fun `a push with neither enc nor fetch is today's code, minus a wire kid and dec`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.dec" to "1", "extra" to "e"))
        val data = fcm.emitted.single().first
        assertEquals("e", data["extra"])
        assertFalse(data.containsKey("sinch.push.kid"))
        assertFalse(data.containsKey("sinch.push.dec"))
        assertEquals(0, rig.http.calls.size)
        assertTrue(fcm.failures.isEmpty())
    }

    @Test
    fun `no runtime means the stripped fallback and no crash`() {
        val fcm = Fcm(e2ee = null)
        fcm.push(mapOf("sinch.push.enc" to rig.seal()))
        val data = fcm.emitted.single().first
        assertEquals("New message", data["title"])
        assertFalse(data.containsKey("sinch.push.enc"))
        assertFalse(data.containsKey("sinch.push.kid"))
        assertEquals(1, fcm.shown.size)
    }

    // ------------------------------------------------------------------ H12: who claims the message id, and when

    @Test
    fun `a seen message id never starts a fetch, with or without visible text`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        seen.add("m1") // the relay delivered it first
        val fcm = Fcm(seen = seen)
        fcm.push(hint(), id = "m1")
        fcm.pushDataOnly(hint(), id = "m1")
        assertEquals("S14: no fetch is spent on a message another channel delivered", 0, rig.http.calls.size)
        assertTrue(fcm.emitted.isEmpty())
        assertTrue(fcm.shown.isEmpty())
    }

    @Test
    fun `H12 - a data-only sealed copy claims nothing before the open, and its id once it opened with content`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        val fcm = Fcm(seen = seen)
        rig.http.onCall = { assertFalse("not claimed while the hint is being fetched", seen.contains("m1")) }
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-h") }

        fcm.pushDataOnly(hint())

        assertEquals("the DELIVERED went out before the open", listOf("m1" to 300), fcm.delivered)
        assertEquals("Fetched title", fcm.shown.single().first)
        assertTrue("claimed once it has content, so the relay copy of m1 is a duplicate", seen.contains("m1"))
    }

    @Test
    fun `H12 - a data-only sealed copy that did not open claims nothing, so the relay copy can still show it`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        val fcm = Fcm(seen = seen)
        fcm.pushDataOnly(mapOf("sinch.push.enc" to "AAAA"))
        assertFalse(seen.contains("m1"))
        assertEquals("a failure is still reported", 1, fcm.failures.size)
        assertTrue("a copy with nothing to show posts nothing", fcm.shown.isEmpty())
    }

    @Test
    fun `H12 - a relay copy that wins while the hint is being fetched drops the opened data-only copy`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        val fcm = Fcm(seen = seen)
        rig.http.onCall = { seen.add("m1") } // the relay delivered it while the fetch was running
        rig.fetchAnswers { rig.seal(sid = "sid-h") }

        fcm.pushDataOnly(hint())

        assertTrue("duplicate: no event, no notification", fcm.emitted.isEmpty())
        assertTrue(fcm.shown.isEmpty())
    }

    @Test
    fun `H12 - a data-only copy of a message the relay already delivered shows nothing and reports no DELIVERED`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        seen.add("m1")
        val fcm = Fcm(seen = seen)
        fcm.pushDataOnly(mapOf("sinch.push.enc" to rig.seal()))
        assertTrue(fcm.emitted.isEmpty())
        assertTrue(fcm.delivered.isEmpty())
    }

    // ------------------------------------------------------------------ H12 (A1): one JS `message` per id across both channels

    private fun relayCopy(id: String = "m1", extra: Map<String, String> = emptyMap()) = com.sinchpush.socket.pushMessage(
        id,
        metadata = mapOf(
            "owner" to "sinch",
            "sinch.push.message_id" to id,
            "sinch.push.subscriber_id" to "sub-1",
            "sinch.push.kid" to rig.kid,
        ) + extra,
    )

    @Test
    fun `A1 - FCM first - a data-only sealed copy that failed emitted, so the relay copy is an update and not a second message`() {
        val seen = SeenSet(InMemorySocketStateStore(), 100)
        val emittedEvents = EmittedEvents()
        val fcm = Fcm(seen = seen, emittedEvents = emittedEvents)
        fcm.pushDataOnly(mapOf("sinch.push.enc" to "AAAA"))
        assertEquals("the failed copy still emits its fallback", 1, fcm.emitted.size)
        assertFalse("and claims no presentation id", seen.contains("m1"))

        val relay = com.sinchpush.socket.Harness(e2ee = support, seen = seen, emitted = emittedEvents)
            .also { it.startAndConnect() }
        relay.conn.serverSends(relayCopy(extra = mapOf("sinch.push.enc" to rig.seal(title = "Relay title"))))

        val message = relay.messages.single()
        assertTrue("H12: the same id again is an update, never a second message", message.update)
        assertEquals("Relay title", message.title)
        assertEquals("the presentation is the seen set's: the relay copy still shows", "Relay title", relay.notifications.shown.single().title)
    }

    @Test
    fun `A1 - FCM first - a copy that came back plain or opened with no content claims the event too`() {
        val emittedEvents = EmittedEvents()
        val fcm = Fcm(emittedEvents = emittedEvents)
        // Nothing sealed under a data-only copy that opens to no title and no body: it emits and claims no presentation id.
        fcm.pushDataOnly(mapOf("sinch.push.enc" to rig.seal(title = "", body = "")))
        assertEquals(1, fcm.emitted.size)
        assertTrue("the event id is claimed", emittedEvents.contains("m1"))
        assertFalse("a second claim of the same id is refused", emittedEvents.claim("m1"))
    }

    @Test
    fun `A1 - relay first - the relay copy emitted, so an FCM copy that got past the seen check emits nothing`() {
        val emittedEvents = EmittedEvents()
        val relay = com.sinchpush.socket.Harness(e2ee = support, emitted = emittedEvents).also { it.startAndConnect() }
        relay.conn.serverSends(relayCopy(extra = mapOf("sinch.push.enc" to rig.seal())))
        assertFalse("the first copy is a message", relay.messages.single().update)

        // A fresh seen set stands for the race: the FCM copy checked it before the relay copy was recorded.
        val fcm = Fcm(seen = SeenSet(InMemorySocketStateStore(), 100), emittedEvents = emittedEvents)
        fcm.pushDataOnly(mapOf("sinch.push.enc" to "AAAA"))
        assertTrue("no second JS message for the same id", fcm.emitted.isEmpty())
    }

    @Test
    fun `A1 - two different message ids both emit`() {
        val emittedEvents = EmittedEvents()
        val fcm = Fcm(emittedEvents = emittedEvents)
        fcm.pushDataOnly(mapOf("sinch.push.enc" to "AAAA"), id = "m1")
        fcm.pushDataOnly(mapOf("sinch.push.enc" to "AAAA"), id = "m2")
        assertEquals(2, fcm.emitted.size)
    }

    // ------------------------------------------------------------------ H14: fetch first, then show once

    @Test
    fun `H14 - a hint is fetched within the FCM budget, then shown once with the opened content (no JWT, token in the body only)`() {
        val fcm = Fcm()
        rig.fetchAnswers { rig.seal(title = "Late title", body = "Late body", sid = "sid-h") }
        fcm.push(hint())

        assertEquals("one event, one notification, no fallback first", listOf("emit", "show"), fcm.order)
        val (data, title, body) = fcm.emitted.single()
        assertEquals("Late title", title)
        assertEquals("Late body", body)
        assertFalse(data.containsKey("sinch.push.fetch"))
        assertEquals("Late title", fcm.shown.single().first)

        val call = rig.http.calls.single()
        assertEquals("https://push.test/sinch.push.sdk.v1beta1.SdkService/GetSealedMessage", call.url.toString())
        assertFalse("no JWT on GetSealedMessage", call.headers.keys.any { it.equals("authorization", ignoreCase = true) })
        assertTrue(String(call.body, Charsets.ISO_8859_1).contains(hintToken))
        assertTrue(fcm.failures.isEmpty())
        assertTrue("a success leaves no retry entry", rig.retry.isEmpty())
    }

    @Test
    fun `H14 - one attempt only on the FCM path`() {
        val fcm = Fcm()
        rig.fetchAnswers(null) // a dead network
        fcm.push(hint())
        assertEquals(1, rig.http.calls.size)
    }

    @Test
    fun `a device without a key answers no_key before it fetches`() {
        val fcm = Fcm()
        rig.keyStore.clear()
        fcm.push(hint())
        assertEquals(0, rig.http.calls.size)
        assertEquals(E2eeCode.NO_KEY, fcm.failures.single().third)
        assertTrue("and a hint with no key is not worth a retry", rig.retry.isEmpty())
    }

    @Test
    fun `a stale envelope is a failure like any other, not a retry`() {
        val fcm = Fcm()
        rig.fetchAnswers { rig.seal(sid = "sid-h", sealedAt = rig.now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS - 1) }
        fcm.push(hint())
        assertEquals(E2eeCode.STALE, fcm.failures.single().third)
        assertTrue(rig.retry.isEmpty())
        assertEquals("the fallback shows", "New message", fcm.shown.single().third["title"])
    }

    @Test
    fun `H15 - a final fetch failure shows the fallback once, reports once and is not retried`() {
        val fcm = Fcm()
        rig.http.respond = { Grpc.frames(null, 5) } // NOT_FOUND
        fcm.push(hint())
        assertEquals(listOf(Triple("m1", "sub-1", E2eeCode.FETCH_FAILED)), fcm.failures)
        assertEquals("New message", fcm.shown.single().third["title"])
        assertTrue("a final failure is not in the retry set", rig.retry.isEmpty())
    }

    @Test
    fun `a retryable fetch failure shows the fallback, reports once and waits in the retry set`() {
        val fcm = Fcm()
        rig.fetchAnswers(null)
        fcm.push(hint())

        assertEquals(1, fcm.failures.size)
        assertEquals("New message", fcm.shown.single().third["title"])
        val entry = rig.retry.pending().single()
        assertEquals("m1", entry.messageId)
        assertEquals("sub-1", entry.subscriberId)
        assertEquals(E2eeFetchRetryEntry.SOURCE_FCM, entry.source)
        assertEquals(rig.keyStore.identityKey(), entry.identityKey)
        assertFalse("the entry never prints the token", entry.toString().contains("TOKEN"))
        assertTrue("and the list goes through the cipher before it is stored", rig.texts.map["e2ee-retry"]!!.startsWith("enc("))
    }

    @Test
    fun `S6 - a result for another identity is dropped silently`() {
        val fcm = Fcm()
        rig.fetchAnswers { rig.seal(sid = "sid-h") }
        rig.http.onCall = { rig.keyStore.clear() } // logout while the fetch runs
        fcm.push(hint())
        assertTrue(fcm.emitted.isEmpty())
        assertTrue(fcm.shown.isEmpty())
        assertTrue(fcm.failures.isEmpty())
    }

    // ------------------------------------------------------------------ the foreground retry and the late FCM result

    private class LateSinks {
        val fcm = mutableListOf<Pair<E2eeFetchRetryEntry, E2eeNormalized.Opened>>()
        val relay = mutableListOf<Triple<E2eeFetchRetryEntry, HintOutcome, Long>>()
    }

    private fun sinks() = LateSinks().also { s ->
        support.lateFcmSink = { e, o -> s.fcm.add(e to o) }
        support.lateRelaySink = { e, o, c -> s.relay.add(Triple(e, o, c)) }
    }

    private fun queueFailedHint(fcm: Fcm, id: String = "m1") {
        rig.fetchAnswers(null)
        fcm.push(hint(), id = id)
        rig.http.calls.clear()
    }

    @Test
    fun `a foreground retry fetches again and delivers the content through the FCM sink only`() {
        val fcm = Fcm()
        queueFailedHint(fcm)
        val late = sinks()

        support.onForeground()
        assertEquals("the retry runs on the fetch executor, never inline", 1, rig.executor.queue.size)
        rig.fetchAnswers(null)
        rig.executor.runAll()
        assertTrue("still down: nothing delivered", late.fcm.isEmpty())
        assertEquals("and the entry stays", 1, rig.retry.pending().size)

        rig.fetchAnswers { rig.seal(title = "Retried", sid = "sid-h") }
        support.onForeground()
        rig.executor.runAll()
        val (entry, opened) = late.fcm.single()
        assertEquals("m1", entry.messageId)
        assertEquals("Retried", opened.title)
        assertEquals("m1", opened.data["sinch.push.message_id"])
        assertEquals("sinch", opened.data["owner"])
        assertTrue(late.relay.isEmpty())
        assertTrue(rig.retry.isEmpty())
        assertTrue("a late failure reports nothing (K2)", fcm.failures.size == 1)
    }

    @Test
    fun `a retry that fails again stays, and one that is over for good goes`() {
        val fcm = Fcm()
        queueFailedHint(fcm)
        sinks()

        rig.fetchAnswers(null)
        support.onForeground(); rig.executor.runAll()
        assertEquals(1, rig.retry.pending().size)

        rig.http.respond = { Grpc.frames(null, 5) } // NOT_FOUND now
        support.onForeground(); rig.executor.runAll()
        assertTrue(rig.retry.isEmpty())
    }

    @Test
    fun `a retry that opens to something undecryptable is final and reports nothing a second time (K2)`() {
        val fcm = Fcm()
        queueFailedHint(fcm)
        sinks()
        // The server now answers an envelope sealed to a key this device does not hold.
        val foreign = TestSealer.seal(
            E2eeHpke.publicKey(CountingKeys().also { it.next() }.next()), "app", rig.installation, "sid-h",
            Proto.content(title = "x", sealedAt = rig.now),
        )
        rig.fetchAnswers { foreign }
        support.onForeground(); rig.executor.runAll()
        assertTrue(rig.retry.isEmpty())
        assertEquals("only the first failure (fetch_failed) was reported", 1, fcm.failures.size)
    }

    @Test
    fun `a hint of the previous user is dropped by a foreground retry, one of the same user is retried`() {
        val fcm = Fcm()
        queueFailedHint(fcm, "m1")
        rig.retry.add(E2eeFetchRetryEntry("OTHER-TOKEN", "m9", "s", E2eeFetchRetryEntry.SOURCE_FCM, rig.now * 1000, identityKey = "someone-else"))
        rig.retry.add(E2eeFetchRetryEntry("NULL-TOKEN", "m8", "s", E2eeFetchRetryEntry.SOURCE_FCM, rig.now * 1000, identityKey = null))
        val late = sinks()
        rig.fetchAnswers { rig.seal(title = "Same user", sid = "sid-h") }

        support.onForeground(); rig.executor.runAll()

        assertEquals(listOf("m1"), late.fcm.map { it.first.messageId })
        assertTrue("the other users' tokens were never sent", rig.http.calls.none {
            String(it.body, Charsets.ISO_8859_1).let { b -> b.contains("OTHER-TOKEN") || b.contains("NULL-TOKEN") }
        })
        assertTrue(rig.retry.isEmpty())
    }

    @Test
    fun `A2 - a Keystore that is briefly unavailable leaves the retry set alone, and the next foreground retries it`() {
        val fcm = Fcm()
        queueFailedHint(fcm, "m1")
        val late = sinks()
        rig.fetchAnswers { rig.seal(title = "Same user", sid = "sid-h") }
        // The cached records are out of the way; the Keystore then answers "unavailable".
        rig.monotonicMs += E2eeKeyStore.CACHE_TTL_MS + 1
        rig.recordStorage.read = E2eeStorageRead.Unavailable
        assertNull("the identity is unknown right now", support.identityKey())

        support.onForeground(); rig.executor.runAll()

        assertFalse("the entry was not called another user's", rig.retry.isEmpty())
        assertTrue("and nothing was fetched or delivered", rig.http.calls.isEmpty() && late.fcm.isEmpty())

        // The Keystore is back (past the 5 s of the cached failure): the same entry is retried.
        rig.monotonicMs += E2eeKeyStore.NEGATIVE_CACHE_TTL_MS + 1
        rig.recordStorage.read = E2eeStorageRead.Empty
        support.onForeground(); rig.executor.runAll()

        assertEquals(listOf("m1"), late.fcm.map { it.first.messageId })
        assertTrue(rig.retry.isEmpty())
    }

    @Test
    fun `a relay hint is delivered through the relay sink, with the identity epoch it started under`() {
        sinks().also { late ->
            rig.retry.add(
                E2eeFetchRetryEntry(hintToken, "r1", "sub", E2eeFetchRetryEntry.SOURCE_RELAY, rig.now * 1000, rig.keyStore.identityKey()),
            )
            rig.fetchAnswers { rig.seal(title = "Relay late", sid = "sid-r") }
            val epoch = IdentityEpoch.current()
            support.onForeground(); rig.executor.runAll()

            assertTrue(late.fcm.isEmpty())
            val (entry, outcome, captured) = late.relay.single()
            assertEquals("r1", entry.messageId)
            assertEquals(epoch, captured)
            assertNotNull("the fetched envelope travels with the result", outcome.envelope)
            assertEquals("Relay late", (outcome.result as E2eeNormalized.Opened).title)
        }
    }

    @Test
    fun `a retry result after the identity changed is dropped`() {
        val fcm = Fcm()
        queueFailedHint(fcm)
        val late = sinks()
        rig.fetchAnswers { rig.seal(sid = "sid-h") }
        rig.http.onCall = { rig.keyStore.clear() }
        support.onForeground(); rig.executor.runAll()
        assertTrue(late.fcm.isEmpty())
        assertTrue(late.relay.isEmpty())
    }

    @Test
    fun `an empty retry set does not even start the executor`() {
        support.onForeground()
        assertTrue(rig.executor.queue.isEmpty())
    }

    // ------------------------------------------------------------------ P13: the OTP intake

    private val otp = mapOf("sinch.push.kind" to "otp", "sinch.push.otp.code" to "123456")

    @Test
    fun `P13 - a sealed OTP hint is read after the decrypt, and the code reaches neither JS nor the notification`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to rig.seal(title = "", body = "", metadata = otp)))
        assertEquals(listOf("m1"), fcm.hints)
        assertTrue("an OTP push is never emitted generically", fcm.emitted.isEmpty())
        val shown = fcm.shown.single()
        assertFalse(shown.third.containsKey("sinch.push.otp.code"))
        assertFalse(shown.third.values.any { it.contains("123456") })
    }

    @Test
    fun `P13 - a sealed OTP hint posts no notification while the app is visible`() {
        val fcm = Fcm(appVisible = true)
        fcm.push(mapOf("sinch.push.enc" to rig.seal(title = "", body = "", metadata = otp)))
        assertEquals(listOf("m1"), fcm.hints)
        assertTrue(fcm.shown.isEmpty())
    }

    @Test
    fun `P13 - a sealed OTP that is not the full envelope is only a hint, nothing generic`() {
        val fcm = Fcm()
        // No `owner` and no subscriber id on the visible copy: not the P1 envelope.
        fcm.handler.handle(
            "fcm-1",
            mapOf("sinch.push.message_id" to "m1", "sinch.push.enc" to rig.seal(metadata = otp), "title" to "t", "body" to "b"),
            null, null,
        )
        assertTrue(fcm.emitted.isEmpty())
        assertTrue(fcm.shown.isEmpty())
    }

    @Test
    fun `P13 - a sealed push with no kind inside is not an OTP hint`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to rig.seal(metadata = emptyMap())))
        assertTrue(fcm.hints.isEmpty())
        assertEquals(1, fcm.emitted.size)
    }

    @Test
    fun `K4 - the OTP code is dropped from the merged data on every non-OTP path`() {
        val fcm = Fcm()
        fcm.push(mapOf("sinch.push.enc" to rig.seal(metadata = mapOf("sinch.push.otp.code" to "123456", "k" to "v"))))
        assertFalse(fcm.emitted.single().first.containsKey("sinch.push.otp.code"))
        assertFalse(fcm.shown.single().third.containsKey("sinch.push.otp.code"))
        assertEquals("v", fcm.emitted.single().first["k"])

        // A plain push, and a failed sealed one, with the key in the visible data.
        val plain = Fcm()
        plain.push(mapOf("sinch.push.otp.code" to "999999"), id = "p1")
        assertFalse(plain.emitted.single().first.containsKey("sinch.push.otp.code"))
        plain.push(mapOf("sinch.push.enc" to "AAAA", "sinch.push.otp.code" to "999999"), id = "p2")
        assertFalse(plain.emitted.last().first.containsKey("sinch.push.otp.code"))
    }

    // ------------------------------------------------------------------ wire, outbox, flag

    @Test
    fun `GetSealedMessage request and response bytes`() {
        val body = E2eeFetchWire.requestBody("abc")
        assertArrayEquals(byteArrayOf(0, 0, 0, 0, 5, 0x0A, 3, 'a'.code.toByte(), 'b'.code.toByte(), 'c'.code.toByte()), body)
        assertEquals(
            "https://h.test/sinch.push.sdk.v1beta1.SdkService/GetSealedMessage",
            E2eeFetchWire.endpoint("https://h.test/")?.toString(),
        )
        assertNull(E2eeFetchWire.endpoint("ftp://h.test"))
        assertNull(E2eeFetchWire.endpoint("https://h.test?route=ignored"))
        assertNull(E2eeFetchWire.endpoint("https://h.test#fragment"))
        assertNull(E2eeFetchWire.endpoint("https://user@h.test"))
        val ok = E2eeFetchWire.outcome(Grpc.ok(byteArrayOf(1, 2, 3))) as E2eeFetchOutcome.Envelope
        assertArrayEquals(byteArrayOf(1, 2, 3), ok.bytes)
    }

    @Test
    fun `H15 - the fetch classification is one rule - retryable set, everything else final`() {
        fun transient(r: ReportHttpResponse?) = E2eeFetchWire.outcome(r) is E2eeFetchOutcome.Transient
        fun terminal(r: ReportHttpResponse?) = E2eeFetchWire.outcome(r) is E2eeFetchOutcome.Terminal

        // retryable: transport error, 5xx, DEADLINE_EXCEEDED (4), RESOURCE_EXHAUSTED (8), UNAVAILABLE (14), malformed
        assertTrue("transport error", transient(null))
        assertTrue("HTTP 500", transient(ReportHttpResponse(500, null, null, null)))
        assertTrue("HTTP 503", transient(ReportHttpResponse(503, null, null, null)))
        assertTrue("DEADLINE_EXCEEDED", transient(Grpc.frames(null, 4)))
        assertTrue("RESOURCE_EXHAUSTED", transient(Grpc.frames(null, 8)))
        assertTrue("UNAVAILABLE", transient(Grpc.frames(null, 14)))
        assertTrue("not gRPC-web at all", transient(ReportHttpResponse(200, "text/html", null, ByteArray(3))))
        assertTrue("a success with no envelope is malformed", transient(Grpc.frames(null, 0)))
        assertTrue("a damaged frame is malformed", transient(ReportHttpResponse(200, "application/grpc-web+proto", null, byteArrayOf(0, 0, 0, 0, 9, 1))))

        // final: NOT_FOUND and every other gRPC code, every HTTP 4xx except 429
        assertTrue("NOT_FOUND", terminal(Grpc.frames(null, 5)))
        for (code in listOf(1, 2, 3, 6, 7, 9, 10, 11, 12, 13, 15, 16)) {
            assertTrue("gRPC $code is final", terminal(Grpc.frames(null, code)))
        }
        for (status in listOf(400, 401, 403, 404)) {
            assertTrue("HTTP $status is final", terminal(ReportHttpResponse(status, null, null, null)))
        }
        assertTrue("HTTP 429 is a rate limit: retryable", transient(ReportHttpResponse(429, null, null, null)))
    }

    @Test
    fun `a cleartext base never reaches the transport and a redirect is terminal`() {
        val ticket = E2eeFetchTicket(hintToken, "sid")
        val insecure = E2eeFetcher({ "http://push.test" }, rig.http, sleep = {})
        assertEquals(E2eeFetchOutcome.Transient, insecure.fetch(ticket, E2eeFetchPolicy.RELAY))
        assertTrue(rig.http.calls.isEmpty())

        val secure = E2eeFetcher({ "https://push.test" }, rig.http, sleep = {})
        rig.http.respond = { ReportHttpResponse(307, null, null, null) }
        assertEquals(E2eeFetchOutcome.Terminal, secure.fetch(ticket, E2eeFetchPolicy.RELAY))
        assertEquals(1, rig.http.calls.size)
    }

    @Test
    fun `H15 - the fetcher retries only the retryable set within its attempts`() {
        val fetcher = E2eeFetcher({ "https://push.test" }, rig.http, sleep = {})
        val ticket = E2eeFetchTicket(hintToken, "sid")

        rig.http.respond = { Grpc.frames(null, 14) }
        assertTrue(fetcher.fetch(ticket, E2eeFetchPolicy.RELAY) is E2eeFetchOutcome.Transient)
        assertEquals("three attempts", 3, rig.http.calls.size)

        rig.http.calls.clear()
        rig.http.respond = { Grpc.frames(null, 5) }
        assertTrue(fetcher.fetch(ticket, E2eeFetchPolicy.RELAY) is E2eeFetchOutcome.Terminal)
        assertEquals("a final answer ends it at once", 1, rig.http.calls.size)

        rig.http.calls.clear()
        var n = 0
        rig.http.respond = { if (++n < 3) Grpc.frames(null, 8) else Grpc.ok(byteArrayOf(7)) }
        assertTrue(fetcher.fetch(ticket, E2eeFetchPolicy.RELAY) is E2eeFetchOutcome.Envelope)
        assertEquals(3, rig.http.calls.size)
    }

    @Test
    fun `two copies of one hint fetch once`() {
        rig.http.respond = { _ ->
            Thread.sleep(50)
            Grpc.ok(rig.binary(rig.seal(sid = "sid-h")))
        }
        val ticket = E2eeFetchTicket(hintToken, "sid-h")
        val fetcher = E2eeFetcher({ "https://push.test" }, rig.http, sleep = {})
        val results = java.util.Collections.synchronizedList(mutableListOf<E2eeFetchOutcome>())
        val threads = List(2) { Thread { results.add(fetcher.fetch(ticket, E2eeFetchPolicy.FCM)) } }
        threads.forEach { it.start() }
        threads.forEach { it.join() }
        assertEquals(2, results.size)
        assertTrue(results.all { it is E2eeFetchOutcome.Envelope })
        assertEquals(1, rig.http.calls.size)
    }

    @Test
    fun `the DELIVERED and the type-700 report of one message are two outbox entries, and 700 goes on the wire`() {
        val store = InMemorySocketStateStore()
        val outbox = ReportOutbox(store)
        assertNotNull(outbox.enqueue("m", "s"))
        assertNotNull(outbox.enqueue("m", "s", ReportWire.E2EE_DECRYPT_FAILED_EVENT_TYPE))
        assertNull(outbox.enqueue("m", "s", ReportWire.E2EE_DECRYPT_FAILED_EVENT_TYPE))
        assertNull("an unknown type is not queued", outbox.enqueue("m", "s", 999))
        assertEquals(listOf(300, 700), outbox.snapshot().map { it.eventType })

        outbox.remove(listOf(Triple("m", "s", 700)))
        assertEquals(listOf(300), outbox.snapshot().map { it.eventType })

        val refs: List<ReportKey> = listOf(Triple("m", "s", 300), Triple("m", "s", 700))
        val body = ReportWire.requestBody(refs)
        // field 4 varint = 0x20, 700 = 0xBC 0x05
        val has700 = (0 until body.size - 2).any {
            body[it] == 0x20.toByte() && body[it + 1] == 0xBC.toByte() && body[it + 2] == 0x05.toByte()
        }
        assertTrue(has700)
    }

    @Test
    fun `the resubscribe flag arms at most once an hour and only for an unknown key`() {
        support.onOpenFailure(E2eeCode.DECRYPT_FAILED, transient = false)
        assertFalse(support.isResubscribePending())
        support.onOpenFailure(E2eeCode.NO_KEY, transient = true)
        assertFalse("an unreadable store is not evidence", support.isResubscribePending())

        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        assertTrue(support.isResubscribePending())
        support.endResubscribe()
        rig.now += 600
        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        assertFalse("not again within the hour", support.isResubscribePending())
        rig.now += 3600
        support.onOpenFailure(E2eeCode.NO_KEY, transient = false)
        assertTrue(support.isResubscribePending())
    }

    @Test
    fun `a failed Subscribe keeps the resubscribe flag, and the hour guard cannot lose it`() {
        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        // JS read it and its Subscribe failed: nothing ends the request.
        assertTrue(support.isResubscribePending())
        rig.now += 1800  // inside the hour: a second failure cannot re-arm it, so the first must still stand
        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        assertTrue("still pending after the failed Subscribe", support.isResubscribePending())
        // The Subscribe that follows succeeds: only now the request ends, and the hour keeps running from the arming.
        support.endResubscribe()
        assertFalse(support.isResubscribePending())
        rig.now += 600
        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        assertFalse("the hour still counts from the arming", support.isResubscribePending())
    }

    @Test
    fun `a no-key offer from a device that cannot hold one ends a pending re-send, a capable one keeps it`() {
        support.onOpenFailure(E2eeCode.UNKNOWN_KID, transient = false)
        support.endResubscribeIfIncapable()
        assertTrue("capable: a transient no-key keeps the flag for the next foreground", support.isResubscribePending())
        val off = E2eeRig(capable = false)
        try {
            off.flagStorage.write(true, off.now)  // armed while the device still registered a key
            assertTrue(off.support.isResubscribePending())
            off.support.endResubscribeIfIncapable()
            assertFalse("nothing it could ever send", off.support.isResubscribePending())
        } finally {
            off.release()
        }
    }

    @Test
    fun `a wipe clears the failure ledger, the retry set, the enc set and the flag, and bumps the epoch`() {
        rig.ledger.firstTime("m")
        rig.retry.add(E2eeFetchRetryEntry("T", "m", "s", E2eeFetchRetryEntry.SOURCE_FCM, rig.now * 1000))
        rig.seenEnc.insert(ByteArray(32) { 1 })
        support.onOpenFailure(E2eeCode.NO_KEY, transient = false)
        val before = support.identityEpoch
        rig.keyStore.clear()
        assertTrue("the ledger forgot m", rig.ledger.firstTime("m"))
        assertTrue(rig.retry.isEmpty())
        assertEquals(0, rig.seenEnc.size())
        assertFalse(support.isResubscribePending())
        assertEquals(before + 1, support.identityEpoch)
    }
}
