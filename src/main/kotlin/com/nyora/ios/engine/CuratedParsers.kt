package com.nyora.ios.engine

import org.koitharu.kotatsu.parsers.MangaParser
import org.koitharu.kotatsu.parsers.model.MangaParserSource

/**
 * Instantiates parsers by **reflection** from [ParserRegistry] (all ~1346 sources, generated
 * mechanically by GeneratorMain) — deliberately NOT via `MangaLoaderContext.newParserInstance`,
 * whose `when` references every parser and would drag un-compilable ones into the image.
 *
 * [EXCLUDED_CLASSES] holds parser classes that fail GraalVM native-image compilation (e.g. the
 * frame-state-merge bug). The build-exclude loop (scripts/buildAllParsers.sh) appends to it and
 * to the generated reflect-config until the image builds. Excluded sources simply don't appear.
 */
object CuratedParsers {

    /**
     * Parser FQCNs that fail native-image analysis (GraalVM frame-state-merge bug etc.) and are
     * dropped from the build. Kept in sync with native-engine/excluded-parsers.txt (seed for the
     * build-exclude loop) and reflected in the generated ParserRegistry + parser reflect-config.
     */
    val EXCLUDED_CLASSES: Set<String> = setOf(
        // KomiicParser is now included — its getPages is patched via a GraalVM @Substitute
        // (svm/Target_KomiicParser.kt), so nothing needs excluding.
    )

    private val classNames: Map<String, String> =
        ParserRegistry.classNames.filterValues { it !in EXCLUDED_CLASSES }

    fun names(): Set<String> = classNames.keys

    fun create(name: String, host: KotatsuHost): MangaParser? {
        val fqcn = classNames[name] ?: return null
        val cls = Class.forName(fqcn)
        val source = MangaParserSource.entries.firstOrNull { it.name == name }
        val ctors = cls.declaredConstructors.sortedByDescending { it.parameterCount }
        for (ctor in ctors) {
            ctor.isAccessible = true
            val instance = when (ctor.parameterCount) {
                2 -> if (source != null) runCatching { ctor.newInstance(host, source) }.getOrNull() else null
                1 -> runCatching { ctor.newInstance(host) }.getOrNull()
                else -> null
            }
            if (instance is MangaParser) return instance
        }
        error("No usable constructor for $fqcn")
    }
}
