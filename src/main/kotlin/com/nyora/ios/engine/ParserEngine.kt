package com.nyora.ios.engine

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import org.koitharu.kotatsu.parsers.MangaParser
import org.koitharu.kotatsu.parsers.model.ContentRating as LibContentRating
import org.koitharu.kotatsu.parsers.model.Manga as LibManga
import org.koitharu.kotatsu.parsers.model.MangaChapter as LibMangaChapter
import org.koitharu.kotatsu.parsers.model.MangaListFilter
import org.koitharu.kotatsu.parsers.model.MangaParserSource
import org.koitharu.kotatsu.parsers.model.SortOrder
import org.koitharu.kotatsu.parsers.util.toAbsoluteUrl
import java.util.concurrent.ConcurrentHashMap

/** Shared JSON config — omit nulls/defaults to keep payloads lean, ignore unknown keys. */
object EngineJson {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = false
        explicitNulls = false
    }
    fun <T> encode(serializer: KSerializer<T>, value: T): String = json.encodeToString(serializer, value)
}

/**
 * In-process replacement for the cloud helper's REST endpoints. [handle] takes the same
 * `path` + query params the Swift `NyoraHelper` builds, runs the native kotatsu parser,
 * and returns JSON in the SAME shape the cloud helper returns — so the Swift decoders and
 * mappers in NyoraSource.swift are untouched.
 *
 * Supported paths (matching NyoraSourceRunner's calls):
 *   sources/catalog
 *   sources/popular?id=parser:X&page=N
 *   sources/latest ?id=parser:X&page=N
 *   sources/search ?id=parser:X&q=…&page=N
 *   manga/details  ?id=parser:X&url=…
 *   manga/pages    ?id=parser:X&url=…
 *   sources/install?id=parser:X   (no-op locally; parsers are always resident)
 */
object ParserEngine {

    private data class Bound(val source: MangaParserSource, val host: KotatsuHost, val parser: MangaParser)

    private val cache = ConcurrentHashMap<String, Bound>()

    /** @param path e.g. "sources/popular"; @param params decoded query map. */
    fun handle(path: String, params: Map<String, String>): String = try {
        val p = path.trim('/')
        // MangaFire / ToonDex relaunched on JSON APIs the kotatsu parsers no longer match, so those
        // ids are served by a custom backend that bypasses the parser path entirely (see CustomSource).
        val custom = if (p != "sources/catalog" && p != "sources/install") params["id"]?.let { customFor(it) } else null
        when (p) {
            "sources/catalog" -> SourceCatalog.catalogJson()
            "sources/install" -> EngineJson.encode(OkResponse.serializer(), OkResponse())
            "sources/popular" -> custom?.popular(pageOf(params)) ?: browse(params, SortOrder.POPULARITY, query = null)
            "sources/latest" -> custom?.latest(pageOf(params)) ?: browse(params, SortOrder.UPDATED, query = null)
            "sources/search" -> custom?.search(params["q"].orEmpty(), pageOf(params))
                ?: browse(params, SortOrder.RELEVANCE, query = params["q"].orEmpty())
            "manga/details" -> custom?.details(params["url"] ?: error("missing url")) ?: details(params)
            "manga/pages" -> custom?.pages(params["url"] ?: error("missing url")) ?: pages(params)
            "sources/headers" -> custom?.headers() ?: headers(params)
            else -> error("Unknown path: $path")
        }
    } catch (t: Throwable) {
        EngineJson.encode(ErrorResponse.serializer(), ErrorResponse(t.message ?: t.toString()))
    }

    // MARK: routing helpers

    private val customCache = ConcurrentHashMap<String, CustomSource>()

    /** Custom backend for [id], or null to use the standard kotatsu parser path. */
    private fun customFor(id: String): CustomSource? = when {
        id.startsWith("parser:MANGAFIRE") -> customCache.getOrPut(id) { MangaFireCustomSource(id) }
        id == "parser:TOONILY_ME" -> customCache.getOrPut(id) { ToonDexCustomSource() }
        // MangaNato/Mangakakalot/Mangakakalot.tv/MangaNelo — one rewritten deployment the
        // bundled Mangabox parser no longer matches (slider instead of the grid, chapters
        // moved to a JSON API). Served natively, as on android and desktop.
        id in NATO_SOURCE_IDS -> customCache.getOrPut(id) { NatoCustomSource(id) }
        else -> null
    }

    private fun pageOf(params: Map<String, String>): Int = params["page"]?.toIntOrNull() ?: 1

    private fun bound(params: Map<String, String>): Bound {
        val id = params["id"] ?: error("missing id")
        return cache.getOrPut(id) {
            val parserName = id.removePrefix("parser:").ifBlank { error("blank source id") }
            val source = MangaParserSource.entries.firstOrNull { it.name == parserName }
                ?: error("Unknown native parser source: $parserName")
            val host = KotatsuHost()
            // Direct construction from the curated whitelist — NOT newParserInstance, whose
            // factory would make all ~960 parser classes reachable (see CuratedParsers).
            val parser = CuratedParsers.create(parserName, host)
                ?: error("Source not available in this build: $parserName")
            host.bindParser(parser)
            Bound(source, host, parser)
        }
    }

    private fun browse(params: Map<String, String>, preferred: SortOrder, query: String?): String {
        val b = bound(params)
        val page = params["page"]?.toIntOrNull() ?: 1
        val offset = (page - 1).coerceAtLeast(0) * PAGE_STEP
        val order = pickOrder(b.parser, preferred)
        val filter = if (query != null) MangaListFilter(query = query) else MangaListFilter.EMPTY
        val list = runBlocking { b.parser.getList(offset, order, filter) }
        val resp = BrowseResponse(
            entries = list.map { it.toEngine(b.source) },
            hasNextPage = list.isNotEmpty(),
        )
        return EngineJson.encode(BrowseResponse.serializer(), resp)
    }

    private fun details(params: Map<String, String>): String {
        val b = bound(params)
        val url = params["url"] ?: error("missing url")
        val seed = LibManga(
            id = url.hashCode().toLong(),
            title = "",
            altTitles = emptySet(),
            url = url,
            publicUrl = url,
            rating = RATING_UNKNOWN,
            contentRating = null,
            coverUrl = null,
            tags = emptySet(),
            state = null,
            authors = emptySet(),
            source = b.source,
        )
        val full = runBlocking { b.parser.getDetails(seed) }
        val resp = DetailsResponse(
            manga = full.toEngine(b.source),
            chapters = full.chapters.orEmpty().map { it.toEngine() },
        )
        return EngineJson.encode(DetailsResponse.serializer(), resp)
    }

    private fun pages(params: Map<String, String>): String {
        val b = bound(params)
        val url = params["url"] ?: error("missing url")
        val seedChapter = LibMangaChapter(
            id = url.hashCode().toLong(),
            title = null,
            number = 0f,
            volume = 0,
            url = url,
            scanlator = null,
            uploadDate = 0L,
            branch = params["branch"],
            source = b.source,
        )
        val pages = runBlocking {
            b.parser.getPages(seedChapter).map { page ->
                val resolved = page.url.ifBlank { b.parser.getPageUrl(page) }
                EnginePage(url = resolved.toAbsoluteUrl(b.parser.domain))
            }
        }
        return EngineJson.encode(PagesResponse.serializer(), PagesResponse(pages))
    }

    /** The parser's own request headers + a Referer of its site domain — the exact set the app
     *  must send when fetching covers/pages so hotlink-protected sources return the image. */
    private fun headers(params: Map<String, String>): String {
        val b = bound(params)
        val map = LinkedHashMap<String, String>()
        val h = b.parser.getRequestHeaders()
        for (i in 0 until h.size) map[h.name(i)] = h.value(i)
        if (map.keys.none { it.equals("Referer", ignoreCase = true) }) {
            map["Referer"] = "https://${b.parser.domain}/"
        }
        return EngineJson.encode(HeadersResponse.serializer(), HeadersResponse(map))
    }

    private fun pickOrder(parser: MangaParser, preferred: SortOrder): SortOrder {
        val available = parser.availableSortOrders
        return if (preferred in available) preferred else available.firstOrNull() ?: preferred
    }

    // MARK: mapping (mirrors KotatsuParserExtensionService.toNyora)

    /**
     * Cross-platform stable id — byte-identical to nyora-web / mac: seed 1125899906842597,
     * rolling `31*h + charCode` over (source.name + url), 64-bit signed wraparound, decimal.
     */
    private fun nyoraId(source: MangaParserSource, mangaUrl: String): Long {
        var h = 1125899906842597L
        val s = source.name + mangaUrl
        for (c in s) h = 31 * h + c.code
        return h
    }

    private fun LibManga.toEngine(source: MangaParserSource): EngineManga = EngineManga(
        id = nyoraId(source, url).toString(),
        title = title,
        altTitles = altTitles.toList().ifEmpty { null },
        url = url,
        coverUrl = coverUrl?.ifBlank { null },
        authors = authors.toList().ifEmpty { null },
        description = description?.ifBlank { null },
        rating = rating.takeIf { it >= 0f },
        isNsfw = contentRating == LibContentRating.ADULT,
        contentRating = contentRating?.name,
        state = state?.name,
        tags = tags.map { EngineTag(key = it.key, title = it.title) }.ifEmpty { null },
    )

    private fun LibMangaChapter.toEngine(): EngineChapter = EngineChapter(
        id = id.toString(),
        title = title.orEmpty(),
        number = number,
        volume = volume.takeIf { it > 0 },
        url = url,
        scanlator = scanlator,
        uploadDate = uploadDate.takeIf { it > 0 },
        branch = branch,
    )

    private const val PAGE_STEP = 20
    private const val RATING_UNKNOWN = -1f
}
