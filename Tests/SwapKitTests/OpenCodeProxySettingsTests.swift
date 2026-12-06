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
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "strip-test", accountID: "strip-test", accessToken: "test-token"))

        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        let disabledSettings = mutableSettings
        let server = ProxyServer(store: store, config: config, settingsProvider: { disabledSettings })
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
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let server = ProxyServer(
            store: store,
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
