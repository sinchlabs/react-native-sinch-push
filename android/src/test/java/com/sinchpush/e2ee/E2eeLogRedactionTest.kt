package com.sinchpush.e2ee

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** R3-10: `enc`, `fetch`, `kid` and the token never reach a log line (map, string, error). */
class E2eeLogRedactionTest {

    private val envelope = E2eeVectors.rows("cases").first().str("envelope_text")
    private val token = "AbCdEfGhIjKlMnOpQrStUv"

    @Test
    fun aMapKeepsItsKeysButLosesTheValuesOfTheThreeSensitiveOnes() {
        val map = mapOf<String, Any?>(
            E2eeKeys.ENC to envelope, E2eeKeys.FETCH to token, E2eeKeys.KID to "FJDRCw_6hsQ",
            E2eeKeys.MESSAGE_ID to "msg-1", E2eeKeys.SID to "01HZX0K9AGQ0M5T3V7W2YB6N4C",
        )
        val redacted = E2eeLogRedaction.redact(map)
        assertEquals(E2eeLogRedaction.REDACTED, redacted[E2eeKeys.ENC])
        assertEquals(E2eeLogRedaction.REDACTED, redacted[E2eeKeys.FETCH])
        assertEquals(E2eeLogRedaction.REDACTED, redacted[E2eeKeys.KID])
        assertEquals("msg-1", redacted[E2eeKeys.MESSAGE_ID])
        assertEquals("01HZX0K9AGQ0M5T3V7W2YB6N4C", redacted[E2eeKeys.SID])
        assertFalse(redacted.toString().contains(envelope))
    }

    @Test
    fun aStringLosesKeyedValuesKnownSecretsAndLongBase64urlRuns() {
        val line = "got sinch.push.enc=$envelope and {\"sinch.push.fetch\":\"$token\"} kid sinch.push.kid: FJDRCw_6hsQ msg=msg-1"
        val out = E2eeLogRedaction.redact(line)
        assertFalse(out.contains(envelope.take(40)))
        assertFalse(out.contains(token))
        assertFalse(out.contains("FJDRCw_6hsQ"))
        assertTrue(out.contains("msg=msg-1"))

        // A secret the caller holds is removed wherever it appears, even without a key name.
        assertEquals("fetch <redacted> failed", E2eeLogRedaction.redact("fetch $token failed", listOf(token)))
        // An envelope text with no key name in front of it is caught by the long-run rule.
        assertFalse(E2eeLogRedaction.redact("error opening $envelope").contains(envelope.take(40)))
        // Ordinary ids are left alone.
        assertEquals("sid=01HZX0K9AGQ0M5T3V7W2YB6N4C", E2eeLogRedaction.redact("sid=01HZX0K9AGQ0M5T3V7W2YB6N4C"))
    }

    /** N6: an escaped JSON string and nested maps. */
    @Test
    fun redactionCoversEscapedJsonAndNestedMaps() {
        val escaped = """{\"sinch.push.enc\":\"$envelope\",\"sinch.push.fetch\":\"$token\",\"sinch.push.kid\":\"FJDRCw_6hsQ\"}"""
        val out = E2eeLogRedaction.redact(escaped)
        assertFalse(out.contains(envelope.take(40)))
        assertFalse(out.contains(token))
        assertFalse(out.contains("FJDRCw_6hsQ"))
        assertTrue("the key names stay", out.contains("sinch.push.enc"))
        assertFalse(E2eeLogRedaction.redact("""payload=\"sinch.push.fetch\": \"$token\"""").contains(token))

        val nested = mapOf<String, Any?>(
            "outer" to mapOf(E2eeKeys.ENC to envelope, "keep" to "v"),
            "list" to listOf(mapOf(E2eeKeys.KID to "FJDRCw_6hsQ")),
            E2eeKeys.MESSAGE_ID to "msg-1",
        )
        val redacted = E2eeLogRedaction.redact(nested)
        val flat = redacted.toString()
        assertFalse(flat.contains(envelope))
        assertFalse(flat.contains("FJDRCw_6hsQ"))
        assertEquals("v", (redacted["outer"] as Map<*, *>)["keep"])
        assertEquals(E2eeLogRedaction.REDACTED, (redacted["outer"] as Map<*, *>)[E2eeKeys.ENC])
        assertEquals("msg-1", redacted[E2eeKeys.MESSAGE_ID])
    }

    @Test
    fun anErrorIsRedactedAndAnE2eeExceptionNeverCarriesMoreThanItsCode() {
        val error = IllegalStateException("bad sinch.push.enc=$envelope")
        val line = E2eeLogRedaction.redact(error)
        assertTrue(line.startsWith("IllegalStateException"))
        assertFalse(line.contains(envelope.take(40)))
        assertEquals("decrypt_failed", E2eeException(E2eeCode.DECRYPT_FAILED).message)
    }

    @Test
    fun noFailurePathOfTheOpenerLeaksTheEnvelopeIntoItsExceptionText() {
        val opener = E2eeOpener({ E2eeHeldKeys.Keys(emptyList()) }, { E2eeVectors.nowSeconds })
        for (row in E2eeVectors.rows("negative")) {
            try {
                opener.open(row.str("envelope_text"))
            } catch (e: E2eeException) {
                assertEquals(e.code.wire, e.message)
                assertFalse(e.toString().contains(row.str("envelope_text").take(30).takeIf { it.length >= 30 } ?: "\u0000"))
            }
        }
    }
}
