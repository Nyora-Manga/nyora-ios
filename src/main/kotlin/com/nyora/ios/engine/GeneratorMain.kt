package com.nyora.ios.engine

import org.koitharu.kotatsu.parsers.model.MangaParserSource
import java.io.File

/**
 * Desktop-only code generator. Mechanically extracts, for EVERY `MangaParserSource`, the
 * concrete parser class the factory (`newParserInstance`) builds — so we can construct all
 * ~960 parsers by reflection in the native image without referencing the factory (which
 * would drag in un-compilable parsers). Runs on the JVM where the factory is fine.
 *
 * Emits into <outDir>:
 *   parser-map.txt      — `"NAME" to "FQCN",` lines for ParserRegistry
 *   parser-reflect.json — reflect-config entries (allDeclaredConstructors) for each class
 *
 * Usage: java -cp <cp> com.nyora.ios.engine.GeneratorMain <outDir> [excludeCsv]
 */
object GeneratorMain {
    @JvmStatic
    fun main(args: Array<String>) {
        val outDir = File(args.getOrNull(0) ?: "build/generated").apply { mkdirs() }
        val exclude = (args.getOrNull(1) ?: "").split(",").map { it.trim() }.filter { it.isNotEmpty() }.toSet()

        val host = KotatsuHost()
        val map = StringBuilder()
        val fqcns = sortedSetOf<String>()
        var ok = 0; var fail = 0; var excluded = 0

        for (s in MangaParserSource.entries.filter { it.name != "DUMMY" }.sortedBy { it.name }) {
            try {
                val real = unwrap(host.newParserInstance(s))
                val fqcn = real.javaClass.name
                if (fqcn in exclude) { excluded++; continue }
                // Escape '$' for the Kotlin string literal (nested classes like Foo$Bar would
                // otherwise be read as string-template interpolation). The runtime value stays
                // "Foo$Bar" — correct for Class.forName. The reflect-config JSON keeps raw '$'.
                val kotlinSafe = fqcn.replace("$", "\\$")
                map.append("        \"").append(s.name).append("\" to \"").append(kotlinSafe).append("\",\n")
                fqcns.add(fqcn)
                ok++
            } catch (t: Throwable) {
                System.err.println("SKIP ${s.name}: ${t.javaClass.simpleName}: ${t.message}")
                fail++
            }
        }

        File(outDir, "parser-map.txt").writeText(map.toString())

        val json = StringBuilder("[\n")
        fqcns.forEachIndexed { i, fqcn ->
            json.append("  { \"name\": \"").append(fqcn).append("\", \"allDeclaredConstructors\": true }")
            json.append(if (i < fqcns.size - 1) ",\n" else "\n")
        }
        json.append("]\n")
        File(outDir, "parser-reflect.json").writeText(json.toString())

        System.err.println("ported=$ok classes=${fqcns.size} skipped=$fail excludedByArg=$excluded")
    }

    private fun unwrap(instance: Any?): Any {
        if (instance == null) return Any()
        return try {
            val f = instance.javaClass.getDeclaredField("delegate"); f.isAccessible = true
            f.get(instance) ?: instance
        } catch (_: Throwable) { instance }
    }
}
