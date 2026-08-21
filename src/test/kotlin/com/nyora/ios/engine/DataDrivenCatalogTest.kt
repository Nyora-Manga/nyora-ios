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
