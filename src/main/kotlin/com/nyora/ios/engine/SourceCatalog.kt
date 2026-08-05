package com.nyora.ios.engine

import org.koitharu.kotatsu.parsers.model.ContentType
import org.koitharu.kotatsu.parsers.model.MangaParserSource

/**
 * Builds the `sources/catalog` payload from the parser library's own enum, so the iOS
 * Add-Source list is generated on-device (no cloud round-trip). Mirrors how the mac
 * helper's getJsSources() derives name/lang/contentType/isNsfw from each source.
 *
 * Each entry also carries the source's live `domain` (with SourcePatches overrides applied),
 * so the app can show the source's favicon in the Add-Source list without a per-source call.
 * Resolving every domain instantiates each parser once (~0.5s for all ~1346), so the payload
 * is computed once and cached for the process lifetime.
 */
object SourceCatalog {

    private val cachedJson: String by lazy { build() }

    fun catalogJson(): String = cachedJson

    private fun build(): String {
        val curated = CuratedParsers.names()
        // One shared host is enough — we only read each parser's domain, never make requests.
        val host = KotatsuHost()
        val entries = MangaParserSource.entries
            .asSequence()
            .filter { it.name != "DUMMY" && it.name in curated }  // only sources this build can actually parse
            .map { s ->
                EngineCatalogEntry(
                    id = "parser:${s.name}",
                    // Rebranded sources (Astra Comic, Tilki Scans, ToonDex, …) show their new name.
                    name = SourcePatches.TITLE_OVERRIDES[s.name] ?: s.title,
                    lang = s.locale,
                    isNsfw = s.contentType == ContentType.HENTAI,
                    contentType = s.contentType.name,
                    domain = domainOf(s.name, host),
                )
            }
            .sortedBy { it.name.lowercase() }
            .toList()
        return EngineJson.encode(CatalogResponse.serializer(), CatalogResponse(entries))
    }

    /** The source's effective domain (custom-service host, else ConfigKey.Domain with override). */
    private fun domainOf(name: String, host: KotatsuHost): String? {
        // Custom JSON-API services replace the broken kotatsu parser, so use THEIR live host —
        // the kotatsu parser's baked-in domain is dead (e.g. TOONILY_ME -> toonily.me).
        when {
            name.startsWith("MANGAFIRE") -> return "mangafire.to"
            name == "TOONILY_ME" -> return "toontop.io"
        }
        return try {
            CuratedParsers.create(name, host)?.domain?.ifBlank { null }
        } catch (_: Throwable) {
            SourcePatches.DOMAIN_OVERRIDES[name]  // fall back to a known override if instantiation fails
        }
    }
}
