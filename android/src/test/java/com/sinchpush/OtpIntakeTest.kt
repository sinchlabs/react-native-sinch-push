package com.sinchpush

import android.content.SharedPreferences
import com.sinchpush.socket.DisplayRule
import com.sinchpush.socket.Harness
import com.sinchpush.socket.InMemorySocketStateStore
import com.sinchpush.socket.SeenSet
import com.sinchpush.socket.SinchPushSocketStore
import com.sinchpush.socket.pushMessage
import com.sinchpush.socket.testConfig
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** The Android OTP hint (server-side pull model): a push or relay message only tells JS a request exists. */
class OtpIntakeTest {

    @Before
    fun resetPresentationBuffer() = SinchPushSocketStore.clear()

    private fun otp(id: String = "m1", extra: Map<String, String> = emptyMap()): Map<String, String> =
        linkedMapOf(
            "owner" to "sinch",
            "sinch.push.subscriber_id" to "sub-1",
            "sinch.push.kind" to "otp",
            "sinch.push.message_id" to id,
            // an old server may still send these: they must never leave the payload
            "sinch.push.otp.code" to "482913",
            "sinch.push.otp.mode" to "code",
        ) + extra

    private class Fcm(seen: SeenSet = SeenSet(InMemorySocketStateStore()), var visible: Boolean = false) {
        val hints = mutableListOf<String>()
        val emitted = mutableListOf<Map<String, String>>()
        val shown = mutableListOf<Triple<String?, Int, Map<String, String>>>()
        private val handler = PushMessageHandler(
            dedupe = PushDedupe(seen),
            emit = { d, _, _ -> emitted.add(d) },
            show = { _, _, d, tag, id -> shown.add(Triple(tag, id, d)) },
            otpHint = { hints.add(it) },
            appVisible = { visible },
        )

        fun receive(data: Map<String, String>) = handler.handle("fcm-1", data, "T", "B")
    }

    // ------------------------------------------------------------ FCM path

    @Test
    fun `fcm otp in the background gives one hint, no generic emit, and a code-free notification`() {
        val fcm = Fcm()
        fcm.receive(otp(extra = mapOf("title" to "Code", "secret" to "x")))
        assertEquals(listOf("m1"), fcm.hints)
        assertTrue("S1: no generic push event for OTP", fcm.emitted.isEmpty())
        val (tag, id, data) = fcm.shown.single()
        assertEquals("tag = message id, so dismiss can cancel it", "m1", tag)
        assertEquals(com.sinchpush.socket.SocketSpec.SINCH_MESSAGE_NOTIFICATION_ID, id)
        assertFalse(data.containsKey("sinch.push.otp.code"))
        assertFalse(data.values.any { it.contains("482913") })
        assertFalse(data.containsKey("secret"))
        assertEquals("m1", data["sinch.push.message_id"])
        assertEquals("otp", data["sinch.push.kind"])
        assertEquals("Code", data["title"])
        // the content intent reads the request id from this data
        assertEquals("m1", OtpHint.messageId(data))
    }

    @Test
    fun `fcm otp while visible gives the hint but posts nothing`() {
        val fcm = Fcm(visible = true)
        fcm.receive(otp())
        assertEquals(listOf("m1"), fcm.hints)
        assertTrue(fcm.shown.isEmpty())
        assertTrue(fcm.emitted.isEmpty())
    }

    @Test
    fun `fcm otp copy is a dedupe hit, no second hint`() {
        val fcm = Fcm()
        fcm.receive(otp())
        fcm.receive(otp())
        assertEquals(1, fcm.hints.size)
        assertEquals(1, fcm.shown.size)
    }

    @Test
    fun `kind otp without a message id gives nothing`() {
        val fcm = Fcm()
        fcm.receive(otp() - "sinch.push.message_id")
        fcm.receive(otp(id = ""))
        assertTrue(fcm.hints.isEmpty())
        assertTrue(fcm.emitted.isEmpty())
        assertTrue(fcm.shown.isEmpty())

        val h = Harness(otpHint = { fail("no hint") }, appVisible = false)
        h.startAndConnect()
        h.conn.serverSends(pushMessage("m1", metadata = otp() - "sinch.push.message_id"))
        assertTrue(h.notifications.shown.isEmpty())
        assertTrue(h.messages.isEmpty())
        assertTrue(SinchPushSocketStore.messages().isEmpty())
    }

    private fun fail(msg: String): Unit = org.junit.Assert.fail(msg)

    @Test
    fun `fcm non-otp push is untouched, also while visible`() {
        val fcm = Fcm(visible = true)
        fcm.receive(mapOf("sinch.push.message_id" to "p1", "k" to "v"))
        assertTrue(fcm.hints.isEmpty())
        assertEquals(1, fcm.emitted.size)
        assertEquals(1, fcm.shown.size)
    }

    // ------------------------------------------------------------ socket path

    @Test
    fun `socket otp gives a hint, is not recorded, and posts only when not visible`() {
        val hints = mutableListOf<String>()
        val visible = Harness(otpHint = { hints.add(it) }, appVisible = true)
        visible.startAndConnect()
        visible.conn.serverSends(pushMessage("m1", metadata = otp("m1")))
        assertEquals(listOf("m1"), hints)
        assertTrue("visible: nothing posted", visible.notifications.shown.isEmpty())
        assertTrue("S1: no listener call, no buffer entry", visible.messages.isEmpty() && SinchPushSocketStore.messages().isEmpty())
        assertEquals("DELIVERED is still reported", 1, visible.conn.reports.size)

        val background = Harness(otpHint = { hints.add(it) }, appVisible = false)
        background.startAndConnect()
        background.conn.serverSends(pushMessage("m2", metadata = otp("m2")))
        assertEquals(listOf("m1", "m2"), hints)
        val posted = background.notifications.shown.single()
        assertFalse(posted.metadata.containsKey("sinch.push.otp.code"))
        assertFalse(posted.metadata.values.any { it.contains("482913") })
        assertEquals("otp", posted.metadata["sinch.push.kind"])
        assertTrue(background.messages.isEmpty())
        assertTrue(SinchPushSocketStore.messages().isEmpty())
    }

    @Test
    fun `the relay otp notification is keyed by the message id, not the pooled id`() {
        val background = Harness(appVisible = false)
        background.startAndConnect()
        background.conn.serverSends(pushMessage("pooled-7", sinchId = "otp-9", metadata = otp("otp-9")))
        val shown = background.notifications.shown.single()
        assertEquals("pooled-7", shown.id)
        val target = com.sinchpush.socket.AndroidNotificationPresenter.notificationTarget(shown)
        assertEquals("otp-9", target.otpRequestId)
        assertEquals(com.sinchpush.socket.SinchNotificationIdentity.of("otp-9"), target.identity)
    }

    @Test
    fun `a non-otp socket message keeps its own id, reaches the listener, and carries no request id`() {
        val h = Harness(appVisible = true, otpHint = { fail("no hint") })
        h.startAndConnect()
        h.conn.serverSends(pushMessage("p1", metadata = mapOf("k" to "v")))
        assertEquals(1, h.messages.size)
        assertEquals(1, SinchPushSocketStore.messages().size)

        val bg = Harness(testConfig(displayRule = DisplayRule.WHEN_UNHANDLED), handlerRegistered = false, appVisible = true)
        bg.startAndConnect()
        bg.conn.serverSends(pushMessage("pooled-8", metadata = mapOf("k" to "v")))
        val target = com.sinchpush.socket.AndroidNotificationPresenter.notificationTarget(bg.notifications.shown.single())
        assertNull(target.otpRequestId)
        assertEquals(com.sinchpush.socket.SinchNotificationIdentity.of("pooled-8"), target.identity)
    }

    @Test
    fun `socket otp ignores the handler flag but never when never`() {
        val hints = mutableListOf<String>()
        val withHandler = Harness(
            testConfig(displayRule = DisplayRule.WHEN_UNHANDLED),
            handlerRegistered = true, appVisible = false, otpHint = { hints.add(it) },
        )
        withHandler.startAndConnect()
        withHandler.conn.serverSends(pushMessage("m1", metadata = otp("m1")))
        assertEquals(1, withHandler.notifications.shown.size)

        val never = Harness(testConfig(displayRule = DisplayRule.NEVER), appVisible = false, otpHint = { hints.add(it) })
        never.startAndConnect()
        never.conn.serverSends(pushMessage("m3", metadata = otp("m3")))
        assertTrue(never.notifications.shown.isEmpty())
        assertEquals(listOf("m1", "m3"), hints)
    }

    // ------------------------------------------------------------ tap

    @Test
    fun `a tap yields the message id from both intent shapes, and null for any other intent`() {
        fun id(vararg extras: Pair<String, String>) = OtpHint.messageIdFromExtras(mapOf(*extras)::get)
        assertEquals("r1", id("sinch.push.otp.request_id" to "r1"))
        assertEquals("m1", id("sinch.push.kind" to "otp", "sinch.push.message_id" to "m1"))
        assertNull(id("sinch.push.kind" to "otp"))
        assertNull(id("sinch.push.message_id" to "m1"))
        assertNull(id("sinch.push.kind" to "other", "sinch.push.message_id" to "m1"))
        assertNull(id("sinch.push.otp.request_id" to ""))
        assertNull(id())
        assertNull(OtpHint.messageIdFromIntent(null))
    }

    // ------------------------------------------------------------ template cache

    private fun memoryPrefs(): SharedPreferences {
        val map = HashMap<String, String>()
        lateinit var editor: SharedPreferences.Editor
        editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { p, m, a ->
            when (m.name) {
                "putString" -> { map[a[0] as String] = a[1] as String; p }
                "remove" -> { map.remove(a[0] as String); p }
                "commit" -> true
                else -> p
            }
        } as SharedPreferences.Editor
        return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) {
                "getString" -> map[a[0] as String] ?: a[1]
                "edit" -> editor
                else -> null
            }
        } as SharedPreferences
    }

    @Test
    fun `template cache is stored opaque, null clears`() {
        val prefs = memoryPrefs()
        val store = OtpTemplateStore(prefs)
        assertNull(store.read())
        val blob = "{\"v\":1,\"entries\":{\"a\":{\"x\":\"é\\\"\"}}}"
        store.write(blob)
        assertEquals(blob, OtpTemplateStore(prefs).read())
        store.write(null)
        assertNull(store.read())
    }
}
