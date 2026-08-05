package com.nyora.ios.engine

import okhttp3.CookieJar
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Response
import org.koitharu.kotatsu.parsers.MangaLoaderContext
import org.koitharu.kotatsu.parsers.bitmap.Bitmap
import org.koitharu.kotatsu.parsers.config.ConfigKey
import org.koitharu.kotatsu.parsers.config.MangaSourceConfig
import org.koitharu.kotatsu.parsers.model.MangaSource as LibMangaSource
import java.util.concurrent.TimeUnit

/**
 * Non-Android JVM host for kotatsu-parsers-redo, trimmed for the iOS native-image.
 *
 * Ported from the mac helper's KotatsuLoaderContext (read-only reference), with three
 * deliberate differences for the on-device build:
 *  - [httpClient] installs [NativeTransportInterceptor] as the terminal interceptor so
 *    every request goes out through URLSession (Swift), not an OkHttp socket.
 *  - [cookieJar] is [CookieJar.NO_COOKIES]: URLSession's HTTPCookieStorage owns cookies.
 *  - [getConfig] returns each key's compiled-in default (no SourcePatches domain-override
 *    table yet — relocated sources use their baked-in domain; see NATIVE_IOS.md).
 *
 * [evaluateJs] and bitmap descrambling stay unsupported (same ~12 + ~7 niche sources the
 * mac helper also skips).
 */
class KotatsuHost : MangaLoaderContext() {

    // kotatsu's AbstractMangaParser implements okhttp3.Interceptor; the host must apply
    // it so per-request headers (the *Lib family's Site-Id/Authorization) are added.
    @Volatile
    private var parserInterceptor: Interceptor? = null

    fun bindParser(instance: Any?) {
        parserInterceptor = unwrapDelegate(instance) as? Interceptor
    }

    private fun unwrapDelegate(instance: Any?): Any? {
        if (instance == null) return null
        return try {
            val field = instance.javaClass.getDeclaredField("delegate")
            field.isAccessible = true
            field.get(instance) ?: instance
        } catch (_: Throwable) {
            instance
        }
    }

    override val httpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(true)
            .followSslRedirects(true)
            .cookieJar(CookieJar.NO_COOKIES)
            // Run the bound parser's own intercept() (per-request headers) first…
            .addInterceptor(Interceptor { chain ->
                parserInterceptor?.intercept(chain) ?: chain.proceed(chain.request())
            })
            // …then terminate the chain onto the native URLSession transport.
            .addInterceptor(NativeTransportInterceptor)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .callTimeout(120, TimeUnit.SECONDS)
            .build()
    }

    override val cookieJar: CookieJar
        get() = CookieJar.NO_COOKIES

    override fun getDefaultUserAgent(): String = BROWSER_UA

    override fun getConfig(source: LibMangaSource): MangaSourceConfig = OverrideSourceConfig(source)

    @Deprecated("Provide a base url")
    override suspend fun evaluateJs(script: String): String? = null

    override suspend fun evaluateJs(baseUrl: String, script: String, timeout: Long): String? = null

    override fun redrawImageResponse(response: Response, redraw: (image: Bitmap) -> Bitmap): Response = response

    override fun createBitmap(width: Int, height: Int): Bitmap =
        throw UnsupportedOperationException("Bitmap descrambling is not supported on the iOS host")

    /**
     * Every key resolves to its compiled-in default, EXCEPT [ConfigKey.Domain], which consults
     * [SourcePatches.DOMAIN_OVERRIDES] by source name — so relocated sources (AsuraScans, the
     * various Madara relocations) request and absolutize page URLs against their live domain.
     * Mirrors nyora-shared's OverrideSourceConfig / nyora-android's SourceSettings.
     */
    private class OverrideSourceConfig(private val source: LibMangaSource) : MangaSourceConfig {
        @Suppress("UNCHECKED_CAST")
        override fun <T> get(key: ConfigKey<T>): T = when (key) {
            is ConfigKey.Domain -> (SourcePatches.DOMAIN_OVERRIDES[source.name] ?: key.defaultValue) as T
            else -> key.defaultValue as T
        }
    }

    companion object {
        // Keep byte-identical to the mac NYORA_BROWSER_UA so a Cloudflare clearance
        // solved elsewhere for this UA stays valid.
        const val BROWSER_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/115.0.0.0 Safari/537.36"
    }
}
