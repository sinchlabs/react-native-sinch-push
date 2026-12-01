package com.sinchpush

import com.sinchpush.e2ee.E2eeNormalized
import com.sinchpush.e2ee.IdentityEpoch

/**
 * What a foreground retry of a hint that came over FCM does with the content it fetched (K10, K4, P5), apart from the
 * React and notification classes so a unit test covers it. This is the RN half of the native `lateFcmSink`: native has
 * no JS, so the `update` event is the only addition.
 *
 * - `kind=otp` takes the OTP path only: a **verified** one hints JS with the message id; the code reaches neither the JS
 *   data nor a notification, and nothing generic is emitted.
 * - Otherwise the same message id is emitted again as an **update** (never a new message), without the OTP code.
 * - The notification is re-posted **only while the SDK's fallback is still on screen** (R6, [onScreen]): an addressee that
 *   handled the message posted nothing under this identity, and one the user dismissed must not come back. It is silent
 *   (the user was alerted by the fallback), and nothing is posted when the sealed content has neither a title nor a body
 *   (the fallback stays as it is).
 */
internal class LateFcmDelivery(
    private val emitUpdate: (data: Map<String, String>, title: String?, body: String?) -> Unit,
    private val otpHint: (messageId: String) -> Unit,
    private val onScreen: (messageId: String) -> Boolean,
    private val repost: (title: String?, body: String?, data: Map<String, String>, messageId: String) -> Unit,
) {
    fun deliver(opened: E2eeNormalized.Opened, messageId: String) {
        if (OtpHint.isOtp(opened.data)) {
            if (OtpHint.isVerifiedOtp(opened.data)) OtpHint.messageId(opened.data)?.let(otpHint)
            return
        }
        val generation = IdentityEpoch.current()
        val data = OtpHint.withoutCode(opened.data)
        emitUpdate(data, opened.title, opened.body)
        if ((opened.title != null || opened.body != null) && messageId.isNotEmpty()) {
            IdentityEpoch.commit(generation) {
                if (onScreen(messageId)) repost(opened.title, opened.body, data, messageId)
            }
        }
    }
}
