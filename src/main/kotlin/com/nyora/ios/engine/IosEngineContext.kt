package com.nyora.ios.engine

import app.nyora.data.engine.AntiBotKind
import app.nyora.data.engine.DomNode
import app.nyora.data.engine.EngineContext
import app.nyora.data.engine.HtmlDocument
import app.nyora.data.engine.HttpRequest
import app.nyora.data.engine.HttpResponse
import app.nyora.data.engine.SourcePrefs
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.FormBody
import okhttp3.Headers.Companion.toHeaders
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.jsoup.Jsoup
import org.jsoup.nodes.Element
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/** Engine context whose OkHttp calls terminate in Swift's URLSession callback on iOS. */
internal class IosEngineContext(private val userAgent: String = USER_AGENT) : EngineContext {
    private val client = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .followRedirects(true)
        .followSslRedirects(true)
        .addInterceptor(NativeTransportInterceptor)
        .build()

    override val prefs: SourcePrefs = MemoryPrefs()

    override suspend fun http(request: HttpRequest): HttpResponse = withContext(Dispatchers.IO) {
        val headers = linkedMapOf(
            "User-Agent" to userAgent,
            "Accept" to "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language" to "en-US,en;q=0.9",
        ).apply { putAll(request.headers) }
        val builder = Request.Builder().url(request.url).headers(headers.toHeaders())
        when (request.method.uppercase()) {
            "POST" -> builder.post(when {
                request.form != null -> FormBody.Builder().apply {
                    request.form!!.forEach { (key, value) -> add(key, value) }
                }.build()
                request.body != null -> request.body!!.toRequestBody(
                    (headers.entries.firstOrNull { it.key.equals("Content-Type", true) }?.value
                        ?: "application/x-www-form-urlencoded").toMediaType(),
                )
                else -> FormBody.Builder().build()
            })
            "GET" -> builder.get()
            else -> builder.method(request.method.uppercase(), null)
        }
        client.newCall(builder.build()).execute().use { response ->
            HttpResponse(
                response.request.url.toString(), response.code, response.body?.string().orEmpty(),
                response.headers.toMultimap().mapValues { it.value.joinToString(", ") },
            )
        }
    }

    override fun parseHtml(html: String, baseUrl: String): HtmlDocument = IosDomNode(Jsoup.parse(html, baseUrl))
    override suspend fun solveAntiBot(kind: AntiBotKind, url: String): Map<String, String> = emptyMap()

    private class MemoryPrefs : SourcePrefs {
        private val values = ConcurrentHashMap<String, String>()
        override fun getString(key: String): String? = values[key]
        override fun putString(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
    }

    private class IosDomNode(private val element: Element) : HtmlDocument, DomNode {
        override fun select(cssQuery: String) = element.select(cssQuery).map(::IosDomNode)
        override fun selectFirst(cssQuery: String) = element.selectFirst(cssQuery)?.let(::IosDomNode)
        override fun attr(name: String) = element.attr(name)
        override fun text() = element.text()
        override fun data() = element.data()
        override fun baseUri() = element.baseUri()
        override fun tagName() = element.tagName()
        override fun parent() = element.parent()?.let(::IosDomNode)
        override fun lastElementSibling() = element.parent()?.children()?.lastOrNull()?.let(::IosDomNode)
        override fun lastElementChild() = element.children().lastOrNull()?.let(::IosDomNode)
    }

    private companion object {
        const val USER_AGENT = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
    }
}
