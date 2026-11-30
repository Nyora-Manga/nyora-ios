//
//  NyoraLocalEngineTests.swift
//  AidokuTests
//
//  The on-device engine (NyoraEngine.xcframework, Kotlin/Native) end to end from Swift: the
//  bundled catalogue loads, and a live source answers popular, search and details through the
//  app's own URLSession transport. The live checks try several sources and pass on the first
//  that answers, so one site being down does not fail the suite.
//

import Foundation
import Testing

@testable import Aidoku

#if canImport(NyoraEngine)
import NyoraEngine

@Suite(.serialized)
struct NyoraLocalEngineTests {
    private struct Catalog: Decodable {
        struct Entry: Decodable { let id: String; let name: String; let lang: String }
        let entries: [Entry]
    }

    private struct Audit: Decodable {
        let platform: String
        let bundledEngines: [String]
    }

    private struct Browse: Decodable {
        struct Manga: Decodable { let id: String; let title: String; let url: String? }
        let entries: [Manga]
    }

    private struct Details: Decodable {
        struct Chapter: Decodable { let id: String; let url: String? }
        let chapters: [Chapter]
    }

    private func call<T: Decodable>(_ path: String, _ items: [URLQueryItem] = []) async throws -> T {
        let data = try await NyoraLocalEngine.shared.request(path: path, items: items)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw EngineTestError(path: path, body: String(decoding: data.prefix(400), as: UTF8.self))
        }
    }

    private struct EngineTestError: Error, CustomStringConvertible {
        let path: String
        let body: String
        var description: String { "\(path): \(body)" }
    }

    @Test func catalogueListsBundledSources() async throws {
        let catalog: Catalog = try await call("sources/catalog")
        #expect(catalog.entries.count > 100)
        #expect(catalog.entries.allSatisfy { $0.id.hasPrefix("data:") && !$0.name.isEmpty })
        let audit: Audit = try await call("sources/audit")
        #expect(audit.platform == "ios")
        #expect(audit.bundledEngines.count > 40)
    }

    @Test func unknownSourceIsAnEngineError() async throws {
        let data = try await NyoraLocalEngine.shared.request(
            path: "sources/popular", items: [URLQueryItem(name: "id", value: "data:not-a-source")]
        )
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"error\""))
        #expect(text.contains("data:not-a-source"))
    }

    @Test func liveSourceBrowsesSearchesAndOpens() async throws {
        let candidates = ["data:mangafire_en", "data:mangaball_en", "data:atsumoe", "data:fmteam", "data:duoscanlators"]
        var failures: [String] = []
        for id in candidates {
            do {
                let popular: Browse = try await call("sources/popular", [.init(name: "id", value: id), .init(name: "page", value: "1")])
                guard let first = popular.entries.first, let url = first.url else {
                    failures.append("\(id): no popular entries")
                    continue
                }
                let word = first.title.split(separator: " ").first { $0.count >= 4 }.map(String.init) ?? first.title
                let search: Browse = try await call("sources/search", [.init(name: "id", value: id), .init(name: "q", value: word)])
                let details: Details = try await call("manga/details", [.init(name: "id", value: id), .init(name: "url", value: url)])
                print("[NyoraLocalEngineTests] \(id): \(popular.entries.count) popular, \(search.entries.count) for '\(word)', \(details.chapters.count) chapters")
                #expect(!popular.entries.isEmpty)
                return
            } catch {
                failures.append("\(id): \(error)")
            }
        }
        Issue.record("no live source answered: \(failures.joined(separator: "; "))")
    }
}
#endif
