@file:JvmName("NyoraNativeEntry")

package com.nyora.ios.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import org.graalvm.nativeimage.CurrentIsolate
import org.graalvm.nativeimage.IsolateThread
import org.graalvm.nativeimage.UnmanagedMemory
import org.graalvm.nativeimage.c.function.CEntryPoint
import org.graalvm.nativeimage.c.function.CFunctionPointer
import org.graalvm.nativeimage.c.function.InvokeCFunctionPointer
import org.graalvm.nativeimage.c.type.CCharPointer
import org.graalvm.nativeimage.c.type.CTypeConversion
import org.graalvm.word.WordFactory
import java.util.Base64

/**
 * The C ABI the iOS app links against (see the generated `libnyoraengine.h`).
 *
 * These are TOP-LEVEL functions on purpose: GraalVM `@CEntryPoint` methods must be true
 * statics, and GraalVM "Word" types (CCharPointer / IsolateThread / CFunctionPointer)
 * cannot be wrapped by a Kotlin `object`+`@JvmStatic` bridge, captured in a lambda, or
 * stored in an Object field. So the registered HTTP callback is kept as its raw machine
 * address in a `Long` and reconstructed at call time.
 *
 * Lifecycle from Swift (NyoraLocalEngine.swift):
 *   1. `graal_create_isolate(...)`  → an IsolateThread* (native-image's generated fn).
 *   2. `nyora_register_http(thread, &swift_http_callback)` — install the URLSession transport.
 *   3. `nyora_request(thread, path, paramsJson)` → malloc'd JSON C string; copy it, then
 *      `nyora_free(thread, ptr)`.
 *
 * Threading: data engines do I/O through coroutines, so requests run on worker
 * threads (Java threads inside the image → attached to the isolate), where
 * `CurrentIsolate.getCurrentThread()` is valid and the callback can be invoked.
 *
 * Memory: boundary strings are malloc'd, UTF-8, NUL-terminated. The receiver frees:
 * Swift frees `nyora_request`'s result via `nyora_free`; Kotlin frees the callback's
 * result via `UnmanagedMemory.free` (native-image's UnmanagedMemory shares the system
 * allocator with Swift `strdup`).
 */

/** The URLSession transport callback registered by Swift. */
interface HttpCallback : CFunctionPointer {
    @InvokeCFunctionPointer
    fun invoke(thread: IsolateThread, requestJson: CCharPointer): CCharPointer
}

// Raw address of the registered callback (a Long, NOT a Word field — Words can't be
// stored on the heap under native-image). Reconstructed to a CFunctionPointer per call.
@Volatile
private var httpCallbackAddr: Long = 0L

// --- isolate lifecycle (also generate the standard graal_* fns) ---

@CEntryPoint(name = "nyora_create_isolate", builtin = CEntryPoint.Builtin.CREATE_ISOLATE)
external fun nyoraCreateIsolate(): IsolateThread

@CEntryPoint(name = "nyora_tear_down_isolate", builtin = CEntryPoint.Builtin.TEAR_DOWN_ISOLATE)
external fun nyoraTearDownIsolate(thread: IsolateThread): Int

// --- register the URLSession transport ---

@CEntryPoint(name = "nyora_register_http")
fun nyoraRegisterHttp(@Suppress("UNUSED_PARAMETER") thread: IsolateThread, callback: HttpCallback) {
    httpCallbackAddr = callback.rawValue()
    NativeHttpTransport.handler = NativeHttpTransport.Handler { req -> performViaCallback(req) }
}

/** Runs one request through the Swift callback. All Word values are local — none captured. */
private fun performViaCallback(req: NativeHttpRequest): NativeHttpResponse {
    val cb = WordFactory.pointer<HttpCallback>(httpCallbackAddr)
    val cReq = toCString(encodeRequest(req))
    val cResp = cb.invoke(CurrentIsolate.getCurrentThread(), cReq)
    UnmanagedMemory.free(cReq)
    val respJson = CTypeConversion.toJavaString(cResp)
    UnmanagedMemory.free(cResp)
    return decodeResponse(respJson)
}

// --- the one request entrypoint (mirrors the REST endpoints) ---

@CEntryPoint(name = "nyora_request")
fun nyoraRequest(
    @Suppress("UNUSED_PARAMETER") thread: IsolateThread,
    cPath: CCharPointer,
    cParamsJson: CCharPointer,
): CCharPointer {
    val path = CTypeConversion.toJavaString(cPath)
    val paramsJson = CTypeConversion.toJavaString(cParamsJson)
    val params: Map<String, String> = try {
        if (paramsJson.isBlank()) emptyMap()
        else EngineJson.json.decodeFromString(MapSerializer(String.serializer(), String.serializer()), paramsJson)
    } catch (_: Throwable) {
        emptyMap()
    }
    val out = try {
        NativeDataDrivenEngine.handle(path, params)
    } catch (t: Throwable) {
        EngineJson.encode(ErrorResponse.serializer(), ErrorResponse(t.message ?: t.toString()))
    }
    return toCString(out)
}

@CEntryPoint(name = "nyora_free")
fun nyoraFree(@Suppress("UNUSED_PARAMETER") thread: IsolateThread, ptr: CCharPointer) {
    if (ptr.isNonNull) UnmanagedMemory.free(ptr)
}

// --- HTTP bridge (Kotlin <-> Swift) wire format ---

@Serializable
private data class NativeReqDto(
    val method: String,
    val url: String,
    val headers: Map<String, String>,
    val bodyB64: String? = null,
)

@Serializable
private data class NativeRespDto(
    val status: Int,
    val headers: Map<String, String> = emptyMap(),
    val bodyB64: String = "",
    val contentType: String? = null,
    val finalUrl: String? = null,
)

private fun encodeRequest(req: NativeHttpRequest): String =
    EngineJson.encode(
        NativeReqDto.serializer(),
        NativeReqDto(
            method = req.method,
            url = req.url,
            headers = req.headers,
            bodyB64 = req.body?.let { Base64.getEncoder().encodeToString(it) },
        ),
    )

private fun decodeResponse(json: String): NativeHttpResponse {
    val dto = EngineJson.json.decodeFromString(NativeRespDto.serializer(), json)
    val body = if (dto.bodyB64.isEmpty()) ByteArray(0) else Base64.getDecoder().decode(dto.bodyB64)
    return NativeHttpResponse(
        status = dto.status,
        headers = dto.headers,
        body = body,
        contentType = dto.contentType,
        finalUrl = dto.finalUrl,
    )
}

// --- C string helper (malloc'd, UTF-8, NUL-terminated) ---

private fun toCString(s: String): CCharPointer {
    val bytes = s.toByteArray(Charsets.UTF_8)
    val ptr = UnmanagedMemory.malloc<CCharPointer>(WordFactory.unsigned(bytes.size + 1L))
    for (i in bytes.indices) ptr.write(i, bytes[i])
    ptr.write(bytes.size, 0.toByte())
    return ptr
}

/** A real top-level main so the `application` plugin links; unused by the shared library. */
fun main() {
    println("nyora-native-engine: shared-library entrypoints only; nothing to run as a main.")
}
