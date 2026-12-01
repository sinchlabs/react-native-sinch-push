package com.sinchpush.e2ee

import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import com.sinchpush.BuildConfig
import com.sinchpush.LateFcmDelivery
import com.sinchpush.SinchPushEmitter
import com.sinchpush.SinchPushNotifications
import com.sinchpush.socket.AndroidKeyStoreInstallationIdCipher
import com.sinchpush.socket.FileReportSessionStore
import com.sinchpush.socket.InstallationIdStore
import com.sinchpush.socket.SinchNotificationIdentity
import com.sinchpush.socket.SinchPushSocketController
import com.sinchpush.socket.SinchPushSocketStore
import java.io.File

/**
 * The process-wide E2EE state, built once from a `Context`: key store, `enc` set, failure ledger, retry set,
 * re-subscribe flag and fetcher (R4). Every Android entry point (FCM service, relay client, the
 * bridge) reaches the same [E2eeSupport] through [get], so they share one key store lock and one set.
 *
 * Files live in `noBackupFilesDir` (n3): excluded from backup and device transfer, so a restored copy
 * never meets a Keystore key that did not come along. The keys are wrapped by the existing Keystore
 * AES-GCM cipher under the alias [WRAP_ALIAS], the retry set's tokens under [RETRY_ALIAS]; API 21-22 have
 * none, so on them the writes fail and the install registers no key (K8).
 */
internal object E2eeRuntime {
    private const val TAG = "SinchPushE2ee"

    /** The Keystore alias that wraps the key records. */
    const val WRAP_ALIAS = "com.sinch.push.e2ee.wrap"

    /** The alias that wraps the retry set: never the key record's (R8). */
    const val RETRY_ALIAS = "com.sinch.push.e2ee.retry"

    @Volatile private var instance: E2eeSupport? = null

    fun get(context: Context): E2eeSupport =
        instance ?: synchronized(this) { instance ?: build(context.applicationContext).also { instance = it } }

    /** Test seam: install [support] (or clear with null). */
    fun setForTesting(support: E2eeSupport?) {
        synchronized(this) { instance = support }
    }

    /** One service that answers the `MESSAGING_EVENT` action, as `queryIntentServices` lists it. */
    internal class MessagingService(val className: String, val priority: Int)

    const val MESSAGING_EVENT_ACTION = "com.google.firebase.MESSAGING_EVENT"
    const val FIREBASE_MESSAGING_CLASS = "com.google.firebase.messaging.FirebaseMessagingService"
    const val FORWARDING_SERVICE_CLASS = "com.sinchpush.SinchPushFirebaseMessagingService"

    /**
     * K8 / K5 on Android, as a pure function: the build compiled the library's FCM service in
     * (`SinchPush_firebaseMessaging` is not `none`), the Keystore can hold an AES key (API 23+), the host
     * ships firebase-messaging, **and** the library's service is the one the system hands a push to: first in
     * the list of `MESSAGING_EVENT` services and strictly ahead of every other one. A host service that
     * outranks or ties it (the host's own `FirebaseMessagingService` at the same or a higher priority) would
     * receive the push instead, so no key is registered for a device that could not decrypt in the background.
     */
    internal fun isCapable(
        sdkInt: Int,
        fcmAvailable: Boolean,
        firebaseMessagingPresent: Boolean,
        services: List<MessagingService>,
        decryptAvailable: () -> Boolean = E2eeHpke::canDecrypt,
    ): Boolean {
        if (!fcmAvailable || sdkInt < Build.VERSION_CODES.M || !firebaseMessagingPresent) return false
        val first = services.firstOrNull() ?: return false
        if (first.className != FORWARDING_SERVICE_CLASS) return false
        return services.drop(1).none { it.priority >= first.priority } && decryptAvailable()
    }

    /** The answer for this process (the manifest does not change while it runs). */
    @Volatile private var capableCache: Boolean? = null

    fun capable(context: Context): Boolean =
        capableCache ?: synchronized(this) {
            capableCache ?: isCapable(
                sdkInt = Build.VERSION.SDK_INT,
                fcmAvailable = BuildConfig.FCM_AVAILABLE,
                firebaseMessagingPresent = firebaseMessagingPresent(context),
                services = messagingServices(context),
            ).also { capableCache = it }
        }

    /** Test seam: forget the cached answer. */
    internal fun resetCapableForTesting() {
        synchronized(this) { capableCache = null }
    }

    private fun firebaseMessagingPresent(context: Context): Boolean =
        try {
            Class.forName(FIREBASE_MESSAGING_CLASS, false, context.classLoader)
            true
        } catch (_: Throwable) {
            false
        }

    /** Highest priority first: `queryIntentServices` sorts that way. */
    private fun messagingServices(context: Context): List<MessagingService> =
        try {
            val intent = Intent(MESSAGING_EVENT_ACTION).setPackage(context.packageName)
            context.packageManager.queryIntentServices(intent, 0).map {
                MessagingService(it.serviceInfo.name, it.priority)
            }
        } catch (_: Throwable) {
            emptyList()
        }

    private fun build(context: Context): E2eeSupport {
        val dir = File(context.noBackupFilesDir, "sinch-e2ee").also { it.mkdirs() }
        val cipher = AndroidKeyStoreInstallationIdCipher(WRAP_ALIAS)
        // Its own Keystore key (R8): minting one for the retry set must never touch the key record's.
        val retryCipher = AndroidKeyStoreInstallationIdCipher(RETRY_ALIAS)
        val installation = InstallationIdStore.get(context)
        val texts = FileE2eeTextStore(dir)
        // An earlier build kept the fetch ledger in its own encrypted file; the retry set replaces it.
        File(dir, "e2ee-ledger.bin").delete()
        val seen = E2eeSeenSet(FileE2eeEncStorage(File(dir, "e2ee-seen.txt")))
        val ledger = E2eeFailureLedger(texts)
        val retry = E2eeFetchRetry(texts, retryCipher)
        val resubscribe = E2eeResubscribeFlag(FileResubscribeStorage(File(dir, "e2ee-resubscribe.txt")), ::nowSeconds)
        val installationId = {
            try {
                installation.installationId()
            } catch (e: Exception) {
                null
            }
        }
        val keyStore = E2eeKeyStore(
            storage = KeystoreE2eeRecordStorage(File(dir, "e2ee-keys.bin"), cipher),
            markers = FileE2eeMarkerStorage(File(dir, "e2ee-markers.txt")),
            nowSeconds = ::nowSeconds,
            installationId = installationId,
            capable = { capable(context) },
            // Another user, a withdraw or a logout: nothing sealed for the previous key stays, and a result
            // still on its way for it is dropped (S6).
            onWipe = {
                SinchPushNotifications.cancelRetired(context)
                seen.clear()
                ledger.clear()
                retry.clear()
                resubscribe.reset()
                SinchPushSocketStore.clearSealed()
            },
            // A stored sealed message keeps the key it is sealed to (R3-7).
            neededKids = { SinchPushSocketStore.sealedKids() },
        )
        // heldKeys hands out fresh copies of the private keys: the opener zeroes them after each use.
        val opener = E2eeOpener(
            keys = keyStore::heldKeys,
            nowSeconds = ::nowSeconds,
            installationId = installationId,
            ownsKeys = true,
        )
        val sessions = FileReportSessionStore.of(context)
        val fetcher = E2eeFetcher(baseUrl = { sessions.load()?.reportBaseURL })
        val support = E2eeSupport(
            keyStore = keyStore,
            normalizer = E2eeNormalizer(opener, seen),
            fetcher = fetcher,
            ledger = ledger,
            retry = retry,
            resubscribe = resubscribe,
            capable = { capable(context) },
            // Debug builds only: a release build writes nothing about a sealed push to logcat (A6).
            log = { line -> if (BuildConfig.DEBUG) Log.d(TAG, E2eeLogRedaction.redact(line)) },
        )
        // Late results: a hint that came over FCM updates JS and the notification; one that came over the relay
        // replaces the stored message and goes through the live client.
        val late = LateFcmDelivery(
            emitUpdate = { data, title, body -> SinchPushEmitter.onMessage(data = data, title = title, body = body, update = true) },
            otpHint = SinchPushEmitter::onOtpHint,
            onScreen = { id -> SinchNotificationIdentity.isOnScreen(context, id) },
            repost = { title, body, data, id ->
                val identity = SinchNotificationIdentity.of(id)
                SinchPushNotifications.show(
                    context, title, body, data, identity.tag, identity.id,
                    onlyAlertOnce = true, generation = IdentityEpoch.current(),
                )
            },
        )
        support.lateFcmSink = { entry, opened -> late.deliver(opened, entry.messageId) }
        support.lateRelaySink = { entry, outcome, captured ->
            SinchPushSocketController.applyLateFetch(entry.messageId, outcome, captured)
        }
        // The relay store keeps the sealed form and opens it again on every read (S2, R3-7).
        SinchPushSocketStore.reopenWith(support::reopen)
        return support
    }

    private fun nowSeconds(): Long = System.currentTimeMillis() / 1000
}

/** Two lines: `pending=0|1` and `last=<seconds>`; no secret in it. */
internal class FileResubscribeStorage(private val file: File) : E2eeResubscribeFlag.Storage {
    override fun read(): Pair<Boolean, Long> = try {
        val lines = if (file.isFile) file.readLines() else emptyList()
        val pending = "pending=1" in lines
        val last = lines.firstOrNull { it.startsWith("last=") }?.removePrefix("last=")?.toLongOrNull() ?: 0L
        pending to last
    } catch (e: java.io.IOException) {
        false to 0L
    }

    override fun write(pending: Boolean, lastSetAtSeconds: Long) {
        try {
            atomicWrite(file, "pending=${if (pending) 1 else 0}\nlast=$lastSetAtSeconds".toByteArray(Charsets.UTF_8))
        } catch (e: java.io.IOException) {
            // Best effort: a lost flag only delays the re-subscribe to the next launch.
        }
    }
}
