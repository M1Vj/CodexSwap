import Darwin
import Foundation
import NIO
import NIOHTTP1
import XCTest
@testable import SwapKit

@MainActor
final class GatewaySupervisorTests: XCTestCase {
    nonisolated private static let fakeHash = "$2a$10$" + String(repeating: "a", count: 53)

    func testLegacyExternalSettingsDefaultToEnabledEmbeddedGateway() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("settings.json")
        try Data(#"{"endpoint":"https://former.example","allowsRemote":true,"pollSeconds":45}"#.utf8).write(to: file)
        let store = GatewaySettingsStore(url: file)
        let migrated = try XCTUnwrap(store.load())
        XCTAssertTrue(migrated.embeddedGatewayEnabled)
        XCTAssertEqual(migrated.port, 58_433)
        XCTAssertEqual(migrated.pollSeconds, 45)
        XCTAssertEqual(migrated.schemaVersion, 2)
        XCTAssertEqual(migrated.routing, GatewayRoutingOptions())
        XCTAssertEqual(migrated.connection.endpoint, "http://127.0.0.1:58433")
    }

    func testRoutingOptionsDecodePartialClampOutOfRangeAndRoundTripThroughStore() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("settings.json")
        let store = GatewaySettingsStore(url: file)

        let partial = Data(#"{"embeddedGatewayEnabled":true,"port":59001,"routing":{"strategy":"fill-first","requestRetry":99,"maxRetryInterval":-4}}"#.utf8)
        let decodedPartial = try JSONDecoder().decode(EmbeddedGatewaySettings.self, from: partial)
        XCTAssertEqual(decodedPartial.routing.strategy, .fillFirst)
        XCTAssertFalse(decodedPartial.routing.sessionAffinity)
        XCTAssertEqual(decodedPartial.routing.sessionAffinityTTL, .oneHour)
        XCTAssertTrue(decodedPartial.routing.sessionAffinitySubagents)
        XCTAssertEqual(decodedPartial.routing.sessionAffinityRebindOn, .any)
        XCTAssertEqual(decodedPartial.routing.requestRetry, 5)
        XCTAssertEqual(decodedPartial.routing.maxRetryInterval, 0)
        XCTAssertFalse(decodedPartial.routing.disableCooling)

        let unknownEnum = Data(#"{"strategy":"future-strategy","sessionAffinityTTL":"99h","sessionAffinityRebindOn":"future","requestRetry":-3,"maxRetryInterval":500}"#.utf8)
        let decodedFallback = try JSONDecoder().decode(GatewayRoutingOptions.self, from: unknownEnum)
        XCTAssertEqual(decodedFallback.strategy, .roundRobin)
        XCTAssertEqual(decodedFallback.sessionAffinityTTL, .oneHour)
        XCTAssertEqual(decodedFallback.sessionAffinityRebindOn, .any)
        XCTAssertEqual(decodedFallback.requestRetry, 0)
        XCTAssertEqual(decodedFallback.maxRetryInterval, 120)

        var customRouting = GatewayRoutingOptions(
            strategy: .weightedRoundRobin,
            sessionAffinity: true,
            sessionAffinityTTL: .sixHours,
            sessionAffinitySubagents: false,
            sessionAffinityRebindOn: .quota,
            requestRetry: 4,
            maxRetryInterval: 75,
            disableCooling: true
        )
        customRouting.requestRetry = 42
        customRouting.maxRetryInterval = 999
        var settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 59_111, pollSeconds: 60)
        settings.routing = customRouting
        try store.save(settings)

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.routing.strategy, .weightedRoundRobin)
        XCTAssertTrue(loaded.routing.sessionAffinity)
        XCTAssertEqual(loaded.routing.sessionAffinityTTL, .sixHours)
        XCTAssertFalse(loaded.routing.sessionAffinitySubagents)
        XCTAssertEqual(loaded.routing.sessionAffinityRebindOn, .quota)
        XCTAssertEqual(loaded.routing.requestRetry, 5)
        XCTAssertEqual(loaded.routing.maxRetryInterval, 120)
        XCTAssertTrue(loaded.routing.disableCooling)
    }

    func testRoutingChangeRegeneratesYAMLAndRestartsGateway() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()

        let initial = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port)
        await supervisor.configure(initial)
        try await eventually { await supervisor.runtime.phase == .running }
        let rawFirstPID = await supervisor.processIdentifier
        let firstPID = try XCTUnwrap(rawFirstPID)
        let configURL = directory.appendingPathComponent("config.yaml")
        let initialYAML = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(initialYAML.contains(#"strategy: "round-robin""#))
        XCTAssertTrue(initialYAML.contains("session-affinity: false"))
        XCTAssertTrue(initialYAML.contains(#"session-affinity-ttl: "1h""#))
        XCTAssertTrue(initialYAML.contains("session-affinity-subagents: true"))
        XCTAssertTrue(initialYAML.contains(#"session-affinity-rebind-on: "any""#))
        XCTAssertTrue(initialYAML.contains("request-retry: 3"))
        XCTAssertTrue(initialYAML.contains("max-retry-interval: 30"))
        XCTAssertTrue(initialYAML.contains("disable-cooling: false"))

        var updated = initial
        updated.routing = GatewayRoutingOptions(
            strategy: .weightedRoundRobin,
            sessionAffinity: true,
            sessionAffinityTTL: .twentyFourHours,
            sessionAffinitySubagents: false,
            sessionAffinityRebindOn: .never,
            requestRetry: 5,
            maxRetryInterval: 90,
            disableCooling: true
        )
        await supervisor.configure(updated)
        try await eventually {
            let pid = await supervisor.processIdentifier
            let phase = await supervisor.runtime.phase
            return phase == .running && pid != nil && pid != firstPID
        }
        XCTAssertEqual(kill(firstPID, 0), -1)

        let updatedYAML = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(updatedYAML.contains(#"strategy: "weighted-round-robin""#))
        XCTAssertTrue(updatedYAML.contains("session-affinity: true"))
        XCTAssertTrue(updatedYAML.contains(#"session-affinity-ttl: "24h""#))
        XCTAssertTrue(updatedYAML.contains("session-affinity-subagents: false"))
        XCTAssertTrue(updatedYAML.contains(#"session-affinity-rebind-on: "never""#))
        XCTAssertTrue(updatedYAML.contains("request-retry: 5"))
        XCTAssertTrue(updatedYAML.contains("max-retry-interval: 90"))
        XCTAssertTrue(updatedYAML.contains("disable-cooling: true"))
        // Security invariants remain intact.
        XCTAssertTrue(updatedYAML.contains(#"host: "127.0.0.1""#))
        XCTAssertTrue(updatedYAML.contains("allow-remote: false"))
        XCTAssertTrue(updatedYAML.contains("disable-control-panel: true"))
        XCTAssertTrue(updatedYAML.contains("disable-auto-update-panel: true"))
        XCTAssertTrue(updatedYAML.contains("logging-to-file: false"))
        XCTAssertTrue(updatedYAML.contains("request-log: false"))
        XCTAssertTrue(updatedYAML.contains("usage-statistics-enabled: false"))
    }

    func testClientAccessReturnsConfiguredLoopbackURLsAndRedactsKey() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys)
        addTeardownBlock { await supervisor.stop() }

        let initialAccess = try await supervisor.clientAccess()
        XCTAssertEqual(initialAccess.baseURL, "http://127.0.0.1:\(EmbeddedGatewaySettings.defaultPort)")
        XCTAssertEqual(initialAccess.openAIBaseURL, "http://127.0.0.1:\(EmbeddedGatewaySettings.defaultPort)/v1")
        XCTAssertEqual(initialAccess.anthropicBaseURL, "http://127.0.0.1:\(EmbeddedGatewaySettings.defaultPort)")
        XCTAssertEqual(initialAccess.geminiBaseURL, "http://127.0.0.1:\(EmbeddedGatewaySettings.defaultPort)/v1beta")
        let expectedKey = try await supervisor.embeddedClientAPIKey()
        XCTAssertEqual(initialAccess.apiKey, expectedKey)
        XCTAssertFalse(String(describing: initialAccess).contains(expectedKey))
        XCTAssertFalse(String(reflecting: initialAccess).contains(expectedKey))
        XCTAssertTrue(String(describing: initialAccess).contains("[redacted]"))

        let customPort = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: customPort))
        try await eventually { await supervisor.runtime.phase == .running }
        let runningAccess = try await supervisor.clientAccess()
        XCTAssertEqual(runningAccess.baseURL, "http://127.0.0.1:\(customPort)")
        XCTAssertEqual(runningAccess.openAIBaseURL, "http://127.0.0.1:\(customPort)/v1")
        XCTAssertEqual(runningAccess.anthropicBaseURL, "http://127.0.0.1:\(customPort)")
        XCTAssertEqual(runningAccess.geminiBaseURL, "http://127.0.0.1:\(customPort)/v1beta")
        XCTAssertEqual(runningAccess.apiKey, expectedKey)

        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 0))
        do {
            _ = try await supervisor.clientAccess()
            XCTFail("Expected invalidEndpoint for port 0")
        } catch {
            XCTAssertEqual(error as? GatewayError, .invalidEndpoint)
        }
    }

    func testListModelsFetchesSanitizesDeduplicatesSortsAndBlocksRedirects() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys)
        addTeardownBlock { await supervisor.stop() }

        do {
            _ = try await supervisor.listModels()
            XCTFail("Expected unavailable when gateway is stopped")
        } catch {
            XCTAssertEqual(error as? GatewayError, .unavailable)
        }

        let clientKey = try await supervisor.embeddedClientAPIKey()
        let overlongID = String(repeating: "x", count: 161)
        let responseBody = """
        {"object":"list","data":[
          null,
          {"id":"gpt-5.4","owned_by":"openai"},
          {"id":"claude-sonnet-5-5","owned_by":"anthropic"},
          {"id":"gpt-5.4"},
          {"id":"bare-model"},
          {"id":"bare-model","owned_by":"custom"},
          {"id":"leaked-\(clientKey)","owned_by":"openai"},
          {"id":"clean-model","owned_by":"leaked-\(clientKey)"},
          {"id":"bad\\ncontrol","owned_by":"openai"},
          {"id":"bad\\u0000null","owned_by":"openai"},
          {"id":"\(overlongID)","owned_by":"openai"},
          {"id":"bad owner newline","owned_by":"openai"},
          {"id":"gemini-2.5-pro","owned_by":"google"}
        ]}
        """

        try await withModelsStub(expectedAuth: "Bearer \(clientKey)", status: .ok, body: responseBody) { port, observedAuth in
            await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port))
            try await self.eventually { await supervisor.runtime.phase == .running }
            let models = try await supervisor.listModels()
            XCTAssertEqual(observedAuth.headers(), ["Bearer \(clientKey)"])
            XCTAssertEqual(models, [
                GatewayModelDescriptor(id: "clean-model", ownedBy: nil),
                GatewayModelDescriptor(id: "claude-sonnet-5-5", ownedBy: "anthropic"),
                GatewayModelDescriptor(id: "bare-model", ownedBy: "custom"),
                GatewayModelDescriptor(id: "gemini-2.5-pro", ownedBy: "google"),
                GatewayModelDescriptor(id: "gpt-5.4", ownedBy: "openai"),
            ])
            XCTAssertFalse(String(reflecting: models).contains(clientKey))
        }

        try await withModelsStub(expectedAuth: nil, status: .ok, body: #"{"data":[{"id":"should-not-follow"}]}"#) { destPort, destAuth in
            try await self.withModelsStub(
                expectedAuth: nil,
                status: .temporaryRedirect,
                body: "",
                location: "http://127.0.0.1:\(destPort)/v1/models"
            ) { redirectPort, _ in
                do {
                    _ = try await GatewaySupervisor.fetchModels(port: redirectPort, clientKey: clientKey)
                    XCTFail("Redirect must not be followed")
                } catch {
                    XCTAssertEqual(error as? GatewayError, .unavailable)
                }
                XCTAssertTrue(destAuth.headers().isEmpty)
            }
        }
    }

    func testGeneratedConfigUsesPrivatePathsAndSeparateClientKeyAndManagementHash() async throws {
        let directory = try temporaryDirectory().appendingPathComponent("synthetic auth # group")
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort())
        await supervisor.configure(settings)
        try await eventually { await supervisor.runtime.phase == .running }

        let config = directory.appendingPathComponent("config.yaml")
        let contents = try String(contentsOf: config, encoding: .utf8)
        let generated = try XCTUnwrap(keys.readEmbedded())
        let clientKey = try await supervisor.embeddedClientAPIKey()
        XCTAssertEqual(generated.utf8.count, 64)
        XCTAssertTrue(generated.allSatisfy(\.isHexDigit))
        XCTAssertTrue(GatewaySecret.decodeHex(clientKey) != nil && clientKey != generated)
        XCTAssertTrue(contents.contains(#"host: "127.0.0.1""#))
        XCTAssertTrue(contents.contains("port: \(settings.port)"))
        XCTAssertTrue(contents.contains("allow-remote: false"))
        XCTAssertTrue(contents.contains("request-log: false"))
        XCTAssertTrue(contents.contains("usage-statistics-enabled: false"))
        XCTAssertTrue(contents.contains("secret-key: \"\(Self.fakeHash)\""))
        XCTAssertTrue(contents.contains("access:\n  api-keys:\n    - \"\(clientKey)\""))
        XCTAssertTrue(contents.contains("ws-auth: true"))
        XCTAssertTrue(contents.contains(directory.appendingPathComponent("auth").path))
        XCTAssertEqual(try permissions(config), 0o600)
        XCTAssertEqual(try permissions(directory.appendingPathComponent("auth")), 0o700)
        XCTAssertEqual(try permissions(GatewayInstance.file(in: directory)), 0o600)
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                XCTAssertFalse(try Data(contentsOf: file).range(of: Data(generated.utf8)) != nil)
            }
        }
    }

    func testCrashBacksOffRestartsAndStopReapsTheChildWhileReusingTheKey() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys, backoff: .milliseconds(500))
        addTeardownBlock { await supervisor.stop() }
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort())
        await supervisor.configure(settings)
        try await eventually { await supervisor.runtime.phase == .running }
        let first = await supervisor.processIdentifier
        let instanceFile = GatewayInstance.file(in: directory)
        let firstInstance = try JSONDecoder().decode(GatewayInstance.self, from: Data(contentsOf: instanceFile))
        let initialKey = try await supervisor.embeddedClientAPIKey()
        let pid = try XCTUnwrap(first)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        try await eventually { await supervisor.runtime.phase == .crashed }

        let crash = await supervisor.runtime
        XCTAssertNotNil(crash.lastError)
        try await Task.sleep(for: .milliseconds(150))
        let waiting = await supervisor.processIdentifier
        XCTAssertNil(waiting, "A crashed process must back off before relaunching")
        try await eventually { await supervisor.runtime.phase == .running }
        let relaunched = await supervisor.processIdentifier
        let secondInstance = try JSONDecoder().decode(GatewayInstance.self, from: Data(contentsOf: instanceFile))
        XCTAssertNotEqual(relaunched, first)
        XCTAssertTrue(firstInstance.secret != secondInstance.secret)
        XCTAssertEqual(keys.writes, 1)
        XCTAssertEqual(keys.clientWrites, 1)

        await supervisor.stop()
        let stopped = await supervisor.runtime
        XCTAssertEqual(stopped.phase, .stopped)
        XCTAssertEqual(kill(try XCTUnwrap(relaunched), 0), -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: GatewayInstance.file(in: directory).path))

        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .running }
        XCTAssertEqual(keys.writes, 1)
        XCTAssertEqual(keys.clientWrites, 1)
        let newKey = try await supervisor.embeddedClientAPIKey()
        XCTAssertTrue(initialKey == newKey)
        await supervisor.stop()
    }

    func testMissingExecutableReportsFailureWithoutLaunchingOrGeneratingKey() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: directory.appendingPathComponent("missing"),
                                           keys: keys, initialBackoff: .milliseconds(35),
                                           diagnosticsLog: DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl")))
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .crashed }
        let initial = await supervisor.runtime
        try await Task.sleep(for: .milliseconds(120))
        let later = await supervisor.runtime
        let pid = await supervisor.processIdentifier
        XCTAssertEqual(initial, later)
        XCTAssertTrue(later.lastError?.contains("executable is missing") == true)
        XCTAssertNil(pid)
        XCTAssertEqual(keys.writes, 0)
        XCTAssertEqual(keys.clientWrites, 0)
    }

    func testConfiguredFrontDoorCollisionFailsBeforeGatewayLaunch() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory.appendingPathComponent("Gateway"), keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(port: port), proxyPort: port)

        try await eventually { await supervisor.runtime.phase == .crashed }
        let runtime = await supervisor.runtime
        let pid = await supervisor.processIdentifier
        XCTAssertTrue(runtime.lastError?.contains("front-door proxy port") == true)
        XCTAssertNil(pid)
        XCTAssertEqual(keys.writes, 0)
    }

    func testUnreadableJournalAppearingDuringBackoffPreventsGatewayRestart() async throws {
        let directory = try temporaryDirectory()
        let gateway = directory.appendingPathComponent("Gateway", isDirectory: true)
        let supervisor = try fixtureSupervisor(gateway, keys: TestGatewayKeys(), backoff: .seconds(1))
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(EmbeddedGatewaySettings(port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .running }
        let firstPID = await supervisor.processIdentifier
        XCTAssertEqual(kill(try XCTUnwrap(firstPID), SIGKILL), 0)
        try await eventually { await supervisor.runtime.phase == .crashed }

        let cutover = directory.appendingPathComponent("Cutover", isDirectory: true)
        try FileManager.default.createDirectory(at: cutover, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let journal = cutover.appendingPathComponent("journal.json")
        try Data("{".utf8).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        XCTAssertEqual(LocalProxyLifecycle.legacyJournalStatus(in: directory), .unreadable)

        try await eventually { await supervisor.runtime.phase == .stopped }
        let runtime = await supervisor.runtime
        let pid = await supervisor.processIdentifier
        XCTAssertNil(pid)
        XCTAssertEqual(runtime.lastError, LocalProxyLifecycleError.journalUnavailable.localizedDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: GatewayInstance.file(in: gateway).path))
    }

    func testConsecutiveUnreachableProbesDisableProxyTargetAndRestartWedgedChild() async throws {
        let directory = try temporaryDirectory()
        let diagnosticsDirectory = try temporaryDirectory()
        let diagnosticsURL = diagnosticsDirectory.appendingPathComponent("diagnostics.jsonl")
        let diagnostics = DiagnosticsLog(url: diagnosticsURL)
        let keys = TestGatewayKeys()
        let probe = TestGatewayProbe(fallback: GatewaySnapshot(status: .reachable, version: "v8.1.8"))
        let supervisor = try fixtureSupervisor(
            directory,
            keys: keys,
            backoff: .milliseconds(100),
            probe: { _ in probe.next() },
            probeDelayOverride: .milliseconds(30),
            unhealthyProbeThreshold: 3,
            diagnosticsLog: diagnostics
        )
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port))
        try await eventually { await supervisor.runtime.phase == .running }

        let rawFirstPID = await supervisor.processIdentifier
        let firstPID = try XCTUnwrap(rawFirstPID)
        let initialTarget = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(initialTarget.port, port)

        probe.setFallback(GatewaySnapshot(status: .unreachable))
        try await eventually {
            let records = diagnostics.snapshot(limit: 100, component: .proxy).records
            return records.contains { $0.operation == .lifecycle && $0.outcome == .retrying && $0.code == .unavailable && $0.count == 3 }
        }
        try await eventually { kill(firstPID, 0) == -1 }
        do {
            _ = try await supervisor.proxyTarget(port: port)
            XCTFail("wedged or restarting gateway must not vend a proxy target")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }

        probe.setFallback(GatewaySnapshot(status: .reachable, version: "v8.1.8"))
        try await eventually {
            let pid = await supervisor.processIdentifier
            let phase = await supervisor.runtime.phase
            return phase == .running && pid != nil && pid != firstPID
        }
        let recoveredTarget = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(recoveredTarget.port, port)

        let records = diagnostics.snapshot(limit: 100, component: .proxy).records
        XCTAssertTrue(records.contains { $0.operation == .lifecycle && $0.outcome == .started })
        XCTAssertTrue(records.contains { $0.operation == .lifecycle && $0.outcome == .succeeded })
        XCTAssertTrue(records.contains { $0.operation == .lifecycle && $0.outcome == .retrying && $0.level == .warning && $0.code == .unavailable && $0.count == 3 })

        let rawDiagnostics = try String(contentsOf: diagnosticsURL, encoding: .utf8)
        let managementKey = try XCTUnwrap(keys.readEmbedded())
        let clientKey = try await supervisor.embeddedClientAPIKey()
        XCTAssertFalse(rawDiagnostics.contains(managementKey))
        XCTAssertFalse(rawDiagnostics.contains(clientKey))
    }

    func testTransientUnreachableDisablesProxyTargetWithoutRestartingBelowThreshold() async throws {
        let directory = try temporaryDirectory()
        let diagnostics = DiagnosticsLog(url: try temporaryDirectory().appendingPathComponent("diagnostics.jsonl"))
        let keys = TestGatewayKeys()
        let gate = TestProbeGate()
        let probe = TestGatewayProbe(
            responses: [
                GatewaySnapshot(status: .reachable, version: "v8.1.8"),
                GatewaySnapshot(status: .unreachable),
                GatewaySnapshot(status: .unreachable),
            ],
            fallback: GatewaySnapshot(status: .reachable, version: "v8.1.8")
        )
        let supervisor = try fixtureSupervisor(
            directory,
            keys: keys,
            backoff: .milliseconds(100),
            probe: { _ in
                let index = probe.callIndex()
                if index == 2 { await gate.hold() }
                return probe.next()
            },
            probeDelayOverride: .milliseconds(25),
            unhealthyProbeThreshold: 3,
            diagnosticsLog: diagnostics
        )
        addTeardownBlock {
            await gate.release()
            await supervisor.stop()
        }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port))
        try await eventually { await supervisor.runtime.phase == .running }
        let rawFirstPID = await supervisor.processIdentifier
        let firstPID = try XCTUnwrap(rawFirstPID)

        try await eventually {
            let held = await gate.isHeld()
            let status = await supervisor.runtime.connection.status
            return held && status == .unreachable
        }
        do {
            _ = try await supervisor.proxyTarget(port: port)
            XCTFail("unreachable gateway must fail proxyTarget")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        let pidWhileUnreachable = await supervisor.processIdentifier
        XCTAssertEqual(pidWhileUnreachable, firstPID)

        await gate.release()
        try await eventually { await supervisor.runtime.connection.status == .reachable }
        let pidAfterRecovery = await supervisor.processIdentifier
        XCTAssertEqual(pidAfterRecovery, firstPID)
        let recoveredTarget = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(recoveredTarget.port, port)

        let records = diagnostics.snapshot(limit: 100, component: .proxy).records
        XCTAssertFalse(records.contains { $0.outcome == .retrying || $0.outcome == .failed })
    }

    func testFreshManualUnreachableAdvancesLongHealthyPollAndRecoversWithoutRestart() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let confirmationGate = TestProbeGate()
        let probe = TestGatewayProbe(
            responses: [
                GatewaySnapshot(status: .reachable, version: "v8.1.8"),
                GatewaySnapshot(status: .unreachable),
            ],
            fallback: GatewaySnapshot(status: .reachable, version: "v8.1.8")
        )
        let supervisor = try fixtureSupervisor(
            directory,
            keys: keys,
            probe: { _ in
                let index = probe.callIndex()
                let result = probe.next()
                if index == 2 { await confirmationGate.hold() }
                return result
            }
        )
        addTeardownBlock {
            await confirmationGate.release()
            await supervisor.stop()
        }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true, port: port, pollSeconds: 120
        ))
        try await eventually { await supervisor.runtime.connection.status == .reachable }
        let initialPID = await supervisor.processIdentifier
        let pid = try XCTUnwrap(initialPID)

        await supervisor.refreshAccounts()
        let failedStatus = await supervisor.runtime.connection.status
        XCTAssertEqual(failedStatus, .unreachable)
        try await eventually { await confirmationGate.isHeld() }
        do {
            _ = try await supervisor.proxyTarget(port: port)
            XCTFail("Routing must remain closed until the confirmation succeeds")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }

        await confirmationGate.release()
        try await eventually { await supervisor.runtime.connection.status == .reachable }
        let recoveredPID = await supervisor.processIdentifier
        XCTAssertEqual(recoveredPID, pid)
        let target = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(target.port, port)
    }

    func testCancelledManualRefreshDoesNotCloseHealthyRouting() async throws {
        let directory = try temporaryDirectory()
        let gate = TestProbeGate()
        let probe = TestGatewayProbe(
            responses: [
                GatewaySnapshot(status: .reachable, version: "v8.1.8"),
                GatewaySnapshot(status: .unreachable),
            ],
            fallback: GatewaySnapshot(status: .reachable, version: "v8.1.8")
        )
        let supervisor = try fixtureSupervisor(directory, keys: TestGatewayKeys(), probe: { _ in
            let index = probe.callIndex()
            let result = probe.next()
            if index == 1 { await gate.hold() }
            return result
        })
        addTeardownBlock {
            await gate.release()
            await supervisor.stop()
        }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true, port: port, pollSeconds: 120
        ))
        try await eventually { await supervisor.runtime.connection.status == .reachable }

        let manualRefresh = Task { await supervisor.refreshAccounts() }
        try await eventually { await gate.isHeld() }
        manualRefresh.cancel()
        await gate.release()
        await manualRefresh.value

        let status = await supervisor.runtime.connection.status
        XCTAssertEqual(status, .reachable)
        XCTAssertEqual(probe.callIndex(), 2)
        let target = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(target.port, port)
    }

    func testStaleRefreshUnreachableCompletingAfterNewerMonitorReachableDoesNotOverwriteOrBreakProxyTarget() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let refreshGate = TestProbeGate()
        let afterRefreshMonitorGate = TestProbeGate()
        let monitorState = TestMonitorProbeCounter()
        let supervisor = try fixtureSupervisor(
            directory,
            keys: keys,
            backoff: .milliseconds(100),
            probe: { _ in
                switch TestProbeOrigin.current {
                case .refresh:
                    await refreshGate.hold()
                    return GatewaySnapshot(status: .unreachable)
                case .monitor:
                    if await refreshGate.isHeld() {
                        let count = await monitorState.next()
                        if count == 1 {
                            return GatewaySnapshot(status: .reachable, version: "v8.1.8")
                        }
                        if count == 2 {
                            return GatewaySnapshot(status: .reachable, version: "v8.1.9-newer-monitor")
                        }
                        await afterRefreshMonitorGate.hold()
                        return GatewaySnapshot(status: .reachable, version: "v8.1.10-later-monitor")
                    }
                    return GatewaySnapshot(status: .reachable, version: "v8.1.8")
                }
            },
            probeDelayOverride: .milliseconds(25),
            unhealthyProbeThreshold: 3
        )
        addTeardownBlock {
            await refreshGate.release()
            await afterRefreshMonitorGate.release()
            await supervisor.stop()
        }
        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port))
        try await eventually { await supervisor.runtime.phase == .running }

        let refreshTask = Task {
            await TestProbeOrigin.$current.withValue(.refresh) {
                await supervisor.refreshAccounts()
            }
        }
        addTeardownBlock {
            await refreshGate.release()
            await refreshTask.value
        }

        try await eventually { await refreshGate.isHeld() }
        try await eventually {
            let version = await supervisor.runtime.connection.version
            let blocked = await afterRefreshMonitorGate.isHeld()
            return version == "v8.1.9-newer-monitor" && blocked
        }

        await refreshGate.release()
        await refreshTask.value

        let runtime = await supervisor.runtime
        XCTAssertEqual(runtime.phase, .running)
        XCTAssertEqual(runtime.connection.status, .reachable)
        XCTAssertEqual(runtime.connection.version, "v8.1.9-newer-monitor")
        XCTAssertNil(runtime.lastError)
        let target = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(target.port, port)
    }

    func testStaleMonitorUnreachableCompletingAfterNewerRefreshReachableDoesNotOverwriteOrBreakProxyTarget() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let monitorGate = TestProbeGate()
        let postTestMonitorGate = TestProbeGate()
        let monitorState = TestMonitorProbeCounter()
        let supervisor = try fixtureSupervisor(
            directory,
            keys: keys,
            backoff: .milliseconds(100),
            probe: { _ in
                switch TestProbeOrigin.current {
                case .monitor:
                    let call = await monitorState.next()
                    if call == 1 {
                        return GatewaySnapshot(status: .reachable, version: "v8.1.8")
                    }
                    if call == 2 {
                        await monitorGate.hold()
                        return GatewaySnapshot(status: .unreachable)
                    }
                    await postTestMonitorGate.hold()
                    return GatewaySnapshot(status: .reachable, version: "v8.1.10-later-monitor")
                case .refresh:
                    return GatewaySnapshot(status: .reachable, version: "v8.1.9-newer-refresh")
                }
            },
            probeDelayOverride: .milliseconds(25),
            unhealthyProbeThreshold: 1
        )
        addTeardownBlock {
            await monitorGate.release()
            await postTestMonitorGate.release()
            await supervisor.stop()
        }

        let port = try freePort()
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port))
        try await eventually { await supervisor.runtime.phase == .running }
        let rawFirstPID = await supervisor.processIdentifier
        let firstPID = try XCTUnwrap(rawFirstPID)

        try await eventually { await monitorGate.isHeld() }

        await TestProbeOrigin.$current.withValue(.refresh) {
            await supervisor.refreshAccounts()
        }
        let afterRefresh = await supervisor.runtime
        XCTAssertEqual(afterRefresh.connection.status, .reachable)
        XCTAssertEqual(afterRefresh.connection.version, "v8.1.9-newer-refresh")

        await monitorGate.release()
        try await eventually { await postTestMonitorGate.isHeld() }

        let runtime = await supervisor.runtime
        XCTAssertEqual(runtime.phase, .running)
        XCTAssertEqual(runtime.connection.status, .reachable)
        XCTAssertEqual(runtime.connection.version, "v8.1.9-newer-refresh")
        XCTAssertNil(runtime.lastError)
        let target = try await supervisor.proxyTarget(port: port)
        XCTAssertEqual(target.port, port)
        let pidAfterStaleMonitor = await supervisor.processIdentifier
        XCTAssertEqual(pidAfterStaleMonitor, firstPID)
    }

    func testConfigurationErrorAndCrashLogToDiagnostics() async throws {
        let missingDir = try temporaryDirectory()
        let diagnostics = DiagnosticsLog(url: try temporaryDirectory().appendingPathComponent("diagnostics.jsonl"))
        let missingSupervisor = GatewaySupervisor(
            dataDirectory: missingDir,
            binary: missingDir.appendingPathComponent("missing"),
            keys: TestGatewayKeys(),
            initialBackoff: .milliseconds(35),
            diagnosticsLog: diagnostics
        )
        addTeardownBlock { await missingSupervisor.stop() }
        await missingSupervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await missingSupervisor.runtime.phase == .crashed }

        let configRecords = diagnostics.snapshot(limit: 100, component: .proxy).records
        XCTAssertTrue(configRecords.contains { $0.operation == .configuration && $0.outcome == .failed && $0.level == .error && $0.code == .notFound })

        let crashDir = try temporaryDirectory()
        let crashSupervisor = try fixtureSupervisor(
            crashDir,
            keys: TestGatewayKeys(),
            backoff: .milliseconds(300),
            diagnosticsLog: diagnostics
        )
        addTeardownBlock { await crashSupervisor.stop() }
        await crashSupervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await crashSupervisor.runtime.phase == .running }
        let rawPID = await crashSupervisor.processIdentifier
        let pid = try XCTUnwrap(rawPID)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        try await eventually {
            diagnostics.snapshot(limit: 100, component: .proxy).records.contains {
                $0.operation == .lifecycle && $0.outcome == .failed && $0.level == .error && $0.code == .unavailable
            }
        }

        let crashRecords = diagnostics.snapshot(limit: 100, component: .proxy).records
        XCTAssertTrue(crashRecords.contains { $0.operation == .lifecycle && $0.outcome == .failed && $0.level == .error && $0.code == .unavailable })
    }

    func testUnreachableConfirmationUsesShortDefaultDelayInsteadOfPollSchedule() {
        var schedule = GatewayPollSchedule(interval: GatewayConfiguration.defaultPollSeconds)
        let tick = Duration.milliseconds(150)

        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: false,
                status: .unreachable,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            tick
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .reachable,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            .seconds(30)
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .unreachable,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            .seconds(2)
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .unreachable,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            .seconds(2)
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .reachable,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            .seconds(30)
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .managementKeyRejected,
                tick: tick,
                probeDelayOverride: nil,
                schedule: &schedule
            ),
            .seconds(GatewayPollSchedule.maximumDelay)
        )
        XCTAssertEqual(
            GatewaySupervisor.nextProbeDelay(
                identified: true,
                status: .unreachable,
                tick: tick,
                probeDelayOverride: .milliseconds(30),
                schedule: &schedule
            ),
            .milliseconds(30)
        )
    }

    func testImmediatePostStartupWedgeEscalatesBackoff() async throws {
        let directory = try temporaryDirectory()
        let diagnostics = DiagnosticsLog(url: try temporaryDirectory().appendingPathComponent("diagnostics.jsonl"))
        let probe = TestGatewayProbe(
            responses: [
                GatewaySnapshot(status: .reachable, version: "v8.1.8"),
                GatewaySnapshot(status: .unreachable),
                GatewaySnapshot(status: .reachable, version: "v8.1.8"),
                GatewaySnapshot(status: .unreachable),
            ],
            fallback: GatewaySnapshot(status: .reachable, version: "v8.1.8")
        )
        let supervisor = try fixtureSupervisor(
            directory,
            keys: TestGatewayKeys(),
            backoff: .milliseconds(300),
            probe: { _ in probe.next() },
            probeDelayOverride: .milliseconds(650),
            unhealthyProbeThreshold: 1,
            backoffResetWindow: .milliseconds(500),
            diagnosticsLog: diagnostics
        )
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually(timeout: .seconds(8)) {
            let phase = await supervisor.runtime.phase
            return probe.callIndex() >= 5 && phase == .running
        }

        let times = probe.timestamps()
        XCTAssertGreaterThanOrEqual(times.count, 5)
        let firstRestartGap = times[1].duration(to: times[2])
        let secondRestartGap = times[3].duration(to: times[4])
        XCTAssertGreaterThanOrEqual(firstRestartGap, .milliseconds(250))
        XCTAssertGreaterThanOrEqual(
            secondRestartGap,
            .milliseconds(550),
            "an immediate post-startup wedge must escalate backoff even when the first failure poll runs after the reset window"
        )
        let retryRecords = diagnostics.snapshot(limit: 100, component: .proxy).records.filter {
            $0.operation == .lifecycle && $0.outcome == .retrying && $0.code == .unavailable
        }
        XCTAssertEqual(retryRecords.count, 2)
    }

    func testHungThenCrashingChildEscalatesBackoff() async throws {
        let directory = try temporaryDirectory()
        let supervisor = try fixtureSupervisor(
            directory,
            keys: TestGatewayKeys(),
            backoff: .milliseconds(350),
            probe: { _ in GatewaySnapshot(status: .reachable, version: "v8.1.8") },
            probeDelayOverride: .seconds(10),
            backoffResetWindow: .milliseconds(500)
        )
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .running }
        let rawFirstPID = await supervisor.processIdentifier
        let firstPID = try XCTUnwrap(rawFirstPID)

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(kill(firstPID, SIGKILL), 0)
        try await eventually(timeout: .seconds(6)) {
            let pid = await supervisor.processIdentifier
            let phase = await supervisor.runtime.phase
            return phase == .running && pid != nil && pid != firstPID
        }
        let rawSecondPID = await supervisor.processIdentifier
        let secondPID = try XCTUnwrap(rawSecondPID)

        try await Task.sleep(for: .milliseconds(600))
        let secondKillAt = ContinuousClock.now
        XCTAssertEqual(kill(secondPID, SIGKILL), 0)
        try await eventually(timeout: .seconds(6)) {
            let pid = await supervisor.processIdentifier
            let phase = await supervisor.runtime.phase
            return phase == .running && pid != nil && pid != secondPID
        }
        let thirdStartAt = ContinuousClock.now
        XCTAssertGreaterThanOrEqual(
            secondKillAt.duration(to: thirdStartAt),
            .milliseconds(650),
            "a hung child crashing after the reset window without another healthy probe must escalate backoff"
        )
    }

    func testOnlyServerChildReceivesLaunchSecretsAndStderrRedactsThem() async throws {
        let directory = try temporaryDirectory()
        let fixture = directory.appendingPathComponent("fixture")
        let keys = TestGatewayKeys()
        let script = """
        #!/bin/sh
        if [ "$1" = hash-management-key ]; then
            [ "${CODEXSWAP_GATEWAY_INSTANCE_SECRET+x}" != x ] || exit 1
            [ "${CODEXSWAP_GATEWAY_MANAGEMENT_KEY+x}" != x ] || exit 1
            /bin/cat >/dev/null
            printf '%s\\n' '\(Self.fakeHash)'
            exit 0
        fi
        [ -n "$CODEXSWAP_GATEWAY_INSTANCE_SECRET" ] || exit 2
        [ -n "$CODEXSWAP_GATEWAY_MANAGEMENT_KEY" ] || exit 2
        printf 'launch %s\\n' "$CODEXSWAP_GATEWAY_INSTANCE_SECRET" >&2
        printf 'management %s\\n' "$CODEXSWAP_GATEWAY_MANAGEMENT_KEY" >&2
        unset CODEXSWAP_GATEWAY_INSTANCE_SECRET CODEXSWAP_GATEWAY_MANAGEMENT_KEY
        exec /bin/sleep 60
        """
        try Data(script.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let supervisor = GatewaySupervisor(
            dataDirectory: directory, binary: fixture, keys: keys,
            probe: { _ in .init(status: .reachable) },
            diagnosticsLog: DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl"))
        )
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(.init(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .running }
        let instance = try JSONDecoder().decode(GatewayInstance.self, from: Data(contentsOf: GatewayInstance.file(in: directory)))
        let key = try XCTUnwrap(keys.readEmbedded())
        let log = directory.appendingPathComponent("stderr.log")
        try await eventually {
            guard let text = try? String(contentsOf: log, encoding: .utf8) else { return false }
            return text.contains("launch [redacted]") && text.contains("management [redacted]")
        }
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(text.contains(instance.secret))
        XCTAssertFalse(text.contains(key))
        let runtime = await supervisor.runtime
        XCTAssertNil(runtime.lastError)
    }

    func testStderrRedactsSplitSecretsAndStaysCapped() throws {
        let logPath = try temporaryDirectory().appendingPathComponent("stderr.log")
        let log = try GatewayProcessLog(url: logPath, secrets: ["planted-secret"], maxBytes: 128)
        log.consume(Data("key planted-".utf8))
        log.consume(Data("secret\nAuthorization: Bearer synthetic-token\n".utf8))
        let sanitized = try String(contentsOf: logPath, encoding: .utf8)
        XCTAssertTrue(sanitized.contains("key [redacted]"))
        XCTAssertTrue(sanitized.contains("Bearer [redacted]"))
        XCTAssertFalse(sanitized.contains("planted-secret"))
        XCTAssertFalse(sanitized.contains("synthetic-token"))
        log.consume(Data(#"{"id_token":"synthetic-id-secret","refresh_token":"synthetic-refresh-secret"}"#.utf8) + Data("\n".utf8))
        log.finish()
        let tokenLine = try String(contentsOf: logPath, encoding: .utf8)
        XCTAssertFalse(tokenLine.contains("synthetic-id-secret"))
        XCTAssertFalse(tokenLine.contains("synthetic-refresh-secret"))
        log.consume(Data(String(repeating: "x", count: 256).utf8))
        log.consume(Data("\n".utf8))
        for _ in 0..<8 { log.consume(Data("another safe diagnostic line\n".utf8)) }
        log.finish()
        XCTAssertLessThanOrEqual(try Data(contentsOf: logPath).count, 128)
        XCTAssertEqual(try permissions(logPath), 0o600)
    }

    func testBuiltGatewayIntegration() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["CODEXSWAP_GATEWAY_TEST_BINARY"] else {
            throw XCTSkip("Build the gateway and set CODEXSWAP_GATEWAY_TEST_BINARY to run the SDK integration.")
        }
        let binary = URL(fileURLWithPath: binaryPath)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary.path))
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: binary, keys: keys,
                                           diagnosticsLog: DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl")))
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        let settings = EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true,
            port: port,
            routing: GatewayRoutingOptions(
                strategy: .weightedRoundRobin,
                sessionAffinity: true,
                sessionAffinityTTL: .twoHours,
                sessionAffinitySubagents: false,
                sessionAffinityRebindOn: .quota,
                requestRetry: 4,
                maxRetryInterval: 45,
                disableCooling: true
            )
        )
        let syntheticCatalog = Data(#"{"models":[{"slug":"synthetic-gateway-model"}]}"#.utf8)
        try await supervisor.writeModelCatalog(syntheticCatalog)
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) { await supervisor.runtime.phase == .running }
        let runtime = await supervisor.runtime
        XCTAssertEqual(runtime.connection.status, .reachable)
        XCTAssertEqual(runtime.connection.accounts, [])
        let version = try XCTUnwrap(runtime.connection.version)
        let key = try XCTUnwrap(keys.readEmbedded())
        let clientKey = try await supervisor.embeddedClientAPIKey()
        let config = try String(contentsOf: directory.appendingPathComponent("config.yaml"), encoding: .utf8)
        XCTAssertFalse(config.contains(key))
        XCTAssertTrue(config.contains("secret-key: \"$2"))
        XCTAssertTrue(config.contains("access:\n  api-keys:\n    - \"\(clientKey)\""))
        let pid = await supervisor.processIdentifier

        let store = GatewaySettingsStore(url: directory.appendingPathComponent("settings.json"))
        try store.save(settings)
        let monitored = await GatewayConnection.snapshot(settings: store, dataDirectory: directory, keys: keys)
        XCTAssertEqual(monitored.status, .reachable)
        let inference = try XCTUnwrap(URL(string: settings.connection.endpoint + "/v1/models"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0,
                                                   "ProxyAutoDiscoveryEnable": 0]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let credentialsRoute = "/v8/management/credentials"
        let credentials = settings.connection.endpoint + credentialsRoute
        let rawRejected = try runCurl(directory: directory, arguments: [
            "--header", "@-", "--output", "/dev/null", "--write-out", "%{http_code}", credentials,
        ], input: Data("Authorization: Bearer \(key)\n".utf8))
        XCTAssertEqual(String(decoding: rawRejected, as: UTF8.self), "401")

        let health = try XCTUnwrap(URL(string: settings.connection.endpoint + "/healthz?nonce=" + GatewaySecret.generate()))
        let (_, healthResponse) = try await session.data(from: health)
        let healthHTTP = try XCTUnwrap(healthResponse as? HTTPURLResponse)
        XCTAssertEqual(healthHTTP.statusCode, 200)
        let challenge = try XCTUnwrap(healthHTTP.value(forHTTPHeaderField: "X-CodexSwap-Challenge"))
        let signature = CLIProxyAPIClient.managementSignature(key: key, challenge: challenge, method: "GET",
                                                             target: credentialsRoute, body: Data())
        var signedRequest = URLRequest(url: try XCTUnwrap(URL(string: credentials)))
        signedRequest.setValue(challenge, forHTTPHeaderField: "X-CodexSwap-Challenge")
        signedRequest.setValue(signature, forHTTPHeaderField: "X-CodexSwap-Signature")
        let (_, firstSigned) = try await session.data(for: signedRequest)
        XCTAssertEqual((firstSigned as? HTTPURLResponse)?.statusCode, 200)
        let (_, replayed) = try await session.data(for: signedRequest)
        XCTAssertEqual((replayed as? HTTPURLResponse)?.statusCode, 401)

        let (_, deniedInference) = try await session.data(from: inference)
        XCTAssertEqual((deniedInference as? HTTPURLResponse)?.statusCode, 401)
        var inferenceRequest = URLRequest(url: inference)
        inferenceRequest.setValue("Bearer \(clientKey)", forHTTPHeaderField: "Authorization")
        let (_, allowedInference) = try await session.data(for: inferenceRequest)
        XCTAssertEqual((allowedInference as? HTTPURLResponse)?.statusCode, 200)
        let listedModels = try await supervisor.listModels()
        XCTAssertTrue(listedModels.allSatisfy { !$0.id.isEmpty && !$0.id.contains(clientKey) })
        let clientAccess = try await supervisor.clientAccess()
        XCTAssertEqual(clientAccess.openAIBaseURL, "http://127.0.0.1:\(port)/v1")
        XCTAssertEqual(clientAccess.apiKey, clientKey)

        let catalogURL = settings.connection.endpoint + "/backend-api/codex/models"
        let body = try runCurl(directory: directory, arguments: ["--fail", catalogURL])
        XCTAssertEqual(body, syntheticCatalog)
        let rejected = try runCurl(directory: directory, arguments: [
            "--header", "Host: foreign.invalid:\(port)", "--output", "/dev/null", "--write-out", "%{http_code}", catalogURL,
        ])
        XCTAssertEqual(String(decoding: rejected, as: UTF8.self), "421")

        var proxyConfig = ProxyServer.Config()
        proxyConfig.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "invalid"),
            codexSlugs: CodexCatalogSlugCache(loader: { ["gpt-5.4"] })
        )
        let proxy = ProxyServer(config: proxyConfig,
                                settingsProvider: { .default }, gatewaySupervisor: supervisor,
                                gatewaySettings: store)
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let boundProxyPort = await proxy.port()
        let proxyPort = try XCTUnwrap(boundProxyPort)
        XCTAssertFalse([58432, 8317, URL(string: DispatcherUpstream.defaultBaseURL)!.port!, port].contains(proxyPort))
        let proxyOrigin = "http://127.0.0.1:\(proxyPort)"
        let catalogPath = "/backend-api/codex/models"
        let proxiedCatalog = try runCurl(directory: directory, arguments: ["--fail", proxyOrigin + catalogPath])
        XCTAssertEqual(proxiedCatalog, syntheticCatalog)

        let responsesPath = "/backend-api/codex/responses"
        var request = URLRequest(url: URL(string: settings.connection.endpoint + responsesPath)!, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"gpt-5.4","input":"synthetic no credentials","stream":true}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(clientKey)", forHTTPHeaderField: "Authorization")
        let (directError, directResponse) = try await session.data(for: request)
        request.url = URL(string: proxyOrigin + responsesPath)!
        request.setValue("Bearer synthetic-native-auth", forHTTPHeaderField: "Authorization")
        let (relayedError, relayedResponse) = try await session.data(for: request)
        let directStatus = try XCTUnwrap((directResponse as? HTTPURLResponse)?.statusCode)
        let proxyStatus = try XCTUnwrap((relayedResponse as? HTTPURLResponse)?.statusCode)
        XCTAssertGreaterThanOrEqual(directStatus, 400)
        XCTAssertNotEqual(directStatus, 401, "the SDK should accept the gateway client key")
        XCTAssertEqual(proxyStatus, directStatus)
        XCTAssertEqual(relayedError, directError)
        XCTAssertFalse(relayedError.isEmpty)

        await proxy.stop()
        XCTAssertFalse(canConnectLoopback(port: proxyPort))
        print("Gateway smoke: proxy test port closed, catalog 200 byte-for-byte, no-credential Responses \(proxyStatus) byte-for-byte")
        session.invalidateAndCancel()
        await supervisor.stop()
        XCTAssertEqual(kill(try XCTUnwrap(pid), 0), -1)
        _ = try runCurl(directory: directory, arguments: ["--output", "/dev/null", catalogURL], expectedExit: 7)
        let afterStop = await GatewayConnection.snapshot(settings: store, dataDirectory: directory, keys: keys)
        XCTAssertEqual(afterStop.status, .unreachable)
        print("Gateway integration: 127.0.0.1:\(port), CLIProxyAPI \(version), signed credentials 200, "
              + "raw key 401, replay 401, inference 401/200, catalog matched, foreign Host 421, child reaped, port closed")
    }

    private func runCurl(directory: URL, arguments: [String], expectedExit: Int32 = 0, input: Data? = nil) throws -> Data {
        let curl = Process()
        let response = Pipe()
        let stdin = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--disable", "--noproxy", "*", "--silent", "--show-error", "--max-time", "3"] + arguments
        curl.environment = ["HOME": directory.path]
        curl.standardInput = input == nil ? FileHandle.nullDevice : stdin
        curl.standardOutput = response
        if expectedExit != 0 { curl.standardError = FileHandle.nullDevice }
        try curl.run()
        if let input {
            defer { try? stdin.fileHandleForWriting.close() }
            try stdin.fileHandleForWriting.write(contentsOf: input)
        }
        let body = response.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == expectedExit else { throw TestError.unexpectedCurlExit(curl.terminationStatus) }
        return body
    }

    func testGivenIsolatedBuiltGatewayWhenManagingAccountsThenOAuthCancelsAndFileControlsRoundTrip() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["CODEXSWAP_GATEWAY_TEST_BINARY"] else {
            throw XCTSkip("Build the gateway and set CODEXSWAP_GATEWAY_TEST_BINARY to run the SDK integration.")
        }
        guard canBindLoopback(port: 1455) else { throw XCTSkip("Codex’s registered callback port is already in use.") }
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: URL(fileURLWithPath: binaryPath), keys: keys,
                                           diagnosticsLog: DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl")))
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port)
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) { await supervisor.runtime.phase == .running }
        let pid = await supervisor.processIdentifier
        let management = try await supervisor.accountManagement()

        let codex = try XCTUnwrap(GatewayOAuthProvider.builtIn.first { $0.id == "codex" })
        let session = try await management.startOAuth(codex)
        XCTAssertEqual(session.url.scheme, "https")
        XCTAssertEqual(session.url.host(), "auth.openai.com")
        XCTAssertFalse(session.state.isEmpty)
        XCTAssertFalse(canBindLoopback(port: 1455))
        let pending = try await management.status(session)
        XCTAssertEqual(pending, "wait")
        let cancelled = try await management.cancelOAuth(session)
        XCTAssertTrue(cancelled)
        let cancelledStatus = try await management.status(session)
        XCTAssertEqual(cancelledStatus, "error")
        try await eventually { self.canBindLoopback(port: 1455) }
        print("Gateway G2 integration: Codex HTTPS URL and state validated, pending session cancelled, callback port closed")

        let callbackSession = try await management.startOAuth(codex)
        var callbackURL = try XCTUnwrap(URLComponents(string: "http://localhost:1455/auth/callback"))
        callbackURL.queryItems = [
            .init(name: "state", value: callbackSession.state), .init(name: "error", value: "access_denied"),
        ]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0,
                                                   "ProxyAutoDiscoveryEnable": 0]
        let callbackClient = URLSession(configuration: configuration)
        defer { callbackClient.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackClient.data(
            for: URLRequest(url: try XCTUnwrap(callbackURL.url), timeoutInterval: 3)
        )
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)
        try await eventually { self.canBindLoopback(port: 1455) }
        try await eventually { (try? await management.status(callbackSession)) == "error" }
        print("Gateway G2 integration: synthetic browser callback accepted by the SDK, callback port closed")

        let email = "synthetic-gateway@example.test"
        let authFile = directory.appendingPathComponent("auth/synthetic+gateway.json")
        let credential = Data(#"{"type":"codex","email":"\#(email)","access_token":"fake-access-for-g2","refresh_token":"fake-refresh-for-g2","id_token":"fake-id-for-g2","expired":"2099-01-01T00:00:00Z","last_refresh":"2026-01-01T00:00:00Z"}"#.utf8)
        try credential.write(to: authFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
        try await eventually(timeout: .seconds(8)) {
            await supervisor.refreshAccounts()
            return await supervisor.runtime.connection.accounts.contains { $0.email == email && $0.canManage }
        }
        let accounts = await supervisor.runtime.connection.accounts
        let account = try XCTUnwrap(accounts.first)
        XCTAssertEqual(account.provider, "codex")
        try await management.setDisabled(true, for: account)
        await supervisor.refreshAccounts()
        let disabled = await supervisor.runtime.connection.accounts.first?.disabled
        XCTAssertEqual(disabled, true)
        try await management.setDisabled(false, for: account)
        await supervisor.refreshAccounts()
        let enabled = await supervisor.runtime.connection.accounts.first?.disabled
        XCTAssertEqual(enabled, false)
        try await management.setPriority(7, for: account)
        try await management.setWeight(5, for: account)
        let savedCredential = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: authFile)) as? [String: Any]
        )
        XCTAssertEqual(savedCredential["priority"] as? Int, 7)
        XCTAssertEqual(savedCredential["weight"] as? Int, 5)
        await supervisor.refreshAccounts()
        let refreshedAccounts = await supervisor.runtime.connection.accounts
        let updatedAccount = try XCTUnwrap(refreshedAccounts.first)
        XCTAssertEqual(updatedAccount.priority, 7)
        XCTAssertEqual(updatedAccount.weight, 5)
        XCTAssertEqual(updatedAccount.status, "active")
        XCTAssertTrue(updatedAccount.hasAuthIndex)
        try await management.resetCooldown(for: updatedAccount)
        let removedAffinity = try await management.clearSessionAffinity(for: updatedAccount)
        XCTAssertGreaterThanOrEqual(removedAffinity, 0)
        _ = try await supervisor.listModels()
        try await management.remove(account)
        await supervisor.refreshAccounts()
        let remaining = await supervisor.runtime.connection.accounts
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authFile.path))
        let log = try String(contentsOf: directory.appendingPathComponent("stderr.log"), encoding: .utf8)
        for secret in ["fake-access-for-g2", "fake-refresh-for-g2", "fake-id-for-g2", session.state] {
            XCTAssertFalse(log.contains(secret))
        }
        await supervisor.stop()
        XCTAssertEqual(kill(try XCTUnwrap(pid), 0), -1)
        XCTAssertFalse(canConnectLoopback(port: port))
        XCTAssertTrue(canBindLoopback(port: 1455))
        print("Gateway G2 integration: isolated port \(port), synthetic credential disabled, enabled, and removed; redaction and shutdown checked")
    }

    func testRefreshModelDefinitionsThrowsUnavailableWhenStopped() async throws {
        let directory = try temporaryDirectory()
        let supervisor = try fixtureSupervisor(directory, keys: TestGatewayKeys())
        addTeardownBlock { await supervisor.stop() }
        do {
            try await supervisor.refreshModelDefinitions()
            XCTFail("Expected unavailable when gateway is stopped")
        } catch {
            XCTAssertEqual(error as? GatewayError, .unavailable)
        }
    }

    func testBuiltGatewayAcceptsCompleteV8114ConfigurationAndRefreshModelDefinitions() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["CODEXSWAP_GATEWAY_TEST_BINARY"] else {
            throw XCTSkip("Build the gateway and set CODEXSWAP_GATEWAY_TEST_BINARY to run the SDK integration.")
        }
        let binary = URL(fileURLWithPath: binaryPath)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary.path))
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(
            dataDirectory: directory,
            binary: binary,
            keys: keys,
            diagnosticsLog: DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl"))
        )
        addTeardownBlock { await supervisor.stop() }

        let port = try freePort()
        var settings = EmbeddedGatewaySettings(
            embeddedGatewayEnabled: true,
            port: port,
            routing: GatewayRoutingOptions(
                strategy: .weightedRoundRobin,
                sessionAffinity: true,
                sessionAffinityTTL: .sixHours,
                sessionAffinitySubagents: false,
                sessionAffinityRebindOn: .quota,
                requestRetry: 4,
                maxRetryInterval: 45,
                disableCooling: true,
                forceModelPrefix: true,
                maxRetryCredentials: 3,
                saveCooldownStatus: true,
                transientErrorCooldownSeconds: 120,
                sessionAffinityRebindOnModels: ["claude-fable-5-2", "gpt-5.4"]
            ),
            network: GatewayNetworkOptions(
                proxyURL: "socks5://127.0.0.1:1080",
                tlsHandshakeTimeoutSeconds: 15,
                passthroughHeaders: true,
                nonstreamKeepaliveInterval: 10,
                streamKeepaliveSeconds: 15,
                streamBootstrapRetries: 2,
                sendKeepaliveBeforeFirstToken: true,
                responseCompressionEnabled: false,
                responseCompressionMinBytes: 2048,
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
                codexUpstreamRequestCompressionMinBytes: 4096,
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
                    .init(channel: .codex, name: "gpt-5.4", alias: "codex-alias", displayName: "Codex Alias", fork: true, forceMapping: true),
                    .init(channel: .antigravity, name: "gemini-pro-agent", alias: "ag-pro", displayName: "AG Pro", fork: false, forceMapping: true),
                ],
                excludedModels: [
                    .init(channel: .codex, pattern: "gpt-5-codex-*"),
                    .init(channel: .claude, pattern: "claude-3-5-haiku-20241022"),
                ]
            )
        )

        let syntheticCatalog = Data(#"{"models":[{"slug":"synthetic-gateway-model"}]}"#.utf8)
        try await supervisor.writeModelCatalog(syntheticCatalog)
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) { await supervisor.runtime.phase == .running }

        let runtime = await supervisor.runtime
        XCTAssertEqual(runtime.connection.status, .reachable)
        let configText = try String(contentsOf: directory.appendingPathComponent("config.yaml"), encoding: .utf8)
        XCTAssertTrue(configText.contains("  kv-store:\n    disabled: true"))
        XCTAssertTrue(configText.contains("force-model-prefix: true"))
        XCTAssertTrue(configText.contains("max-retry-credentials: 3"))
        XCTAssertTrue(configText.contains("save-cooldown-status: true"))
        XCTAssertTrue(configText.contains("transient-error-cooldown-seconds: 120"))
        XCTAssertTrue(configText.contains("session-affinity-rebind-on-models:"))
        XCTAssertTrue(configText.contains(#"proxy-url: "socks5://127.0.0.1:1080""#))
        XCTAssertTrue(configText.contains("tls-handshake-timeout-seconds: 15"))
        XCTAssertTrue(configText.contains("send-keepalive-before-ft: true"))
        XCTAssertTrue(configText.contains("enable-apply-patch: true"))
        XCTAssertTrue(configText.contains("optimize-multi-agent-v2: true"))
        XCTAssertTrue(configText.contains("show-codex-commentary: true"))
        XCTAssertTrue(configText.contains("response-steering: true"))
        XCTAssertTrue(configText.contains("server-side-fallback: true"))
        XCTAssertTrue(configText.contains("inject-x-search: true"))
        XCTAssertTrue(configText.contains(#"aicode-endpoint-mode: "v1alpha""#))
        XCTAssertTrue(configText.contains(#"disable-image-generation: "passthrough""#))
        XCTAssertTrue(configText.contains("model-alias:"))
        XCTAssertTrue(configText.contains("excluded-models:"))

        // Verify /healthz returns 200 and management snapshot + /v1/models succeed with full config.
        let healthURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/healthz?nonce=" + GatewaySecret.generate()))
        let session = CLIProxyAPIClient.session(requestTimeout: 5)
        defer { session.invalidateAndCancel() }
        let (_, healthResponse) = try await session.data(from: healthURL)
        XCTAssertEqual((healthResponse as? HTTPURLResponse)?.statusCode, 200)
        _ = try await supervisor.listModels()

        let stderrText = (try? String(contentsOf: directory.appendingPathComponent("stderr.log"), encoding: .utf8)) ?? ""
        XCTAssertTrue(stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      "Expected zero stderr errors with complete v8.1.14 config, got: \(stderrText)")

        // Clear dummy proxy URL before testing refreshModelDefinitions so outbound fetch is not blocked by an unused socks5 port.
        let firstPID = await supervisor.processIdentifier
        settings.network.proxyURL = ""
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) {
            let phase = await supervisor.runtime.phase
            let pid = await supervisor.processIdentifier
            return phase == .running && pid != nil && pid != firstPID
        }
        do {
            try await supervisor.refreshModelDefinitions()
        } catch GatewayError.unavailable {
            // Offline or firewalled environments return 502 from remote catalog fetch;
            // confirm the gateway stayed healthy and still serves inference endpoints.
            let phase = await supervisor.runtime.phase
            XCTAssertEqual(phase, .running)
            _ = try await supervisor.listModels()
        }
        await supervisor.stop()
    }

    private func fixtureSupervisor(_ directory: URL, keys: TestGatewayKeys,
                                   backoff: Duration = .milliseconds(100),
                                   probe: @escaping GatewaySupervisor.Probe = { _ in GatewaySnapshot(status: .reachable, version: "v8.1.8") },
                                   probeDelayOverride: Duration? = nil,
                                   unhealthyProbeThreshold: Int = 3,
                                   backoffResetWindow: Duration = .seconds(30),
                                   diagnosticsLog: DiagnosticsLog? = nil) throws -> GatewaySupervisor {
        let fixture = directory.deletingLastPathComponent().appendingPathComponent("test-gateway-\(UUID().uuidString)")
        try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: fixture)
        addTeardownBlock { try FileManager.default.removeItem(at: fixture) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let log = diagnosticsLog ?? DiagnosticsLog(url: directory.appendingPathComponent("diagnostics.jsonl"))
        return GatewaySupervisor(dataDirectory: directory, binary: fixture, keys: keys,
                                 hash: { _, _, _ in Self.fakeHash },
                                 probe: probe,
                                 initialBackoff: backoff,
                                 probeDelayOverride: probeDelayOverride,
                                 unhealthyProbeThreshold: unhealthyProbeThreshold,
                                 backoffResetWindow: backoffResetWindow,
                                 diagnosticsLog: log)
    }

    private func eventually(timeout: Duration = .seconds(4), condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while .now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw TestError.timedOut
    }

    private func temporaryDirectory() throws -> URL {
        // Foundation's macOS temporaryDirectory can ignore an exported TMPDIR.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func permissions(_ file: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
    }

    private func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                guard Darwin.bind(fd, pointer, length) == 0, getsockname(fd, pointer, &length) == 0 else {
                    throw POSIXError(.EADDRNOTAVAIL)
                }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func canBindLoopback(port: Int) -> Bool {
        loopbackSocket(port: port) { Darwin.bind($0, $1, $2) == 0 }
    }

    private func canConnectLoopback(port: Int) -> Bool {
        loopbackSocket(port: port) { Darwin.connect($0, $1, $2) == 0 }
    }

    private func loopbackSocket(port: Int, operation: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func withModelsStub(
        expectedAuth: String?,
        status: HTTPResponseStatus,
        body: String,
        location: String? = nil,
        run: (Int, ModelsStubRecorder) async throws -> Void
    ) async throws {
        let recorder = ModelsStubRecorder()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { child in
                child.pipeline.configureHTTPServerPipeline().flatMap {
                    child.pipeline.addHandler(ModelsStubHandler(
                        expectedAuth: expectedAuth, status: status, body: body, location: location, recorder: recorder
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        do {
            let port = try XCTUnwrap(listener.localAddress?.port)
            try await run(port, recorder)
        } catch {
            try? await listener.close()
            try? await group.shutdownGracefully()
            throw error
        }
        try await listener.close()
        try await group.shutdownGracefully()
    }

    private enum TestError: Error {
        case timedOut
        case unexpectedCurlExit(Int32)
    }
}

private final class TestGatewayKeys: EmbeddedGatewayKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private var clientKey: String?
    private var saveCount = 0
    private var clientSaveCount = 0

    var writes: Int { lock.withLock { saveCount } }
    var clientWrites: Int { lock.withLock { clientSaveCount } }
    func readEmbedded() -> String? { lock.withLock { key } }
    func saveEmbedded(_ key: String) {
        lock.withLock {
            self.key = key
            saveCount += 1
        }
    }

    func readEmbeddedClient() -> String? { lock.withLock { clientKey } }
    func saveEmbeddedClient(_ key: String) -> String {
        lock.withLock {
            if let clientKey { return clientKey }
            clientKey = key
            clientSaveCount += 1
            return key
        }
    }
}

private final class TestGatewayProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [GatewaySnapshot]
    private var fallback: GatewaySnapshot
    private var count = 0
    private var callTimestamps: [ContinuousClock.Instant] = []

    init(responses: [GatewaySnapshot] = [], fallback: GatewaySnapshot) {
        self.responses = responses
        self.fallback = fallback
    }

    func callIndex() -> Int {
        lock.withLock { count }
    }

    func timestamps() -> [ContinuousClock.Instant] {
        lock.withLock { callTimestamps }
    }

    func next() -> GatewaySnapshot {
        lock.withLock {
            count += 1
            callTimestamps.append(.now)
            if !responses.isEmpty { return responses.removeFirst() }
            return fallback
        }
    }

    func setFallback(_ snapshot: GatewaySnapshot) {
        lock.withLock { fallback = snapshot }
    }
}

private actor TestProbeGate {
    private var held = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        held = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func isHeld() -> Bool { held }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private enum TestProbeOrigin {
    enum Kind: Sendable { case monitor, refresh }
    @TaskLocal static var current: Kind = .monitor
}

private actor TestMonitorProbeCounter {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

private final class ModelsStubRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var authHeaders: [String] = []

    func record(_ auth: String?) {
        guard let auth else { return }
        lock.withLock { authHeaders.append(auth) }
    }

    func headers() -> [String] { lock.withLock { authHeaders } }
}

private final class ModelsStubHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let expectedAuth: String?
    private let status: HTTPResponseStatus
    private let body: String
    private let location: String?
    private let recorder: ModelsStubRecorder
    private var request: HTTPRequestHead?

    init(expectedAuth: String?, status: HTTPResponseStatus, body: String, location: String?, recorder: ModelsStubRecorder) {
        self.expectedAuth = expectedAuth
        self.status = status
        self.body = body
        self.location = location
        self.recorder = recorder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            request = head
        case .body:
            break
        case .end:
            guard let request else { return }
            self.request = nil
            let auth = request.headers.first(name: "Authorization")
            recorder.record(auth)
            let responseStatus: HTTPResponseStatus
            let responseBody: String
            if request.method != .GET || request.uri != "/v1/models" {
                responseStatus = .notFound
                responseBody = ""
            } else if let expectedAuth, auth != expectedAuth {
                responseStatus = .unauthorized
                responseBody = ""
            } else {
                responseStatus = status
                responseBody = body
            }
            var headers = HTTPHeaders([
                ("Content-Type", "application/json"),
                ("Content-Length", String(responseBody.utf8.count)),
                ("Connection", "close"),
            ])
            if let location { headers.add(name: "Location", value: location) }
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: responseStatus, headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: responseBody)))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}
