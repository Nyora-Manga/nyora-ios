//
//  AniListQueries.swift
//  Aidoku
//
//  Created by Koding Dev on 20/7/2022.
//

import Foundation

struct GraphQLQuery: Codable, Sendable {
    var query: String
}

struct GraphQLVariableQuery<T: Codable>: Codable {
    var query: String
    var variables: T?
}

struct GraphQLResponse<T: Codable & Sendable>: Codable, Sendable {
    var data: T?
    var errors: [GraphQLError]?
}

struct GraphQLError: Codable, Sendable {
    var message: String?
    var status: Int
}

// Variables for NyoraTrackerContract.AniList documents. Optional fields that are nil are left out
// of the encoded JSON, so AniList treats the argument as absent.
struct AniListSearchVars: Codable, Sendable {
    var search: String
    var perPage: Int?
    var isAdult: Bool?
}

struct AniListUpdateMediaVars: Codable, Sendable {
    var id: Int
    var status: String?
    var progress: Int?
    var volumes: Int?
    var score: Int?
    var startedAt: AniListDate?
    var completedAt: AniListDate?

    enum CodingKeys: String, CodingKey {
        case id = "mediaId"
        case status
        case progress
        case volumes = "progressVolumes"
        case score = "scoreRaw"
        case startedAt
        case completedAt
    }
}

struct AniListSearchResponse: Codable, Sendable {
    var Page: ALPage?
}

struct AniListMediaStatusVars: Codable, Sendable {
    var id: Int
}

struct AniListMediaStatusResponse: Codable, Sendable {
    var Media: Media?
}

struct AniListUpdateResponse: Codable, Sendable {
    var SaveMediaListEntry: SaveMediaListEntry
}

struct AniListViewerResponse: Codable, Sendable {
    var Viewer: User?
}

struct SaveMediaListEntry: Codable, Sendable {
    var id: Int
}

struct ALPage: Codable, Sendable {
    var media: [Media]
}

struct Media: Codable, Sendable {
    var id: Int?
    var title: MediaTitle?
    var description: String?
    var status: String?
    var format: String?
    var coverImage: MediaImage?

    var mediaListEntry: MediaListEntry?
    var chapters: Int?
    var volumes: Int?
}

struct MediaTitle: Codable, Sendable {
    var userPreferred: String?
}

struct MediaImage: Codable, Sendable {
    var large: String?
    var medium: String?
}

struct MediaListEntry: Codable, Sendable {
    var status: String?
    var score: Float?
    var progress: Int?
    var progressVolumes: Int?
    var startedAt: AniListDate?
    var completedAt: AniListDate?
}

struct AniListDate: Codable, Sendable {
    var year: Int?
    var month: Int?
    var day: Int?
}

struct User: Codable, Sendable {
    var mediaListOptions: MediaListOptions?
}

struct MediaListOptions: Codable, Sendable {
    var scoreFormat: String?
}
