package com.sinchpush

import android.graphics.BitmapFactory
import android.util.Base64
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okio.Buffer

internal class OtpMediaLoader(private val calls: Call.Factory = client) {
  private val requests = ConcurrentHashMap<String, Call>()

  fun load(value: String, requestId: String, complete: (String?) -> Unit) {
    val url = httpsUrl(value)
    if (url == null) {
      complete(null)
      return
    }
    val call = calls.newCall(Request.Builder().url(url).build())
    requests.put(requestId, call)?.cancel()
    call.enqueue(object : Callback {
      override fun onFailure(call: Call, e: IOException) {
        requests.remove(requestId, call)
        complete(null)
      }

      override fun onResponse(call: Call, response: Response) {
        val image = response.use {
          try {
            if (call.isCanceled()) null else readImage(it)
          } catch (_: IOException) {
            null
          }
        }
        complete(if (requests.remove(requestId, call)) image else null)
      }
    })
  }

  fun cancel(requestId: String) {
    requests.remove(requestId)?.cancel()
  }

  companion object {
    const val MAX_BYTES = 1_048_576L
    private const val MAX_REDIRECTS = 3
    private val absoluteAuthority = Regex("^(?:https?://|//)([^/?#]*)", RegexOption.IGNORE_CASE)
    private val redirectCodes = setOf(301, 302, 303, 307, 308)
    private val imageTypes = setOf("image/png", "image/jpeg", "image/gif", "image/webp")

    // A standalone client has no React Native cookie jar, credentials, logging
    // interceptor or disk cache. All hops share a single call deadline.
    private val client = OkHttpClient.Builder()
      .followRedirects(false)
      .followSslRedirects(false)
      .callTimeout(5, TimeUnit.SECONDS)
      .addInterceptor { chain ->
        var response = chain.proceed(chain.request())
        var hops = 0
        while (response.code in redirectCodes) {
          val next = redirectUrl(response.request.url, response.header("Location"), hops) ?: break
          response.close()
          response = chain.proceed(Request.Builder().url(next).build())
          hops++
        }
        response
      }
      .build()

    fun httpsUrl(value: String): HttpUrl? {
      if (value.length > 2048 || !value.startsWith("https://", ignoreCase = true) ||
        value.any { it.isWhitespace() || it.isISOControl() || it == '\\' }
      ) return null
      val authority = value.substring(8).takeWhile { it !in "/?#" }
      if (authority.isEmpty() || '@' in authority) return null
      return value.toHttpUrlOrNull()?.takeIf { it.isHttps && it.host.any { c -> c != '.' } }
    }

    fun redirectUrl(from: HttpUrl, location: String?, hops: Int): HttpUrl? {
      if (hops >= MAX_REDIRECTS || location.isNullOrEmpty() ||
        location.length > 2048 || location.any { it.isWhitespace() || it.isISOControl() || it == '\\' }
      ) return null
      val authority = absoluteAuthority.find(location)?.groupValues?.get(1)
      if (authority != null && (authority.isEmpty() || '@' in authority)) return null
      return from.resolve(location)?.let { httpsUrl(it.toString()) }
    }

    private fun readImage(response: Response): String? {
      if (!response.isSuccessful) return null
      val body = response.body ?: return null
      if (body.contentLength() > MAX_BYTES) return null
      val buffer = Buffer()
      val source = body.source()
      while (buffer.size <= MAX_BYTES) {
        val count = source.read(buffer, minOf(8192, MAX_BYTES + 1 - buffer.size))
        if (count == -1L) break
      }
      if (buffer.size == 0L || buffer.size > MAX_BYTES) return null
      val bytes = buffer.readByteArray()
      val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
      BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
      val mime = bounds.outMimeType
      val width = bounds.outWidth
      val height = bounds.outHeight
      if (mime !in imageTypes || width !in 1..4096 || height !in 1..4096 || width * height > 4_194_304) {
        return null
      }
      return "data:$mime;base64,${Base64.encodeToString(bytes, Base64.NO_WRAP)}"
    }
  }
}
