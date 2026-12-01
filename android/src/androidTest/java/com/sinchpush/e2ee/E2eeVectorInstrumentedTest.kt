package com.sinchpush.e2ee

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.crypto.tink.subtle.X25519
import java.security.GeneralSecurityException
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The E2EE vector file through the Android opener on a **real Android runtime** (CONTRACT E25), the
 * instrumented twin of the JVM `E2eeVectorTest`: stock Tink HPKE on the device's own providers, so an
 * API 23 emulator proves what a JVM cannot (the ChaCha20-Poly1305 and X25519 paths Tink falls back to
 * below API 28, Android's `org.json`, the shrunk and obfuscated closure when the minified build is used).
 *
 * The asset `vectors.v1.json` is a byte copy of `testdata/e2ee/vectors.v1.json` made by the Gradle task
 * `copyE2eeVectorsForAndroidTest`, which refuses a file whose SHA-256 is not the pin in
 * `testdata/e2ee/VECTORS_PIN.md`; the first test re-checks the bytes on the device. Every `cases` row,
 * every `negative` row (the low-order ones included) and every low-order point is run; the values come
 * from the file, none is hard-coded.
 *
 * Run: `cd android && ./gradlew connectedDebugAndroidTest` (a device or emulator, API 23+); build only:
 * `./gradlew assembleDebugAndroidTest`. Minified: add `-PsinchPushMinifyAndroidTest`.
 */
@RunWith(AndroidJUnit4::class)
class E2eeVectorInstrumentedTest {

    private val assets get() = InstrumentationRegistry.getInstrumentation().context.assets

    private val vectorBytes: ByteArray by lazy { assets.open("vectors.v1.json").use { it.readBytes() } }
    private val root: JSONObject by lazy { JSONObject(String(vectorBytes, Charsets.UTF_8)) }
    private val now: Long get() = root.getLong("now_unix_seconds")

    private fun rows(section: String): List<JSONObject> {
        val array: JSONArray = root.getJSONArray(section)
        return (0 until array.length()).map { array.getJSONObject(it) }
    }

    private fun key(name: String): JSONObject =
        rows("keys").firstOrNull { it.getString("name") == name } ?: error("no key named $name")

    private fun strings(row: JSONObject, name: String): List<String> {
        val array = row.getJSONArray(name)
        return (0 until array.length()).map { array.getString(it) }
    }

    private fun opener(names: List<String>, appId: String, installationId: String): E2eeOpener {
        val records = names.map { name ->
            val k = key(name)
            E2eeKeyRecord(
                kid = k.getString("kid_text"),
                sk = k.getString("sk_hex").hexToBytes(),
                state = E2eeKeyState.CURRENT,
                createdAtSeconds = 0,
                registeredAtSeconds = 0,
                appId = appId,
                installationId = installationId,
                userHash = "",
            )
        }
        return E2eeOpener(keys = { E2eeHeldKeys.Keys(records) }, nowSeconds = { now })
    }

    @Test
    fun theAssetIsTheBytesThatWerePinned() {
        val pinned = assets.open("vectors.v1.json.sha256").use { String(it.readBytes(), Charsets.UTF_8).trim() }
        val actual = MessageDigest.getInstance("SHA-256").digest(vectorBytes).toHex()
        assertEquals("vectors.v1.json is not the pinned file (testdata/e2ee/VECTORS_PIN.md)", pinned, actual)
        assertEquals(1, root.getInt("version"))
    }

    @Test
    fun suiteAndLimitsMatchTheConstantsThisCoreHardCodes() {
        val suite = root.getJSONObject("suite")
        assertEquals(E2eeEnvelope.VERSION, suite.getInt("envelope_version"))
        assertEquals(E2eeEnvelope.SUITE, suite.getInt("envelope_suite"))
        assertEquals("sinch.push.e2ee.v1", suite.getString("info_prefix"))
        val limits = root.getJSONObject("limits")
        assertEquals(E2eeOpener.MAX_ENVELOPE_AGE_SECONDS, limits.getLong("max_envelope_age_seconds"))
        assertEquals(E2eeSealedContentReader.MAX_PLAINTEXT_BYTES.toLong(), limits.getLong("max_plaintext_bytes"))
        assertEquals(E2eeEnvelope.MAX_SID.toLong(), limits.getLong("max_sid_len"))
    }

    @Test
    fun everyKeyDerivesItsPublicKeyAndKeyId() {
        assertTrue(rows("keys").isNotEmpty())
        for (k in rows("keys")) {
            val pk = E2eeHpke.publicKey(k.getString("sk_hex").hexToBytes())
            assertEquals(k.getString("name"), k.getString("pk_hex"), pk.toHex())
            val kid = E2eeHpke.kid(pk)
            assertEquals(k.getString("name"), k.getString("kid_hex"), kid.toHex())
            assertEquals(k.getString("name"), k.getString("kid_text"), Base64Url.encode(kid))
        }
        for (row in rows("kid_cases")) {
            val kid = MessageDigest.getInstance("SHA-256").digest(row.getString("pk_hex").hexToBytes()).copyOf(8)
            assertEquals(row.getString("kid_hex"), kid.toHex())
            assertEquals(row.getString("kid_text"), Base64Url.encode(kid))
        }
        val a2 = root.getJSONObject("rfc9180_a2")
        assertEquals(a2.getString("pk_rm_hex"), E2eeHpke.publicKey(a2.getString("sk_rm_hex").hexToBytes()).toHex())
        assertEquals(a2.getString("pk_em_hex"), E2eeHpke.publicKey(a2.getString("sk_em_hex").hexToBytes()).toHex())
    }

    @Test
    fun everyCaseOpensToItsExactContent() {
        val cases = rows("cases")
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val name = case.getString("name")
            val appId = case.getString("app_id")
            val installationId = case.getString("installation_id")
            val recipient = key(case.getString("recipient"))

            val envelope = E2eeEnvelope.parse(case.getString("envelope_text"))
            assertEquals("$name envelope bytes", case.getString("envelope_hex"), Base64Url.decode(case.getString("envelope_text"))!!.toHex())
            assertEquals("$name enc", case.getString("enc_hex"), envelope.enc.toHex())
            assertEquals("$name sid", case.getString("sid"), envelope.sid)
            assertEquals("$name info", case.getString("info_hex"), E2eeInfo.build(appId, installationId, envelope.header).toHex())
            assertEquals("$name aad", "", case.getString("aad_hex"))

            val plaintext = E2eeHpke.open(
                recipient.getString("sk_hex").hexToBytes(), envelope.enc, envelope.ciphertext, case.getString("info_hex").hexToBytes(),
            )
            assertEquals("$name plaintext", case.getString("content_proto_hex"), plaintext.toHex())

            val opened = opener(listOf(case.getString("recipient")), appId, installationId).open(case.getString("envelope_text"))
            val expected = case.getJSONObject("content")
            assertEquals("$name title", expected.getString("title"), opened.content.title)
            assertEquals("$name body", expected.getString("body"), opened.content.body)
            assertEquals("$name image_url", expected.getString("image_url"), opened.content.imageUrl)
            assertEquals("$name sealed_at", expected.getLong("sealed_at_unix_seconds"), opened.content.sealedAtUnixSeconds)
            val metadata = expected.getJSONObject("metadata")
            val expectedMetadata = metadata.keys().asSequence().associateWith { metadata.getString(it) }
            assertEquals("$name metadata", expectedMetadata, opened.content.metadata)
            assertEquals("$name kid", recipient.getString("kid_text"), opened.kid)
        }
    }

    @Test
    fun everyNegativeRowGivesExactlyItsCode() {
        val rows = rows("negative")
        assertTrue(rows.isNotEmpty())
        val failures = ArrayList<String>()
        for (row in rows) {
            val opener = opener(strings(row, "keys_held"), row.getString("app_id"), row.getString("installation_id"))
            val expected = row.getString("expect")
            val actual = try {
                opener.open(row.getString("envelope_text"))
                "ok"
            } catch (e: E2eeException) {
                e.code.wire
            }
            if (actual != expected) failures += "${row.getString("name")}: expected $expected, got $actual"
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test
    fun everyLowOrderPointAndRowIsRefusedByTheLibraryItself() {
        val points = rows("low_order_points")
        assertEquals("the deny list is the 7 points of F2", 7, points.size)
        val negative = rows("negative")
        for (point in points) {
            val name = point.getString("name")
            // Straight at X25519: the all-zero shared secret must be refused (Android has no deny list of its own).
            try {
                X25519.computeSharedSecret(key("dev1").getString("sk_hex").hexToBytes(), point.getString("u_hex").hexToBytes())
                fail("X25519 accepted $name")
            } catch (e: GeneralSecurityException) {
                // expected
            }
            // And through HPKE, for the plain row and the bit-255 row.
            for (rowName in listOf("enc_$name", "enc_${name}_hibit")) {
                val row = negative.first { it.getString("name") == rowName }
                assertEquals("decrypt_failed", row.getString("expect"))
                val envelope = E2eeEnvelope.parse(row.getString("envelope_text"))
                val recipient = key(strings(row, "keys_held").single())
                try {
                    E2eeHpke.open(
                        recipient.getString("sk_hex").hexToBytes(),
                        envelope.enc,
                        envelope.ciphertext,
                        E2eeInfo.build(row.getString("app_id"), row.getString("installation_id"), envelope.header),
                    )
                    fail("HPKE opened $rowName")
                } catch (e: E2eeException) {
                    assertEquals(rowName, E2eeCode.DECRYPT_FAILED, e.code)
                }
            }
        }
    }

    @Test
    fun infoCasesBuildTheExactInfoBytes() {
        assertTrue(rows("info_cases").isNotEmpty())
        for (row in rows("info_cases")) {
            val info = E2eeInfo.build(row.getString("app_id"), row.getString("installation_id"), row.getString("header_hex").hexToBytes())
            assertEquals(row.getString("name"), row.getString("info_hex"), info.toHex())
        }
    }

    @Test
    fun aRoundTripThroughTheLibraryOpensOnThisRuntime() {
        // A fresh key and a sealed push built the way a sealer builds it, then opened by the opener.
        val sk = E2eeHpke.generatePrivateKey()
        val pk = E2eeHpke.publicKey(sk)
        val kid = Base64Url.encode(E2eeHpke.kid(pk))
        val installation = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8"
        val record = E2eeKeyRecord(kid, sk, E2eeKeyState.CURRENT, 0, 0, "app", installation, "")
        val plaintext = Proto.content("Hello", "World", sealedAt = 1_000)
        val text = Sealer.seal(pk, "app", installation, "sid-1", plaintext)
        val opened = E2eeOpener({ E2eeHeldKeys.Keys(listOf(record)) }, { 1_000 }).open(text)
        assertEquals("Hello", opened.content.title)
        assertEquals("World", opened.content.body)
    }
}

private fun String.hexToBytes(): ByteArray {
    require(length % 2 == 0) { "odd hex length" }
    return ByteArray(length / 2) { i -> (Character.digit(this[2 * i], 16) shl 4 or Character.digit(this[2 * i + 1], 16)).toByte() }
}

private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** Just enough protobuf to write one `SealedContent` (title 1, body 2, sealed_at 5). */
private object Proto {
    private fun varint(value: Long): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        var v = value
        while (true) {
            if (v ushr 7 == 0L) { out.write(v.toInt()); break }
            out.write((v and 0x7F).toInt() or 0x80)
            v = v ushr 7
        }
        return out.toByteArray()
    }

    private fun string(field: Int, value: String): ByteArray {
        val bytes = value.toByteArray(Charsets.UTF_8)
        return varint((field.toLong() shl 3) or 2) + varint(bytes.size.toLong()) + bytes
    }

    fun content(title: String, body: String, sealedAt: Long): ByteArray =
        string(1, title) + string(2, body) + varint((5L shl 3) or 0) + varint(sealedAt)
}

/** A sealer for the round trip: Tink `HybridEncrypt`, the E5 header and the E6 `info`. */
private object Sealer {
    fun seal(publicKey: ByteArray, appId: String, installationId: String, sid: String, plaintext: ByteArray): String {
        com.google.crypto.tink.hybrid.HybridConfig.register()
        val kid = E2eeHpke.kid(publicKey)
        val header = byteArrayOf(1, 1) + kid + byteArrayOf(sid.length.toByte()) + sid.toByteArray(Charsets.US_ASCII)
        val params = com.google.crypto.tink.hybrid.HpkeParameters.builder()
            .setVariant(com.google.crypto.tink.hybrid.HpkeParameters.Variant.NO_PREFIX)
            .setKemId(com.google.crypto.tink.hybrid.HpkeParameters.KemId.DHKEM_X25519_HKDF_SHA256)
            .setKdfId(com.google.crypto.tink.hybrid.HpkeParameters.KdfId.HKDF_SHA256)
            .setAeadId(com.google.crypto.tink.hybrid.HpkeParameters.AeadId.CHACHA20_POLY1305)
            .build()
        val key = com.google.crypto.tink.hybrid.HpkePublicKey.create(params, com.google.crypto.tink.util.Bytes.copyFrom(publicKey), null)
        val handle = com.google.crypto.tink.KeysetHandle.newBuilder()
            .addEntry(com.google.crypto.tink.KeysetHandle.importKey(key).withFixedId(0).makePrimary())
            .build()
        val encrypt = handle.getPrimitive(com.google.crypto.tink.HybridEncrypt::class.java)
        return Base64Url.encode(header + encrypt.encrypt(plaintext, E2eeInfo.build(appId, installationId, header)))
    }
}
