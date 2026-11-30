package com.sinchpush

import java.io.IOException
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Request
import okhttp3.Response
import okio.Timeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

class OtpMediaLoaderTest {
  private val origin = OtpMediaLoader.httpsUrl("https://images.example.test/otp/logo.png")!!

  @Test
  fun acceptsOnlyAbsoluteHttpsUrlsWithAHostAndNoCredentials() {
    assertEquals("images.example.test", origin.host)
    listOf(
      "http://images.example.test/logo.png",
      "//images.example.test/logo.png",
      "https:///logo.png",
      "https://user:secret@images.example.test/logo.png",
      "https://@images.example.test/logo.png",
      "https://images.example.test:99999/logo.png",
      "https://images.example.test\\logo.png",
      " https://images.example.test/logo.png ",
      "https://images.example.test/" + "a".repeat(2048),
    ).forEach { assertNull(OtpMediaLoader.httpsUrl(it)) }
  }

  @Test
  fun validatesEachRedirectAndBoundsTheChain() {
    fun next(location: String, hops: Int = 0) = OtpMediaLoader.redirectUrl(origin, location, hops)
    assertEquals("https://images.example.test/illustration.jpg", next("../illustration.jpg").toString())
    assertEquals("cdn.example.test", next("https://cdn.example.test/logo.png", 2)?.host)
    assertNull(next("https://cdn.example.test/logo.png", 3))
    assertNull(next("http://cdn.example.test/logo.png"))
    assertNull(next("https://user:secret@cdn.example.test/logo.png"))
    assertNull(next("//@cdn.example.test/logo.png"))
    assertNull(next("\\cdn.example.test/logo.png"))
    assertNull(next("file:///logo.png"))
  }

  @Test
  fun cancellationStopsOnlyTheMatchingCallAndSettlesItWithNull() {
    val calls = mutableListOf<PendingCall>()
    val loader = OtpMediaLoader { request -> PendingCall(request).also { calls += it } }
    val completed = mutableListOf<Pair<String, String?>>()
    loader.load(origin.toString(), "logo") { completed += "logo" to it }
    loader.load(origin.toString(), "image") { completed += "image" to it }

    loader.cancel("logo")
    loader.cancel("logo")
    assertTrue(calls[0].isCanceled())
    assertFalse(calls[1].isCanceled())
    assertEquals(listOf("logo" to null), completed)

    loader.cancel("image")
    assertTrue(calls[1].isCanceled())
    assertEquals(listOf("logo" to null, "image" to null), completed)
  }

  private class PendingCall(private val original: Request) : Call {
    private lateinit var callback: Callback
    private var canceled = false

    override fun enqueue(responseCallback: Callback) {
      callback = responseCallback
    }

    override fun cancel() {
      canceled = true
      callback.onFailure(this, IOException("canceled"))
    }

    override fun isCanceled(): Boolean = canceled
    override fun isExecuted(): Boolean = ::callback.isInitialized
    override fun request(): Request = original
    override fun timeout(): Timeout = Timeout.NONE
    override fun clone(): Call = PendingCall(original)
    override fun execute(): Response = error("Only asynchronous loads are used")
  }
}
