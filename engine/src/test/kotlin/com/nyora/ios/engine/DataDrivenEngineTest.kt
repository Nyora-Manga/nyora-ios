package com.nyora.ios.engine

import app.nyora.core.model.Manga
import app.nyora.core.model.MangaChapter
import app.nyora.core.model.MangaListFilter
import app.nyora.core.model.MangaPage
import app.nyora.core.model.MangaTag
import app.nyora.core.model.SortOrder
import app.nyora.data.engine.FilterCapabilities
import app.nyora.data.engine.SourceEngine
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class DataDrivenEngineTest {
    private val catalogueJson =
        """{"sources":[{"id":"alpha","name":"Alpha","lang":"en","engine":"madara","domain":"alpha.example","config":{"referer":"https://images.alpha.example/"}}]}"""

    @Test
    fun routesCatalogueBrowseDetailsPagesAndHeadersThroughOneBoundEngine() {
        val fake = FakeSourceEngine()
        val bridge = DataDrivenEngine(DataDrivenCatalog(catalogueJson)) { fake }

        val catalogue = objectValue(bridge.handle("sources/catalog", emptyMap()))
        assertEquals("data:alpha", catalogue["entries"]!!.jsonArray.single().jsonObject["id"]!!.jsonPrimitive.content)
        val audit = catalogue["audit"]!!.jsonObject
        assertEquals("ios", audit["platform"]!!.jsonPrimitive.content)
        assertEquals(1, audit["visible"]!!.jsonPrimitive.content.toInt())
        assertEquals(true, audit["complete"]!!.jsonPrimitive.content.toBoolean())
        assertTrue(audit["bundledEngines"]!!.jsonArray.size >= 49)
        assertEquals(0, objectValue(bridge.handle("sources/audit", emptyMap()))["unsupportedRows"]!!.jsonPrimitive.content.toInt())

        val browse = objectValue(bridge.handle("sources/popular", mapOf("id" to "data:alpha", "page" to "2")))
        assertEquals(1, fake.popularPage)
        assertEquals("Legacy title", browse["entries"]!!.jsonArray.single().jsonObject["title"]!!.jsonPrimitive.content)

        val details = objectValue(bridge.handle("manga/details", mapOf("id" to "data:alpha", "url" to "/series/1")))
        assertEquals("/series/1", fake.detailsUrl)
        assertEquals("Chapter 1", details["chapters"]!!.jsonArray.single().jsonObject["title"]!!.jsonPrimitive.content)

        val pages = objectValue(bridge.handle("manga/pages", mapOf("id" to "data:alpha", "url" to "/chapter/1")))
        assertEquals("https://cdn.example/1.jpg", pages["pages"]!!.jsonArray.single().jsonObject["url"]!!.jsonPrimitive.content)
        assertEquals("secret", pages["pages"]!!.jsonArray.single().jsonObject["headers"]!!.jsonObject["X-Key"]!!.jsonPrimitive.content)

        val headers = objectValue(bridge.handle("sources/headers", mapOf("id" to "data:alpha")))
        assertEquals("https://images.alpha.example/", headers["headers"]!!.jsonObject["Referer"]!!.jsonPrimitive.content)
    }

    @Test
    fun catalogueValidationRouteDoesNotReplaceOrInvalidateBindings() {
        var creates = 0
        val bridge = DataDrivenEngine(DataDrivenCatalog(catalogueJson)) { FakeSourceEngine().also { creates++ } }
        bridge.handle("sources/popular", mapOf("id" to "data:alpha"))

        val replacement = """{"sources":[{"id":"beta","name":"Beta","engine":"madara","domain":"beta.example","config":{}}]}"""
        val validated = objectValue(bridge.handle("sources/catalogue/validate", mapOf("json" to replacement)))

        assertEquals("data:beta", validated["entries"]!!.jsonArray.single().jsonObject["id"]!!.jsonPrimitive.content)
        bridge.handle("sources/popular", mapOf("id" to "data:alpha"))
        assertEquals(1, creates)
    }

    @Test
    fun preservesLegacyMangaHashWhileUsingCanonicalDataSourceIdentity() {
        val bridge = DataDrivenEngine(DataDrivenCatalog(catalogueJson)) { FakeSourceEngine() }
        val browse = objectValue(bridge.handle("sources/latest", mapOf("id" to "data:alpha")))
        val actual = browse["entries"]!!.jsonArray.single().jsonObject["id"]!!.jsonPrimitive.content

        assertEquals(legacyMangaId("ALPHA", "/series/1").toString(), actual)
    }

    @Test
    fun rejectsRetiredAndNoncanonicalSourceReferencesAtRuntime() {
        val bridge = DataDrivenEngine(DataDrivenCatalog(catalogueJson)) { FakeSourceEngine() }
        for (id in listOf("parser:ALPHA", "script:alpha", "JS_alpha", "DD_ALPHA", "alpha", "data:ALPHA")) {
            val result = objectValue(bridge.handle("sources/popular", mapOf("id" to id)))
            assertTrue("error" in result, "Accepted retired source identity: $id")
        }
    }

    @Test
    fun validCatalogueReplacementDropsCachedBindingsAndInvalidReplacementDoesNot() {
        var creates = 0
        val bridge = DataDrivenEngine(DataDrivenCatalog(catalogueJson)) { FakeSourceEngine().also { creates++ } }
        bridge.handle("sources/popular", mapOf("id" to "data:alpha"))
        bridge.handle("sources/popular", mapOf("id" to "data:alpha"))
        assertEquals(1, creates)

        val bad = objectValue(bridge.handle("sources/catalogue", mapOf("json" to "{bad")))
        assertTrue("error" in bad)
        bridge.handle("sources/popular", mapOf("id" to "data:alpha"))
        assertEquals(1, creates)

        val replacement = """{"sources":[{"id":"beta","name":"Beta","engine":"madara","domain":"beta.example","config":{}}]}"""
        val ok = objectValue(bridge.handle("sources/catalogue", mapOf("json" to replacement)))
        assertEquals("data:beta", ok["entries"]!!.jsonArray.single().jsonObject["id"]!!.jsonPrimitive.content)
        bridge.handle("sources/popular", mapOf("id" to "data:beta"))
        assertEquals(2, creates)
    }

    private fun objectValue(json: String) = Json.parseToJsonElement(json).jsonObject

    private class FakeSourceEngine : SourceEngine {
        override val source = DataDrivenCatalog(
            """{"sources":[{"id":"alpha","name":"Alpha","engine":"madara","domain":"alpha.example","config":{}}]}""",
        ).entries().single().definition
        override val availableSortOrders = setOf(SortOrder.POPULARITY)
        override val capabilities = FilterCapabilities()
        var popularPage: Int? = null
        var detailsUrl: String? = null

        override suspend fun getPopular(page: Int): List<Manga> {
            popularPage = page
            return listOf(stub())
        }
        override suspend fun getLatest(page: Int) = listOf(stub())
        override suspend fun search(page: Int, query: String?, filter: MangaListFilter) = listOf(stub())
        override suspend fun getAvailableTags(): Set<MangaTag> = emptySet()
        override suspend fun getDetails(manga: Manga): Manga {
            detailsUrl = manga.url
            return stub().copy(chapters = listOf(MangaChapter("c1", "Chapter 1", url = "/chapter/1")))
        }
        override suspend fun getPageList(chapter: MangaChapter) =
            listOf(MangaPage("/reader/1", headers = mapOf("X-Key" to "secret")))
        override suspend fun getPageImageUrl(page: MangaPage) = "https://cdn.example/1.jpg"

        private fun stub() = Manga(id = "/series/1", title = "Legacy title", url = "/series/1")
    }
}
