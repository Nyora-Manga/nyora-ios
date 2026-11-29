package com.nyora.ios.engine

import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody

/**
 * The single network seam that lets the JVM data-driven engine run under a GraalVM
 * native-image on iOS **without OkHttp's TLS/socket layer** — the one part of OkHttp
 * that does not survive AOT compilation to iOS cleanly (no BoringSSL/Conscrypt, no
 * JIT, Apple's networking wants URLSession).
 *
 * [NativeTransportInterceptor] is installed as the terminal application interceptor in
 * [IosEngineContext.httpClient]. The request lands here after the engine has applied its
 * source-specific headers. We hand it to [handler] — on iOS a Swift URLSession
 * callback wired up by [NyoraNativeEntry] — and synthesize an OkHttp [Response] from the
 * result. OkHttp never opens a socket.
 *
 * Transport facts (see NATIVE_IOS.md):
 *  - Cookies are managed by URLSession's HTTPCookieStorage, not an OkHttp CookieJar.
 *  - Cloudflare "Just a moment" interstitials are cleared on the Swift side: NyoraLocalEngine
 *    recognises the challenge response, runs NyoraCloudflareSolver (hidden WKWebView, interactive
 *    sheet when a human is needed) and retries with the earned cf_clearance and matching
 *    User-Agent before the response reaches this interceptor. That is why the iOS catalogue keeps
 *    Cloudflare Wall-B sources (CatalogueGate: ClientPlatform.IOS solves Cloudflare).
 */
object NativeHttpTransport {

    /** Synchronous request→response transport, implemented by the iOS entry over URLSession. */
    fun interface Handler {
        fun perform(request: NativeHttpRequest): NativeHttpResponse
    }

    @Volatile
    var handler: Handler? = null

    val isInstalled: Boolean get() = handler != null
}

data class NativeHttpRequest(
    val method: String,
    val url: String,
    val headers: Map<String, String>,
    val body: ByteArray?,
) {
    override fun equals(other: Any?): Boolean = this === other
    override fun hashCode(): Int = System.identityHashCode(this)
}

data class NativeHttpResponse(
    val status: Int,
    val headers: Map<String, String>,
    val body: ByteArray,
    val contentType: String? = null,
    val finalUrl: String? = null,
) {
    override fun equals(other: Any?): Boolean = this === other
    override fun hashCode(): Int = System.identityHashCode(this)
}

object NativeTransportInterceptor : Interceptor {
    override fun intercept(chain: Interceptor.Chain): Response {
        val handler = NativeHttpTransport.handler
            ?: return chain.proceed(chain.request()) // desktop/JVM fallback: normal OkHttp

        val request = chain.request()
        val bodyBytes: ByteArray? = request.body?.let { body ->
            val buffer = okio.Buffer()
            body.writeTo(buffer)
            buffer.readByteArray()
        }
        val headers = LinkedHashMap<String, String>(request.headers.size)
        for (i in 0 until request.headers.size) {
            headers[request.headers.name(i)] = request.headers.value(i)
        }

        val native = handler.perform(
            NativeHttpRequest(
                method = request.method,
                url = request.url.toString(),
                headers = headers,
                body = bodyBytes,
            )
        )

        val mediaType = native.contentType?.toMediaTypeOrNull()
        val responseRequest = native.finalUrl?.takeIf(String::isNotBlank)?.let { finalUrl ->
            runCatching { request.newBuilder().url(finalUrl).build() }.getOrNull()
        } ?: request
        val builder = Response.Builder()
            .request(responseRequest)
            .protocol(Protocol.HTTP_1_1)
            .code(native.status)
            .message(httpMessageFor(native.status))
            .body(native.body.toResponseBody(mediaType))
        native.headers.forEach { (k, v) -> builder.addHeader(k, v) }
        return builder.build()
    }

    private fun httpMessageFor(status: Int): String = when (status) {
        200 -> "OK"; 201 -> "Created"; 204 -> "No Content"
        301 -> "Moved Permanently"; 302 -> "Found"; 304 -> "Not Modified"
        400 -> "Bad Request"; 401 -> "Unauthorized"; 403 -> "Forbidden"; 404 -> "Not Found"
        429 -> "Too Many Requests"
        500 -> "Internal Server Error"; 502 -> "Bad Gateway"; 503 -> "Service Unavailable"
        else -> "HTTP $status"
    }
}
