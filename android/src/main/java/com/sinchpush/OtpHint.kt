package com.sinchpush

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences

/**
 * An OTP push or relay message is only a hint (`sinch.push.kind=otp` plus
 * `sinch.push.message_id`): JS fetches the request from the server. Native reads
 * nothing else from it, and `sinch.push.otp.code` never leaves the payload.
 */
internal object OtpHint {
    const val KIND_KEY = "sinch.push.kind"
    const val MESSAGE_ID_KEY = "sinch.push.message_id"
    const val KIND_OTP = "otp"
    const val OWNER_KEY = "owner"
    const val OWNER_SINCH = "sinch"
    const val SUBSCRIBER_ID_KEY = "sinch.push.subscriber_id"

    /** The code of an OTP push. It stays in the payload: never in JS data, a notification's extras or a store. */
    const val CODE_KEY = "sinch.push.otp.code"

    /** The extra an SDK-posted OTP notification carries, so a tap can hint JS. */
    const val EXTRA_REQUEST_ID = "sinch.push.otp.request_id"

    /** The only keys a generic notification reads from the data (title/body fallbacks, tap id). */
    private val NOTIFICATION_KEYS = listOf(
        KIND_KEY, MESSAGE_ID_KEY, "title", "sinch_title", "body", "text", "message",
    )

    fun isOtp(data: Map<String, String>): Boolean = data[KIND_KEY] == KIND_OTP

    /**
     * The P1 envelope of an OTP push: `owner=sinch`, a non-empty subscriber id, kind `otp` and a
     * non-empty message id. Only a verified message gets OTP presentation, dedupe, banner
     * suppression or a delivery report; anything else that says `kind=otp` at most hints a list.
     */
    fun isVerifiedOtp(data: Map<String, String>): Boolean =
        isOtp(data) &&
            data[OWNER_KEY] == OWNER_SINCH &&
            !data[SUBSCRIBER_ID_KEY].isNullOrEmpty() &&
            !data[MESSAGE_ID_KEY].isNullOrEmpty()

    /** The message id of an OTP payload; null when it is not OTP or names no id (dropped). */
    fun messageId(data: Map<String, String>): String? =
        if (isOtp(data)) data[MESSAGE_ID_KEY]?.takeIf { it.isNotEmpty() } else null

    /**
     * [data] without `sinch.push.otp.code`: the same instance when it has none. Every path that is not the OTP hint
     * goes through it (K4), so a sealed content whose metadata carries the key cannot smuggle a code past the OTP rule.
     */
    fun withoutCode(data: Map<String, String>): Map<String, String> =
        if (CODE_KEY in data) data.filterKeys { it != CODE_KEY } else data

    /** The data for the generic notification: whitelisted keys only, never the code. */
    fun forNotification(data: Map<String, String>): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for (k in NOTIFICATION_KEYS) data[k]?.let { out[k] = it }
        return out
    }

    /** The message id a tap carries: the SDK notification's extra, or a system-shown FCM notification's extras. */
    fun messageIdFromIntent(intent: Intent?): String? =
        if (intent == null) null else messageIdFromExtras(intent::getStringExtra)

    internal fun messageIdFromExtras(extra: (String) -> String?): String? {
        extra(EXTRA_REQUEST_ID)?.takeIf { it.isNotEmpty() }?.let { return it }
        if (extra(KIND_KEY) != KIND_OTP) return null
        return extra(MESSAGE_ID_KEY)?.takeIf { it.isNotEmpty() }
    }
}

/** S7: hands the cold-start launch intent's OTP id out once, then forgets it. */
internal class LaunchOtpHint {
    private var consumed = false

    /**
     * [read] returns the id on the launch intent; [clear] removes the OTP extras from it, only once
     * the launch is recognized as an OTP one (N1: a host's own launch extras are left alone).
     */
    @Synchronized
    fun consume(read: () -> String?, clear: () -> Unit): String? {
        if (consumed) return null
        consumed = true
        val id = read() ?: return null
        runCatching(clear)
        return id
    }
}

/**
 * S9: the previous OTP build kept request state on the device. Deletes it, keeping the template
 * cache: the ledger file `noBackupFilesDir/sinch-push/otp-ledger.json`, the result outbox
 * `noBackupFilesDir/sinch-push/otp-results.json` (plus `.tmp` files), and the legacy `ledger` key
 * in prefs `sinch_push_otp`. Best effort, never throws, logs nothing.
 */
internal object LegacyOtpCleanup {
    val FILE_NAMES = listOf("otp-ledger.json", "otp-results.json")
    const val LEGACY_PREFS_KEY = "ledger"
    private const val DIR = "sinch-push"

    fun run(context: Context) {
        runCatching {
            val app = context.applicationContext
            deleteFiles(java.io.File(app.noBackupFilesDir, DIR))
            removePrefsKeys(app.getSharedPreferences("sinch_push_otp", Context.MODE_PRIVATE))
        }
    }

    internal fun deleteFiles(dir: java.io.File) {
        for (name in FILE_NAMES) {
            runCatching { java.io.File(dir, name).delete() }
            runCatching { java.io.File(dir, "$name.tmp").delete() }
        }
    }

    internal fun removePrefsKeys(prefs: SharedPreferences) {
        runCatching {
            if (prefs.contains(LEGACY_PREFS_KEY)) prefs.edit().remove(LEGACY_PREFS_KEY).commit()
        }
    }
}

/** The OTP template cache: one opaque JS string, in the same preferences file and key as always. */
internal class OtpTemplateStore(private val prefs: SharedPreferences) {
    fun read(): String? = prefs.getString(KEY, null)

    fun write(value: String?) {
        val editor = prefs.edit()
        if (value == null) editor.remove(KEY) else editor.putString(KEY, value)
        editor.commit()
    }

    companion object {
        private const val PREFS = "sinch_push_otp"
        private const val KEY = "template_cache"

        fun of(context: Context) =
            OtpTemplateStore(context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE))
    }
}
