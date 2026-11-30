//
//  TrackerBuildSecretsTests.swift
//  AidokuTests
//
//  Tracker OAuth client secrets come from build configuration (an xcconfig build
//  setting expanded into an Info.plist key), never from source.
//

import Foundation
import Testing

@testable import Aidoku

@Suite("Tracker build secrets")
struct TrackerBuildSecretsTests {
    private let key = AniListApi.clientSecretInfoKey

    @Test("A configured value is read and trimmed")
    func readsConfiguredValue() {
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: "fixture-secret"]) == "fixture-secret")
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: "  fixture-secret\n"]) == "fixture-secret")
    }

    @Test("Missing, empty or unexpanded values read as not configured")
    func missingValuesAreNil() {
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: nil) == nil)
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [:]) == nil)
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: ""]) == nil)
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: "   "]) == nil)
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: "$(NYORA_ANILIST_CLIENT_SECRET)"]) == nil)
        #expect(TrackerBuildSecrets.value(forInfoKey: key, in: [key: 42]) == nil)
    }

    @Test("The app's Info.plist carries the AniList key, and AniList reads it")
    func appInfoPlistCarriesTheKey() {
        #expect(key == "NyoraAniListClientSecret")
        #expect(Bundle.main.object(forInfoDictionaryKey: key) is String)
        #expect(AniListApi.configuredClientSecret == TrackerBuildSecrets.value(forInfoKey: key))
    }

    @Test("A build given the secret makes AniList sign-in available")
    func configuredBuildIsAvailable() {
        // Set (with a fixture value) by test runs that build with Shared/Secrets.xcconfig.
        guard let expected = ProcessInfo.processInfo.environment["NYORA_EXPECT_ANILIST_SECRET"] else { return }
        #expect(AniListApi.configuredClientSecret == expected)
        #expect(AniListTracker().isAvailable)
    }

    @Test("Other trackers stay available without any secret")
    func otherTrackersAvailable() {
        #expect(MyAnimeListTracker().isAvailable)
        #expect(MangaBakaTracker().isAvailable)
        #expect(KitsuTracker().isAvailable)
    }
}
