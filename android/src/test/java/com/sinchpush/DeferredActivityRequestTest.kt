package com.sinchpush

import org.junit.Assert.assertEquals
import org.junit.Test

/** The POST_NOTIFICATIONS request made before an Activity is attached. */
class DeferredActivityRequestTest {

    private var activity: String? = null
    private val issued = mutableListOf<String>()
    private val request = DeferredActivityRequest({ activity }, { issued += it })

    @Test
    fun issuesAtOnceWhenAnActivityIsAttachedAndNotAgainOnResume() {
        activity = "a"
        request.request()
        request.onHostResume()

        assertEquals(listOf("a"), issued)
    }

    @Test
    fun requestsMadeWithoutAnActivityAreIssuedOnceOnTheFirstResumeThatHasOne() {
        request.request()
        request.request()
        request.onHostResume()
        assertEquals(emptyList<String>(), issued)

        activity = "a"
        request.onHostResume()
        request.onHostResume()

        assertEquals(listOf("a"), issued)
    }

    @Test
    fun resumeWithoutARequestIssuesNothing() {
        activity = "a"
        request.onHostResume()

        assertEquals(emptyList<String>(), issued)
    }
}
