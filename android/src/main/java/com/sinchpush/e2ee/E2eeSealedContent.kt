package com.sinchpush.e2ee

/**
 * The plaintext of an envelope (CONTRACT E7), after the AEAD opened it.
 *
 * Empty strings mean "absent": an empty [title] or [body] keeps the fallback text for that
 * field (K34), an empty [imageUrl] means no image, and a missing [sealedAtUnixSeconds] is 0,
 * which is stale (E17 step 8).
 */
internal class E2eeSealedContent(
    val title: String,
    val body: String,
    val imageUrl: String,
    val metadata: Map<String, String>,
    val sealedAtUnixSeconds: Long,
)

/**
 * The strict `SealedContent` reader (E7, M5, F1), hand-written because the library must not
 * depend on a protobuf runtime and because every platform must agree on what is malformed.
 *
 * ```
 * message SealedContent {
 *   string title = 1; string body = 2; string image_url = 3;
 *   map<string, string> metadata = 4; int64 sealed_at_unix_seconds = 5;
 * }
 * ```
 *
 * `malformed_content` (the only failure here): a string that is not valid UTF-8 (fields 1-3, map
 * keys, map values); field 1, 2, 3 or 5 occurring twice; a field with the wrong wire type; wire
 * types 3 and 4 (groups) anywhere, and the never-valid 6 and 7; a length that runs past the end;
 * a varint that does not end or runs past 10 bytes; field number 0.
 *
 * Not malformed (F1): unknown fields with wire types 0, 1, 2 and 5 are skipped, inside a map entry
 * too; a map entry with no key or no value decodes the missing part as `""` (proto3); a duplicate
 * map key is last-wins.
 *
 * Also malformed (decision round 5): a field number above 2^29 - 1 (H4), a plaintext above 32 768
 * bytes (H5). A leading BOM in a string is valid UTF-8 and is kept (H7: Go `utf8.Valid`; the JVM's
 * UTF-8 decoder does not strip it).
 */
internal object E2eeSealedContentReader {

    /** The largest plaintext a sealer may produce (E7, H5); anything longer is malformed, checked first. */
    const val MAX_PLAINTEXT_BYTES = 32_768

    /** The protobuf limit on a field number, 2^29 - 1 (H4); a larger one is malformed, not skipped. */
    private const val MAX_FIELD_NUMBER = 0x1FFF_FFFFL

    fun read(bytes: ByteArray): E2eeSealedContent {
        if (bytes.size > MAX_PLAINTEXT_BYTES) malformed() // H5
        val reader = Cursor(bytes, 0, bytes.size)
        var title: String? = null
        var body: String? = null
        var imageUrl: String? = null
        var sealedAt: Long? = null
        val metadata = LinkedHashMap<String, String>()
        while (reader.hasRemaining()) {
            val tag = reader.varint()
            val field = tag ushr 3
            val wireType = (tag and 7).toInt()
            if (field == 0L || field > MAX_FIELD_NUMBER) malformed()
            when (field.toInt()) {
                1 -> { requireWire(wireType, WIRE_LEN); if (title != null) malformed(); title = reader.string() }
                2 -> { requireWire(wireType, WIRE_LEN); if (body != null) malformed(); body = reader.string() }
                3 -> { requireWire(wireType, WIRE_LEN); if (imageUrl != null) malformed(); imageUrl = reader.string() }
                4 -> {
                    requireWire(wireType, WIRE_LEN)
                    val (key, value) = readEntry(reader.lengthDelimited())
                    metadata[key] = value // last wins (F1)
                }
                5 -> { requireWire(wireType, WIRE_VARINT); if (sealedAt != null) malformed(); sealedAt = reader.varint() }
                else -> reader.skip(wireType)
            }
        }
        return E2eeSealedContent(
            title = title.orEmpty(),
            body = body.orEmpty(),
            imageUrl = imageUrl.orEmpty(),
            metadata = metadata,
            sealedAtUnixSeconds = sealedAt ?: 0L,
        )
    }

    /** One map entry: key = 1, value = 2, both strings; a missing one is `""`. */
    private fun readEntry(entry: Cursor): Pair<String, String> {
        var key = ""
        var value = ""
        while (entry.hasRemaining()) {
            val tag = entry.varint()
            val field = tag ushr 3
            val wireType = (tag and 7).toInt()
            if (field == 0L || field > MAX_FIELD_NUMBER) malformed()
            when (field.toInt()) {
                1 -> { requireWire(wireType, WIRE_LEN); key = entry.string() }
                2 -> { requireWire(wireType, WIRE_LEN); value = entry.string() }
                else -> entry.skip(wireType)
            }
        }
        return key to value
    }

    private fun requireWire(actual: Int, expected: Int) {
        if (actual != expected) malformed()
    }

    private fun malformed(): Nothing = throw E2eeException(E2eeCode.MALFORMED_CONTENT)

    private const val WIRE_VARINT = 0
    private const val WIRE_FIXED64 = 1
    private const val WIRE_LEN = 2
    private const val WIRE_FIXED32 = 5

    /** A bounds-checked window over [bytes]. Every overrun is `malformed_content`. */
    private class Cursor(private val bytes: ByteArray, private var position: Int, private val end: Int) {
        fun hasRemaining(): Boolean = position < end

        /** A varint of at most 10 bytes, as an unsigned 64-bit pattern in a `Long`. */
        fun varint(): Long {
            var result = 0L
            var shift = 0
            while (shift < 70) {
                if (position >= end) malformed()
                val b = bytes[position++].toInt()
                // The tenth byte may carry only the top bit of a 64-bit value.
                if (shift == 63 && (b and 0x7E) != 0) malformed()
                result = result or ((b and 0x7F).toLong() shl shift)
                if (b and 0x80 == 0) return result
                shift += 7
            }
            malformed()
        }

        /** A length prefix followed by that many bytes, as a sub-window. */
        fun lengthDelimited(): Cursor {
            val length = varint()
            if (length < 0 || length > end - position) malformed()
            val window = Cursor(bytes, position, position + length.toInt())
            position += length.toInt()
            return window
        }

        fun string(): String {
            val window = lengthDelimited()
            return decodeStrictUtf8(bytes, window.position, window.end)
        }

        /** Skips a field of an unknown number; groups and reserved wire types are malformed. */
        fun skip(wireType: Int) {
            when (wireType) {
                WIRE_VARINT -> varint()
                WIRE_FIXED64 -> advance(8)
                WIRE_LEN -> lengthDelimited()
                WIRE_FIXED32 -> advance(4)
                else -> malformed() // 3 and 4 are groups, 6 and 7 do not exist
            }
        }

        private fun advance(count: Int) {
            if (count > end - position) malformed()
            position += count
        }
    }

    /**
     * UTF-8 as RFC 3629 defines it: shortest form only, no surrogates (U+D800..U+DFFF), nothing
     * above U+10FFFF. Hand-written so the verdict does not depend on a platform decoder.
     */
    internal fun decodeStrictUtf8(bytes: ByteArray, from: Int, to: Int): String {
        var i = from
        while (i < to) {
            val b0 = bytes[i].toInt() and 0xFF
            val extra: Int
            when {
                b0 < 0x80 -> { i++; continue }
                b0 in 0xC2..0xDF -> extra = 1
                b0 in 0xE0..0xEF -> extra = 2
                b0 in 0xF0..0xF4 -> extra = 3
                else -> malformed() // continuation byte, C0, C1, F5..FF
            }
            if (i + extra >= to) malformed() // the sequence runs past the string
            val b1 = bytes[i + 1].toInt() and 0xFF
            val lower = when (b0) { 0xE0 -> 0xA0; 0xF0 -> 0x90; else -> 0x80 }
            val upper = when (b0) { 0xED -> 0x9F; 0xF4 -> 0x8F; else -> 0xBF }
            if (b1 < lower || b1 > upper) malformed()
            for (k in 2..extra) {
                val b = bytes[i + k].toInt() and 0xFF
                if (b < 0x80 || b > 0xBF) malformed()
            }
            i += extra + 1
        }
        return String(bytes, from, to - from, Charsets.UTF_8)
    }
}
