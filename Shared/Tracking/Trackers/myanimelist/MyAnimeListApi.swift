//
//  MyAnimeListApi.swift
//  Aidoku
//
//  Created by Skitty on 6/17/22.
//

import Foundation
import CryptoKit

actor MyAnimeListApi {
    private let decoder = JSONDecoder()

    let baseApiUrl = NyoraTrackerContract.MAL.apiURL

    // Nyora MyAnimeList OAuth client — register your app (PKCE) at
    // myanimelist.net/apiconfig with redirect nyora://myanimelist-auth.
    nonisolated let oauth = OAuthClient(
        id: "myanimelist",
        clientId: "f3fec032a062ca0ba0c37330ca63730a",
        authorizeUrl: NyoraTrackerContract.MAL.oauthAuthorizeURL,
        tokenUrl: NyoraTrackerContract.MAL.oauthTokenURL,
        challengeMethod: .plain
    )

    private func requestData(url: URL) async throws -> Data {
        try await requestData(urlRequest: oauth.authorizedRequest(for: url))
    }

    func refreshAccessToken() async -> OAuthResponse? {
        guard let refreshToken = await oauth.tokens?.refreshToken else { return nil }

        guard let url = URL(string: oauth.tokenUrl) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = [
            "client_id": oauth.clientId,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ].percentEncoded()
        let response: OAuthResponse? = try? await URLSession.shared.object(from: request)
        await oauth.setTokens(response)
        return response
    }

    private func requestData(urlRequest: URLRequest) async throws -> Data {
        var (data, response) = try await URLSession.shared.data(for: urlRequest)
        let statusCode = (response as? HTTPURLResponse)?.statusCode

        if await oauth.tokens == nil {
            await oauth.loadTokens()
        }

        let tokenExpired = await oauth.tokens?.expired == true

        // check if token expired
        if statusCode == 400 || statusCode == 401 || statusCode == 403 || tokenExpired {
            // ensure we have a refresh token, otherwise we need to fully re-auth
            let reloginNeeded = await oauth.checkIfReloginNeeded(trackerName: "MyAnimeList")
            guard !reloginNeeded else {
                return data
            }

            // refresh access token
            if await refreshAccessToken() != nil {
                // try request again with refreshed token
                let newAuthorization = await oauth.authorizedRequest(for: URL(string: oauth.tokenUrl)!)
                    .value(forHTTPHeaderField: "Authorization")
                if let newAuthorization {
                    var newRequest = urlRequest
                    newRequest.setValue(newAuthorization, forHTTPHeaderField: "Authorization")
                    (data, _) = try await URLSession.shared.data(for: newRequest)
                }
            }
        }

        return data
    }

    private func request<T: Codable>(url: URL) async throws -> T {
        try decoder.decode(T.self, from: try await requestData(url: url))
    }
}

// MARK: - Data
// Every path, fields value and the update method come from the generated NyoraTrackerContract.
extension MyAnimeListApi {
    func search(query: String) async -> MyAnimeListSearchResponse? {
        guard var url = URL(string: baseApiUrl + NyoraTrackerContract.MAL.searchPath) else { return nil }
        url.queryParameters = [
            "q": NyoraTrackerContract.MAL.searchQuery(query),
            "nsfw": "true"
        ]
        return try? await self.request(url: url)
    }

    /// The manga with every field any caller reads, including the viewer's list status.
    func getManga(id: Int) async -> MyAnimeListManga? {
        guard var url = URL(string: baseApiUrl + NyoraTrackerContract.MAL.mangaPath(id)) else { return nil }
        url.queryParameters = ["fields": NyoraTrackerContract.MAL.mangaFields]
        return try? await self.request(url: url)
    }

    func getMangaDetails(id: Int) async -> MyAnimeListManga? {
        await getManga(id: id)
    }

    func getMangaWithStatus(id: Int) async -> MyAnimeListManga? {
        await getManga(id: id)
    }

    func getMangaStatus(id: Int) async -> MyAnimeListMangaStatus? {
        await getManga(id: id)?.myListStatus
    }

    func updateMangaStatus(id: Int, status: MyAnimeListMangaStatus) async {
        guard let url = URL(string: baseApiUrl + NyoraTrackerContract.MAL.listStatusPath(id)) else { return }
        var request = await oauth.authorizedRequest(for: url)
        request.httpMethod = NyoraTrackerContract.MAL.updateListStatusMethod
        request.httpBody = status.percentEncoded()
        request.setValue(NyoraTrackerContract.MAL.updateListStatusContentType, forHTTPHeaderField: "Content-Type")
        _ = try? await self.requestData(urlRequest: request)
    }
}
