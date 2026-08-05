package com.nyora.ios.engine.svm

import com.oracle.svm.core.annotate.Alias
import com.oracle.svm.core.annotate.Substitute
import com.oracle.svm.core.annotate.TargetClass
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import org.koitharu.kotatsu.parsers.model.MangaChapter
import org.koitharu.kotatsu.parsers.model.MangaPage
import org.koitharu.kotatsu.parsers.model.MangaParserSource

// KomiicParser's baked-in default domain (ConfigKey.Domain("komiic.com")). KotatsuHost always
// resolves the compiled-in default, so this is the domain used at runtime.
private const val KOMIIC_DOMAIN = "komiic.com"

/**
 * GraalVM native-image substitution for `KomiicParser.getPages`.
 *
 * The original compiles on the JVM but crashes native-image analysis ("Frame states being
 * merged are incompatible: mismatch in rethrowException flag") — its inline
 * `runCatchingCancellable { … }` (inline try/catch) blocks sit INSIDE loops that also suspend
 * (`delay`, page prewarm, image-readiness precheck). Those blocks are pure anti-404 robustness.
 *
 * This keeps the essential logic — the `imagesByChapterId` GraphQL query (plain retry loop, no
 * inline catch) → build page URLs — and drops the un-compilable prewarm/precheck. `source` is
 * the constant `MangaParserSource.KOMIIC`, `domain` is the baked default, and the page `id` is
 * irrelevant to Nyora's output (only `url` is emitted) — so no inherited members are aliased,
 * only the parser's own private `apiCall`.
 */
@TargetClass(className = "org.koitharu.kotatsu.parsers.site.zh.KomiicParser")
internal class Target_KomiicParser {

    // Non-private so Kotlin doesn't emit a synthetic access$ bridge (which SVM would reject).
    // @Alias matches the target's private apiCall by name + signature regardless of visibility.
    @Alias
    suspend fun apiCall(query: String, operationName: String?, variables: JSONObject?): JSONObject =
        throw UnsupportedOperationException("alias")

    @Substitute
    suspend fun getPages(chapter: MangaChapter): List<MangaPage> {
        val chapterId = chapter.url.substringAfterLast('/')
        val comicId = chapter.branch
        val query = "query imagesByChapterId(\$chapterId: ID!) { " +
            "imagesByChapterId(chapterId: \$chapterId) { id kid height width __typename } }"
        val variables = JSONObject().apply { put("chapterId", chapterId) }

        var images: JSONArray = apiCall(query, "imagesByChapterId", variables)
            .optJSONArray("imagesByChapterId") ?: JSONArray()

        var attempt = 0
        while (images.length() == 0 && attempt < 3) {
            delay(300L * (attempt + 1))
            images = apiCall(query, "imagesByChapterId", variables)
                .optJSONArray("imagesByChapterId") ?: images
            attempt++
        }

        val pages = ArrayList<MangaPage>(images.length())
        for (i in 0 until images.length()) {
            val jo = images.optJSONObject(i) ?: continue
            val kid = jo.optString("kid", null)
            if (kid.isNullOrEmpty()) continue
            val img = "https://$KOMIIC_DOMAIN/api/image/$kid"
            val url = if (!comicId.isNullOrEmpty()) "$img#comic=$comicId&ep=$chapterId" else img
            pages.add(
                MangaPage(
                    id = (chapter.url + "/" + i).hashCode().toLong(),
                    url = url,
                    preview = null,
                    source = MangaParserSource.KOMIIC,
                )
            )
        }
        return pages
    }
}
