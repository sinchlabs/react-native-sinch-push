package com.sinchpush.e2ee

import com.google.crypto.tink.subtle.X25519
import com.sinchpush.socket.jsonObject
import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * Every section of `vectors.v1.json` through the Android opener (stock Tink HPKE), the whole file
 * (CONTRACT E25, part 4 section 2.7): the keys and key ids, every `cases` row to its exact content,
 * every `negative` row to its exact code, the `info` bytes (header included) and the empty AAD, the
 * low-order `enc` rows (Android has no deny list: Tink must refuse them, spike A0 / R0(c)), the proto
 * edge and proto map rows, the budgets and the RFC 9180 A.2 material.
 *
 * Android's HPKE API takes no AAD, so RFC 9180 A.2's own ciphertexts (which carry the AAD `Count-N`)
 * cannot be opened here; the `a2_derived` case runs instead, and A.2's keys are cross-checked below.
 */
class E2eeVectorTest {

    private val now get() = E2eeVectors.nowSeconds

    private fun holder(names: List<String>, appId: String, installationId: String): E2eeOpener {
        val records = names.map { name ->
            val key = E2eeVectors.key(name)
            E2eeKeyRecord(
                kid = key.str("kid_text"),
                sk = key.str("sk_hex").hexToBytes(),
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
    fun suiteAndLimitsMatchTheConstantsThisCoreHardCodes() {
        assertEquals(1L, E2eeVectors.root["version"])
        val suite = E2eeVectors.obj("suite")
        assertEquals(E2eeEnvelope.VERSION.toLong(), suite["envelope_version"])
        assertEquals(E2eeEnvelope.SUITE.toLong(), suite["envelope_suite"])
        assertEquals(0x0020L, suite["kem_id"])
        assertEquals(0x0001L, suite["kdf_id"])
        assertEquals(0x0003L, suite["aead_id"])
        assertEquals("sinch.push.e2ee.v1", suite["info_prefix"])
        val limits = E2eeVectors.obj("limits")
        assertEquals(E2eeOpener.MAX_ENVELOPE_AGE_SECONDS, limits["max_envelope_age_seconds"])
        assertEquals(E2eeSealedContentReader.MAX_PLAINTEXT_BYTES.toLong(), limits["max_plaintext_bytes"])
        assertEquals(32891, E2eeEnvelope.MAX_BINARY_LENGTH) // H6: 10 + 1 + 64 + 32 + 32768 + 16
        assertEquals(3000L, limits["inline_max_envelope_chars"])
        assertEquals(128L, limits["max_app_id_bytes"])
        assertEquals(E2eeEnvelope.MAX_SID.toLong(), limits["max_sid_len"])
    }

    @Test
    fun everyKeyDerivesItsPublicKeyAndKeyId() {
        val keys = E2eeVectors.rows("keys")
        assertTrue(keys.isNotEmpty())
        for (key in keys) {
            val pk = E2eeHpke.publicKey(key.str("sk_hex").hexToBytes())
            assertEquals(key.str("name"), key.str("pk_hex"), pk.toHex())
            val kid = E2eeHpke.kid(pk)
            assertEquals(key.str("name"), key.str("kid_hex"), kid.toHex())
            assertEquals(key.str("name"), key.str("kid_text"), Base64Url.encode(kid))
        }
        for (row in E2eeVectors.rows("kid_cases")) {
            val kid = MessageDigest.getInstance("SHA-256").digest(row.str("pk_hex").hexToBytes()).copyOf(8)
            assertEquals(row.str("kid_hex"), kid.toHex())
            assertEquals(row.str("kid_text"), Base64Url.encode(kid))
        }
    }

    @Test
    fun rfc9180A2KeysAndEncMatchTheRfcMaterial() {
        val a2 = E2eeVectors.obj("rfc9180_a2")
        assertEquals(a2.str("pk_rm_hex"), E2eeHpke.publicKey(a2.str("sk_rm_hex").hexToBytes()).toHex())
        assertEquals(a2.str("pk_em_hex"), E2eeHpke.publicKey(a2.str("sk_em_hex").hexToBytes()).toHex())
        assertEquals(a2.str("enc_hex"), a2.str("pk_em_hex"))
        // The a2_recipient key of `keys` is A.2's recipient key.
        assertEquals(a2.str("sk_rm_hex"), E2eeVectors.key("a2_rm").str("sk_hex"))
    }

    @Test
    fun everyCaseOpensToItsExactContent() {
        val cases = E2eeVectors.rows("cases")
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val name = case.str("name")
            val appId = case.str("app_id")
            val installationId = case.str("installation_id")
            val opener = holder(listOf(case.str("recipient")), appId, installationId)

            val envelope = E2eeEnvelope.parse(case.str("envelope_text"))
            assertEquals("$name envelope bytes", case.str("envelope_hex"), Base64Url.decode(case.str("envelope_text"))!!.toHex())
            assertEquals("$name enc", case.str("enc_hex"), envelope.enc.toHex())
            assertEquals("$name sid", case.str("sid"), envelope.sid)
            // info (header included) byte for byte, AAD empty.
            assertEquals("$name info", case.str("info_hex"), E2eeInfo.build(appId, installationId, envelope.header).toHex())
            assertEquals("$name aad", "", case.str("aad_hex"))

            // The plaintext is the exact proto the vector records.
            val record = E2eeKeyRecord(
                case.str("recipient").let { E2eeVectors.key(it).str("kid_text") },
                E2eeVectors.key(case.str("recipient")).str("sk_hex").hexToBytes(),
                E2eeKeyState.CURRENT, 0, 0, appId, installationId, "",
            )
            val plaintext = E2eeHpke.open(record.sk, envelope.enc, envelope.ciphertext, case.str("info_hex").hexToBytes())
            assertEquals("$name plaintext", case.str("content_proto_hex"), plaintext.toHex())

            val opened = opener.open(case.str("envelope_text"))
            val expected = case["content"].jsonObject()
            assertEquals("$name title", expected.str("title"), opened.content.title)
            assertEquals("$name body", expected.str("body"), opened.content.body)
            assertEquals("$name image_url", expected.str("image_url"), opened.content.imageUrl)
            assertEquals("$name sealed_at", expected.long("sealed_at_unix_seconds"), opened.content.sealedAtUnixSeconds)
            val expectedMetadata = expected["metadata"].jsonObject().mapValues { it.value as String }
            assertEquals("$name metadata", expectedMetadata, opened.content.metadata)
            assertEquals("$name kid", E2eeVectors.key(case.str("recipient")).str("kid_text"), opened.kid)
        }
    }

    @Test
    fun everyNegativeRowGivesExactlyItsCode() {
        val rows = E2eeVectors.rows("negative")
        assertTrue(rows.isNotEmpty())
        val failures = ArrayList<String>()
        for (row in rows) {
            val name = row.str("name")
            val opener = holder(row.strings("keys_held"), row.str("app_id"), row.str("installation_id"))
            val expected = row.str("expect")
            val actual = try {
                opener.open(row.str("envelope_text"))
                "ok"
            } catch (e: E2eeException) {
                e.code.wire
            }
            if (actual != expected) failures += "$name: expected $expected, got $actual"
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test
    fun everyLowOrderRowIsRejectedByTinkItselfAndCarriesItsPointAsEnc() {
        val points = E2eeVectors.rows("low_order_points")
        assertEquals("the deny list is the 7 points of F2", 7, points.size)
        val rows = E2eeVectors.rows("negative")
        for (point in points) {
            val row = rows.first { it.str("name") == "enc_" + point.str("name") }
            assertEquals("decrypt_failed", row.str("expect"))
            val envelope = E2eeEnvelope.parse(row.str("envelope_text"))
            assertEquals(point.str("name"), point.str("u_hex"), envelope.enc.toHex())
            // Straight at the library, no opener in between: the all-zero shared secret must be refused.
            val key = E2eeVectors.key(row.strings("keys_held").single())
            try {
                E2eeHpke.open(
                    key.str("sk_hex").hexToBytes(),
                    envelope.enc,
                    envelope.ciphertext,
                    E2eeInfo.build(row.str("app_id"), row.str("installation_id"), envelope.header),
                )
                fail("Tink opened the low-order point ${point.str("name")}")
            } catch (e: E2eeException) {
                assertEquals(E2eeCode.DECRYPT_FAILED, e.code)
            }

            // The file's own `_hibit` row for this point (H3): the same point with bit 255 set in `enc`.
            val hibitRow = rows.first { it.str("name") == "enc_${point.str("name")}_hibit" }
            assertEquals("decrypt_failed", hibitRow.str("expect"))
            val hibit = E2eeEnvelope.parse(hibitRow.str("envelope_text"))
            val expectedHibit = point.str("u_hex").hexToBytes().also { it[31] = (it[31].toInt() or 0x80).toByte() }
            assertEquals("${point.str("name")} hibit enc", expectedHibit.toHex(), hibit.enc.toHex())
            try {
                E2eeHpke.open(
                    key.str("sk_hex").hexToBytes(),
                    hibit.enc,
                    hibit.ciphertext,
                    E2eeInfo.build(hibitRow.str("app_id"), hibitRow.str("installation_id"), hibit.header),
                )
                fail("Tink opened the low-order point ${point.str("name")} with bit 255 set")
            } catch (e: E2eeException) {
                assertEquals(E2eeCode.DECRYPT_FAILED, e.code)
            }
        }
        // Android has no deny list of its own, so a direct X25519 call is the evidence that the
        // refusal comes from the library: the all-zero output must throw.
        for (point in points) {
            try {
                X25519.computeSharedSecret(E2eeVectors.key("dev1").str("sk_hex").hexToBytes(), point.str("u_hex").hexToBytes())
                fail("X25519 accepted ${point.str("name")}")
            } catch (e: java.security.GeneralSecurityException) {
                // expected
            }
        }
    }

    @Test
    fun theRequiredRowsOfE25ArePresent() {
        val negative = E2eeVectors.rows("negative").map { it.str("name") }.toSet()
        val cases = E2eeVectors.rows("cases").map { it.str("name") }.toSet()
        // The low-order rows come from the file's own `low_order_points`: each point has an `enc_<name>` row
        // and an `enc_<name>_hibit` row (bit 255 set, H3).
        val lowOrderNames = E2eeVectors.rows("low_order_points").map { it.str("name") }
        assertEquals(7, lowOrderNames.size)
        val requiredNegative = listOf(
            "padded_text", "text_plus_slash", "text_newline", "truncated", "sid_len_0", "sid_len_65", "sid_bad_char",
            "text_len_mod4_1", "empty_text", "one_byte", "bad_version", "bad_suite", "no_key", "unknown_kid",
            "flipped_kid", "wrong_installation", "wrong_app", "flipped_sid", "flipped_header_in_info",
            "flipped_info_prefix", "flipped_info_separator", "malformed_content", "proto_invalid_utf8_title",
            "proto_invalid_utf8_map_value", "proto_field1_twice", "proto_field5_twice", "proto_group_start",
            "proto_group_end", "proto_length_past_end", "proto_wrong_wire_type", "stale_envelope",
            // The H3/H4 batch.
            "proto_group_balanced_unknown", "proto_invalid_utf8_map_key", "proto_field_number_too_large",
            // Batch 2 (H5, the overflow-free staleness check).
            "plaintext_32769", "stale_sealed_at_int64_min",
        ) + lowOrderNames.map { "enc_$it" } + lowOrderNames.map { "enc_${it}_hibit" }
        val requiredCases = listOf(
            "empty_content", "info_longest", "uppercase_installation_id", "stale_boundary_ok", "a2_derived",
            "proto_map_entry_no_key", "proto_map_entry_no_value", "proto_map_empty_value_both_encodings",
            "proto_map_duplicate_key", "proto_map_entry_unknown_field",
            // Batch 2 (H5 boundary, future sealed_at, H7).
            "plaintext_32768", "sealed_at_future", "proto_bom_title",
        )
        assertTrue("missing negative rows: ${requiredNegative - negative}", negative.containsAll(requiredNegative))
        assertTrue("missing case rows: ${requiredCases - cases}", cases.containsAll(requiredCases))
    }

    @Test
    fun infoCasesBuildTheExactInfoBytes() {
        val rows = E2eeVectors.rows("info_cases")
        assertTrue(rows.isNotEmpty())
        for (row in rows) {
            val info = E2eeInfo.build(row.str("app_id"), row.str("installation_id"), row.str("header_hex").hexToBytes())
            assertEquals(row.str("name"), row.str("info_hex"), info.toHex())
        }
    }

    @Test
    fun budgetsMatchTheEnvelopeArithmetic() {
        val rows = E2eeVectors.rows("budget")
        assertTrue(rows.isNotEmpty())
        for (row in rows) {
            val binary = 1 + 1 + 8 + 1 + row.long("sid_len") + 32 + row.long("plaintext_len") + 16
            row["envelope_binary_len"]?.let { assertEquals(row.str("name"), it, binary) }
            row["envelope_text_len"]?.let { assertEquals(row.str("name"), it, (binary * 4 + 2) / 3) }
        }
    }

    @Test
    fun theSealOnlyAndRpcSectionsArePresentForTheSealersAndTheFetchSlice() {
        // Sealer-only rows (seal_rejects, invalid_public_keys) have nothing to run on an opener, and the
        // GetSealedMessage example belongs to the fetch slice (R2/R4); here they only have to exist.
        assertTrue(E2eeVectors.rows("seal_rejects").isNotEmpty())
        assertTrue(E2eeVectors.rows("invalid_public_keys").isNotEmpty())
        assertTrue(E2eeVectors.obj("rpc_examples").containsKey("get_sealed_message"))
    }

    @Test
    fun theStaleBoundaryIsInclusive() {
        val boundary = E2eeVectors.rows("cases").first { it.str("name") == "stale_boundary_ok" }
        assertEquals(
            now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS,
            boundary["content"].jsonObject().long("sealed_at_unix_seconds"),
        )
        val stale = E2eeVectors.rows("negative").first { it.str("name") == "stale_envelope" }
        // The envelope that is one second older opens to `stale` and only to `stale` (E17 step 8).
        val opener = holder(stale.strings("keys_held"), stale.str("app_id"), stale.str("installation_id"))
        val error = try { opener.open(stale.str("envelope_text")); null } catch (e: E2eeException) { e.code }
        assertEquals(E2eeCode.STALE, error)
        // ... and a re-open of an envelope the SDK already accepted skips the staleness check (R3-7).
        val reopened = opener.open(stale.str("envelope_text"), checkStaleness = false)
        assertEquals(now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS - 1, reopened.content.sealedAtUnixSeconds)
    }
}
