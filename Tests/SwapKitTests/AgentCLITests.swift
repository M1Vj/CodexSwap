import Foundation
import XCTest
@testable import SwapKit

final class AgentCLITests: XCTestCase {
    private enum InjectedPersistenceFailure: Error, Sendable {
        case write
    }

    func testParserRecognisesAgentStatusAndFlags() throws {
        let command = try AgentCLIParser.parse(["agent", "status", "--json"])

        XCTAssertEqual(command.operation, .status)
        XCTAssertTrue(command.options.json)
        XCTAssertFalse(command.options.confirm)
        XCTAssertFalse(command.options.dryRun)
        XCTAssertEqual(command.canonicalName, "agent status")
    }

    func testParserRecognisesTargetedWarmupAccount() throws {
        let reference = "acct-0123456789abcdef"
        let command = try AgentCLIParser.parse([
            "agent", "warmup", "account", reference, "--confirm", "--json"
        ])

        XCTAssertEqual(command.operation, .warmupAccount(reference))
        XCTAssertTrue(command.options.confirm)
        XCTAssertTrue(command.options.json)
        XCTAssertEqual(command.canonicalName, "agent warmup account")
    }

    func testParserRejectsUnknownFlagsAndMissingTargets() {
        XCTAssertThrowsError(try AgentCLIParser.parse(["agent", "status", "--wat"]))
        XCTAssertThrowsError(try AgentCLIParser.parse(["agent", "account", "switch"]))
    }

    func testWarmupDistinguishesEmptyRosterFromOptOutAndUnreadableJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        var proxyConfig = ProxyServer.Config()
        proxyConfig.port = 0
        let proxy = ProxyServer(config: proxyConfig, settingsProvider: { .default })
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let boundPort = await proxy.port()
        let port = try XCTUnwrap(boundPort)
        let loopback = URL(string: "http://127.0.0.1:\(port)")!
        let cli = AgentCLI(
            store: AccountStore(url: root.appendingPathComponent("accounts.json")),
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            warmupService: QuotaWarmupService(ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
                                              lockURL: root.appendingPathComponent("warmup.lock")),
            supportDir: root,
            runtimeURLProvider: { loopback }
        )
        let all = ["agent", "warmup", "all", "--confirm", "--json"]
        let account = ["agent", "warmup", "account", "synthetic-target", "--dry-run", "--json"]
        let empty = await cli.run(all)
        XCTAssertEqual(empty.exitCode, AgentCLIExitCode.ok.rawValue)
        guard case .object(let emptyData)? = empty.envelope.data,
              case .object(let counts)? = emptyData["counts"] else {
            return XCTFail("missing empty-roster warm-up report")
        }
        XCTAssertEqual(emptyData["status"], .string("ok"))
        XCTAssertEqual(counts["total"], .integer(0))

        let gatewaySettings = GatewaySettingsStore(url: root.appendingPathComponent("gateway-settings.json"))
        try gatewaySettings.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false))
        assertWarmupRosterUnavailable(await cli.run(all))
        assertWarmupRosterUnavailable(await cli.run(account))

        try gatewaySettings.save(EmbeddedGatewaySettings())
        let cutover = root.appendingPathComponent("Cutover", isDirectory: true)
        try FileManager.default.createDirectory(at: cutover, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let journal = cutover.appendingPathComponent("journal.json")
        try Data("{".utf8).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        assertWarmupRosterUnavailable(await cli.run(all))
        assertWarmupRosterUnavailable(await cli.run(account))
    }

    private func assertWarmupRosterUnavailable(_ result: AgentCLIResult) {
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.unavailable.rawValue)
        XCTAssertEqual(result.envelope.error?.code, "gateway_roster_unavailable")
        XCTAssertEqual(result.envelope.data, .object(["status": .string("rosterUnavailable")]))
    }

    func testGatewayAccountOwnershipIsReportedWithoutExposingCredentialIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "fixture", accountID: "ws-001-opaque",
                                   credentialAccountID: "owner-001-opaque", accessToken: "old-fixture-token"))
        try writeGatewayTestCredential(in: root, name: "fixture", accountID: "ws-001-opaque",
                                       credentialOwner: "owner-001-opaque")
        let cli = AgentCLI(store: store, settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
                           supportDir: root, runtimeURLProvider: { nil })

        let result = await cli.run(["agent", "accounts", "show", "fixture", "--json"])
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.ok.rawValue)
        guard case .object(let data)? = result.envelope.data else {
            return XCTFail("Missing account data")
        }
        XCTAssertEqual(data["credentialOwner"], .string("gateway"))
        XCTAssertEqual(data["accountIdentityRelation"], .string("distinct"))
        let json = String(decoding: result.encoded, as: UTF8.self)
        for privateValue in ["ws-001-opaque", "owner-001-opaque", "old-fixture-token", "fixture-refresh"] {
            XCTAssertFalse(json.contains(privateValue))
        }
    }

    func testRemovedAccountMutationsFailWithoutWritingLegacyStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("accounts.json")
        let store = AccountStore(url: file)
        await store.upsert(Account(alias: "fixture", accountID: "fixture-id", accessToken: "fixture-token"))
        let before = try Data(contentsOf: file)
        let cli = AgentCLI(store: store, settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
                           supportDir: root, runtimeURLProvider: { nil })

        for arguments in [
            ["account", "switch", "fixture"],
            ["account", "usage-limit", "set", "fixture", "--five-hour", "80", "--dry-run"],
            ["accounts", "remove", "fixture", "--confirm"],
            ["accounts", "reconcile", "--confirm"],
        ] {
            let result = await cli.run(["agent"] + arguments + ["--json"])
            XCTAssertEqual(result.exitCode, AgentCLIExitCode.unavailable.rawValue, arguments.joined(separator: " "))
            XCTAssertEqual(result.envelope.error?.code, "gateway_control_unsupported")
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testParserRecognisesUsageLimitShowAndSetFlags() throws {
        let reference = "acct-0123456789abcdef"
        let show = try AgentCLIParser.parse(["agent", "account", "usage-limit", "show", reference])
        XCTAssertEqual(show.operation, .accountUsageLimitShow(reference))

        let set = try AgentCLIParser.parse([
            "agent", "account", "usage-limit", "set", reference,
            "--five-hour", "80", "--weekly", "90", "--enable", "--dry-run", "--confirm"
        ])
        XCTAssertEqual(set.operation, .accountUsageLimitSet(reference, fiveHour: 80, weekly: 90, enabled: true))
        XCTAssertTrue(set.options.dryRun)
        XCTAssertTrue(set.options.confirm)
    }

    func testParserRejectsUsageLimitDuplicateUnknownAndOutOfRangeFlags() {
        XCTAssertThrowsError(try AgentCLIParser.parse([
            "agent", "account", "usage-limit", "set", "alpha",
            "--five-hour", "80", "--five-hour", "90", "--weekly", "90"
        ]))
        XCTAssertThrowsError(try AgentCLIParser.parse([
            "agent", "account", "usage-limit", "set", "alpha",
            "--five-hour", "80", "--weekly", "90", "--wat"
        ]))
        XCTAssertThrowsError(try AgentCLIParser.parse([
            "agent", "account", "usage-limit", "set", "alpha",
            "--five-hour", "0", "--weekly", "90"
        ]))
        XCTAssertThrowsError(try AgentCLIParser.parse([
            "agent", "account", "usage-limit", "set", "alpha",
            "--five-hour", "80", "--weekly", "101"
        ]))
    }

    func testEnvelopeUsesStableSchemaAndOmitsSecrets() throws {
        let envelope = AgentCLIEnvelope.success(
            command: "agent status",
            data: .object([
                "activeRef": .string("Account 1"),
                "safe": .bool(true),
            ])
        )
        let encoded = try AgentCLIJSON.encode(envelope)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(json["schemaVersion"] as? Int, 1)
        XCTAssertEqual(json["command"] as? String, "agent status")
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual((json["warnings"] as? [Any])?.isEmpty, true)
        XCTAssertTrue(json["error"] is NSNull)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("SECRET"))
    }

    func testSanitizerUsesAccountReferenceForPrivateAlias() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLISanitizer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AccountStore(url: directory.appendingPathComponent("accounts.json"))
        try writeGatewayTestCredential(in: directory, name: "fixture", accountID: "account-secret", email: "private@example.com")
        let cli = AgentCLI(
            store: store,
            settingsStore: SettingsStore(url: directory.appendingPathComponent("settings.json")),
            supportDir: directory,
            runtimeURLProvider: { nil }
        )

        let result = await cli.run(["agent", "accounts", "list", "--json"])
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.ok.rawValue)
        let text = try XCTUnwrap(String(data: result.encoded, encoding: .utf8))
        XCTAssertEqual(try accountRows(from: result.encoded).count, 1)
        XCTAssertFalse(text.contains("private@example.com"))
        XCTAssertFalse(text.contains("account-secret"))
        XCTAssertFalse(text.contains("token-secret"))
    }

    func testAccountStoreStickyHandoffSurvivesSeparateActorsAndClearStaysCleared() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLISticky-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("accounts.json")
        let liveStore = AccountStore(url: url)
        await liveStore.upsert(Account(alias: "alpha", accessToken: "secret"))
        let cliStore = AccountStore(url: url)

        let didStick = await liveStore.toggleStickyAlias("alpha")
        XCTAssertTrue(didStick)
        let handedOffSticky = await cliStore.stickyAlias()
        XCTAssertEqual(handedOffSticky, "alpha")
        _ = await cliStore.archive(alias: "alpha")

        let reloaded = AccountStore(url: url)
        let clearedSticky = await reloaded.stickyAlias()
        XCTAssertNil(clearedSticky)
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertNil(persisted["stickyAlias"] as? String)
    }

    func testSettingsStoreReloadsExternalAgentMutation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLISettings-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("settings.json")
        let liveStore = SettingsStore(url: url)
        let agentStore = SettingsStore(url: url)

        _ = try await agentStore.updatePersisting { $0.rotationStrategy = .roundRobin }
        let reloaded = await liveStore.get()
        XCTAssertEqual(reloaded.rotationStrategy, .roundRobin)
    }

    func testSettingsStoreConcurrentActorsMergeDisjointPersistedUpdates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLISettingsMerge-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("settings.json")
        let strategyStore = SettingsStore(url: url)
        let notificationStore = SettingsStore(url: url)

        // Both actors are initialized before either write. Their transactions
        // must reload under the shared lock so the second update cannot erase
        // the first actor's disjoint field.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await strategyStore.updatePersisting { $0.rotationStrategy = .roundRobin }
            }
            group.addTask {
                _ = try? await notificationStore.updatePersisting { $0.notifyOnRotate = false }
            }
        }

        let reloaded = SettingsStore(url: url)
        let merged = await reloaded.get()
        XCTAssertEqual(merged.rotationStrategy, .roundRobin)
        XCTAssertFalse(merged.notifyOnRotate)
    }

    func testSettingsSetAcceptsTypedCaseInsensitiveStrategyAndReportsPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLISettingsSet-\(UUID().uuidString)", isDirectory: true)
        let cli = AgentCLI(
            settingsStore: SettingsStore(url: directory.appendingPathComponent("settings.json")),
            supportDir: directory,
            runtimeURLProvider: { nil }
        )

        let result = await cli.run(["agent", "settings", "set", "rotationStrategy", "roundrobin", "--json"])
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.ok.rawValue)
        XCTAssertTrue(result.envelope.ok)
        guard case .object(let value)? = result.envelope.data else { return XCTFail("missing settings data") }
        XCTAssertEqual(value["persisted"], .bool(true))
        XCTAssertEqual(value["restartRequired"], .bool(false))
        XCTAssertEqual(value["value"], .string("roundRobin"))

        let telemetry = await cli.run(["agent", "settings", "set", "metadataTelemetryEnabled", "true", "--json"])
        XCTAssertEqual(telemetry.exitCode, AgentCLIExitCode.ok.rawValue)
        XCTAssertEqual(telemetry.envelope.warnings, ["restart_required_for_live_app"])
        guard case .object(let telemetryValue)? = telemetry.envelope.data else { return XCTFail("missing telemetry data") }
        XCTAssertEqual(telemetryValue["restartRequired"], .bool(true))
    }

    func testSettingsGetAndSetWarmDisabledRoutingAccounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settingsURL = directory.appendingPathComponent("settings.json")
        let cli = AgentCLI(
            settingsStore: SettingsStore(url: settingsURL),
            supportDir: directory,
            runtimeURLProvider: { nil }
        )
        let key = "warmDisabledRoutingAccounts"
        let initial = await cli.run(["agent", "settings", "get", "--json"])
        guard case .object(let payload)? = initial.envelope.data,
              case .object(let settings)? = payload["settings"] else {
            return XCTFail("missing settings data")
        }
        XCTAssertEqual(initial.exitCode, AgentCLIExitCode.ok.rawValue)
        XCTAssertEqual(settings[key], .bool(false))

        for enabled in [true, false] {
            let set = await cli.run(["agent", "settings", "set", key, String(enabled), "--json"])
            XCTAssertEqual(set.exitCode, AgentCLIExitCode.ok.rawValue)
            guard case .object(let change)? = set.envelope.data else { return XCTFail("missing settings change") }
            XCTAssertEqual(change["value"], .bool(enabled))
            XCTAssertEqual(change["persisted"], .bool(true))
            XCTAssertEqual(change["restartRequired"], .bool(false))

            let get = await cli.run(["agent", "settings", "get", key, "--json"])
            XCTAssertEqual(get.exitCode, AgentCLIExitCode.ok.rawValue)
            XCTAssertEqual(get.envelope.data, .object(["key": .string(key), "value": .bool(enabled)]))
            let persisted = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsURL))
            XCTAssertEqual(persisted.warmDisabledRoutingAccounts, enabled)
        }
    }

    private func accountRows(from data: Data) throws -> [[String: Any]] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let payload = try XCTUnwrap(root["data"] as? [String: Any])
        return try XCTUnwrap(payload["accounts"] as? [[String: Any]])
    }

    func testQuotaReportReadsGatewayUsageWithoutWritingLegacyStore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLIQuotaReportStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = AccountStore(url: directory.appendingPathComponent("accounts.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let account = Account(
            alias: "alpha",
            accountID: "alpha-id",
            accessToken: "valid-token",
            disabledUntil: ["5h": now.addingTimeInterval(-100)],
            usage: [UsageWindow(label: "5h", usedPercent: 100, windowSeconds: 18_000, resetAt: now.addingTimeInterval(3600))]
        )
        await store.upsert(account)

        try writeGatewayTestCredential(in: directory, name: "alpha", accountID: account.accountID)
        let freshWindows = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: now.addingTimeInterval(18_000))]
        let stubUsage = StubQuotaUsageForCLI(windows: freshWindows)
        let cli = AgentCLI(
            store: store,
            settingsStore: SettingsStore(url: directory.appendingPathComponent("settings.json")),
            usageService: stubUsage,
            resetService: StubQuotaResetForCLI(),
            supportDir: directory,
            runtimeURLProvider: { nil }
        )

        let result = await cli.run(["agent", "quota", "report", "--json"])
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.ok.rawValue)
        XCTAssertTrue(result.envelope.ok)

        let updated = await store.account("alpha")
        let rows = try accountRows(from: result.encoded)
        let windows = try XCTUnwrap(rows.first?["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.first?["usedPercent"] as? Int, 0)
        XCTAssertEqual(updated?.usage.first?.usedPercent, 100)
        XCTAssertEqual(updated?.disabledUntil, account.disabledUntil)
    }

    func testWarmupAccountDoesNotReportUnverifiedAttemptAsWarmed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCLIWarmupAttempt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AccountStore(url: directory.appendingPathComponent("accounts.json"))
        let account = Account(
            alias: "warm-me",
            accountID: "warm-id",
            accessToken: "valid-token",
            usage: [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: now.addingTimeInterval(18_000))]
        )
        await store.upsert(account)
        try writeGatewayTestCredential(in: directory, name: "warm-me", accountID: account.accountID)

        let runner = StubWarmupRunnerForCLI()
        let warmupService = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: directory.appendingPathComponent("warmup.json"))
        )
        var proxyConfig = ProxyServer.Config()
        proxyConfig.port = 0
        let proxy = ProxyServer(config: proxyConfig, settingsProvider: { .default })
        try await proxy.start()
        addTeardownBlock { await proxy.stop() }
        let boundPort = await proxy.port()
        let port = try XCTUnwrap(boundPort)
        let loopback = URL(string: "http://127.0.0.1:\(port)")!
        let cli = AgentCLI(
            store: store,
            settingsStore: SettingsStore(url: directory.appendingPathComponent("settings.json")),
            usageService: GatewayWarmupUsage(windows: account.usage),
            warmupService: warmupService,
            supportDir: directory,
            runtimeURLProvider: { loopback }
        )

        let listResult = await cli.run(["agent", "accounts", "list", "--json"])
        guard case .object(let listData)? = listResult.envelope.data,
              case .array(let accountsList)? = listData["accounts"],
              case .object(let firstAccount)? = accountsList.first,
              case .string(let ref)? = firstAccount["ref"] else {
            return XCTFail("missing account ref")
        }

        let result = await cli.run(["agent", "warmup", "account", ref, "--confirm", "--json"])
        XCTAssertEqual(result.exitCode, AgentCLIExitCode.ok.rawValue)
        XCTAssertTrue(result.envelope.ok)

        guard case .object(let data)? = result.envelope.data else {
            return XCTFail("missing warmup data")
        }
        XCTAssertEqual(data["accountStatus"], AgentCLIJSONValue.string("skipped"))
        guard case .object(let counts)? = data["counts"] else {
            return XCTFail("missing counts")
        }
        XCTAssertEqual(counts["warmed"], AgentCLIJSONValue.integer(0))
        XCTAssertEqual(counts["skipped"], AgentCLIJSONValue.integer(1))
        XCTAssertEqual(counts["failed"], AgentCLIJSONValue.integer(0))
    }
}

private actor StubQuotaUsageForCLI: UsageFetching {
    let windows: [UsageWindow]
    init(windows: [UsageWindow]) { self.windows = windows }
    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        windows
    }
}

private struct StubQuotaResetForCLI: QuotaResetServing {
    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: Date())
    }
    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        throw CancellationError()
    }
}

private actor StubWarmupRunnerForCLI: WarmupCommandRunning {
    func run(alias: String, proxyURL: URL) async throws {}
}
