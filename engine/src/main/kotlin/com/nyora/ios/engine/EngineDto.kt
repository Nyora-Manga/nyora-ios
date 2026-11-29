package com.nyora.ios.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json

object EngineJson {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = false
        explicitNulls = false
    }

    fun <T> encode(serializer: KSerializer<T>, value: T): String =
        json.encodeToString(serializer, value)
}

/**
 * Wire DTOs the on-device engine emits. Field names are byte-identical to the cloud
 * helper's REST JSON so the iOS Swift decoders in `NyoraSource.swift`
 * (NyoraManga / NyoraChapter / NyoraPage / NyoraCatalogEntry + the four response
 * envelopes) decode the local output unchanged.
 *
 * Only fields the Swift side actually reads are emitted. Swift's JSONDecoder ignores
 * unknown keys and only requires the non-optional ones (`id`, `title` on manga;
 * `id`, `title` on chapter; `url` on page; `id`/`name` on catalog).
 */

@Serializable
data class EngineTag(
    val key: String? = null,
    val title: String,
)

@Serializable
data class EngineManga(
    val id: String,
    val title: String,
    val altTitles: List<String>? = null,
    val url: String? = null,
    val coverUrl: String? = null,
    val authors: List<String>? = null,
    val description: String? = null,
    val rating: Float? = null,
    val isNsfw: Boolean? = null,
    val contentRating: String? = null,  // "SAFE" | "SUGGESTIVE" | "ADULT"
    val state: String? = null,          // "ONGOING" | "FINISHED" | "ABANDONED" | "PAUSED" | …
    val tags: List<EngineTag>? = null,
)

@Serializable
data class EngineChapter(
    val id: String,
    val title: String,
    val number: Float? = null,
    val volume: Int? = null,
    val url: String? = null,
    val scanlator: String? = null,
    val uploadDate: Long? = null,       // epoch millis (Swift decodes Int64)
    val branch: String? = null,
)

@Serializable
data class EnginePage(
    val url: String,
    val headers: Map<String, String>? = null,
)

@Serializable
data class EngineCatalogEntry(
    val id: String,        // "data:mangadex"
    val name: String,
    val lang: String,
    val isNsfw: Boolean = false,
    val contentType: String? = null,    // e.g. "MANGA" | "HENTAI" | "COMICS"
    val domain: String? = null,         // live site domain (override applied) — drives the source favicon
)

// --- Response envelopes (mirror NyoraRestServer's *Response data classes) ---

@Serializable
data class BrowseResponse(
    val entries: List<EngineManga>,
    val hasNextPage: Boolean,
)

@Serializable
data class DetailsResponse(
    val manga: EngineManga,
    val chapters: List<EngineChapter>,
)

@Serializable
data class PagesResponse(
    val pages: List<EnginePage>,
)

@Serializable
data class CatalogResponse(
    val entries: List<EngineCatalogEntry>,
    /** What this framework hid and what it cannot render; see PLATFORM_GATING.md in the data repo. */
    val audit: EngineAudit? = null,
)

/** Per-engine gap: catalogue rows whose engine key this framework was built without. */
@Serializable
data class EngineAuditGap(
    val engine: String,
    val rows: Int,
    val ids: List<String>,
)

@Serializable
data class EngineAudit(
    val platform: String,
    val visible: Int,
    val hiddenBroken: Int,
    val hiddenDead: Int,
    val hiddenCloudflareWallB: Int,
    val unsupportedRows: Int,
    val unsupportedEngines: List<EngineAuditGap>,
    /** Engine keys compiled into this framework, for support reports. */
    val bundledEngines: List<String>,
    val complete: Boolean,
)

@Serializable
data class OkResponse(
    val ok: Boolean = true,
)

/** Per-source image/request headers (User-Agent, Referer, …) so the app fetches covers/pages
 *  with the SAME headers the parser uses — required by hotlink-protected sources. */
@Serializable
data class HeadersResponse(
    val headers: Map<String, String>,
)

@Serializable
data class ErrorResponse(
    val error: String,
)
