//
//  NyoraLocalEngine.swift
//  Aidoku
//
//  On-device data-driven engine bridge. Wraps NyoraEngine.xcframework, the Kotlin/Native build
//  of Nyora's fixed generic engines, selected by validated source definitions.
//
//  The engine speaks the SAME JSON protocol as the cloud helper's REST endpoints, so
//  NyoraHelper only swaps its transport (see NyoraHelper.get) — decoders/mappers in
//  NyoraSource.swift are untouched.
//
//  When the framework is absent this whole type is compiled out via `canImport`, so the app
//  still builds against the cloud helper.
//

import Foundation
import AidokuRunner   // SourceError

#if canImport(NyoraEngine)
import NyoraEngine

/// Façade over the native engine. The Kotlin/Native runtime is thread-safe, so requests run
/// concurrently on a background queue and multiple sources parse in parallel.
final class NyoraLocalEngine: @unchecked Sendable {
    static let shared = NyoraLocalEngine()

    /// Master switch. ON by default whenever the native engine is linked (fully local); a user
    /// can still turn it off in Settings to fall back to the cloud helper.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "Nyora.localEngine.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "Nyora.localEngine.enabled") }
    }

    private let bootQueue = DispatchQueue(label: "xyz.nyora.engine.boot")
    private let workQueue = DispatchQueue(label: "xyz.nyora.engine.work", attributes: .concurrent)
    private var didBoot = false

    private init() {}

    // MARK: Boot

    /// Registers the URLSession transport once. Idempotent.
    private func ensureBooted() {
        bootQueue.sync {
            guard !didBoot else { return }
            NyoraNativeEngine.shared.setHttpTransport(transport: NyoraURLSessionTransport())
            didBoot = true
            NSLog("[NyoraLocalEngine] on-device Kotlin/Native engine ready")
        }
    }

    // MARK: Request

    /// Runs a helper-style request in-process and returns the raw JSON, identical in shape
    /// to the cloud helper's response for `path`.
    func request(path: String, items: [URLQueryItem]) async throws -> Data {
        ensureBooted()

        var params: [String: String] = [:]
        for item in items where item.value != nil { params[item.name] = item.value }
        let paramsJson = String(
            data: (try? JSONSerialization.data(withJSONObject: params)) ?? Data("{}".utf8),
            encoding: .utf8
        ) ?? "{}"

        return await withCheckedContinuation { continuation in
            workQueue.async {
                let result = NyoraNativeEngine.shared.request(path: path, paramsJson: paramsJson)
                continuation.resume(returning: Data(result.utf8))
            }
        }
    }
}

/// The engine's HTTP transport: every outbound request arrives here as JSON on an engine worker
/// thread and is performed synchronously over URLSession, Cloudflare solver included.
private final class NyoraURLSessionTransport: NSObject, NyoraHttpTransport {
    func perform(requestJson: String) -> String {
        guard let req = try? JSONDecoder().decode(EngineHTTPRequest.self, from: Data(requestJson.utf8)),
              let url = URL(string: req.url) else {
            return #"{"status":0,"headers":{},"bodyB64":"","finalUrl":null}"#
        }
        return performEngineRequest(req, url: url)
    }
}

// MARK: - URLSession transport (called from the engine's worker threads)

/// Shared session for engine-originated fetches. URLSession owns cookies (HTTPCookieStorage)
/// since the engine keeps no cookie jar of its own.
private let nyoraEngineSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    config.httpCookieStorage = .shared
    config.httpShouldSetCookies = true
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
}()

private struct EngineHTTPRequest: Decodable {
    let method: String
    let url: String
    let headers: [String: String]
    let bodyB64: String?
}

private struct EngineHTTPResponse: Encodable {
    let status: Int
    let headers: [String: String]
    let bodyB64: String
    let contentType: String?
    let finalUrl: String?
}

private struct RawResponse {
    var status = 0
    var headers: [String: String] = [:]
    var body = Data()
    var finalUrl: String?
}

private func performEngineRequest(_ req: EngineHTTPRequest, url: URL) -> String {
    var result = doRequest(req, url: url)

    // On a Cloudflare challenge, clear it on-device (hidden WKWebView, engine UA) and retry once.
    #if canImport(UIKit)
    if isCloudflareChallenge(result), solveCloudflareBlocking(urlString: req.url) {
        result = doRequest(req, url: url)
    }
    #endif

    let resp = EngineHTTPResponse(
        status: result.status,
        headers: result.headers,
        bodyB64: result.body.base64EncodedString(),
        contentType: result.headers["Content-Type"] ?? result.headers["content-type"],
        finalUrl: result.finalUrl
    )
    if let data = try? JSONEncoder().encode(resp), let s = String(data: data, encoding: .utf8) {
        return s
    }
    return #"{"status":0,"headers":{},"bodyB64":""}"#
}

private func doRequest(_ req: EngineHTTPRequest, url: URL) -> RawResponse {
    var request = URLRequest(url: url)
    request.httpMethod = req.method
    for (k, v) in req.headers { request.setValue(v, forHTTPHeaderField: k) }
    if let b64 = req.bodyB64, let body = Data(base64Encoded: b64) { request.httpBody = body }

    // If this host has a Cloudflare clearance, send the SAME (Safari) User-Agent the WebView earned
    // it with — cf_clearance is bound to that UA, so replaying with the engine's default Chrome UA
    // gets the cookie rejected and CF re-challenges. Only cleared hosts are overridden, so open CDNs
    // (e.g. MangaDex) keep their default UA.
    #if canImport(UIKit)
    if let host = url.host, NyoraCloudflareSolver.hasClearance(for: host) {
        request.setValue(NyoraCloudflareSolver.userAgent, forHTTPHeaderField: "User-Agent")
    }
    #endif

    let semaphore = DispatchSemaphore(value: 0)
    var out = RawResponse()
    let task = nyoraEngineSession.dataTask(with: request) { data, response, _ in
        if let http = response as? HTTPURLResponse {
            out.status = http.statusCode
            out.finalUrl = http.url?.absoluteString
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String, let vs = v as? String { out.headers[ks] = vs }
            }
        }
        if let data { out.body = data }
        semaphore.signal()
    }
    task.resume()
    semaphore.wait()
    return out
}

/// Recognise a Cloudflare interstitial (so we only spin up the WebView solver when warranted).
private func isCloudflareChallenge(_ r: RawResponse) -> Bool {
    guard r.status == 403 || r.status == 503 else { return false }
    let h = r.headers.reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
    if (h["cf-mitigated"] ?? "").lowercased() == "challenge" { return true }
    guard (h["server"] ?? "").lowercased().contains("cloudflare") else { return false }
    let text = String(data: r.body.prefix(6000), encoding: .utf8)?.lowercased() ?? ""
    return text.contains("just a moment")
        || text.contains("challenge-platform")
        || text.contains("cf-chl")
        || text.contains("_cf_chl")
        || text.contains("cf_chl_opt")
        || text.contains("enable javascript and cookies to continue")
}

#if canImport(UIKit)
/// Run the MainActor WebView solver from the engine's background transport thread, blocking it
/// until the challenge clears (or a timeout). Safe: this is a background thread, never the main one.
/// The timeout must exceed the solver's interactive window (180s) since an interactive Cloudflare
/// challenge waits on the USER to complete + close it.
private func solveCloudflareBlocking(urlString: String) -> Bool {
    let semaphore = DispatchSemaphore(value: 0)
    let box = NSMutableArray() // carries the Bool result across the boundary
    Task { @MainActor in
        let ok = await NyoraCloudflareSolver.shared.solve(urlString: urlString)
        box.add(ok)
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 200)
    return (box.firstObject as? Bool) ?? false
}
#endif

#endif // canImport(NyoraEngine)
