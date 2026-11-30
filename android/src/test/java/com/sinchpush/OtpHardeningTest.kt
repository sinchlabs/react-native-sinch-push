package com.sinchpush

import android.content.SharedPreferences
import com.sinchpush.socket.Harness
import com.sinchpush.socket.InMemorySocketStateStore
import com.sinchpush.socket.SeenSet
import com.sinchpush.socket.SinchPushSocketStore
import com.sinchpush.socket.ReportOutbox
import com.sinchpush.socket.pushMessage
import java.io.File
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** S6 (verified envelope), S7 (launch hint once), S8 (both cancels), S9 (legacy cleanup). */
class OtpHardeningTest {

    @Before
    fun reset() = SinchPushSocketStore.clear()

    private fun envelope(id: String = "m1") = linkedMapOf(
        "owner" to "sinch",
        "sinch.push.subscriber_id" to "sub-1",
        "sinch.push.kind" to "otp",
        "sinch.push.message_id" to id,
    )

    private class Fcm {
        val seen = SeenSet(InMemorySocketStateStore())
        val hints = mutableListOf<String>()
        val emitted = mutableListOf<Map<String, String>>()
        val shown = mutableListOf<String?>()
        val queued = mutableListOf<Any>()
        private val handler = PushMessageHandler(
            dedupe = PushDedupe(seen, outbox = null, onQueued = { queued.add(it) }),
            emit = { d, _, _ -> emitted.add(d) },
            show = { _, _, _, tag, _ -> shown.add(tag) },
            otpHint = { hints.add(it) },
            appVisible = { false },
        )

        fun receive(data: Map<String, String>) = handler.handle("fcm-1", data, "T", "B")
    }

    // ---- S6

    @Test
    fun `verified envelope is recognised`() {
        assertTrue(OtpHint.isVerifiedOtp(envelope()))
        assertFalse(OtpHint.isVerifiedOtp(envelope() - "owner"))
        assertFalse(OtpHint.isVerifiedOtp(envelope() + ("owner" to "other")))
        assertFalse(OtpHint.isVerifiedOtp(envelope() - "sinch.push.subscriber_id"))
        assertFalse(OtpHint.isVerifiedOtp(envelope() + ("sinch.push.subscriber_id" to "")))
        assertFalse(OtpHint.isVerifiedOtp(envelope(id = "")))
    }

    @Test
    fun `fcm verified otp behaves as before`() {
        val fcm = Fcm()
        fcm.receive(envelope())
        assertEquals(listOf("m1"), fcm.hints)
        assertEquals(listOf<String?>("m1"), fcm.shown)
        assertTrue(fcm.emitted.isEmpty())
        assertFalse("verified message is recorded for dedupe", fcm.seen.add("m1"))
    }

    @Test
    fun `fcm unverified otp only hints, with no dedupe record, show, emit or report`() {
        for (bad in listOf(
            envelope() - "owner",
            envelope() + ("owner" to "other"),
            envelope() - "sinch.push.subscriber_id",
        )) {
            val fcm = Fcm()
            fcm.receive(bad)
            assertEquals(listOf("m1"), fcm.hints)
            assertTrue(fcm.shown.isEmpty())
            assertTrue(fcm.emitted.isEmpty())
            assertTrue(fcm.queued.isEmpty())
            assertTrue("no dedupe record", fcm.seen.add("m1"))
        }
    }

    @Test
    fun `fcm unverified otp without a message id gives nothing`() {
        val fcm = Fcm()
        fcm.receive(envelope() - "owner" - "sinch.push.message_id")
        fcm.receive(envelope(id = "") - "owner")
        assertTrue(fcm.hints.isEmpty() && fcm.shown.isEmpty() && fcm.emitted.isEmpty())
    }

    @Test
    fun `socket unverified otp hints only, no ack, no notification, no buffer`() {
        val hints = mutableListOf<String>()
        val h = Harness(otpHint = { hints.add(it) }, appVisible = false)
        h.startAndConnect()
        h.conn.serverSends(pushMessage("p1", metadata = envelope("m9") - "owner"))
        assertEquals(listOf("m9"), hints)
        assertTrue(h.notifications.shown.isEmpty())
        assertTrue(h.messages.isEmpty() && SinchPushSocketStore.messages().isEmpty())
        assertTrue("no delivery report", h.conn.reports.isEmpty())

        h.conn.serverSends(pushMessage("p2", metadata = envelope() - "owner" - "sinch.push.message_id"))
        assertEquals(listOf("m9"), hints)
        assertTrue(h.conn.reports.isEmpty())
    }

    @Test
    fun `socket verified otp is still reported and shown`() {
        val hints = mutableListOf<String>()
        val h = Harness(otpHint = { hints.add(it) }, appVisible = false)
        h.startAndConnect()
        h.conn.serverSends(pushMessage("p1", metadata = envelope("m1")))
        assertEquals(listOf("m1"), hints)
        assertEquals(1, h.notifications.shown.size)
        assertTrue(h.conn.reports.isNotEmpty())
    }

    // ---- S7

    @Test
    fun `launch hint is consumed once and the extras are cleared`() {
        val launch = LaunchOtpHint()
        var cleared = 0
        assertEquals("m1", launch.consume({ "m1" }, { cleared++ }))
        assertEquals(1, cleared)
        assertNull("second call", launch.consume({ "m1" }, { cleared++ }))
        assertEquals(1, cleared)
    }

    @Test
    fun `launch hint with no id is still consumed and a throwing clear is tolerated`() {
        val launch = LaunchOtpHint()
        assertEquals("m1", launch.consume({ "m1" }, { throw IllegalStateException("x") }))
        assertNull(launch.consume({ "late" }, {}))
    }

    @Test
    fun `a non-otp launch keeps its extras (N1)`() {
        val launch = LaunchOtpHint()
        var cleared = 0
        assertNull(launch.consume({ null }, { cleared++ }))
        assertEquals("a non-OTP launch intent is not touched", 0, cleared)
        assertNull("still consumed once", launch.consume({ "late" }, { cleared++ }))
        assertEquals(0, cleared)
    }

    // ---- S8

    @Test
    fun `cancel issues the sdk identity and the fcm id 0 under the message id`() {
        val calls = mutableListOf<Pair<String, Int>>()
        SinchPushNotifications.cancelMessage("m1") { tag, id -> calls.add(tag to id) }
        assertEquals(
            listOf("m1" to com.sinchpush.socket.SocketSpec.SINCH_MESSAGE_NOTIFICATION_ID, "m1" to 0),
            calls,
        )
    }

    // ---- S9

    private class FakePrefs(initial: Map<String, String>) {
        val map = initial.toMutableMap()
        val prefs: SharedPreferences = Proxy.newProxyInstance(
            javaClass.classLoader, arrayOf(SharedPreferences::class.java),
        ) { _, m, a ->
            when (m.name) {
                "contains" -> map.containsKey(a[0])
                "getString" -> map[a[0]] ?: a[1]
                "edit" -> editor()
                else -> null
            }
        } as SharedPreferences

        private fun editor(): SharedPreferences.Editor {
            lateinit var e: SharedPreferences.Editor
            e = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
                when (m.name) {
                    "remove" -> { map.remove(a[0]); e }
                    "commit" -> true
                    else -> e
                }
            } as SharedPreferences.Editor
            return e
        }
    }

    @Test
    fun `legacy files and the ledger key go, the template cache stays`() {
        val dir = kotlin.io.path.createTempDirectory("otp-legacy").toFile()
        try {
            val keep = File(dir, "other.json").apply { writeText("keep") }
            for (n in listOf("otp-ledger.json", "otp-results.json", "otp-results.json.tmp", "otp-ledger.json.tmp")) {
                File(dir, n).writeText("x")
            }
            LegacyOtpCleanup.deleteFiles(dir)
            assertEquals(listOf("other.json"), dir.list()!!.toList())
            assertTrue(keep.exists())

            val p = FakePrefs(mapOf("ledger" to "old", "template_cache" to "{}"))
            LegacyOtpCleanup.removePrefsKeys(p.prefs)
            assertEquals(mapOf("template_cache" to "{}"), p.map)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `cleanup never throws on a missing directory`() {
        LegacyOtpCleanup.deleteFiles(File("/nonexistent/otp-legacy-dir"))
    }
}
