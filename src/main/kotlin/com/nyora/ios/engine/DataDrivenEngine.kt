package com.nyora.ios.engine

import app.nyora.core.model.Manga
import app.nyora.core.model.MangaChapter
import app.nyora.core.model.MangaListFilter
import app.nyora.data.catalogue.CatalogueAudit
import app.nyora.data.engine.EngineRegistry
import app.nyora.data.engine.SourceEngine
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.runBlocking

class DataDrivenEngine(
    private val catalog: DataDrivenCatalog = DataDrivenCatalog(),
    private val factory: (DataDrivenSource) -> SourceEngine = { source ->
        EngineRegistry.create(source.engineKey, source.definition, IosEngineContext())
    },
) {
    private data class Bound(val revision: Long, val source: DataDrivenSource, val engine: SourceEngine)
    private val cache = ConcurrentHashMap<String, Bound>()

    fun handle(path: String, params: Map<String, String>): String = try {
        when (path.trim('/')) {
            "sources/catalog" -> catalogResponse()
            "sources/audit" -> EngineJson.encode(EngineAudit.serializer(), catalog.audit().toWire())
            "sources/catalogue/validate" -> validateCatalogue(params)
            "sources/catalogue" -> replaceCatalogue(params)
            "sources/install" -> EngineJson.encode(OkResponse.serializer(), OkResponse())
            "sources/popular" -> browse(params) { engine, page -> engine.getPopular(page) }
            "sources/latest" -> browse(params) { engine, page -> engine.getLatest(page) }
            "sources/search" -> browse(params) { engine, page ->
                engine.search(page, params["q"]?.trim()?.ifBlank { null }, MangaListFilter.EMPTY)
            }
            "manga/details" -> details(params)
            "manga/pages" -> pages(params)
            "sources/headers" -> headers(params)
            else -> error("Unknown path: $path")
        }
    } catch (error: Throwable) {
        EngineJson.encode(ErrorResponse.serializer(), ErrorResponse(error.message ?: error.toString()))
    }

    private fun catalogResponse(): String {
        val snapshot = catalog.snapshot()
        return EngineJson.encode(
            CatalogResponse.serializer(),
            CatalogResponse(snapshot.entries.map { it.toCatalogEntry() }, snapshot.audit.toWire()),
        )
    }

    private fun replaceCatalogue(params: Map<String, String>): String {
        val snapshot = catalog.replace(params["json"] ?: error("missing json"))
        cache.clear()
        return EngineJson.encode(
            CatalogResponse.serializer(),
            CatalogResponse(snapshot.entries.map { it.toCatalogEntry() }, snapshot.audit.toWire()),
        )
    }

    private fun validateCatalogue(params: Map<String, String>): String {
        val entries = catalog.validate(params["json"] ?: error("missing json"))
        return EngineJson.encode(
            CatalogResponse.serializer(), CatalogResponse(entries.map { it.toCatalogEntry() }),
        )
    }

    private fun browse(
        params: Map<String, String>,
        load: suspend (SourceEngine, Int) -> List<Manga>,
    ): String {
        val bound = bound(params)
        val page = ((params["page"]?.toIntOrNull() ?: 1) - 1).coerceAtLeast(0)
        val entries = runBlocking { load(bound.engine, page) }.map { it.toWire(bound.source) }
        return EngineJson.encode(BrowseResponse.serializer(), BrowseResponse(entries, entries.isNotEmpty()))
    }

    private fun details(params: Map<String, String>): String {
        val bound = bound(params)
        val url = params["url"] ?: error("missing url")
        val full = runBlocking { bound.engine.getDetails(Manga(id = url, title = "", url = url)) }
        return EngineJson.encode(
            DetailsResponse.serializer(),
            DetailsResponse(full.toWire(bound.source), full.chapters.orEmpty().map { it.toWire() }),
        )
    }

    private fun pages(params: Map<String, String>): String {
        val bound = bound(params)
        val url = params["url"] ?: error("missing url")
        val chapter = MangaChapter(
            id = url, title = null, url = url, branch = params["branch"], source = bound.source.catalogueId,
        )
        val pages = runBlocking {
            bound.engine.getPageList(chapter).map { page ->
                EnginePage(bound.engine.getPageImageUrl(page), page.headers.ifEmpty { null })
            }
        }
        return EngineJson.encode(PagesResponse.serializer(), PagesResponse(pages))
    }

    private fun headers(params: Map<String, String>): String {
        val source = bound(params).source
        return EngineJson.encode(
            HeadersResponse.serializer(), HeadersResponse(source.imageHeaders),
        )
    }

    private fun bound(params: Map<String, String>): Bound {
        val requested = params["id"] ?: error("missing id")
        val snapshot = catalog.snapshot()
        val source = snapshot.entries.firstOrNull { it.id == requested }
            ?: error("Unknown data-driven source: $requested")
        return cache.compute(source.id) { _, existing ->
            existing?.takeIf { it.revision == snapshot.revision } ?: Bound(snapshot.revision, source, factory(source))
        }!!
    }
}

private fun CatalogueAudit.toWire() = EngineAudit(
    platform = platform.key,
    visible = visible,
    hiddenBroken = hiddenBroken,
    hiddenDead = hiddenDead,
    hiddenCloudflareWallB = hiddenWallB,
    unsupportedRows = unsupportedRows,
    unsupportedEngines = unsupported.map { (engine, ids) -> EngineAuditGap(engine, ids.size, ids) },
    bundledEngines = EngineRegistry.engineIds.toList(),
    complete = isComplete,
)

private fun DataDrivenSource.toCatalogEntry() = EngineCatalogEntry(
    id = id, name = name, lang = language, isNsfw = isNsfw, contentType = contentType, domain = domain,
)

private fun Manga.toWire(source: DataDrivenSource) = EngineManga(
    id = legacyMangaId(legacyParserSourceName(source.catalogueId), url).toString(),
    title = title,
    altTitles = altTitles.toList().ifEmpty { null },
    url = url,
    coverUrl = coverUrl?.let { source.absoluteUrl(it) },
    authors = authors.toList().ifEmpty { null },
    description = description,
    rating = rating.takeIf { it >= 0 },
    isNsfw = isNsfw,
    contentRating = contentRating?.name,
    state = state?.name,
    tags = tags.map { EngineTag(it.key, it.title) }.ifEmpty { null },
)

private fun MangaChapter.toWire() = EngineChapter(
    id = id, title = title.orEmpty(), number = number, volume = volume.takeIf { it > 0 }, url = url,
    scanlator = scanlator, uploadDate = uploadDate.takeIf { it > 0 }, branch = branch,
)

private fun DataDrivenSource.absoluteUrl(value: String): String = when {
    value.isBlank() || value.startsWith("http://") || value.startsWith("https://") -> value
    else -> "https://${domain}/${value.trimStart('/')}"
}

object NativeDataDrivenEngine {
    private val delegate by lazy(::DataDrivenEngine)
    fun handle(path: String, params: Map<String, String>): String = delegate.handle(path, params)
}
