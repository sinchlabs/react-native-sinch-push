package com.sinchpush.socket

import com.sinchpush.e2ee.Base64Url
import com.sinchpush.e2ee.CountingKeys
import com.sinchpush.e2ee.E2eeCode
import com.sinchpush.e2ee.E2eeFetchRetryEntry
import com.sinchpush.e2ee.E2eeHpke
import com.sinchpush.e2ee.E2eeKeys
import com.sinchpush.e2ee.E2eeNormalized
import com.sinchpush.e2ee.E2eeOpener
import com.sinchpush.e2ee.E2eeRig
import com.sinchpush.e2ee.Grpc
import com.sinchpush.e2ee.HintOutcome
import com.sinchpush.e2ee.IdentityEpoch
import com.sinchpush.e2ee.Proto
import com.sinchpush.e2ee.TestSealer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * The relay path with sealed pushes: the port of the native `RelayE2eeTest`. The hook order, the fetch executor,
 * fallback first for a hint, the failure report, the `enc` set, the sealed store and the late-result routing (R3, R6).
 */
class RelayE2eeTest {
    private lateinit var rig: E2eeRig
    private val hints = mutableListOf<String>()

    @Before
    fun setUp() {
        rig = E2eeRig()
        SinchPushSocketController.installClientForTest(null)
    }

    @After
    fun tearDown() {
        SinchPushSocketController.installClientForTest(null)
        rig.release()
    }

    private fun harness(
        e2ee: com.sinchpush.e2ee.E2eeSupport? = rig.support,
        currentClient: (() -> SinchPushSocketClient?)? = null,
        notificationsPost: Boolean = true,
    ) = Harness(e2ee = e2ee, currentClient = currentClient, otpHint = { hints.add(it) }, notificationsPost = notificationsPost)
        .also { it.startAndConnect() }

    private fun owned(id: String, extra: Map<String, String>) = mapOf(
        "owner" to "sinch",
        "sinch.push.message_id" to id,
        "sinch.push.subscriber_id" to "sub-1",
        "sinch.push.kid" to rig.kid,
    ) + extra

    private fun inline(id: String = "m-1", enc: String = rig.seal(), extra: Map<String, String> = emptyMap()) =
        pushMessage(id, metadata = owned(id, mapOf("sinch.push.enc" to enc) + extra))

    private fun hint(id: String = "m-1", extra: Map<String, String> = emptyMap()) =
        pushMessage(id, metadata = owned(id, mapOf("sinch.push.fetch" to "tok-$id", "sinch.push.sid" to "sid-$id") + extra))

    private fun Harness.statuses() = conn.reports.map { it.message_id to it.status }

    private fun Harness.reasons() = conn.reports.map { it.reason }

    private val delivered = ReportStatus.DELIVERED.wire
    private val displayed = ReportStatus.DISPLAYED.wire
    private val failed = ReportStatus.FAILED.wire

    private fun finishFetches(h: Harness) {
        rig.executor.runAll()
        h.scheduler.drain()
    }

    // ---- inline

    @Test
    fun `a sealed frame gives the listener plaintext, the notification the real title and the store the sealed form`() {
        val h = harness()
        h.conn.serverSends(inline(enc = rig.seal(title = "Real title", body = "Real body", metadata = mapOf("topic_id" to "t1"))))

        val message = h.messages.single()
        assertEquals("Real title", message.title)
        assertEquals("Real body", message.body)
        assertEquals("t1", message.metadata["topic_id"])
        assertEquals("Real title", h.notifications.shown.single().title)
        assertEquals(listOf("m-1" to delivered, "m-1" to displayed), h.statuses())

        // S2 / P14: the store holds ciphertext only (never the plaintext); a read opens a copy.
        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        assertTrue(E2eeKeys.ENC in stored.metadata)
        assertEquals("T", stored.title)
        assertFalse(stored.metadata.values.any { it.contains("Real") || it == "t1" })
        val read = SinchPushSocketStore.messages().single()
        assertEquals("Real title", read.title)
        assertEquals("t1", read.metadata["topic_id"])
        assertEquals(setOf(rig.kid), SinchPushSocketStore.sealedKids())
    }

    @Test
    fun `a mixed relay frame stores its inline envelope without retaining or using the fetch token`() {
        val h = harness()
        val envelope = rig.seal(title = "Inline title")
        h.conn.serverSends(inline(enc = envelope, extra = mapOf(E2eeKeys.FETCH to "unused-token")))

        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        assertEquals(envelope, stored.metadata[E2eeKeys.ENC])
        assertFalse(E2eeKeys.FETCH in stored.metadata)
        assertEquals("Inline title", SinchPushSocketStore.messages().single().title)
        assertTrue(rig.executor.queue.isEmpty())
        assertTrue(rig.http.calls.isEmpty())
    }

    @Test
    fun `no sealed key reaches the listener, the notification or the list`() {
        val h = harness()
        h.conn.serverSends(inline())
        for (key in E2eeKeys.STRIPPED) {
            assertFalse("$key in the listener copy", key in h.messages.single().metadata)
            assertFalse("$key in the notification copy", key in h.notifications.shown.single().metadata)
            assertFalse("$key in the list", key in SinchPushSocketStore.messages().single().metadata)
        }
    }

    @Test
    fun `a failure reports FAILED with the e2ee reason after the DELIVERED and shows the fallback`() {
        val h = harness()
        h.conn.serverSends(inline(enc = "AAAA"))

        assertEquals("T", h.messages.single().title)
        val reports = h.conn.reports.filter { it.message_id == "m-1" }
        assertEquals(delivered, reports[0].status)
        assertEquals(failed, reports[1].status)
        assertEquals("e2ee:unsupported_version", reports[1].reason)
        assertFalse(h.logger.any("AAAA"))
        assertTrue(E2eeKeys.ENC !in h.messages.single().metadata)
    }

    @Test
    fun `an unknown kid arms the re-subscribe once, and only while the device registers keys`() {
        val foreign = TestSealer.seal(
            E2eeHpke.publicKey(CountingKeys().also { it.next() }.next()), "app", rig.installation, "s",
            Proto.content(title = "x", sealedAt = rig.now),
        )
        val h = harness()
        h.conn.serverSends(inline(enc = foreign))
        assertTrue(rig.support.isResubscribePending())

        val off = E2eeRig(capable = false)
        try {
            val h2 = Harness(e2ee = off.support).also { it.startAndConnect() }
            h2.conn.serverSends(inline(enc = foreign))
            assertFalse("P15: not capable, nothing to re-send", off.support.isResubscribePending())
        } finally {
            off.release()
            rig = E2eeRig() // the shared tearDown releases the live one
        }
    }

    @Test
    fun `an enc already opened (the other copy) skips only the notification, the store and the listener still run`() {
        val h = harness()
        val enc = rig.seal()
        h.conn.serverSends(inline("m-1", enc))
        h.conn.serverSends(inline("m-2", enc))
        assertEquals(listOf("m-1", "m-2"), h.messages.map { it.id })
        assertEquals("one banner", 1, h.notifications.shown.size)
        assertEquals(2, SinchPushSocketStore.messages().size)
    }

    // ---- P13: the OTP intake

    private val otpContent = mapOf("sinch.push.kind" to "otp", "sinch.push.otp.code" to "123456")

    @Test
    fun `P13 - a sealed OTP hint reaches the OTP intake as opened metadata, and the code reaches nothing`() {
        val h = harness()
        h.conn.serverSends(inline(enc = rig.seal(
            title = "Your code is 123456",
            body = "Secret OTP text",
            metadata = otpContent + ("text" to "Secret alias"),
        )))

        assertEquals(listOf("m-1"), hints)
        assertTrue("never in the JS-readable buffer, never to the listener", h.messages.isEmpty())
        assertTrue(SinchPushSocketStore.messages().isEmpty())
        val notification = h.notifications.shown.single()
        assertFalse(notification.metadata.containsKey("sinch.push.otp.code"))
        assertFalse(notification.metadata.values.any { it.contains("123456") })
        assertEquals("T", notification.title)
        assertEquals("B", notification.body)
        assertNull(notification.imageUrl)
        assertNull(notification.metadata["text"])
        assertEquals(listOf("m-1" to delivered, "m-1" to displayed), h.statuses())
    }

    @Test
    fun `P13 - a sealed OTP that is not the full envelope is a hint only`() {
        val h = harness()
        // No owner, no subscriber id on the visible copy.
        h.conn.serverSends(
            pushMessage("m-1", metadata = mapOf("sinch.push.message_id" to "m-1", "sinch.push.enc" to rig.seal(metadata = otpContent))),
        )
        assertEquals(listOf("m-1"), hints)
        assertTrue(h.messages.isEmpty())
        assertTrue(h.notifications.shown.isEmpty())
    }

    @Test
    fun `P13 - an OTP hint that does not open is a normal fallback message`() {
        val h = harness()
        h.conn.serverSends(inline(enc = "AAAA"))
        assertTrue(hints.isEmpty())
        assertEquals("T", h.messages.single().title)
    }

    @Test
    fun `K4 - the OTP code never reaches the listener, the notification, the store or the list of a non-OTP message`() {
        val h = harness()
        h.conn.serverSends(inline(enc = rig.seal(metadata = mapOf("sinch.push.otp.code" to "123456", "k" to "v"))))
        assertFalse(h.messages.single().metadata.containsKey("sinch.push.otp.code"))
        assertFalse(h.notifications.shown.single().metadata.containsKey("sinch.push.otp.code"))
        assertFalse(SinchPushSocketStore.messages().single().metadata.containsKey("sinch.push.otp.code"))
        assertEquals("v", SinchPushSocketStore.messages().single().metadata["k"])
    }

    @Test
    fun `without the E2EE runtime a sealed message shows its stripped fallback`() {
        val h = harness(e2ee = null)
        h.conn.serverSends(inline())
        assertEquals("T", h.messages.single().title)
        assertTrue(E2eeKeys.ENC !in h.messages.single().metadata)
        assertTrue(E2eeKeys.KID !in h.messages.single().metadata)
        assertTrue(E2eeKeys.ENC !in SinchPushSocketStore.messages().single().metadata)
    }

    @Test
    fun `an unsealed message takes the path it always took, minus a wire kid`() {
        val h = harness()
        h.conn.serverSends(pushMessage("m-1", metadata = mapOf("k" to "v", "sinch.push.kid" to "x")))
        assertEquals("v", h.messages.single().metadata["k"])
        assertFalse("sinch.push.kid" in h.messages.single().metadata)
        assertEquals(0, rig.http.calls.size)
    }

    @Test
    fun `a message prints without the envelope or the fetch token`() {
        val h = harness()
        h.conn.serverSends(hint())
        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        assertTrue(stored.metadata.containsKey(E2eeKeys.FETCH))
        assertFalse(stored.toString().contains("tok-m-1"))
        assertFalse(stored.toString().contains(rig.kid))
    }

    // ---- fetch hints

    @Test
    fun `a hint shows the fallback and calls the listener before the fetch ends, and the fetch does not run on the socket thread`() {
        val h = harness()
        h.conn.serverSends(hint())

        assertEquals("fallback title at once", "T", h.messages.single().title)
        assertEquals("T", h.notifications.shown.single().title)
        assertEquals(listOf("m-1" to delivered, "m-1" to displayed), h.statuses())
        assertTrue("the fetch waits for its own executor", rig.http.calls.isEmpty())
        assertEquals(1, rig.executor.queue.size)
        for (key in E2eeKeys.STRIPPED) assertFalse(key in h.messages.single().metadata)
    }

    @Test
    fun `a blocking fetch does not delay the DELIVERED, the poll or the ack of the next message`() {
        val h = harness()
        h.conn.serverSends(hint("m-1"))
        h.conn.serverSends(pushMessage("m-2"))
        h.scheduler.advanceBy(10_000)

        assertTrue(rig.http.calls.isEmpty())
        assertTrue(h.statuses().contains("m-2" to delivered))
        assertTrue(h.conn.polls.size >= 2)
        assertEquals(listOf("m-1", "m-2"), h.messages.map { it.id })
    }

    @Test
    fun `the fetch result replaces the message in place and the notification under the same identity, silently`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", body = "Fetched body", sid = "sid-m-1") }

        finishFetches(h)

        assertEquals(listOf("tok-m-1"), rig.http.calls.map { call ->
            String(call.body, Charsets.ISO_8859_1).let { b -> Regex("tok-m-1").find(b)?.value ?: "" }
        })
        assertEquals("the listener got an update of the same message", listOf("m-1", "m-1"), h.messages.map { it.id })
        assertTrue(h.messages.last().update)
        assertEquals("Fetched title", h.messages.last().title)
        val shown = h.notifications.shown
        assertEquals("Fetched title", shown.last().title)
        assertEquals("same id, so the same notification identity", "m-1", shown.last().id)
        assertFalse("an update does not alert again", h.notifications.shownAlerting.last())
        assertEquals("one message, not two", 1, SinchPushSocketStore.messages().size)
        assertEquals("Fetched title", SinchPushSocketStore.messages().single().title)
        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        assertTrue("the fetched envelope is what stays (P14)", E2eeKeys.ENC in stored.metadata)
        assertFalse(E2eeKeys.FETCH in stored.metadata)
        assertEquals("DISPLAYED only once", 1, h.statuses().count { it.second == displayed })
        assertEquals(setOf(rig.kid), SinchPushSocketStore.sealedKids())
        assertTrue("a success leaves no retry entry", rig.retry.isEmpty())
    }

    @Test
    fun `P5 - the fetch result does not bring back a fallback the user dismissed, but the listener and the store still get it`() {
        val h = harness()
        h.conn.serverSends(hint())
        assertEquals(1, h.notifications.shown.size)
        h.notifications.onScreen = false // the user swiped the fallback away before the fetch ended
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }

        finishFetches(h)

        assertEquals("the listener got the update", listOf("m-1", "m-1"), h.messages.map { it.id })
        assertEquals("no second post of a dismissed notification", 1, h.notifications.shown.size)
        assertEquals("Fetched title", SinchPushSocketStore.messages().single().title)
    }

    @Test
    fun `a retryable fetch failure leaves the fallback, reports FAILED once and adds the hint to the retry set`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers(null)
        h.clock.now = rig.now * 1000

        finishFetches(h)

        assertEquals("fallback stays: no update", 1, h.messages.size)
        assertEquals(1, h.notifications.shown.size)
        assertEquals(1, h.statuses().count { it.second == failed })
        assertTrue(h.reasons().contains("e2ee:fetch_failed"))
        val entry = rig.retry.pending().single()
        assertEquals(E2eeFetchRetryEntry.SOURCE_RELAY, entry.source)
        assertEquals("m-1", entry.messageId)
        assertEquals("sub-1", entry.subscriberId)
        assertEquals(rig.keyStore.identityKey(), entry.identityKey)
        assertEquals("a read of the list shows the fallback", "T", SinchPushSocketStore.messages().single().title)
    }

    @Test
    fun `H15 - a final fetch failure reports once and is not retried`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.http.respond = { Grpc.frames(null, 5) }
        finishFetches(h)
        assertTrue(h.reasons().contains("e2ee:fetch_failed"))
        assertTrue(rig.retry.isEmpty())
    }

    @Test
    fun `D7 - a final fetch failure removes the entry an earlier retryable attempt of the same message left`() {
        val h = harness()
        rig.retry.add(
            E2eeFetchRetryEntry(
                token = "earlier-token",
                messageId = "m-1",
                subscriberId = "sub-1",
                source = E2eeFetchRetryEntry.SOURCE_RELAY,
                addedAtMs = rig.now * 1000,
                identityKey = rig.keyStore.identityKey(),
            ),
        )
        h.clock.now = rig.now * 1000
        assertEquals(1, rig.retry.pending().size)
        h.conn.serverSends(hint())
        rig.http.respond = { Grpc.frames(null, 5) }

        finishFetches(h)

        assertTrue(h.reasons().contains("e2ee:fetch_failed"))
        assertTrue("the earlier retry entry is gone with the final failure", rig.retry.isEmpty())
    }

    @Test
    fun `K2 - a message already reported as fetch_failed gets no second FAILED when a later result fails to open`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers(null)
        h.clock.now = rig.now * 1000
        finishFetches(h)
        assertEquals(1, h.statuses().count { it.second == failed })

        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        val undecryptable = HintOutcome(E2eeNormalized.Failed(emptyMap(), E2eeCode.DECRYPT_FAILED, transient = false))
        h.client.applyFetchResult(stored, undecryptable, IdentityEpoch.current())
        assertEquals("the tracker reports once per message and status", 1, h.statuses().count { it.second == failed })
    }

    @Test
    fun `a result after a reconnect is still delivered, the socket epoch is not checked`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }
        h.conn.listener.onFailure(RuntimeException("network lost")) // a reconnect bumps the attempt counter
        h.scheduler.advanceBy(60_000)
        assertTrue(h.transport.connections.size >= 2)

        finishFetches(h)

        assertEquals("Fetched title", h.messages.last().title)
    }

    @Test
    fun `a result after the identity changed is dropped`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }

        IdentityEpoch.advance()
        finishFetches(h)

        assertEquals(1, h.messages.size)
        assertEquals("T", SinchPushSocketStore.messages().single().title)
        assertEquals("no report for a dropped result", 0, h.statuses().count { it.second == failed })
    }

    @Test
    fun `a transient fetch failure spanning logout cannot restore the retired retry`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers(null)
        rig.http.onCall = { rig.keyStore.clear() }

        finishFetches(h)

        assertTrue(rig.retry.isEmpty())
        assertEquals(1, h.messages.size)
        assertFalse(h.statuses().any { it.second == failed })
    }

    @Test
    fun `a result after the client was stopped is dropped for the listener`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }

        h.client.stop()
        finishFetches(h)

        assertEquals(1, h.messages.size)
        assertEquals("but the stored hint still got its envelope (R3)", "Fetched title", SinchPushSocketStore.messages().single().title)
    }

    @Test
    fun `P6 - the result goes to the client that is alive now`() {
        var alive: SinchPushSocketClient? = null
        val first = harness(currentClient = { alive })
        val second = harness(currentClient = { alive })
        alive = second.client
        first.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }
        rig.executor.runAll()
        second.scheduler.drain()

        // `second` applies the result it was handed, to its own listener.
        assertEquals("Fetched title", second.messages.single().title)
        assertEquals(1, first.messages.size)
    }

    @Test
    fun `P6 - a fetch that lands while no client is alive still replaces the stored hint`() {
        val h = harness(currentClient = { null })
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(title = "Fetched title", sid = "sid-m-1") }

        rig.executor.runAll()

        // No client: no listener update and no notification, but the fallback does not stay for good (R3).
        assertEquals(1, h.messages.size)
        assertEquals(1, h.notifications.shown.size)
        val stored = SinchPushSocketStore.storedMessage("m-1")!!
        assertTrue(E2eeKeys.ENC in stored.metadata)
        assertFalse(E2eeKeys.FETCH in stored.metadata)
        assertEquals("Fetched title", SinchPushSocketStore.messages().single().title)
        assertEquals(setOf(rig.kid), SinchPushSocketStore.sealedKids())
    }

    @Test
    fun `P6 - a foreground retry with no client replaces the stored hint while the identity is current, and not after it changed`() {
        val h = harness(currentClient = { null })
        h.conn.serverSends(hint())
        rig.fetchAnswers(null)
        rig.executor.runAll()
        val epoch = IdentityEpoch.current()
        rig.fetchAnswers { rig.seal(title = "Late title", sid = "sid-m-1") }
        val outcome = rig.support.open(mapOf(E2eeKeys.FETCH to "tok-m-1", E2eeKeys.MESSAGE_ID to "m-1"), com.sinchpush.e2ee.E2eeFetchPolicy.FCM)

        SinchPushSocketController.applyLateFetch("m-1", outcome, epoch + 1)
        assertEquals("another identity's result is dropped", "T", SinchPushSocketStore.messages().single().title)

        SinchPushSocketController.applyLateFetch("m-1", outcome, epoch)
        assertEquals("Late title", SinchPushSocketStore.messages().single().title)
    }

    @Test
    fun `P6 - the foreground retry of a relay hint reaches the live client through the controller`() {
        val h = harness()
        SinchPushSocketController.installClientForTest(h.client)
        rig.support.lateRelaySink = { entry, outcome, captured ->
            SinchPushSocketController.applyLateFetch(entry.messageId, outcome, captured)
        }
        h.conn.serverSends(hint(extra = mapOf("topic" to "visible-topic")))
        rig.fetchAnswers(null)
        h.clock.now = rig.now * 1000
        finishFetches(h)
        assertEquals(1, rig.retry.pending().size)

        rig.fetchAnswers { rig.seal(title = "Foreground title", metadata = mapOf("sealed_key" to "sealed"), sid = "sid-m-1") }
        rig.support.onForeground()
        finishFetches(h)

        assertEquals("Foreground title", h.messages.last().title)
        assertTrue(h.messages.last().update)
        assertEquals("the hint's visible metadata is kept", "visible-topic", h.messages.last().metadata["topic"])
        assertEquals("and the sealed one is merged in", "sealed", h.messages.last().metadata["sealed_key"])
        assertFalse(E2eeKeys.FETCH in h.messages.last().metadata)
        assertEquals("visible-topic", SinchPushSocketStore.messages().single().metadata["topic"])
        assertEquals("Foreground title", h.notifications.shown.last().title)
        assertFalse("silent", h.notifications.shownAlerting.last())
        assertTrue(rig.retry.isEmpty())
    }

    @Test
    fun `P5 - the foreground retry of a relay hint does not re-post a dismissed fallback`() {
        val h = harness()
        SinchPushSocketController.installClientForTest(h.client)
        rig.support.lateRelaySink = { entry, outcome, captured ->
            SinchPushSocketController.applyLateFetch(entry.messageId, outcome, captured)
        }
        h.conn.serverSends(hint())
        rig.fetchAnswers(null)
        h.clock.now = rig.now * 1000
        finishFetches(h)
        h.notifications.onScreen = false

        rig.fetchAnswers { rig.seal(title = "Foreground title", sid = "sid-m-1") }
        rig.support.onForeground()
        finishFetches(h)

        assertEquals("the listener still hears it", "Foreground title", h.messages.last().title)
        assertEquals("a dismissed fallback does not come back", 1, h.notifications.shown.size)
    }

    @Test
    fun `a hint on a device with no key fails before any fetch`() {
        val noKey = E2eeRig(register = false)
        try {
            val h = Harness(e2ee = noKey.support).also { it.startAndConnect() }
            h.conn.serverSends(hint())
            noKey.executor.runAll()

            assertTrue(noKey.http.calls.isEmpty())
            assertTrue(h.reasons().contains("e2ee:no_key"))
            assertTrue(noKey.retry.isEmpty())
        } finally {
            noKey.release()
            rig = E2eeRig()
        }
    }

    @Test
    fun `a stale fetched envelope is a failure, not a retry`() {
        val h = harness()
        h.conn.serverSends(hint())
        rig.fetchAnswers { rig.seal(sid = "sid-m-1", sealedAt = rig.now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS - 1) }
        finishFetches(h)

        assertTrue(h.reasons().contains("e2ee:stale"))
        assertTrue(rig.retry.isEmpty())
    }

    // ---- P14: the store

    @Test
    fun `P14 - a stored sealed copy opens again on every read, past the staleness limit, and a hint never fetched shows its fallback`() {
        val h = harness()
        h.conn.serverSends(inline("m-1", rig.seal(title = "Kept")))
        h.conn.serverSends(hint("m-2"))
        rig.now += E2eeOpener.MAX_ENVELOPE_AGE_SECONDS * 2 // far past the staleness limit: a reopen does not check it

        val read = SinchPushSocketStore.messages()
        assertEquals(listOf("Kept", "T"), read.map { it.title })
        assertTrue(read.none { it.isSealed })
        assertEquals("a reopen reports nothing and fetches nothing", 0, rig.http.calls.size)
        assertEquals(1, h.statuses().count { it.first == "m-1" && it.second == delivered })
    }

    @Test
    fun `P14 - a stored copy that no longer opens shows its stripped fallback`() {
        val h = harness()
        h.conn.serverSends(inline("m-1", rig.seal(title = "Gone")))
        rig.keyStore.clear() // the keys are gone
        val read = SinchPushSocketStore.messages().single()
        assertEquals("T", read.title)
        assertTrue(read.metadata.keys.none { it in E2eeKeys.STRIPPED })
        assertNull(read.metadata["topic_id"])
    }

    @Test
    fun `P14 - a stored message keeps the key it is sealed to, even a previous one past its grace`() {
        val h = harness()
        h.conn.serverSends(inline("m-1"))
        val previous = rig.kid
        // Rotate: a new key becomes current and the old one previous, then the grace is long over.
        rig.now += 31L * 24 * 3600
        val next = rig.keyStore.getKey("app") as com.sinchpush.e2ee.E2eeKeyOffer.Key
        rig.keyStore.confirmKey(next.keyId)
        rig.now += 15L * 24 * 3600
        val held = (rig.keyStore.heldKeys() as com.sinchpush.e2ee.E2eeHeldKeys.Keys).records.map { it.kid }
        assertTrue("the previous key stays: a stored entry is sealed to it", previous in held)
        assertTrue(next.keyId in held)
    }
}
