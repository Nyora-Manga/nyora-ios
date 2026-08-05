package com.nyora.ios.engine

import kotlinx.serialization.SerialName
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.Serializable
import okhttp3.CookieJar
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import org.jsoup.Jsoup
import java.time.Instant
import java.util.concurrent.TimeUnit

/**
 * Custom (non-kotatsu) source backends, ported from nyora-shared's jvmMain extension services
 * (read-only reference), with the ToonDex page route re-fixed for toontop.io (see below):
 *   - [MangaFireCustomSource]  <- MangaFireExtensionService  (all MANGAFIRE_* sources)
 *   - [ToonDexCustomSource]    <- ToonDexExtensionService    (TOONILY_ME, rebranded "ToonDex")
 *
 * Both upstream sites relaunched on clean JSON APIs that the pinned kotatsu-parsers MangaFire /
 * TOONILY_ME parsers no longer match (they return nothing), so the parser path is bypassed
 * entirely for these ids (routed in [ParserEngine.customFor]) and reimplemented here.
 *
 * Each method returns the SAME response-envelope JSON the kotatsu path emits (BrowseResponse /
 * DetailsResponse / PagesResponse / HeadersResponse), so the Swift decoders are untouched.
 *
 * HTTP goes through [engineHttpClient], whose only interceptor is [NativeTransportInterceptor] —
 * so, like every other engine request, it lands on the Swift URLSession transport (which runs on
 * the device's residential IP, exactly what MangaFire's datacenter-IP block requires). Requests
 * carry the browser UA + Referer + Accept, mirroring nyora-android's CommonHeadersInterceptor.
 */
interface CustomSource {
    fun popular(page: Int): String
    fun latest(page: Int): String
    fun search(query: String, page: Int): String
    fun details(url: String): String
    fun pages(url: String): String
    fun headers(): String
}

// Dedicated client for the custom services: terminal NativeTransportInterceptor, cookies owned by
// URLSession (NO_COOKIES here), same timeouts as KotatsuHost.
private val engineHttpClient: OkHttpClient by lazy {
    OkHttpClient.Builder()
        .followRedirects(true)
        .followSslRedirects(true)
        .cookieJar(CookieJar.NO_COOKIES)
        .addInterceptor(NativeTransportInterceptor)
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .callTimeout(120, TimeUnit.SECONDS)
        .build()
}

/** Blocking GET returning the body text; throws on non-2xx (callers translate to an error JSON). */
private fun engineGet(url: String, referer: String, accept: String = "application/json"): String {
    val request = Request.Builder()
        .url(url)
        .header("User-Agent", KotatsuHost.BROWSER_UA)
        .header("Referer", referer)
        .header("Accept", accept)
        .get()
        .build()
    engineHttpClient.newCall(request).execute().use { response ->
        if (!response.isSuccessful) error("request failed with HTTP ${response.code}")
        return response.body?.string().orEmpty()
    }
}

// ===========================================================================
// MangaFire  (port of MangaFireExtensionService)
// ===========================================================================

class MangaFireCustomSource(id: String) : CustomSource {

    private val baseUrl = "https://mangafire.to"
    private val referer = "$baseUrl/"

    // MangaFire's own language code, derived from the enum-name suffix (MANGAFIRE_<SUFFIX>).
    private val langCode: String = when (id.removePrefix("parser:").substringAfterLast('_')) {
        "EN" -> "en"
        "ES" -> "es"
        "ESLA" -> "es-la"
        "FR" -> "fr"
        "JA" -> "ja"
        "PT" -> "pt"
        "PTBR" -> "pt-br"
        else -> "en"
    }

    private fun fetch(url: String): String = engineGet(url, referer)

    private fun titles(params: List<Pair<String, String>>): String {
        val url = "$baseUrl/api/titles".toHttpUrl().newBuilder()
            .apply { params.forEach { addQueryParameter(it.first, it.second) } }
            .build()
        val data = EngineJson.json.decodeFromString(MfApiResponse.serializer(MfMangaDto.serializer()), fetch(url.toString()))
        val resp = BrowseResponse(
            entries = data.items.map { it.toEngine() },
            hasNextPage = data.meta?.hasNext ?: false,
        )
        return EngineJson.encode(BrowseResponse.serializer(), resp)
    }

    override fun popular(page: Int): String =
        titles(listOf("order[views_30d]" to "desc", "page" to "$page", "limit" to "50"))

    override fun latest(page: Int): String =
        titles(listOf("order[chapter_updated_at]" to "desc", "page" to "$page", "limit" to "50"))

    override fun search(query: String, page: Int): String = titles(
        buildList {
            if (query.isNotBlank()) add("keyword" to query)
            add("page" to "$page")
            add("limit" to "50")
        },
    )

    override fun details(url: String): String {
        val hid = getHid(url)
        val detailsDto = EngineJson.json.decodeFromString(
            MfDetailsResponse.serializer(), fetch("$baseUrl/api/titles/$hid"),
        ).data
        val manga = detailsDto.toEngine()

        val chapters = mutableListOf<EngineChapter>()
        var page = 1
        var lastPage: Int
        do {
            val chaptersUrl = "$baseUrl/api/titles/$hid/chapters".toHttpUrl().newBuilder()
                .addQueryParameter("language", langCode)
                .addQueryParameter("sort", "number")
                .addQueryParameter("order", "desc")
                .addQueryParameter("page", "$page")
                .addQueryParameter("limit", "200")
                .build()
            val data = EngineJson.json.decodeFromString(
                MfApiResponse.serializer(MfChapterDto.serializer()), fetch(chaptersUrl.toString()),
            )
            data.items.forEach { chapters.add(it.toEngine(manga.url!!, langCode)) }
            lastPage = data.meta?.lastPage ?: 1
            page++
        } while (page <= lastPage)

        // API returns newest-first (order=desc); the engine convention is oldest-first.
        chapters.reverse()

        return EngineJson.encode(DetailsResponse.serializer(), DetailsResponse(manga, chapters))
    }

    override fun pages(url: String): String {
        val segments = (baseUrl + url).toHttpUrl().pathSegments
        val last = segments.last()
        val api = if (segments.contains("volume")) {
            "$baseUrl/api/volumes/$last"
        } else {
            "$baseUrl/api/chapters/${last.substringBefore("-")}"
        }
        val data = EngineJson.json.decodeFromString(MfPagesResponse.serializer(), fetch(api))
        // Plain CDN images (no scrambling); image requests still need the Referer.
        val pages = data.data.pages.map { EnginePage(url = it.url, headers = mapOf("Referer" to referer)) }
        return EngineJson.encode(PagesResponse.serializer(), PagesResponse(pages))
    }

    override fun headers(): String =
        EngineJson.encode(HeadersResponse.serializer(), HeadersResponse(mapOf("Referer" to referer)))

    // MangaFire manga urls look like /title/<hid>-<slug>.
    private fun getHid(url: String): String {
        val lastPart = url.removeSuffix("/").substringAfterLast("/")
        return when {
            lastPart.contains(".") -> lastPart.substringAfterLast(".")
            lastPart.contains("-") -> lastPart.substringBefore("-")
            else -> lastPart
        }
    }

    private fun MfMangaDto.toEngine(): EngineManga {
        val relUrl = "/title/$hid" + (slug?.let { "-$it" } ?: "")
        return EngineManga(
            id = relUrl,
            title = title,
            url = relUrl,
            coverUrl = (poster?.large ?: poster?.medium ?: poster?.small)?.ifBlank { null },
        )
    }

    private fun MfDetailsDto.toEngine(): EngineManga {
        val relUrl = "/title/$hid" + (slug?.let { "-$it" } ?: "")
        val tags = buildList {
            type?.replaceFirstChar { it.uppercase() }?.let { add(it) }
            genres?.forEach { add(it.title) }
            themes?.forEach { add(it.title) }
        }
        val people = buildList {
            authors?.forEach { add(it.title) }
            artists?.forEach { add(it.title) }
        }.distinct()
        return EngineManga(
            id = relUrl,
            title = title,
            url = relUrl,
            coverUrl = (poster?.large ?: poster?.medium ?: poster?.small)?.ifBlank { null },
            authors = people.ifEmpty { null },
            description = synopsisHtml?.let { Jsoup.parse(it).text() }?.ifBlank { null },
            state = when (status?.lowercase()) {
                "releasing" -> "ONGOING"
                "finished" -> "FINISHED"
                "on_hiatus" -> "PAUSED"
                "discontinued" -> "ABANDONED"
                else -> null
            },
            tags = tags.map { EngineTag(key = it, title = it) }.ifEmpty { null },
        )
    }

    private fun MfChapterDto.toEngine(mangaUrl: String, langCode: String): EngineChapter {
        val numStr = number.toString().removeSuffix(".0")
        return EngineChapter(
            id = id.toString(),
            title = buildString {
                append("Ch. ")
                append(numStr)
                if (!name.isNullOrBlank()) {
                    append(" - ")
                    append(name)
                }
            },
            number = number,
            url = "$mangaUrl/$id-chapter-$numStr-$langCode",
            scanlator = type,
            uploadDate = (createdAt ?: 0L) * 1000L,
        )
    }
}

// ===========================================================================
// ToonDex  (port of ToonDexExtensionService)
// ===========================================================================

class ToonDexCustomSource : CustomSource {

    private val apiUrl = "https://api.toontop.io"
    private val siteUrl = "https://toontop.io"
    private val referer = "$siteUrl/"

    private fun fetch(url: String): String = engineGet(url, referer)

    private fun browse(params: List<Pair<String, String>>): String {
        val url = "$apiUrl/titles/search".toHttpUrl().newBuilder()
            .apply { params.forEach { addQueryParameter(it.first, it.second) } }
            .build()
        val data = EngineJson.json.decodeFromString(
            TdEnvelope.serializer(TdSearchData.serializer()), fetch(url.toString()),
        ).data
        val resp = BrowseResponse(
            entries = data.items.map { it.toEngine() },
            hasNextPage = data.pagination?.hasNext ?: false,
        )
        return EngineJson.encode(BrowseResponse.serializer(), resp)
    }

    override fun popular(page: Int): String = browse(listOf("sort" to "popular", "page" to "$page"))

    override fun latest(page: Int): String = browse(listOf("sort" to "latest", "page" to "$page"))

    override fun search(query: String, page: Int): String =
        if (query.isBlank()) browse(listOf("sort" to "popular", "page" to "$page"))
        else browse(listOf("q" to query, "page" to "$page"))

    override fun details(url: String): String {
        val id = url.trim('/')
        val title = EngineJson.json.decodeFromString(
            TdEnvelope.serializer(TdTitleData.serializer()), fetch("$apiUrl/titles/$id"),
        ).data.title

        val chapters = mutableListOf<EngineChapter>()
        var page = 1
        var hasNext: Boolean
        do {
            val chUrl = "$apiUrl/titles/$id/chapters".toHttpUrl().newBuilder()
                .addQueryParameter("page", "$page")
                .build()
            val data = EngineJson.json.decodeFromString(
                TdEnvelope.serializer(TdChaptersData.serializer()), fetch(chUrl.toString()),
            ).data
            data.chapters.forEach { chapters.add(it.toEngine(id)) }
            hasNext = data.pagination?.hasNext ?: false
            page++
        } while (hasNext && page <= 200)

        chapters.reverse()

        return EngineJson.encode(DetailsResponse.serializer(), DetailsResponse(title.toEngine(), chapters))
    }

    // The public /titles/{id}/chapters/{ch}/images API returns only a 3-image preview to anonymous
    // callers. The chapter reader page (SSR Next.js) embeds the FULL image list inline as
    // "images":[...], so scrape that. chapter.url is the reader path ("<mangaSlug>/<chapterSlug>").
    // (nyora-shared used the _next/data/{buildId} route for the old toondex.io; toontop.io serves a
    // non-Next homepage so there is no buildId — the reader HTML is the reliable source.)
    override fun pages(url: String): String {
        val path = url.trim('/')
        val html = engineGet("$siteUrl/$path", referer, accept = "text/html,application/xhtml+xml,*/*")
        val images = extractReaderImages(html)
        if (images.isEmpty()) error("ToonDex: no images found for $path")
        val pages = images.map { EnginePage(url = it, headers = mapOf("Referer" to referer)) }
        return EngineJson.encode(PagesResponse.serializer(), PagesResponse(pages))
    }

    // Pick the largest "images":[ "https://…", … ] array embedded in the reader HTML (the SSR
    // initialChapter.images) and return its URLs in document (reading) order.
    private fun extractReaderImages(html: String): List<String> {
        var best = emptyList<String>()
        for (m in Regex("\"images\"\\s*:\\s*\\[(.*?)]", RegexOption.DOT_MATCHES_ALL).findAll(html)) {
            val urls = Regex("\"(https?://[^\"]+)\"").findAll(m.groupValues[1]).map { it.groupValues[1] }.toList()
            if (urls.size > best.size) best = urls
        }
        return best.distinct()
    }

    override fun headers(): String =
        EngineJson.encode(HeadersResponse.serializer(), HeadersResponse(mapOf("Referer" to referer)))

    private fun TdTitleItem.toEngine(): EngineManga = EngineManga(
        id = id,
        title = name,
        url = id,
        coverUrl = cover?.ifBlank { null },
    )

    private fun TdTitleFull.toEngine(): EngineManga {
        val tags = buildList {
            genres?.forEach { add(it.name) }
            themes?.forEach { add(it.name) }
        }.distinct()
        return EngineManga(
            id = id,
            title = name,
            url = id,
            coverUrl = cover?.ifBlank { null },
            authors = authors?.map { it.name }?.ifEmpty { null },
            description = summary?.let { Jsoup.parse(it).text() }?.ifBlank { null },
            state = when (status?.lowercase()) {
                "ongoing", "releasing" -> "ONGOING"
                "completed", "finished" -> "FINISHED"
                "hiatus", "on hold" -> "PAUSED"
                "cancelled", "dropped" -> "ABANDONED"
                else -> null
            },
            tags = tags.map { EngineTag(key = it, title = it) }.ifEmpty { null },
        )
    }

    private fun TdChapterItem.toEngine(mangaId: String): EngineChapter = EngineChapter(
        id = id,
        title = name ?: number?.let { "Chapter ${it.toString().removeSuffix(".0")}" } ?: "Chapter",
        number = number ?: 0f,
        url = (url ?: "$mangaId/$id").trim('/'),
        uploadDate = updatedAt?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() } ?: 0L,
    )
}

// -- MangaFire API DTOs (Mf* prefix avoids clashing with the engine response envelopes) --------
@Serializable
private class MfApiResponse<T>(val items: List<T> = emptyList(), val meta: MfApiMeta? = null)

@Serializable
private class MfApiMeta(val lastPage: Int = 1, val hasNext: Boolean = false)

@Serializable
private class MfMangaDto(
    val hid: String,
    val slug: String? = null,
    val title: String,
    val poster: MfPosterDto? = null,
)

@Serializable
private class MfDetailsResponse(val data: MfDetailsDto)

@Serializable
private class MfDetailsDto(
    val hid: String,
    val slug: String? = null,
    val title: String,
    val type: String? = null,
    val status: String? = null,
    val poster: MfPosterDto? = null,
    val synopsisHtml: String? = null,
    val authors: List<MfEntityDto>? = null,
    val artists: List<MfEntityDto>? = null,
    val genres: List<MfEntityDto>? = null,
    val themes: List<MfEntityDto>? = null,
)

@Serializable
private class MfPosterDto(val small: String? = null, val medium: String? = null, val large: String? = null)

@Serializable
private class MfEntityDto(val title: String)

@Serializable
private class MfChapterDto(
    val id: Int,
    val number: Float,
    val name: String? = null,
    val createdAt: Long? = null,
    val type: String? = null,
)

@Serializable
private class MfPagesResponse(val data: MfChapterDataDto)

@Serializable
private class MfChapterDataDto(val pages: List<MfPageDto>)

@Serializable
private class MfPageDto(val url: String)

// -- ToonDex API DTOs (Td* prefix) -------------------------------------------------------------
@Serializable
private class TdEnvelope<T>(val data: T)

@Serializable
private class TdPagination(@SerialName("has_next") val hasNext: Boolean = false)

@Serializable
private class TdSearchData(val items: List<TdTitleItem> = emptyList(), val pagination: TdPagination? = null)

@Serializable
private class TdTitleItem(
    val id: String,
    val url: String,
    val name: String,
    val slug: String? = null,
    val cover: String? = null,
    val status: String? = null,
)

@Serializable
private class TdTitleData(val title: TdTitleFull)

@Serializable
private class TdTitleFull(
    val id: String,
    val url: String? = null,
    val name: String,
    val slug: String? = null,
    val cover: String? = null,
    val summary: String? = null,
    val status: String? = null,
    val authors: List<TdNamedRef>? = null,
    val genres: List<TdNamedRef>? = null,
    val themes: List<TdNamedRef>? = null,
)

@Serializable
private class TdNamedRef(val name: String)

@Serializable
private class TdChaptersData(val chapters: List<TdChapterItem> = emptyList(), val pagination: TdPagination? = null)

@Serializable
private class TdChapterItem(
    val id: String,
    val url: String? = null,
    val name: String? = null,
    val number: Float? = null,
    @SerialName("updated_at") val updatedAt: String? = null,
)

// ===========================================================================
// MangaNato / Mangakakalot / MangaNelo  (port of NatoExtensionService)
// ===========================================================================

/**
 * All four sources are one deployment running the same rewritten stack, which the bundled
 * Mangabox parser no longer matches:
 *
 *  - the browse grid is `div.list-comic-item-wrap`, and the page also renders a `.item` hero
 *    slider the parser's container fallback latches onto first — so every browse page returned
 *    the same ~20 slider covers regardless of page;
 *  - search uses `div.story_item` instead, so one selector has to cover both;
 *  - the chapter list left the page entirely for `/api/manga/<slug>/chapters`, which is why
 *    titles opened with zero chapters;
 *  - covers and pages are on `*.2xstorage.com` and 403 without a site Referer.
 *
 * Cloudflare challenges the HTML but NOT `/home/search/json` or the chapters API, so search and
 * the chapter list keep working even before a clearance cookie exists — iOS parses on device and
 * can clear the challenge itself for the rest.
 */
class NatoCustomSource(id: String) : CustomSource {

    private val domain: String = run {
        val name = id.removePrefix("parser:")
        SourcePatches.DOMAIN_OVERRIDES[name] ?: NATO_DOMAINS[name] ?: "www.manganato.gg"
    }
    private val baseUrl = "https://$domain"
    private val referer = "$baseUrl/"

    private fun fetchDoc(url: String) =
        Jsoup.parse(engineGet(url, referer, accept = "text/html,application/xhtml+xml,*/*;q=0.8"), url)

    override fun popular(page: Int): String = browse("$baseUrl/manga-list/hot-manga?page=${page.coerceAtLeast(1)}")

    override fun latest(page: Int): String = browse("$baseUrl/manga-list/latest-manga?page=${page.coerceAtLeast(1)}")

    private fun browse(url: String): String {
        val entries = fetchDoc(url).select(NATO_CARD).mapNotNull { it.toEngineManga() }
        return EngineJson.encode(
            BrowseResponse.serializer(),
            BrowseResponse(entries = entries, hasNextPage = entries.isNotEmpty()),
        )
    }

    /**
     * Search via the site's own `/home/search/json`, which Cloudflare does not challenge.
     * It answers with a JSON array for single-token queries and with the rendered search-results
     * HTML for multi-word ones (observed on all three domains, independent of space encoding), so
     * both bodies are accepted — the HTML uses the same `story_item` cards as the card selector.
     */
    override fun search(query: String, page: Int): String {
        if (query.isBlank()) return popular(page)
        if (page > 1) {
            return EngineJson.encode(BrowseResponse.serializer(), BrowseResponse(emptyList(), false))
        }
        val encoded = java.net.URLEncoder.encode(query.trim(), "UTF-8")
        val url = "$baseUrl/home/search/json?searchword=$encoded"
        val body = engineGet(url, referer, accept = "application/json, text/html;q=0.9")
        val entries = if (body.trimStart().startsWith("[")) {
            val hits = runCatching {
                EngineJson.json.decodeFromString(ListSerializer(NatoSearchDto.serializer()), body)
            }.getOrNull().orEmpty()
            hits.mapNotNull { dto ->
                val slug = dto.slug.ifBlank { dto.url.trimEnd('/').substringAfterLast('/') }
                if (slug.isBlank() || dto.name.isBlank()) return@mapNotNull null
                val path = "/manga/$slug"
                EngineManga(id = path, title = dto.name.trim(), url = path, coverUrl = dto.thumb.ifBlank { null })
            }
        } else {
            Jsoup.parse(body, baseUrl).select(NATO_CARD).mapNotNull { it.toEngineManga() }
        }
        return EngineJson.encode(BrowseResponse.serializer(), BrowseResponse(entries, hasNextPage = false))
    }

    override fun details(url: String): String {
        val path = natoPath(url)
        // Chapters first and independently: the API is unchallenged while the detail HTML is not,
        // so a challenge costs only the extra metadata rather than the whole chapter list.
        val chapters = runCatching { chapters(path) }.getOrNull().orEmpty()
        val doc = runCatching { fetchDoc(baseUrl + path) }.getOrNull()
            ?: return EngineJson.encode(
                DetailsResponse.serializer(),
                DetailsResponse(
                    EngineManga(id = path, title = path.substringAfterLast('/').replace('-', ' '), url = path),
                    chapters,
                ),
            )
        val info = doc.select("div.manga-info-top li").associate { row ->
            row.text().substringBefore(':').trim().lowercase() to row.text().substringAfter(':').trim()
        }
        val manga = EngineManga(
            id = path,
            title = doc.selectFirst("h1")?.text()?.trim().orEmpty()
                .ifBlank { doc.ogContentOrEmpty("og:title") },
            altTitles = info["alternative"]?.split('/', ';')?.map { it.trim() }?.filter { it.isNotEmpty() },
            url = path,
            coverUrl = doc.ogContentOrEmpty("og:image").ifBlank { null },
            authors = info["author(s)"]?.split(',')?.map { it.trim() }
                ?.filter { it.isNotEmpty() && it != "Updating" },
            // The 2026 redesign moved the summary to div.description.
            description = doc.selectFirst("div.description, #panel-story-info-description")
                ?.text()?.substringAfter("Description :")?.trim()
                ?: doc.ogContentOrEmpty("og:description").ifBlank { null },
            state = when (info["status"]?.lowercase()) {
                "ongoing" -> "ONGOING"
                "completed" -> "FINISHED"
                else -> null
            },
            tags = doc.select("div.manga-info-top li:contains(Genres) a").mapNotNull { a ->
                a.text().trim().takeIf { it.isNotEmpty() }
                    ?.let { EngineTag(key = a.attr("href").trimEnd('/').substringAfterLast('/'), title = it) }
            },
        )
        return EngineJson.encode(DetailsResponse.serializer(), DetailsResponse(manga, chapters))
    }

    /** `limit=-1` is what the site's own reader asks for: every chapter in one response. */
    private fun chapters(mangaPath: String): List<EngineChapter> {
        val slug = mangaPath.trimEnd('/').substringAfterLast('/')
        val body = engineGet("$baseUrl/api/manga/$slug/chapters?offset=0&limit=-1", referer)
        val parsed = runCatching {
            EngineJson.json.decodeFromString(NatoChaptersResponse.serializer(), body)
        }.getOrNull() ?: return emptyList()
        return parsed.data.chapters.asReversed().mapIndexed { index, dto ->
            val url = "$mangaPath/${dto.slug}"
            EngineChapter(
                id = url,
                title = dto.name,
                number = dto.number ?: (index + 1f),
                url = url,
                uploadDate = dto.updatedAt.natoEpochMillis(),
            )
        }
    }

    override fun pages(url: String): String {
        val pages = fetchDoc(baseUrl + natoPath(url))
            .select("div.container-chapter-reader img")
            .mapNotNull { img ->
                val src = img.attr("data-src").ifBlank { img.attr("src") }
                src.takeIf { it.isNotBlank() }?.let { EnginePage(url = it, headers = mapOf("Referer" to referer)) }
            }
        return EngineJson.encode(PagesResponse.serializer(), PagesResponse(pages))
    }

    override fun headers(): String =
        EngineJson.encode(HeadersResponse.serializer(), HeadersResponse(mapOf("Referer" to referer)))

    private fun org.jsoup.nodes.Element.toEngineManga(): EngineManga? {
        val anchor = selectFirst("a.list-story-item") ?: selectFirst("h3 a") ?: selectFirst("a[href]") ?: return null
        val path = natoPath(anchor.absUrl("href").ifBlank { return null })
        // Sponsored rows wear the same classes as real cards but link off-site.
        if (!path.startsWith("/manga/")) return null
        val title = (selectFirst("h3 a")?.text() ?: anchor.attr("title").ifBlank { anchor.text() }).trim()
        if (title.isEmpty()) return null
        val img = selectFirst("img")
        val cover = img?.attr("data-src")?.ifBlank { img.attr("src") }.orEmpty()
        return EngineManga(id = path, title = title, url = path, coverUrl = cover.ifBlank { null })
    }

    private fun org.jsoup.nodes.Document.ogContentOrEmpty(property: String): String =
        selectFirst("meta[property=$property]")?.attr("content")?.trim().orEmpty()
}

/** Absolute site URL -> the stored path, so a domain move never invalidates saved urls. */
private fun natoPath(raw: String): String = when {
    raw.startsWith("/") -> raw.trimEnd('/')
    raw.startsWith("http") -> runCatching { java.net.URI(raw).path.trimEnd('/') }.getOrNull().orEmpty()
    else -> raw.trimEnd('/')
}

private fun String?.natoEpochMillis(): Long {
    if (isNullOrBlank()) return 0L
    return runCatching { Instant.parse(substringBefore('.').removeSuffix("Z") + "Z").toEpochMilli() }
        .getOrDefault(0L)
}

/** Enum names served by [NatoCustomSource]; kept in step with ParserEngine. */
val NATO_SOURCE_IDS = setOf(
    "parser:MANGANATO",
    "parser:MANGAKAKALOT",
    "parser:MANGAKAKALOTTV",
    "parser:MANGANELO_COM",
)

private val NATO_DOMAINS = mapOf(
    "MANGANATO" to "www.natomanga.com",
    "MANGAKAKALOT" to "www.mangakakalot.gg",
    "MANGAKAKALOTTV" to "www.mangakakalot.gg",
    "MANGANELO_COM" to "www.nelomanga.net",
)

// Browse renders `list-comic-item-wrap` (with hidden ad placeholders wearing the same class);
// search renders `story_item`. One selector covers both.
private const val NATO_CARD = "div.list-comic-item-wrap:not([hidden]), div.story_item"

@Serializable
private class NatoSearchDto(
    val name: String = "",
    val slug: String = "",
    val url: String = "",
    val thumb: String = "",
)

@Serializable
private class NatoChaptersResponse(val data: NatoChaptersData)

@Serializable
private class NatoChaptersData(val chapters: List<NatoChapterDto> = emptyList())

@Serializable
private class NatoChapterDto(
    @SerialName("chapter_name") val name: String = "",
    @SerialName("chapter_slug") val slug: String = "",
    @SerialName("chapter_num") val number: Float? = null,
    @SerialName("updated_at") val updatedAt: String? = null,
)

