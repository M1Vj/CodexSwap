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
        XCTAssertEqual(fixture.runtime.events, ["gateway:start", "gateway:stop", "bootout:fixture-gateway", "gateway:start",
                                               "settings:gateway", "engine:gateway", "bootout:fixture-monitor",
                                               "bootout:fixture-proxy", "local:start"])
        XCTAssertEqual(fixture.runtime.importedNames.count, 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.journalURL.path)[.posixPermissions] as? Int, 0o600)
        fixture.runtime.clearEvents()
        let repeatApply = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(repeatApply, result)
        XCTAssertEqual(fixture.runtime.events, [])

        let result2 = await fixture.makeOrchestrator().run(.rollback)
        XCTAssertEqual(result2.status, .rolledBack)
        XCTAssertEqual(result2.completedSteps, [])
        XCTAssertTrue(fixture.runtime.importedNames.isEmpty)
        XCTAssertEqual(fixture.runtime.events, ["local:stop", "bootstrap:fixture-proxy", "bootstrap:fixture-monitor",
                                               "settings:legacy", "engine:legacy", "gateway:stop", "bootstrap:fixture-gateway",
                                               "settings:legacy"])
        let journal = try XCTUnwrap(CutoverJournal.read(in: fixture.journalURL.deletingLastPathComponent()))
        let archive = fixture.journalURL.deletingLastPathComponent().appendingPathComponent("retired-\(journal.id.uuidString)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).count, 2)
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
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
        try await controller.bootout("fixture.example")
        try await controller.bootstrap("/fixtures/fixture.example.plist")
        XCTAssertEqual(fixture.runtime.events, ["print gui/502/fixture.example", "bootout gui/502/fixture.example",
                                               "bootstrap gui/502 /fixtures/fixture.example.plist"])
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
        let command = CutoverCommand(supportDirectory: fixture.root)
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

    private func assertRollback(_ step: CutoverStep, events: [String]) async throws {
        let fixture = try await fixture(failing: step)
        let result = await fixture.makeOrchestrator().run(.apply)
        XCTAssertEqual(result.status, .rolledBack)
        XCTAssertEqual(result.failureStep, step)
        XCTAssertEqual(result.completedSteps, [])
        XCTAssertEqual(fixture.runtime.liveServices, ["fixture-gateway", "fixture-monitor", "fixture-proxy"])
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

    private func fixture(failing: CutoverStep? = nil) async throws -> Fixture {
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
        let roles: [(String, CutoverConfiguration.Service.Role, Int?)] = [
            ("fixture-gateway", .externalGateway, 49_154), ("fixture-monitor", .localProxyMonitor, nil), ("fixture-proxy", .localProxy, nil)
        ]
        let services = try roles.map { label, role, port in
            let plist = root.appendingPathComponent(label + ".plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0).write(to: plist)
            return CutoverConfiguration.Service(label: label, plistPath: plist.path, role: role, port: port)
        }
        let config = root.appendingPathComponent("cutover.local.json")
        try CutoverFiles.write(CutoverConfiguration(externalGatewayAuthDir: external.path, externalServices: services,
                                                   localProxyStateDirectory: nil), to: config)
        let gateway = root.appendingPathComponent("Gateway", isDirectory: true)
        return .init(root: root, configURL: config, runtime: StubRuntime(gateway: gateway, failing: failing),
                     importer: GatewayAccountImporter(accountStoreFile: roster, gatewayDataDirectory: gateway),
                     account: account, store: store)
    }
}

private struct Fixture {
    let root: URL
    let configURL: URL
    let runtime: StubRuntime
    let importer: GatewayAccountImporter
    let account: Account
    let store: AccountStore
    var journalURL: URL { CutoverJournal.url(in: CutoverFiles.directory(in: root)) }

    func makeOrchestrator() -> CutoverOrchestrator {
        .init(supportDirectory: root, configurationURL: configURL, importer: importer,
              actions: runtime.actions, healthDeadline: .milliseconds(40))
    }
}

private final class StubRuntime: CutoverServiceControlling, @unchecked Sendable {
    private struct State {
        var settings = EmbeddedGatewaySettings(port: 49_153)
        var runningGateway = false
        var runningLocal = false
        var services: Set<String> = ["fixture-gateway", "fixture-monitor", "fixture-proxy"]
        var events: [String] = []
        var importedCredentialsChecked = false
        var injectedRetirementFailure = false
    }
    private let lock = NSLock()
    private let gateway: URL
    private let failing: CutoverStep?
    private var state = State()

    init(gateway: URL, failing: CutoverStep?) {
        self.gateway = gateway
        self.failing = failing
    }

    var gatewaySettings: EmbeddedGatewaySettings { lock.withLock { state.settings } }
    var liveServices: Set<String> { lock.withLock { state.services } }
    var events: [String] { lock.withLock { state.events } }
    var importedNames: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: gateway.appendingPathComponent("auth").path)) ?? [])
    }
    func record(_ event: String) { lock.withLock { state.events.append(event) } }
    func clearEvents() { lock.withLock { state.events = [] } }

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
            case 49_152: true
            case 49_153: state.runningGateway
            case 49_154: state.services.contains("fixture-gateway")
            case 49_155: state.runningLocal || state.services.contains("fixture-proxy")
            default: false
            }
        }
    }

    var actions: CutoverOrchestrator.Actions {
        .init(gatewaySettings: { self.gatewaySettings }, saveGatewaySettings: { settings in
            self.lock.withLock {
                self.state.settings = settings
                self.state.events.append("settings:\(settings.engine.rawValue)")
            }
        }, startGateway: { _ in
            self.lock.withLock {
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
        }, setEngine: { engine in self.record("engine:\(engine.rawValue)") }, catalogHealthy: { _, engine in
            engine == .legacy || self.failing != .engine
        }, proxyPort: { 49_152 }, localProxyPort: 49_155, validateLocalProxy: { _ in }, startLocalProxy: { _, _ in
            self.lock.withLock {
                self.state.events.append("local:start")
                self.state.runningLocal = true
            }
        }, stopLocalProxy: {
            self.lock.withLock {
                self.state.events.append("local:stop")
                self.state.runningLocal = false
            }
        }, localProxyReady: {
            self.lock.withLock { self.state.runningLocal && self.failing != .localProxy }
        }, serviceController: self, portIsFree: { !self.isListening($0) }, portIsListening: { self.isListening($0) })
    }
}
