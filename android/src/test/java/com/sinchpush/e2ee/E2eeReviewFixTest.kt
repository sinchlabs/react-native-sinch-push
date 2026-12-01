package com.sinchpush.e2ee

import com.sinchpush.LateFcmDelivery
import com.sinchpush.SinchPushNotifications
import com.sinchpush.SinchPushNotifications.TrayEntry
import com.sinchpush.e2ee.E2eeRuntime.MessagingService
import com.sinchpush.socket.ReportWire
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The review round on Android: K4, K5, K9, K11, K12. */
class E2eeReviewFixTest {

    // --- K5: the library's FCM service must be the one the system hands a push to ---

    private val ours = MessagingService(E2eeRuntime.FORWARDING_SERVICE_CLASS, 0)
    private fun capable(
        services: List<MessagingService>,
        sdk: Int = 34,
        fcm: Boolean = true,
        firebase: Boolean = true,
    ) = E2eeRuntime.isCapable(sdk, fcm, firebase, services)

    @Test
    fun `capable when the library service is the only one or strictly the highest`() {
        assertTrue(capable(listOf(ours)))
        assertTrue(capable(listOf(MessagingService(E2eeRuntime.FORWARDING_SERVICE_CLASS, 5), MessagingService("com.host.Own", 1))))
    }

    @Test
    fun `not capable when a host service outranks or ties the library service`() {
        assertFalse(capable(listOf(MessagingService("com.host.Own", 10), ours)))
        assertFalse("a tie is not first place", capable(listOf(ours, MessagingService("com.host.Own", 0))))
    }

    @Test
    fun `not capable when no service resolves, the host handles FCM alone, firebase is missing, fcm is compiled out or API is below 23`() {
        assertFalse(capable(emptyList()))
        assertFalse(capable(listOf(MessagingService("com.host.Own", 0))))
        assertFalse(capable(listOf(ours), firebase = false))
        assertFalse(capable(listOf(ours), fcm = false))
        assertFalse(capable(listOf(ours), sdk = 22))
        assertTrue(capable(listOf(ours), sdk = 23))
    }

    @Test
    fun `an API 23 runtime without a working Tink primitive cannot advertise a key`() {
        assertFalse(E2eeRuntime.isCapable(23, true, true, listOf(ours)) { false })
        assertTrue(E2eeRuntime.isCapable(23, true, true, listOf(ours)) { true })
        assertTrue(E2eeHpke.canDecrypt())
    }

    // --- K4, K9, P5: what the foreground retry of an FCM hint does with an opened result ---

    private class Sink(var onScreen: Boolean = true) {
        val updates = mutableListOf<Triple<Map<String, String>, String?, String?>>()
        val hints = mutableListOf<String>()
        val reposted = mutableListOf<Triple<String?, String?, Map<String, String>>>()
        val delivery = LateFcmDelivery(
            emitUpdate = { data, title, body -> updates.add(Triple(data, title, body)) },
            otpHint = { hints.add(it) },
            onScreen = { onScreen },
            repost = { title, body, data, _ -> reposted.add(Triple(title, body, data)) },
        )
    }

    private fun opened(data: Map<String, String>, title: String? = "Sealed", body: String? = null) =
        E2eeNormalized.Opened(data, title, body, null, "sid", "kid", false)

    @Test
    fun `a retried hint that opens to a verified otp is only the hint and the code never reaches js or a notification`() {
        val sink = Sink()
        val data = mapOf(
            "sinch.push.kind" to "otp", "owner" to "sinch", "sinch.push.subscriber_id" to "s",
            "sinch.push.message_id" to "m1", "sinch.push.otp.code" to "123456",
        )
        sink.delivery.deliver(opened(data), "m1")
        assertEquals(listOf("m1"), sink.hints)
        assertTrue(sink.updates.isEmpty())
        assertTrue(sink.reposted.isEmpty())
    }

    @Test
    fun `a retried hint that opens to an unverified otp is dropped with no hint`() {
        val sink = Sink()
        sink.delivery.deliver(
            opened(mapOf("sinch.push.kind" to "otp", "sinch.push.message_id" to "m1", "sinch.push.otp.code" to "1")),
            "m1",
        )
        assertTrue(sink.hints.isEmpty())
        assertTrue(sink.updates.isEmpty())
        assertTrue(sink.reposted.isEmpty())
    }

    @Test
    fun `a retried hint is an update without the otp code, re-posted silently only while the fallback is on screen`() {
        val onScreen = Sink(onScreen = true)
        onScreen.delivery.deliver(opened(mapOf("k" to "v", "sinch.push.otp.code" to "999"), title = "Sealed", body = "Body"), "m1")
        assertEquals(Triple(mapOf("k" to "v"), "Sealed", "Body"), onScreen.updates.single())
        assertEquals(Triple("Sealed", "Body", mapOf("k" to "v")), onScreen.reposted.single())

        val gone = Sink(onScreen = false)
        gone.delivery.deliver(opened(mapOf("k" to "v")), "m1")
        assertEquals("JS still hears the update", 1, gone.updates.size)
        assertTrue("a dismissed or never-posted notification does not come back", gone.reposted.isEmpty())
    }

    @Test
    fun `a late FCM update does not repost if the session retires during the emit`() {
        val reposted = mutableListOf<String>()
        val delivery = LateFcmDelivery(
            emitUpdate = { _, _, _ -> IdentityEpoch.advance() },
            otpHint = {},
            onScreen = { true },
            repost = { _, _, _, id -> reposted.add(id) },
        )
        delivery.deliver(opened(emptyMap()), "m1")
        assertTrue(reposted.isEmpty())
    }

    @Test
    fun `retirement selects stale SDK entries and queued posts while preserving current and ordinary entries`() {
        val current = SinchPushNotifications.generationStamp(1)
        val old = TrayEntry("old", 1)
        val fromPreviousProcess = TrayEntry("previous-process", 1)
        val stillQueued = TrayEntry("queued", 1)
        val overwrittenByHost = TrayEntry("host-reused-tag", 1)
        val active = mapOf(
            old to SinchPushNotifications.generationStamp(0),
            fromPreviousProcess to "previous-process:1",
            TrayEntry("current", 1) to current,
            TrayEntry(null, 42) to null,
            overwrittenByHost to null,
        )

        val retired = SinchPushNotifications.retiredEntries(active, setOf(stillQueued, overwrittenByHost), current)

        assertEquals(setOf(old, fromPreviousProcess, stillQueued), retired)
    }

    @Test
    fun `nothing is re-posted when the sealed content has neither a title nor a body`() {
        val sink = Sink()
        sink.delivery.deliver(opened(mapOf("k" to "v"), title = null, body = null), "m1")
        assertEquals(1, sink.updates.size)
        assertTrue("the fallback stays as it is", sink.reposted.isEmpty())
    }

    // --- K11, K12 ---

    @Test
    fun `strip removes the four sealed keys and keeps the rest`() {
        val data = mapOf("sinch.push.enc" to "e", "sinch.push.fetch" to "f", "sinch.push.kid" to "k", "sinch.push.dec" to "1", "x" to "y")
        assertEquals(mapOf("x" to "y"), E2eeKeys.strip(data))
    }

    private fun eventTypes(body: ByteArray): List<Int> {
        // gRPC frame: 1 flag byte + 4 length bytes, then repeated `0x0A len event`; each event ends `0x20 <varint>`.
        val types = mutableListOf<Int>()
        var offset = 5
        while (offset < body.size) {
            assertEquals(0x0A, body[offset].toInt())
            val length = body[offset + 1].toInt() and 0xFF
            val event = body.copyOfRange(offset + 2, offset + 2 + length)
            val tag = event.indexOfLast { it.toInt() == 0x20 }
            var value = 0
            var shift = 0
            var i = tag + 1
            while (true) {
                val b = event[i++].toInt() and 0xFF
                value = value or ((b and 0x7F) shl shift)
                if (b and 0x80 == 0) break
                shift += 7
            }
            types.add(value)
            offset += 2 + length
        }
        return types
    }

    @Test
    fun `the report body carries only 300 or 700 and reads anything else as delivered`() {
        val body = ReportWire.requestBody(
            listOf(
                Triple("m", "s", 300), Triple("m", "s", 700), Triple("m", "s", 999), Triple("m", "s", 0),
            ),
        )
        assertEquals(listOf(300, 700, 300, 300), eventTypes(body))
    }
}
