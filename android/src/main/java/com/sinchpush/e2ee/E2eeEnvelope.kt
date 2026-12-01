package com.sinchpush.e2ee

/**
 * The failure codes of CONTRACT E17 (an open set, lowercase) plus `fetch_failed`.
 *
 * The wire form goes into `FAILED` reasons as `e2ee:<code>`, into logs and metrics, and nowhere
 * else: a failure never carries key, plaintext, envelope or token text.
 */
internal enum class E2eeCode(val wire: String) {
    BAD_ENVELOPE("bad_envelope"),
    UNSUPPORTED_VERSION("unsupported_version"),
    UNKNOWN_KID("unknown_kid"),
    NO_KEY("no_key"),
    DECRYPT_FAILED("decrypt_failed"),
    MALFORMED_CONTENT("malformed_content"),
    STALE("stale"),
    FETCH_FAILED("fetch_failed"),
}

/**
 * A failed open. The message is the code and nothing else, so an exception that reaches a logger
 * cannot leak what it was opening.
 *
 * [transient] is set when the cause is "the key store cannot be read right now" (before first
 * unlock, a busy Keystore): the fallback text stays, but this is not evidence that the server
 * seals to a key the device lacks, so it must not arm the re-subscribe (E17).
 */
internal class E2eeException(val code: E2eeCode, val transient: Boolean = false) :
    Exception(code.wire)

/** base64url, RFC 4648 section 5, no padding (E5 text form). */
internal object Base64Url {
    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    private val REVERSE = IntArray(128) { -1 }.also { table ->
        ALPHABET.forEachIndexed { index, c -> table[c.code] = index }
    }

    fun encode(bytes: ByteArray): String {
        val out = StringBuilder((bytes.size * 4 + 2) / 3)
        var i = 0
        while (i + 2 < bytes.size) {
            val n = (bytes[i].toInt() and 0xFF shl 16) or (bytes[i + 1].toInt() and 0xFF shl 8) or
                (bytes[i + 2].toInt() and 0xFF)
            out.append(ALPHABET[n shr 18 and 63]).append(ALPHABET[n shr 12 and 63])
                .append(ALPHABET[n shr 6 and 63]).append(ALPHABET[n and 63])
            i += 3
        }
        when (bytes.size - i) {
            1 -> {
                val n = bytes[i].toInt() and 0xFF shl 16
                out.append(ALPHABET[n shr 18 and 63]).append(ALPHABET[n shr 12 and 63])
            }
            2 -> {
                val n = (bytes[i].toInt() and 0xFF shl 16) or (bytes[i + 1].toInt() and 0xFF shl 8)
                out.append(ALPHABET[n shr 18 and 63]).append(ALPHABET[n shr 12 and 63])
                    .append(ALPHABET[n shr 6 and 63])
            }
        }
        return out.toString()
    }

    /**
     * The bytes of [text], or `null` for anything E5 rejects: a character outside the alphabet
     * (padding `=`, whitespace, `+`, `/` included) or a length that is 1 mod 4. Trailing bits are
     * not checked (M5: the AEAD covers the bytes). Empty text decodes to no bytes; the envelope
     * parser rejects it.
     */
    fun decode(text: String): ByteArray? {
        val length = text.length
        if (length % 4 == 1) return null
        val out = ByteArray(length * 3 / 4)
        var outIndex = 0
        var accumulator = 0
        var bits = 0
        for (c in text) {
            val value = if (c.code < 128) REVERSE[c.code] else -1
            if (value < 0) return null
            accumulator = accumulator shl 6 or value
            bits += 6
            if (bits >= 8) {
                bits -= 8
                out[outIndex++] = (accumulator shr bits and 0xFF).toByte()
            }
        }
        return out
    }
}

/**
 * The binary envelope of CONTRACT E5:
 * `ver(1) suite(1) kid(8) lp8(sid) enc(32) ct(m+16)`; the header is everything up to the end of
 * `sid`, and is what HPKE `info` binds (E6).
 */
internal class E2eeEnvelope private constructor(
    /** `ver, suite, kid, lp8(sid)` exactly as read. */
    val header: ByteArray,
    val kid: ByteArray,
    val sid: String,
    val enc: ByteArray,
    /** AEAD ciphertext followed by its 16-byte tag. */
    val ciphertext: ByteArray,
) {
    val kidText: String get() = Base64Url.encode(kid)

    companion object {
        const val VERSION = 1
        const val SUITE = 1
        const val KID_BYTES = 8
        const val ENC_BYTES = 32
        const val TAG_BYTES = 16
        const val MAX_SID = 64

        /**
         * The largest binary envelope: `ver suite kid` (10) + `lp8` (1) + a 64-byte `sid` + `enc` (32) + a
         * 32 768-byte plaintext + the tag (16) = 32 891 (H5, H6).
         */
        const val MAX_BINARY_LENGTH = 2 + KID_BYTES + 1 + MAX_SID + ENC_BYTES + 32_768 + TAG_BYTES

        /** The text form of [MAX_BINARY_LENGTH] bytes: 4 characters per 3 bytes, a partial group as 2 or 3. */
        const val MAX_TEXT_LENGTH = (MAX_BINARY_LENGTH * 4 + 2) / 3

        /**
         * Steps 1-4 of the opener (E17): text, `ver`, `suite`, length / `sid`.
         *
         * @throws E2eeException [E2eeCode.BAD_ENVELOPE] or [E2eeCode.UNSUPPORTED_VERSION].
         */
        fun parse(text: String): E2eeEnvelope {
            // 1 text: alphabet, not empty, length not 1 mod 4 (decode), at least 2 decoded bytes (F3). A text
            // longer than the largest envelope is refused before it is decoded (H6).
            if (text.length > MAX_TEXT_LENGTH) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            val bytes = Base64Url.decode(text) ?: throw E2eeException(E2eeCode.BAD_ENVELOPE)
            return parse(bytes)
        }

        /**
         * The same steps for an envelope that is already bytes (a fetched one). More than
         * [MAX_BINARY_LENGTH] is `bad_envelope` before anything is read (H6).
         */
        fun parse(bytes: ByteArray): E2eeEnvelope {
            if (bytes.size > MAX_BINARY_LENGTH) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            if (bytes.size < 2) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            // 2 ver, 3 suite.
            if (bytes[0].toInt() != VERSION) throw E2eeException(E2eeCode.UNSUPPORTED_VERSION)
            if (bytes[1].toInt() != SUITE) throw E2eeException(E2eeCode.UNSUPPORTED_VERSION)
            // 4 length / sid.
            val sidLengthOffset = 2 + KID_BYTES
            if (bytes.size <= sidLengthOffset) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            val sidLength = bytes[sidLengthOffset].toInt() and 0xFF
            if (sidLength < 1 || sidLength > MAX_SID) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            val headerEnd = sidLengthOffset + 1 + sidLength
            if (bytes.size < headerEnd + ENC_BYTES + TAG_BYTES) throw E2eeException(E2eeCode.BAD_ENVELOPE)
            val sid = StringBuilder(sidLength)
            for (i in sidLengthOffset + 1 until headerEnd) {
                val c = bytes[i].toInt() and 0xFF
                if (!isSidChar(c)) throw E2eeException(E2eeCode.BAD_ENVELOPE)
                sid.append(c.toChar())
            }
            return E2eeEnvelope(
                header = bytes.copyOfRange(0, headerEnd),
                kid = bytes.copyOfRange(2, 2 + KID_BYTES),
                sid = sid.toString(),
                enc = bytes.copyOfRange(headerEnd, headerEnd + ENC_BYTES),
                ciphertext = bytes.copyOfRange(headerEnd + ENC_BYTES, bytes.size),
            )
        }

        /** `[A-Za-z0-9_.~-]`, the `sid` alphabet of E5. */
        private fun isSidChar(c: Int): Boolean =
            c in 'A'.code..'Z'.code || c in 'a'.code..'z'.code || c in '0'.code..'9'.code ||
                c == '_'.code || c == '.'.code || c == '~'.code || c == '-'.code
    }
}

/** The HPKE `info` of CONTRACT E6. */
internal object E2eeInfo {
    private val PREFIX = "sinch.push.e2ee.v1".toByteArray(Charsets.US_ASCII)

    /**
     * `"sinch.push.e2ee.v1" || 0x00 || lp16(app_id) || lp16(installation_id) || header`.
     *
     * Built from the receiver's own stored ids and the header bytes read from the envelope, never
     * from the push, and never normalised (an upper-case installation id stays upper case).
     */
    fun build(appId: String, installationId: String, header: ByteArray): ByteArray {
        val app = appId.toByteArray(Charsets.UTF_8)
        val installation = installationId.toByteArray(Charsets.UTF_8)
        val out = java.io.ByteArrayOutputStream(PREFIX.size + 1 + 4 + app.size + installation.size + header.size)
        out.write(PREFIX)
        out.write(0)
        out.write(app.size ushr 8 and 0xFF)
        out.write(app.size and 0xFF)
        out.write(app)
        out.write(installation.size ushr 8 and 0xFF)
        out.write(installation.size and 0xFF)
        out.write(installation)
        out.write(header)
        return out.toByteArray()
    }
}
