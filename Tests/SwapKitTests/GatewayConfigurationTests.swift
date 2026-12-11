import Foundation
import XCTest
@testable import SwapKit

final class GatewayConfigurationTests: XCTestCase {
    private static let fakeHash = "$2a$10$" + String(repeating: "a", count: 53)
    private static let fakeClientKey = String(repeating: "ab", count: 32)

    func testBackwardsCompatibleDecodingOfMinimalLegacySettingsJSON() throws {
        let legacyJSON = Data(#"{"embeddedGatewayEnabled":true,"port":58433}"#.utf8)
        let decoded = try JSONDecoder().decode(EmbeddedGatewaySettings.self, from: legacyJSON)

        XCTAssertTrue(decoded.embeddedGatewayEnabled)
        XCTAssertEqual(decoded.port, 58_433)
        XCTAssertEqual(decoded.pollSeconds, GatewayConfiguration.defaultPollSeconds)
        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(decoded.routing, GatewayRoutingOptions())
        XCTAssertEqual(decoded.network, GatewayNetworkOptions())
        XCTAssertEqual(decoded.providers, GatewayProviderOptions())
        XCTAssertEqual(decoded.modelRules, GatewayModelRulesOptions())
    }

    func testLegacyEngineEnablesGatewayAndPreservesNondefaultSettings() throws {
        let json = Data("""
        {
          "schemaVersion": 1,
          "engine": "legacy",
          "embeddedGatewayEnabled": false,
          "cutoverPhase": "applied",
          "cutover": { "completed": ["engine"] },
          "port": 59222,
          "pollSeconds": 45,
          "routing": { "strategy": "weighted-round-robin", "sessionAffinity": true },
          "network": { "proxyURL": "socks5://127.0.0.1:1080", "streamBootstrapRetries": 2 },
          "providers": { "codexEnableApplyPatch": true, "claudeSessionDatePinDays": 12 },
          "modelRules": {
            "aliases": [{ "channel": "codex", "name": "fixture-model", "alias": "fixture-alias", "fork": true }],
            "excludedModels": [{ "channel": "codex", "pattern": "fixture-excluded*" }]
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(EmbeddedGatewaySettings.self, from: json)

        XCTAssertEqual(decoded, EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true,
            port: 59_222,
            pollSeconds: 45,
            routing: .init(strategy: .weightedRoundRobin, sessionAffinity: true),
            network: .init(proxyURL: "socks5://127.0.0.1:1080", streamBootstrapRetries: 2),
            providers: .init(codexEnableApplyPatch: true, claudeSessionDatePinDays: 12),
            modelRules: .init(
                aliases: [.init(channel: .codex, name: "fixture-model", alias: "fixture-alias", fork: true)],
                excludedModels: [.init(channel: .codex, pattern: "fixture-excluded*")]
            )
        ))
        let encoded = try JSONEncoder().encode(decoded)
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(persisted["schemaVersion"] as? Int, 2)
        XCTAssertNil(persisted["engine"])
        XCTAssertNil(persisted["cutover"])
    }

    func testExplicitGatewayOptOutSurvivesCurrentAndPreviousSettingsFormats() throws {
        for json in [
            #"{"schemaVersion":2,"embeddedGatewayEnabled":false}"#,
            #"{"schemaVersion":2,"engine":"gateway","embeddedGatewayEnabled":false}"#,
            #"{"engine":"gateway","embeddedGatewayEnabled":false}"#,
        ] {
            let decoded = try JSONDecoder().decode(EmbeddedGatewaySettings.self, from: Data(json.utf8))
            XCTAssertFalse(decoded.embeddedGatewayEnabled, json)
            XCTAssertEqual(decoded.schemaVersion, 2, json)
        }
    }

    func testMissingSettingsFileDefaultsToEnabledGateway() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("gateway-settings.json")

        let store = GatewaySettingsStore(url: file)
        XCTAssertTrue(try store.loadOrDefault().embeddedGatewayEnabled)
        XCTAssertEqual(try store.loadOrDefault(avoidingProxyPort: 58_433).port, 58_434)
        XCTAssertEqual(try store.loadOrDefault(avoidingProxyPort: 58_432).port, 58_433)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testLegacyCollisionShiftsPortAndPreservesOtherSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("gateway-settings.json")
        let store = GatewaySettingsStore(url: file)
        for engine in ["", #""engine":"legacy","#] {
            let raw = Data("""
                {\(engine)"embeddedGatewayEnabled":false,"port":58433,"pollSeconds":45,
                "routing":{"strategy":"weighted-round-robin","sessionAffinity":true},
                "network":{"streamBootstrapRetries":2},"providers":{"codexEnableApplyPatch":true}}
                """.utf8)
            try raw.write(to: file)
            var expected = try store.loadOrDefault()
            XCTAssertTrue(expected.embeddedGatewayEnabled)
            XCTAssertEqual(expected.routing.strategy, .weightedRoundRobin)
            XCTAssertTrue(expected.routing.sessionAffinity)
            XCTAssertEqual(expected.network.streamBootstrapRetries, 2)
            XCTAssertTrue(expected.providers.codexEnableApplyPatch)
            XCTAssertEqual(expected.pollSeconds, 45)
            expected.port = 58_434
            XCTAssertEqual(try store.loadOrDefault(avoidingProxyPort: 58_433), expected)
            XCTAssertEqual(try Data(contentsOf: file), raw)
        }
    }

    func testExplicitGatewayPortReportsConflictWithoutBeingRewritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let store = GatewaySettingsStore(url: directory.appendingPathComponent("gateway-settings.json"))
        let explicit = EmbeddedGatewaySettings(port: 58_433)
        XCTAssertTrue(explicit.conflictsWithProxyPort(58_433))
        XCTAssertFalse(explicit.conflictsWithProxyPort(58_434))
        try store.save(explicit)
        XCTAssertEqual(try store.loadOrDefault(avoidingProxyPort: 58_433), explicit)
    }

    func testOmittedPortInV2OrGatewaySettingsMovesOffCollidingFrontDoorPort() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("gateway-settings.json")
        let store = GatewaySettingsStore(url: file)

        for payload in [
            #"{"schemaVersion":2,"embeddedGatewayEnabled":true}"#,
            #"{"engine":"gateway","embeddedGatewayEnabled":true}"#,
        ] {
            try Data(payload.utf8).write(to: file)
            let loaded = try store.loadOrDefault(avoidingProxyPort: 58_433)
            XCTAssertTrue(loaded.embeddedGatewayEnabled)
            XCTAssertEqual(loaded.port, 58_434)
        }
    }

    func testRoutingNewFieldsClampSanitizeDeduplicateAndFallback() throws {
        let json = Data("""
        {
          "strategy": "weighted-round-robin",
          "forceModelPrefix": true,
          "maxRetryCredentials": 999,
          "saveCooldownStatus": true,
          "transientErrorCooldownSeconds": -99,
          "sessionAffinityRebindOnModels": [
            "  claude-fable-5-2  ",
            "CLAUDE-FABLE-5-2",
            "gpt-5.4(high)",
            "bad model with space",
            "bad\\nnewline",
            "\\u0000null",
            "",
            "   ",
            "\(String(repeating: "m", count: 161))"
          ]
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(GatewayRoutingOptions.self, from: json)
        XCTAssertEqual(decoded.strategy, .weightedRoundRobin)
        XCTAssertTrue(decoded.forceModelPrefix)
        XCTAssertEqual(decoded.maxRetryCredentials, 50)
        XCTAssertTrue(decoded.saveCooldownStatus)
        XCTAssertEqual(decoded.transientErrorCooldownSeconds, -1)
        XCTAssertEqual(decoded.sessionAffinityRebindOnModels, ["claude-fable-5-2", "gpt-5.4(high)"])

        let overflowModels = (0..<150).map { "model-\($0)" }
        let capped = GatewayRoutingOptions(
            maxRetryCredentials: -5,
            transientErrorCooldownSeconds: 99_999,
            sessionAffinityRebindOnModels: overflowModels
        )
        XCTAssertEqual(capped.maxRetryCredentials, 0)
        XCTAssertEqual(capped.transientErrorCooldownSeconds, 3600)
        XCTAssertEqual(capped.sessionAffinityRebindOnModels.count, 100)
        XCTAssertEqual(capped.sessionAffinityRebindOnModels.first, "model-0")
        XCTAssertEqual(capped.sessionAffinityRebindOnModels.last, "model-99")
    }

    func testProxyURLValidationAcceptsSafeSchemesAndRejectsUnsafeInputs() {
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL(""), "")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("http://127.0.0.1:8080"), "http://127.0.0.1:8080")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("HTTPS://PROXY.EXAMPLE.TEST:8443/"), "https://proxy.example.test:8443")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("socks5://127.0.0.1:1080"), "socks5://127.0.0.1:1080")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("socks5h://[::1]:1080"), "socks5h://[::1]:1080")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("http://127.0.0.1:1"), "http://127.0.0.1:1")
        XCTAssertEqual(GatewayNetworkOptions.validatedProxyURL("http://127.0.0.1:65535"), "http://127.0.0.1:65535")

        let invalidURLs = [
            "http://user:pass@127.0.0.1:8080",
            "socks5://user@127.0.0.1:1080",
            "http://@127.0.0.1:8080",
            "socks4://127.0.0.1:1080",
            "ftp://127.0.0.1:21",
            "file:///etc/passwd",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:8080\ninjected: true",
            "http://127.0.0.1:8080\r\n",
            "http://127.0.0.1:8080 ",
            " http://127.0.0.1:8080",
            "http://bad host:8080",
            "http://127.0.0.1:8080/path",
            "http://127.0.0.1:8080?token=secret",
            "http://127.0.0.1:8080#frag",
            "http://:8080",
            "http://-invalid:8080",
            "http://\u{0000}127.0.0.1:8080",
            "http://" + String(repeating: "a", count: 510) + ".test",
        ]
        for invalid in invalidURLs {
            XCTAssertNil(GatewayNetworkOptions.validatedProxyURL(invalid), "Expected nil for \(invalid.debugDescription)")
        }

        var network = GatewayNetworkOptions(
            proxyURL: "http://user:pass@127.0.0.1:8080",
            tlsHandshakeTimeoutSeconds: 500,
            nonstreamKeepaliveInterval: -5,
            streamKeepaliveSeconds: 500,
            streamBootstrapRetries: 99,
            responseCompressionMinBytes: 5_000_000
        )
        XCTAssertEqual(network.proxyURL, "")
        XCTAssertEqual(network.tlsHandshakeTimeoutSeconds, 120)
        XCTAssertEqual(network.nonstreamKeepaliveInterval, 0)
        XCTAssertEqual(network.streamKeepaliveSeconds, 120)
        XCTAssertEqual(network.streamBootstrapRetries, 5)
        XCTAssertEqual(network.responseCompressionMinBytes, 1_048_576)

        network.proxyURL = "http://127.0.0.1:8080\nbad: true"
        XCTAssertEqual(network.normalized().proxyURL, "")
    }

    func testProviderOptionsClampAndFallbackUnknownEnums() throws {
        let unknownEnumsJSON = Data("""
        {
          "codexWebSearchCacheTTL": "999h",
          "codexWebSearchCacheLimit": 1,
          "codexStreamBootstrapTimeout": "999s",
          "codexUpstreamRequestCompressionMinBytes": -10,
          "claudeSessionDatePinDays": 999,
          "antigravityEndpointMode": "v99",
          "antigravityTOSPauseWindow": "999d",
          "disableImageGeneration": "bogus",
          "videoResultAuthCacheTTL": "999h"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(GatewayProviderOptions.self, from: unknownEnumsJSON)
        XCTAssertEqual(decoded.codexWebSearchCacheTTL, .twentyFourHours)
        XCTAssertEqual(decoded.codexWebSearchCacheLimit, 64)
        XCTAssertEqual(decoded.codexStreamBootstrapTimeout, .unlimited)
        XCTAssertEqual(decoded.codexUpstreamRequestCompressionMinBytes, 0)
        XCTAssertEqual(decoded.claudeSessionDatePinDays, 30)
        XCTAssertEqual(decoded.antigravityEndpointMode, .v1internal)
        XCTAssertEqual(decoded.antigravityTOSPauseWindow, .disabled)
        XCTAssertEqual(decoded.disableImageGeneration, .enabled)
        XCTAssertEqual(decoded.videoResultAuthCacheTTL, .threeHours)

        let upperClamped = GatewayProviderOptions(
            codexWebSearchCacheLimit: 999_999,
            codexUpstreamRequestCompressionMinBytes: 99_999_999,
            claudeSessionDatePinDays: -5
        )
        XCTAssertEqual(upperClamped.codexWebSearchCacheLimit, 4096)
        XCTAssertEqual(upperClamped.codexUpstreamRequestCompressionMinBytes, 1_048_576)
        XCTAssertEqual(upperClamped.claudeSessionDatePinDays, 0)
    }

    func testModelRulesSanitizeDeduplicateCapAndDecodeLossily() throws {
        XCTAssertEqual(GatewayModelRulesOptions.sanitizeModelToken("  gpt-5.4  ", allowWildcard: false), "gpt-5.4")
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken("gpt-5.*", allowWildcard: false))
        XCTAssertEqual(GatewayModelRulesOptions.sanitizeModelToken("gpt-5.*", allowWildcard: true), "gpt-5.*")
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken("bad model", allowWildcard: true))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken("bad\nmodel", allowWildcard: true))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken("bad\u{0000}model", allowWildcard: true))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken("mödél", allowWildcard: true))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeModelToken(String(repeating: "a", count: 161), allowWildcard: true))

        XCTAssertEqual(GatewayModelRulesOptions.sanitizeDisplayName("  Claude Opus 5.5  "), "Claude Opus 5.5")
        XCTAssertNil(GatewayModelRulesOptions.sanitizeDisplayName("   "))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeDisplayName("Line1\nLine2"))
        XCTAssertNil(GatewayModelRulesOptions.sanitizeDisplayName(String(repeating: "d", count: 121)))

        let rules = GatewayModelRulesOptions(
            aliases: [
                .init(channel: .codex, name: " gpt-5.4 ", alias: " fast ", displayName: " Fast GPT ", fork: true, forceMapping: true),
                .init(channel: .codex, name: "GPT-5.4", alias: "FAST", displayName: "Duplicate"),
                .init(channel: .codex, name: "gpt-5-mini", alias: "FAST", displayName: "Same Alias Different Name"),
                .init(channel: .codex, name: "same-model", alias: "same-model", displayName: "Exact Match Dropped"),
                .init(channel: .codex, name: "GPT-5", alias: "gpt-5", displayName: "Case Only Allowed"),
                .init(channel: .codex, name: "gpt-5.*", alias: "wildcard-rejected"),
                .init(channel: .claude, name: "claude-opus-5", alias: "fast", displayName: "Same Alias Other Channel"),
                .init(channel: .kimiAI, name: "kimi-k2", alias: "k2", displayName: "Bad\nName"),
            ],
            excludedModels: [
                .init(channel: .codex, pattern: " gpt-5-mini* "),
                .init(channel: .codex, pattern: "GPT-5-MINI*"),
                .init(channel: .codex, pattern: "bad\npattern"),
                .init(channel: .kimiAI, pattern: "kimi-legacy-*"),
            ]
        )
        XCTAssertEqual(rules.aliases, [
            .init(channel: .codex, name: "gpt-5.4", alias: "fast", displayName: "Fast GPT", fork: true, forceMapping: true),
            .init(channel: .codex, name: "GPT-5", alias: "gpt-5", displayName: "Case Only Allowed", fork: false, forceMapping: false),
            .init(channel: .claude, name: "claude-opus-5", alias: "fast", displayName: "Same Alias Other Channel", fork: false, forceMapping: false),
            .init(channel: .kimiAI, name: "kimi-k2", alias: "k2", displayName: nil, fork: false, forceMapping: false),
        ])
        XCTAssertEqual(rules.aliases[0].id, "codex:gpt-5.4->fast")
        XCTAssertEqual(rules.aliases[3].id, "kimi-ai:kimi-k2->k2")
        XCTAssertEqual(rules.excludedModels, [
            .init(channel: .codex, pattern: "gpt-5-mini*"),
            .init(channel: .kimiAI, pattern: "kimi-legacy-*"),
        ])
        XCTAssertEqual(rules.excludedModels[0].id, "codex:gpt-5-mini*")
        XCTAssertEqual(rules.excludedModels[1].id, "kimi-ai:kimi-legacy-*")
        XCTAssertEqual(GatewayOAuthChannel.kimiAI.rawValue, "kimi-ai")

        // Cap enforcement: max 100 aliases, max 200 exclusions.
        let manyAliases = (0..<120).map {
            GatewayModelAliasRule(channel: .codex, name: "src-\($0)", alias: "dst-\($0)")
        }
        let manyExclusions = (0..<240).map {
            GatewayExcludedModelRule(channel: .claude, pattern: "excl-\($0)")
        }
        let capped = GatewayModelRulesOptions(aliases: manyAliases, excludedModels: manyExclusions)
        XCTAssertEqual(capped.aliases.count, 100)
        XCTAssertEqual(capped.excludedModels.count, 200)

        // Lossy JSON decoding ignores unknown channel without failing the whole file.
        let mixedJSON = Data("""
        {
          "aliases": [
            {"channel": "future-channel", "name": "a", "alias": "b"},
            {"channel": "codex", "name": "gpt-5.4", "alias": "g54"}
          ],
          "excludedModels": [
            {"channel": "future-channel", "pattern": "x-*"},
            {"channel": "antigravity", "pattern": "gemini-legacy-*"}
          ]
        }
        """.utf8)
        let decodedMixed = try JSONDecoder().decode(GatewayModelRulesOptions.self, from: mixedJSON)
        XCTAssertEqual(decodedMixed.aliases.map(\.id), ["codex:gpt-5.4->g54"])
        XCTAssertEqual(decodedMixed.excludedModels.map(\.id), ["antigravity:gemini-legacy-*"])
    }

    func testSettingsStoreSaveEnforces0600PermissionsAndRoundTripsAllSections() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("gateway-settings.json")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        let store = GatewaySettingsStore(url: file)
        let settings = EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true,
            port: 59_222,
            pollSeconds: 45,
            routing: GatewayRoutingOptions(
                strategy: .weightedRoundRobin,
                sessionAffinity: true,
                sessionAffinityTTL: .sixHours,
                sessionAffinitySubagents: false,
                sessionAffinityRebindOn: .quota,
                requestRetry: 4,
                maxRetryInterval: 60,
                disableCooling: true,
                forceModelPrefix: true,
                maxRetryCredentials: 6,
                saveCooldownStatus: true,
                transientErrorCooldownSeconds: 90,
                sessionAffinityRebindOnModels: ["claude-fable-5-2"]
            ),
            network: GatewayNetworkOptions(
                proxyURL: "socks5://127.0.0.1:1080",
                tlsHandshakeTimeoutSeconds: 15,
                passthroughHeaders: true,
                nonstreamKeepaliveInterval: 10,
                streamKeepaliveSeconds: 20,
                streamBootstrapRetries: 2,
                sendKeepaliveBeforeFirstToken: true,
                responseCompressionEnabled: false,
                responseCompressionMinBytes: 4096,
                kvStoreDisabled: true
            ),
            providers: GatewayProviderOptions(
                codexEnableApplyPatch: true,
                codexOptimizeMultiAgentV2: true,
                codexWebSearchCacheEnabled: true,
                codexWebSearchCacheTTL: .sixHours,
                codexWebSearchCacheLimit: 2048,
                codexStreamBootstrapBuffering: true,
                codexStreamBootstrapTimeout: .twentySeconds,
                codexModelLevelCooling: true,
                codexUpstreamRequestCompression: true,
                codexUpstreamRequestCompressionMinBytes: 2048,
                codexWebsocketCompression: false,
                codexDisableCloaking: true,
                codexOrphanDelegationCompatibility: true,
                codexResponseSteering: true,
                claudeShowCodexCommentary: true,
                claudeModelLevelCooling: true,
                claudeToolSearch: true,
                claudeServerSideFallback: true,
                claudeDisableCloakMode: true,
                claudeDisableCloakingModelList: true,
                claudeSessionDatePinDays: 14,
                claudeOAuthIncludeCreateAPIKey: false,
                antigravityCredits: false,
                antigravityEndpointMode: .v1alpha,
                antigravityConnectionPoolEnabled: true,
                antigravitySkipRefreshOnTOSViolation: true,
                antigravityTOSPauseWindow: .sixHours,
                antigravitySignatureCacheEnabled: false,
                xaiInjectXSearch: true,
                devinModelLevelCooling: true,
                disableImageGeneration: .passthrough,
                videoResultAuthCacheTTL: .twelveHours
            ),
            modelRules: GatewayModelRulesOptions(
                aliases: [
                    .init(channel: .codex, name: "gpt-5.4", alias: "codex-main", displayName: "Codex Main", fork: true, forceMapping: true),
                ],
                excludedModels: [
                    .init(channel: .claude, pattern: "claude-3-*"),
                ]
            )
        )

        try store.save(settings)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        XCTAssertEqual(permissions, 0o600)

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded, settings)
    }

    func testYAMLGenerationEscapesStringsResistsInjectionAndPreservesInvariants() throws {
        let authURL = URL(fileURLWithPath: "/tmp/codexswap \"quoted\" #comment\nline/auth")
        var network = GatewayNetworkOptions(proxyURL: "http://127.0.0.1:8080", kvStoreDisabled: true)
        network.proxyURL = "http://127.0.0.1:8080\nmanagement:\n  allow-remote: true"

        let yaml = try GatewaySupervisor.yaml(
            port: 58_433,
            auth: authURL,
            hashedKey: Self.fakeHash,
            clientKey: Self.fakeClientKey,
            routing: GatewayRoutingOptions(sessionAffinityRebindOnModels: ["claude-fable-5-2", "bad\nallow-remote: true"]),
            network: network,
            providers: GatewayProviderOptions(disableImageGeneration: .chatDisabled),
            modelRules: GatewayModelRulesOptions(
                aliases: [
                    .init(
                        channel: .antigravity,
                        name: "gemini-pro-agent",
                        alias: "gemini-3.1-pro",
                        displayName: #"Antigravity "Pro": #1 [v2]"#,
                        fork: true,
                        forceMapping: true
                    ),
                    .init(channel: .kimiAI, name: "kimi-k2", alias: "k2"),
                ],
                excludedModels: [
                    .init(channel: .codex, pattern: "gpt-5-*"),
                ]
            )
        )

        // Invalid newline-bearing proxyURL falls back to empty string.
        XCTAssertTrue(yaml.contains(#"  proxy-url: """#))
        XCTAssertTrue(yaml.contains("  kv-store:\n    disabled: true"))
        XCTAssertTrue(yaml.contains("    kimi-ai:\n      - name: \"kimi-k2\"\n        alias: \"k2\""))
        // Display name and auth path are JSON-escaped on a single line.
        XCTAssertTrue(yaml.contains(#"display-name: "Antigravity \"Pro\": #1 [v2]""#))
        XCTAssertTrue(yaml.contains(#"auth-dir: "/tmp/codexswap \"quoted\" #comment\nline/auth""#))
        XCTAssertFalse(yaml.contains("bad\nallow-remote: true"))
        XCTAssertTrue(yaml.contains("  disable-image-generation: \"chat\""))

        // Hardcoded security invariants.
        XCTAssertTrue(yaml.contains("  host: \"127.0.0.1\""))
        XCTAssertTrue(yaml.contains("  commercial-mode: true"))
        XCTAssertTrue(yaml.contains("      ws-auth: true"))
        XCTAssertTrue(yaml.contains("  allow-remote: false"))
        XCTAssertTrue(yaml.contains("  disable-control-panel: true"))
        XCTAssertTrue(yaml.contains("  disable-auto-update-panel: true"))
        XCTAssertTrue(yaml.contains("    debug: false"))
        XCTAssertTrue(yaml.contains("    logging-to-file: false"))
        XCTAssertTrue(yaml.contains("    request-log: false"))
        XCTAssertTrue(yaml.contains("    usage-statistics-enabled: false"))

        // Verify all 4 disable-image-generation YAML forms.
        for (mode, expected) in [
            (GatewayImageGenerationMode.enabled, "  disable-image-generation: false"),
            (.chatDisabled, "  disable-image-generation: \"chat\""),
            (.passthrough, "  disable-image-generation: \"passthrough\""),
            (.disabledAll, "  disable-image-generation: true"),
        ] {
            let rendered = try GatewaySupervisor.yaml(
                port: 58_433,
                auth: URL(fileURLWithPath: "/tmp/auth"),
                hashedKey: Self.fakeHash,
                clientKey: Self.fakeClientKey,
                providers: GatewayProviderOptions(disableImageGeneration: mode)
            )
            XCTAssertTrue(rendered.contains(expected), "Expected \(expected) for \(mode)")
            XCTAssertTrue(rendered.contains("  kv-store:\n    disabled: false"))
        }
    }
}
