package com.nyora.ios.engine

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

class DataDrivenCatalogTest {
    @Test
    fun bundledCatalogueLoadsSupportedDefinitions() {
        val entries = DataDrivenCatalog().entries()

        assertTrue(entries.size > 500)
        assertTrue(entries.all { it.id.startsWith("data:") && it.domain.isNotBlank() })
    }

    @Test
    fun exposesOnlySupportedNonBrokenSourcesWithCanonicalIds() {
        val catalog = DataDrivenCatalog(
            """
            {"sources":[
              {"id":"alpha","name":"Alpha","lang":"en","engine":"madara","domain":"alpha.example","config":{}},
              {"id":"adult","name":"Adult","lang":"ja","engine":"mangareader","domain":"adult.example","nsfw":true,"contentType":"HENTAI","config":{}},
              {"id":"ANCIENTCOMICS","name":"Canonically dead","engine":"madara","domain":"dead.example","config":{}},
              {"id":"broken","name":"Broken","engine":"madara","domain":"broken.example","broken":true,"config":{}},
              {"id":"future","name":"Future","engine":"not-bundled","domain":"future.example","config":{}}
            ]}
            """.trimIndent(),
        )

        assertEquals(listOf("data:alpha", "data:adult"), catalog.entries().map { it.id })
        assertEquals("en", catalog.find("data:alpha")?.language)
        assertEquals(true, catalog.find("data:adult")?.isNsfw)
        assertEquals("HENTAI", catalog.find("data:adult")?.contentType)
        assertNull(catalog.find("parser:alpha"))
    }

    @Test
    fun bundledCatalogueIsCompleteForThisFrameworkAndKeepsCloudflareWallBSources() {
        val audit = DataDrivenCatalog().audit()

        // MangaFire is the one known gap: the helper and Android serve it through a native adapter
        // that has no iOS counterpart yet. Any other engine key here means this framework was built
        // from an engine set older than its catalogue.
        assertEquals(emptySet<String>(), audit.unsupported.keys, "framework built without engines the catalogue needs: ${audit.summary()}")
        assertEquals(0, audit.hiddenWallB, "iOS solves Cloudflare on the device; Wall-B rows must stay visible")
        assertEquals(DataDrivenCatalog().entries().size, audit.visible)
    }

    @Test
    fun unsupportedEnginesAreReportedInTheAuditInsteadOfVanishing() {
        val catalog = DataDrivenCatalog(
            """
            {"sources":[
              {"id":"alpha","name":"Alpha","lang":"en","engine":"madara","domain":"alpha.example","config":{}},
              {"id":"wall","name":"Wall","lang":"en","engine":"madara","domain":"wall.example","antiBot":"cloudflare","cfWall":"B","config":{}},
              {"id":"future","name":"Future","engine":"not-bundled","domain":"future.example","config":{}},
              {"id":"future2","name":"Future 2","engine":"not-bundled","domain":"future2.example","config":{}},
              {"id":"broken","name":"Broken","engine":"madara","domain":"broken.example","broken":true,"config":{}},
              {"id":"ANCIENTCOMICS","name":"Canonically dead","engine":"madara","domain":"dead.example","config":{}}
            ]}
            """.trimIndent(),
        )

        val audit = catalog.audit()
        assertEquals(listOf("data:alpha", "data:wall"), catalog.entries().map { it.id })
        assertEquals(2, audit.visible)
        assertEquals(1, audit.hiddenBroken)
        assertEquals(1, audit.hiddenDead)
        assertEquals(0, audit.hiddenWallB)
        assertEquals(mapOf("not-bundled" to listOf("future", "future2")), audit.unsupported)
        assertEquals(false, audit.isComplete)
    }

    @Test
    fun catalogueCaseNormalizesWithoutRewritingTheCatalogueIdentity() {
        val catalog = DataDrivenCatalog(
            """{"sources":[{"id":"Mixed_ID","name":"Asura","engine":"madara","domain":"asura.example","config":{}}]}""",
        )
        assertEquals("data:mixed_id", catalog.entries().single().id)
        assertTrue(catalog.find("data:mixed_id") != null)
        assertNull(catalog.find("data:Mixed_ID"))
    }

    @Test
    fun rejectsInvalidCatalogueIdentitiesWithoutReplacingTheSnapshot() {
        val catalog = DataDrivenCatalog(
            """{"sources":[{"id":"alpha","name":"Alpha","engine":"madara","domain":"alpha.example","config":{}}]}""",
        )
        for (id in listOf("parser:alpha", "data:alpha", "/alpha", "alpha beta", ".alpha", "")) {
            assertFailsWith<IllegalArgumentException>(id) {
                catalog.replace("""{"sources":[{"id":"$id","name":"Invalid","engine":"madara","domain":"alpha.example","config":{}}]}""")
            }
            assertEquals(listOf("data:alpha"), catalog.entries().map { it.id })
            assertEquals(0, catalog.snapshot().revision)
        }
    }

    @Test
    fun validationDoesNotReplaceTheActiveSnapshot() {
        val catalog = DataDrivenCatalog(
            """{"sources":[{"id":"alpha","name":"Alpha","engine":"madara","domain":"alpha.example","config":{}}]}""",
        )

        val validated = catalog.validate(
            """{"sources":[{"id":"beta","name":"Beta","engine":"madara","domain":"beta.example","config":{}}]}""",
        )

        assertEquals(listOf("data:beta"), validated.map { it.id })
        assertEquals(listOf("data:alpha"), catalog.entries().map { it.id })
        assertEquals(0, catalog.snapshot().revision)
    }

    @Test
    fun invalidReplacementLeavesThePreviousSnapshotActive() {
        val original =
            """{"sources":[{"id":"alpha","name":"Alpha","engine":"madara","domain":"alpha.example","config":{}}]}"""
        val catalog = DataDrivenCatalog(original)
        val before = catalog.snapshot()

        assertFailsWith<IllegalArgumentException> {
            catalog.replace("""{"sources":[{"id":"duplicate","name":"One","engine":"madara","domain":"one.example","config":{}},{"id":"duplicate","name":"Two","engine":"madara","domain":"two.example","config":{}}]}""")
        }
        assertFailsWith<IllegalArgumentException> {
            catalog.replace("""{"sources":[{"id":"future","name":"Future","engine":"not-bundled","domain":"future.example","config":{}}]}""")
        }

        val after = catalog.snapshot()
        assertEquals(before.revision, after.revision)
        assertEquals(listOf("data:alpha"), after.entries.map { it.id })
    }

    @Test
    fun validReplacementAdvancesOneRevisionAndChangesLookupsAtomically() {
        val catalog = DataDrivenCatalog(
            """{"sources":[{"id":"alpha","name":"Alpha","engine":"madara","domain":"alpha.example","config":{}}]}""",
        )

        val updated = catalog.replace(
            """{"sources":[{"id":"beta","name":"Beta","lang":"fr","engine":"mangareader","domain":"beta.example","config":{}}]}""",
        )

        assertEquals(1L, updated.revision)
        assertEquals(listOf("data:beta"), updated.entries.map { it.id })
        assertNull(catalog.find("data:alpha"))
        assertTrue(catalog.find("data:beta") != null)
    }
}
