package com.sinchpush.e2ee

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** The strict `SealedContent` reader (E7, M5, F1) on bytes the vector file does not contain. */
class E2eeSealedContentTest {

    private fun read(vararg parts: ByteArray) = E2eeSealedContentReader.read(parts.fold(ByteArray(0)) { a, b -> a + b })

    private fun assertMalformed(vararg parts: ByteArray) {
        try {
            read(*parts)
            fail("expected malformed_content")
        } catch (e: E2eeException) {
            assertEquals(E2eeCode.MALFORMED_CONTENT, e.code)
        }
    }

    @Test
    fun anEmptyMessageHasEveryDefault() {
        val content = read()
        assertEquals("", content.title)
        assertEquals("", content.body)
        assertEquals("", content.imageUrl)
        assertTrue(content.metadata.isEmpty())
        assertEquals(0L, content.sealedAtUnixSeconds)
    }

    @Test
    fun unknownFieldsOfEveryAllowedWireTypeAreSkippedAlsoInsideAMapEntry() {
        val unknown = Proto.int64(9, 300) + Proto.tag(10, 1) + ByteArray(8) + Proto.tag(11, 5) + ByteArray(4) + Proto.string(12, "x")
        val entryWithUnknown = Proto.len(
            4,
            Proto.string(1, "k") + Proto.int64(7, 1) + Proto.string(2, "v") + Proto.tag(8, 5) + ByteArray(4) + Proto.string(9, "u"),
        )
        val content = read(Proto.string(1, "T"), unknown, entryWithUnknown, Proto.int64(5, 42))
        assertEquals("T", content.title)
        assertEquals(mapOf("k" to "v"), content.metadata)
        assertEquals(42L, content.sealedAtUnixSeconds)
    }

    @Test
    fun aMissingMapKeyOrValueIsEmptyAndADuplicateKeyIsLastWins() {
        val content = read(
            Proto.entry(null, "v"), Proto.entry("k", null), Proto.entry("d", "first"), Proto.entry("d", "second"),
        )
        assertEquals(mapOf("" to "v", "k" to "", "d" to "second"), content.metadata)
        // An entry with neither is the empty key with the empty value.
        assertEquals(mapOf("" to ""), read(Proto.len(4, ByteArray(0))).metadata)
    }

    @Test
    fun aRepeatedKeyInsideOneEntryIsLastWins() {
        assertEquals(mapOf("b" to "v"), read(Proto.len(4, Proto.string(1, "a") + Proto.string(1, "b") + Proto.string(2, "v"))).metadata)
    }

    @Test
    fun aRepeatedSingularFieldIsMalformed() {
        assertMalformed(Proto.string(1, "a"), Proto.string(1, "b"))
        assertMalformed(Proto.string(2, "a"), Proto.string(2, "b"))
        assertMalformed(Proto.string(3, "a"), Proto.string(3, "b"))
        assertMalformed(Proto.int64(5, 1), Proto.int64(5, 2))
    }

    @Test
    fun theWrongWireTypeIsMalformed() {
        assertMalformed(Proto.int64(1, 1)) // title as varint
        assertMalformed(Proto.tag(5, 2) + Proto.varint(1) + byteArrayOf(0)) // sealed_at as length-delimited
        assertMalformed(Proto.int64(4, 1)) // map entry as varint
        assertMalformed(Proto.len(4, Proto.int64(1, 1))) // entry key as varint
        assertMalformed(Proto.len(4, Proto.tag(2, 5) + ByteArray(4))) // entry value as fixed32
    }

    @Test
    fun groupsAndReservedWireTypesAreMalformedAnywhere() {
        assertMalformed(Proto.tag(9, 3))
        assertMalformed(Proto.tag(9, 4))
        assertMalformed(Proto.tag(9, 6))
        assertMalformed(Proto.tag(9, 7))
        assertMalformed(Proto.len(4, Proto.tag(9, 3)))
        assertMalformed(Proto.len(4, Proto.tag(1, 4)))
    }

    @Test
    fun fieldNumberZeroIsMalformed() {
        assertMalformed(Proto.tag(0, 0) + Proto.varint(1))
        assertMalformed(Proto.len(4, Proto.tag(0, 2) + Proto.varint(0)))
    }

    @Test
    fun aLengthThatRunsPastTheEndOrABrokenVarintIsMalformed() {
        assertMalformed(Proto.tag(1, 2) + Proto.varint(5) + "ab".toByteArray())
        assertMalformed(Proto.tag(12, 2) + Proto.varint(1000))
        assertMalformed(Proto.tag(1, 2)) // no length at all
        assertMalformed(byteArrayOf(0x80.toByte())) // a varint that never ends
        assertMalformed(Proto.tag(5, 0) + ByteArray(10) { 0x80.toByte() } + byteArrayOf(0)) // 11 bytes
        assertMalformed(Proto.tag(5, 0) + ByteArray(9) { 0xFF.toByte() } + byteArrayOf(0x02)) // tenth byte over 64 bits
        assertMalformed(Proto.tag(10, 1) + ByteArray(7)) // fixed64 cut short
        assertMalformed(Proto.tag(11, 5) + ByteArray(3)) // fixed32 cut short
        // An entry whose own length is longer than what is left.
        assertMalformed(Proto.tag(4, 2) + Proto.varint(4) + Proto.string(1, "k"))
    }

    @Test
    fun aStringThatIsNotStrictUtf8IsMalformedInEveryStringPosition() {
        val bad = listOf(
            byteArrayOf(0xC0.toByte(), 0x80.toByte()), // overlong NUL
            byteArrayOf(0xC1.toByte(), 0xBF.toByte()), // overlong
            byteArrayOf(0xE0.toByte(), 0x80.toByte(), 0x80.toByte()), // overlong 3-byte
            byteArrayOf(0xED.toByte(), 0xA0.toByte(), 0x80.toByte()), // a surrogate
            byteArrayOf(0xF4.toByte(), 0x90.toByte(), 0x80.toByte(), 0x80.toByte()), // above U+10FFFF
            byteArrayOf(0xF5.toByte(), 0x80.toByte(), 0x80.toByte(), 0x80.toByte()),
            byteArrayOf(0x80.toByte()), // a lone continuation byte
            byteArrayOf(0xE2.toByte(), 0x82.toByte()), // cut short
            byteArrayOf(0xFF.toByte()),
        )
        for (b in bad) {
            assertMalformed(Proto.len(1, b))
            assertMalformed(Proto.len(2, b))
            assertMalformed(Proto.len(3, b))
            assertMalformed(Proto.len(4, Proto.len(1, b)))
            assertMalformed(Proto.len(4, Proto.len(2, b)))
        }
    }

    @Test
    fun validUtf8OfEveryLengthPassesAndRoundTrips() {
        val text = "aé€😀\u0000z"
        assertEquals(text, read(Proto.string(1, text)).title)
        assertEquals(text, read(Proto.entry(text, text)).metadata[text])
    }

    /** K1 / H4: the field limit is 2^29 - 1, not Int.MAX_VALUE. */
    @Test
    fun aFieldNumberAboveTwoToThe29MinusOneIsMalformedAtTheTopLevelAndInAMapEntry() {
        val largest = 0x1FFF_FFFF
        // The largest legal number is an unknown field and is skipped.
        assertEquals("T", read(Proto.tag(largest, 0) + Proto.varint(1), Proto.string(1, "T")).title)
        assertEquals(
            mapOf("k" to "v"),
            read(Proto.len(4, Proto.string(1, "k") + Proto.tag(largest, 0) + byteArrayOf(1) + Proto.string(2, "v"))).metadata,
        )
        for (field in listOf(largest + 1, 0x2000_0001, 0x4000_0000, Int.MAX_VALUE)) {
            for (wire in listOf(0, 1, 2, 5)) {
                val payload = when (wire) {
                    0 -> byteArrayOf(1)
                    1 -> ByteArray(8)
                    2 -> byteArrayOf(0)
                    else -> ByteArray(4)
                }
                assertMalformed(Proto.tag(field, wire) + payload)
                assertMalformed(Proto.len(4, Proto.tag(field, wire) + payload))
            }
        }
        // Beyond Int range: a 64-bit tag whose field number does not fit an Int at all.
        assertMalformed(Proto.varint((0x7FFF_FFFF_FFFFL shl 3) or 0L) + byteArrayOf(1))
    }

    /** S1 / H5: more than 32 768 plaintext bytes is malformed, decided before parsing. */
    @Test
    fun aPlaintextOver32768BytesIsMalformedAndExactly32768IsAccepted() {
        // tag (1) + 3-byte length + n zero bytes of an unknown length-delimited field: 4 + n bytes in all.
        fun padded(total: Int) = Proto.tag(12, 2) + Proto.varint((total - 4).toLong()) + ByteArray(total - 4)
        assertEquals(32768, padded(32768).size)
        assertEquals("", E2eeSealedContentReader.read(padded(32768)).title)
        assertEquals(32769, padded(32769).size)
        assertMalformed(padded(32769))
        // Checked first: not even well-formed bytes get that far.
        assertMalformed(ByteArray(32769) { 0xFF.toByte() })
        assertMalformed(Proto.string(1, "a".repeat(32768)))
    }

    /** H7: a leading BOM is valid UTF-8 (Go `utf8.Valid`) and is kept byte for byte; the invalid forms are not. */
    @Test
    fun aLeadingBomIsKeptAndTheInvalidFormsAreRejected() {
        val bom = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte())
        val title = read(Proto.len(1, bom + "Hi".toByteArray())).title
        assertEquals(listOf(0xEF, 0xBB, 0xBF, 'H'.code, 'i'.code), title.toByteArray(Charsets.UTF_8).map { it.toInt() and 0xFF })
        assertEquals('﻿', title[0])
        assertEquals("a title that is only a BOM", 3, read(Proto.len(1, bom)).title.toByteArray(Charsets.UTF_8).size)
        val entry = read(Proto.len(4, Proto.len(1, bom + "k".toByteArray()) + Proto.len(2, bom))).metadata
        assertEquals(1, entry.size)
        assertEquals("﻿k", entry.keys.single())
        assertEquals("﻿", entry.values.single())
        assertMalformed(Proto.len(1, byteArrayOf(0xED.toByte(), 0xA0.toByte(), 0x80.toByte()))) // a lone (high) surrogate
        assertMalformed(Proto.len(1, byteArrayOf(0xED.toByte(), 0xBF.toByte(), 0xBF.toByte()))) // a lone (low) surrogate
        assertMalformed(Proto.len(1, byteArrayOf(0xC0.toByte(), 0xAF.toByte()))) // overlong
        assertMalformed(Proto.len(1, byteArrayOf(0xE0.toByte(), 0x80.toByte(), 0xAF.toByte()))) // overlong
        assertMalformed(Proto.len(1, byteArrayOf(0xFF.toByte())))
        assertMalformed(Proto.len(1, byteArrayOf(0xEF.toByte(), 0xBB.toByte()))) // a BOM cut short
    }

    @Test
    fun anEnvelopeLongerThanTheLargestPossibleOneIsBadEnvelopeBeforeParsing() {
        fun code(run: () -> Any?): E2eeCode? = try { run(); null } catch (e: E2eeException) { e.code }
        assertEquals(32_891, E2eeEnvelope.MAX_BINARY_LENGTH)
        // 32 891 bytes pass the length gate (and fail later on ver 0); 32 892 do not get that far.
        assertEquals(E2eeCode.UNSUPPORTED_VERSION, code { E2eeEnvelope.parse(ByteArray(32_891)) })
        assertEquals(E2eeCode.BAD_ENVELOPE, code { E2eeEnvelope.parse(ByteArray(32_892) { 1 }) })
        assertEquals("bad_envelope, not unsupported_version", E2eeCode.BAD_ENVELOPE, code { E2eeEnvelope.parse(ByteArray(32_892)) })
        assertEquals(E2eeCode.BAD_ENVELOPE, code { E2eeEnvelope.parse(ByteArray(0)) })
        // The text form: 43 855 characters are the longest that can still be 32 891 bytes.
        assertEquals(43_855, E2eeEnvelope.MAX_TEXT_LENGTH)
        assertEquals(E2eeCode.UNSUPPORTED_VERSION, code { E2eeEnvelope.parse("A".repeat(43_855)) })
        assertEquals(E2eeCode.BAD_ENVELOPE, code { E2eeEnvelope.parse("A".repeat(43_856)) })
        assertEquals(E2eeCode.BAD_ENVELOPE, code { E2eeEnvelope.parse("A".repeat(100_000)) })
    }

    @Test
    fun anInt64SealedAtKeepsAllSixtyFourBits() {
        assertEquals(-1L, read(Proto.int64(5, -1)).sealedAtUnixSeconds)
        assertEquals(Long.MAX_VALUE, read(Proto.int64(5, Long.MAX_VALUE)).sealedAtUnixSeconds)
    }
}
