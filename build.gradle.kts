import org.gradle.api.tasks.Exec

// ---------------------------------------------------------------------------
// Nyora iOS native parser engine
//
// Compiles Nyora's bundled generic data-driven engines
// into an iOS ARM64 static library via GraalVM Native Image, cross-compiled with
// Gluon Substrate. The library exposes a tiny C ABI (see NyoraNativeEntry.kt) that
// speaks the SAME JSON protocol as the cloud helper's REST endpoints, so the Swift
// side (NyoraHelper) only swaps its transport — no decoder/mapper changes.
//
// Two build stages:
//   1. `:assemble`   — plain Kotlin/JVM compile (verifiable on any machine).
//   2. `nativeImageIos` — native-image + Substrate cross-compile to a .a for iOS.
//      Requires the GraalVM iOS toolchain on a macOS host (see NATIVE_IOS.md).
// ---------------------------------------------------------------------------

plugins {
    kotlin("jvm") version "2.1.21"
    kotlin("plugin.serialization") version "2.1.21"
    application
}

group = "com.nyora.ios"
version = "0.1.0"

repositories {
    google()
    mavenCentral()
    maven("https://jitpack.io")
}

val dataDrivenRoot = layout.projectDirectory.dir("data")
val dataDrivenResources = layout.buildDirectory.dir("generated/data-driven-resources")

val bundleDataDrivenCatalogue by tasks.registering(Copy::class) {
    from(dataDrivenRoot.file("catalogue.json"))
    into(dataDrivenResources.map { it.dir("nyora") })
}

// Gluon Substrate (the iOS cross-compiler driver) + its transitive deps, resolved into a
// classpath the scripts/iosBuild driver runs against. Kept in its own configuration so it
// never touches the engine's own classpath.
val substrateTool: Configuration by configurations.creating
tasks.register("printSubstrateClasspath") {
    group = "nyora"
    dependsOn(substrateTool)
    doLast {
        val out = layout.buildDirectory.file("substrate-classpath.txt").get().asFile
        out.parentFile.mkdirs()
        out.writeText(substrateTool.asPath)
        println("substrate classpath -> ${out.absolutePath}")
    }
}

dependencies {
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0")

    // The real network + HTML stack the parsers use. OkHttp's TLS/socket layer is
    // NEVER exercised on iOS — NativeTransportInterceptor short-circuits every call
    // onto URLSession — but the OkHttp request/response/interceptor types are still
    // used, so the dependency stays.
    implementation("com.squareup.okhttp3:okhttp:5.1.0")
    implementation("org.jsoup:jsoup:1.21.2")

    // Catalogue parsing and several generic data engines.
    implementation("org.json:json:20240303")

    substrateTool("com.gluonhq:substrate:0.0.69")

    // GraalVM @CEntryPoint / CCharPointer / @Substitute API. compileOnly: provided by the
    // native-image build classpath, never packaged. Pinned to 22.1.0 to match the Gluon
    // GraalVM 22.1.0.1 (Java 17) that Substrate 0.0.69 uses for the iOS cross-compile.
    compileOnly("org.graalvm.sdk:graal-sdk:22.1.0")
    compileOnly("org.graalvm.nativeimage:svm:22.1.0")

    testImplementation(kotlin("test"))
}

kotlin {
    // Compile to JVM 17 bytecode with the installed OpenJDK 17. The native-image step
    // uses the Gluon GraalVM (JDK 23) separately and happily consumes 17 bytecode, so we
    // don't force a JDK 23 toolchain just to compile.
    jvmToolchain(17)
    compilerOptions {
        // Kotlin inserts Intrinsics.checkNotNullParameter(param, name) for non-null params,
        // which passes GraalVM Word values (CCharPointer/IsolateThread) into an Object-typed
        // intrinsic — native-image rejects that ("Expected Object but got Word") in the
        // @CEntryPoint functions. Disable the assertions so Words never cross into Object slots.
        freeCompilerArgs.addAll(
            "-Xno-param-assertions",
            "-Xno-call-assertions",
            "-Xno-receiver-assertions",
            "-XXLanguage:+BreakContinueInInlineLambdas",
        )
    }
}

sourceSets {
    main {
        kotlin.srcDirs(
            dataDrivenRoot.dir("engine"),
            dataDrivenRoot.dir("src/main/kotlin"),
        )
        resources.srcDir(dataDrivenResources)
    }
}

tasks.named("processResources") {
    dependsOn(bundleDataDrivenCatalogue)
}

// A no-op main so the `application` plugin is happy; native-image builds a SHARED
// library from the @CEntryPoint methods, not this main.
application {
    mainClass.set("com.nyora.ios.engine.NyoraNativeEntry")
}

// Classpath file list consumed by the native-image step.
val engineRuntimeClasspath by tasks.registering {
    group = "nyora"
    description = "Writes the runtime classpath (for the native-image --class-path arg) to build/engine-classpath.txt"
    dependsOn(tasks.named("jar"))
    doLast {
        val cp = (configurations.runtimeClasspath.get().files + tasks.named<Jar>("jar").get().archiveFile.get().asFile)
            .joinToString(File.pathSeparator) { it.absolutePath }
        val out = layout.buildDirectory.file("engine-classpath.txt").get().asFile
        out.parentFile.mkdirs()
        out.writeText(cp)
        println("engine classpath -> ${out.absolutePath}")
    }
}

// ---------------------------------------------------------------------------
// iOS native-image cross-compile.
//
// This delegates to Gluon Substrate via the `nativeImageIos.sh` script (see
// NATIVE_IOS.md) rather than a Gradle plugin, because the gluonfx plugin targets
// full apps, whereas we want a static LIBRARY (--shared) with @CEntryPoint symbols
// that Xcode links. The script is the single source of truth for the exact
// native-image + Substrate invocation and its reachability flags.
//
// NOTE: unverifiable without the GraalVM-iOS toolchain installed; run on a macOS
// build host with Xcode. See NATIVE_IOS.md § "Building the static library".
// ---------------------------------------------------------------------------
tasks.register<Exec>("nativeImageIos") {
    group = "nyora"
    description = "Cross-compiles the engine to libnyoraengine.a for iOS (arm64) via GraalVM + Substrate."
    dependsOn(engineRuntimeClasspath)
    workingDir = projectDir
    commandLine("bash", "scripts/nativeImageIos.sh")
}
