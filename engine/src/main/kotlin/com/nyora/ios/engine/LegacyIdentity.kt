package com.nyora.ios.engine

internal fun legacyMangaId(sourceName: String, mangaUrl: String): Long {
    var hash = 1125899906842597L
    for (character in sourceName + canonicalLegacyMangaUrl(sourceName, mangaUrl)) {
        hash = 31 * hash + character.code
    }
    return hash
}

internal fun canonicalLegacyMangaUrl(sourceName: String, mangaUrl: String): String {
    return when (legacyParserSourceName(sourceName)) {
        "ASURASCANS_US" -> mangaUrl.replaceFirst(
            Regex("^https?://(?:www\\.)?asurascans\\.com(?=/|$)", RegexOption.IGNORE_CASE),
            "",
        )
        "WEBTOONS_EN" -> Regex("(?:[?&]title_no=)([^&#]+)", RegexOption.IGNORE_CASE)
            .find(mangaUrl)?.groupValues?.get(1) ?: mangaUrl
        else -> mangaUrl
    }
}

internal fun legacyParserSourceName(sourceIdentity: String): String {
    val bare = sourceIdentity.removePrefix("JS_").removePrefix("DD_")
        .removePrefix("data:").removePrefix("parser:").removePrefix("script:")
    return when (bare.lowercase()) {
        "manganato" -> "MANGANATO"
        "manganelo" -> "MANGANELO_COM"
        "mangakakalot" -> "MANGAKAKALOT"
        "mangakakalottv" -> "MANGAKAKALOTTV"
        "mangafire_es_la" -> "MANGAFIRE_ESLA"
        "mangafire_pt_br" -> "MANGAFIRE_PTBR"
        "maid-id" -> "MAID_ID"
        "shiro-doujin" -> "SHIRO_DOUJIN"
        "komikindo-info", "mangasusuku" -> "KOMIKINDO_INFO"
        "mangabat" -> "HMANGABAT"
        "asurascans" -> "ASURASCANS_US"
        "webtoons" -> "WEBTOONS_EN"
        else -> bare.uppercase()
    }
}
