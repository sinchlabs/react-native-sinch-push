package com.sinchpush.e2ee

import com.google.crypto.tink.HybridDecrypt
import com.google.crypto.tink.InsecureSecretKeyAccess
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.hybrid.HpkeParameters
import com.google.crypto.tink.hybrid.HpkePrivateKey
import com.google.crypto.tink.hybrid.HpkePublicKey
import com.google.crypto.tink.hybrid.HybridConfig
import com.google.crypto.tink.subtle.X25519
import com.google.crypto.tink.util.Bytes
import com.google.crypto.tink.util.SecretBytes
import java.security.MessageDigest

/**
 * HPKE suite 1 (CONTRACT E4) on stock Tink: base mode, `DHKEM(X25519, HKDF-SHA256)`,
 * `HKDF-SHA256`, `ChaCha20-Poly1305`, one-shot open with sequence number 0.
 *
 * Tink's `HybridDecrypt` takes `info` as its `contextInfo` and uses an empty AAD, which is exactly
 * what E6 needs (the header is bound through `info`). The key is the **NO_PREFIX** variant, so the
 * ciphertext it takes is the raw `enc || ct` of E5, with no Tink key-id prefix.
 *
 * There is no hand-written HPKE here (M9) and no fallback to a hand-written key schedule (F6). The
 * low-order `enc` rows of E25 must make [open] throw: Tink's X25519 refuses an all-zero shared
 * secret, and the vector suite proves it for every deny-list row (spike A0 / R0(c)); Android has no
 * deny-list check of its own.
 */
internal object E2eeHpke {

    private val parameters: HpkeParameters by lazy {
        HybridConfig.register()
        HpkeParameters.builder()
            .setVariant(HpkeParameters.Variant.NO_PREFIX)
            .setKemId(HpkeParameters.KemId.DHKEM_X25519_HKDF_SHA256)
            .setKdfId(HpkeParameters.KdfId.HKDF_SHA256)
            .setAeadId(HpkeParameters.AeadId.CHACHA20_POLY1305)
            .build()
    }

    /** The 32-byte X25519 public key of a raw 32-byte private key. */
    fun publicKey(privateKey: ByteArray): ByteArray {
        require(privateKey.size == 32) { "an X25519 private key is 32 bytes" }
        return X25519.publicFromPrivate(privateKey)
    }

    /** `SHA-256(public_key)[0:8]` (E5). */
    fun kid(publicKey: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(publicKey).copyOf(E2eeEnvelope.KID_BYTES)

    fun generatePrivateKey(): ByteArray = X25519.generatePrivateKey()

    /**
     * Opens one envelope: `enc` and `ct` (ciphertext || tag) under [info] with an empty AAD.
     *
     * @throws E2eeException [E2eeCode.DECRYPT_FAILED] for every library failure: wrong key, wrong
     *   `info`, a damaged or low-order `enc`, a bad tag.
     */
    fun open(privateKey: ByteArray, enc: ByteArray, ciphertext: ByteArray, info: ByteArray): ByteArray {
        // N7: a Tink that cannot be set up (`HybridConfig.register()` fails, a class is missing) is a defect
        // of this install, not a verdict about the envelope: it must not look like `decrypt_failed` (which
        // would arm the re-subscribe). It surfaces as `no_key`, transient (the fallback stays, nothing is
        // learned about the server); the next call retries the setup.
        val params = try {
            parameters
        } catch (e: Exception) {
            throw E2eeException(E2eeCode.NO_KEY, transient = true)
        } catch (e: LinkageError) {
            throw E2eeException(E2eeCode.NO_KEY, transient = true)
        }
        try {
            return primitive(privateKey, params).decrypt(enc + ciphertext, info)
        } catch (e: Exception) {
            // Whatever the library says (GeneralSecurityException, a runtime error from a malformed
            // point), the verdict is one code; the cause could name key material, so it is dropped.
            throw E2eeException(E2eeCode.DECRYPT_FAILED)
        } catch (e: LinkageError) {
            // N7 again, one step later: a Tink that registers but cannot build the primitive on this
            // runtime. Seen on API 23 with tink-android 1.24.0 (a host's newer Tink wins at conflict
            // resolution): `getPrimitive` throws NoClassDefFoundError for a desugared lambda of
            // `PrefixMap$Builder`. A setup defect, not a verdict about the envelope: transient `no_key`, the
            // fallback stays and the app does not crash. Other errors (an OOM) still propagate.
            throw E2eeException(E2eeCode.NO_KEY, transient = true)
        }
    }

    /** Construct the primitive on this runtime before any key is offered to the server. */
    fun canDecrypt(): Boolean = try {
        val probe = generatePrivateKey()
        try {
            primitive(probe, parameters)
            true
        } finally {
            probe.fill(0)
        }
    } catch (_: Exception) {
        false
    } catch (_: LinkageError) {
        false
    }

    private fun primitive(privateKey: ByteArray, params: HpkeParameters): HybridDecrypt {
        val publicBytes = publicKey(privateKey)
        val publicKey = HpkePublicKey.create(params, Bytes.copyFrom(publicBytes), null)
        val hpkePrivate = HpkePrivateKey.create(
            publicKey,
            SecretBytes.copyFrom(privateKey, InsecureSecretKeyAccess.get()),
        )
        val handle = KeysetHandle.newBuilder()
            // A keyset entry needs an id even for a NO_PREFIX key (the id is never written to the
            // ciphertext for this variant), so a fixed one.
            .addEntry(KeysetHandle.importKey(hpkePrivate).withFixedId(0).makePrimary())
            .build()
        // `getPrimitive(Class)` rather than the `RegistryConfiguration` overload: it exists in every
        // Tink from 1.10.0 on, and a host's newer Tink wins at conflict resolution.
        return handle.getPrimitive(HybridDecrypt::class.java)
    }
}
