package com.sinchpush

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OtpScreenSecurityTest {
    @Test
    fun hostThatAlreadyHadFlagSecureKeepsIt() {
        assertFalse(OtpScreenSecurity.shouldClearOnRestore(hostHadSecure = true))
    }

    @Test
    fun flagSetByTheOtpScreenIsCleared() {
        assertTrue(OtpScreenSecurity.shouldClearOnRestore(hostHadSecure = false))
    }
}
