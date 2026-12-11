import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import SwapKit

final class OpenCodeProxySettingsTests: XCTestCase {
    // MARK: - Settings decode & round-trip

    func testSettingsTolerantDecodeDefaultsOpenCodeProxyFieldsForLegacyJSON() throws {
        let legacyJSON = #"{"rotationStrategy":"priority","proxyPort":58432}"#
        let decoded = try JSONDecoder().decode(Settings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.openCodeProxyModelsEnabled)
        XCTAssertFalse(decoded.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(decoded.openCodeProxyExcludedModels, [])
    }

    func testSettingsRoundTripAndNormalizationOfOpenCodeProxyFields() throws {
        var settings = Settings.default
        settings.openCodeProxyModelsEnabled = false
        settings.openCodeProxyFreeModelsOnly = true
        settings.openCodeProxyExcludedModels = [
            "  text-embedding-3-small  ",
            "",
            "   ",
            "TEXT-EMBEDDING-3-SMALL",
            "Claude-Opus-5",
            "claude-opus-5",
            "big-pickle",
        ]

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(Settings.self, from: encoded)
        XCTAssertFalse(decoded.openCodeProxyModelsEnabled)
        XCTAssertTrue(decoded.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(
            decoded.openCodeProxyExcludedModels,
            ["text-embedding-3-small", "Claude-Opus-5", "big-pickle"]
        )
    }

    func testSettingsInitNormalizesExcludedModels() {
        let settings = Settings(
            rotationStrategy: .priority,
            primaryThresholdPercent: 95,
            secondaryThresholdPercent: 98,
            usagePollSeconds: 60,
            defaultCooldownSeconds: 18000,
            roundRobinTurnGapSeconds: 6,
            notifyOnRotate: true,
            notifyOnExhausted: true,
            notifyOnWindowReset: true,
            launchAtLogin: false,
            routeCodexAutomatically: false,
            automaticallyWarmAccounts: false,
            warmupExcludedAccounts: [],
            automationEnabled: false,
            automationAccounts: [],
            automationMaxConcurrent: 1,
            automationConsumeBankedWindow: false,
            automationDefaultModel: "gpt-5.6-sol",
            notifyOnTaskEvents: true,
            proxyPort: Settings.defaultProxyPort,
            openCodeProxyModelsEnabled: false,
            openCodeProxyFreeModelsOnly: true,
            openCodeProxyExcludedModels: ["  Alpha-Model ", "alpha-model", "", "Beta-Model"]
        )
        XCTAssertFalse(settings.openCodeProxyModelsEnabled)
        XCTAssertTrue(settings.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(settings.openCodeProxyExcludedModels, ["Alpha-Model", "Beta-Model"])
    }

    // MARK: - Model classification & filtering

    func testIsNonChatModelIDDetectsExpectedCategories() {
        let nonChat = [
            "text-embedding-3-small",
            "BGE-large-en-v1.5",
            "voyage-3-large",
            "gpt-image-1",
            "gemini-2.5-flash-image",
            "sora-video-preview",
            "gpt-4o-transcribe",
            "nano-banana-pro",
            "gemini-2.5-live-preview",
            "qwen-omni-turbo",
            "gpt-4o-audio-preview",
        ]
        for id in nonChat {
            XCTAssertTrue(DispatcherUpstream.isNonChatModelID(id), "expected non-chat: \(id)")
        }

        let chat = [
            "big-pickle",
            "deepseek-v4.1-flash-free",
            "muse-spark-1.3-free",
            "gpt-6.2-sol",
            "claude-opus-5",
            "qwen3-coder-plus",
        ]
        for id in chat {
            XCTAssertFalse(DispatcherUpstream.isNonChatModelID(id), "expected chat: \(id)")
        }
    }

    func testIsFreeChatModelID() {
        XCTAssertTrue(DispatcherUpstream.isFreeChatModelID("deepseek-v4.1-flash-free"))
        XCTAssertTrue(DispatcherUpstream.isFreeChatModelID("MUSE-SPARK-FREE"))
        XCTAssertTrue(DispatcherUpstream.isFreeChatModelID("big-pickle"))
        XCTAssertTrue(DispatcherUpstream.isFreeChatModelID("BIG-PICKLE"))

        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID("claude-opus-5"))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID("gpt-6.2-sol"))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID("nano-banana-free"))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID("text-embedding-free"))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID("gpt-image-free"))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModelID(""))
    }

    func testFilterDispatcherModelsRespectsEnabledFreeOnlyAndExclusions() {
        let base = DispatcherUpstream.chatCompletionsBaseURL(from: DispatcherUpstream.defaultBaseURL)
        let roster = [
            BridgedModel(modelID: "big-pickle", baseURL: base),
            BridgedModel(modelID: "deepseek-v4.1-flash-free", baseURL: base),
            BridgedModel(modelID: "claude-opus-5", baseURL: base),
            BridgedModel(modelID: "text-embedding-3-small", baseURL: base),
            BridgedModel(modelID: "nano-banana-free", baseURL: base),
        ]

        var disabledSettings = Settings.default
        disabledSettings.openCodeProxyModelsEnabled = false
        XCTAssertEqual(DispatcherUpstream.filterDispatcherModels(roster, settings: disabledSettings), [])

        var freeOnlySettings = Settings.default
        freeOnlySettings.openCodeProxyModelsEnabled = true
        freeOnlySettings.openCodeProxyFreeModelsOnly = true
        XCTAssertEqual(
            DispatcherUpstream.filterDispatcherModels(roster, settings: freeOnlySettings).map(\.modelID),
            ["big-pickle", "deepseek-v4.1-flash-free"]
        )

        var excludedSettings = Settings.default
        excludedSettings.openCodeProxyModelsEnabled = true
        excludedSettings.openCodeProxyFreeModelsOnly = false
        excludedSettings.openCodeProxyExcludedModels = ["TEXT-EMBEDDING-3-SMALL", "claude-opus-5"]
        XCTAssertEqual(
            DispatcherUpstream.filterDispatcherModels(roster, settings: excludedSettings).map(\.modelID),
            ["big-pickle", "deepseek-v4.1-flash-free", "nano-banana-free"]
        )

        var combinedSettings = freeOnlySettings
        combinedSettings.openCodeProxyExcludedModels = ["BIG-PICKLE"]
        XCTAssertEqual(
            DispatcherUpstream.filterDispatcherModels(roster, settings: combinedSettings).map(\.modelID),
            ["deepseek-v4.1-flash-free"]
        )
    }

    // MARK: - Cloned catalog entry stripping & merging

    func testMergingDispatcherSlugsTagsClonesWithMarkerAndDescription() throws {
        let genuine = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Flagship coding model","visibility":"list","list":null}]}"#
        let base = DispatcherUpstream.chatCompletionsBaseURL(from: DispatcherUpstream.defaultBaseURL)
        let merged = try XCTUnwrap(
            DispatcherUpstream.mergingDispatcherSlugs(
                upstreamCatalogBody: Data(genuine.utf8),
                dispatcherModels: [
                    BridgedModel(modelID: "big-pickle", displayName: "Big Pickle", baseURL: base),
                ]
            )
        )
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        let clone = try XCTUnwrap(models.first { ($0["slug"] as? String) == "big-pickle" })
        XCTAssertEqual(clone["display_name"] as? String, "Big Pickle")
        XCTAssertEqual(clone["description"] as? String, DispatcherUpstream.dispatcherCloneDescription)
        XCTAssertEqual(clone[DispatcherUpstream.dispatcherCloneMarkerKey] as? Bool, true)
        XCTAssertEqual(clone["visibility"] as? String, "list")
        XCTAssertEqual(clone["list"] as? Bool, true)
    }

    func testMergingDispatcherSlugsDeduplicatesRepeatedModelIDs() throws {
        let genuine = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Flagship","visibility":"list","list":null}]}"#
        let base = DispatcherUpstream.chatCompletionsBaseURL(from: DispatcherUpstream.defaultBaseURL)
        let merged = try XCTUnwrap(
            DispatcherUpstream.mergingDispatcherSlugs(
                upstreamCatalogBody: Data(genuine.utf8),
                dispatcherModels: [
                    BridgedModel(modelID: "big-pickle", displayName: "Big Pickle", baseURL: base),
                    BridgedModel(modelID: "big-pickle", displayName: "Big Pickle Dup", baseURL: base),
                    BridgedModel(modelID: "gpt-6.2-sol", displayName: "Duplicate Codex", baseURL: base),
                ]
            )
        )
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol", "big-pickle"])
    }

    func testStrippingClonedDispatcherEntriesRemovesLegacyAndMarkerClonesWhilePreservingGenuineModels() throws {
        let catalog: [String: Any] = [
            "models": [
                [
                    "slug": "gpt-6.2-sol",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Latest frontier coding model.",
                    "visibility": "list",
                    "list": NSNull(),
                ],
                [
                    "slug": "gpt-5.6-sol",
                    "display_name": "GPT-5.6-Sol",
                    "description": "Previous frontier model.",
                    "visibility": "list",
                    "list": true,
                ],
                // Legacy clones baked with GPT-6.2-Sol's display_name & description
                [
                    "slug": "big-pickle",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Latest frontier coding model.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "text-embedding-3-small",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Latest frontier coding model.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "claude-opus-5",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Latest frontier coding model.",
                    "visibility": "list",
                    "list": true,
                ],
                // Marker-tagged clone
                [
                    "slug": "deepseek-v4.1-flash-free",
                    "display_name": "deepseek-v4.1-flash-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                    "visibility": "list",
                    "list": true,
                ],
                // Description-only clone without boolean key
                [
                    "slug": "muse-spark-free",
                    "display_name": "muse-spark-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    "visibility": "list",
                    "list": true,
                ],
            ],
        ]
        let input = try JSONSerialization.data(withJSONObject: catalog)
        let stripped = try XCTUnwrap(
            DispatcherUpstream.strippingClonedDispatcherEntries(
                from: input,
                knownDispatcherSlugs: ["big-pickle", "text-embedding-3-small", "claude-opus-5"]
            )
        )
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol", "gpt-5.6-sol"])
    }

    func testStrippingPreservesGenuineCanonicalPrefixedAndNonPrefixedAliasesAndStripsProvenanceClones() throws {
        // 1. Four-row genuine control: canonical `family`, prefixed aliases (`family-latest`,
        //    `family-stable`), AND non-prefixed alias (`latest-family`) all sharing identical
        //    display_name, description, comp_hash, base_instructions, and list — ALL FOUR genuine
        //    rows MUST survive while ONLY the explicit marker clone is stripped.
        let fourRowGenuinePlusMarkedClone: [String: Any] = [
            "client_version": "0.101.0",
            "models": [
                [
                    "slug": "family",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "base_instructions": "Be concise.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "family-latest",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "base_instructions": "Be concise.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "family-stable",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "base_instructions": "Be concise.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "latest-family",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "base_instructions": "Be concise.",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "marked-proxy-model",
                    "display_name": "marked-proxy-model",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                    "visibility": "list",
                    "list": true,
                ],
            ],
        ]
        let fourRowInput = try JSONSerialization.data(withJSONObject: fourRowGenuinePlusMarkedClone)
        let fourRowResult = try XCTUnwrap(DispatcherUpstream.strippingClonedDispatcherEntries(from: fourRowInput))
        let fourRowRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: fourRowResult) as? [String: Any])
        let fourRowModels = try XCTUnwrap(fourRowRoot["models"] as? [[String: Any]])
        XCTAssertEqual(
            fourRowModels.compactMap { $0["slug"] as? String },
            ["family", "family-latest", "family-stable", "latest-family"],
            "Canonical row plus both prefixed and non-prefixed genuine aliases must all be preserved"
        )

        // 1b. Differing-`list` genuine pair: hidden/unlisted canonical `family` alongside a
        //     genuine listed `latest-family` (`list: true`) sharing identical other fields and
        //     empty knownDispatcherSlugs — BOTH MUST be preserved (`list: true` is not provenance).
        let differingListPair: [String: Any] = [
            "models": [
                [
                    "slug": "family",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "visibility": "hide",
                    "list": NSNull(),
                ],
                [
                    "slug": "latest-family",
                    "display_name": "Family",
                    "description": "Shared family description.",
                    "comp_hash": "abc123",
                    "visibility": "list",
                    "list": true,
                ],
            ],
        ]
        let diffListInput = try JSONSerialization.data(withJSONObject: differingListPair)
        let diffListResult = try XCTUnwrap(DispatcherUpstream.strippingClonedDispatcherEntries(from: diffListInput))
        let diffListRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: diffListResult) as? [String: Any])
        let diffListModels = try XCTUnwrap(diffListRoot["models"] as? [[String: Any]])
        XCTAssertEqual(
            diffListModels.compactMap { $0["slug"] as? String },
            ["family", "latest-family"],
            "Differing list flag without clone provenance must never erase genuine aliases"
        )

        // 2. Unmarked clone-only entry without provenance stays untouched (fail-safe against
        //    deleting genuine aliases), while passing trusted knownDispatcherSlugs strips it cleanly.
        let singleLegacyOnly: [String: Any] = [
            "client_version": "0.101.0",
            "models": [
                [
                    "slug": "big-pickle",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Latest frontier coding model.",
                    "comp_hash": "hash-sol",
                    "visibility": "list",
                    "list": true,
                ],
            ],
        ]
        let singleInput = try JSONSerialization.data(withJSONObject: singleLegacyOnly)
        let withoutProvenance = try XCTUnwrap(DispatcherUpstream.strippingClonedDispatcherEntries(from: singleInput))
        let untouchedRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: withoutProvenance) as? [String: Any])
        let untouchedModels = try XCTUnwrap(untouchedRoot["models"] as? [[String: Any]])
        XCTAssertEqual(untouchedModels.compactMap { $0["slug"] as? String }, ["big-pickle"])

        let strippedWithProvenance = try XCTUnwrap(
            DispatcherUpstream.strippingClonedDispatcherEntries(
                from: singleInput,
                knownDispatcherSlugs: ["big-pickle"]
            )
        )
        let strippedRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: strippedWithProvenance) as? [String: Any])
        let strippedModels = try XCTUnwrap(strippedRoot["models"] as? [[String: Any]])
        XCTAssertTrue(strippedModels.isEmpty)
        XCTAssertEqual(strippedRoot["client_version"] as? String, "0.101.0")
    }

    func testStrippingClonedDispatcherEntriesEdgeCases() throws {
        // Malformed / empty returns nil
        XCTAssertNil(DispatcherUpstream.strippingClonedDispatcherEntries(from: Data("not-json".utf8)))
        XCTAssertNil(DispatcherUpstream.strippingClonedDispatcherEntries(from: Data(#"{"models":[]}"#.utf8)))

        // Pure catalog returns exact original Data
        let pure = Data(#"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Genuine"}]}"#.utf8)
        XCTAssertEqual(DispatcherUpstream.strippingClonedDispatcherEntries(from: pure), pure)

        // Known dispatcher slug with duplicated display_name (even without description) is stripped,
        // while the canonical matching-slug entry is never stripped.
        let knownCatalog: [String: Any] = [
            "models": [
                ["slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol"],
                ["slug": "custom-dispatcher-slug", "display_name": "GPT-6.2-Sol"],
            ],
        ]
        let knownInput = try JSONSerialization.data(withJSONObject: knownCatalog)
        let strippedKnown = try XCTUnwrap(
            DispatcherUpstream.strippingClonedDispatcherEntries(
                from: knownInput,
                knownDispatcherSlugs: ["custom-dispatcher-slug", "gpt-6.2-sol"]
            )
        )
        let knownModels = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: strippedKnown) as? [String: Any])?["models"] as? [[String: Any]]
        )
        XCTAssertEqual(knownModels.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])

        // All-clone catalog must return a sanitized empty models array (preserving top-level fields),
        // never leaking the original dirty clones.
        let allClones = try JSONSerialization.data(withJSONObject: [
            "etag": "v1",
            "models": [
                [
                    "slug": "only-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ])
        let strippedAllClones = try XCTUnwrap(DispatcherUpstream.strippingClonedDispatcherEntries(from: allClones))
        XCTAssertNotEqual(strippedAllClones, allClones)
        let allClonesRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: strippedAllClones) as? [String: Any])
        XCTAssertEqual(allClonesRoot["etag"] as? String, "v1")
        let allClonesModels = try XCTUnwrap(allClonesRoot["models"] as? [[String: Any]])
        XCTAssertTrue(allClonesModels.isEmpty)
    }

    // MARK: - DispatcherCatalogCache gating, snapshot, and invalidation

    func testCatalogCacheReturnsZeroDispatcherModelsWhenDisabledAndSkipsUpstream() async throws {
        let upstream = LocalTestHTTPServer(
            responseBody: #"{"object":"list","data":[{"id":"big-pickle"},{"id":"claude-opus-5"},{"id":"gpt-6.2-sol"}]}"#
        )
        let upstreamURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let slugCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        let cache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: upstreamURL.absoluteString),
            codexSlugs: slugCache
        )

        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "manual-model", baseURL: "https://opencode.ai/zen/v1"),
        ]
        settings.openCodeProxyModelsEnabled = false

        let merged = await cache.mergedBridgedModels(settings: settings, httpClient: HTTPClient.shared)
        XCTAssertEqual(merged.map(\.modelID), ["manual-model"])

        let routable = await cache.routableDispatcherModels(settings: settings, httpClient: HTTPClient.shared)
        XCTAssertEqual(routable, [])
        XCTAssertEqual(upstream.requestCount(), 0, "disabled OpenCode Proxy must not fetch dispatcher roster")

        // Enabling with free-only filters to big-pickle (and excludes codex slug gpt-6.2-sol)
        settings.openCodeProxyModelsEnabled = true
        settings.openCodeProxyFreeModelsOnly = true
        let freeMerged = await cache.mergedBridgedModels(settings: settings, httpClient: HTTPClient.shared)
        XCTAssertEqual(freeMerged.map(\.modelID), ["manual-model", "big-pickle"])

        let freeRoutable = await cache.routableDispatcherModels(settings: settings, httpClient: HTTPClient.shared)
        XCTAssertEqual(freeRoutable.map(\.modelID), ["big-pickle"])
        XCTAssertEqual(upstream.requestCount(), 1)

        // Invalidate forces a fresh fetch on next snapshot
        await cache.invalidate()
        let live = await cache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        XCTAssertTrue(live.reachable)
        XCTAssertEqual(live.models.map(\.modelID), ["big-pickle", "claude-opus-5", "gpt-6.2-sol"])
        XCTAssertEqual(upstream.requestCount(), 2)
    }

    func testLiveRosterSnapshotReportsOfflineWhenLoopbackNotListening() async {
        let cache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        let snapshot = await cache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        XCTAssertFalse(snapshot.reachable)
        XCTAssertTrue(snapshot.models.isEmpty)
    }

    func testLiveRosterSnapshotBypassesStaleEmptyCacheChecksHTTPStatusAndDoesNotCacheCancellation() async throws {
        // 1. Non-200 HTTP status -> (reachable: false, models: [])
        let errorServer = LocalTestHTTPServer(
            responseBody: #"{"error":"internal"}"#,
            status: .internalServerError
        )
        let errorURL = try await errorServer.start()
        defer { Task { await errorServer.stop() } }

        let errorCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: errorURL.absoluteString),
            codexSlugs: CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        )
        let errorSnap = await errorCache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        XCTAssertFalse(errorSnap.reachable)
        XCTAssertTrue(errorSnap.models.isEmpty)

        // 2. Stale empty cache from earlier offline probe is bypassed once upstream returns HTTP 200.
        let toggleServer = LocalTestHTTPServer(
            responseBody: #"{"object":"list","data":[{"id":"big-pickle"}]}"#,
            status: .serviceUnavailable
        )
        let toggleURL = try await toggleServer.start()
        defer { Task { await toggleServer.stop() } }

        let recoveryCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: toggleURL.absoluteString),
            codexSlugs: CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        )
        // Populate cache with empty offline result via models().
        let offlineModels = await recoveryCache.models(httpClient: HTTPClient.shared)
        XCTAssertTrue(offlineModels.isEmpty)
        XCTAssertEqual(toggleServer.requestCount(), 1)

        // Proxy comes online (HTTP 200); liveRosterSnapshot must bypass stale empty cache without forceInvalidate.
        toggleServer.setStatus(.ok)
        let onlineSnap = await recoveryCache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        XCTAssertTrue(onlineSnap.reachable)
        XCTAssertEqual(onlineSnap.models.map(\.modelID), ["big-pickle"])
        XCTAssertEqual(toggleServer.requestCount(), 2)

        // knownCodexSlugs exposes the cached Codex slugs.
        let slugs = await recoveryCache.knownCodexSlugs()
        XCTAssertEqual(slugs, ["gpt-6.2-sol"])

        // 3. Cancellation must never cache an empty result.
        let slowServer = LocalTestHTTPServer(
            responseBody: #"{"object":"list","data":[{"id":"deepseek-v4.1-flash-free"}]}"#,
            responseDelayNanoseconds: 300_000_000
        )
        let slowURL = try await slowServer.start()
        defer { Task { await slowServer.stop() } }

        let cancelCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: slowURL.absoluteString),
            codexSlugs: CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        )
        let cancelledTask = Task {
            await cancelCache.models(httpClient: HTTPClient.shared)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        XCTAssertTrue(cancelledResult.isEmpty)

        // Speed up server and verify next call hits upstream (was not cached as empty).
        slowServer.setResponseDelay(0)
        let recovered = await cancelCache.models(httpClient: HTTPClient.shared)
        XCTAssertEqual(recovered.map(\.modelID), ["deepseek-v4.1-flash-free"])
    }

    // MARK: - CodexModelCatalogService.loadSlugs clone stripping

    func testCodexModelCatalogServiceLoadSlugsStripsClonedEntries() async throws {
        struct StaticRunner: CodexCommandRunning {
            let stdout: Data
            func run(arguments: [String], timeout: Duration, maxOutputBytes: Int) async throws -> CodexCommandResult {
                CodexCommandResult(stdout: stdout, exitCode: 0)
            }
        }

        let mixedPayload = try JSONSerialization.data(withJSONObject: [
            "models": [
                ["slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "description": "Flagship"],
                [
                    "slug": "deepseek-v4.1-flash-free",
                    "display_name": "deepseek-v4.1-flash-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
                [
                    "slug": "description-only-clone",
                    "display_name": "description-only-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                ],
            ],
        ])
        let mixedSlugs = try await CodexModelCatalogService(runner: StaticRunner(stdout: mixedPayload)).loadSlugs()
        XCTAssertEqual(mixedSlugs, ["gpt-6.2-sol"])

        let allClonePayload = try JSONSerialization.data(withJSONObject: [
            "models": [
                [
                    "slug": "only-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ])
        let emptySlugs = try await CodexModelCatalogService(runner: StaticRunner(stdout: allClonePayload)).loadSlugs()
        XCTAssertTrue(emptySlugs.isEmpty)
    }

    // MARK: - GatewaySupervisor catalog sanitization

    func testGatewaySupervisorWriteModelCatalogStripsClonedEntriesBeforePersisting() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gateway-catalog-sanitize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let supervisor = GatewaySupervisor(dataDirectory: dir)
        let pollutedCatalog: [String: Any] = [
            "models": [
                [
                    "slug": "gpt-6.2-sol",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Flagship Codex model",
                    "visibility": "list",
                ],
                [
                    "slug": "big-pickle",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Flagship Codex model",
                    "visibility": "list",
                    "list": true,
                ],
                [
                    "slug": "deepseek-v4.1-flash-free",
                    "display_name": "deepseek-v4.1-flash-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                    "visibility": "list",
                ],
            ],
        ]
        let payload = try JSONSerialization.data(withJSONObject: pollutedCatalog)
        try await supervisor.writeModelCatalog(payload, knownDispatcherSlugs: ["big-pickle"])

        let written = try Data(contentsOf: dir.appendingPathComponent("models.json"))
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        let models = try XCTUnwrap(decoded["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])

        // All-clone payload written via writeModelCatalog -> sanitized empty models array.
        let allClones = try JSONSerialization.data(withJSONObject: [
            "models": [
                [
                    "slug": "stale-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ])
        try await supervisor.writeModelCatalog(allClones)
        let writtenEmpty = try Data(contentsOf: dir.appendingPathComponent("models.json"))
        let emptyDecoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: writtenEmpty) as? [String: Any])
        let emptyModels = try XCTUnwrap(emptyDecoded["models"] as? [[String: Any]])
        XCTAssertTrue(emptyModels.isEmpty)
    }

    func testGatewaySupervisorStartupSanitizationStripsPreExistingClonesAndAllCloneCatalog() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gateway-startup-sanitize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsURL = dir.appendingPathComponent("models.json")
        let polluted: [String: Any] = [
            "models": [
                ["slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "description": "Flagship", "comp_hash": "hash-sol"],
                ["slug": "big-pickle", "display_name": "GPT-6.2-Sol", "description": "Flagship", "comp_hash": "hash-sol"],
                [
                    "slug": "deepseek-v4.1-flash-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: polluted).write(to: modelsURL)

        let supervisor = GatewaySupervisor(dataDirectory: dir)
        let changed = try await supervisor.sanitizeExistingModelCatalogIfNeeded(knownDispatcherSlugs: ["big-pickle"])
        XCTAssertTrue(changed)

        let cleaned = try Data(contentsOf: modelsURL)
        let cleanedRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: cleaned) as? [String: Any])
        let cleanedModels = try XCTUnwrap(cleanedRoot["models"] as? [[String: Any]])
        XCTAssertEqual(cleanedModels.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])

        // Running again on clean catalog is a no-op.
        let secondPass = try await supervisor.sanitizeExistingModelCatalogIfNeeded(knownDispatcherSlugs: ["big-pickle"])
        XCTAssertFalse(secondPass)

        // All-clone pre-existing catalog becomes sanitized empty {"models":[]}.
        let allClones: [String: Any] = [
            "models": [
                [
                    "slug": "only-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: allClones).write(to: modelsURL)
        let changedAllClones = try await supervisor.sanitizeExistingModelCatalogIfNeeded()
        XCTAssertTrue(changedAllClones)
        let emptyBytes = try Data(contentsOf: modelsURL)
        let emptyRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: emptyBytes) as? [String: Any])
        let emptyModels = try XCTUnwrap(emptyRoot["models"] as? [[String: Any]])
        XCTAssertTrue(emptyModels.isEmpty)
    }

    // MARK: - AppEngine.loadQuotaHubModels clone sanitization

    func testAppEngineLoadQuotaHubModelsStripsStaleClonesAndAllCloneCatalog() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotahub-clone-strip-\(UUID().uuidString)", isDirectory: true)
        let gatewayDir = dir.appendingPathComponent("Gateway", isDirectory: true)
        try FileManager.default.createDirectory(at: gatewayDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = AppEngine(
            store: AccountStore(url: dir.appendingPathComponent("accounts.json")),
            settingsStore: SettingsStore(url: dir.appendingPathComponent("settings.json")),
            supportDir: dir
        )

        let modelsFile = gatewayDir.appendingPathComponent("models.json")
        let mixed: [String: Any] = [
            "models": [
                ["slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "description": "Flagship", "comp_hash": "hash-sol"],
                ["slug": "big-pickle", "display_name": "GPT-6.2-Sol", "description": "Flagship", "comp_hash": "hash-sol"],
                [
                    "slug": "deepseek-v4.1-flash-free",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: mixed).write(to: modelsFile)
        let loadedMixed = await engine.loadQuotaHubModels(knownDispatcherSlugs: ["big-pickle"])
        XCTAssertEqual(loadedMixed, ["gpt-6.2-sol"])

        // Atomic replace with all-clone catalog -> returns [] cleanly.
        let allClones: [String: Any] = [
            "models": [
                [
                    "slug": "stale-clone-only",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ]
        let tmp = gatewayDir.appendingPathComponent("models.tmp")
        try JSONSerialization.data(withJSONObject: allClones).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(modelsFile, withItemAt: tmp)
        let loadedAllClones = await engine.loadQuotaHubModels()
        XCTAssertEqual(loadedAllClones, [])
    }

    // MARK: - ProxyServer catalog sanitization when OpenCode Proxy is disabled

    func testDispatcherCatalogCacheKnownSlugsFailClosedAndSubtractGenuineCodexSlugs() async throws {
        let server = LocalTestHTTPServer(
            responseBody: #"{"object":"list","data":[{"id":"gpt-6.2-sol"},{"id":"big-pickle"},{"id":"deepseek-v4.1-flash-free"}]}"#
        )
        let url = try await server.start()
        defer { Task { await server.stop() } }

        // 1. Empty / unloaded CodexCatalogSlugCache -> BOTH cachedKnownDispatcherSlugs()
        //    and probeKnownDispatcherSlugs() fail closed (`[]`) even when dispatcher advertises models.
        let emptyCodexCache = CodexCatalogSlugCache(loader: { [] })
        let failClosedCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: url.absoluteString),
            codexSlugs: emptyCodexCache
        )
        _ = await failClosedCache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        let cachedWhileEmpty = await failClosedCache.cachedKnownDispatcherSlugs()
        XCTAssertTrue(cachedWhileEmpty.isEmpty, "cachedKnownDispatcherSlugs must fail closed when Codex slugs are unavailable")
        let probedWhileEmpty = await failClosedCache.probeKnownDispatcherSlugs(httpClient: HTTPClient.shared)
        XCTAssertTrue(probedWhileEmpty.isEmpty, "probeKnownDispatcherSlugs must fail closed when Codex slugs are unavailable")

        // 2. Loaded CodexCatalogSlugCache -> colliding genuine Codex slug ("gpt-6.2-sol") is
        //    subtracted from BOTH cachedKnownDispatcherSlugs() and probeKnownDispatcherSlugs().
        let loadedCodexCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        let cache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: url.absoluteString),
            codexSlugs: loadedCodexCache
        )
        // Before Codex slugs load, peekSlugs() is empty so cachedKnownDispatcherSlugs fails closed.
        _ = await cache.liveRosterSnapshot(httpClient: HTTPClient.shared)
        let cachedBeforeCodexLoad = await cache.cachedKnownDispatcherSlugs()
        XCTAssertTrue(cachedBeforeCodexLoad.isEmpty)

        // Load Codex slugs -> cachedKnownDispatcherSlugs & probeKnownDispatcherSlugs exclude gpt-6.2-sol.
        _ = await cache.knownCodexSlugs()
        let cachedAfterCodexLoad = await cache.cachedKnownDispatcherSlugs()
        XCTAssertEqual(cachedAfterCodexLoad, Set(["big-pickle", "deepseek-v4.1-flash-free"]))

        let probedOnline = await cache.probeKnownDispatcherSlugs(httpClient: HTTPClient.shared)
        XCTAssertEqual(probedOnline, Set(["big-pickle", "deepseek-v4.1-flash-free"]))

        // 3. Offline fallback: stop dispatcher server & invalidate cache -> probeKnownDispatcherSlugs
        //    falls back cleanly to everSeenDispatcherSlugs minus genuine Codex slugs.
        await server.stop()
        await cache.invalidate()
        let probedOffline = await cache.probeKnownDispatcherSlugs(httpClient: HTTPClient.shared)
        XCTAssertEqual(probedOffline, Set(["big-pickle", "deepseek-v4.1-flash-free"]))
    }

    func testProxyServerStripsStaleClonesFromCodexModelsCatalogWhenProxyDisabled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-catalog-strip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pollutedJSON = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Flagship","visibility":"list","list":null},{"slug":"big-pickle","display_name":"big-pickle","description":"Routed via local OpenCode Proxy","codexswap_dispatcher_clone":true,"visibility":"list","list":true}]}"#
        let upstream = LocalTestHTTPServer(responseBody: pollutedJSON)
        let upstreamURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        var config = ProxyServer.Config()
        config.upstream = upstreamURL
        let gatewayPort = try XCTUnwrap(upstreamURL.port)
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "fixture-gateway-key")) }
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        let disabledSettings = mutableSettings
        let server = ProxyServer(config: config, settingsProvider: { disabledSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        var req = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/models")
        req.method = .GET
        let resp = try await HTTPClient.shared.execute(req, timeout: .seconds(10))
        let body = try await resp.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(resp.status, .ok)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(buffer: body)) as? [String: Any])
        let models = try XCTUnwrap(decoded["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])
    }

    func testProxyServerGatewayRouteSanitizesCatalogMergesFilteredAndBlocksDisabledOrExcludedResponses() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-gateway-opencode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Gateway upstream returns a polluted catalog (and 400 on /responses if traffic falls through to Codex gateway).
        let pollutedCatalog = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Flagship","visibility":"list","list":null},{"slug":"stale-clone","display_name":"stale-clone","description":"Routed via local OpenCode Proxy","codexswap_dispatcher_clone":true,"visibility":"list","list":true}]}"#
        let gatewayServer = LocalTestHTTPServer(responseBody: pollutedCatalog, status: .ok)
        let gatewayURL = try await gatewayServer.start()
        defer { Task { await gatewayServer.stop() } }
        let gatewayPort = try XCTUnwrap(gatewayURL.port)

        // Mock OpenCode Proxy upstream serves two models.
        let dispatcherServer = LocalTestHTTPServer(
            responseBody: #"{"object":"list","data":[{"id":"big-pickle"},{"id":"claude-opus-5"}]}"#
        )
        let dispatcherURL = try await dispatcherServer.start()
        defer { Task { await dispatcherServer.stop() } }

        let slugCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        let catalogCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: dispatcherURL.absoluteString),
            codexSlugs: slugCache
        )

        final class SettingsBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Settings
            init(_ value: Settings) { self.value = value }
            func get() -> Settings { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ next: Settings) { lock.lock(); value = next; lock.unlock() }
        }

        var initial = Settings.default
        initial.bridgedModels = []
        initial.openCodeProxyModelsEnabled = false
        let settingsBox = SettingsBox(initial)

        var config = ProxyServer.Config()
        config.dispatcherCatalog = catalogCache
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "synthetic-key")) }
        let server = ProxyServer(
            config: config,
            settingsProvider: { settingsBox.get() }
        )
        try await server.start()
        defer { Task { await server.stop() } }
        let boundProxyPort = await server.port()
        let proxyPort = try XCTUnwrap(boundProxyPort)

        // 1. Gateway route with OpenCode Proxy disabled strips stale clones.
        var req1 = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/models")
        req1.method = .GET
        let resp1 = try await HTTPClient.shared.execute(req1, timeout: .seconds(10))
        let body1 = try await resp1.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(resp1.status, .ok)
        let decoded1 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(buffer: body1)) as? [String: Any])
        let models1 = try XCTUnwrap(decoded1["models"] as? [[String: Any]])
        XCTAssertEqual(models1.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])
        XCTAssertEqual(dispatcherServer.requestCount(), 0)

        // 2. Gateway route with OpenCode Proxy enabled + freeOnly merges only big-pickle (excludes claude-opus-5).
        var enabledFreeOnly = Settings.default
        enabledFreeOnly.bridgedModels = []
        enabledFreeOnly.openCodeProxyModelsEnabled = true
        enabledFreeOnly.openCodeProxyFreeModelsOnly = true
        settingsBox.set(enabledFreeOnly)

        // Prime slugCache so peekSlugs() returns ["gpt-6.2-sol"].
        _ = await catalogCache.knownCodexSlugs()
        var req2 = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/models")
        req2.method = .GET
        let resp2 = try await HTTPClient.shared.execute(req2, timeout: .seconds(10))
        let body2 = try await resp2.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(resp2.status, .ok)
        let decoded2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(buffer: body2)) as? [String: Any])
        let models2 = try XCTUnwrap(decoded2["models"] as? [[String: Any]])
        XCTAssertEqual(models2.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol", "big-pickle"])

        // 3. All-clone upstream catalog on Gateway route with OpenCode Proxy disabled -> returns sanitized {"models":[]}.
        settingsBox.set(initial)
        let allCloneJSON = #"{"models":[{"slug":"only-clone","description":"Routed via local OpenCode Proxy","codexswap_dispatcher_clone":true}]}"#
        gatewayServer.setResponseBody(allCloneJSON)
        var req3 = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/models")
        req3.method = .GET
        let resp3 = try await HTTPClient.shared.execute(req3, timeout: .seconds(10))
        let body3 = try await resp3.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(resp3.status, .ok)
        let decoded3 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(buffer: body3)) as? [String: Any])
        let models3 = try XCTUnwrap(decoded3["models"] as? [[String: Any]])
        XCTAssertTrue(models3.isEmpty)

        // 4. POST /backend-api/codex/responses for disabled or excluded OpenCode Proxy model
        // must NOT route to OpenCode Proxy (falls through to gateway rejection instead of hitting dispatcher).
        gatewayServer.setStatus(.badRequest)
        gatewayServer.setResponseBody(#"{"error":"unknown model"}"#)
        let dispatcherRequestsBefore = dispatcherServer.requestCount()

        var disabledPost = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        disabledPost.method = .POST
        disabledPost.headers.add(name: "Content-Type", value: "application/json")
        disabledPost.body = .bytes(ByteBuffer(string: #"{"model":"big-pickle","input":"hi"}"#))
        let resp4 = try await HTTPClient.shared.execute(disabledPost, timeout: .seconds(10))
        XCTAssertEqual(resp4.status, .badRequest)
        XCTAssertEqual(dispatcherServer.requestCount(), dispatcherRequestsBefore, "disabled OpenCode Proxy model must never route to dispatcher")

        // Enable OpenCode Proxy, but explicitly exclude big-pickle -> still must not route to dispatcher.
        var excludedSettings = Settings.default
        excludedSettings.bridgedModels = []
        excludedSettings.openCodeProxyModelsEnabled = true
        excludedSettings.openCodeProxyExcludedModels = ["big-pickle"]
        settingsBox.set(excludedSettings)

        var excludedPost = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        excludedPost.method = .POST
        excludedPost.headers.add(name: "Content-Type", value: "application/json")
        excludedPost.body = .bytes(ByteBuffer(string: #"{"model":"big-pickle","input":"hi"}"#))
        let resp5 = try await HTTPClient.shared.execute(excludedPost, timeout: .seconds(10))
        XCTAssertEqual(resp5.status, .badRequest)
        XCTAssertEqual(dispatcherServer.requestCount(), dispatcherRequestsBefore, "excluded OpenCode Proxy model must never route to dispatcher")
    }

    // MARK: - OpenCodeProxySettingsPersistenceCoordinator

    func testOpenCodeProxySettingsPersistenceCoordinatorSerializesConcurrentWritesAndReads() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexswap-opencode-coordinator-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = SettingsStore(url: url)
        let coordinator = OpenCodeProxySettingsPersistenceCoordinator(
            store: store,
            writeDelayNanoseconds: 50_000_000
        )

        let older = OpenCodeProxyModelSettings(
            modelsEnabled: false,
            freeModelsOnly: false,
            excludedModels: ["older-model"]
        )
        let newer = OpenCodeProxyModelSettings(
            modelsEnabled: true,
            freeModelsOnly: true,
            excludedModels: ["  NEW-Model ", "new-model"]
        )

        let olderOp = await coordinator.allocateOperationID()
        let newerOp = await coordinator.allocateOperationID()

        let olderTask = Task { try await coordinator.persist(older, operationID: olderOp) }
        try await Task.sleep(nanoseconds: 5_000_000)
        let newerTask = Task { try await coordinator.persist(newer, operationID: newerOp) }
        try await Task.sleep(nanoseconds: 5_000_000)
        let readTask = Task { await coordinator.current() }

        let olderAccepted = try await olderTask.value
        let newerAccepted = try await newerTask.value
        let readAfter = await readTask.value

        XCTAssertFalse(olderAccepted)
        XCTAssertTrue(newerAccepted)
        XCTAssertTrue(readAfter.openCodeProxyModelsEnabled)
        XCTAssertTrue(readAfter.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(readAfter.openCodeProxyExcludedModels, ["NEW-Model"])

        let onDisk = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
        XCTAssertTrue(onDisk.openCodeProxyModelsEnabled)
        XCTAssertTrue(onDisk.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(onDisk.openCodeProxyExcludedModels, ["NEW-Model"])

        // Process-wide bridge instance is exposed.
        _ = await SettingsStoreBridge.openCodeProxyPersistence.current()
    }

    // MARK: - Rich /zen/v1/models capabilities, replay recovery, catalog fidelity & fallback

    func testParseModelsExtractsPerModelReasoningCapabilitiesAndRecoversReplayPrefix() throws {
        let richJSON = #"""
        {
          "object": "list",
          "data": [
            {
              "id": "tinsel-alpha-free",
              "name": "Tinsel Alpha Free",
              "type": "chat",
              "modalities": {"input": ["text"], "output": ["text"]},
              "capabilities": {"reasoning": {"supported": true, "effort": ["max"]}, "effort_updates": false},
              "limit": {"context": 1048576, "output": 524288},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "hy4-flash-free",
              "name": "Hy4 flash Free",
              "type": "chat",
              "modalities": {"input": ["text"], "output": ["text"]},
              "capabilities": {"reasoning": {"supported": true, "effort": ["high", "none"]}, "effort_updates": false},
              "limit": {"context": 1048576},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "subq-savant-1.4-free",
              "name": "SubQ Savant 1.4 Free",
              "type": "chat",
              "modalities": {"input": ["text", "image/jpeg", "audio/wav"], "output": ["text"]},
              "capabilities": {
                "reasoning": {"supported": true, "default": {"type": "effort", "value": "max"}, "effort": ["low", "high", "max"]},
                "effort_updates": true
              },
              "limit": {"context": 4194304},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "big-pickle",
              "name": "Big Pickle",
              "type": "chat",
              "modalities": {"input": ["text"], "output": ["text"]},
              "capabilities": {"reasoning": {"supported": true}, "effort_updates": false},
              "limit": {"context": 200000},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "jev-1.13-free",
              "name": "Jev 1.13 Free",
              "type": "decision",
              "modalities": {"input": ["text"], "output": ["text"]},
              "capabilities": {"reasoning": {"supported": false}, "effort_updates": false},
              "limit": {"context": 64000},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "tools-only-paid",
              "name": "Tools Only Paid",
              "type": "chat",
              "capabilities": {"tools": {"supported": true}},
              "limit": {"context": true},
              "cost": {"text": {"input": {"price": 2.5}, "output": {"price": 10}}}
            }
          ]
        }
        """#

        // Simulate intent-replay truncated JSON prefix concatenated ahead of the complete JSON payload.
        let truncatedPrefix = #"{"object":"list","data":[{"id":"partial","capabilities":{"reasoning":{"suppor"#
        let replayBody = Data((truncatedPrefix + richJSON).utf8)
        let parsed = try XCTUnwrap(
            DispatcherUpstream.parseModelsIfValid(body: replayBody, baseURL: DispatcherUpstream.defaultBaseURL)
        )
        let byID = Dictionary(uniqueKeysWithValues: parsed.map { ($0.modelID, $0) })

        let tinsel = try XCTUnwrap(byID["tinsel-alpha-free"])
        XCTAssertEqual(tinsel.displayName, "Tinsel Alpha Free")
        XCTAssertEqual(tinsel.capabilities?.supportedReasoningEfforts, ["max"])
        XCTAssertEqual(tinsel.capabilities?.defaultReasoningEffort, "max")
        XCTAssertEqual(tinsel.capabilities?.contextWindow, 1_048_576)
        XCTAssertEqual(tinsel.capabilities?.inputModalities, ["text"])
        XCTAssertEqual(tinsel.capabilities?.isFreeCost, true)

        let hy4 = try XCTUnwrap(byID["hy4-flash-free"])
        XCTAssertEqual(hy4.capabilities?.supportedReasoningEfforts, ["none", "high"])
        XCTAssertEqual(hy4.capabilities?.defaultReasoningEffort, "high")

        let subq = try XCTUnwrap(byID["subq-savant-1.4-free"])
        XCTAssertEqual(subq.capabilities?.supportedReasoningEfforts, ["low", "high", "max"])
        XCTAssertEqual(subq.capabilities?.defaultReasoningEffort, "max")
        XCTAssertEqual(subq.capabilities?.supportsReasoningEffortUpdates, true)
        XCTAssertEqual(subq.capabilities?.inputModalities, ["text", "image"])

        let bigPickle = try XCTUnwrap(byID["big-pickle"])
        XCTAssertEqual(bigPickle.capabilities?.reasoningSupported, true)
        XCTAssertEqual(bigPickle.capabilities?.supportedReasoningEfforts, [])
        XCTAssertNil(bigPickle.capabilities?.defaultReasoningEffort)

        let jev = try XCTUnwrap(byID["jev-1.13-free"])
        XCTAssertEqual(jev.capabilities?.modelType, "decision")
        XCTAssertEqual(jev.capabilities?.reasoningSupported, false)
        XCTAssertEqual(jev.capabilities?.supportedReasoningEfforts, [])
        XCTAssertTrue(DispatcherUpstream.isNonChatModel(jev))
        XCTAssertFalse(DispatcherUpstream.isFreeChatModel(jev))

        let toolsOnly = try XCTUnwrap(byID["tools-only-paid"])
        XCTAssertEqual(toolsOnly.capabilities?.reasoningSupported, false)
        XCTAssertEqual(toolsOnly.capabilities?.supportedReasoningEfforts, [])
        XCTAssertNil(toolsOnly.capabilities?.contextWindow, "boolean JSON value must never decode as context window")
        XCTAssertEqual(toolsOnly.capabilities?.isFreeCost, false)
        XCTAssertFalse(DispatcherUpstream.isFreeChatModel(toolsOnly))

        // Corrupted payload without trailing valid list fails cleanly.
        XCTAssertNil(DispatcherUpstream.parseModelsIfValid(body: Data("not-json".utf8), baseURL: DispatcherUpstream.defaultBaseURL))

        // Formatting-independent replay recovery: metadata key first, spaced `"data" : [...]`,
        // escaped quotes and braces inside strings, plus boundary/overflow context values and
        // partial positive pricing fail-closed guard.
        let formattedReplay = #"{"object":"list","data":[{"id":"partial""#
            + #"{"meta":"ok \"escaped {brace}\"","data" : [{"id":"safe-max","name":"Safe Max","type":"chat","capabilities":{"reasoning":{"supported":true,"effort":["low","high"]}},"limit":{"context":9223372036854775807}},{"id":"overflow-2pow63","type":"chat","limit":{"context":9223372036854775808}},{"id":"huge-float","type":"chat","limit":{"context":1e30}},{"id":"fractional","type":"chat","limit":{"context":12.5}},{"id":"partial-paid-free","type":"chat","cost":{"text":{"input":{"price":1.25}}}},{"id":"cache-paid-free","type":"chat","cost":{"text":{"input":{"price":0,"cache":{"read":0.5}},"output":{"price":0}}}}]}"#
        let recovered = try XCTUnwrap(
            DispatcherUpstream.parseModelsIfValid(
                body: Data(formattedReplay.utf8),
                baseURL: DispatcherUpstream.defaultBaseURL
            )
        )
        let recByID = Dictionary(uniqueKeysWithValues: recovered.map { ($0.modelID, $0) })
        XCTAssertEqual(recByID["safe-max"]?.capabilities?.contextWindow, Int.max)
        XCTAssertEqual(recByID["safe-max"]?.capabilities?.supportedReasoningEfforts, ["low", "high"])
        XCTAssertNil(recByID["overflow-2pow63"]?.capabilities?.contextWindow, "2^63 must return nil instead of trapping Int(Double)")
        XCTAssertNil(recByID["huge-float"]?.capabilities?.contextWindow)
        XCTAssertNil(recByID["fractional"]?.capabilities?.contextWindow)
        let partialPaid = try XCTUnwrap(recByID["partial-paid-free"])
        XCTAssertEqual(partialPaid.capabilities?.isFreeCost, false)
        XCTAssertFalse(DispatcherUpstream.isFreeChatModel(partialPaid), "any positive text price must exclude a -free named model")
        let cachePaid = try XCTUnwrap(recByID["cache-paid-free"])
        XCTAssertEqual(cachePaid.capabilities?.isFreeCost, false)
        XCTAssertFalse(DispatcherUpstream.isFreeChatModel(cachePaid), "positive cache price must exclude a -free named model")

        // Non-empty data with zero usable IDs returns nil (eligible for fallback), while empty data: [] stays valid.
        XCTAssertNil(
            DispatcherUpstream.parseModelsIfValid(
                body: Data(#"{"object":"list","data":[{"name":"missing-id"},{"id":"   "}]}"#.utf8),
                baseURL: DispatcherUpstream.defaultBaseURL
            )
        )
        XCTAssertEqual(
            DispatcherUpstream.parseModelsIfValid(
                body: Data(#"{"object":"list","data":[]}"#.utf8),
                baseURL: DispatcherUpstream.defaultBaseURL
            ),
            []
        )
    }

    func testMergingDispatcherSlugsWritesPerModelReasoningLevelsAndStripsCodexAccountFields() throws {
        let genuineCatalog: [String: Any] = [
            "models": [
                [
                    "slug": "gpt-6.2-sol",
                    "display_name": "GPT-6.2-Sol",
                    "description": "Fast, go-to model for coding.",
                    "visibility": "list",
                    "list": NSNull(),
                    "context_window": 500_000,
                    "max_context_window": 872_000,
                    "input_modalities": ["text", "image"],
                    "supports_image_detail_original": true,
                    "default_reasoning_level": "low",
                    "supports_reasoning_effort_updates": true,
                    "supports_reasoning_summaries": true,
                    "default_reasoning_summary": "auto",
                    "reasoning_summary_format": "experimental",
                    "multi_agent_reasoning_effort": "xhigh",
                    "service_tiers": [["id": "priority", "name": "Fast"]],
                    "additional_speed_tiers": ["fast"],
                    "available_access_programs": ["cyber": ["standard"]],
                    "upgrade": "gpt-7-sol",
                    "availability_nux": "banner",
                    "supported_reasoning_levels": [
                        ["effort": "low", "description": "Fast responses with lighter reasoning"],
                        ["effort": "medium", "description": "Balanced"],
                        ["effort": "high", "description": "Greater reasoning depth"],
                        ["effort": "xhigh", "description": "Extra high"],
                        ["effort": "max", "description": "Maximum reasoning"],
                        ["effort": "ultra", "description": "Ultra delegation"],
                    ],
                ],
            ],
        ]
        let genuineData = try JSONSerialization.data(withJSONObject: genuineCatalog)
        let base = DispatcherUpstream.chatCompletionsBaseURL(from: DispatcherUpstream.defaultBaseURL)
        let dispatcherModels = [
            BridgedModel(
                modelID: "tinsel-alpha-free",
                displayName: "Tinsel Alpha Free",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["max"],
                    defaultReasoningEffort: "max",
                    supportsReasoningEffortUpdates: false,
                    contextWindow: 1_048_576,
                    inputModalities: ["text"],
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "hy4-flash-free",
                displayName: "Hy4 flash Free",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["none", "high"],
                    defaultReasoningEffort: "high",
                    supportsReasoningEffortUpdates: false,
                    contextWindow: 1_048_576,
                    inputModalities: ["text"],
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "big-pickle",
                displayName: "Big Pickle",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: [],
                    defaultReasoningEffort: nil,
                    supportsReasoningEffortUpdates: false,
                    contextWindow: 200_000,
                    inputModalities: ["text"],
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "multimodal-updates-chat",
                displayName: "Multimodal Updates Chat",
                baseURL: base,
                upstream: .chatCompletions,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["low", "high", "max"],
                    defaultReasoningEffort: "high",
                    supportsReasoningEffortUpdates: true,
                    contextWindow: 4_194_304,
                    inputModalities: ["text", "image"],
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "legacy-fallback-model",
                displayName: "legacy-fallback-model",
                baseURL: base,
                capabilities: nil
            ),
        ]

        let merged = try XCTUnwrap(
            DispatcherUpstream.mergingDispatcherSlugs(
                upstreamCatalogBody: genuineData,
                dispatcherModels: dispatcherModels
            )
        )
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        let bySlug = Dictionary(uniqueKeysWithValues: models.compactMap { entry -> (String, [String: Any])? in
            guard let slug = entry["slug"] as? String else { return nil }
            return (slug, entry)
        })

        // Genuine Codex entry stays untouched.
        let codex = try XCTUnwrap(bySlug["gpt-6.2-sol"])
        XCTAssertEqual(codex["default_reasoning_level"] as? String, "low")
        XCTAssertNotNil(codex["service_tiers"])
        XCTAssertNotNil(codex["available_access_programs"])

        // Tinsel: only ["max"], default "max", 1M ctx, text-only, Codex-only fields stripped.
        let tinsel = try XCTUnwrap(bySlug["tinsel-alpha-free"])
        let tinselLevels = try XCTUnwrap(tinsel["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertEqual(tinselLevels.compactMap { $0["effort"] as? String }, ["max"])
        XCTAssertEqual(tinselLevels.first?["description"] as? String, "Maximum reasoning")
        XCTAssertEqual(tinsel["default_reasoning_level"] as? String, "max")
        XCTAssertEqual(tinsel["context_window"] as? Int, 1_048_576)
        XCTAssertNil(tinsel["max_context_window"])
        XCTAssertEqual(tinsel["input_modalities"] as? [String], ["text"])
        XCTAssertEqual(tinsel["supports_image_detail_original"] as? Bool, false)
        XCTAssertEqual(tinsel["supports_reasoning_effort_updates"] as? Bool, false)
        XCTAssertNil(tinsel["service_tiers"])
        XCTAssertNil(tinsel["additional_speed_tiers"])
        XCTAssertNil(tinsel["available_access_programs"])
        XCTAssertNil(tinsel["upgrade"])
        XCTAssertNil(tinsel["availability_nux"])
        XCTAssertNil(tinsel["multi_agent_reasoning_effort"])

        // Hy4: ["none", "high"], default "high", clean description for "none".
        let hy4 = try XCTUnwrap(bySlug["hy4-flash-free"])
        let hy4Levels = try XCTUnwrap(hy4["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertEqual(hy4Levels.compactMap { $0["effort"] as? String }, ["none", "high"])
        XCTAssertEqual(hy4["default_reasoning_level"] as? String, "high")

        // Big Pickle: empty supported_reasoning_levels and omitted default_reasoning_level.
        let bigPickle = try XCTUnwrap(bySlug["big-pickle"])
        let bigPickleLevels = try XCTUnwrap(bigPickle["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertTrue(bigPickleLevels.isEmpty)
        XCTAssertNil(bigPickle["default_reasoning_level"])
        XCTAssertEqual(bigPickle["context_window"] as? Int, 200_000)

        // Chat-bridge clones must NOT advertise image input, reasoning summaries, or in-band
        // effort updates that AlphaBridge cannot translate, even when upstream metadata lists them.
        let multimodalChat = try XCTUnwrap(bySlug["multimodal-updates-chat"])
        XCTAssertEqual(multimodalChat["supports_reasoning_effort_updates"] as? Bool, false)
        XCTAssertEqual(multimodalChat["supports_reasoning_summaries"] as? Bool, false)
        XCTAssertEqual(multimodalChat["default_reasoning_summary"] as? String, "none")
        XCTAssertNil(multimodalChat["reasoning_summary_format"])
        XCTAssertEqual(multimodalChat["input_modalities"] as? [String], ["text"])
        XCTAssertEqual(multimodalChat["supports_image_detail_original"] as? Bool, false)
        XCTAssertEqual(multimodalChat["context_window"] as? Int, 4_194_304)

        // Legacy fallback without capabilities never inherits gpt-6.2-sol's ultra/service_tiers.
        let legacy = try XCTUnwrap(bySlug["legacy-fallback-model"])
        let legacyLevels = try XCTUnwrap(legacy["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertTrue(legacyLevels.isEmpty)
        XCTAssertNil(legacy["default_reasoning_level"])
        XCTAssertNil(legacy["service_tiers"])
        XCTAssertEqual(legacy["input_modalities"] as? [String], ["text"])
        XCTAssertEqual(legacy["supports_image_detail_original"] as? Bool, false)
    }

    func testFetchRosterPrefersZenModelsAndFallsBackToCodexModelsOnlyOnNotFoundOrMalformed() async throws {
        // 1. /zen/v1/models returns 404 -> falls back cleanly to /codex/models.
        let fallbackServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.notFound, #"{"error":"not_found"}"#),
            "/codex/models": (.ok, #"{"object":"list","data":[{"id":"big-pickle"}]}"#),
        ])
        let fallbackURL = try await fallbackServer.start()
        defer { Task { await fallbackServer.stop() } }

        let fallbackModels = await DispatcherUpstream(baseURL: fallbackURL.absoluteString)
            .models(httpClient: HTTPClient.shared)
        XCTAssertEqual(fallbackModels.map(\.modelID), ["big-pickle"])
        XCTAssertNil(fallbackModels.first?.capabilities)
        XCTAssertEqual(fallbackServer.recordedPaths(), ["/zen/v1/models", "/codex/models"])

        // 2. /zen/v1/models returns HTTP 200 with malformed body -> falls back cleanly to /codex/models.
        let malformedServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.ok, "not-valid-json-at-all"),
            "/codex/models": (.ok, #"{"object":"list","data":[{"id":"fallback-after-malformed"}]}"#),
        ])
        let malformedURL = try await malformedServer.start()
        defer { Task { await malformedServer.stop() } }

        let malformedFallbackModels = await DispatcherUpstream(baseURL: malformedURL.absoluteString)
            .models(httpClient: HTTPClient.shared)
        XCTAssertEqual(malformedFallbackModels.map(\.modelID), ["fallback-after-malformed"])
        XCTAssertEqual(malformedServer.recordedPaths(), ["/zen/v1/models", "/codex/models"])

        // 2b. /zen/v1/models returns HTTP 200 with non-empty data containing zero usable IDs -> falls back to /codex/models.
        let unusableRowsServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.ok, #"{"object":"list","data":[{"name":"no-id"},{"id":""}]}"#),
            "/codex/models": (.ok, #"{"object":"list","data":[{"id":"fallback-after-unusable-rows"}]}"#),
        ])
        let unusableRowsURL = try await unusableRowsServer.start()
        defer { Task { await unusableRowsServer.stop() } }

        let unusableRowsModels = await DispatcherUpstream(baseURL: unusableRowsURL.absoluteString)
            .models(httpClient: HTTPClient.shared)
        XCTAssertEqual(unusableRowsModels.map(\.modelID), ["fallback-after-unusable-rows"])
        XCTAssertEqual(unusableRowsServer.recordedPaths(), ["/zen/v1/models", "/codex/models"])

        // 3. /zen/v1/models returns 503 -> fails fast in 1 request without hitting /codex/models.
        let unavailableServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.serviceUnavailable, #"{"error":"unavailable"}"#),
            "/codex/models": (.ok, #"{"object":"list","data":[{"id":"should-not-be-fetched"}]}"#),
        ])
        let unavailableURL = try await unavailableServer.start()
        defer { Task { await unavailableServer.stop() } }

        let unavailableModels = await DispatcherUpstream(baseURL: unavailableURL.absoluteString)
            .models(httpClient: HTTPClient.shared)
        XCTAssertTrue(unavailableModels.isEmpty)
        XCTAssertEqual(unavailableServer.recordedPaths(), ["/zen/v1/models"])

        // 4. /zen/v1/models returns 200 with rich metadata -> stops after 1 request (never calls /codex/models).
        let zenServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (
                .ok,
                #"{"object":"list","data":[{"id":"deepseek-v4.1-flash-free","name":"DeepSeek V4.1 Flash Free","type":"chat","capabilities":{"reasoning":{"supported":true,"effort":["low","high","max"]}},"cost":{"text":{"input":{"price":0},"output":{"price":0}}}}]}"#
            ),
            "/codex/models": (.ok, #"{"object":"list","data":[{"id":"should-not-be-fetched"}]}"#),
        ])
        let zenURL = try await zenServer.start()
        defer { Task { await zenServer.stop() } }

        let zenModels = await DispatcherUpstream(baseURL: zenURL.absoluteString)
            .models(httpClient: HTTPClient.shared)
        XCTAssertEqual(zenModels.map(\.modelID), ["deepseek-v4.1-flash-free"])
        XCTAssertEqual(zenModels.first?.capabilities?.supportedReasoningEfforts, ["low", "high", "max"])
        XCTAssertEqual(zenServer.recordedPaths(), ["/zen/v1/models"])
    }

    func testProxyServerEndToEndCatalogAndResponsesApplyPerModelReasoningCapabilities() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-e2e-reasoning-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let gatewayCatalog = #"""
        {
          "models": [
            {
              "slug": "gpt-6.2-sol",
              "display_name": "GPT-6.2-Sol",
              "description": "Flagship",
              "visibility": "list",
              "list": null,
              "default_reasoning_level": "low",
              "service_tiers": [{"id": "priority", "name": "Fast"}],
              "supported_reasoning_levels": [
                {"effort": "low", "description": "Low"},
                {"effort": "high", "description": "High"},
                {"effort": "max", "description": "Max"},
                {"effort": "ultra", "description": "Ultra"}
              ]
            }
          ]
        }
        """#
        let gatewayServer = LocalTestHTTPServer(responseBody: gatewayCatalog)
        let gatewayURL = try await gatewayServer.start()
        defer { Task { await gatewayServer.stop() } }
        let gatewayPort = try XCTUnwrap(gatewayURL.port)

        let zenPayload = #"""
        {
          "object": "list",
          "data": [
            {
              "id": "hy4-flash-free",
              "name": "Hy4 flash Free",
              "type": "chat",
              "capabilities": {"reasoning": {"supported": true, "effort": ["none", "high"]}},
              "limit": {"context": 1048576},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "big-pickle",
              "name": "Big Pickle",
              "type": "chat",
              "capabilities": {"reasoning": {"supported": true}},
              "limit": {"context": 200000},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "jev-1.13-free",
              "name": "Jev 1.13 Free",
              "type": "decision",
              "capabilities": {"reasoning": {"supported": false}},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            }
          ]
        }
        """#
        let chatCompletionBody = #"{"id":"chatcmpl-1","object":"chat.completion","created":1,"model":"ok","choices":[{"index":0,"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
        let dispatcherServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.ok, zenPayload),
            "/zen/v1/chat/completions": (.ok, chatCompletionBody),
        ])
        let dispatcherURL = try await dispatcherServer.start()
        defer { Task { await dispatcherServer.stop() } }

        let slugCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        let catalogCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: dispatcherURL.absoluteString),
            codexSlugs: slugCache
        )
        _ = await catalogCache.knownCodexSlugs()

        var mutableSettings = Settings.default
        mutableSettings.bridgedModels = []
        mutableSettings.openCodeProxyModelsEnabled = true
        mutableSettings.openCodeProxyFreeModelsOnly = true
        let settings = mutableSettings

        var config = ProxyServer.Config()
        config.dispatcherCatalog = catalogCache
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "synthetic-key")) }
        let server = ProxyServer(config: config, settingsProvider: { settings })
        try await server.start()
        defer { Task { await server.stop() } }
        let boundProxyPort = await server.port()
        let proxyPort = try XCTUnwrap(boundProxyPort)

        // 1. /backend-api/codex/models excludes decision model jev-1.13-free and carries exact per-model levels.
        var catReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/models")
        catReq.method = .GET
        let catResp = try await HTTPClient.shared.execute(catReq, timeout: .seconds(10))
        let catData = Data(buffer: try await catResp.body.collect(upTo: 1024 * 1024))
        XCTAssertEqual(catResp.status, .ok)
        let catRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: catData) as? [String: Any])
        let catModels = try XCTUnwrap(catRoot["models"] as? [[String: Any]])
        XCTAssertEqual(catModels.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol", "hy4-flash-free", "big-pickle"])

        let hy4Entry = try XCTUnwrap(catModels.first { ($0["slug"] as? String) == "hy4-flash-free" })
        let hy4Levels = try XCTUnwrap(hy4Entry["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertEqual(hy4Levels.compactMap { $0["effort"] as? String }, ["none", "high"])
        XCTAssertEqual(hy4Entry["default_reasoning_level"] as? String, "high")
        XCTAssertNil(hy4Entry["service_tiers"])

        let bigPickleEntry = try XCTUnwrap(catModels.first { ($0["slug"] as? String) == "big-pickle" })
        let bpLevels = try XCTUnwrap(bigPickleEntry["supported_reasoning_levels"] as? [[String: Any]])
        XCTAssertTrue(bpLevels.isEmpty)
        XCTAssertNil(bigPickleEntry["default_reasoning_level"])

        // 2. POST /responses for hy4-flash-free with reasoning.effort = "none" sends reasoning_effort: "none".
        var hy4Req = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        hy4Req.method = .POST
        hy4Req.headers.add(name: "Content-Type", value: "application/json")
        hy4Req.body = .bytes(ByteBuffer(string: #"{"model":"hy4-flash-free","stream":false,"reasoning":{"effort":"none"},"input":"hi"}"#))
        let hy4Resp = try await HTTPClient.shared.execute(hy4Req, timeout: .seconds(10))
        XCTAssertEqual(hy4Resp.status, .ok)

        // 3. POST /responses for big-pickle with global reasoning.effort = "high" omits reasoning_effort.
        var bpReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        bpReq.method = .POST
        bpReq.headers.add(name: "Content-Type", value: "application/json")
        bpReq.body = .bytes(ByteBuffer(string: #"{"model":"big-pickle","stream":false,"reasoning":{"effort":"high"},"input":"hi"}"#))
        let bpResp = try await HTTPClient.shared.execute(bpReq, timeout: .seconds(10))
        XCTAssertEqual(bpResp.status, .ok)

        let postBodies = dispatcherServer.recordedPostBodies()
        XCTAssertEqual(postBodies.count, 2)
        let firstJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: postBodies[0]) as? [String: Any])
        XCTAssertEqual(firstJSON["model"] as? String, "hy4-flash-free")
        XCTAssertEqual(firstJSON["reasoning_effort"] as? String, "none")

        let secondJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: postBodies[1]) as? [String: Any])
        XCTAssertEqual(secondJSON["model"] as? String, "big-pickle")
        XCTAssertNil(secondJSON["reasoning_effort"])
    }

    func testZenModelsParsingAssignsResponsesPassthroughWireAndClampsSummaryFields() throws {
        let zenPayload = #"""
        {
          "object": "list",
          "data": [
            {
              "id": "subq-savant-1.4-free",
              "name": "SubQ Savant 1.4 Free",
              "type": "chat",
              "recommended_api": "responses",
              "api": {"responses": {"base_url": "https://opencode.ai/inference/openai/v1"}},
              "capabilities": {
                "reasoning": {"supported": true, "default": {"type": "effort", "value": "high"}, "effort": ["low", "high", "max"]},
                "effort_updates": false
              },
              "limit": {"context": 4194304},
              "modalities": {"input": ["text", "image/png", "application/pdf"], "output": ["text"]},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "api-only-responses-free",
              "name": "API Only Responses Free",
              "type": "chat",
              "api": {"responses": {"base_url": "https://opencode.ai/inference/openai/v1"}},
              "capabilities": {"reasoning": {"supported": true, "effort": ["max"]}},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "deepseek-v4.1-flash-free",
              "name": "DeepSeek V4.1 Flash Free",
              "type": "chat",
              "recommended_api": "chat-completions",
              "api": {"chat-completions": {"base_url": "https://opencode.ai/inference/openai/v1"}},
              "capabilities": {"reasoning": {"supported": true, "effort": ["low", "high", "max"]}},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "claude-messages-paid",
              "name": "Claude Messages",
              "type": "chat",
              "recommended_api": "messages",
              "api": {"messages": {"base_url": "https://opencode.ai/inference/anthropic/v1"}},
              "cost": {"text": {"input": {"price": 3}, "output": {"price": 15}}}
            }
          ]
        }
        """#
        let parsed = DispatcherUpstream.parseModels(
            body: Data(zenPayload.utf8),
            baseURL: DispatcherUpstream.defaultBaseURL
        )
        let byID = Dictionary(uniqueKeysWithValues: parsed.map { ($0.modelID, $0) })

        let subq = try XCTUnwrap(byID["subq-savant-1.4-free"])
        XCTAssertEqual(subq.upstream, .responsesPassthrough)
        XCTAssertTrue(subq.baseURL.hasSuffix("/zen/v1"))
        XCTAssertEqual(subq.capabilities?.inputModalities, ["text", "image"])

        XCTAssertEqual(byID["api-only-responses-free"]?.upstream, .responsesPassthrough)
        XCTAssertEqual(byID["deepseek-v4.1-flash-free"]?.upstream, .chatCompletions)
        XCTAssertEqual(byID["claude-messages-paid"]?.upstream, .chatCompletions)

        let genuineCatalog: [String: Any] = [
            "models": [
                [
                    "slug": "gpt-6.2-sol",
                    "display_name": "gpt-6.2-sol",
                    "visibility": "list",
                    "list": NSNull(),
                    "supports_reasoning_summaries": true,
                    "default_reasoning_summary": "auto",
                    "reasoning_summary_format": "experimental",
                    "supports_image_detail_original": true,
                    "input_modalities": ["text", "image"],
                ],
            ],
        ]
        let merged = try XCTUnwrap(
            DispatcherUpstream.mergingDispatcherSlugs(
                upstreamCatalogBody: try JSONSerialization.data(withJSONObject: genuineCatalog),
                dispatcherModels: [subq]
            )
        )
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        let mergedSubq = try XCTUnwrap(models.first { ($0["slug"] as? String) == "subq-savant-1.4-free" })
        XCTAssertEqual(mergedSubq["input_modalities"] as? [String], ["text", "image"])
        XCTAssertEqual(mergedSubq["supports_image_detail_original"] as? Bool, false)
        XCTAssertEqual(mergedSubq["supports_reasoning_summaries"] as? Bool, false)
        XCTAssertEqual(mergedSubq["default_reasoning_summary"] as? String, "none")
        XCTAssertNil(mergedSubq["reasoning_summary_format"])
    }

    func testResponsesPassthroughHelpersAndEndToEndRouting() async throws {
        // 1. Path suffix selection for versioned vs bare root base URLs.
        XCTAssertEqual(
            AlphaPassthrough.responsesPathSuffix(
                for: URL(string: DispatcherUpstream.chatCompletionsBaseURL(from: DispatcherUpstream.defaultBaseURL))!
            ),
            "responses"
        )
        XCTAssertEqual(
            AlphaPassthrough.responsesPathSuffix(for: URL(string: "https://api.openai.com/v1")!),
            "responses"
        )
        XCTAssertEqual(
            AlphaPassthrough.responsesPathSuffix(for: URL(string: "http://127.0.0.1:9999")!),
            "codex/responses"
        )

        // 2. preparedResponsesBody unit coverage: nil capabilities, unknown efforts, fixed empty efforts, invalid inputs.
        let untouched = Data(#"{"model":"manual","input":"raw bytes"}"#.utf8)
        XCTAssertEqual(AlphaPassthrough.preparedResponsesBody(from: untouched, capabilities: nil), .ready(untouched))
        XCTAssertEqual(
            AlphaPassthrough.preparedResponsesBody(
                from: untouched,
                capabilities: BridgedModelCapabilities(supportedReasoningEfforts: nil, contextWindow: 128_000)
            ),
            .ready(untouched)
        )
        let fixedCaps = BridgedModelCapabilities(reasoningSupported: true, supportedReasoningEfforts: [])
        if case let .ready(stripped) = AlphaPassthrough.preparedResponsesBody(
            from: Data(#"{"model":"fixed","reasoning":{"effort":"high"},"input":"hi"}"#.utf8),
            capabilities: fixedCaps
        ) {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
            XCTAssertNil(obj["reasoning"])
        } else {
            XCTFail("expected fixed-reasoning effort to be stripped cleanly")
        }
        XCTAssertEqual(
            AlphaPassthrough.preparedResponsesBody(
                from: Data(#"{"model":"fixed","reasoning":"high","input":"hi"}"#.utf8),
                capabilities: fixedCaps
            ),
            .invalid
        )
        XCTAssertEqual(
            AlphaPassthrough.preparedResponsesBody(
                from: Data(#"{"model":"fixed","reasoning":null,"input":"hi"}"#.utf8),
                capabilities: fixedCaps
            ),
            .ready(Data(#"{"model":"fixed","reasoning":null,"input":"hi"}"#.utf8))
        )

        // 3. End-to-end ProxyServer test for Responses-native OpenCode Proxy models.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-responses-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let zenPayload = #"""
        {
          "object": "list",
          "data": [
            {
              "id": "tinsel-alpha-free",
              "name": "Tinsel Alpha Free",
              "type": "chat",
              "recommended_api": "responses",
              "api": {"responses": {"base_url": "https://opencode.ai/inference/openai/v1"}},
              "capabilities": {"reasoning": {"supported": true, "effort": ["max"]}},
              "limit": {"context": 1048576},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "subq-savant-1.4-free",
              "name": "SubQ Savant 1.4 Free",
              "type": "chat",
              "recommended_api": "responses",
              "api": {"responses": {"base_url": "https://opencode.ai/inference/openai/v1"}},
              "capabilities": {"reasoning": {"supported": true, "default": {"type": "effort", "value": "high"}, "effort": ["low", "high", "max"]}},
              "limit": {"context": 4194304},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            },
            {
              "id": "dual-api-free",
              "name": "Dual API Free",
              "type": "chat",
              "recommended_api": "responses",
              "api": {
                "responses": {"base_url": "https://opencode.ai/inference/openai/v1"},
                "chat-completions": {"base_url": "https://opencode.ai/inference/openai/v1"}
              },
              "capabilities": {"reasoning": {"supported": true, "effort": ["low", "high"]}},
              "limit": {"context": 200000},
              "cost": {"text": {"input": {"price": 0}, "output": {"price": 0}}}
            }
          ]
        }
        """#
        let responsesBody = #"{"id":"resp_1","object":"response","status":"completed","model":"tinsel-alpha-free","output":[],"usage":{"input_tokens":19,"output_tokens":7,"total_tokens":26}}"#
        let chatBody = #"{"id":"chatcmpl_1","object":"chat.completion","model":"dual-api-free","choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":8,"completion_tokens":2,"total_tokens":10}}"#
        let dispatcherServer = PathRoutingTestHTTPServer(routes: [
            "/zen/v1/models": (.ok, zenPayload),
            "/zen/v1/responses": (.ok, responsesBody),
            "/zen/v1/chat/completions": (.ok, chatBody),
        ])
        let dispatcherURL = try await dispatcherServer.start()

        let slugCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
        let catalogCache = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: dispatcherURL.absoluteString),
            codexSlugs: slugCache
        )
        _ = await catalogCache.knownCodexSlugs()

        var mutableSettings = Settings.default
        // Include a DISABLED manual entry with the same ID as a live dispatcher model to verify
        // disabled manual declarations never strip dispatcher identity headers from the live entry.
        mutableSettings.bridgedModels = [
            BridgedModel(
                modelID: "subq-savant-1.4-free",
                baseURL: "https://example.invalid/v1",
                enabled: false,
                upstream: .responsesPassthrough
            )
        ]
        mutableSettings.openCodeProxyModelsEnabled = true
        mutableSettings.openCodeProxyFreeModelsOnly = true
        let settings = mutableSettings

        let usageRecorder = RecordingUsageSink()
        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        var config = ProxyServer.Config()
        config.dispatcherCatalog = catalogCache
        config.gatewayRoute = { .unavailable }
        let server = ProxyServer(
            config: config,
            settingsProvider: { settings },
            sink: usageRecorder,
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundProxyPort = await server.port()
        let proxyPort = try XCTUnwrap(boundProxyPort)

        var native = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        native.method = .POST
        native.headers.add(name: "Content-Type", value: "application/json")
        native.body = .bytes(ByteBuffer(string: #"{"model":"gpt-6.2-sol","input":"hi"}"#))
        let nativeResponse = try await HTTPClient.shared.execute(native, timeout: .seconds(5))
        XCTAssertEqual(nativeResponse.status, .badGateway)
        _ = try await nativeResponse.body.collect(upTo: 4_096)

        // A. tinsel-alpha-free with reasoning.effort="medium" clamps to "max" and hits /zen/v1/responses.
        var tinselReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        tinselReq.method = .POST
        tinselReq.headers.add(name: "Content-Type", value: "application/json")
        tinselReq.body = .bytes(ByteBuffer(string: #"{"model":"tinsel-alpha-free","stream":false,"reasoning":{"effort":"medium"},"input":"hi"}"#))
        let tinselResp = try await HTTPClient.shared.execute(tinselReq, timeout: .seconds(10))
        _ = try await tinselResp.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(tinselResp.status, .ok)

        // B. subq-savant-1.4-free with omitted reasoning injects default "high" and hits /zen/v1/responses.
        var subqReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        subqReq.method = .POST
        subqReq.headers.add(name: "Content-Type", value: "application/json")
        subqReq.body = .bytes(ByteBuffer(string: #"{"model":"subq-savant-1.4-free","stream":false,"input":"hi"}"#))
        let subqResp = try await HTTPClient.shared.execute(subqReq, timeout: .seconds(10))
        _ = try await subqResp.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(subqResp.status, .ok)

        // C. Invalid reasoning.effort fails closed with 400 before hitting upstream.
        var invalidReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
        invalidReq.method = .POST
        invalidReq.headers.add(name: "Content-Type", value: "application/json")
        invalidReq.body = .bytes(ByteBuffer(string: #"{"model":"subq-savant-1.4-free","stream":false,"reasoning":{"effort":"bogus"},"input":"hi"}"#))
        let invalidResp = try await HTTPClient.shared.execute(invalidReq, timeout: .seconds(10))
        XCTAssertEqual(invalidResp.status, .badRequest)

        // D. POST /v1/chat/completions for a Responses-only model fails closed with 400 unsupported_endpoint.
        var wrongPathReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/v1/chat/completions")
        wrongPathReq.method = .POST
        wrongPathReq.headers.add(name: "Content-Type", value: "application/json")
        wrongPathReq.body = .bytes(ByteBuffer(string: #"{"model":"subq-savant-1.4-free","messages":[{"role":"user","content":"hi"}]}"#))
        let wrongPathResp = try await HTTPClient.shared.execute(wrongPathReq, timeout: .seconds(10))
        let wrongPathBody = String(buffer: try await wrongPathResp.body.collect(upTo: 64 * 1024))
        XCTAssertEqual(wrongPathResp.status, .badRequest)
        XCTAssertTrue(wrongPathBody.contains("unsupported_endpoint"), wrongPathBody)

        // D2. Dual-API model (recommended_api: responses + chat-completions) STILL allows /v1/chat/completions.
        var dualChatReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/v1/chat/completions")
        dualChatReq.method = .POST
        dualChatReq.headers.add(name: "Content-Type", value: "application/json")
        dualChatReq.body = .bytes(ByteBuffer(string: #"{"model":"dual-api-free","messages":[{"role":"user","content":"hi"}]}"#))
        let dualChatResp = try await HTTPClient.shared.execute(dualChatReq, timeout: .seconds(10))
        _ = try await dualChatResp.body.collect(upTo: 1024 * 1024)
        XCTAssertEqual(dualChatResp.status, .ok)

        // E. zstd-compressed Responses body decodes and clamps reasoning.effort cleanly when libzstd is present.
        let zstdFrame = Data([
            40, 181, 47, 253, 4, 88, 69, 2, 0, 146, 5, 17, 20, 160, 55, 29, 46, 24, 81, 90,
            183, 243, 181, 127, 5, 81, 53, 174, 181, 113, 255, 139, 16, 199, 57, 108, 175, 130, 56, 57,
            57, 54, 69, 6, 53, 219, 43, 33, 196, 110, 216, 194, 201, 131, 212, 53, 77, 170, 202, 161,
            109, 174, 105, 169, 201, 109, 66, 224, 6, 162, 28, 80, 170, 78, 174, 237, 210, 0, 153, 141,
            0, 249, 118, 139, 93,
        ])
        let hasZstd = ZstdRuntime.decompress(zstdFrame) != nil
        if hasZstd {
            var zstdReq = HTTPClientRequest(url: "http://127.0.0.1:\(proxyPort)/backend-api/codex/responses")
            zstdReq.method = .POST
            zstdReq.headers.add(name: "Content-Type", value: "application/json")
            zstdReq.headers.add(name: "Content-Encoding", value: "zstd")
            zstdReq.body = .bytes(ByteBuffer(data: zstdFrame))
            let zstdResp = try await HTTPClient.shared.execute(zstdReq, timeout: .seconds(10))
            _ = try await zstdResp.body.collect(upTo: 1024 * 1024)
            XCTAssertEqual(zstdResp.status, .ok)
        }

        let expectedPostCount = hasZstd ? 4 : 3
        let usages = await usageRecorder.waitForSamples(count: expectedPostCount, timeout: .seconds(5))
        XCTAssertEqual(usages.count, expectedPostCount)
        XCTAssertEqual(usages.first?.model, "tinsel-alpha-free")
        XCTAssertEqual(usages.first?.inputTokens, 19)
        XCTAssertEqual(usages.first?.outputTokens, 7)

        let postPaths = dispatcherServer.recordedPaths().filter { $0 != "/zen/v1/models" }
        var expectedPaths = ["/zen/v1/responses", "/zen/v1/responses", "/zen/v1/chat/completions"]
        if hasZstd { expectedPaths.append("/zen/v1/responses") }
        XCTAssertEqual(postPaths, expectedPaths)

        let postHeaders = dispatcherServer.recordedPostHeaders()
        XCTAssertEqual(postHeaders.count, expectedPostCount)
        for hdrs in postHeaders {
            XCTAssertEqual(hdrs["accept-encoding"], "identity")
            XCTAssertEqual(hdrs["x-opencode-client"], "codexswap", "alternate-port dispatcher origin must still carry x-opencode-* headers")
            XCTAssertNotNil(hdrs["x-opencode-session"])
        }

        let postBodies = dispatcherServer.recordedPostBodies()
        XCTAssertEqual(postBodies.count, expectedPostCount)
        let firstJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: postBodies[0]) as? [String: Any])
        XCTAssertEqual(firstJSON["model"] as? String, "tinsel-alpha-free")
        XCTAssertEqual((firstJSON["reasoning"] as? [String: Any])?["effort"] as? String, "max")

        let secondJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: postBodies[1]) as? [String: Any])
        XCTAssertEqual(secondJSON["model"] as? String, "subq-savant-1.4-free")
        XCTAssertEqual((secondJSON["reasoning"] as? [String: Any])?["effort"] as? String, "high")

        if hasZstd {
            let fourthJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: postBodies[3]) as? [String: Any])
            XCTAssertEqual(fourthJSON["model"] as? String, "tinsel-alpha-free")
            XCTAssertEqual((fourthJSON["reasoning"] as? [String: Any])?["effort"] as? String, "max")
        }

        let diagRecords = diagnosticsLog.snapshot(component: .alpha).records
        XCTAssertTrue(diagRecords.contains { $0.operation == .request && $0.outcome == .succeeded && $0.status == 200 })

        await server.stop()
        await dispatcherServer.stop()
    }
}

private actor RecordingUsageSink: ProxyEventSink {
    private var recorded: [ProxyUsageSample] = []

    func handle(_ event: ProxyEvent) async {
        if event.kind == .usage, let sample = event.usage {
            recorded.append(sample)
        }
    }

    func samples() -> [ProxyUsageSample] { recorded }

    func waitForSamples(count: Int, timeout: Duration) async -> [ProxyUsageSample] {
        let deadline = ContinuousClock.now + timeout
        while recorded.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return recorded
    }
}

private final class PathRoutingTestHTTPServer: @unchecked Sendable {
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private let routes: [String: (HTTPResponseStatus, String)]
    private let recorder = Recorder()

    init(routes: [String: (HTTPResponseStatus, String)]) {
        self.routes = routes
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let routes = routes
        let recorder = recorder
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(Handler(routes: routes, recorder: recorder))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        let activeChannel = channel
        channel = nil
        let activeGroup = group
        group = nil
        try? await activeChannel?.close()
        try? await activeGroup?.shutdownGracefully()
    }

    func recordedPaths() -> [String] { recorder.paths() }
    func recordedPostBodies() -> [Data] { recorder.postBodies() }
    func recordedPostHeaders() -> [[String: String]] { recorder.postHeaders() }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storedPaths: [String] = []
        private var storedPostBodies: [Data] = []
        private var storedPostHeaders: [[String: String]] = []
        func add(path: String, method: HTTPMethod, headers: [String: String], body: Data) {
            lock.lock()
            storedPaths.append(path)
            if method == .POST {
                storedPostBodies.append(body)
                storedPostHeaders.append(headers)
            }
            lock.unlock()
        }
        func paths() -> [String] { lock.lock(); defer { lock.unlock() }; return storedPaths }
        func postBodies() -> [Data] { lock.lock(); defer { lock.unlock() }; return storedPostBodies }
        func postHeaders() -> [[String: String]] { lock.lock(); defer { lock.unlock() }; return storedPostHeaders }
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let routes: [String: (HTTPResponseStatus, String)]
        private let recorder: Recorder
        private var head: HTTPRequestHead?
        private var body = ByteBuffer()

        init(routes: [String: (HTTPResponseStatus, String)], recorder: Recorder) {
            self.routes = routes
            self.recorder = recorder
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let h):
                head = h
                body.clear()
            case .body(var chunk):
                body.writeBuffer(&chunk)
            case .end:
                guard let head else { return }
                let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
                var normalizedHeaders: [String: String] = [:]
                for (name, value) in head.headers {
                    normalizedHeaders[name.lowercased()] = value
                }
                recorder.add(path: path, method: head.method, headers: normalizedHeaders, body: Data(buffer: body))
                let (status, respBody) = routes[path] ?? (.notFound, #"{"error":"not_found"}"#)
                let payload = ByteBuffer(string: respBody)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: "application/json")
                headers.add(name: "Content-Length", value: String(payload.readableBytes))
                headers.add(name: "Connection", value: "close")
                context.writeAndFlush(
                    NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))),
                    promise: nil
                )
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                context.close(promise: nil)
            }
        }
    }
}

// MARK: - Minimal local HTTP server helper

private final class LocalTestHTTPServer: @unchecked Sendable {
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private let state: ServerState
    private let counter = RequestCounter()

    init(
        responseBody: String,
        status: HTTPResponseStatus = .ok,
        responseDelayNanoseconds: UInt64 = 0
    ) {
        self.state = ServerState(
            body: responseBody,
            status: status,
            delayNanoseconds: responseDelayNanoseconds
        )
    }

    func setResponseBody(_ body: String) { state.setBody(body) }
    func setStatus(_ status: HTTPResponseStatus) { state.setStatus(status) }
    func setResponseDelay(_ delayNanoseconds: UInt64) { state.setDelay(delayNanoseconds) }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let state = state
        let counter = counter
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(StaticResponseHandler(state: state, counter: counter))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        let activeChannel = channel
        channel = nil
        let activeGroup = group
        group = nil
        try? await activeChannel?.close()
        try? await activeGroup?.shutdownGracefully()
    }

    func requestCount() -> Int {
        counter.read()
    }

    private final class ServerState: @unchecked Sendable {
        private let lock = NSLock()
        private var body: String
        private var status: HTTPResponseStatus
        private var delayNanoseconds: UInt64

        init(body: String, status: HTTPResponseStatus, delayNanoseconds: UInt64) {
            self.body = body
            self.status = status
            self.delayNanoseconds = delayNanoseconds
        }

        func snapshot() -> (body: String, status: HTTPResponseStatus, delayNanoseconds: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            return (body, status, delayNanoseconds)
        }

        func setBody(_ value: String) { lock.lock(); body = value; lock.unlock() }
        func setStatus(_ value: HTTPResponseStatus) { lock.lock(); status = value; lock.unlock() }
        func setDelay(_ value: UInt64) { lock.lock(); delayNanoseconds = value; lock.unlock() }
    }

    private final class RequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        func read() -> Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private final class StaticResponseHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let state: ServerState
        private let counter: RequestCounter

        init(state: ServerState, counter: RequestCounter) {
            self.state = state
            self.counter = counter
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .end = unwrapInboundIn(data) {
                counter.increment()
                let snap = state.snapshot()
                let boundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
                let send: @Sendable () -> Void = {
                    let ctx = boundContext.value
                    guard ctx.channel.isActive else { return }
                    let payload = ByteBuffer(string: snap.body)
                    var headers = HTTPHeaders()
                    headers.add(name: "Content-Type", value: "application/json")
                    headers.add(name: "Content-Length", value: String(payload.readableBytes))
                    headers.add(name: "Connection", value: "close")
                    ctx.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: snap.status, headers: headers))),
                        promise: nil
                    )
                    ctx.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                    ctx.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                    ctx.close(promise: nil)
                }
                if snap.delayNanoseconds > 0 {
                    context.eventLoop.scheduleTask(in: .nanoseconds(Int64(snap.delayNanoseconds)), send)
                } else {
                    send()
                }
            }
        }
    }
}
