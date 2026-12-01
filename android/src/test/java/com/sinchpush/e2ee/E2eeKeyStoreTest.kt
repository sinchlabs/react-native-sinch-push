package com.sinchpush.e2ee

import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The key lifecycle of CONTRACT E14, E15, F5, F9 and the part 4 "store logic" row, on fakes. */
class E2eeKeyStoreTest {

    private val day = 24L * 3600
    private var now = 1_000_000L
    private val keys = CountingKeys()
    private val storage = FakeRecordStorage()
    private val markers = FakeMarkerStorage()
    private var wipes = 0
    private var capable = true
    private var installation: String? = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8"

    private fun store() = E2eeKeyStore(
        storage = storage,
        markers = markers,
        nowSeconds = { now },
        installationId = { installation },
        capable = { capable },
        generatePrivateKey = keys::next,
        onWipe = { wipes++ },
        monotonicMs = { mono },
    )

    /** The record cache's clock (A3). */
    private var mono = 0L

    private fun E2eeKeyStore.ready(appId: String = "app", userId: String = "user"): E2eeKeyStore =
        also { it.bindIdentity(appId, userId) }

    private fun E2eeKeyStore.offer(appId: String = "app") = getKey(appId) as E2eeKeyOffer.Key

    private fun held(store: E2eeKeyStore) = (store.heldKeys() as E2eeHeldKeys.Keys).records

    @Test
    fun aSecondPendingKeyFromADamagedFileIsDroppedAndTheNewestIsOffered() {
        val s = store().ready()
        val first = s.offer()
        val older = storage.stored!!.single()
        // A damaged file: a second pending record, newer than the first.
        now += 50
        val newer = older.copy(kid = "bmV3ZXJrZXk", sk = keys.next(), createdAtSeconds = now)
        storage.stored = listOf(older, newer)

        val offered = store().ready().offer()

        assertEquals(newer.kid, offered.keyId)
        assertTrue(first.keyId != offered.keyId)
        assertEquals(listOf(newer.kid), storage.stored!!.map { it.kid })
    }

    @Test
    fun theFirstKeyIsPendingAndKeptUntilASubscribeConfirmsIt() {
        val s = store().ready()
        val first = s.offer()
        assertEquals(32, first.publicKey.size)
        assertEquals(Base64Url.encode(E2eeHpke.kid(first.publicKey)), first.keyId)
        assertEquals(now, first.createdAtSeconds)
        assertEquals(listOf(E2eeKeyState.PENDING), held(s).map { it.state })
        assertNull(held(s).single().registeredAtSeconds)

        // A Subscribe that failed: the next attempt resends the same key, nothing stacks.
        now += 100
        val again = s.offer()
        assertEquals(first.keyId, again.keyId)
        assertEquals(1, held(s).size)
    }

    @Test
    fun confirmPromotesToCurrentAndSetsRegisteredAtAndTheMarker() {
        val s = store().ready()
        val first = s.offer()
        now += 50
        assertTrue(s.confirmKey(first.keyId))
        val record = held(s).single()
        assertEquals(E2eeKeyState.CURRENT, record.state)
        assertEquals(now, record.registeredAtSeconds)
        assertTrue(s.markers().registeredOnce)
        // Confirming again, or an unknown kid, changes nothing.
        assertFalse(s.confirmKey(first.keyId))
        assertFalse(s.confirmKey("AAAAAAAAAAA"))
        assertEquals(first.keyId, s.offer().keyId)
    }

    @Test
    fun rotationStartsAtThirtyDaysFromRegisteredAtNotFromGeneration() {
        val s = store().ready()
        val first = s.offer()
        now += 40 * day // generated long before it was registered: age must not count from here
        s.confirmKey(first.keyId)
        now += 29 * day
        assertEquals(first.keyId, s.offer().keyId)
        now += 1 * day
        val second = s.offer()
        assertNotEquals(first.keyId, second.keyId)
        assertEquals(setOf(E2eeKeyState.CURRENT, E2eeKeyState.PENDING), held(s).map { it.state }.toSet())

        // The pending key is offered again and again; unregistered keys never stack.
        now += 5 * day
        assertEquals(second.keyId, s.offer().keyId)
        assertEquals(2, held(s).size)

        // The server acknowledged it: old current becomes previous, new one current.
        s.confirmKey(second.keyId)
        val states = held(s).associate { it.kid to it.state }
        assertEquals(E2eeKeyState.PREVIOUS, states[first.keyId])
        assertEquals(E2eeKeyState.CURRENT, states[second.keyId])
    }

    @Test
    fun theOldKeyStaysFourteenDaysAfterTheSuccessorWasRegisteredThenGoes() {
        val s = store().ready()
        val first = s.offer(); s.confirmKey(first.keyId)
        now += 31 * day
        val second = s.offer(); s.confirmKey(second.keyId)
        now += 13 * day
        assertEquals(setOf(first.keyId, second.keyId), held(s).map { it.kid }.toSet())
        now += 1 * day
        assertEquals(listOf(second.keyId), held(s).map { it.kid })
    }

    @Test
    fun aSecondRotationDropsTheOlderPrevious() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        now += 31 * day
        val b = s.offer(); s.confirmKey(b.keyId)
        now += 31 * day
        val c = s.offer(); s.confirmKey(c.keyId)
        // b is previous; a was already past its 14 days, and at confirm the older previous is deleted either way.
        assertEquals(setOf(b.keyId, c.keyId), held(s).map { it.kid }.toSet())
    }

    @Test
    fun theLastAcknowledgedKeyIsNeverDeleted() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        now += 400 * day // an idle device: the only key is far past rotation and stays
        assertEquals(listOf(a.keyId), held(s).map { it.kid })
        // A failed Subscribe for its successor leaves it in place and openable.
        val pending = s.offer()
        assertNotEquals(a.keyId, pending.keyId)
        now += 400 * day
        assertEquals(setOf(a.keyId, pending.keyId), held(s).map { it.kid }.toSet())
    }

    @Test
    fun aPreviousKeyWithNoCurrentIsTheLastAcknowledgedAndStays() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        val record = held(s).single()
        storage.stored = listOf(record.copy(state = E2eeKeyState.PREVIOUS))
        now += 100 * day
        assertEquals(listOf(a.keyId), held(s).map { it.kid })
    }

    @Test
    fun theOpenerAcceptsAPendingKid() {
        val s = store().ready()
        val pending = s.offer()
        val record = held(s).single()
        assertEquals(pending.keyId, record.kid)
        val opener = E2eeOpener({ s.heldKeys() }, { now })
        val sid = "01HZX0K9AGQ0M5T3V7W2YB6N4C"
        val text = TestSealer.seal(pending.publicKey, record.appId, record.installationId, sid, Proto.content("t", "b", sealedAt = now))
        assertEquals("t", opener.open(text).content.title)
    }

    @Test
    fun aUserHashMismatchWipesEveryKeyTheSeenSetAndTheMarkers() {
        val s = store().ready(userId = "alice")
        val a = s.offer(); s.confirmKey(a.keyId)
        assertTrue(s.markers().registeredOnce)
        assertFalse(s.bindIdentity("app", "alice")) // same user: nothing happens
        assertEquals(0, wipes)
        assertTrue(s.bindIdentity("app", "bob"))
        assertEquals(1, wipes)
        assertTrue(held(s).isEmpty())
        assertEquals(E2eeMarkers(), s.markers())
        // Another app id with the same user id is another identity too.
        val b = s.offer(); s.confirmKey(b.keyId)
        assertTrue(s.bindIdentity("other-app", "bob"))
    }

    @Test
    fun theUserHashIsHexSha256OfAppIdZeroUserId() {
        val expected = java.security.MessageDigest.getInstance("SHA-256")
            .digest("app".toByteArray() + byteArrayOf(0) + "user".toByteArray())
            .joinToString("") { "%02x".format(it) }
        assertEquals(expected, E2eeKeyStore.userHash("app", "user"))
        assertEquals(64, expected.length)
        // The raw user id is never stored.
        val s = store().ready()
        s.offer()
        assertFalse(E2eeRecordCodec.encode(storage.stored!!).contains("user\n"))
        assertEquals(expected, storage.stored!!.single().userHash)
    }

    @Test
    fun logoutDeletesKeysAndNeverWithdraws() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        assertTrue(s.markers().registeredOnce)
        s.clear()
        assertTrue(held(s).isEmpty())
        assertEquals(E2eeMarkers(), s.markers()) // no withdraw pending
        assertEquals(E2eeKeyOffer.None, s.getKey("app")) // nothing until a new identity is bound
        assertEquals(1, wipes)
        // The next login makes a new key.
        s.bindIdentity("app", "next")
        assertNotEquals(a.keyId, s.offer().keyId)
    }

    @Test
    fun withdrawIsDrivenByTheTwoMarkersAndKeysGoOnlyAfterItSucceeded() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        capable = false // the host stopped forwarding FCM, or the platform lost the capability
        assertEquals(E2eeKeyOffer.Withdraw, s.getKey("app"))
        assertEquals(E2eeMarkers(registeredOnce = true, withdrawPending = true), s.markers())
        // Offered on every call until confirmed; the keys are still there so in-flight envelopes open.
        assertEquals(E2eeKeyOffer.Withdraw, s.getKey("app"))
        assertEquals(listOf(a.keyId), held(s).map { it.kid })
        assertEquals(0, wipes)
        s.confirmWithdraw()
        assertTrue(held(s).isEmpty())
        assertEquals(E2eeMarkers(), s.markers())
        assertEquals(1, wipes)
        assertEquals(E2eeKeyOffer.None, s.getKey("app")) // nothing was ever registered since
    }

    @Test
    fun noCapabilityAndNoRegistrationIsSimplyNoKey() {
        capable = false
        val s = store().ready()
        assertEquals(E2eeKeyOffer.None, s.getKey("app"))
        assertEquals(E2eeMarkers(), s.markers())
        assertTrue(held(s).isEmpty())
    }

    @Test
    fun theMarkersSurviveAKeyWipeOfTheRecordItself() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        storage.delete() // the record file vanishes (a lost Keystore key, a cleared folder)
        capable = false
        assertEquals(E2eeKeyOffer.Withdraw, s.getKey("app"))
    }

    @Test
    fun anUnreadableStoreWhileTheCapabilityHoldsRegeneratesAndNeverWithdraws() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        storage.read = E2eeStorageRead.Unreadable
        val fresh = s.getKey("app")
        assertTrue(fresh is E2eeKeyOffer.Key)
        assertNotEquals(a.keyId, (fresh as E2eeKeyOffer.Key).keyId)
        assertFalse(s.markers().withdrawPending)
    }

    @Test
    fun aTransientlyUnavailableStoreChangesNothing() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        val writesBefore = storage.writes
        storage.read = E2eeStorageRead.Unavailable
        assertEquals(E2eeKeyOffer.None, s.getKey("app"))
        assertEquals(E2eeHeldKeys.Unavailable, s.heldKeys())
        assertFalse(s.confirmKey(a.keyId))
        assertEquals(writesBefore, storage.writes)
        assertEquals(0, storage.deletes)
        assertEquals(E2eeMarkers(registeredOnce = true), s.markers())
    }

    // ---- A3: the key-record cache (30 s positive, 5 s negative, dropped by every write, delete and wipe)

    @Test
    fun heldKeysAreServedFromAShortCacheThatEveryChangeAndTheWipeDrop() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        held(s)
        val reads = storage.reads
        repeat(5) { held(s); s.identityKey() }
        assertEquals("one Keystore read serves every call inside the TTL", reads, storage.reads)

        mono += E2eeKeyStore.CACHE_TTL_MS + 1
        held(s)
        assertEquals("the cache is short-lived", reads + 1, storage.reads)

        // A write drops it: the new pending key is visible at once.
        val b = s.offer()
        assertTrue(b.keyId in held(s).map { it.kid })

        // A wipe drops it: nothing is served from a cache of keys that are gone.
        val before = storage.reads
        held(s)
        s.clear()
        assertTrue("wiped, and not served from the cache", held(s).isEmpty())
        assertTrue(storage.reads > before)
    }

    @Test
    fun aFailedReadIsCachedBrieflyAndAChangeDropsIt() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        mono += E2eeKeyStore.CACHE_TTL_MS + 1 // the positive cache is out of the way
        storage.read = E2eeStorageRead.Unavailable
        val reads = storage.reads
        assertEquals(E2eeHeldKeys.Unavailable, s.heldKeys())
        assertEquals(E2eeHeldKeys.Unavailable, s.heldKeys())
        assertEquals("a failing Keystore is asked once, not for every frame", reads + 1, storage.reads)

        mono += E2eeKeyStore.NEGATIVE_CACHE_TTL_MS - 1
        assertEquals(E2eeHeldKeys.Unavailable, s.heldKeys())
        assertEquals(reads + 1, storage.reads)

        mono += 2 // past the 5 s: asked again, and the store is back
        storage.read = E2eeStorageRead.Empty
        assertEquals(listOf(a.keyId), held(s).map { it.kid })
        assertEquals(reads + 2, storage.reads)
    }

    @Test
    fun aWriteDropsTheCachedFailureLikeTheCachedKeys() {
        val s = store().ready()
        mono += E2eeKeyStore.CACHE_TTL_MS + 1
        storage.read = E2eeStorageRead.Unreadable
        assertTrue(held(s).isEmpty()) // cached as a failure
        storage.read = E2eeStorageRead.Empty
        val offered = s.offer() // getKey reads fresh and writes: both drop the cache
        assertEquals(listOf(offered.keyId), held(s).map { it.kid })
    }

    @Test
    fun theCacheHandsOutCopiesOfThePrivateKeysSoACallerMayZeroThem() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        val first = held(s).single()
        java.util.Arrays.fill(first.sk, 0)
        assertFalse("zeroing a copy leaves the cached key intact", held(s).single().sk.all { it == 0.toByte() })
    }

    @Test
    fun anOpenerThatOwnsItsKeysZeroesThemAfterUseAndASharedListIsLeftAlone() {
        val rig = E2eeRig()
        try {
            val text = rig.seal(title = "t")
            val seen = mutableListOf<E2eeKeyRecord>()
            val owning = E2eeOpener(
                keys = { (rig.keyStore.heldKeys() as E2eeHeldKeys.Keys).also { seen.addAll(it.records) } },
                nowSeconds = { rig.now }, installationId = { rig.installation }, ownsKeys = true,
            )
            owning.open(text)
            assertTrue("the copies the open used are zeroed", seen.isNotEmpty() && seen.all { r -> r.sk.all { it == 0.toByte() } })

            // A snapshot reads once, serves every open, and is zeroed when the block ends.
            val snapshotSeen = mutableListOf<E2eeKeyRecord>()
            val owningSnap = E2eeOpener(
                keys = { (rig.keyStore.heldKeys() as E2eeHeldKeys.Keys).also { snapshotSeen.addAll(it.records) } },
                nowSeconds = { rig.now }, installationId = { rig.installation }, ownsKeys = true,
            )
            owningSnap.withSnapshot { reader ->
                reader.open(text, checkStaleness = false)
                reader.open(text, checkStaleness = false)
                assertTrue("not zeroed while the snapshot is in use", snapshotSeen.none { r -> r.sk.all { it == 0.toByte() } })
            }
            assertTrue("the keys were read once for the whole list", snapshotSeen.size == 1)
            assertTrue(snapshotSeen.all { r -> r.sk.all { it == 0.toByte() } })

            // A source that shares one list (the vector tests) is never zeroed.
            val shared = (rig.keyStore.heldKeys() as E2eeHeldKeys.Keys)
            E2eeOpener({ shared }, { rig.now }, { rig.installation }).open(text, checkStaleness = false)
            assertFalse(shared.records.single().sk.all { it == 0.toByte() })
        } finally {
            rig.release()
        }
    }

    @Test
    fun aRecordForAnotherAppOrInstallationIsDiscardedAndReplaced() {
        val s = store().ready()
        val a = s.offer(); s.confirmKey(a.keyId)
        installation = "00000000-0000-4000-8000-000000000000" // reinstall with a new id, the old record survived (K7)
        val b = s.offer()
        assertNotEquals(a.keyId, b.keyId)
        assertEquals(listOf(b.keyId), held(s).map { it.kid })
        assertEquals(installation, held(s).single().installationId)
    }

    @Test
    fun noInstallationIdOrNoBoundIdentityMeansNoKey() {
        installation = null
        assertEquals(E2eeKeyOffer.None, store().ready().getKey("app"))
        installation = "x"
        assertEquals(E2eeKeyOffer.None, store().getKey("app")) // identity never bound
        assertEquals(E2eeKeyOffer.None, store().ready().getKey("another-app")) // not the bound app
    }

    @Test
    fun aStorageThatCannotWriteOffersNoKey() {
        storage.canWrite = false // API 21-22: no Keystore AES key to wrap the record with
        assertEquals(E2eeKeyOffer.None, store().ready().getKey("app"))
    }

    @Test
    fun theRecordTextRoundTripsAndNeverShowsTheKeyInToString() {
        val s = store().ready(appId = "App|With/odd charsé")
        s.getKey("App|With/odd charsé")
        val records = storage.stored!!
        assertEquals(records, E2eeRecordCodec.decode(E2eeRecordCodec.encode(records)))
        assertFalse(records.single().toString().contains(records.single().sk.joinToString("") { "%02x".format(it) }))
        assertNull(E2eeRecordCodec.decode("garbage"))
        assertNull(E2eeRecordCodec.decode("e2ee-keys-v1\na|b"))
    }

    @Test
    fun theKeystoreBackedStorageMapsCipherOutcomesToTheStoreStates() {
        val dir = Files.createTempDirectory("e2ee").toFile()
        val cipher = FakeCipher()
        val file = java.io.File(dir, "e2ee-keys")
        val backed = KeystoreE2eeRecordStorage(file, cipher)
        assertEquals(E2eeStorageRead.Empty, backed.read())

        val s = E2eeKeyStore(backed, markers, { now }, { installation }, { capable }, keys::next)
        s.bindIdentity("app", "user")
        val offered = s.getKey("app") as E2eeKeyOffer.Key
        assertTrue(file.isFile)
        assertTrue(file.readText().startsWith("enc(")) // what is on disk is the cipher's output, not the record text
        val read = backed.read() as E2eeStorageRead.Records
        assertEquals(offered.keyId, read.records.single().kid)

        cipher.read = "undecryptable"; assertEquals(E2eeStorageRead.Unreadable, backed.read())
        cipher.read = "missing"; assertEquals(E2eeStorageRead.Unreadable, backed.read())
        cipher.read = "unavailable"; assertEquals(E2eeStorageRead.Unavailable, backed.read())
        cipher.read = "ok"
        file.writeText("enc(not a record)"); assertEquals(E2eeStorageRead.Unreadable, backed.read())
        cipher.canEncrypt = false
        assertFalse(backed.write(emptyList()))
        backed.delete(); assertEquals(E2eeStorageRead.Empty, backed.read())
        dir.deleteRecursively()
    }

    @Test
    fun failedDeletionIsPersistedAndRetriedByTheNextStorageInstance() {
        val dir = Files.createTempDirectory("e2ee-retired").toFile()
        try {
            val file = java.io.File(dir, "keys").apply { mkdir() }
            val blocker = java.io.File(file, "undeletable").apply { writeText("blocks directory deletion") }
            val tombstone = java.io.File(dir, "keys.retired")
            val storage = KeystoreE2eeRecordStorage(file, FakeCipher())
            assertTrue(runCatching { storage.delete() }.isFailure)
            assertTrue(tombstone.isFile)
            val restarted = KeystoreE2eeRecordStorage(file, FakeCipher())
            assertEquals(E2eeStorageRead.Unavailable, restarted.read())
            assertTrue(blocker.delete())
            assertEquals(E2eeStorageRead.Empty, restarted.read())
            assertFalse(tombstone.exists())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun aWriteAfterAMissingKeystoreKeyIsEncryptedExpectingNoKeyAndAReadableReadEndsTheGuard() {
        val dir = Files.createTempDirectory("e2ee").toFile()
        val cipher = FakeCipher()
        val backed = KeystoreE2eeRecordStorage(java.io.File(dir, "e2ee-keys"), cipher)
        val record = E2eeKeyRecord("kid", ByteArray(32) { 1 }, E2eeKeyState.CURRENT, 1L, 1L, "app", "inst", "user")
        assertTrue(backed.write(listOf(record)))
        assertFalse("no fault seen: no guard", cipher.lastExpectNoKey)

        // A binder fault answers "key missing": the next write must not mint a key over the registered record.
        cipher.read = "missing"
        assertEquals(E2eeStorageRead.Unreadable, backed.read())
        assertTrue(backed.write(listOf(record)))
        assertTrue("the write after a missing key is guarded (R2)", cipher.lastExpectNoKey)
        assertTrue("the write landed, so the guard is spent", backed.write(listOf(record)) && !cipher.lastExpectNoKey)

        // delete keeps the guard (it says what the Keystore reported, not what the file holds); a readable read ends it.
        cipher.read = "missing"
        backed.read()
        backed.delete()
        backed.write(listOf(record))
        assertTrue("the guard survived the delete", cipher.lastExpectNoKey)
        cipher.read = "missing"
        backed.read()
        cipher.read = "ok"
        assertTrue(backed.read() is E2eeStorageRead.Records)
        backed.write(listOf(record))
        assertFalse(cipher.lastExpectNoKey)
        dir.deleteRecursively()
    }

    @Test
    fun theMarkerFileHoldsOnlyTheMarkersAndIsGoneWhenBothAreClear() {
        val dir = Files.createTempDirectory("e2ee").toFile()
        val file = java.io.File(dir, "e2ee-markers")
        val m = FileE2eeMarkerStorage(file)
        assertEquals(E2eeMarkers(), m.read())
        m.write(E2eeMarkers(registeredOnce = true))
        assertEquals(E2eeMarkers(registeredOnce = true), FileE2eeMarkerStorage(file).read())
        m.write(E2eeMarkers(registeredOnce = true, withdrawPending = true))
        assertEquals(E2eeMarkers(registeredOnce = true, withdrawPending = true), FileE2eeMarkerStorage(file).read())
        m.write(E2eeMarkers())
        assertFalse(file.exists())
        dir.deleteRecursively()
    }
}
