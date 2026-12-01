package com.sinchpush.e2ee

import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The persisted `enc` set (E16, F8), the staleness boundary and the normaliser (part 4 section 2.4). */
class E2eeSeenSetAndNormalizerTest {

    /** 32 bytes, distinct for every n below 65536. */
    private fun enc(n: Int) = ByteArray(32) { (n + it).toByte() }.also { it[0] = (n shr 8).toByte(); it[1] = n.toByte() }

    // --- the persisted enc set -------------------------------------------------------------------

    @Test
    fun theSetDedupesSurvivesARestartAndIsBoundedAt256() {
        val storage = FakeEncStorage()
        val set = E2eeSeenSet(storage)
        assertTrue(set.insert(enc(1)))
        assertFalse(set.insert(enc(1)))
        assertTrue(set.contains(enc(1)))
        assertFalse(set.contains(enc(2)))

        val restarted = E2eeSeenSet(storage) // a new process over the same storage
        assertTrue(restarted.contains(enc(1)))
        assertFalse(restarted.insert(enc(1)))

        for (i in 2..300) restarted.insert(enc(i))
        assertEquals(E2eeSeenSet.CAPACITY, restarted.size())
        assertFalse("the oldest entries are evicted", restarted.contains(enc(1)))
        assertTrue(restarted.contains(enc(300)))
        assertEquals(E2eeSeenSet.CAPACITY, E2eeSeenSet(storage).size())

        restarted.clear()
        assertEquals(0, restarted.size())
        assertEquals(0, E2eeSeenSet(storage).size())
    }

    /** S5: two instances over one storage (the FCM service and the socket path) must not overwrite each other. */
    @Test
    fun twoInstancesOverOneStorageDoNotOverwriteEachOthersEntries() {
        val storage = FakeEncStorage()
        val first = E2eeSeenSet(storage)
        val second = E2eeSeenSet(storage) // built before `first` wrote anything: a stale snapshot would lose it
        assertTrue(first.insert(enc(1)))
        assertTrue(second.insert(enc(2)))
        assertFalse("the second sees the first's entry", second.insert(enc(1)))
        assertFalse("the first sees the second's entry", first.insert(enc(2)))
        assertTrue(first.contains(enc(2)))
        assertTrue(second.contains(enc(1)))
        assertEquals(2, first.size())
        assertEquals(listOf(Base64Url.encode(enc(1)), Base64Url.encode(enc(2))), storage.entries)
        // Entries from the other instance survive a third write, and a clear on one empties both views.
        assertTrue(first.insert(enc(3)))
        assertEquals(3, storage.entries.size)
        second.clear()
        assertEquals(0, first.size())
        assertTrue(first.insert(enc(1)))
    }

    @Test
    fun twoInstancesInsertingConcurrentlyLoseNothing() {
        val storage = FakeEncStorage()
        val sets = listOf(E2eeSeenSet(storage), E2eeSeenSet(storage))
        val threads = sets.mapIndexed { index, set ->
            Thread { for (i in 0 until 100) set.insert(enc(index * 1000 + i)) }
        }
        threads.forEach { it.start() }
        threads.forEach { it.join() }
        assertEquals(200, E2eeSeenSet(storage).size())
    }

    @Test
    fun theFileStorageSurvivesAProcessAndTreatsAGarbledFileAsEmpty() {
        val dir = Files.createTempDirectory("e2ee-seen").toFile()
        val file = java.io.File(dir, "sub/e2ee-seen")
        val first = E2eeSeenSet(FileE2eeEncStorage(file))
        first.insert(enc(7))
        assertTrue(E2eeSeenSet(FileE2eeEncStorage(file)).contains(enc(7)))
        // The set holds public ciphertext bytes only: what is on disk is the base64url of enc, nothing else.
        assertEquals(Base64Url.encode(enc(7)), file.readText())
        first.clear()
        assertFalse(file.exists())
        assertEquals(0, E2eeSeenSet(FileE2eeEncStorage(java.io.File(dir, "missing"))).size())
        dir.deleteRecursively()
    }

    // --- the normaliser ---------------------------------------------------------------------------

    private val appId = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private val installationId = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8"
    private val sid = "01HZX0K9AGQ0M5T3V7W2YB6N4C"
    private val now = 1_790_000_000L
    private val sk = ByteArray(32) { (it + 1).toByte() }
    private val pk = E2eeHpke.publicKey(sk)
    private val kid = Base64Url.encode(E2eeHpke.kid(pk))

    private val record = E2eeKeyRecord(kid, sk, E2eeKeyState.CURRENT, 0, 0, appId, installationId, "")
    private var held: E2eeHeldKeys = E2eeHeldKeys.Keys(listOf(record))
    private val encStorage = FakeEncStorage()
    private val seen = E2eeSeenSet(encStorage)
    private val normalizer = E2eeNormalizer(E2eeOpener({ held }, { now }), seen)

    private fun seal(content: ByteArray, headerKid: ByteArray? = null, infoHeader: ByteArray? = null) =
        TestSealer.seal(pk, appId, installationId, sid, content, headerKid ?: E2eeHpke.kid(pk), infoHeader)

    private val visible = mapOf(
        E2eeKeys.OWNER to "sinch",
        E2eeKeys.MESSAGE_ID to "msg-1",
        E2eeKeys.SUBSCRIBER_ID to "sub-1",
        E2eeKeys.KID to kid,
        "title" to "New message",
        "body" to "Open the app to read it",
    )

    @Test
    fun aPushWithNeitherEncNorFetchIsReturnedUntouchedExceptAWireKidAndDec() {
        val input = visible + (E2eeKeys.DEC to "1") + ("protobufPayload" to "AAAA")
        val result = normalizer.normalize(input) as E2eeNormalized.Plain
        // N3: the strip is the same on every path, so a wire `kid` and `dec` never leave; nothing else changes.
        assertEquals(input - E2eeKeys.KID - E2eeKeys.DEC, result.data)
        assertFalse(result.data.containsKey(E2eeKeys.KID))
        assertFalse(result.data.containsKey(E2eeKeys.DEC))
        assertEquals("idempotent", result.data, (normalizer.normalize(result.data) as E2eeNormalized.Plain).data)
        val plain = mapOf("title" to "T", "x" to "y")
        assertEquals(plain, (normalizer.normalize(plain) as E2eeNormalized.Plain).data)
    }

    /** H8 and S3: sealed metadata never overrides the visible text fields and never takes the reserved prefix. */
    @Test
    fun metadataNeverOverridesTheVisibleTextFieldsOrTakesTheReservedPrefix() {
        val content = Proto.content(
            title = "Sealed", body = "Sealed body", sealedAt = now,
            metadata = mapOf(
                "title" to "evil title", "body" to "evil body", "imageUrl" to "https://evil/x.png",
                "sinch.push.env.anything" to "x", "sinch.push.env." to "x", "sinch.push.env.kind" to "x",
                // Near misses are ordinary keys.
                "sinch.push.env" to "ok-1", "sinch.push.envelope" to "ok-2", "image_url" to "ok-3", "Title" to "ok-4",
            ),
        )
        val opened = normalizer.normalize(
            visible + (E2eeKeys.ENC to seal(content)) + ("imageUrl" to "https://visible/x.png"),
        ) as E2eeNormalized.Opened
        assertEquals("Sealed", opened.title)
        assertEquals("Sealed body", opened.body)
        val data = opened.data
        assertEquals("New message", data["title"])
        assertEquals("Open the app to read it", data["body"])
        assertEquals("https://visible/x.png", data["imageUrl"])
        assertTrue(data.keys.none { it.startsWith("sinch.push.env.") })
        assertEquals("ok-1", data["sinch.push.env"])
        assertEquals("ok-2", data["sinch.push.envelope"])
        assertEquals("ok-3", data["image_url"])
        assertEquals("ok-4", data["Title"])
    }

    /** H8: with no visible `title` the sealed metadata cannot supply one either. */
    @Test
    fun metadataCannotSupplyATitleWhenThePushHasNone() {
        val text = seal(Proto.content("T", sealedAt = now, metadata = mapOf("title" to "evil", "body" to "evil", "imageUrl" to "evil")))
        val opened = normalizer.normalize(mapOf(E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        assertNull(opened.data["title"])
        assertNull(opened.data["body"])
        assertNull(opened.data["imageUrl"])
    }

    /** H6: a hint is followed only when a key could open what comes back. */
    @Test
    fun aHintWithNoKeyIsNoKeyBeforeAnythingIsFetched() {
        val input = visible + (E2eeKeys.FETCH to "tok") + (E2eeKeys.SID to sid)
        held = E2eeHeldKeys.Keys(emptyList())
        val none = normalizer.normalize(input) as E2eeNormalized.Failed
        assertEquals(E2eeCode.NO_KEY, none.code)
        assertFalse(none.transient)
        assertFalse(none.data.containsKey(E2eeKeys.FETCH))
        assertEquals("New message", none.data["title"])
        held = E2eeHeldKeys.Unavailable
        val locked = normalizer.normalize(input) as E2eeNormalized.Failed
        assertEquals(E2eeCode.NO_KEY, locked.code)
        assertTrue("before first unlock must not arm the re-subscribe", locked.transient)
        // With a key it is a ticket again, and a key of another installation is no key (N4).
        held = E2eeHeldKeys.Keys(listOf(record))
        assertTrue(normalizer.normalize(input) is E2eeNormalized.Fetch)
        val other = E2eeNormalizer(E2eeOpener({ held }, { now }, { "another-install" }), seen)
        assertEquals(E2eeCode.NO_KEY, (other.normalize(input) as E2eeNormalized.Failed).code)
    }

    /** N4 / E15: a held key of another installation is never used to open. */
    @Test
    fun aHeldKeyOfAnotherInstallationIsNeverUsedWhenTheInstallationIsKnown() {
        val text = seal(Proto.content("T", sealedAt = now))
        fun outcome(installation: String?): String = try {
            E2eeOpener({ held }, { now }, { installation }).open(text)
            "opened"
        } catch (e: E2eeException) {
            e.code.wire
        }
        assertEquals("opened", outcome(installationId))
        assertEquals("unknown installation filters nothing", "opened", outcome(null))
        assertEquals("no_key", outcome("another-install"))
    }

    /** S2 / H6: the bytes entry point refuses more than 32 891 bytes before it parses anything. */
    @Test
    fun theBytesEntryPointRejectsAnOversizedEnvelopeBeforeParsingAndOpensAGoodOne() {
        val opener = E2eeOpener({ held }, { now })
        val text = seal(Proto.content("T", sealedAt = now))
        val bytes = Base64Url.decode(text)!!
        assertEquals("T", opener.open(bytes).content.title)
        val oversized = ByteArray(E2eeEnvelope.MAX_BINARY_LENGTH + 1) { 1 }
        for (keys in listOf(E2eeHeldKeys.Keys(emptyList()), E2eeHeldKeys.Unavailable)) {
            held = keys
            val error = try { opener.open(oversized); null } catch (e: E2eeException) { e.code }
            assertEquals("bad_envelope wins over no_key: size comes first", E2eeCode.BAD_ENVELOPE, error)
        }
        held = E2eeHeldKeys.Keys(emptyList())
        val noKey = try { opener.open(bytes); null } catch (e: E2eeException) { e.code }
        assertEquals(E2eeCode.NO_KEY, noKey)
    }

    /** S1: a sealer that goes over the plaintext cap (32 768 bytes) is malformed, over a real Tink round trip. */
    @Test
    fun aSealedPlaintextOverTheCapIsMalformedContentAndAtTheCapOpens() {
        val sealedAt = Proto.int64(5, now)
        // An unknown length-delimited field (1-byte tag + 3-byte length + zeros) pads the content to `total` bytes.
        fun content(total: Int): ByteArray {
            val unknown = total - sealedAt.size
            return Proto.tag(12, 2) + Proto.varint((unknown - 4).toLong()) + ByteArray(unknown - 4) + sealedAt
        }
        val atCap = content(32768)
        assertEquals(32768, atCap.size)
        assertTrue(normalizer.normalize(mapOf(E2eeKeys.ENC to seal(atCap))) is E2eeNormalized.Opened)
        val over = content(32769)
        assertEquals(32769, over.size)
        val failed = normalizer.normalize(mapOf(E2eeKeys.ENC to seal(over))) as E2eeNormalized.Failed
        assertEquals(E2eeCode.MALFORMED_CONTENT, failed.code)
        assertFalse(failed.transient)
        assertEquals("only the one at the cap was recorded", 1, seen.size())
    }

    @Test
    fun aWireSuppliedDecIsNeverDecisiveAndIsRemovedWhenThereIsAnEnvelope() {
        // `dec` alone does not make it a sealed push.
        assertTrue(normalizer.normalize(mapOf(E2eeKeys.DEC to "1")) is E2eeNormalized.Plain)
        // With an envelope it is dropped, and the push is opened anyway (no "already decrypted" shortcut).
        val text = seal(Proto.content("T", "B", sealedAt = now))
        val opened = normalizer.normalize(visible + (E2eeKeys.ENC to text) + (E2eeKeys.DEC to "1")) as E2eeNormalized.Opened
        assertFalse(opened.data.containsKey(E2eeKeys.DEC))
        assertEquals("T", opened.title)
    }

    @Test
    fun anOpenedPushMergesContentOverTheVisibleKeysAndStripsEncFetchAndKid() {        val content = Proto.content(
            title = "Hi", body = "There", imageUrl = "https://x/y.png", sealedAt = now - 10,
            metadata = mapOf(
                "protobufPayload" to "UEFZ", "uuid" to "u-1", "sinch.push.kind" to "otp", "sinch.push.otp.request_id" to "r-1",
                // None of these may win or appear:
                E2eeKeys.OWNER to "attacker", E2eeKeys.MESSAGE_ID to "evil", E2eeKeys.SUBSCRIBER_ID to "evil",
                E2eeKeys.ENC to "x", E2eeKeys.FETCH to "x", E2eeKeys.KID to "x", E2eeKeys.SID to "x", E2eeKeys.DEC to "x",
                E2eeKeys.E2EE to "x", "custom" to "app-value",
            ),
        )
        val text = seal(content)
        val opened = normalizer.normalize(visible + (E2eeKeys.ENC to text) + (E2eeKeys.FETCH to "tok") + (E2eeKeys.SID to "vis")) as E2eeNormalized.Opened
        assertEquals("Hi", opened.title)
        assertEquals("There", opened.body)
        assertEquals("https://x/y.png", opened.imageUrl)
        assertEquals(sid, opened.sid)
        assertEquals(kid, opened.kid)
        assertFalse(opened.duplicate)
        val data = opened.data
        assertEquals("sinch", data[E2eeKeys.OWNER])
        assertEquals("msg-1", data[E2eeKeys.MESSAGE_ID])
        assertEquals("sub-1", data[E2eeKeys.SUBSCRIBER_ID])
        assertEquals("vis", data[E2eeKeys.SID]) // the visible informational sid stays, content cannot replace it
        assertEquals("UEFZ", data["protobufPayload"])
        assertEquals("otp", data["sinch.push.kind"])
        assertEquals("r-1", data["sinch.push.otp.request_id"])
        assertEquals("app-value", data["custom"])
        for (stripped in listOf(E2eeKeys.ENC, E2eeKeys.FETCH, E2eeKeys.KID, E2eeKeys.DEC, E2eeKeys.E2EE)) {
            assertFalse("$stripped must not reach the caller", data.containsKey(stripped))
        }
    }

    /** Native parity (D5): a metadata key the visible map holds wins only if it is a content key; `aps` is reserved. */
    @Test
    fun aVisibleKeyIsReplacedByMetadataOnlyWhenItIsAContentKeyAndApsIsReserved() {
        val content = Proto.content(
            title = "T", sealedAt = now,
            metadata = mapOf(
                "custom" to "from-metadata", "sinch.push.kind" to "otp", "uuid" to "u-meta",
                "sinch.push.otp.code" to "123456", "protobufType" to "pt-meta",
                E2eeKeys.APS to "evil", "fresh" to "new",
            ),
        )
        val input = visible + mapOf(
            E2eeKeys.ENC to seal(content), "custom" to "from-visible", "sinch.push.kind" to "plain", "uuid" to "u-vis",
            "sinch.push.otp.code" to "000000", "protobufType" to "pt-vis",
        )
        val data = (normalizer.normalize(input) as E2eeNormalized.Opened).data
        assertEquals("a non-content visible key stays", "from-visible", data["custom"])
        assertEquals("otp", data["sinch.push.kind"])
        assertEquals("u-meta", data["uuid"])
        assertEquals("123456", data["sinch.push.otp.code"])
        assertEquals("pt-meta", data["protobufType"])
        assertEquals("a key the push lacks is filled", "new", data["fresh"])
        assertFalse("aps is reserved", data.containsKey(E2eeKeys.APS))
        // With a visible aps the visible one stays too.
        val withAps = (normalizer.normalize(visible + (E2eeKeys.ENC to seal(content)) + (E2eeKeys.APS to "vis-aps")) as E2eeNormalized.Opened).data
        assertEquals("vis-aps", withAps[E2eeKeys.APS])
        // RN keeps `dec` out of JS data (D11), unlike native, which sets it to "1" after an open.
        assertFalse(data.containsKey(E2eeKeys.DEC))
    }

    @Test
    fun metadataCannotSupplyOwnerWhenThePushHasNone() {
        val text = seal(Proto.content("T", sealedAt = now, metadata = mapOf(E2eeKeys.OWNER to "sinch")))
        val opened = normalizer.normalize(mapOf(E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        assertFalse(opened.data.containsKey(E2eeKeys.OWNER))
    }

    @Test
    fun anEmptyTitleOrBodyKeepsTheFallbackAndAnEmptyImageMeansNone() {
        val text = seal(Proto.content(title = "", body = "Only body", sealedAt = now))
        val opened = normalizer.normalize(visible + (E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        assertNull(opened.title)
        assertEquals("Only body", opened.body)
        assertNull(opened.imageUrl)
        assertEquals("New message", opened.data["title"]) // the fallback key of the visible push is untouched
    }

    @Test
    fun theSameEnvelopeTwiceIsADuplicateTheSecondTimeButStillOpens() {
        val text = seal(Proto.content("T", sealedAt = now))
        val first = normalizer.normalize(visible + (E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        val second = normalizer.normalize(visible + (E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        assertFalse(first.duplicate)
        assertTrue(second.duplicate)
        assertEquals("T", second.title)
        assertEquals(1, seen.size())
    }

    @Test
    fun aFailedOpenLeavesNoEntryAndReportsItsCode() {
        // A forged or damaged envelope must not poison the set (F8).
        val good = seal(Proto.content("T", sealedAt = now))
        val damaged = good.dropLast(4) + "AAAA"
        val failed = normalizer.normalize(visible + (E2eeKeys.ENC to damaged)) as E2eeNormalized.Failed
        assertEquals(E2eeCode.DECRYPT_FAILED, failed.code)
        assertFalse(failed.transient)
        assertEquals(0, seen.size())
        assertEquals(0, encStorage.saves)
        assertFalse(failed.data.containsKey(E2eeKeys.ENC))
        assertFalse(failed.data.containsKey(E2eeKeys.KID))
        assertEquals("New message", failed.data["title"]) // the fallback stays

        val stale = seal(Proto.content("T", sealedAt = now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS - 1))
        assertEquals(E2eeCode.STALE, (normalizer.normalize(mapOf(E2eeKeys.ENC to stale)) as E2eeNormalized.Failed).code)
        val malformed = seal(Proto.string(1, "a") + Proto.string(1, "b"))
        assertEquals(E2eeCode.MALFORMED_CONTENT, (normalizer.normalize(mapOf(E2eeKeys.ENC to malformed)) as E2eeNormalized.Failed).code)
        assertEquals("a failed open never reaches the set", 0, seen.size())
    }

    @Test
    fun aMissingSealedAtIsStale() {
        val text = seal(Proto.string(1, "T")) // no field 5: counts as 0
        assertEquals(E2eeCode.STALE, (normalizer.normalize(mapOf(E2eeKeys.ENC to text)) as E2eeNormalized.Failed).code)
    }

    @Test
    fun theStalenessBoundaryIsExactlyTheMaxAgeInclusive() {
        val boundary = seal(Proto.content("T", sealedAt = now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS))
        assertTrue(normalizer.normalize(mapOf(E2eeKeys.ENC to boundary)) is E2eeNormalized.Opened)
        val over = seal(Proto.content("T", sealedAt = now - E2eeOpener.MAX_ENVELOPE_AGE_SECONDS - 1))
        assertEquals(E2eeCode.STALE, (normalizer.normalize(mapOf(E2eeKeys.ENC to over)) as E2eeNormalized.Failed).code)
        // An envelope from the future is not stale; a sealed_at that would overflow a subtraction is.
        val future = seal(Proto.content("T", sealedAt = now + 3600))
        assertTrue(normalizer.normalize(mapOf(E2eeKeys.ENC to future)) is E2eeNormalized.Opened)
        val minimum = seal(Proto.content("T", sealedAt = Long.MIN_VALUE))
        assertEquals(E2eeCode.STALE, (normalizer.normalize(mapOf(E2eeKeys.ENC to minimum)) as E2eeNormalized.Failed).code)
    }

    @Test
    fun aTamperedHeaderFailsTheAeadAndAnUnknownKidIsNotConfusedWithIt() {
        // info binds the header: sealed with another sid in `info` than the one written.
        val other = byteArrayOf(1, 1) + E2eeHpke.kid(pk) + byteArrayOf(3) + "abc".toByteArray()
        val tampered = seal(Proto.content("T", sealedAt = now), infoHeader = other)
        assertEquals(E2eeCode.DECRYPT_FAILED, (normalizer.normalize(mapOf(E2eeKeys.ENC to tampered)) as E2eeNormalized.Failed).code)
        val unknownKid = seal(Proto.content("T", sealedAt = now), headerKid = ByteArray(8) { 9 })
        assertEquals(E2eeCode.UNKNOWN_KID, (normalizer.normalize(mapOf(E2eeKeys.ENC to unknownKid)) as E2eeNormalized.Failed).code)
    }

    @Test
    fun noKeyAtAllIsNoKeyAndAnUnreadableStoreIsTransient() {
        val text = seal(Proto.content("T", sealedAt = now))
        held = E2eeHeldKeys.Keys(emptyList())
        val none = normalizer.normalize(mapOf(E2eeKeys.ENC to text)) as E2eeNormalized.Failed
        assertEquals(E2eeCode.NO_KEY, none.code)
        assertFalse(none.transient)
        held = E2eeHeldKeys.Unavailable
        val locked = normalizer.normalize(mapOf(E2eeKeys.ENC to text)) as E2eeNormalized.Failed
        assertEquals(E2eeCode.NO_KEY, locked.code)
        assertTrue("before first unlock must not arm the re-subscribe", locked.transient)
    }

    @Test
    fun aHintGivesATicketAndNeverShowsTheTokenInItsDescription() {
        val result = normalizer.normalize(visible + (E2eeKeys.FETCH to "SECRETTOKEN0123456789") + (E2eeKeys.SID to sid)) as E2eeNormalized.Fetch
        assertEquals("SECRETTOKEN0123456789", result.ticket.token)
        assertEquals(sid, result.ticket.sid)
        assertFalse(result.data.containsKey(E2eeKeys.FETCH))
        assertFalse(result.data.containsKey(E2eeKeys.KID))
        assertFalse(result.ticket.toString().contains("SECRETTOKEN"))
        assertEquals(0, seen.size())
        // An empty token cannot be fetched.
        assertEquals(E2eeCode.FETCH_FAILED, (normalizer.normalize(mapOf(E2eeKeys.FETCH to "")) as E2eeNormalized.Failed).code)
    }

    @Test
    fun normalizingTheResultAgainIsANoOp() {
        val text = seal(Proto.content("T", sealedAt = now))
        val opened = normalizer.normalize(visible + (E2eeKeys.ENC to text)) as E2eeNormalized.Opened
        assertEquals(opened.data, (normalizer.normalize(opened.data) as E2eeNormalized.Plain).data)
    }
}
