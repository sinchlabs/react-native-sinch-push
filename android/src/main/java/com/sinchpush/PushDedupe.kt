package com.sinchpush

import com.sinchpush.e2ee.E2eeCode
import com.sinchpush.e2ee.E2eeFetchPolicy
import com.sinchpush.e2ee.E2eeFetchRetryEntry
import com.sinchpush.e2ee.E2eeKeys
import com.sinchpush.e2ee.E2eeNormalized
import com.sinchpush.e2ee.E2eeSupport
import com.sinchpush.e2ee.IdentityEpoch
import com.sinchpush.socket.EmittedEvents
import com.sinchpush.socket.ReportOutbox
import com.sinchpush.socket.ReportOutboxEntry
import com.sinchpush.socket.SeenSet
import com.sinchpush.socket.SinchNotificationIdentity
import com.sinchpush.socket.SocketSpec

/**
 * What the FCM service does with one data message (SB-64, SB-65).
 *
 * Nothing here touches Firebase or Android, so the decision is testable on the
 * JVM; [SinchPushFirebaseMessagingService] only feeds it a `RemoteMessage`'s
 * fields.
 */
internal sealed class PushDecision {
    /** A copy of a message another channel already delivered: no JS event, no notification. */
    object Drop : PushDecision()

    /**
     * Surface it. A Sinch message ([tag] non-null) is rendered under
     * `(tag = message_id, id = SINCH_MESSAGE_NOTIFICATION_ID)`; one without an
     * id ([tag] null) keeps the legacy identity.
     */
    data class Render(val tag: String?) : PushDecision()
}

internal class PushDedupe(
    private val seen: SeenSet,
    private val outbox: ReportOutbox? = null,
    private val onQueued: (ReportOutboxEntry) -> Unit = {},
) {

    /**
     * The dedupe key is `data["sinch.push.message_id"]` (= sinch-push's
     * trackingId = the relay's `message_id`). Unseen ids are marked as part of
     * the decision, so the socket's copy of the same message is then a dedupe
     * hit. No key, or an empty one, means no dedupe.
     */
    fun decide(data: Map<String, String>): PushDecision {
        val id = data[MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() } ?: return PushDecision.Render(tag = null)
        if (!seen.add(id)) return PushDecision.Drop
        queueReport(id, data)
        return PushDecision.Render(tag = id)
    }

    /**
     * H12: the claim of a copy that showed nothing before it was opened (a data-only sealed copy with no `title` or
     * `body`). It claims the id like [decide] does, but queues no report: the DELIVERED went out before the open
     * ([reportDelivered]). [PushDecision.Drop] when the other channel delivered the message first.
     */
    fun claim(data: Map<String, String>): PushDecision {
        val id = data[MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() } ?: return PushDecision.Render(tag = null)
        return if (seen.add(id)) PushDecision.Render(tag = id) else PushDecision.Drop
    }

    /** Whether the other channel already delivered this message (a read-only check: S14 spends no fetch on it). */
    fun alreadySeen(data: Map<String, String>): Boolean =
        data[MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() }?.let { seen.contains(it) } == true

    /**
     * The DELIVERED of a copy that claims nothing yet: queued unless the id was seen, and the seen set is left alone, so
     * the relay's copy of the message still reaches the listener.
     */
    fun reportDelivered(data: Map<String, String>) {
        val id = data[MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() } ?: return
        if (seen.contains(id)) return
        queueReport(id, data)
    }

    /** Queues the delivery report for a fresh provider push that names its subscriber. */
    private fun queueReport(messageId: String, data: Map<String, String>) {
        val subscriberId = data[SUBSCRIBER_ID_KEY]?.takeIf { it.isNotEmpty() } ?: return
        val entry = outbox?.enqueue(messageId, subscriberId) ?: return
        onQueued(entry)
    }

    companion object {
        /** The key sinch-push puts in the push metadata, so in the FCM `data`. */
        const val MESSAGE_ID_KEY = "sinch.push.message_id"

        /** The subscriber the push was addressed to, in the same metadata. */
        const val SUBSCRIBER_ID_KEY = "sinch.push.subscriber_id"
    }
}

/**
 * [PushDedupe] plus the two things the FCM service does with a message that is
 * not a copy: emit it to JS and render it.
 *
 * The side effects are lambdas so a JVM test can count them.
 */
internal class PushMessageHandler(
    private val dedupe: PushDedupe,
    private val emit: (data: Map<String, String>, title: String?, body: String?) -> Unit,
    private val show: (
        title: String?,
        body: String?,
        data: Map<String, String>,
        tag: String?,
        notificationId: Int,
    ) -> Unit,
    /** Tells JS an OTP request exists (`SinchPush:onOtpHint`). An OTP push is never emitted generically (S1). */
    private val otpHint: (messageId: String) -> Unit = {},
    /** Whether the app has visible UI: an OTP push then posts no notification. */
    private val appVisible: () -> Boolean = { false },
    /** E2EE (R4); `null` where the SDK cannot decrypt (and in tests that do not exercise it). */
    private val e2ee: E2eeSupport? = null,
    /**
     * Queues the type-700 report (`E2EE_DECRYPT_FAILED`) of a sealed push that did not open, after its DELIVERED. It is
     * asked for at most once per message id: the handler consults [E2eeSupport.ledger] first (E17, K2).
     */
    private val reportFailure: (messageId: String, subscriberId: String, code: E2eeCode) -> Unit = { _, _, _ -> },
    private val fetchPolicy: E2eeFetchPolicy = E2eeFetchPolicy.FCM,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    /**
     * H12: the per-message-id "JS event emitted" set shared with the relay listener. A copy that claims no presentation
     * id (a data-only sealed one that failed, came back plain or opened with no content) still emits, so the emit
     * claims here, and the relay's copy of the same message goes out as an `update`, not a second `message`.
     */
    private val emitted: EmittedEvents? = null,
) {

    /** The JS `message` event, once per message id across the FCM and the relay copy (H12). */
    private fun emitOnce(data: Map<String, String>, title: String?, body: String?) {
        val id = data[PushDedupe.MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() }
        if (id != null && emitted?.claim(id) == false) return
        emit(data, title, body)
    }

    /**
     * [fcmMessageId] is `RemoteMessage.messageId`, used only for a message with no Sinch id. [hasNotificationBlock] is
     * whether the message carries a `notification` block (the system renders it); by default [title] or [body] says so.
     */
    fun handle(
        fcmMessageId: String?,
        data: Map<String, String>,
        title: String?,
        body: String?,
        hasNotificationBlock: Boolean = title != null || body != null,
    ) {
        val support = e2ee
        if (support != null && support.isSealed(data)) {
            handleSealed(support, fcmMessageId, data, title, body, hasNotificationBlock)
            return
        }
        // Not sealed: today's code, with a wire `kid` / `dec` removed (N3).
        handlePlain(fcmMessageId, support?.strip(data) ?: stripWireKeys(data), title, body)
    }

    /**
     * The native `PushNotificationHandler` order (H12, H14), step for step:
     *
     * 1. **A renderable copy** (a `notification` block, or a non-empty `title` / `body` in `data`) claims its message id
     *    before anything is opened, which also queues the DELIVERED; a copy the relay delivered first is a duplicate and
     *    stops here. **A data-only copy with neither** shows nothing yet, so it claims nothing: only the DELIVERED is
     *    queued (not when the relay delivered the message already, S14: no fetch is spent on it).
     * 2. The sealed push is opened **before anything is shown**: an inline envelope on this thread, a hint by one fetch
     *    attempt of about 6 s (the FCM budget). One alert and one event follow, with the opened text or the fallback (H14).
     * 3. A data-only copy that opened now has content, so it claims the id like a renderable one; on a drop it is a
     *    duplicate and nothing is shown or emitted.
     * 4. A failure keeps the fallback text, queues one type-700 report after the DELIVERED (once per message id, K2) and
     *    puts a hint whose fetch can still pass on the retry set.
     * 5. The OTP branch runs on the opened map; everything else loses `sinch.push.otp.code` (K4).
     *
     * RN keeps one guard native does not have: a result whose identity epoch moved during the open is dropped (S6).
     */
    private fun handleSealed(
        support: E2eeSupport,
        fcmMessageId: String?,
        data: Map<String, String>,
        title: String?,
        body: String?,
        hasNotificationBlock: Boolean,
    ) {
        val epoch = IdentityEpoch.current()
        val visible = support.strip(data)
        val messageId = visible[PushDedupe.MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() }
        val subscriberId = visible[PushDedupe.SUBSCRIBER_ID_KEY]?.takeIf { it.isNotEmpty() }
        val renderable = hasNotificationBlock || !visible[TITLE_KEY].isNullOrEmpty() || !visible[BODY_KEY].isNullOrEmpty()

        var tag: String? = null
        if (renderable) {
            val decision = dedupe.decide(visible)
            if (decision is PushDecision.Drop) return
            tag = (decision as PushDecision.Render).tag
        } else {
            if (dedupe.alreadySeen(visible)) return
            dedupe.reportDelivered(visible)
        }

        val outcome = support.open(data, fetchPolicy, epoch)
        // S6: the keys were wiped (another user, a logout) while this was being fetched: nothing of it surfaces. The
        // DELIVERED is out already; no event, no notification, no report.
        IdentityEpoch.commit(epoch) {
            when (val result = outcome.result) {
                is E2eeNormalized.Opened -> {
                    val shownTitle = result.title ?: title
                    val shownBody = result.body ?: body
                    val hasContentNow = !result.title.isNullOrEmpty() || !result.body.isNullOrEmpty()
                    if (!renderable && hasContentNow) {
                        val decision = dedupe.claim(result.data)
                        if (decision is PushDecision.Drop) return
                        tag = (decision as PushDecision.Render).tag
                    }
                    if (OtpHint.isOtp(result.data)) {
                        // The opened map carries the real `kind`; the notification text of an OTP hint stays generic.
                        handleOtp(result.data, title, body, visible)
                        return
                    }
                    val generic = OtpHint.withoutCode(result.data)
                    emitOnce(generic, shownTitle, shownBody)
                    // F8: a copy of an envelope already shown suppresses only the presentation.
                    if (IdentityEpoch.isCurrent(epoch) && !result.duplicate && (renderable || hasContentNow)) {
                        render(shownTitle, shownBody, generic, tag, fcmMessageId)
                    }
                }
                is E2eeNormalized.Failed -> {
                    support.onOpenFailure(result.code, result.transient)
                    // The fallback text stays; one report per message id after the DELIVERED (M8, K2).
                    if (messageId != null && subscriberId != null && support.ledger.firstTime(messageId)) {
                        reportFailure(messageId, subscriberId, result.code)
                    }
                    val token = data[E2eeKeys.FETCH]
                    if (E2eeKeys.ENC !in data && token != null && messageId != null && result.code == E2eeCode.FETCH_FAILED && result.transient) {
                        support.addToRetry(
                            E2eeFetchRetryEntry(
                                token = token,
                                messageId = messageId,
                                subscriberId = subscriberId.orEmpty(),
                                source = E2eeFetchRetryEntry.SOURCE_FCM,
                                addedAtMs = nowMs(),
                                identityKey = support.identityKey(),
                            ),
                        )
                    }
                    handleDecided(tag, fcmMessageId, result.data, title, body, canShow = renderable)
                }
                is E2eeNormalized.Plain -> handleDecided(tag, fcmMessageId, result.data, title, body, canShow = renderable)
                is E2eeNormalized.Fetch -> handleDecided(tag, fcmMessageId, result.data, title, body, canShow = renderable)
            }
        }
    }

    /**
     * emit + show of a push whose decision was already made. [canShow] is `false` for a data-only copy that has nothing
     * to show: JS still hears it, no notification is posted.
     */
    private fun handleDecided(
        tag: String?,
        fcmMessageId: String?,
        data: Map<String, String>,
        title: String?,
        body: String?,
        canShow: Boolean = true,
    ) {
        if (OtpHint.isOtp(data)) {
            handleOtp(data, title, body)
            return
        }
        val generic = OtpHint.withoutCode(data)
        emitOnce(generic, title, body)
        if (canShow) render(title, body, generic, tag, fcmMessageId)
    }

    /**
     * The OTP branch for a push whose decision was made already (S1, S6, D18). An unverified `kind=otp`
     * is the hint-only case; a verified one hints JS and, with no visible UI, posts the generic notification.
     */
    private fun handleOtp(
        data: Map<String, String>,
        title: String?,
        body: String?,
        visible: Map<String, String> = data,
    ) {
        if (!OtpHint.isVerifiedOtp(data)) {
            OtpHint.messageId(data)?.let(otpHint)
            return
        }
        val messageId = OtpHint.messageId(data) ?: return
        otpHint(messageId)
        if (appVisible()) return
        val identity = SinchNotificationIdentity.of(messageId)
        val presentation = OtpHint.forNotification(visible) +
            mapOf(OtpHint.KIND_KEY to OtpHint.KIND_OTP, OtpHint.MESSAGE_ID_KEY to messageId)
        show(title, body, presentation, identity.tag, identity.id)
    }

    /** The system notification of a message: a Sinch one under its message id, a legacy one under FCM's own id. */
    private fun render(title: String?, body: String?, data: Map<String, String>, tag: String?, fcmMessageId: String?) {
        if (tag != null) {
            val identity = SinchNotificationIdentity.of(tag)
            show(title, body, data, identity.tag, identity.id)
        } else {
            show(title, body, data, fcmMessageId, legacyNotificationIdFor(fcmMessageId))
        }
    }

    private fun stripWireKeys(data: Map<String, String>): Map<String, String> =
        if (data.keys.any { it in E2eeKeys.STRIPPED }) data.filterKeys { it !in E2eeKeys.STRIPPED } else data

    private fun handlePlain(fcmMessageId: String?, data: Map<String, String>, title: String?, body: String?) {
        if (OtpHint.isOtp(data)) {
            // S1: an OTP push only hints JS. It is never emitted as a generic push event and
            // its code never reaches a notification.
            if (!OtpHint.isVerifiedOtp(data)) {
                // S6: not the P1 envelope. At most a scoped list; no dedupe record, notification,
                // generic emit or delivery report. No message id: dropped.
                OtpHint.messageId(data)?.let(otpHint)
                return
            }
            val decision = dedupe.decide(data)
            if (decision is PushDecision.Drop) return
            val messageId = OtpHint.messageId(data) ?: return
            otpHint(messageId)
            // Visible app: the JS screen is the UI, so no notification (D18).
            if (appVisible()) return
            val identity = SinchNotificationIdentity.of(messageId)
            show(title, body, OtpHint.forNotification(data), identity.tag, identity.id)
            return
        }
        val decision = dedupe.decide(data)
        if (decision is PushDecision.Drop) return
        val tag = (decision as PushDecision.Render).tag
        // K4: the code never reaches JS data or a notification, whatever the push says about its kind.
        val generic = OtpHint.withoutCode(data)
        emitOnce(generic, title, body)
        render(title, body, generic, tag, fcmMessageId)
    }

    companion object {
        private const val DEFAULT_NOTIFICATION_ID = 1
        private const val TITLE_KEY = "title"
        private const val BODY_KEY = "body"

        fun legacyNotificationIdFor(messageId: String?): Int {
            if (messageId.isNullOrEmpty()) return DEFAULT_NOTIFICATION_ID
            var h = 0
            for (c in messageId) {
                h = h * 31 + c.code
            }
            // Coalesce to the default id space - keeps recent pushes from saturating
            // the tray and ensures taps on a single thread land on the same id.
            return h and 0x7FFF_FFFF
        }
    }
}
