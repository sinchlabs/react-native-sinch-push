package com.sinchpush.e2ee

import com.google.crypto.tink.HybridEncrypt
import com.google.crypto.tink.hybrid.HpkeParameters
import com.google.crypto.tink.hybrid.HpkePublicKey
import com.google.crypto.tink.hybrid.HybridConfig
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.util.Bytes
import com.sinchpush.socket.DecryptResult
import com.sinchpush.socket.InstallationIdCipher
import java.io.ByteArrayOutputStream
import java.security.MessageDigest

/** A test-only sealer: stock Tink HPKE, the E5 header and the E6 `info`, for round trips and forged contents. */
internal object TestSealer {
    fun seal(
        publicKey: ByteArray,
        appId: String,
        installationId: String,
        sid: String,
        plaintext: ByteArray,
        /** Written into the envelope header; defaults to the kid of [publicKey]. */
        headerKid: ByteArray = E2eeHpke.kid(publicKey),
        /** What `info` binds; defaults to the header written. */
        infoHeader: ByteArray? = null,
    ): String {
        HybridConfig.register()
        val header = ByteArrayOutputStream().apply {
            write(1); write(1); write(headerKid); write(sid.length); write(sid.toByteArray(Charsets.US_ASCII))
        }.toByteArray()
        val params = HpkeParameters.builder().setVariant(HpkeParameters.Variant.NO_PREFIX)
            .setKemId(HpkeParameters.KemId.DHKEM_X25519_HKDF_SHA256)
            .setKdfId(HpkeParameters.KdfId.HKDF_SHA256)
            .setAeadId(HpkeParameters.AeadId.CHACHA20_POLY1305).build()
        val key = HpkePublicKey.create(params, Bytes.copyFrom(publicKey), null)
        val handle = KeysetHandle.newBuilder().addEntry(KeysetHandle.importKey(key).withFixedId(0).makePrimary()).build()
        val encrypt = handle.getPrimitive(HybridEncrypt::class.java)
        val encAndCt = encrypt.encrypt(plaintext, E2eeInfo.build(appId, installationId, infoHeader ?: header))
        return Base64Url.encode(header + encAndCt)
    }
}

/** Hand-built `SealedContent` bytes, including the ones a stock encoder would never write. */
internal object Proto {
    fun varint(value: Long): ByteArray {
        val out = ByteArrayOutputStream()
        var v = value
        while (true) {
            if (v ushr 7 == 0L) { out.write(v.toInt()); break }
            out.write((v and 0x7F).toInt() or 0x80)
            v = v ushr 7
        }
        return out.toByteArray()
    }

    fun tag(field: Int, wireType: Int): ByteArray = varint((field.toLong() shl 3) or wireType.toLong())

    fun len(field: Int, payload: ByteArray): ByteArray = tag(field, 2) + varint(payload.size.toLong()) + payload

    fun string(field: Int, value: String): ByteArray = len(field, value.toByteArray(Charsets.UTF_8))

    fun int64(field: Int, value: Long): ByteArray = tag(field, 0) + varint(value)

    fun entry(key: String?, value: String?): ByteArray =
        len(4, (key?.let { string(1, it) } ?: ByteArray(0)) + (value?.let { string(2, it) } ?: ByteArray(0)))

    fun content(
        title: String = "",
        body: String = "",
        imageUrl: String = "",
        metadata: Map<String, String> = emptyMap(),
        sealedAt: Long,
    ): ByteArray {
        var out = ByteArray(0)
        if (title.isNotEmpty()) out += string(1, title)
        if (body.isNotEmpty()) out += string(2, body)
        if (imageUrl.isNotEmpty()) out += string(3, imageUrl)
        for ((k, v) in metadata) out += entry(k, v)
        return out + int64(5, sealedAt)
    }
}

/** A key generator that is deterministic, so a test can name the keys it expects. */
internal class CountingKeys {
    private var counter = 0
    fun next(): ByteArray = MessageDigest.getInstance("SHA-256").digest("test-key-${counter++}".toByteArray())
}

internal class FakeRecordStorage(
    var read: E2eeStorageRead = E2eeStorageRead.Empty,
    var canWrite: Boolean = true,
) : E2eeRecordStorage {
    var stored: List<E2eeKeyRecord>? = null
    var deletes = 0
    var writes = 0

    /** How many times the store asked for the records (each is a Keystore unwrap in production). */
    var reads = 0

    override fun read(): E2eeStorageRead {
        reads++
        return when (val forced = read) {
            is E2eeStorageRead.Unavailable, is E2eeStorageRead.Unreadable -> forced
            else -> stored?.let { E2eeStorageRead.Records(it) } ?: E2eeStorageRead.Empty
        }
    }

    override fun write(records: List<E2eeKeyRecord>): Boolean {
        if (!canWrite) return false
        writes++
        stored = records
        read = E2eeStorageRead.Empty // back to "whatever was stored"
        return true
    }

    override fun delete() {
        deletes++
        stored = null
    }
}

internal class FakeMarkerStorage(var markers: E2eeMarkers = E2eeMarkers()) : E2eeMarkerStorage {
    override fun read(): E2eeMarkers = markers
    override fun write(markers: E2eeMarkers) { this.markers = markers }
}

internal class FakeEncStorage(var entries: List<String> = emptyList()) : E2eeEncStorage {
    var saves = 0
    override fun load(): List<String> = entries
    override fun save(entries: List<String>) { this.entries = entries; saves++ }
    override fun delete() { entries = emptyList() }
}

/** A cipher that round-trips and fails the way the Keystore does. */
internal class FakeCipher(var read: String = "ok", var canEncrypt: Boolean = true) : InstallationIdCipher {
    /** The `expectNoKey` argument of the last [encrypt] (the R2 guard). */
    var lastExpectNoKey = false

    override fun encrypt(plaintext: String, expectNoKey: Boolean): String? {
        lastExpectNoKey = expectNoKey
        return if (canEncrypt) "enc($plaintext)" else null
    }

    override fun decrypt(payload: String): DecryptResult = when (read) {
        "ok" -> if (payload.startsWith("enc(") && payload.endsWith(")")) {
            DecryptResult.Ok(payload.removePrefix("enc(").removeSuffix(")"))
        } else {
            DecryptResult.Undecryptable
        }
        "undecryptable" -> DecryptResult.Undecryptable
        "missing" -> DecryptResult.KeyMissing
        else -> DecryptResult.Unavailable
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The shared rig of the Android flow tests (FCM handler, relay client, foreground retry): the real key store, opener,
// normaliser, failure ledger, retry set and fetcher over in-memory storage, a fake HTTP for the fetch and an executor
// that only runs when a test says so (so "the fetch is not on the socket thread" is observable).
// ---------------------------------------------------------------------------------------------------------------

internal class FakeTextStore : E2eeTextStore {
    val map = mutableMapOf<String, String>()
    override fun read(key: String): String? = map[key]
    override fun write(key: String, value: String?): Boolean {
        if (value == null) map.remove(key) else map[key] = value
        return true
    }
}

internal class QueueExecutor : java.util.concurrent.Executor {
    val queue = ArrayDeque<Runnable>()
    override fun execute(command: Runnable) { queue.addLast(command) }
    fun runAll() { while (queue.isNotEmpty()) queue.removeFirst().run() }
}

internal class FakeHttp : com.sinchpush.socket.ReportHttp {
    class Call(val url: java.net.URL, val headers: Map<String, String>, val body: ByteArray)

    val calls = mutableListOf<Call>()
    var respond: (Call) -> com.sinchpush.socket.ReportHttpResponse? = { null }
    var onCall: () -> Unit = {}

    override fun post(url: java.net.URL, headers: Map<String, String>, body: ByteArray, timeoutMs: Int): com.sinchpush.socket.ReportHttpResponse? {
        val call = Call(url, headers, body)
        calls.add(call)
        onCall()
        return respond(call)
    }
}

/** gRPC-web answers of `GetSealedMessage`. */
internal object Grpc {
    fun ok(envelopeBytes: ByteArray): com.sinchpush.socket.ReportHttpResponse {
        val message = ByteArrayOutputStream().apply {
            write(0x0A); write(Proto.varint(envelopeBytes.size.toLong())); write(envelopeBytes)
        }.toByteArray()
        return frames(message, 0)
    }

    fun frames(message: ByteArray?, status: Int): com.sinchpush.socket.ReportHttpResponse {
        val out = ByteArrayOutputStream()
        if (message != null) {
            out.write(0); out.write(byteArrayOf(0, 0, (message.size shr 8).toByte(), message.size.toByte()))
            out.write(message)
        }
        val trailer = "grpc-status: $status\r\n".toByteArray()
        out.write(0x80); out.write(byteArrayOf(0, 0, 0, trailer.size.toByte())); out.write(trailer)
        return com.sinchpush.socket.ReportHttpResponse(200, "application/grpc-web+proto", null, out.toByteArray())
    }
}

internal class E2eeRig(
    val capable: Boolean = true,
    register: Boolean = true,
    val installation: String = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8",
) {
    /** Epoch seconds; the retry set and the opener read it. */
    var now = 1_800_000_000L

    /** The key store's record-cache clock (A3), in milliseconds. */
    var monotonicMs = 0L

    val http = FakeHttp()
    val executor = QueueExecutor()
    val texts = FakeTextStore()
    val encStorage = FakeEncStorage()
    val seenEnc = E2eeSeenSet(encStorage)
    val flagStorage = object : E2eeResubscribeFlag.Storage {
        var pending = false
        var last = 0L
        override fun read() = pending to last
        override fun write(pending: Boolean, lastSetAtSeconds: Long) { this.pending = pending; last = lastSetAtSeconds }
    }
    val ledger = E2eeFailureLedger(texts)
    val retry = E2eeFetchRetry(texts, FakeCipher(), nowMs = { now * 1000 })
    private val counting = CountingKeys()
    val recordStorage = FakeRecordStorage()
    val keyStore = E2eeKeyStore(
        storage = recordStorage,
        markers = FakeMarkerStorage(),
        nowSeconds = { now },
        installationId = { installation },
        capable = { capable },
        generatePrivateKey = counting::next,
        onWipe = {
            seenEnc.clear()
            ledger.clear()
            retry.clear()
            flagStorage.write(false, 0)
        },
        neededKids = { com.sinchpush.socket.SinchPushSocketStore.sealedKids() },
        monotonicMs = { monotonicMs },
    )
    val opener = E2eeOpener(keyStore::heldKeys, { now }, { installation }, ownsKeys = true)
    val support = E2eeSupport(
        keyStore = keyStore,
        normalizer = E2eeNormalizer(opener, seenEnc),
        fetcher = E2eeFetcher({ "https://push.test" }, http, nowMs = { now * 1000 }, sleep = {}),
        ledger = ledger,
        retry = retry,
        resubscribe = E2eeResubscribeFlag(flagStorage, { now }),
        fetchExecutor = executor,
        capable = { capable },
    )

    lateinit var publicKey: ByteArray
    lateinit var kid: String

    init {
        IdentityEpoch.resetForTesting()
        com.sinchpush.socket.SinchPushSocketStore.clear()
        com.sinchpush.socket.SinchPushSocketStore.reopenWith(support::reopen)
        if (register && capable) registerKey() else keyStore.bindIdentity("app", "user")
    }

    /** bind, offer and confirm a key, as the JS side does on a Subscribe. */
    fun registerKey() {
        keyStore.bindIdentity("app", "user")
        val key = keyStore.getKey("app") as E2eeKeyOffer.Key
        keyStore.confirmKey(key.keyId)
        publicKey = key.publicKey
        kid = key.keyId
    }

    fun seal(
        title: String = "Sealed title",
        body: String = "Sealed body",
        metadata: Map<String, String> = emptyMap(),
        sid: String = "sid-1",
        sealedAt: Long = now,
    ): String = TestSealer.seal(
        publicKey, "app", installation, sid, Proto.content(title = title, body = body, metadata = metadata, sealedAt = sealedAt),
    )

    fun binary(text: String): ByteArray = Base64Url.decode(text)!!

    /** The fetch answers [envelope] (bytes of the binary envelope), or fails like a dead network when it is `null`. */
    fun fetchAnswers(envelope: (() -> String?)?) {
        http.respond = { envelope?.invoke()?.let { Grpc.ok(binary(it)) } }
    }

    fun release() {
        com.sinchpush.socket.SinchPushSocketStore.reopenWith(null)
        com.sinchpush.socket.SinchPushSocketStore.clear()
        IdentityEpoch.resetForTesting()
    }
}
