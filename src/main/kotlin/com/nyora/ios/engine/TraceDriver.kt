package com.nyora.ios.engine

/**
 * Desktop-only driver used to generate GraalVM reachability config with the tracing
 * agent (scripts/traceConfig.sh). Runs on a normal JVM where [NativeHttpTransport.handler]
 * is null, so [NativeTransportInterceptor] falls through to real OkHttp networking — which
 * exercises the SAME reflection/resource paths the parsers hit on-device. The agent records
 * them and merges into src/main/resources/META-INF/native-image/…
 *
 * Usage: pass a comma-separated list of parser ids (default: a representative spread).
 */
object TraceDriver {
    @JvmStatic
    fun main(args: Array<String>) {
        val ids = (args.getOrNull(0) ?: DEFAULT_IDS).split(",").map { it.trim() }.filter { it.isNotEmpty() }
        println(ParserEngine.handle("sources/catalog", emptyMap()).take(200))
        for (id in ids) {
            val sid = if (id.startsWith("parser:")) id else "parser:$id"
            runCatching {
                val browse = ParserEngine.handle("sources/popular", mapOf("id" to sid, "page" to "1"))
                println("[$sid] popular -> ${browse.take(160)}")
                // Pull one manga's details + pages to trace those code paths too.
                val firstUrl = Regex("\"url\":\"([^\"]+)\"").find(browse)?.groupValues?.get(1)
                if (firstUrl != null) {
                    val details = ParserEngine.handle("manga/details", mapOf("id" to sid, "url" to firstUrl))
                    println("[$sid] details -> ${details.take(160)}")
                    val chapUrl = Regex("\"chapters\":\\[\\{[^}]*\"url\":\"([^\"]+)\"").find(details)?.groupValues?.get(1)
                    if (chapUrl != null) {
                        val pages = ParserEngine.handle("manga/pages", mapOf("id" to sid, "url" to chapUrl))
                        println("[$sid] pages -> ${pages.take(160)}")
                    }
                }
            }.onFailure { println("[$sid] FAILED: ${it.message}") }
        }
    }

    // A spread across parser families (Madara, MangaDex API, custom) to widen coverage.
    private const val DEFAULT_IDS =
        "MANGADEX,ASURASCANS,FLAMECOMICS,MANGAPILL,MANGAGO,TOONILY,MANGAREAD,MANHUAPLUS"
}
