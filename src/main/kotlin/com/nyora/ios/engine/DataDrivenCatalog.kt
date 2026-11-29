package com.nyora.ios.engine

import app.nyora.core.model.SortOrder
import app.nyora.data.catalogue.CatalogueAudit
import app.nyora.data.catalogue.CatalogueGate
import app.nyora.data.catalogue.ClientPlatform
import app.nyora.data.catalogue.GatePolicy
import app.nyora.data.catalogue.RowGate
import app.nyora.data.catalogue.Verdict
import app.nyora.data.engine.ContentType
import app.nyora.data.engine.EngineConfig
import app.nyora.data.engine.EngineId
import app.nyora.data.engine.FilterCapabilities
import app.nyora.data.engine.SourceDef
import app.nyora.data.engine.StaticTag
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

data class DataDrivenSource(
    val id: String,
    val catalogueId: String,
    val name: String,
    val language: String,
    val isNsfw: Boolean,
    val contentType: String,
    val domain: String,
    val engineKey: String,
    val definition: SourceDef,
    val imageHeaders: Map<String, String>,
)

/**
 * The catalogue the iOS app browses. Row admission is decided by the shared [CatalogueGate] with
 * the iOS platform policy (the app solves Cloudflare on the device, so Wall-B rows stay visible), and
 * every parse records a [CatalogueAudit]: what was hidden, and which engine keys this framework has
 * no engine for. The app reads the audit from `sources/catalog` / `sources/audit`, so a framework
 * built from a stale engine set reports the gap instead of silently showing fewer sources.
 */
class DataDrivenCatalog(
    bundledJson: String = readBundledCatalogue(),
    private val blockedIds: Set<String> = readBlockedSourceIds(),
    private val platform: ClientPlatform = ClientPlatform.IOS,
) {
    data class Snapshot(val entries: List<DataDrivenSource>, val revision: Long, val audit: CatalogueAudit)

    data class Parsed(val entries: List<DataDrivenSource>, val audit: CatalogueAudit)

    private val policy = GatePolicy(deadIds = blockedIds)

    @Volatile
    private var state = parse(bundledJson).let { Snapshot(it.entries, revision = 0, audit = it.audit) }

    fun entries(): List<DataDrivenSource> = synchronized(this) { state.entries }

    fun find(id: String): DataDrivenSource? = synchronized(this) {
        state.entries.firstOrNull { it.id == id }
    }

    fun snapshot(): Snapshot = synchronized(this) { state }

    fun audit(): CatalogueAudit = synchronized(this) { state.audit }

    fun validate(json: String): List<DataDrivenSource> = parse(json).entries

    fun replace(json: String): Snapshot {
        val parsed = parse(json)
        return synchronized(this) {
            Snapshot(parsed.entries, state.revision + 1, parsed.audit).also { state = it }
        }
    }

    private fun parse(json: String): Parsed {
        val rows = try {
            JSONObject(json).optJSONArray("sources")
                ?: throw IllegalArgumentException("Data-driven catalogue must contain a sources array")
        } catch (error: IllegalArgumentException) {
            throw error
        } catch (error: Exception) {
            throw IllegalArgumentException("Invalid data-driven catalogue", error)
        }

        val gates = ArrayList<RowGate>(rows.length())
        val supported = buildList {
            val seen = mutableSetOf<String>()
            for (index in 0 until rows.length()) {
                val row = rows.getJSONObject(index)
                val gate = RowGate.of(row)
                gates += gate
                val catalogueId = gate.id
                require(catalogueId.matches(Regex("[A-Za-z0-9][A-Za-z0-9._-]*"))) { "Invalid data-driven source id: $catalogueId" }
                if (CatalogueGate.verdict(gate, platform, policy) != Verdict.VISIBLE) continue
                require(seen.add(catalogueId.lowercase(Locale.ROOT))) { "Duplicate data-driven source id: $catalogueId" }
                add(row.toDataDrivenSource(catalogueId, gate.engine))
            }
        }
        require(supported.isNotEmpty()) { "Data-driven catalogue contains no supported sources" }
        return Parsed(supported, CatalogueGate.audit(gates, platform, policy))
    }

    companion object {
        private fun readBundledCatalogue(): String {
            val stream = requireNotNull(DataDrivenCatalog::class.java.classLoader
                .getResourceAsStream("nyora/catalogue.json")) {
                "Bundled data-driven catalogue is missing"
            }
            return stream.bufferedReader().use { it.readText() }
        }

        private fun readBlockedSourceIds(): Set<String> {
            val stream = requireNotNull(DataDrivenCatalog::class.java.classLoader
                .getResourceAsStream("nyora/blocked-sources.json")) {
                "Bundled blocked-source catalogue is missing"
            }
            val rows = JSONObject(stream.bufferedReader().use { it.readText() })
                .getJSONArray("deadSourceIds")
            return buildSet {
                for (index in 0 until rows.length()) add(rows.getString(index).uppercase())
            }
        }
    }
}

private fun JSONObject.toDataDrivenSource(catalogueId: String, engineKey: String): DataDrivenSource {
    val domain = getString("domain").trim()
    require(domain.isNotEmpty()) { "Data-driven source domain is blank: $catalogueId" }
    val configObject = optJSONObject("config") ?: JSONObject()
    val rawConfig = configObject.toRawMap() +
        (optJSONObject("configComplex") ?: JSONObject()).toRawMap() +
        buildMap {
            listOf("antiBot", "cfWall", "needsCustomLogic").forEach { key ->
                if (has(key)) put(key, unwrap(get(key)))
            }
        }
    val definition = SourceDef(
        id = catalogueId,
        name = optString("name", catalogueId),
        lang = optString("lang", "en"),
        nsfw = optBoolean("nsfw", false),
        contentType = parseContentType(optString("contentType", "MANGA")),
        engine = if (engineKey == EngineId.MANGAREADER.key) EngineId.MANGAREADER else EngineId.MADARA,
        domain = domain,
        config = typedConfig(engineKey, configObject, this, domain),
        rawConfig = rawConfig,
    )
    return DataDrivenSource(
        id = "data:${catalogueId.lowercase(Locale.ROOT)}",
        catalogueId = catalogueId,
        name = definition.name,
        language = definition.lang,
        isNsfw = definition.nsfw,
        contentType = optString("contentType", "MANGA").uppercase(),
        domain = domain,
        engineKey = engineKey,
        definition = definition,
        imageHeaders = imageHeaders(configObject, domain),
    )
}

private fun imageHeaders(config: JSONObject, domain: String): Map<String, String> {
    val defaultReferer = "https://$domain/"
    val referer = when (val configured = config.opt("referer")) {
        is String -> configured.ifBlank { defaultReferer }.replace("{domain}", domain)
        is Boolean -> if (configured) defaultReferer else null
        else -> defaultReferer
    }
    return referer?.let { mapOf("Referer" to it) }.orEmpty()
}

private fun typedConfig(
    engineKey: String,
    config: JSONObject,
    row: JSONObject,
    domain: String,
): EngineConfig = when (engineKey) {
    EngineId.MANGAREADER.key -> mangaReaderConfig(config, domain)
    else -> madaraConfig(config, row)
}

private fun madaraConfig(config: JSONObject, row: JSONObject): EngineConfig.Madara {
    val base = EngineConfig.Madara()
    val selectors = config.optJSONObject("selectors")
    val images = config.optJSONObject("images")
    return base.copy(
        pageSize = config.optInt("pageSize", row.optInt("pageSize", base.pageSize)),
        locale = config.stringOrNull("locale") ?: base.locale,
        datePattern = config.optString("datePattern", base.datePattern),
        tagPrefix = config.optString("tagPrefix", base.tagPrefix),
        listUrl = config.optString("listUrl", base.listUrl),
        withoutAjax = config.optBoolean("withoutAjax", base.withoutAjax),
        postReq = config.optBoolean("postReq", base.postReq),
        postDataReq = config.optString("postDataReq", base.postDataReq),
        stylePage = config.optString("stylePage", base.stylePage),
        authorSearchSupported = config.optBoolean("authorSearchSupported", base.authorSearchSupported),
        sortOrders = config.optEnumList<SortOrder>("sortOrders") ?: base.sortOrders,
        capabilities = config.optCapabilities(base.capabilities),
        selectors = base.selectors.copy(
            chapter = selectors.stringOrNull("chapter") ?: config.stringOrNull("selectChapter"),
            page = selectors.stringOrNull("page") ?: config.stringOrNull("selectPage"),
            bodyPage = selectors.stringOrNull("bodyPage") ?: config.stringOrNull("selectBodyPage"),
            desc = selectors.stringOrNull("desc") ?: config.stringOrNull("selectDesc"),
            genre = selectors.stringOrNull("genre") ?: config.stringOrNull("selectGenre"),
            date = selectors.stringOrNull("date") ?: config.stringOrNull("selectDate"),
            state = selectors.stringOrNull("state") ?: config.stringOrNull("selectState"),
            alt = selectors.stringOrNull("alt") ?: config.stringOrNull("selectAlt"),
            testAsync = selectors.stringOrNull("testAsync") ?: config.stringOrNull("selectTestAsync"),
        ),
        images = base.images.copy(
            stripStyleParam = images?.optBoolean("stripStyleParam", base.images.stripStyleParam)
                ?: base.images.stripStyleParam,
            imgAttrCandidates = images.optStringList("imgAttrCandidates") ?: base.images.imgAttrCandidates,
            pageImgSelector = images.stringOrNull("pageImgSelector"),
        ),
        staticTags = config.optJSONArray("staticTags")?.let { tags ->
            buildList {
                for (index in 0 until tags.length()) {
                    val tag = tags.optJSONObject(index) ?: continue
                    val key = tag.stringOrNull("key") ?: continue
                    add(StaticTag(key, tag.stringOrNull("title") ?: key))
                }
            }
        } ?: base.staticTags,
        extraStatusMap = config.optStringMap("extraStatusMap") ?: base.extraStatusMap,
        forwardCloudflareCookies = config.optBoolean(
            "forwardCloudflareCookies",
            base.forwardCloudflareCookies,
        ),
    )
}

private fun mangaReaderConfig(config: JSONObject, domain: String): EngineConfig.MangaReader {
    val base = EngineConfig.MangaReader()
    val selectors = config.optJSONObject("selectors")
    return base.copy(
        domains = (listOf(domain) + config.optStringList("domains").orEmpty()).distinct(),
        pageSize = config.optInt("pageSize", base.pageSize),
        searchPageSize = config.optInt("searchPageSize", base.searchPageSize),
        listUrl = config.optString("listUrl", base.listUrl),
        datePattern = config.optString("datePattern", base.datePattern),
        locale = config.stringOrNull("locale") ?: base.locale,
        userAgent = config.stringOrNull("userAgent") ?: base.userAgent,
        defaultSortOrder = config.optEnum<SortOrder>("defaultSortOrder") ?: base.defaultSortOrder,
        sortOrders = config.optEnumList<SortOrder>("sortOrders") ?: base.sortOrders,
        capabilities = config.optCapabilities(base.capabilities),
        availableStates = config.optStringList("availableStates") ?: base.availableStates,
        availableContentTypes = config.optStringList("availableContentTypes") ?: base.availableContentTypes,
        selectors = base.selectors.copy(
            mangaList = selectors.stringOrNull("mangaList"),
            mangaListImg = selectors.stringOrNull("mangaListImg"),
            mangaListTitle = selectors.stringOrNull("mangaListTitle"),
            chapter = selectors.stringOrNull("chapter"),
            description = selectors.stringOrNull("description"),
            page = selectors.stringOrNull("page"),
            script = selectors.stringOrNull("script"),
            testScript = selectors.stringOrNull("testScript"),
        ),
        encodedSrc = config.optBoolean("encodedSrc", base.encodedSrc),
        netshield = config.optBoolean("netshield", base.netshield),
        cloudflare = config.optBoolean("cloudflare", base.cloudflare),
        statusOverrides = config.optStringMap("statusOverrides") ?: base.statusOverrides,
        relativeDateWords = config.optStringMap("relativeDateWords") ?: base.relativeDateWords,
    )
}

private fun parseContentType(value: String): ContentType =
    runCatching { ContentType.valueOf(value.uppercase()) }.getOrDefault(ContentType.MANGA)

private fun JSONObject.toRawMap(): Map<String, Any?> = buildMap {
    this@toRawMap.keys().forEach { key -> put(key, unwrap(this@toRawMap.get(key))) }
}

private fun JSONArray.toRawList(): List<Any?> = List(length()) { unwrap(get(it)) }

private fun unwrap(value: Any?): Any? = when (value) {
    is JSONObject -> value.toRawMap()
    is JSONArray -> value.toRawList()
    JSONObject.NULL -> null
    else -> value
}

private fun JSONObject?.stringOrNull(name: String): String? =
    this?.optString(name, null)?.takeIf(String::isNotBlank)

private fun JSONObject?.optStringList(name: String): List<String>? =
    this?.optJSONArray(name)?.let { array ->
        buildList {
            for (index in 0 until array.length()) {
                array.optString(index, null)?.takeIf(String::isNotBlank)?.let(::add)
            }
        }
    }

private fun JSONObject.optStringMap(name: String): Map<String, String>? =
    optJSONObject(name)?.let { value ->
        buildMap {
            value.keys().forEach { key -> value.optString(key, null)?.let { put(key, it) } }
        }
    }

private inline fun <reified T : Enum<T>> JSONObject.optEnum(name: String): T? =
    stringOrNull(name)?.let { value -> enumValues<T>().firstOrNull { it.name.equals(value, true) } }

private inline fun <reified T : Enum<T>> JSONObject.optEnumList(name: String): List<T>? =
    optStringList(name)?.mapNotNull { value -> enumValues<T>().firstOrNull { it.name.equals(value, true) } }

private fun JSONObject.optCapabilities(base: FilterCapabilities): FilterCapabilities {
    val value = optJSONObject("capabilities") ?: return base
    return base.copy(
        multipleTags = value.optBoolean("multipleTags", base.multipleTags),
        tagsExclusion = value.optBoolean("tagsExclusion", base.tagsExclusion),
        search = value.optBoolean("search", base.search),
        searchWithFilters = value.optBoolean("searchWithFilters", base.searchWithFilters),
        year = value.optBoolean("year", base.year),
        authorSearch = value.optBoolean("authorSearch", base.authorSearch),
    )
}
