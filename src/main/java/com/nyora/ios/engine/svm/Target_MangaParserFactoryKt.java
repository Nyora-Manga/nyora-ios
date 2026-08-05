package com.nyora.ios.engine.svm;

import com.oracle.svm.core.annotate.Substitute;
import com.oracle.svm.core.annotate.TargetClass;

import com.nyora.ios.engine.CuratedParsers;
import com.nyora.ios.engine.KotatsuHost;

import org.koitharu.kotatsu.parsers.MangaLoaderContext;
import org.koitharu.kotatsu.parsers.MangaParser;
import org.koitharu.kotatsu.parsers.model.MangaParserSource;

/**
 * GraalVM native-image substitution for kotatsu's parser factory.
 *
 * The original {@code MangaParserFactoryKt.newParser(source, context)} is one giant
 * {@code when} that hard-references EVERY parser class. Because the base parser classes
 * (AbstractMangaParser/FlexibleMangaParser) reach it via LinkResolver, that reference makes
 * ALL ~1346 parsers reachable from any single parser — so one un-compilable parser
 * (KomiicParser's frame-state-merge bug, etc.) fails the whole image and exclusion is
 * impossible.
 *
 * Replacing the method body with a reflection lookup ({@link CuratedParsers}) severs the
 * hard reference: native-image then only pulls in the parser classes actually registered in
 * the reflect-config (the curated/generated set minus any that don't compile). Cross-source
 * link resolution still works for included sources and throws for excluded ones.
 */
@TargetClass(className = "org.koitharu.kotatsu.parsers.MangaParserFactoryKt")
final class Target_MangaParserFactoryKt {

    @Substitute
    public static MangaParser newParser(MangaParserSource source, MangaLoaderContext context) {
        MangaParser p = CuratedParsers.INSTANCE.create(source.name(), (KotatsuHost) context);
        if (p == null) {
            throw new IllegalStateException("Source not available in native build: " + source.name());
        }
        return p;
    }
}
