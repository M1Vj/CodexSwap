import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class CutoverTests: XCTestCase, @unchecked Sendable {
    func testGivenLocalServicesWhenPlanningThenStepsAndCountsAreReadOnlyAndRedacted() async throws {
        let fixture = try await fixture()
        let plan = await fixture.makeOrchestrator().run(.plan)
        XCTAssertEqual(plan.status, .planned)
        XCTAssertEqual(plan.steps, CutoverStep.allCases)
        XCTAssertEqual(plan.accounts.ready, 2)
        XCTAssertEqual(plan.accounts.skipped, 1)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journalURL.path))

        let bytes = try JSONEncoder().encode(plan)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["schemaVersion", "operation", "status", "steps", "completedSteps", "accounts"])
        XCTAssertEqual(payload["schemaVersion"] as? Int, 1)
        let json = String(decoding: bytes, as: UTF8.self)
        for privateValue in [fixture.root.path, "fixture-gateway", "fixture-access", "fixture-refresh", "example.test"] {
            XCTAssertFalse(json.contains(privateValue))
        }
    }

    func testGivenHealthyStubsWhenApplyingThenJournalTracksAllStepsAndRollbackRestoresInReverseOrder() async throws {
        let fixture = try await fixture()
        let result = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(result.status, .applied)
        XCTAssertEqual(result.completedSteps, CutoverStep.allCases)
        XCTAssertEqual(fixture.runtime.events, ["gateway:start", "gateway:stop", "disable:fixture-gateway", "bootout:fixture-gateway", "gateway:start",
                                               "settings:gateway", "engine:gateway", "disable:fixture-monitor", "bootout:fixture-monitor",
                                               "disable:fixture-proxy", "bootout:fixture-proxy", "local:start"])
        XCTAssertEqual(fixture.runtime.disabledServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.journalURL.path)[.posixPermissions] as? Int, 0o600)
        let appliedJournal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(appliedJournal.disabledServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        XCTAssertEqual(appliedJournal.stoppedServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        fixture.runtime.clearEvents()
        let repeatApply = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(repeatApply, result)
        XCTAssertEqual(fixture.runtime.events, [])

        let result2 = await fixture.makeOrchestrator().run(.rollback)
        XCTAssertEqual(result2.status, .rolledBack)
        XCTAssertEqual(result2.completedSteps, [])
        XCTAssertTrue(fixture.runtime.importedNames.isEmpty)
        XCTAssertEqual(fixture.runtime.events, ["local:stop", "enable:fixture-proxy", "bootstrap:fixture-proxy",
                                               "enable:fixture-monitor", "bootstrap:fixture-monitor",
                                               "settings:legacy", "engine:legacy", "gateway:stop",
                                               "enable:fixture-gateway", "bootstrap:fixture-gateway",
                                               "settings:legacy"])
        XCTAssertTrue(fixture.runtime.disabledServices.isEmpty)
        let journal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertTrue(journal.disabledServices.isEmpty)
        XCTAssertTrue(journal.stoppedServices.isEmpty)
        let archive = fixture.journalURL.deletingLastPathComponent().appendingPathComponent("retired-\(journal.id.uuidString)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).count, 2)
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])

        let lifecycleRecords = fixture.diagnosticsLog.snapshot().records.filter {
            $0.component == .app && $0.operation == .lifecycle
        }
        XCTAssertTrue(lifecycleRecords.contains { $0.outcome == .started })
        XCTAssertTrue(lifecycleRecords.contains { $0.outcome == .succeeded })
        XCTAssertTrue(lifecycleRecords.contains { $0.outcome == .retrying })
        XCTAssertTrue(lifecycleRecords.contains { $0.outcome == .changed })
    }

    func testGivenCredentialHealthFailureWhenApplyingThenOnlyAccountEffectsAreReversed() async throws {
        try await assertRollback(.gatewayAccounts, events: ["gateway:stop", "bootstrap:fixture-gateway"])
    }

    func testGivenRetirementHealthFailureWhenApplyingThenGatewayImportIsReversed() async throws {
        try await assertRollback(.retireExternalGateway, events: ["gateway:stop", "bootstrap:fixture-gateway"])
    }

    func testGivenCatalogFailureWhenApplyingThenLegacyListenerAndAccountSourcesAreRestored() async throws {
        try await assertRollback(.engine, events: ["engine:legacy", "gateway:stop", "bootstrap:fixture-gateway"])
    }

    func testGivenLocalReadinessFailureWhenApplyingThenBothLocalJobsAndGatewayAreRestored() async throws {
        try await assertRollback(.localProxy, events: ["local:stop", "bootstrap:fixture-proxy", "bootstrap:fixture-monitor",
                                                     "engine:legacy", "gateway:stop", "bootstrap:fixture-gateway"])
    }

    func testGivenInterruptedImportWhenNewOrchestratorAppliesThenAlreadyWrittenCredentialIsPreserved() async throws {
        let fixture = try await fixture()
        let config = try CutoverConfiguration.load(fixture.configURL)
        let codex = try fixture.importer.plan(.codexswap)
        let external = try fixture.importer.plan(.external(fixture.root.appendingPathComponent("external")))
        var journal = CutoverJournal(configuration: config, originalGateway: fixture.runtime.gatewaySettings,
                                     proxyPort: 49_152, localProxyPort: 49_155,
                                     loadedServices: fixture.runtime.liveServices.sorted(), imports: codex.cutoverEntries + external.cutoverEntries,
                                     accounts: .init(ready: 2, alreadyPresent: 0, skipped: 1, conflict: 0))
        journal.completed = [.preflight]
        journal.pending = .gatewayAccounts
        journal.importWriteStarted = true
        try CutoverFiles.prepareDirectory(fixture.journalURL.deletingLastPathComponent())
        try CutoverFiles.write(journal, to: fixture.journalURL)
        try await fixture.runtime.bootout("fixture-gateway")
        try fixture.importer.applyForCutover(codex)
        let auth = fixture.root.appendingPathComponent("Gateway/auth")
        let installed = auth.appendingPathComponent(try XCTUnwrap(codex.cutoverEntries.first?.name))
        let originalInode = try FileManager.default.attributesOfItem(atPath: installed.path)[.systemFileNumber] as? NSNumber
        fixture.runtime.clearEvents()
        XCTAssertFalse(fixture.makeOrchestrator().allowsGatewayStartup())

        let result = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(result.status, .applied)
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: installed.path)[.systemFileNumber] as? NSNumber, originalInode)
        XCTAssertFalse(fixture.runtime.events.contains("bootout:fixture-gateway"))
    }

    func testGivenGatewayOwnershipWhenLegacyRenewersAreAskedThenNoRefresherRuns() async throws {
        let fixture = try await fixture()
        let applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(applied.status, .applied)
        let store = fixture.store
        let coordin = CredentialRenewalCoordinator(store: store, standaloneRenew: { _, _, _, _ in
            XCTFail("Standalone refresh entered under gateway ownership")
            return .unavailable
        }, ownerRefresh: { _ in
            XCTFail("Owner CLI entered under gateway ownership")
            return false
        })
        var account = fixture.account
        account.credentialSource = .init(kind: .nativeAuth, path: fixture.root.appendingPathComponent("synthetic-auth.json").path)
        XCTAssertEqual(try AccountOwnership.classify(account: account, supportDirectory: fixture.root), .gateway)
        let nativeResult = await coordin.renew(account, force: true)
        XCTAssertEqual(nativeResult, .notRenewable)
        account.managedHomePath = fixture.root.appendingPathComponent("managed-home").path
        account.credentialSource = .init(kind: .managedHome, path: account.managedHomePath)
        let managedResult = await coordin.renew(account, force: true)
        XCTAssertEqual(managedResult, .notRenewable)
        let auth = fixture.root.appendingPathComponent(CodexLoginLauncher.standaloneHomesDirectoryName, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent("auth.json")
        account.managedHomePath = nil
        account.credentialSource = .init(kind: .standaloneHome, path: auth.path)
        XCTAssertTrue(StandaloneAccountRemoval.ownsCredentialSource(account, supportDirectory: fixture.root))
        let directRenewal = StandaloneCredentialRenewal(supportDirectory: fixture.root) { _ in
            XCTFail("Direct standalone refresh entered under gateway ownership")
            throw CutoverError.invalidState
        }
        let directResult = await directRenewal.renew(account, store: store, force: true)
        XCTAssertEqual(directResult, .notOwned)
        let rolledBack = await fixture.makeOrchestrator().run(.rollback)
        XCTAssertEqual(rolledBack.status, .rolledBack)
        XCTAssertNotNil(AccountOwnership.legacyRenewalLease(for: account, in: fixture.root))
    }

    func testGivenInFlightLegacyRenewalWhenApplyingThenNoCutoverSideEffectStarts() async throws {
        let fixture = try await fixture()
        let lease = try XCTUnwrap(AccountOwnership.legacyRenewalLease(for: fixture.account, in: fixture.root))
        let result = await fixture.makeOrchestrator().run(.apply)
        withExtendedLifetime(lease) {}
        XCTAssertEqual(result.failureCode, CutoverError.busy.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journalURL.path))
    }

    func testGivenInjectedLaunchdRunnerWhenInvokedThenExactCommandsAreUsed() async throws {
        let fixture = try await fixture()
        let controller = LaunchdCutoverController(uid: 502) { args in
            fixture.runtime.record(args.joined(separator: " "))
            return args.first == "print" ? 113 : 0
        }
        let loaded = try await controller.isLoaded("fixture.example")
        XCTAssertFalse(loaded)
        try await controller.disable("fixture.example")
        try await controller.bootout("fixture.example")
        try await controller.enable("fixture.example")
        try await controller.bootstrap("/fixtures/fixture.example.plist")
        XCTAssertEqual(fixture.runtime.events, [
            "print gui/502/fixture.example",
            "disable gui/502/fixture.example",
            "bootout gui/502/fixture.example",
            "enable gui/502/fixture.example",
            "bootstrap gui/502 /fixtures/fixture.example.plist",
        ])
    }

    func testGivenExistingStateOverrideWhenValidatedThenModeAndPathOwnershipAreEnforced() throws {
        let root = try directory(parent: URL(fileURLWithPath: "/tmp", isDirectory: true))
        let existing = root.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        XCTAssertNoThrow(try OpenCodeProxySupervisor.validateExistingStateDirectory(existing)) // /tmp is root-owned.
        let symlink = root.appendingPathComponent("owned-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: existing)
        if getuid() != 0 {
            XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(symlink))
        }
        XCTAssertEqual(chmod(existing.path, 0o775), 0)
        XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(existing))
        XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(root.appendingPathComponent("missing")))
    }

    func testGivenDirectoryWithRelaxedModeWhenUsingNormalSupervisorThenDefaultModeIsStillRequired() async throws {
        let root = try directory()
        let state = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        let launch = OpenCodeProxySupervisor.Launch(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [],
                                                    stateDirectoryEnvironment: "FIXTURE_STATE", statusFile: "status.json", service: "fixture")
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: launch, requiredDataDirectory: state)
        let port = try XCTUnwrap((49_260...49_290).first(where: CutoverPorts.isFree))
        do {
            try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true, port: port),
                                       cutover: .init(liveInstanceStopped: true, dataDirectory: state, port: port))
            await supervisor.stop()
            XCTFail("Regular start accepted non-0700 state")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .unsafeDataDirectory) }
    }

    func testGivenOwnerOnlyCommandMailboxWhenRequestArrivesThenItReturnsSanitizedPlan() async throws {
        let fixture = try await fixture()
        let command = CutoverCommand(supportDirectory: fixture.root, diagnosticsLog: fixture.diagnosticsLog)
        let orchestrator = fixture.makeOrchestrator()
        let relay = Task {
            for _ in 0..<20 where !Task.isCancelled {
                await command.receive { await orchestrator.run($0) }
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        let result = await command.submit(.plan, admission: .seconds(1), timeout: .seconds(2))
        relay.cancel()
        _ = await relay.result
        XCTAssertEqual(result.status, .planned)
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(result.accounts.ready, 2)
    }

    func testGivenAccountsWithISO8601DatesWhenPlanningAndApplyingThenCutoverSucceeds() async throws {
        let fixture = try await fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var dated = fixture.account
        dated.lastUsedAt = now.addingTimeInterval(-30)
        dated.lastServedByUs = now.addingTimeInterval(-15)
        dated.disabledUntil = ["5h": now.addingTimeInterval(600)]
        dated.usage = [UsageWindow(label: "5h", usedPercent: 15, windowSeconds: 18_000, resetAt: now.addingTimeInterval(3_600))]
        dated.usageStats = UsageStats(totalRequests: 2, inputTokens: 50, outputTokens: 25, updatedAt: now)
        dated.usageHistory = [WindowSample(capturedAt: now, label: "5h", usedPercent: 15, resetAt: now.addingTimeInterval(3_600))]
        let storeBytes = try JSONEncoder.codex.encode(StoreData(accounts: [dated]))
        try storeBytes.write(to: fixture.root.appendingPathComponent("accounts.json"), options: .atomic)

        let plan = await fixture.makeOrchestrator().run(.plan)
        XCTAssertEqual(plan.status, .planned)
        XCTAssertNil(plan.failureCode)
        XCTAssertEqual(plan.accounts.ready, 2)

        let applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(applied.status, .applied)
        XCTAssertNil(applied.failureCode)
    }

    func testGivenOlderJournalWithoutDisabledServicesWhenDecodingAndRollingBackThenSucceeds() async throws {
        let fixture = try await fixture()
        let config = try CutoverConfiguration.load(fixture.configURL)
        let codex = try fixture.importer.plan(.codexswap)
        let external = try fixture.importer.plan(.external(fixture.root.appendingPathComponent("external")))
        let journal = CutoverJournal(
            status: .applied,
            configuration: config,
            originalGateway: fixture.runtime.gatewaySettings,
            proxyPort: 49_152,
            localProxyPort: 49_155,
            loadedServices: ["fixture-gateway", "fixture-monitor", "fixture-proxy"],
            imports: codex.cutoverEntries + external.cutoverEntries,
            accounts: .init(ready: 2, alreadyPresent: 0, skipped: 1, conflict: 0),
            completed: CutoverStep.allCases,
            importWriteStarted: true,
            credentialsPublished: true
        )
        let encoded = try JSONEncoder().encode(journal)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "disabledServices")
        raw.removeValue(forKey: "stoppedServices")
        raw.removeValue(forKey: "phase2Baseline")
        let legacyBytes = try JSONSerialization.data(withJSONObject: raw)
        try CutoverFiles.prepareDirectory(fixture.journalURL.deletingLastPathComponent())
        try legacyBytes.write(to: fixture.journalURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.journalURL.path)

        try await fixture.runtime.bootout("fixture-gateway")
        try await fixture.runtime.bootout("fixture-monitor")
        try await fixture.runtime.bootout("fixture-proxy")
        try fixture.importer.applyForCutover(codex)
        try fixture.importer.applyForCutover(external)
        fixture.runtime.clearEvents()

        let decoded = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertTrue(decoded.disabledServices.isEmpty)
        XCTAssertTrue(decoded.stoppedServices.isEmpty)

        let rolledBack = await fixture.makeOrchestrator().run(.rollback)
        XCTAssertEqual(rolledBack.status, .rolledBack)
        XCTAssertFalse(fixture.runtime.events.contains(where: { $0.hasPrefix("enable:") }))
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
    }

    func testGivenTypedErrorsWhenClassifyingThenMapsWithoutCollapsingToUnavailable() {
        XCTAssertEqual(CutoverError.classify(GatewayImportError.sourceUnavailable), .importSourceUnavailable)
        XCTAssertEqual(CutoverError.classify(GatewayImportError.destinationUnavailable), .importDestinationUnavailable)
        XCTAssertEqual(CutoverError.classify(GatewayImportError.cutoverRequired), .invalidState)
        XCTAssertEqual(CutoverError.classify(GatewayImportError.planChanged), .sourceChanged)
        XCTAssertEqual(CutoverError.classify(GatewayImportError.writeFailed), .importWriteFailed)

        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.disabled), .localProxyUnavailable)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.launcherUnavailable), .localProxyUnavailable)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.invalidPort), .invalidConfig)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.cutoverRequired), .invalidState)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.alreadyStarted), .busy)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.unsafeDataDirectory), .localProxyUnsafeState)
        XCTAssertEqual(CutoverError.classify(OpenCodeProxyError.portUnavailable), .portUnavailable)

        XCTAssertEqual(CutoverError.classify(GatewayError.settingsUnavailable), .gatewaySettingsUnavailable)
        XCTAssertEqual(CutoverError.classify(GatewayError.invalidEndpoint), .invalidConfig)
        XCTAssertEqual(CutoverError.classify(GatewayError.accountNotFound), .credentialHealth)
        XCTAssertEqual(CutoverError.classify(GatewayError.accountConflict), .accountConflict)
        XCTAssertEqual(CutoverError.classify(GatewayError.oauthTimedOut), .timeout)
        XCTAssertEqual(CutoverError.classify(GatewayError.unavailable), .gatewayUnhealthy)

        XCTAssertEqual(CutoverError.classify(CodexModelCatalogError.binaryMissing), .catalogUnhealthy)
        XCTAssertEqual(CutoverError.classify(CodexModelCatalogError.malformedJSON), .catalogUnhealthy)
        XCTAssertEqual(CutoverError.classify(CodexModelCatalogError.emptyCatalog), .catalogUnhealthy)
        XCTAssertEqual(CutoverError.classify(CodexModelCatalogError.execution(.timeout)), .timeout)
        XCTAssertEqual(CutoverError.classify(CodexModelCatalogError.execution(.nonZeroExit(status: 1))), .catalogUnhealthy)

        XCTAssertEqual(CutoverError.classify(CodexCommandError.timeout), .timeout)
        XCTAssertEqual(CutoverError.classify(CodexCommandError.launchFailed), .catalogUnhealthy)

        let decodingError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt"))
        XCTAssertEqual(CutoverError.classify(decodingError), .unsafeJournal)
    }

    func testGivenAccountConflictsAlreadyPresentOrNoReadyAccountsWhenApplyingThenReturnsSpecificFailureCode() async throws {
        // 1) noAccountsReady: all accounts skipped (only needsLogin account, no external auth)
        let emptyFixture = try await fixture()
        try CutoverFiles.write(CutoverConfiguration.empty, to: emptyFixture.configURL)
        let pendingOnly = try JSONEncoder.codex.encode(StoreData(accounts: [Account(alias: "pending", needsLogin: true)]))
        try pendingOnly.write(to: emptyFixture.root.appendingPathComponent("accounts.json"), options: .atomic)
        let noReadyResult = await emptyFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(noReadyResult.failureCode, CutoverError.noAccountsReady.rawValue)
        XCTAssertEqual(noReadyResult.accounts.ready, 0)
        XCTAssertEqual(noReadyResult.accounts.skipped, 1)

        // 2) accountsAlreadyPresent: destination already contains identical imported credentials
        let presentFixture = try await fixture()
        let codexPlan = try presentFixture.importer.plan(.codexswap)
        try presentFixture.importer.applyForCutover(codexPlan)
        let alreadyPresentResult = await presentFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(alreadyPresentResult.failureCode, CutoverError.accountsAlreadyPresent.rawValue)
        XCTAssertEqual(alreadyPresentResult.accounts.alreadyPresent, 1)

        // 3) accountConflict: destination filename exists with differing contents
        let conflictFixture = try await fixture()
        let authDir = conflictFixture.root.appendingPathComponent("Gateway/auth", isDirectory: true)
        try FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(#"{"type":"claude","email":"other@example.test","access_token":"different-token"}"#.utf8)
            .write(to: authDir.appendingPathComponent("fixture-credential.json"))
        let conflictResult = await conflictFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(conflictResult.failureCode, CutoverError.accountConflict.rawValue)
        XCTAssertGreaterThan(conflictResult.accounts.conflict, 0)
    }

    func testGivenExpiredRequestRenamedToActiveWhenReceiveRunsThenWritesTimeoutResponseWithoutHanging() async throws {
        let fixture = try await fixture()
        let command = CutoverCommand(supportDirectory: fixture.root, diagnosticsLog: fixture.diagnosticsLog)
        let cutoverDir = CutoverFiles.directory(in: fixture.root)
        try CutoverFiles.prepareDirectory(cutoverDir)
        let id = UUID()
        let requestFile = cutoverDir.appendingPathComponent("request-\(id.uuidString).json")
        let responseFile = cutoverDir.appendingPathComponent("response-\(id.uuidString).json")
        let activeFile = cutoverDir.appendingPathComponent("active-\(id.uuidString).json")
        struct ExpiredPayload: Encodable { let operation: CutoverOperation; let expiresAt: Date }
        try CutoverFiles.write(ExpiredPayload(operation: .apply, expiresAt: Date().addingTimeInterval(-5)), to: requestFile)

        await command.receive { _ in
            fixture.runtime.record("handled-expired")
            return .busy(.apply)
        }
        XCTAssertFalse(fixture.runtime.events.contains("handled-expired"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: activeFile.path))
        let data = try XCTUnwrap(try CutoverFiles.read(responseFile))
        let reply = try JSONDecoder().decode(CutoverPlan.self, from: data)
        XCTAssertEqual(reply.operation, .apply)
        XCTAssertEqual(reply.failureCode, CutoverError.timeout.rawValue)
    }

    func testGivenNoAppRunningWhenSubmitAdmissionExpiresThenReturnsAppNotRunning() async throws {
        let fixture = try await fixture()
        let command = CutoverCommand(supportDirectory: fixture.root, diagnosticsLog: fixture.diagnosticsLog)
        let start = ContinuousClock.now
        let result = await command.submit(.apply, admission: .milliseconds(120), timeout: .seconds(5))
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(result.operation, .apply)
        XCTAssertEqual(result.failureCode, CutoverError.appNotRunning.rawValue)
        XCTAssertNil(result.failureStep)
    }

    func testGivenFailureStepWhenFormattingCommandSummaryThenPlainTextAndJSONIncludeFailureStep() throws {
        let root = try directory()
        let command = CutoverCommand(supportDirectory: root)
        let report = CutoverPlan(
            schemaVersion: 1,
            operation: .apply,
            status: .rolledBack,
            steps: CutoverStep.allCases,
            completedSteps: [],
            accounts: .init(ready: 1, alreadyPresent: 0, skipped: 0, conflict: 0),
            failureStep: .engine,
            failureCode: CutoverError.catalogUnhealthy.rawValue
        )
        let plain = command.format(report, operation: .apply, json: false)
        XCTAssertEqual(plain.exitCode, 69)
        XCTAssertTrue(plain.text.contains("Failed step: engine"))
        XCTAssertTrue(plain.text.contains("Status detail: catalogUnhealthy"))

        let jsonOut = command.format(report, operation: .apply, json: true)
        XCTAssertEqual(jsonOut.exitCode, 69)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonOut.text.utf8)) as? [String: Any])
        let error = try XCTUnwrap(envelope["error"] as? [String: Any])
        let data = try XCTUnwrap(envelope["data"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "catalogUnhealthy")
        XCTAssertTrue((error["message"] as? String)?.contains("engine") == true)
        XCTAssertEqual(data["failureStep"] as? String, "engine")
        XCTAssertEqual(data["failureCode"] as? String, "catalogUnhealthy")
    }

    func testGivenAppliedPhase1CutoverWhenLocalProxyConfiguredThenPhase2PlanAndApplyAdoptOnlyLocalProxy() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let diagLog = DiagnosticsLog(url: fixture.root.appendingPathComponent("diagnostics.jsonl"))
        let phase1Plan = await fixture.makeOrchestrator(diagnosticsLog: diagLog).run(.plan)
        XCTAssertEqual(phase1Plan.status, .planned)
        XCTAssertEqual(phase1Plan.steps, [.preflight, .gatewayAccounts, .retireExternalGateway, .engine, .finalize])

        let phase1Applied = await fixture.makeOrchestrator(diagnosticsLog: diagLog).run(.apply)
        XCTAssertEqual(phase1Applied.status, .applied)
        XCTAssertEqual(phase1Applied.completedSteps, [.preflight, .gatewayAccounts, .retireExternalGateway, .engine, .finalize])
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertNil(phase1Journal.localProxyPort)
        XCTAssertEqual(phase1Journal.stoppedServices, ["fixture-gateway"])
        XCTAssertEqual(phase1Journal.disabledServices, ["fixture-gateway"])

        // Now add local-proxy services to cutover.local.json and enable the bundled local proxy.
        let localRoles: [(String, CutoverConfiguration.Service.Role, Int?)] = [
            ("fixture-monitor", .localProxyMonitor, nil),
            ("fixture-proxy", .localProxy, nil),
        ]
        let localServices = try localRoles.map { label, role, port in
            let plist = fixture.root.appendingPathComponent(label + ".plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
            return CutoverConfiguration.Service(label: label, plistPath: plist.path, role: role, port: port)
        }
        try CutoverFiles.write(
            CutoverConfiguration(
                externalGatewayAuthDir: phase1Journal.configuration.externalGatewayAuthDir,
                externalServices: phase1Journal.configuration.externalServices + localServices,
                localProxyStateDirectory: nil
            ),
            to: fixture.configURL
        )
        fixture.runtime.setLocalProxyPort(49_155)
        fixture.runtime.clearEvents()

        let phase2Plan = await fixture.makeOrchestrator(diagnosticsLog: diagLog).run(.plan)
        XCTAssertEqual(phase2Plan.status, .planned)
        XCTAssertNil(phase2Plan.failureCode)
        XCTAssertEqual(phase2Plan.steps, [.localProxy, .finalize])
        XCTAssertEqual(phase2Plan.completedSteps, [])
        XCTAssertEqual(phase2Plan.accounts, phase1Journal.accounts)
        XCTAssertEqual(fixture.runtime.events, [])

        let rejectedEngineSwitch = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: false
        )
        XCTAssertEqual(rejectedEngineSwitch.failureCode, CutoverError.invalidState.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])

        let phase2Applied = await fixture.makeOrchestrator(diagnosticsLog: diagLog).run(
            .apply, expectedApplyLocalProxyAdoption: true
        )
        XCTAssertEqual(phase2Applied.status, .applied)
        XCTAssertNil(phase2Applied.failureCode)
        XCTAssertEqual(phase2Applied.steps, [.localProxy, .finalize])
        XCTAssertEqual(phase2Applied.completedSteps, [.localProxy, .finalize])
        XCTAssertEqual(fixture.runtime.events, [
            "disable:fixture-monitor", "bootout:fixture-monitor",
            "disable:fixture-proxy", "bootout:fixture-proxy",
            "local:start",
        ])
        XCTAssertFalse(fixture.runtime.events.contains("gateway:stop"))
        XCTAssertFalse(fixture.runtime.events.contains("bootout:fixture-gateway"))
        XCTAssertEqual(fixture.runtime.lastStartedGatewayEngine, .gateway)
        let phase2Journal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(phase2Journal.completed, CutoverStep.allCases)
        XCTAssertEqual(phase2Journal.localProxyPort, 49_155)
        XCTAssertEqual(phase2Journal.stoppedServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        XCTAssertEqual(phase2Journal.disabledServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        XCTAssertNil(phase2Journal.phase2Baseline)
        let lifecycleRecords = diagLog.snapshot().records.filter {
            $0.component == .app && $0.operation == .lifecycle
        }
        XCTAssertEqual(lifecycleRecords.filter { $0.outcome == .started }.count, 2)
        XCTAssertEqual(lifecycleRecords.filter { $0.outcome == .succeeded }.count, 4)

        let postPhase2Plan = await fixture.makeOrchestrator(diagnosticsLog: diagLog).run(.plan)
        XCTAssertEqual(postPhase2Plan.status, .applied)
        XCTAssertEqual(postPhase2Plan.steps, CutoverStep.allCases)
        XCTAssertEqual(postPhase2Plan.completedSteps, CutoverStep.allCases)
    }

    func testGivenPhase2LocalProxyFailureWhenApplyingThenRollsBackOnlyLocalProxyAndPreservesPhase1() async throws {
        let fixture = try await fixture(failing: .localProxy, includeLocalServices: false, localProxyPort: nil)
        let phase1Applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1Applied.status, .applied)
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))

        let localRoles: [(String, CutoverConfiguration.Service.Role, Int?)] = [
            ("fixture-monitor", .localProxyMonitor, nil),
            ("fixture-proxy", .localProxy, nil),
        ]
        let localServices = try localRoles.map { label, role, port in
            let plist = fixture.root.appendingPathComponent(label + ".plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
            return CutoverConfiguration.Service(label: label, plistPath: plist.path, role: role, port: port)
        }
        try CutoverFiles.write(
            CutoverConfiguration(
                externalGatewayAuthDir: phase1Journal.configuration.externalGatewayAuthDir,
                externalServices: phase1Journal.configuration.externalServices + localServices,
                localProxyStateDirectory: nil
            ),
            to: fixture.configURL
        )
        fixture.runtime.setLocalProxyPort(49_155)
        fixture.runtime.clearEvents()

        let phase2Failed = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase2Failed.status, .rolledBack)
        XCTAssertEqual(phase2Failed.failureStep, .localProxy)
        XCTAssertEqual(phase2Failed.failureCode, CutoverError.localProxyUnhealthy.rawValue)
        XCTAssertEqual(phase2Failed.steps, [.localProxy, .finalize])
        XCTAssertEqual(phase2Failed.completedSteps, [])

        // Phase-1 gateway routing, credentials, and retired external gateway remain untouched.
        XCTAssertEqual(fixture.runtime.gatewaySettings.engine, .gateway)
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-monitor", "fixture-proxy"])
        XCTAssertEqual(fixture.runtime.disabledServices, ["fixture-gateway"])
        XCTAssertFalse(fixture.runtime.events.contains("engine:legacy"))
        XCTAssertFalse(fixture.runtime.events.contains("settings:legacy"))
        XCTAssertFalse(fixture.runtime.events.contains("gateway:stop"))
        XCTAssertFalse(fixture.runtime.events.contains("bootstrap:fixture-gateway"))
        XCTAssertTrue(fixture.makeOrchestrator().allowsGatewayStartup())

        let persisted = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(persisted.status, .applied)
        XCTAssertNil(persisted.localProxyPort)
        XCTAssertNil(persisted.phase2Baseline)
        XCTAssertEqual(persisted.stoppedServices, ["fixture-gateway"])
        XCTAssertEqual(persisted.disabledServices, ["fixture-gateway"])
    }

    func testGivenLocalProxyResumeWhenApplyingThenStartGatewayReceivesGatewayEngine() async throws {
        let fixture = try await fixture()
        let config = try CutoverConfiguration.load(fixture.configURL)
        let codex = try fixture.importer.plan(.codexswap)
        let external = try fixture.importer.plan(.external(fixture.root.appendingPathComponent("external")))
        let journal = CutoverJournal(
            configuration: config,
            originalGateway: fixture.runtime.gatewaySettings,
            proxyPort: 49_152,
            localProxyPort: 49_155,
            loadedServices: fixture.runtime.liveServices.sorted(),
            disabledServices: ["fixture-gateway"],
            stoppedServices: ["fixture-gateway"],
            imports: codex.cutoverEntries + external.cutoverEntries,
            accounts: .init(ready: 2, alreadyPresent: 0, skipped: 1, conflict: 0),
            completed: [.preflight, .gatewayAccounts, .retireExternalGateway, .engine],
            pending: .localProxy,
            importWriteStarted: true,
            credentialsPublished: true
        )
        try CutoverFiles.prepareDirectory(fixture.journalURL.deletingLastPathComponent())
        try CutoverFiles.write(journal, to: fixture.journalURL)
        try await fixture.runtime.disable("fixture-gateway")
        try await fixture.runtime.bootout("fixture-gateway")
        fixture.runtime.clearEvents()

        let resumed = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(resumed.status, .applied)
        XCTAssertEqual(fixture.runtime.startedGatewayEngines, [.gateway, .gateway])
    }

    func testGivenLaunchdPrintDisabledOutputWhenCheckingIsDisabledThenParsesAndFailsClosed() async throws {
        let output = """
        disabled services = {
        \t"fixture.disabled" => disabled
        \t"fixture.enabled" => enabled
        \t"fixture.legacy" => true
        }
        """
        let controller = LaunchdCutoverController(uid: 502) { args in
            XCTAssertEqual(args, ["print-disabled", "gui/502"])
            return .init(status: 0, stdout: output)
        }
        let disabled = try await controller.isDisabled("fixture.disabled")
        let enabled = try await controller.isDisabled("fixture.enabled")
        let legacy = try await controller.isDisabled("fixture.legacy")
        let prefixMismatch = try await controller.isDisabled("fixture.dis")
        let missing = try await controller.isDisabled("fixture.missing")
        XCTAssertTrue(disabled)
        XCTAssertFalse(enabled)
        XCTAssertTrue(legacy)
        XCTAssertFalse(prefixMismatch)
        XCTAssertFalse(missing)

        let emptyBlock = LaunchdCutoverController(uid: 502) { _ in .init(status: 0, stdout: "disabled services = {\n}\n") }
        let emptyResult = try await emptyBlock.isDisabled("fixture.disabled")
        XCTAssertFalse(emptyResult)

        let failingExit = LaunchdCutoverController(uid: 502) { _ in .init(status: 113, stdout: output) }
        do {
            _ = try await failingExit.isDisabled("fixture.disabled")
            XCTFail("Non-zero print-disabled exit must fail closed")
        } catch {
            XCTAssertEqual(error as? CutoverError, .serviceUnavailable)
        }

        let throwingController = LaunchdCutoverController(uid: 502) { _ -> LaunchdCutoverController.CommandOutput in
            throw CutoverError.serviceUnavailable
        }
        do {
            _ = try await throwingController.isDisabled("fixture.disabled")
            XCTFail("Throwing print-disabled must fail closed")
        } catch {
            XCTAssertEqual(error as? CutoverError, .serviceUnavailable)
        }

        let spawnErrorController = LaunchdCutoverController(uid: 502) { _ -> LaunchdCutoverController.CommandOutput in
            throw POSIXError(.ENOENT)
        }
        do {
            _ = try await spawnErrorController.isDisabled("fixture.disabled")
            XCTFail("Spawn error from print-disabled must fail closed")
        } catch {
            XCTAssertEqual(error as? CutoverError, .serviceUnavailable)
        }

        for malformed in [
            "",
            "disabled services = {\n\t\"fixture.disabled\" => disabled\n",
            "disabled services = {\n\t\"fixture.disabled\" => unexpected\n}",
        ] {
            let unreadable = LaunchdCutoverController(uid: 502) { _ in .init(status: 0, stdout: malformed) }
            do {
                _ = try await unreadable.isDisabled("fixture.disabled")
                XCTFail("Unreadable print-disabled output must fail closed: \(malformed)")
            } catch {
                XCTAssertEqual(error as? CutoverError, .serviceUnavailable)
            }
        }
    }

    func testGivenPreDisabledServiceAndDisableFailureWhenApplyingThenPreservesPreDisabledAndPersistsWriteAhead() async throws {
        // Part 1: Pre-disabled service is skipped during apply and remains disabled after rollback.
        let preserved = try await fixture()
        preserved.runtime.preDisable("fixture-monitor", unload: true)
        let applied = await preserved.makeOrchestrator().run(.apply)
        XCTAssertEqual(applied.status, .applied)
        XCTAssertFalse(preserved.runtime.events.contains("disable:fixture-monitor"))
        let appliedJournal = try XCTUnwrap(CutoverJournal.read(in: preserved.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(appliedJournal.disabledServices, ["fixture-gateway", "fixture-proxy"])

        preserved.runtime.clearEvents()
        let rolledBack = await preserved.makeOrchestrator().run(.rollback)
        XCTAssertEqual(rolledBack.status, .rolledBack)
        XCTAssertFalse(preserved.runtime.events.contains("enable:fixture-monitor"))
        XCTAssertEqual(preserved.runtime.disabledServices, ["fixture-monitor"])

        // Part 2: Write-ahead journal persists disabledServices BEFORE serviceController.disable runs.
        let writeAhead = try await fixture()
        let journalDir = writeAhead.journalURL.deletingLastPathComponent()
        final class Observation: @unchecked Sendable {
            private let lock = NSLock()
            var recordedBeforeDisable = false
            func mark(_ value: Bool) { lock.withLock { recordedBeforeDisable = value } }
            var value: Bool { lock.withLock { recordedBeforeDisable } }
        }
        let observation = Observation()
        writeAhead.runtime.setOnDisable { label in
            guard label == "fixture-gateway" else { return }
            let onDisk = try CutoverJournal.read(in: journalDir)
            observation.mark(onDisk?.disabledServices.contains("fixture-gateway") == true)
            throw CutoverError.serviceUnavailable
        }
        let failedApply = await writeAhead.makeOrchestrator().run(.apply)
        XCTAssertTrue(observation.value, "Journal must persist disabledServices before calling disable()")
        XCTAssertEqual(failedApply.status, .rolledBack)
        XCTAssertEqual(failedApply.failureStep, .gatewayAccounts)
        XCTAssertEqual(failedApply.failureCode, CutoverError.serviceUnavailable.rawValue)
        XCTAssertTrue(writeAhead.runtime.events.contains("enable:fixture-gateway"))
        let recoveredJournal = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        XCTAssertTrue(recoveredJournal.disabledServices.isEmpty)
    }

    func testGivenPhase2AdoptionWithChangedProxyPortAndGatewaySettingsWhenApplyingAndRollingBackThenUsesLiveSettingsAndRestoresProxyPort() async throws {
        // Part 1: Phase-2 apply uses live proxyPort and live gatewaySettings.
        let applyFixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let phase1 = await applyFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1.status, .applied)
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: applyFixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(phase1Journal.proxyPort, 49_152)

        let liveGateway = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 49_253, pollSeconds: 90, engine: .gateway)
        applyFixture.runtime.setGatewaySettings(liveGateway)
        applyFixture.runtime.setProxyPort(49_252)
        try writePhase2LocalConfig(for: applyFixture, existing: phase1Journal.configuration)
        applyFixture.runtime.setLocalProxyPort(49_155)
        applyFixture.runtime.clearEvents()

        let phase2Applied = await applyFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase2Applied.status, .applied)
        XCTAssertEqual(phase2Applied.steps, [.localProxy, .finalize])
        XCTAssertEqual(phase2Applied.completedSteps, [.localProxy, .finalize])
        XCTAssertEqual(applyFixture.runtime.startedGatewaySettings, [liveGateway, liveGateway])
        XCTAssertEqual(applyFixture.runtime.verifiedCatalogPorts, [49_252])
        let phase2Journal = try XCTUnwrap(CutoverJournal.read(in: applyFixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(phase2Journal.completed, CutoverStep.allCases)
        XCTAssertEqual(phase2Journal.proxyPort, 49_252)
        XCTAssertNil(phase2Journal.phase2Baseline)

        // Part 2: Phase-2 rollback restores baseline proxyPort.
        let rollbackFixture = try await fixture(failing: .localProxy, includeLocalServices: false, localProxyPort: nil)
        let rollbackPhase1 = await rollbackFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(rollbackPhase1.status, .applied)
        let rollbackPhase1Journal = try XCTUnwrap(CutoverJournal.read(in: rollbackFixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(rollbackPhase1Journal.proxyPort, 49_152)

        rollbackFixture.runtime.setGatewaySettings(liveGateway)
        rollbackFixture.runtime.setProxyPort(49_252)
        try writePhase2LocalConfig(for: rollbackFixture, existing: rollbackPhase1Journal.configuration)
        rollbackFixture.runtime.setLocalProxyPort(49_155)
        rollbackFixture.runtime.clearEvents()

        let phase2RolledBack = await rollbackFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase2RolledBack.status, .rolledBack)
        XCTAssertEqual(phase2RolledBack.failureStep, .localProxy)
        XCTAssertEqual(rollbackFixture.runtime.startedGatewaySettings, [liveGateway])
        let restoredJournal = try XCTUnwrap(CutoverJournal.read(in: rollbackFixture.journalURL.deletingLastPathComponent()))
        XCTAssertEqual(restoredJournal.status, .applied)
        XCTAssertEqual(restoredJournal.proxyPort, 49_152)
        XCTAssertNil(restoredJournal.localProxyPort)
        XCTAssertNil(restoredJournal.phase2Baseline)
    }

    func testGivenSettledJournalWithPhase2BaselineWhenReadingThenRejectsWithUnsafeJournal() async throws {
        let fixture = try await fixture()
        let config = try CutoverConfiguration.load(fixture.configURL)
        let journalDir = fixture.journalURL.deletingLastPathComponent()
        try CutoverFiles.prepareDirectory(journalDir)
        let baseline = CutoverJournal.Phase1Baseline(
            configuration: config,
            loadedServices: ["fixture-gateway"],
            disabledServices: ["fixture-gateway"],
            stoppedServices: ["fixture-gateway"],
            proxyPort: 49_152
        )

        for settledStatus in [CutoverPlan.Status.applied, .rolledBack] {
            let corrupted = CutoverJournal(
                status: settledStatus,
                configuration: config,
                originalGateway: fixture.runtime.gatewaySettings,
                proxyPort: 49_152,
                localProxyPort: 49_155,
                loadedServices: ["fixture-gateway"],
                imports: [],
                accounts: .init(ready: 1),
                completed: settledStatus == .applied ? CutoverStep.allCases : [.preflight, .gatewayAccounts, .retireExternalGateway, .engine],
                phase2Baseline: baseline
            )
            try CutoverFiles.write(corrupted, to: fixture.journalURL)
            XCTAssertThrowsError(try CutoverJournal.read(in: journalDir)) { error in
                XCTAssertEqual(error as? CutoverError, .unsafeJournal)
            }
        }

        for activeStatus in [CutoverPlan.Status.applying, .rollingBack, .rollbackFailed] {
            let active = CutoverJournal(
                status: activeStatus,
                configuration: config,
                originalGateway: fixture.runtime.gatewaySettings,
                proxyPort: 49_152,
                localProxyPort: 49_155,
                loadedServices: ["fixture-gateway"],
                imports: [],
                accounts: .init(ready: 1),
                completed: [.preflight, .gatewayAccounts, .retireExternalGateway, .engine],
                phase2Baseline: baseline
            )
            try CutoverFiles.write(active, to: fixture.journalURL)
            let decoded = try XCTUnwrap(CutoverJournal.read(in: journalDir))
            XCTAssertEqual(decoded.status, activeStatus)
            XCTAssertEqual(decoded.phase2Baseline, baseline)
        }
    }

    func testGivenOrchestratorJournalStatesWhenCheckingActiveProgressThenReturnsOnlyActiveWithoutLogging() async throws {
        let fixture = try await fixture()
        let orchestrator = fixture.makeOrchestrator()
        let config = try CutoverConfiguration.load(fixture.configURL)
        let journalDir = fixture.journalURL.deletingLastPathComponent()

        // No journal (.planned state): nil and zero diagnostic writes.
        XCTAssertNil(orchestrator.activeProgress())
        XCTAssertTrue(fixture.diagnosticsLog.snapshot().records.isEmpty)
        XCTAssertTrue(fixture.runtime.events.isEmpty)

        // Active .applying journal: returns live progress without logging or running prepare().
        try CutoverFiles.prepareDirectory(journalDir)
        let applyingJournal = CutoverJournal(
            status: .applying,
            configuration: config,
            originalGateway: fixture.runtime.gatewaySettings,
            proxyPort: 49_152,
            localProxyPort: 49_155,
            loadedServices: ["fixture-gateway"],
            imports: [],
            accounts: .init(ready: 2, alreadyPresent: 0, skipped: 1, conflict: 0),
            completed: [.preflight, .gatewayAccounts],
            pending: .retireExternalGateway
        )
        try CutoverFiles.write(applyingJournal, to: fixture.journalURL)
        let applyingProgress = try XCTUnwrap(orchestrator.activeProgress())
        XCTAssertEqual(applyingProgress.operation, .plan)
        XCTAssertEqual(applyingProgress.status, .applying)
        XCTAssertEqual(applyingProgress.completedSteps, [.preflight, .gatewayAccounts])
        XCTAssertEqual(applyingProgress.accounts.ready, 2)
        XCTAssertTrue(fixture.diagnosticsLog.snapshot().records.isEmpty)
        XCTAssertTrue(fixture.runtime.events.isEmpty)

        // Active .rollingBack journal: returns live progress without logging.
        var rollingBackJournal = applyingJournal
        rollingBackJournal.status = .rollingBack
        try CutoverFiles.write(rollingBackJournal, to: fixture.journalURL)
        let rollbackProgress = try XCTUnwrap(orchestrator.activeProgress())
        XCTAssertEqual(rollbackProgress.status, .rollingBack)
        XCTAssertTrue(fixture.diagnosticsLog.snapshot().records.isEmpty)

        // Settled .applied, .rolledBack, .rollbackFailed journals: returns nil without logging.
        for settledStatus in [CutoverPlan.Status.applied, .rolledBack, .rollbackFailed] {
            var settled = applyingJournal
            settled.status = settledStatus
            settled.completed = settledStatus == .applied ? CutoverStep.allCases : []
            settled.pending = nil
            try CutoverFiles.write(settled, to: fixture.journalURL)
            XCTAssertNil(orchestrator.activeProgress())
            XCTAssertTrue(fixture.diagnosticsLog.snapshot().records.isEmpty)
        }
    }

    func testGivenPhase2ActiveAndRollbackFailedJournalsWhenReportingThenStepsAndCompletedStepsStayScopedToPhase2() async throws {
        let fixture = try await fixture(failing: .localProxy, includeLocalServices: false, localProxyPort: nil)
        let phase1 = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1.status, .applied)
        let journalDir = fixture.journalURL.deletingLastPathComponent()
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: journalDir))

        try writePhase2LocalConfig(for: fixture, existing: phase1Journal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)
        let loadedPhase2Config = try XCTUnwrap(CutoverConfiguration.loadLocalProxyAdoption(fixture.configURL))
        let mergedPhase2Config = try CutoverOrchestrator.mergePhase2Configuration(
            existing: phase1Journal.configuration,
            loaded: loadedPhase2Config
        )
        let baseline = CutoverJournal.Phase1Baseline(
            configuration: phase1Journal.configuration,
            loadedServices: phase1Journal.loadedServices,
            disabledServices: phase1Journal.disabledServices,
            stoppedServices: phase1Journal.stoppedServices,
            proxyPort: phase1Journal.proxyPort
        )
        let orchestrator = fixture.makeOrchestrator()

        // 1) activeProgress() and .plan during Phase-2 .applying and .rollingBack report only [.localProxy, .finalize].
        var phase2Applying = phase1Journal
        phase2Applying.status = .applying
        phase2Applying.configuration = mergedPhase2Config
        phase2Applying.localProxyPort = 49_155
        phase2Applying.completed = [.preflight, .gatewayAccounts, .retireExternalGateway, .engine]
        phase2Applying.pending = .localProxy
        phase2Applying.phase2Baseline = baseline
        try CutoverFiles.write(phase2Applying, to: fixture.journalURL)

        let activeStep1 = try XCTUnwrap(orchestrator.activeProgress())
        XCTAssertEqual(activeStep1.status, .applying)
        XCTAssertEqual(activeStep1.steps, [.localProxy, .finalize])
        XCTAssertEqual(activeStep1.completedSteps, [])

        phase2Applying.completed.append(.localProxy)
        phase2Applying.pending = .finalize
        try CutoverFiles.write(phase2Applying, to: fixture.journalURL)

        let activeStep2 = try XCTUnwrap(orchestrator.activeProgress())
        XCTAssertEqual(activeStep2.status, .applying)
        XCTAssertEqual(activeStep2.steps, [.localProxy, .finalize])
        XCTAssertEqual(activeStep2.completedSteps, [.localProxy])

        let planWhileApplying = await orchestrator.run(.plan)
        XCTAssertEqual(planWhileApplying.status, .applying)
        XCTAssertEqual(planWhileApplying.steps, [.localProxy, .finalize])
        XCTAssertEqual(planWhileApplying.completedSteps, [.localProxy])

        var phase2RollingBack = phase2Applying
        phase2RollingBack.status = .rollingBack
        try CutoverFiles.write(phase2RollingBack, to: fixture.journalURL)
        let activeRollback = try XCTUnwrap(orchestrator.activeProgress())
        XCTAssertEqual(activeRollback.status, .rollingBack)
        XCTAssertEqual(activeRollback.steps, [.localProxy, .finalize])
        XCTAssertEqual(activeRollback.completedSteps, [.localProxy])

        // 2) Restore clean Phase-1 journal and force an actual Phase-2 .rollbackFailed during apply -> rollbackPhase2.
        try CutoverFiles.write(phase1Journal, to: fixture.journalURL)
        fixture.runtime.setOnEnable { _ in throw CutoverError.serviceUnavailable }
        let rollbackFailed = await orchestrator.run(.apply)
        XCTAssertEqual(rollbackFailed.status, .rollbackFailed)
        XCTAssertEqual(rollbackFailed.steps, [.localProxy, .finalize])
        XCTAssertEqual(rollbackFailed.completedSteps, [])
        XCTAssertEqual(rollbackFailed.failureStep, .localProxy)
        XCTAssertEqual(rollbackFailed.failureCode, CutoverError.serviceUnavailable.rawValue)

        let planRollbackFailed = await orchestrator.run(.plan)
        XCTAssertEqual(planRollbackFailed.status, .rollbackFailed)
        XCTAssertEqual(planRollbackFailed.steps, [.localProxy, .finalize])
        XCTAssertEqual(planRollbackFailed.completedSteps, [])
        XCTAssertEqual(planRollbackFailed.failureCode, CutoverError.serviceUnavailable.rawValue)

        // 3) Retry rollback recovers cleanly back to Phase-1 applied.
        fixture.runtime.setOnEnable(nil)
        let recovered = await orchestrator.run(.rollback)
        XCTAssertEqual(recovered.status, .rolledBack)
        XCTAssertEqual(recovered.steps, [.localProxy, .finalize])
        XCTAssertEqual(recovered.completedSteps, [])
        let persisted = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        XCTAssertEqual(persisted.status, .applied)
        XCTAssertNil(persisted.phase2Baseline)
        XCTAssertNil(persisted.localProxyPort)

        // 4) Resuming an interrupted Phase-2 .applying journal completes with Phase-2 steps while persisting all 6 steps.
        let resumeFixture = try await self.fixture(includeLocalServices: false, localProxyPort: nil)
        let resumePhase1 = await resumeFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(resumePhase1.status, .applied)
        let resumeJournalDir = resumeFixture.journalURL.deletingLastPathComponent()
        let resumePhase1Journal = try XCTUnwrap(CutoverJournal.read(in: resumeJournalDir))
        try writePhase2LocalConfig(for: resumeFixture, existing: resumePhase1Journal.configuration)
        resumeFixture.runtime.setLocalProxyPort(49_155)
        let resumeLoaded = try XCTUnwrap(CutoverConfiguration.loadLocalProxyAdoption(resumeFixture.configURL))
        let resumeMerged = try CutoverOrchestrator.mergePhase2Configuration(
            existing: resumePhase1Journal.configuration,
            loaded: resumeLoaded
        )
        var interruptedPhase2 = resumePhase1Journal
        interruptedPhase2.status = .applying
        interruptedPhase2.configuration = resumeMerged
        interruptedPhase2.localProxyPort = 49_155
        interruptedPhase2.loadedServices = resumePhase1Journal.loadedServices + ["fixture-monitor", "fixture-proxy"]
        interruptedPhase2.completed = [.preflight, .gatewayAccounts, .retireExternalGateway, .engine]
        interruptedPhase2.pending = .localProxy
        interruptedPhase2.phase2Baseline = .init(
            configuration: resumePhase1Journal.configuration,
            loadedServices: resumePhase1Journal.loadedServices,
            disabledServices: resumePhase1Journal.disabledServices,
            stoppedServices: resumePhase1Journal.stoppedServices,
            proxyPort: resumePhase1Journal.proxyPort
        )
        try CutoverFiles.write(interruptedPhase2, to: resumeFixture.journalURL)

        let preview = await resumeFixture.makeOrchestrator().planApplyConfirmation()
        XCTAssertEqual(preview.plan.status, .applying)
        let confirmation = try XCTUnwrap(preview.confirmation)
        let before = try Data(contentsOf: resumeFixture.journalURL)
        resumeFixture.runtime.setProxyPort(49_252)
        resumeFixture.runtime.clearEvents()
        let rejected = await resumeFixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true, expectedApplyConfirmation: confirmation
        )
        XCTAssertEqual(rejected.failureCode, CutoverError.configChanged.rawValue)
        XCTAssertEqual(resumeFixture.runtime.events, [])
        XCTAssertEqual(try Data(contentsOf: resumeFixture.journalURL), before)

        resumeFixture.runtime.setProxyPort(interruptedPhase2.proxyPort)
        let unchanged = await resumeFixture.makeOrchestrator().planApplyConfirmation()
        let unchangedConfirmation = try XCTUnwrap(unchanged.confirmation)
        let resumedResult = await resumeFixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true, expectedApplyConfirmation: unchangedConfirmation
        )
        XCTAssertEqual(resumedResult.status, .applied)
        XCTAssertEqual(resumedResult.steps, [.localProxy, .finalize])
        XCTAssertEqual(resumedResult.completedSteps, [.localProxy, .finalize])
        let resumedPersisted = try XCTUnwrap(CutoverJournal.read(in: resumeJournalDir))
        XCTAssertEqual(resumedPersisted.completed, CutoverStep.allCases)
        XCTAssertNil(resumedPersisted.phase2Baseline)
    }

    func testGivenTerminationShutdownLatchWhenStartingLocalProxyLateThenRejectsWithUnavailable() async throws {
        // Part 1: Direct CutoverLocalProxy latch rejects late start with .unavailable.
        let launch = OpenCodeProxySupervisor.Launch(
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            arguments: [],
            stateDirectoryEnvironment: "FIXTURE_STATE",
            statusFile: "status.json",
            service: "fixture",
            productionPort: 49_155
        )
        let proxy = CutoverLocalProxy(launch: launch)
        await proxy.shutdownForTermination()
        do {
            try await proxy.start(port: 49_155, state: nil)
            XCTFail("CutoverLocalProxy allowed start after shutdownForTermination()")
        } catch {
            XCTAssertEqual(error as? CutoverError, .unavailable)
        }

        // Part 2: Orchestrator shutdownLocalProxy() keeps restart working, while shutdownLocalProxyForTermination() latches permanently.
        let fixture = try await fixture()
        let orchestrator = fixture.makeOrchestrator()
        let applied = await orchestrator.run(.apply)
        XCTAssertEqual(applied.status, .applied)

        await orchestrator.shutdownLocalProxy()
        try await orchestrator.restoreAppliedLocalProxy()

        await orchestrator.shutdownLocalProxyForTermination()
        do {
            try await orchestrator.restoreAppliedLocalProxy()
            XCTFail("Orchestrator restored local proxy after shutdownLocalProxyForTermination()")
        } catch {
            XCTAssertEqual(error as? CutoverError, .unavailable)
        }
    }

    func testGivenLongRunningApplyInMailboxWhenConcurrentPlanAndApplyArriveThenAdmitsWithoutAppNotRunning() async throws {
        let fixture = try await fixture()
        let gate = CutoverAsyncGate()
        fixture.runtime.setOnSetEngine { engine in
            guard engine == .gateway else { return }
            await gate.enterAndWait()
        }
        let command = CutoverCommand(supportDirectory: fixture.root, diagnosticsLog: fixture.diagnosticsLog)
        let orchestrator = fixture.makeOrchestrator()
        let relay = Task {
            while !Task.isCancelled {
                await command.receive { operation in
                    if operation == .plan, let progress = orchestrator.activeProgress() {
                        return progress
                    }
                    return await orchestrator.run(operation)
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        defer { relay.cancel() }

        let applyTask = Task {
            await command.submit(.apply, admission: .seconds(1), timeout: .seconds(5))
        }
        await gate.waitUntilEntered()

        // Concurrent .plan is admitted promptly and reports live .applying progress.
        let planResult = await command.submit(.plan, admission: .seconds(1), timeout: .seconds(2))
        // Concurrent .apply is admitted promptly and reports .busy instead of false .appNotRunning.
        let secondApply = await command.submit(.apply, admission: .seconds(1), timeout: .seconds(2))

        await gate.release()
        let applyResult = await applyTask.value
        relay.cancel()
        _ = await relay.result

        XCTAssertEqual(planResult.operation, .plan)
        XCTAssertEqual(planResult.status, .applying)
        XCTAssertNil(planResult.failureCode)
        XCTAssertEqual(planResult.completedSteps, [.preflight, .gatewayAccounts, .retireExternalGateway])

        XCTAssertEqual(secondApply.operation, .apply)
        XCTAssertEqual(secondApply.failureCode, CutoverError.busy.rawValue)

        XCTAssertEqual(applyResult.status, .applied)
        XCTAssertNil(applyResult.failureCode)
    }

    func testGivenPhase2FinalizeSaveFailureWhenApplyingThenRollsBackOnlyPhase2AndPreservesPhase1() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let phase1Applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1Applied.status, .applied)
        let journalDir = fixture.journalURL.deletingLastPathComponent()
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: journalDir))

        try writePhase2LocalConfig(for: fixture, existing: phase1Journal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)
        fixture.runtime.clearEvents()

        final class OneShotFinalizeWriteFault: @unchecked Sendable {
            private let lock = NSLock()
            private var triggered = false
            var didTrigger: Bool { lock.withLock { triggered } }

            func write(_ journal: CutoverJournal, to url: URL) throws {
                let shouldFail = lock.withLock { () -> Bool in
                    guard !triggered,
                          journal.status == .applied,
                          journal.phase2Baseline == nil,
                          journal.completed == CutoverStep.allCases else {
                        return false
                    }
                    triggered = true
                    return true
                }
                if shouldFail { throw CutoverError.journalWrite }
                try CutoverFiles.write(journal, to: url)
            }
        }

        let fault = OneShotFinalizeWriteFault()
        let phase2Failed = await fixture.makeOrchestrator(writeJournal: { try fault.write($0, to: $1) }).run(.apply)
        XCTAssertTrue(fault.didTrigger)
        XCTAssertEqual(phase2Failed.status, .rolledBack)
        XCTAssertEqual(phase2Failed.failureStep, .finalize)
        XCTAssertEqual(phase2Failed.failureCode, CutoverError.journalWrite.rawValue)
        XCTAssertEqual(phase2Failed.steps, [.localProxy, .finalize])
        XCTAssertEqual(phase2Failed.completedSteps, [])

        // Phase-1 gateway routing, accounts, and retired external gateway remain untouched.
        XCTAssertEqual(fixture.runtime.gatewaySettings.engine, .gateway)
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-monitor", "fixture-proxy"])
        XCTAssertEqual(fixture.runtime.disabledServices, ["fixture-gateway"])
        XCTAssertTrue(fixture.runtime.events.contains("local:stop"))
        XCTAssertTrue(fixture.runtime.events.contains("enable:fixture-proxy"))
        XCTAssertTrue(fixture.runtime.events.contains("bootstrap:fixture-proxy"))
        XCTAssertTrue(fixture.runtime.events.contains("enable:fixture-monitor"))
        XCTAssertTrue(fixture.runtime.events.contains("bootstrap:fixture-monitor"))
        XCTAssertFalse(fixture.runtime.events.contains("engine:legacy"))
        XCTAssertFalse(fixture.runtime.events.contains("settings:legacy"))
        XCTAssertFalse(fixture.runtime.events.contains("gateway:stop"))
        XCTAssertFalse(fixture.runtime.events.contains("enable:fixture-gateway"))
        XCTAssertFalse(fixture.runtime.events.contains("bootstrap:fixture-gateway"))
        XCTAssertTrue(fixture.makeOrchestrator().allowsGatewayStartup())

        let persisted = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        XCTAssertEqual(persisted.status, .applied)
        XCTAssertNil(persisted.localProxyPort)
        XCTAssertNil(persisted.phase2Baseline)
        XCTAssertEqual(persisted.completed, [.preflight, .gatewayAccounts, .retireExternalGateway, .engine, .finalize])
        XCTAssertEqual(persisted.stoppedServices, ["fixture-gateway"])
        XCTAssertEqual(persisted.disabledServices, ["fixture-gateway"])
    }

    func testGivenIsDisabledFailureWhenApplyingThenAbortsCleanlyWithoutMutatingLaunchd() async throws {
        // Part 1: Phase-1 gatewayAccounts aborts before mutating launchd or re-enabling an operator-disabled service.
        let phase1Fixture = try await fixture()
        phase1Fixture.runtime.preDisable("fixture-gateway", unload: true)
        phase1Fixture.runtime.setOnIsDisabled { _ in throw CutoverError.serviceUnavailable }
        let phase1Failed = await phase1Fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1Failed.status, .rolledBack)
        XCTAssertEqual(phase1Failed.failureStep, .gatewayAccounts)
        XCTAssertEqual(phase1Failed.failureCode, CutoverError.serviceUnavailable.rawValue)
        XCTAssertFalse(phase1Fixture.runtime.events.contains {
            $0.hasPrefix("disable:") || $0.hasPrefix("bootout:") || $0.hasPrefix("enable:") || $0.hasPrefix("bootstrap:")
        })
        XCTAssertEqual(phase1Fixture.runtime.disabledServices, ["fixture-gateway"])
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: phase1Fixture.journalURL.deletingLastPathComponent()))
        XCTAssertTrue(phase1Journal.disabledServices.isEmpty)
        XCTAssertTrue(phase1Journal.stoppedServices.isEmpty)

        // Part 2: Multi-service Phase-2 localProxy aborts before mutating any local service when isDisabled fails.
        let phase2Fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let applied = await phase2Fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(applied.status, .applied)
        let appliedJournal = try XCTUnwrap(CutoverJournal.read(in: phase2Fixture.journalURL.deletingLastPathComponent()))
        try writePhase2LocalConfig(for: phase2Fixture, existing: appliedJournal.configuration)
        phase2Fixture.runtime.setLocalProxyPort(49_155)
        phase2Fixture.runtime.preDisable("fixture-proxy", unload: true)
        phase2Fixture.runtime.setOnIsDisabled { label in
            if label == "fixture-proxy" { throw CutoverError.serviceUnavailable }
        }
        phase2Fixture.runtime.clearEvents()

        let phase2Failed = await phase2Fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase2Failed.status, .rolledBack)
        XCTAssertEqual(phase2Failed.failureStep, .localProxy)
        XCTAssertEqual(phase2Failed.failureCode, CutoverError.serviceUnavailable.rawValue)
        XCTAssertFalse(phase2Fixture.runtime.events.contains {
            $0.hasPrefix("disable:") || $0.hasPrefix("bootout:") || $0.hasPrefix("enable:") || $0.hasPrefix("bootstrap:")
        })
        XCTAssertEqual(phase2Fixture.runtime.disabledServices, ["fixture-gateway", "fixture-proxy"])
        XCTAssertEqual(phase2Fixture.runtime.gatewaySettings.engine, .gateway)
    }

    func testGivenLocalProxyAdoptionConfirmationWhenRoutingPortChangesThenApplyRefusesSameScopeDrift() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let journalDir = fixture.journalURL.deletingLastPathComponent()
        let phase1 = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1.status, .applied)
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        try writePhase2LocalConfig(for: fixture, existing: phase1Journal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)

        let original = await fixture.makeOrchestrator().planApplyConfirmation()
        XCTAssertEqual(original.plan.steps, [.localProxy, .finalize])
        let originalConfirmation = try XCTUnwrap(original.confirmation)
        let priorJournal = try Data(contentsOf: fixture.journalURL)

        fixture.runtime.setProxyPort(49_252)
        fixture.runtime.clearEvents()
        let refused = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true,
            expectedApplyConfirmation: originalConfirmation
        )
        XCTAssertEqual(refused.failureCode, CutoverError.configChanged.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), priorJournal)

        let refreshed = await fixture.makeOrchestrator().planApplyConfirmation()
        let refreshedConfirmation = try XCTUnwrap(refreshed.confirmation)
        let applied = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true,
            expectedApplyConfirmation: refreshedConfirmation
        )
        XCTAssertEqual(applied.status, .applied)
        XCTAssertNil(applied.failureCode)
        XCTAssertEqual(try CutoverJournal.read(in: journalDir)?.proxyPort, 49_252)
    }

    func testGivenInterruptedFullCutoverConfirmationWhenListenerPortChangesThenResumeRefusesBeforeEffects() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let directory = fixture.journalURL.deletingLastPathComponent()
        let established = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(established.status, .applied)
        var interrupted = try XCTUnwrap(CutoverJournal.read(in: directory))
        interrupted.status = .applying
        interrupted.completed = [.preflight, .gatewayAccounts, .retireExternalGateway]
        interrupted.pending = .engine
        try CutoverFiles.write(interrupted, to: fixture.journalURL)

        let preview = await fixture.makeOrchestrator().planApplyConfirmation()
        XCTAssertEqual(preview.plan.status, .applying)
        let confirmation = try XCTUnwrap(preview.confirmation)
        let before = try Data(contentsOf: fixture.journalURL)
        fixture.runtime.setProxyPort(49_252)
        fixture.runtime.clearEvents()

        let rejected = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: false, expectedApplyConfirmation: confirmation
        )
        XCTAssertEqual(rejected.failureCode, CutoverError.configChanged.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), before)
    }

    func testGivenScopedCutoverWhenPortChangesAtListenerFenceThenNoImplicitRestartOccurs() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let directory = fixture.journalURL.deletingLastPathComponent()
        let preview = await fixture.makeOrchestrator().planApplyConfirmation()
        let confirmation = try XCTUnwrap(preview.confirmation)
        fixture.runtime.setOnSetEngine { [weak runtime = fixture.runtime] engine in
            if engine == .gateway { runtime?.setProxyPort(49_252) }
        }

        let rejected = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: false, expectedApplyConfirmation: confirmation
        )
        XCTAssertEqual(rejected.failureCode, CutoverError.configChanged.rawValue)
        XCTAssertFalse(fixture.runtime.events.contains("engine:gateway"))
        XCTAssertFalse(fixture.runtime.events.contains("engine:legacy"))
        let recoverable = try XCTUnwrap(CutoverJournal.read(in: directory))
        XCTAssertEqual(recoverable.status, .applying)
        XCTAssertEqual(recoverable.pending, .engine)
    }

    func testGivenLocalProxyAdoptionConfirmationWhenEmbeddedGatewayPortChangesThenApplyRequiresFreshPlan() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let directory = fixture.journalURL.deletingLastPathComponent()
        let phase1 = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1.status, .applied)
        let originalJournal = try XCTUnwrap(CutoverJournal.read(in: directory))
        try writePhase2LocalConfig(for: fixture, existing: originalJournal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)

        let preview = await fixture.makeOrchestrator().planApplyConfirmation()
        XCTAssertEqual(preview.plan.steps, [.localProxy, .finalize])
        let original = try XCTUnwrap(preview.confirmation)
        let before = try Data(contentsOf: fixture.journalURL)
        let newGateway = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 49_253, engine: .gateway)
        fixture.runtime.setGatewaySettings(newGateway)
        fixture.runtime.clearEvents()

        let rejected = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true, expectedApplyConfirmation: original
        )
        XCTAssertEqual(rejected.failureCode, CutoverError.configChanged.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), before)

        let newPlan = await fixture.makeOrchestrator().planApplyConfirmation()
        let fresh = try XCTUnwrap(newPlan.confirmation)
        let applied = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true, expectedApplyConfirmation: fresh
        )
        XCTAssertEqual(applied.status, .applied)
        XCTAssertNil(applied.failureCode)
        XCTAssertEqual(fixture.runtime.startedGatewaySettings, [newGateway, newGateway])
        XCTAssertEqual(try CutoverJournal.read(in: directory)?.originalGateway, originalJournal.originalGateway)
    }

    func testGivenStaleLocalProxyAdoptionConfirmationWhenPhase1RolledBackThenApplyRefusesFullCutover() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let journalDir = fixture.journalURL.deletingLastPathComponent()
        let phase1 = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1.status, .applied)
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        try writePhase2LocalConfig(for: fixture, existing: phase1Journal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)

        let adoptionPlan = await fixture.makeOrchestrator().run(.plan)
        XCTAssertEqual(adoptionPlan.steps, [.localProxy, .finalize])

        let rollback = await fixture.makeOrchestrator().run(.rollback)
        XCTAssertEqual(rollback.status, .rolledBack)
        let priorJournal = try Data(contentsOf: fixture.journalURL)
        let priorSettings = fixture.runtime.gatewaySettings
        let priorAccounts = fixture.runtime.importedNames
        fixture.runtime.clearEvents()

        let rejected = await fixture.makeOrchestrator().run(
            .apply, expectedApplyLocalProxyAdoption: true
        )
        XCTAssertEqual(rejected.failureCode, CutoverError.invalidState.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(fixture.runtime.gatewaySettings, priorSettings)
        XCTAssertEqual(fixture.runtime.importedNames, priorAccounts)
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), priorJournal)
    }

    func testGivenLocalProxyAdoptionOnlyRollbackWhenPhase2AlreadySettledThenRefusesWithInvalidStateWithoutTouchingPhase1() async throws {
        let fixture = try await fixture(includeLocalServices: false, localProxyPort: nil)
        let journalDir = fixture.journalURL.deletingLastPathComponent()

        let phase1Applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase1Applied.status, .applied)
        let phase1Journal = try XCTUnwrap(CutoverJournal.read(in: journalDir))

        // Settled Phase-1-only state also refuses local-proxy-adoption-only rollback.
        fixture.runtime.clearEvents()
        let phase1Rejected = await fixture.makeOrchestrator().run(.rollback, expectingLocalProxyAdoptionOnly: true)
        XCTAssertEqual(phase1Rejected.operation, .rollback)
        XCTAssertEqual(phase1Rejected.status, .applied)
        XCTAssertEqual(phase1Rejected.failureCode, CutoverError.invalidState.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(fixture.runtime.gatewaySettings.engine, .gateway)

        // Complete Phase-2 adoption so Phase-1+Phase-2 is settled (.applied, phase2Baseline == nil).
        try writePhase2LocalConfig(for: fixture, existing: phase1Journal.configuration)
        fixture.runtime.setLocalProxyPort(49_155)
        let phase2Applied = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(phase2Applied.status, .applied)
        fixture.runtime.clearEvents()

        let settledRejected = await fixture.makeOrchestrator().run(.rollback, expectingLocalProxyAdoptionOnly: true)
        XCTAssertEqual(settledRejected.operation, .rollback)
        XCTAssertEqual(settledRejected.status, .applied)
        XCTAssertEqual(settledRejected.steps, CutoverStep.allCases)
        XCTAssertEqual(settledRejected.completedSteps, CutoverStep.allCases)
        XCTAssertEqual(settledRejected.failureCode, CutoverError.invalidState.rawValue)
        XCTAssertEqual(fixture.runtime.events, [])
        XCTAssertEqual(fixture.runtime.gatewaySettings.engine, .gateway)
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(fixture.runtime.disabledServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])

        let persisted = try XCTUnwrap(CutoverJournal.read(in: journalDir))
        XCTAssertEqual(persisted.status, .applied)
        XCTAssertNil(persisted.failureCode)
        XCTAssertNil(persisted.phase2Baseline)
        XCTAssertEqual(persisted.localProxyPort, 49_155)
        XCTAssertEqual(persisted.completed, CutoverStep.allCases)

        // Active Phase-2 adoption (phase2Baseline != nil) still rolls back Phase 2 cleanly when scoped.
        let activeFixture = try await self.fixture(includeLocalServices: false, localProxyPort: nil)
        let activePhase1 = await activeFixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(activePhase1.status, .applied)
        let activeJournalDir = activeFixture.journalURL.deletingLastPathComponent()
        let activePhase1Journal = try XCTUnwrap(CutoverJournal.read(in: activeJournalDir))
        try writePhase2LocalConfig(for: activeFixture, existing: activePhase1Journal.configuration)
        activeFixture.runtime.setLocalProxyPort(49_155)
        let loaded = try XCTUnwrap(CutoverConfiguration.loadLocalProxyAdoption(activeFixture.configURL))
        let merged = try CutoverOrchestrator.mergePhase2Configuration(
            existing: activePhase1Journal.configuration,
            loaded: loaded
        )
        var interruptedPhase2 = activePhase1Journal
        interruptedPhase2.status = .applying
        interruptedPhase2.configuration = merged
        interruptedPhase2.localProxyPort = 49_155
        interruptedPhase2.loadedServices = activePhase1Journal.loadedServices + ["fixture-monitor", "fixture-proxy"]
        interruptedPhase2.completed = [.preflight, .gatewayAccounts, .retireExternalGateway, .engine]
        interruptedPhase2.pending = .localProxy
        interruptedPhase2.phase2Baseline = .init(
            configuration: activePhase1Journal.configuration,
            loadedServices: activePhase1Journal.loadedServices,
            disabledServices: activePhase1Journal.disabledServices,
            stoppedServices: activePhase1Journal.stoppedServices,
            proxyPort: activePhase1Journal.proxyPort
        )
        try CutoverFiles.write(interruptedPhase2, to: activeFixture.journalURL)
        activeFixture.runtime.clearEvents()

        let scopedRollback = await activeFixture.makeOrchestrator().run(.rollback, expectingLocalProxyAdoptionOnly: true)
        XCTAssertEqual(scopedRollback.status, .rolledBack)
        XCTAssertNil(scopedRollback.failureCode)
        XCTAssertEqual(scopedRollback.steps, [.localProxy, .finalize])
        XCTAssertEqual(activeFixture.runtime.gatewaySettings.engine, .gateway)
        let restoredPhase1 = try XCTUnwrap(CutoverJournal.read(in: activeJournalDir))
        XCTAssertEqual(restoredPhase1.status, .applied)
        XCTAssertNil(restoredPhase1.localProxyPort)
        XCTAssertNil(restoredPhase1.phase2Baseline)
    }

    private func writePhase2LocalConfig(for fixture: Fixture, existing: CutoverConfiguration) throws {
        let localRoles: [(String, CutoverConfiguration.Service.Role, Int?)] = [
            ("fixture-monitor", .localProxyMonitor, nil),
            ("fixture-proxy", .localProxy, nil),
        ]
        let localServices = try localRoles.map { label, role, port in
            let plist = fixture.root.appendingPathComponent(label + ".plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
            return CutoverConfiguration.Service(label: label, plistPath: plist.path, role: role, port: port)
        }
        try CutoverFiles.write(
            CutoverConfiguration(
                externalGatewayAuthDir: existing.externalGatewayAuthDir,
                externalServices: existing.externalServices + localServices,
                localProxyStateDirectory: nil
            ),
            to: fixture.configURL
        )
    }

    private func assertRollback(_ step: CutoverStep, events: [String]) async throws {
        let fixture = try await fixture(failing: step)
        let result = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(result.status, .rolledBack)
        XCTAssertEqual(result.failureStep, step)
        XCTAssertEqual(result.completedSteps, [])
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
        XCTAssertTrue(fixture.runtime.disabledServices.isEmpty)
        XCTAssertTrue(fixture.runtime.importedNames.isEmpty)
        let undo = fixture.runtime.events.filter { $0 == "local:stop" || $0 == "engine:legacy" || $0.hasPrefix("bootstrap:") }
        XCTAssertEqual(undo, events.filter { $0 != "gateway:stop" })
        XCTAssertEqual(fixture.runtime.gatewaySettings.engine, .legacy)
    }

    private func directory(parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let root = parent.appendingPathComponent("cutover-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func fixture(
        failing: CutoverStep? = nil,
        includeLocalServices: Bool = true,
        localProxyPort: Int? = 49_155
    ) async throws -> Fixture {
        let root = try directory()
        let roster = root.appendingPathComponent("accounts.json")
        let account = Account(alias: "fixture", email: "fixture@example.test", accountID: "fixture-id",
                              accessToken: "fixture-access", refreshToken: "fixture-refresh")
        let store = AccountStore(url: roster, ambientNativeAccountProvider: { nil })
        _ = await store.upsert(account)
        _ = await store.upsert(Account(alias: "pending", needsLogin: true))
        let external = root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        try Data(#"{"type":"claude","email":"external@example.test","access_token":"fixture-other-token"}"#.utf8)
            .write(to: external.appendingPathComponent("fixture-credential.json"))
        var roles: [(String, CutoverConfiguration.Service.Role, Int?)] = [
            ("fixture-gateway", .externalGateway, 49_154)
        ]
        if includeLocalServices {
            roles.append(("fixture-monitor", .localProxyMonitor, nil))
            roles.append(("fixture-proxy", .localProxy, nil))
        }
        let services = try roles.map { label, role, port in
            let plist = root.appendingPathComponent(label + ".plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
            return CutoverConfiguration.Service(label: label, plistPath: plist.path, role: role, port: port)
        }
        let config = root.appendingPathComponent("cutover.local.json")
        try CutoverFiles.write(CutoverConfiguration(externalGatewayAuthDir: external.path, externalServices: services,
                                                   localProxyStateDirectory: nil), to: config)
        let gateway = root.appendingPathComponent("Gateway", isDirectory: true)
        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        return .init(root: root, configURL: config,
                     runtime: StubRuntime(gateway: gateway, failing: failing, localProxyPort: localProxyPort),
                     importer: GatewayAccountImporter(accountStoreFile: roster, gatewayDataDirectory: gateway),
                     account: account, store: store, diagnosticsLog: diagnosticsLog)
    }
}

private actor CutoverAsyncGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private struct Fixture: Sendable {
    let root: URL
    let configURL: URL
    let runtime: StubRuntime
    let importer: GatewayAccountImporter
    let account: Account
    let store: AccountStore
    let diagnosticsLog: DiagnosticsLog
    var journalURL: URL { CutoverJournal.url(in: CutoverFiles.directory(in: root)) }

    func makeOrchestrator(
        diagnosticsLog: DiagnosticsLog? = nil,
        writeJournal: (@Sendable (CutoverJournal, URL) throws -> Void)? = nil
    ) -> CutoverOrchestrator {
        .init(supportDirectory: root, configurationURL: configURL, importer: importer,
              actions: runtime.actions, healthDeadline: .milliseconds(40),
              diagnosticsLog: diagnosticsLog ?? self.diagnosticsLog,
              writeJournal: writeJournal ?? { try CutoverFiles.write($0, to: $1) })
    }
}

private final class StubRuntime: CutoverServiceControlling, @unchecked Sendable {
    private struct State {
        var settings = EmbeddedGatewaySettings(port: 49_153)
        var proxyPort = 49_152
        var runningGateway = false
        var runningLocal = false
        var localProxyShutDownForTermination = false
        var localProxyPort: Int?
        var services: Set<String> = ["fixture-gateway", "fixture-monitor", "fixture-proxy"]
        var disabled: Set<String> = []
        var events: [String] = []
        var startedGatewayEngines: [CodexRoutingEngine] = []
        var startedGatewaySettings: [EmbeddedGatewaySettings] = []
        var verifiedCatalogPorts: [Int] = []
        var onIsDisabled: (@Sendable (String) throws -> Void)?
        var onDisable: (@Sendable (String) throws -> Void)?
        var onEnable: (@Sendable (String) throws -> Void)?
        var onSetEngine: (@Sendable (CodexRoutingEngine) async throws -> Void)?
        var importedCredentialsChecked = false
        var injectedRetirementFailure = false
    }
    private let lock = NSLock()
    private let gateway: URL
    private let failing: CutoverStep?
    private var state = State()

    init(gateway: URL, failing: CutoverStep?, localProxyPort: Int? = 49_155) {
        self.gateway = gateway
        self.failing = failing
        self.state.localProxyPort = localProxyPort
    }

    var gatewaySettings: EmbeddedGatewaySettings { lock.withLock { state.settings } }
    var liveServices: Set<String> { lock.withLock { state.services } }
    var disabledServices: Set<String> { lock.withLock { state.disabled } }
    var events: [String] { lock.withLock { state.events } }
    var startedGatewayEngines: [CodexRoutingEngine] { lock.withLock { state.startedGatewayEngines } }
    var startedGatewaySettings: [EmbeddedGatewaySettings] { lock.withLock { state.startedGatewaySettings } }
    var verifiedCatalogPorts: [Int] { lock.withLock { state.verifiedCatalogPorts } }
    var lastStartedGatewayEngine: CodexRoutingEngine? { lock.withLock { state.startedGatewayEngines.last } }
    var importedNames: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: gateway.appendingPathComponent("auth").path)) ?? [])
    }
    func record(_ event: String) { lock.withLock { state.events.append(event) } }
    func clearEvents() {
        lock.withLock {
            state.events = []
            state.startedGatewayEngines = []
            state.startedGatewaySettings = []
            state.verifiedCatalogPorts = []
        }
    }
    func setLocalProxyPort(_ port: Int?) { lock.withLock { state.localProxyPort = port } }
    func setGatewaySettings(_ settings: EmbeddedGatewaySettings) { lock.withLock { state.settings = settings } }
    func setProxyPort(_ port: Int) { lock.withLock { state.proxyPort = port } }
    func preDisable(_ label: String, unload: Bool = true) {
        lock.withLock {
            state.disabled.insert(label)
            if unload { state.services.remove(label) }
        }
    }
    func setOnIsDisabled(_ handler: (@Sendable (String) throws -> Void)?) { lock.withLock { state.onIsDisabled = handler } }
    func setOnDisable(_ handler: (@Sendable (String) throws -> Void)?) { lock.withLock { state.onDisable = handler } }
    func setOnEnable(_ handler: (@Sendable (String) throws -> Void)?) { lock.withLock { state.onEnable = handler } }
    func setOnSetEngine(_ handler: (@Sendable (CodexRoutingEngine) async throws -> Void)?) { lock.withLock { state.onSetEngine = handler } }

    func isLoaded(_ label: String) async throws -> Bool {
        try lock.withLock {
            if label == "fixture-gateway", failing == .retireExternalGateway,
               state.importedCredentialsChecked, !state.injectedRetirementFailure {
                state.injectedRetirementFailure = true
                throw CutoverError.serviceUnavailable
            }
            return state.services.contains(label)
        }
    }

    func isDisabled(_ label: String) async throws -> Bool {
        let hook = lock.withLock { state.onIsDisabled }
        try hook?(label)
        return lock.withLock { state.disabled.contains(label) }
    }

    func disable(_ label: String) async throws {
        let hook = lock.withLock { state.onDisable }
        try hook?(label)
        lock.withLock {
            state.disabled.insert(label)
            state.events.append("disable:\(label)")
        }
    }

    func enable(_ label: String) async throws {
        let hook = lock.withLock { state.onEnable }
        try hook?(label)
        lock.withLock {
            state.disabled.remove(label)
            state.events.append("enable:\(label)")
        }
    }

    func bootout(_ label: String) async throws {
        lock.withLock {
            state.services.remove(label)
            state.events.append("bootout:\(label)")
        }
    }

    func bootstrap(_ plistPath: String) async throws {
        let label = URL(fileURLWithPath: plistPath).deletingPathExtension().lastPathComponent
        lock.withLock {
            state.services.insert(label)
            state.events.append("bootstrap:\(label)")
        }
    }

    private func isListening(_ port: Int) -> Bool {
        lock.withLock {
            switch port {
            case state.proxyPort: true
            case state.settings.port: state.runningGateway
            case 49_154: state.services.contains("fixture-gateway")
            case 49_155: state.runningLocal || state.services.contains("fixture-proxy")
            default: false
            }
        }
    }

    var actions: CutoverOrchestrator.Actions {
        let configuredLocalPort = lock.withLock { state.localProxyPort }
        return .init(gatewaySettings: { self.gatewaySettings }, saveGatewaySettings: { settings in
            self.lock.withLock {
                self.state.settings = settings
                self.state.events.append("settings:\(settings.engine.rawValue)")
            }
        }, startGateway: { settings in
            self.lock.withLock {
                self.state.startedGatewayEngines.append(settings.engine)
                self.state.startedGatewaySettings.append(settings)
                if !self.state.runningGateway { self.state.events.append("gateway:start") }
                self.state.runningGateway = true
            }
            try FileManager.default.createDirectory(at: self.gateway.appendingPathComponent("auth"), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }, stopGateway: {
            self.lock.withLock {
                if self.state.runningGateway { self.state.events.append("gateway:stop") }
                self.state.runningGateway = false
            }
        }, gatewayCredentials: {
            let names = self.importedNames
            if !names.isEmpty { self.lock.withLock { self.state.importedCredentialsChecked = true } }
            return self.failing == .gatewayAccounts ? [] : names
        }, setEngine: { engine, expectedPort in
            let hook = self.lock.withLock { self.state.onSetEngine }
            try await hook?(engine)
            if let expectedPort, self.lock.withLock({ self.state.proxyPort }) != expectedPort {
                throw CutoverError.configChanged
            }
            self.record("engine:\(engine.rawValue)")
        }, catalogHealthy: { port, engine in
            self.lock.withLock { self.state.verifiedCatalogPorts.append(port) }
            return engine == .legacy || self.failing != .engine
        }, proxyPort: { self.lock.withLock { self.state.proxyPort } },
           configuredProxyPort: { self.lock.withLock { self.state.proxyPort } },
           localProxyPort: configuredLocalPort, validateLocalProxy: { _ in }, startLocalProxy: { _, _ in
            try self.lock.withLock {
                guard !self.state.localProxyShutDownForTermination else { throw CutoverError.unavailable }
                self.state.events.append("local:start")
                self.state.runningLocal = true
            }
        }, stopLocalProxy: {
            self.lock.withLock {
                self.state.events.append("local:stop")
                self.state.runningLocal = false
            }
        }, shutdownLocalProxyForTermination: {
            self.lock.withLock {
                self.state.localProxyShutDownForTermination = true
                self.state.events.append("local:shutdown-termination")
                self.state.runningLocal = false
            }
        }, localProxyReady: {
            self.lock.withLock { self.state.runningLocal && self.failing != .localProxy }
        }, serviceController: self, portIsFree: { !self.isListening($0) }, portIsListening: { self.isListening($0) })
    }
}
