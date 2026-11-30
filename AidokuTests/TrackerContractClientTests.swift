//
//  TrackerContractClientTests.swift
//  AidokuTests
//
//  The AniList and MyAnimeList clients against the generated tracker contract
//  (NyoraTrackerContract.swift, from nyora-engine/sync/nyora-tracker.schema.json): each
//  operation sends exactly the contract's document or endpoint and parses a recorded
//  response. A URLProtocol stub answers every request; nothing reaches the network.
//

import Foundation
import Testing

@testable import Aidoku

/// Answers AniList and MAL requests with queued bodies and records what was sent.
final class TrackerStubProtocol: URLProtocol, @unchecked Sendable {
    struct Recorded {
        let method: String
        let url: URL
        let body: Data
        let headers: [String: String]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queue: [Data] = []
    nonisolated(unsafe) private static var recorded: [Recorded] = []

    static func reset(_ bodies: [String]) {
        lock.withLock {
            queue = bodies.map { Data($0.utf8) }
            recorded = []
        }
    }

    static var calls: [Recorded] { lock.withLock { recorded } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return host.hasSuffix("anilist.co") || host.hasSuffix("myanimelist.net")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let call = Recorded(
            method: request.httpMethod ?? "GET",
            url: request.url!,
            body: body,
            headers: request.allHTTPHeaderFields ?? [:]
        )
        let next: Data = Self.lock.withLock {
            Self.recorded.append(call)
            return Self.queue.isEmpty ? Data("{}".utf8) : Self.queue.removeFirst()
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: next)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Tracker contract clients", .serialized)
struct TrackerContractClientTests {
    init() {
        URLProtocol.registerClass(TrackerStubProtocol.self)
    }

    private func json(_ data: Data) -> NSDictionary {
        (try? JSONSerialization.jsonObject(with: data) as? NSDictionary) ?? [:]
    }

    private func graphql(_ call: TrackerStubProtocol.Recorded) -> (query: String, variables: NSDictionary?) {
        let body = json(call.body)
        return (body["query"] as? String ?? "", body["variables"] as? NSDictionary)
    }

    private func form(_ call: TrackerStubProtocol.Recorded) -> [String: String] {
        String(decoding: call.body, as: UTF8.self).split(separator: "&").reduce(into: [:]) { out, pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            out[String(parts[0])] = parts.count > 1 ? String(parts[1]) : ""
        }
    }

    private func query(_ call: TrackerStubProtocol.Recorded) -> [String: String] {
        URLComponents(url: call.url, resolvingAgainstBaseURL: false)?.queryItems?
            .reduce(into: [:]) { $0[$1.name] = $1.value } ?? [:]
    }

    // MARK: AniList

    @Test("AniList viewer sends the contract document")
    func aniListViewer() async {
        TrackerStubProtocol.reset([#"{"data":{"Viewer":{"id":42,"name":"Fixture","avatar":{"medium":null},"mediaListOptions":{"scoreFormat":"POINT_100"}}}}"#])
        let user = await AniListApi().getUser()
        let call = TrackerStubProtocol.calls.first!
        #expect(TrackerStubProtocol.calls.count == 1)
        #expect(call.method == "POST")
        #expect(call.url.absoluteString == NyoraTrackerContract.AniList.graphqlURL)
        #expect(graphql(call).query == NyoraTrackerContract.AniList.viewer.document)
        #expect(user?.mediaListOptions?.scoreFormat == "POINT_100")
    }

    @Test("AniList search uses one document; isAdult is sent only without NSFW")
    func aniListSearch() async {
        let page = #"{"data":{"Page":{"media":[{"id":30013,"title":{"userPreferred":"One Piece","native":null},"description":"d","status":"RELEASING","format":"MANGA","coverImage":{"medium":"m.jpg"},"siteUrl":"https://anilist.co/manga/30013","mediaListEntry":{"id":5}}]}}}"#
        TrackerStubProtocol.reset([page, page])
        let api = AniListApi()
        let safe = await api.search(query: "One Piece", nsfw: false)
        let all = await api.search(query: "One Piece", nsfw: true)
        let calls = TrackerStubProtocol.calls
        #expect(calls.count == 2)
        for call in calls { #expect(graphql(call).query == NyoraTrackerContract.AniList.search.document) }
        #expect(graphql(calls[0]).variables == ["search": "One Piece", "perPage": 20, "isAdult": false] as NSDictionary)
        #expect(graphql(calls[1]).variables == ["search": "One Piece", "perPage": 20] as NSDictionary)
        #expect(safe?.media.first?.id == 30013)
        #expect(safe?.media.first?.title?.userPreferred == "One Piece")
        #expect(safe?.media.first?.coverImage?.medium == "m.jpg")
        #expect(safe?.media.first?.status == "RELEASING")
        #expect(safe?.media.first?.mediaListEntry != nil)
        #expect(all?.media.count == 1)
    }

    @Test("AniList media state reads the list entry")
    func aniListMedia() async {
        TrackerStubProtocol.reset([#"{"data":{"Media":{"id":30013,"title":{"userPreferred":"One Piece","native":null},"description":"d","status":"RELEASING","format":"MANGA","chapters":1100,"volumes":107,"coverImage":{"medium":"m.jpg","large":"l.jpg"},"siteUrl":"https://anilist.co/manga/30013","mediaListEntry":{"id":777,"mediaId":30013,"status":"REPEATING","score":85,"userScore":8.5,"progress":12,"progressVolumes":3,"notes":null,"startedAt":{"year":2026,"month":1,"day":2},"completedAt":{"year":null,"month":null,"day":null}}}}}"#])
        let media = await AniListApi().getMediaState(id: 30013)
        let call = TrackerStubProtocol.calls.first!
        #expect(graphql(call).query == NyoraTrackerContract.AniList.media.document)
        #expect(graphql(call).variables == ["id": 30013] as NSDictionary)
        #expect(media?.chapters == 1100)
        #expect(media?.volumes == 107)
        #expect(media?.mediaListEntry?.status == "REPEATING")
        #expect(media?.mediaListEntry?.score == 85)
        #expect(media?.mediaListEntry?.progress == 12)
        #expect(media?.mediaListEntry?.progressVolumes == 3)
        #expect(media?.mediaListEntry?.startedAt?.year == 2026)
    }

    @Test("AniList save sends only the set variables under the contract names")
    func aniListSave() async {
        TrackerStubProtocol.reset([#"{"data":{"SaveMediaListEntry":{"id":777,"mediaId":30013,"status":"CURRENT","score":80,"userScore":8,"progress":5,"progressVolumes":null,"notes":null,"startedAt":{"year":null,"month":null,"day":null},"completedAt":{"year":null,"month":null,"day":null}}}}"#])
        let response = await AniListApi().update(media: 30013, update: TrackUpdate(score: 80, status: .reading, lastReadChapter: 5))
        let call = TrackerStubProtocol.calls.first!
        #expect(graphql(call).query == NyoraTrackerContract.AniList.saveEntry.document)
        #expect(graphql(call).variables == ["mediaId": 30013, "status": "CURRENT", "progress": 5, "scoreRaw": 80] as NSDictionary)
        #expect(response?.data?.SaveMediaListEntry.id == 777)
    }

    @Test("AniList OAuth uses the contract URLs")
    func aniListOAuth() async {
        let url = await AniListApi().oauth.getAuthenticationUrl(responseType: "code", redirectUri: "nyora://anilist-auth")
        #expect(url?.absoluteString.hasPrefix(NyoraTrackerContract.AniList.oauthAuthorizeURL + "?") == true)
        #expect(await AniListApi().oauth.tokenUrl == NyoraTrackerContract.AniList.oauthTokenURL)
    }

    // MARK: MyAnimeList

    private func signedInMal() async -> MyAnimeListApi {
        let api = MyAnimeListApi()
        await api.oauth.setTokens(OAuthResponse(tokenType: "Bearer", refreshToken: "fixture-refresh", accessToken: "fixture-token", expiresIn: 3600))
        return api
    }

    private func signOutMal() {
        UserDefaults.standard.removeObject(forKey: "Tracker.myanimelist.oauth")
    }

    @Test("A configured AniList client secret is sent on the code exchange")
    func aniListCodeExchangeSendsConfiguredSecret() async {
        TrackerStubProtocol.reset([#"{"token_type":"Bearer","access_token":"a","refresh_token":"r","expires_in":1}"#])
        let client = OAuthClient(
            id: "anilist-fixture",
            clientId: "46413",
            clientSecret: "fixture-secret",
            authorizeUrl: NyoraTrackerContract.AniList.oauthAuthorizeURL,
            tokenUrl: NyoraTrackerContract.AniList.oauthTokenURL,
            challengeMethod: .none
        )
        _ = await client.getAccessToken(authCode: "code", redirectUri: "nyora://anilist-auth")
        let call = TrackerStubProtocol.calls.last
        #expect(call?.url.absoluteString == NyoraTrackerContract.AniList.oauthTokenURL)
        let body = call.map(form) ?? [:]
        #expect(body["client_secret"] == "fixture-secret")
        #expect(body["grant_type"] == "authorization_code")
    }

    @Test("Without a configured secret AniList sign-in is unavailable and makes no request")
    func aniListUnconfiguredIsUnavailable() async {
        let tracker = AniListTracker()
        #expect(tracker.isAvailable == (AniListApi.configuredClientSecret != nil))
        guard !tracker.isAvailable else { return } // a build given the secret covers the other path
        TrackerStubProtocol.reset([])
        #expect(await tracker.getAuthenticationUrl() == nil)
        await tracker.handleAuthenticationCallback(url: URL(string: "nyora://anilist-auth?code=fixture")!)
        #expect(TrackerStubProtocol.calls.isEmpty)
        #expect(await tracker.api.oauth.clientSecret == nil)
    }

    @Test("MAL search caps the query at the contract limit")
    func malSearch() async {
        defer { signOutMal() }
        TrackerStubProtocol.reset([#"{"data":[{"node":{"id":13,"title":"One Piece","main_picture":{"medium":"m.jpg","large":"l.jpg"}}}],"paging":{}}"#])
        let long = String(repeating: "x", count: 80)
        let result = await signedInMal().search(query: long)
        let call = TrackerStubProtocol.calls.first!
        #expect(call.method == "GET")
        #expect(call.url.path == "/v2" + NyoraTrackerContract.MAL.searchPath)
        #expect(query(call) == ["q": String(repeating: "x", count: NyoraTrackerContract.MAL.searchQueryMaxLength), "nsfw": "true"])
        #expect(call.headers["Authorization"] == "Bearer fixture-token")
        #expect(result?.data.first?.node.id == 13)
    }

    @Test("MAL manga detail asks the contract fields and reads re-reading back")
    func malManga() async throws {
        defer { signOutMal() }
        TrackerStubProtocol.reset([#"{"id":13,"title":"One Piece","main_picture":{"medium":"m.jpg","large":"l.jpg"},"synopsis":"s","status":"currently_publishing","media_type":"manga","start_date":"1997-07-22","num_volumes":0,"num_chapters":0,"my_list_status":{"status":"reading","is_rereading":true,"num_volumes_read":0,"num_chapters_read":40,"score":8,"updated_at":"2026-01-01T00:00:00+00:00","comments":""}}"#])
        let tracker = MyAnimeListTracker()
        await tracker.api.oauth.setTokens(OAuthResponse(tokenType: "Bearer", refreshToken: "fixture-refresh", accessToken: "fixture-token", expiresIn: 3600))
        let state = try await tracker.getState(trackId: "13")
        let call = TrackerStubProtocol.calls.first!
        #expect(call.url.path == "/v2" + NyoraTrackerContract.MAL.mangaPath(13))
        #expect(query(call) == ["fields": NyoraTrackerContract.MAL.mangaFields])
        #expect(state.status == .rereading)
        #expect(state.lastReadChapter == 40)
        #expect(state.score == 8)
    }

    @Test("MAL update uses the contract method and sends re-reading as reading plus is_rereading")
    func malUpdate() async throws {
        defer { signOutMal() }
        TrackerStubProtocol.reset([#"{"status":"reading","is_rereading":true,"num_volumes_read":0,"num_chapters_read":41,"score":9,"updated_at":"2026-01-01T00:00:00+00:00","comments":""}"#])
        let tracker = MyAnimeListTracker()
        await tracker.api.oauth.setTokens(OAuthResponse(tokenType: "Bearer", refreshToken: "fixture-refresh", accessToken: "fixture-token", expiresIn: 3600))
        try await tracker.update(trackId: "13", update: TrackUpdate(score: 9, status: .rereading, lastReadChapter: 41))
        let call = TrackerStubProtocol.calls.first!
        #expect(call.method == NyoraTrackerContract.MAL.updateListStatusMethod)
        #expect(call.method == "PATCH")
        #expect(call.url.absoluteString == NyoraTrackerContract.MAL.apiURL + NyoraTrackerContract.MAL.listStatusPath(13))
        #expect(call.headers["Content-Type"] == NyoraTrackerContract.MAL.updateListStatusContentType)
        #expect(form(call) == ["status": "reading", "is_rereading": "true", "num_chapters_read": "41", "score": "9"])
        #expect(form(call).keys.allSatisfy { NyoraTrackerContract.MAL.updateListStatusForm.contains($0) })
    }

    @Test("MAL OAuth uses the contract URLs")
    func malOAuth() async {
        #expect(await MyAnimeListApi().oauth.authorizeUrl == NyoraTrackerContract.MAL.oauthAuthorizeURL)
        #expect(await MyAnimeListApi().oauth.tokenUrl == NyoraTrackerContract.MAL.oauthTokenURL)
    }
}
