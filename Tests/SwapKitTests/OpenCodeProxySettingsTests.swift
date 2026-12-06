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
        let stripped = try XCTUnwrap(DispatcherUpstream.strippingClonedDispatcherEntries(from: input))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol", "gpt-5.6-sol"])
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

        // Never strips ALL models: if every entry is marked clone, original Data is preserved
        let allClones = try JSONSerialization.data(withJSONObject: [
            "models": [
                [
                    "slug": "only-clone",
                    "description": DispatcherUpstream.dispatcherCloneDescription,
                    DispatcherUpstream.dispatcherCloneMarkerKey: true,
                ],
            ],
        ])
        XCTAssertEqual(DispatcherUpstream.strippingClonedDispatcherEntries(from: allClones), allClones)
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
        try await supervisor.writeModelCatalog(payload)

        let written = try Data(contentsOf: dir.appendingPathComponent("models.json"))
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        let models = try XCTUnwrap(decoded["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["slug"] as? String }, ["gpt-6.2-sol"])
    }

    // MARK: - ProxyServer catalog sanitization when OpenCode Proxy is disabled

    func testProxyServerStripsStaleClonesFromCodexModelsCatalogWhenProxyDisabled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-catalog-strip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pollutedJSON = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Flagship","visibility":"list","list":null},{"slug":"big-pickle","display_name":"GPT-6.2-Sol","description":"Flagship","visibility":"list","list":true}]}"#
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
}

// MARK: - Minimal local HTTP server helper

private final class LocalTestHTTPServer: @unchecked Sendable {
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private let responseBody: String
    private let counter = RequestCounter()

    init(responseBody: String) {
        self.responseBody = responseBody
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let body = responseBody
        let counter = counter
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(StaticResponseHandler(body: body, counter: counter))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close()
        try? await group?.shutdownGracefully()
    }

    func requestCount() -> Int {
        counter.read()
    }

    private final class RequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        func read() -> Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private final class StaticResponseHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let body: String
        private let counter: RequestCounter

        init(body: String, counter: RequestCounter) {
            self.body = body
            self.counter = counter
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .end = unwrapInboundIn(data) {
                counter.increment()
                let payload = ByteBuffer(string: body)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: "application/json")
                headers.add(name: "Content-Length", value: String(payload.readableBytes))
                headers.add(name: "Connection", value: "close")
                context.writeAndFlush(
                    NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                    promise: nil
                )
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                context.close(promise: nil)
            }
        }
    }
}
