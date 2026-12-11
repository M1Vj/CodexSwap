import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class GatewaySettingsViewModelTests: XCTestCase {
    private var directory: URL!
    private var store: GatewaySettingsStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexswap-policy-\(UUID().uuidString)", isDirectory: true)
        store = GatewaySettingsStore(url: directory.appendingPathComponent("gateway-settings.json"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel(
        locked: Bool = false,
        runtime: GatewayRuntime = GatewayRuntime(),
        settingsStore: GatewaySettingsStore? = nil,
        actions: GatewayViewModelActions = GatewayViewModelActions()
    ) -> GatewayViewModel {
        GatewayViewModel(
            runtime: runtime,
            legacyJournalStatus: locked ? .applying : .absent,
            settingsStore: settingsStore ?? store,
            actions: actions
        )
    }

    private func waitForSave(_ model: GatewayViewModel) async throws {
        for _ in 0..<40 where model.routingSaveStatus == .pending {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<100 where await !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Atomic policy persistence

    func testGivenRapidEditsAcrossEverySectionWhenDebounceElapsesThenOneSavePersistsThemAllWithoutClobberingEndpointSettings() async throws {
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 61_234))
        let model = makeModel()

        model.updateRouting { $0.strategy = .fillFirst }
        model.updateNetwork { $0.proxyURL = "socks5://127.0.0.1:1080" }
        model.updateProviders { $0.codexOptimizeMultiAgentV2 = true }
        model.updateModelRules { $0.excludedModels.append(.init(channel: .codex, pattern: "gpt-5-codex-mini")) }
        model.setPollSeconds(60)
        XCTAssertEqual(model.routingSaveStatus, .pending)
        XCTAssertNil(try store.load()?.network.proxyURL.nilIfEmpty)

        try await waitForSave(model)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.routing.strategy, .fillFirst)
        XCTAssertEqual(stored.network.proxyURL, "socks5://127.0.0.1:1080")
        XCTAssertTrue(stored.providers.codexOptimizeMultiAgentV2)
        XCTAssertEqual(stored.modelRules.excludedModels.map(\.pattern), ["gpt-5-codex-mini"])
        XCTAssertEqual(stored.pollSeconds, 60)
        XCTAssertEqual(stored.port, 61_234)
        XCTAssertFalse(stored.embeddedGatewayEnabled)
        XCTAssertEqual(model.configuration, stored)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
    }

    func testGivenEndpointWrittenAfterPolicyEditWhenSavingThenNewPortSurvives() async throws {
        let model = makeModel()
        model.updateNetwork { $0.passthroughHeaders = true }
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 60_001, pollSeconds: 90))

        try await waitForSave(model)
        let stored = try XCTUnwrap(store.load())
        XCTAssertTrue(stored.network.passthroughHeaders)
        XCTAssertEqual(stored.port, 60_001)
        XCTAssertFalse(stored.embeddedGatewayEnabled)
        XCTAssertEqual(stored.pollSeconds, GatewayConfiguration.defaultPollSeconds)
        XCTAssertEqual(model.configuration, stored)
    }

    func testGivenOutOfRangePollSecondsWhenSetThenValueIsClampedBeforePersisting() async throws {
        let model = makeModel()
        model.setPollSeconds(5)
        XCTAssertEqual(model.configuration.pollSeconds, 15)
        model.setPollSeconds(9000)
        XCTAssertEqual(model.configuration.pollSeconds, 300)
        try await waitForSave(model)
        XCTAssertEqual(try store.load()?.pollSeconds, 300)
    }

    func testGivenInvalidDraftValuesWhenUpdatingSectionsThenTheyAreNormalized() {
        let model = makeModel()
        model.updateNetwork { $0.proxyURL = "http://user:pw@proxy.local"; $0.streamKeepaliveSeconds = 999 }
        XCTAssertEqual(model.configuration.network.proxyURL, "")
        XCTAssertEqual(model.configuration.network.streamKeepaliveSeconds, 120)
        model.updateProviders { $0.codexWebSearchCacheLimit = 1 }
        XCTAssertEqual(model.configuration.providers.codexWebSearchCacheLimit, 64)
        model.updateModelRules {
            $0.aliases.append(.init(channel: .codex, name: "bad name", alias: "x"))
            $0.aliases.append(.init(channel: .codex, name: "gpt-5", alias: "fast"))
        }
        XCTAssertEqual(model.configuration.modelRules.aliases.map(\.alias), ["fast"])
        model.cancelPendingRoutingSave()
    }

    func testGivenUnchangedValuesWhenUpdatingEverySectionThenNoSaveIsScheduled() {
        let model = makeModel()
        model.updateNetwork { $0.responseCompressionEnabled = true }
        model.updateProviders { $0.antigravityCredits = true }
        model.updateModelRules { $0.aliases = [] }
        model.setPollSeconds(GatewayConfiguration.defaultPollSeconds)
        model.restoreDefaultNetwork()
        model.restoreDefaultProviders()
        model.clearModelRules()
        XCTAssertEqual(model.routingSaveStatus, .idle)
        XCTAssertNil(model.routingSaveTask)
    }

    func testGivenCustomPoliciesWhenRestoringDefaultsThenEachSectionResetsIndependently() async throws {
        let model = makeModel()
        model.updateNetwork { $0.tlsHandshakeTimeoutSeconds = 30 }
        model.updateProviders { $0.claudeToolSearch = true; $0.xaiInjectXSearch = true }
        model.updateModelRules { $0.excludedModels.append(.init(channel: .claude, pattern: "claude-*")) }

        model.restoreDefaultProviders(.claude)
        XCTAssertFalse(model.configuration.providers.claudeToolSearch)
        XCTAssertTrue(model.configuration.providers.xaiInjectXSearch)

        model.restoreDefaultNetwork()
        XCTAssertTrue(GatewayNetworkPresentation.isDefault(model.configuration.network))
        XCTAssertFalse(GatewayModelRulesPresentation.isEmpty(model.configuration.modelRules))

        model.clearModelRules()
        model.restoreDefaultProviders()
        try await waitForSave(model)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.network, GatewayNetworkOptions())
        XCTAssertEqual(stored.providers, GatewayProviderOptions())
        XCTAssertEqual(stored.modelRules, GatewayModelRulesOptions())
    }

    // MARK: Gateway settings lock

    func testGivenUnlockedGatewayWhenEditingEndpointThenChangesAreAllowed() throws {
        let model = makeModel()
        XCTAssertFalse(model.isGatewayEditLocked)
        XCTAssertTrue(model.canChangeGatewayEndpoint)

        model.setPort("60123")

        XCTAssertEqual(model.configuration.port, 60_123)
        XCTAssertEqual(try store.load()?.port, 60_123)
    }

    func testGivenInterruptedLegacyJournalWhenEditingEndpointThenChangesAreBlocked() throws {
        let model = makeModel(locked: true)
        let initialConfiguration = model.configuration
        XCTAssertTrue(model.isGatewayEditLocked)
        XCTAssertFalse(model.canChangeGatewayEndpoint)
        XCTAssertEqual(model.gatewayEditLockReason, "A previous migration was interrupted.")

        model.setPort("60123")
        model.setEnabled(!initialConfiguration.embeddedGatewayEnabled)

        XCTAssertEqual(model.configuration, initialConfiguration)
        XCTAssertNil(try store.load())
    }

    func testGivenAccountOperationInFlightWhenEditingEndpointThenChangesAreBlockedUntilItSettles() async throws {
        let gate = AsyncCancellationGate()
        let model = makeModel(actions: GatewayViewModelActions(
            verifyAccount: { _ in
                try await gate.wait()
                return GatewayCredentialVerificationResult(verified: true)
            }
        ))
        XCTAssertTrue(model.canChangeGatewayEndpoint)

        model.perform(.verify, on: account())
        try await waitUntil { await gate.isWaiting() }
        XCTAssertTrue(model.accountOperationInFlight)
        XCTAssertFalse(model.isGatewayEditLocked)
        XCTAssertFalse(model.canChangeGatewayEndpoint)

        let initialConfiguration = model.configuration
        model.setPort("60123")
        model.setEnabled(!initialConfiguration.embeddedGatewayEnabled)
        XCTAssertEqual(model.configuration, initialConfiguration)
        XCTAssertNil(try store.load())

        await gate.resume()
        try await waitUntil { !model.accountOperationInFlight }
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertTrue(model.canChangeGatewayEndpoint)
    }

    func testGivenRollbackFailedAndUnreadableJournalsWhenPresentedThenRecoveryCopyIsDistinctAndActionable() {
        let journalURL = directory
            .appendingPathComponent("Cutover", isDirectory: true)
            .appendingPathComponent("journal.json")
        func model(_ status: LocalProxyLifecycle.LegacyJournalStatus) -> GatewayViewModel {
            GatewayViewModel(runtime: GatewayRuntime(), legacyJournalStatus: status,
                             settingsStore: store, legacyJournalURL: journalURL)
        }
        let interrupted = model(.applying)
        let rollbackFailed = model(.rollbackFailed)
        let unreadable = model(.unreadable)

        XCTAssertEqual(rollbackFailed.gatewayStartupBlockReason, "A previous migration rollback failed.")
        XCTAssertEqual(unreadable.gatewayStartupBlockReason, "The previous migration journal could not be verified.")

        let rollbackGuidance = rollbackFailed.gatewayRecoveryGuidance
        let unreadableGuidance = unreadable.gatewayRecoveryGuidance
        XCTAssertNotNil(rollbackGuidance)
        XCTAssertNotNil(unreadableGuidance)
        XCTAssertNotEqual(rollbackGuidance, unreadableGuidance)
        XCTAssertNotEqual(rollbackGuidance, interrupted.gatewayRecoveryGuidance)

        XCTAssertTrue(rollbackGuidance?.contains("retry rollback") == true)
        XCTAssertTrue(rollbackGuidance?.contains("previous build") == true)

        XCTAssertEqual(unreadable.legacyJournalURL, journalURL)
        XCTAssertTrue(unreadableGuidance?.contains(unreadable.legacyJournalDisplayPath) == true)
        XCTAssertTrue(unreadableGuidance?.contains("Cutover/journal.json") == true)
        XCTAssertTrue(unreadableGuidance?.contains("Reveal the journal") == true)
        XCTAssertTrue(unreadableGuidance?.contains("docs/CLIPROXYAPI-GATEWAY.md") == true)
        XCTAssertFalse(unreadableGuidance?.contains("open the previous build") == true)

        XCTAssertNil(model(.absent).gatewayRecoveryGuidance)
        XCTAssertNil(model(.applied).gatewayRecoveryGuidance)
        XCTAssertNil(model(.rolledBack).gatewayRecoveryGuidance)
    }

    func testGivenFrontDoorProxyPortWhenSavingTheSameGatewayPortThenItIsRejectedInline() throws {
        let model = makeModel()
        model.setFrontDoorProxyPort(61_000)
        let initialConfiguration = model.configuration

        model.setPort("61000")

        XCTAssertEqual(model.configuration, initialConfiguration)
        XCTAssertNil(try store.load())
        XCTAssertEqual(model.settingsError, GatewayViewModel.frontDoorPortConflictMessage(61_000))

        model.setPort("61001")

        XCTAssertEqual(model.configuration.port, 61_001)
        XCTAssertEqual(try store.load()?.port, 61_001)
        XCTAssertNil(model.settingsError)
    }

    func testGivenNoFrontDoorProxyPortWhenSavingAnyValidPortThenItIsAccepted() throws {
        let model = makeModel()
        XCTAssertNil(model.frontDoorProxyPort)

        model.setPort(String(Settings.defaultProxyPort))

        XCTAssertEqual(model.configuration.port, Settings.defaultProxyPort)
        XCTAssertNil(model.settingsError)
    }

    func testGivenFrontDoorOnDefaultGatewayPortWhenStartingWithoutSavedSettingsThenGatewayAvoidsIt() {
        let model = makeModel()
        model.start(avoidingProxyPort: EmbeddedGatewaySettings.defaultPort)
        defer { _ = model.prepareForQuit() }

        XCTAssertEqual(model.frontDoorProxyPort, EmbeddedGatewaySettings.defaultPort)
        XCTAssertNotEqual(model.configuration.port, EmbeddedGatewaySettings.defaultPort)
        XCTAssertNil(model.settingsError)
    }

    func testGivenLegacyCollidingPortWhenSavingRoutingOrFlushingOnQuitThenMigratedPortIsPreserved() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyJSON = Data(#"{"engine":"legacy","embeddedGatewayEnabled":false,"port":58433}"#.utf8)
        let settingsURL = directory.appendingPathComponent("gateway-settings.json")
        try legacyJSON.write(to: settingsURL)

        let model = makeModel()
        model.start(avoidingProxyPort: 58_433)
        XCTAssertEqual(model.configuration.port, 58_434)

        // Quit-time flush must keep the migrated non-colliding port instead of writing 58433 back.
        model.updateRouting { $0.strategy = .fillFirst }
        model.flushPendingPolicyOnQuit()
        XCTAssertEqual(try store.load()?.port, 58_434)
        XCTAssertEqual(try store.load()?.routing.strategy, .fillFirst)

        // Reset disk back to legacy 58433 and verify debounced saveRouting() also preserves 58434.
        try legacyJSON.write(to: settingsURL)
        model.updateRouting { $0.strategy = .weightedRoundRobin }
        model.saveRouting()
        XCTAssertEqual(model.configuration.port, 58_434)
        XCTAssertEqual(try store.load()?.port, 58_434)
        XCTAssertEqual(try store.load()?.routing.strategy, .weightedRoundRobin)
        _ = model.prepareForQuit()
    }

    func testGivenLocalProxyRestoreFeedbackWhenRetrySettlesThenTheModelClearsIt() {
        let model = makeModel()
        XCTAssertNil(model.localProxyRestoreError)
        XCTAssertFalse(model.retryingLocalProxyRestore)

        let message = "The local proxy did not start."
        model.setLocalProxyRestoreError(message)
        model.setRetryingLocalProxyRestore(true)
        XCTAssertEqual(model.localProxyRestoreError, message)
        XCTAssertTrue(model.retryingLocalProxyRestore)

        model.setLocalProxyRestoreError(nil)
        model.setRetryingLocalProxyRestore(false)
        XCTAssertNil(model.localProxyRestoreError)
        XCTAssertFalse(model.retryingLocalProxyRestore)
    }

    func testGivenGatewayEditLockWhenEditingAnyPolicyThenNothingChangesOrPersists() async throws {
        let terminatingModel = makeModel()
        terminatingModel.setTerminating(true)
        for model in [makeModel(locked: true), terminatingModel] {
            XCTAssertFalse(model.canEditRouting)
            let before = model.configuration

            model.updateNetwork { $0.passthroughHeaders = true }
            model.updateProviders { $0.codexEnableApplyPatch = true }
            model.updateModelRules { $0.excludedModels.append(.init(channel: .codex, pattern: "x")) }
            model.setPollSeconds(120)
            model.restoreDefaultProviders(.codex)
            model.clearModelRules()

            XCTAssertEqual(model.configuration, before)
            XCTAssertEqual(model.routingSaveStatus, .idle)
            XCTAssertNil(model.routingSaveTask)
        }
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertNil(try store.load())
    }

    func testGivenPendingPolicySaveWhenQuitIsRefusedThenTheDraftIsSaved() throws {
        let model = makeModel()
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: false))
        model.updateProviders { $0.codexResponseSteering = true }
        XCTAssertNotNil(model.routingSaveTask)

        model.setTerminating(true)
        model.saveRouting()
        XCTAssertEqual(model.routingSaveStatus, .pending)
        XCTAssertNotNil(model.routingSaveTask)
        XCTAssertFalse(model.canEditRouting)
        XCTAssertNil(try store.load())

        model.setTerminating(false)
        XCTAssertNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
        XCTAssertEqual(try store.load()?.providers.codexResponseSteering, true)
    }

    func testGivenPendingPolicySaveWhenQuittingThenEditsFlushWithoutInvokingConfigure() async throws {
        let configured = ActionRecorder<EmbeddedGatewaySettings>()
        let model = makeModel(actions: GatewayViewModelActions(
            configure: { await configured.record($0) }
        ))
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 61_444))
        model.updateNetwork { $0.streamBootstrapRetries = 2; $0.kvStoreDisabled = true }
        model.updateRouting { $0.strategy = .weightedRoundRobin }
        model.updateProviders { $0.claudeSessionDatePinDays = 14 }
        model.updateModelRules { $0.excludedModels.append(.init(channel: .kimiAI, pattern: "kimi-old-*")) }
        model.setPollSeconds(90)
        XCTAssertNotNil(model.routingSaveTask)

        _ = model.prepareForQuit()
        XCTAssertNil(model.routingSaveTask)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.network.streamBootstrapRetries, 2)
        XCTAssertTrue(stored.network.kvStoreDisabled)
        XCTAssertEqual(stored.routing.strategy, .weightedRoundRobin)
        XCTAssertEqual(stored.providers.claudeSessionDatePinDays, 14)
        XCTAssertEqual(stored.modelRules.excludedModels.map(\.id), ["kimi-ai:kimi-old-*"])
        XCTAssertEqual(stored.pollSeconds, 90)
        XCTAssertEqual(stored.port, 61_444)
        XCTAssertTrue(stored.embeddedGatewayEnabled)

        try await Task.sleep(for: .milliseconds(550))
        let recorded = await configured.values
        XCTAssertTrue(recorded.isEmpty, "prepareForQuit must not invoke configure/apply")
    }

    func testGivenEnabledGatewayWhenSaveRoutingRunsThenStatusIsAppliedAndConfigureIsInvoked() async throws {
        let configured = ActionRecorder<EmbeddedGatewaySettings>()
        let synced = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            configure: { await configured.record($0) },
            syncModelCatalog: { await synced.increment() }
        ))
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 60_555))
        model.updateRouting { $0.strategy = .fillFirst }
        XCTAssertEqual(model.routingSaveStatus, .pending)

        model.saveRouting()
        XCTAssertEqual(model.routingSaveStatus, .applied)
        try await waitUntil {
            let count = await configured.count()
            return count == 1
        }
        let calls = await configured.values
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.embeddedGatewayEnabled, true)
        XCTAssertEqual(calls.first?.port, 60_555)
        XCTAssertEqual(calls.first?.routing.strategy, .fillFirst)
        try await waitUntil {
            let syncCount = await synced.value
            return syncCount == 1
        }
    }

    func testGivenSaveFailureWithPendingPolicyThenPendingStatusIsPreservedAndSuccessMergesCleanly() async throws {
        // Create a regular file where the store directory would be, forcing GatewaySettingsStore.save to throw.
        let blockingFile = directory.appendingPathComponent("not-a-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: blockingFile)
        let failingStore = GatewaySettingsStore(url: blockingFile.appendingPathComponent("gateway-settings.json"))

        let failingModel = makeModel(settingsStore: failingStore)
        failingModel.updateRouting { $0.strategy = .fillFirst }
        XCTAssertNotNil(failingModel.routingSaveTask)
        XCTAssertEqual(failingModel.routingSaveStatus, .pending)

        failingModel.setPort("59222")
        XCTAssertEqual(failingModel.settingsError, GatewayError.settingsUnavailable.localizedDescription)
        XCTAssertNotNil(failingModel.routingSaveTask, "failed save(_:) must not cancel pending policy timer")
        XCTAssertEqual(failingModel.routingSaveStatus, .pending, "failed save(_:) must preserve pending status")
        failingModel.cancelPendingRoutingSave()

        // Now verify success merges pending policy and reports .applied when gateway is enabled.
        let configured = ActionRecorder<EmbeddedGatewaySettings>()
        let model = makeModel(actions: GatewayViewModelActions(
            configure: { await configured.record($0) }
        ))
        model.updateModelRules { $0.aliases.append(.init(channel: .claude, name: "claude-sonnet-4", alias: "sonnet")) }
        XCTAssertEqual(model.routingSaveStatus, .pending)
        model.setEnabled(true)
        XCTAssertNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .applied)
        let stored = try XCTUnwrap(store.load())
        XCTAssertTrue(stored.embeddedGatewayEnabled)
        XCTAssertEqual(stored.modelRules.aliases.map(\.alias), ["sonnet"])
        try await waitUntil {
            let count = await configured.count()
            return count == 1
        }
    }

    func testGivenApplyCalledWhileCatalogAndDefinitionsActiveThenCatalogResetsAndReloadCancels() async throws {
        let gate = AsyncCancellationGate()
        let listed = ActionCounter()
        let model = makeModel(
            runtime: GatewayRuntime(.running),
            actions: GatewayViewModelActions(
                listModels: {
                    await listed.increment()
                    return [GatewayModelDescriptor(id: "gpt-5.4", ownedBy: "openai")]
                },
                refreshModelDefinitions: {
                    try await gate.wait()
                }
            )
        )
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        model.updateModelCatalog(.loaded([GatewayModelDescriptor(id: "old-model")], updatedAt: Date()))
        model.updateAccountActionFeedback(GatewayAccountActionFeedback(tone: .success, message: "Old feedback"))
        model.reloadModelDefinitions()
        try await waitUntil { await gate.isWaiting() }
        XCTAssertTrue(model.modelDefinitionsRefreshing)

        model.apply()
        XCTAssertEqual(model.modelCatalog, .idle)
        XCTAssertNil(model.modelDefinitionsTask)
        XCTAssertFalse(model.modelDefinitionsRefreshing)
        XCTAssertNil(model.modelDefinitionsStatus)
        XCTAssertNil(model.accountActionFeedback)
        try await waitUntil { await gate.wasCancelled() }
        let listCount = await listed.value
        XCTAssertEqual(listCount, 0)
    }

    func testGivenPendingPolicySaveWhenSavingTheEndpointThenDraftPoliciesRideAlong() throws {
        let model = makeModel()
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: false))
        model.updateModelRules { $0.aliases.append(.init(channel: .claude, name: "claude-sonnet-4", alias: "sonnet")) }
        model.setPort("59124")
        XCTAssertNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.port, 59_124)
        XCTAssertEqual(stored.modelRules.aliases.map(\.alias), ["sonnet"])
    }

    // MARK: Model definitions reload

    func testGivenGatewayNotServingWhenReloadingDefinitionsThenNothingStarts() {
        let model = makeModel()
        XCTAssertFalse(model.canReloadModelDefinitions)
        model.reloadModelDefinitions()
        XCTAssertFalse(model.modelDefinitionsRefreshing)
        XCTAssertNil(model.modelDefinitionsTask)
        XCTAssertNil(model.modelDefinitionsStatus)
    }

    func testGivenServingGatewayWithoutManagedProcessWhenReloadingDefinitionsThenSanitizedFailureIsShown() async throws {
        let model = makeModel(runtime: GatewayRuntime(.running))
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        XCTAssertTrue(model.canReloadModelDefinitions)

        model.reloadModelDefinitions()
        XCTAssertTrue(model.modelDefinitionsRefreshing)
        XCTAssertFalse(model.canReloadModelDefinitions)
        model.reloadModelDefinitions()

        try await waitUntil { !model.modelDefinitionsRefreshing }
        XCTAssertNil(model.modelDefinitionsTask)
        XCTAssertEqual(model.modelDefinitionsStatus,
                       .failed(GatewayModelDefinitionsStatus.failureMessage(for: GatewayError.unavailable)))
        XCTAssertEqual(model.modelCatalog, .idle)
    }

    func testGivenLockedGatewayWhenReloadingDefinitionsThenLockIsRespected() {
        let model = makeModel(locked: true, runtime: GatewayRuntime(.running))
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        XCTAssertFalse(model.canReloadModelDefinitions)
        model.reloadModelDefinitions()
        XCTAssertNil(model.modelDefinitionsTask)
    }

    func testGivenReloadInFlightWhenQuittingThenItIsCancelledWithoutStatus() async throws {
        let gate = AsyncCancellationGate()
        let listed = ActionCounter()
        let model = makeModel(
            runtime: GatewayRuntime(.running),
            actions: GatewayViewModelActions(
                listModels: {
                    await listed.increment()
                    return []
                },
                refreshModelDefinitions: {
                    try await gate.wait()
                }
            )
        )
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        model.reloadModelDefinitions()
        try await waitUntil { await gate.isWaiting() }
        XCTAssertTrue(model.modelDefinitionsRefreshing)

        let reload = try XCTUnwrap(model.modelDefinitionsTask)
        _ = model.prepareForQuit()
        await reload.value
        XCTAssertFalse(model.modelDefinitionsRefreshing)
        XCTAssertNil(model.modelDefinitionsTask)
        XCTAssertNil(model.modelDefinitionsStatus)
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled)
        let listCount = await listed.value
        XCTAssertEqual(listCount, 0)
    }

    func testGivenServingGatewayWhenReloadModelDefinitionsSucceedsThenStatusIsReloadedAndCatalogRefreshes() async throws {
        let expectedModels = [
            GatewayModelDescriptor(id: "gpt-5.4", ownedBy: "openai"),
            GatewayModelDescriptor(id: "claude-opus-5", ownedBy: "anthropic"),
        ]
        let refreshCalls = ActionCounter()
        let listCalls = ActionCounter()
        let model = makeModel(
            runtime: GatewayRuntime(.running),
            actions: GatewayViewModelActions(
                listModels: {
                    await listCalls.increment()
                    return expectedModels
                },
                refreshModelDefinitions: {
                    await refreshCalls.increment()
                }
            )
        )
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        model.reloadModelDefinitions()

        try await waitUntil {
            if case .loaded = model.modelCatalog { return !model.modelDefinitionsRefreshing }
            return false
        }
        XCTAssertEqual(model.modelDefinitionsStatus, .reloaded)
        if case let .loaded(loadedModels, _) = model.modelCatalog {
            XCTAssertEqual(loadedModels, expectedModels)
        } else {
            XCTFail("Expected .loaded catalog after definitions reload, got \(model.modelCatalog)")
        }
        let refreshCount = await refreshCalls.value
        let listCount = await listCalls.value
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(listCount, 1)
    }

    func testGivenReloadInFlightWhenQuittingThenItIsCancelled() {
        let model = makeModel(runtime: GatewayRuntime(.running))
        model.adoptConfiguration(EmbeddedGatewaySettings(embeddedGatewayEnabled: true))
        model.reloadModelDefinitions()
        _ = model.prepareForQuit()
        XCTAssertFalse(model.modelDefinitionsRefreshing)
        XCTAssertNil(model.modelDefinitionsTask)
    }

    func testGivenDefinitionStatusesWhenPresentedThenCopyIsShortAndNonSecret() {
        XCTAssertEqual(GatewayModelDefinitionsStatus.reloaded.message, "Model definitions reloaded.")
        XCTAssertEqual(GatewayModelDefinitionsStatus.failed("x").message, "x")
        struct Leaky: Error {}
        XCTAssertEqual(GatewayModelDefinitionsStatus.failureMessage(for: Leaky()),
                       GatewayModelDefinitionsStatus.genericFailure)
    }

    // MARK: Account actions

    private func account(authIndex: String? = "7", email: String? = "dev@example.com") -> GatewayAccount {
        GatewayAccount(
            id: "codex-1", provider: "codex", email: email, disabled: false, success: nil, failed: nil,
            recentRequests: [], quota: nil, modelQuotas: [:], credentialName: "codex-1.json", authIndex: authIndex
        )
    }

    private enum RoutingCall: Equatable, Sendable {
        case setPriority(String, Int)
        case setDisabled(String, Bool)
        case refresh
    }

    private func makeRoutingModel(
        recording calls: ActionRecorder<RoutingCall>, accounts: [GatewayAccount] = []
    ) -> GatewayViewModel {
        makeModel(runtime: routingRuntime(accounts), actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in await calls.record(.setDisabled(account.id, disabled)) },
            setPriority: { priority, account in await calls.record(.setPriority(account.id, priority)) }
        ))
    }

    private func routingRuntime(_ accounts: [GatewayAccount]) -> GatewayRuntime {
        GatewayRuntime(.running, connection: GatewaySnapshot(status: .reachable, accounts: accounts))
    }

    private func managedRoutingAccount(_ id: String, disabled: Bool = false, priority: Int? = nil) -> GatewayAccount {
        GatewayAccount(
            id: id, provider: "claude", email: nil, disabled: disabled, success: nil, failed: nil,
            recentRequests: [], quota: nil, modelQuotas: [:], priority: priority,
            credentialName: "\(id).json", authIndex: nil
        )
    }

    func testProviderRankingWritesDenseManagedPrioritiesAndRefreshesOnce() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls)
        let accounts = [
            managedRoutingAccount("first", priority: 1),
            GatewayAccount(id: "external", provider: "claude", priority: 99),
            managedRoutingAccount("already-ranked", priority: 3),
            managedRoutingAccount("third", priority: 20),
            managedRoutingAccount("last"),
        ]

        let failure = await model.applyGatewayProviderRanking(accounts)

        XCTAssertNil(failure)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setPriority("first", 4), .setPriority("third", 2), .setPriority("last", 1), .refresh])
    }

    func testProviderRankingRollsBackFirstPriorityWhenSecondWriteFails() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setPriority: { priority, account in
                await calls.record(.setPriority(account.id, priority))
                if account.id == "second", priority == 1 { throw GatewayError.unavailable }
            }
        ))
        let accounts = [
            managedRoutingAccount("first", priority: 5),
            managedRoutingAccount("second", priority: 4),
        ]

        let failure = await model.applyGatewayProviderRanking(accounts)

        XCTAssertEqual(failure, GatewayError.unavailable.localizedDescription)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("first", 2), .setPriority("second", 1),
            .setPriority("second", 4), .setPriority("first", 5), .refresh,
        ])
    }

    func testProviderRankingRollsBackAndRefreshesAfterCancellation() async throws {
        let calls = ActionRecorder<RoutingCall>()
        let gate = AsyncCancellationGate()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: {
                if !Task.isCancelled { await calls.record(.refresh) }
            },
            setPriority: { priority, account in
                try Task.checkCancellation()
                await calls.record(.setPriority(account.id, priority))
                if account.id == "second", priority == 1 { try await gate.wait() }
            }
        ))
        let accounts = [
            managedRoutingAccount("first", priority: 5),
            managedRoutingAccount("second", priority: 4),
        ]
        let task = Task { await model.applyGatewayProviderRanking(accounts) }
        defer { task.cancel() }
        try await waitUntil { await gate.isWaiting() }
        let waitingOnSecondWrite = await gate.isWaiting()
        XCTAssertTrue(waitingOnSecondWrite)
        task.cancel()

        let failure = await task.value

        XCTAssertEqual(failure, "The account update was cancelled.")
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("first", 2), .setPriority("second", 1),
            .setPriority("second", 4), .setPriority("first", 5), .refresh,
        ])
    }

    func testGroupRoutingChangesWriteOnlyManagedStateChangesAndRefreshOnce() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls)
        let disable = [
            managedRoutingAccount("enabled"),
            managedRoutingAccount("already-disabled", disabled: true),
            GatewayAccount(id: "external-enabled", provider: "claude", disabled: false),
        ]
        let enable = [
            managedRoutingAccount("disabled", disabled: true),
            managedRoutingAccount("already-enabled"),
            GatewayAccount(id: "external-disabled", provider: "claude", disabled: true),
        ]

        let failure = await model.applyGatewayGroupRoutingChanges(disable: disable, enable: enable)

        XCTAssertNil(failure)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setDisabled("enabled", true), .setDisabled("disabled", false), .refresh])
    }

    func testGroupRoutingRollsBackEnabledAndDisabledAccountsWhenLaterWriteFails() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in
                await calls.record(.setDisabled(account.id, disabled))
                if account.id == "failing", !disabled { throw GatewayError.unavailable }
            }
        ))
        let disable = [managedRoutingAccount("first"), managedRoutingAccount("second")]
        let enable = [
            managedRoutingAccount("third", disabled: true),
            managedRoutingAccount("failing", disabled: true),
        ]

        let failure = await model.applyGatewayGroupRoutingChanges(disable: disable, enable: enable)

        XCTAssertEqual(failure, GatewayError.unavailable.localizedDescription)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("first", true), .setDisabled("second", true),
            .setDisabled("third", false), .setDisabled("failing", false),
            .setDisabled("failing", true), .setDisabled("third", true),
            .setDisabled("second", false), .setDisabled("first", false),
            .refresh,
        ])
    }

    func testApplyGatewayGroupMutationCompensatesConfirmedRoutingDirectlyWhenRankingFails() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in await calls.record(.setDisabled(account.id, disabled)) },
            setPriority: { priority, account in
                await calls.record(.setPriority(account.id, priority))
                if account.id == "second", priority == 1 { throw GatewayError.unavailable }
            }
        ))

        let failure = await model.applyGatewayGroupMutation(
            disable: [managedRoutingAccount("enabled", disabled: false)],
            enable: [managedRoutingAccount("disabled", disabled: true)],
            rankedAccounts: [managedRoutingAccount("first", priority: 5), managedRoutingAccount("second", priority: 4)]
        )

        XCTAssertEqual(failure, GatewayError.unavailable.localizedDescription)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("enabled", true), .setDisabled("disabled", false),
            .setPriority("first", 2), .setPriority("second", 1),
            .setPriority("second", 4), .setPriority("first", 5),
            .setDisabled("disabled", true), .setDisabled("enabled", false),
            .refresh,
        ])
    }

    func testApplyGatewayGroupMutationReportsRollbackFailure() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in await calls.record(.setDisabled(account.id, disabled)) },
            setPriority: { priority, account in
                await calls.record(.setPriority(account.id, priority))
                if (account.id == "second" && priority == 1) || priority == 5 { throw GatewayError.unavailable }
            }
        ))

        let failure = await model.applyGatewayGroupMutation(
            disable: [managedRoutingAccount("enabled")],
            enable: [],
            rankedAccounts: [managedRoutingAccount("first", priority: 5), managedRoutingAccount("second", priority: 4)]
        )

        XCTAssertEqual(
            failure,
            GatewayError.unavailable.localizedDescription
                + " Some changes could not be rolled back; refresh accounts to verify state."
        )
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("enabled", true), .setPriority("first", 2), .setPriority("second", 1),
            .setPriority("second", 4), .setPriority("first", 5), .setDisabled("enabled", false), .refresh,
        ])
    }

    func testApplyGatewayGroupMutationReturnsNilIfCancelledDuringPostWriteRefresh() async throws {
        let calls = ActionRecorder<RoutingCall>()
        let gate = AsyncCancellationGate()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: {
                await calls.record(.refresh)
                try? await gate.wait()
            },
            setDisabled: { disabled, account in await calls.record(.setDisabled(account.id, disabled)) },
            setPriority: { priority, account in await calls.record(.setPriority(account.id, priority)) }
        ))
        let task = Task {
            await model.applyGatewayGroupMutation(
                disable: [managedRoutingAccount("enabled")],
                enable: [managedRoutingAccount("disabled", disabled: true)],
                rankedAccounts: [managedRoutingAccount("first", priority: 5)]
            )
        }
        defer { task.cancel() }
        try await waitUntil { await gate.isWaiting() }
        guard await gate.isWaiting() else {
            XCTFail("Expected the post-write refresh to suspend")
            return
        }
        task.cancel()

        let failure = await task.value

        XCTAssertNil(failure)
        let refreshCancelled = await gate.wasCancelled()
        XCTAssertTrue(refreshCancelled)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("enabled", true), .setDisabled("disabled", false), .setPriority("first", 1), .refresh,
        ])
    }

    func testApplyGatewayGroupMutationCompensatesAttemptedUnknownOutcomeWrite() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in
                await calls.record(.setDisabled(account.id, disabled))
                if account.id == "second", disabled {
                    throw GatewayError.invalidResponse
                }
            }
        ))

        let failure = await model.applyGatewayGroupMutation(
            disable: [managedRoutingAccount("first"), managedRoutingAccount("second")],
            enable: [],
            rankedAccounts: []
        )

        XCTAssertEqual(failure, GatewayError.invalidResponse.localizedDescription)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("first", true),
            .setDisabled("second", true),
            .setDisabled("second", false),
            .setDisabled("first", false),
            .refresh,
        ])
    }

    func testApplyGatewayGroupMutationRollsBackConfirmedWritesWhenMetadataCommitFails() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls)

        let failure = await model.applyGatewayGroupMutation(
            disable: [managedRoutingAccount("first")],
            enable: [],
            rankedAccounts: [managedRoutingAccount("first", priority: 1), managedRoutingAccount("second", priority: 2)],
            commit: { false }
        )

        XCTAssertEqual(failure, "Couldn’t save account group changes.")
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setDisabled("first", true),
            .setPriority("first", 2),
            .setPriority("second", 1),
            .setPriority("second", 2),
            .setPriority("first", 1),
            .setDisabled("first", false),
            .refresh,
        ])
    }

    func testSetGatewayAccountDisabledTogglesManagedAccountAndRefreshesAfterEachWrite() async {
        let calls = ActionRecorder<RoutingCall>()
        let enabled = managedRoutingAccount("managed")
        let disabled = managedRoutingAccount("managed", disabled: true)
        let enableModel = makeRoutingModel(recording: calls, accounts: [disabled])
        let disableModel = makeRoutingModel(recording: calls, accounts: [enabled])
        let pinStore = GatewayProviderPinStore(url: nil)

        let disableFailure = await disableModel.disableGatewayAccountRestoringPinIfNeeded(
            true, for: enabled, pinStore: pinStore, fetchLiveSnapshot: { self.routingRuntime([enabled]).connection }
        )
        let enableFailure = await enableModel.disableGatewayAccountRestoringPinIfNeeded(
            false, for: disabled, pinStore: pinStore, fetchLiveSnapshot: { self.routingRuntime([disabled]).connection }
        )

        XCTAssertNil(disableFailure)
        XCTAssertNil(enableFailure)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setDisabled("managed", true), .refresh, .setDisabled("managed", false), .refresh])
    }

    func testSetGatewayAccountDisabledRejectsUnmanagedAccountsAndShutdownLock() async {
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls)
        let external = GatewayAccount(id: "external", provider: "claude", disabled: false)

        let unmanagedFailure = await model.disableGatewayAccountRestoringPinIfNeeded(true, for: external)
        XCTAssertEqual(unmanagedFailure?.message, GatewayAccountListPresentation.unmanagedHelp)
        XCTAssertEqual(unmanagedFailure?.requiresRecovery, false)

        model.setTerminating(true)
        XCTAssertFalse(model.canEditRouting)
        let lockedFailure = await model.disableGatewayAccountRestoringPinIfNeeded(true, for: managedRoutingAccount("managed"))
        XCTAssertEqual(lockedFailure?.message, "CodexSwap is shutting down.")
        XCTAssertEqual(lockedFailure?.requiresRecovery, false)
        let recorded = await calls.values
        XCTAssertTrue(recorded.isEmpty)
    }

    func testProviderPinReleaseRollbackRestoresLivePriorityWhenDisplayedPriorityIsStale() async throws {
        let target = managedRoutingAccount("target", priority: 12)
        let liveTarget = managedRoutingAccount("target", priority: 15)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [target])

        let result = await model.applyGatewayProviderPinToggle(
            providerID: "claude", memberKey: target.stableGroupKey, existingRecord: record,
            fetchLiveSnapshot: { self.routingRuntime([liveTarget]).connection }
        ) { proposed in
            XCTAssertNil(proposed)
            return false
        }

        guard case let .failure(error) = result else { return XCTFail("Expected pin persistence failure") }
        let recovery = try XCTUnwrap(error.recovery)
        XCTAssertFalse(error.rollbackFailed)
        XCTAssertEqual(recovery.expectedPriorities, [target.stableGroupKey: 15])
        XCTAssertEqual(recovery.expectedPin, .rollback(record))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setPriority("target", 4), .setPriority("target", 15), .refresh])
    }

    func testProviderPinReplacementRollbackRestoresBothLivePriorities() async throws {
        let oldPinned = managedRoutingAccount("old", priority: 12)
        let target = managedRoutingAccount("target", priority: 2)
        let record = GatewayProviderPinRecord(memberKey: oldPinned.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [oldPinned, target])

        let result = await model.applyGatewayProviderPinToggle(
            providerID: "anthropic", memberKey: target.stableGroupKey, existingRecord: record,
            fetchLiveSnapshot: { self.routingRuntime([oldPinned, target]).connection }
        ) { _ in false }

        guard case let .failure(error) = result else { return XCTFail("Expected pin persistence failure") }
        let recovery = try XCTUnwrap(error.recovery)
        XCTAssertEqual(recovery.expectedPriorities, [oldPinned.stableGroupKey: 12, target.stableGroupKey: 2])
        XCTAssertEqual(recovery.expectedPin, .rollback(record))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("old", 4), .setPriority("target", 5),
            .setPriority("target", 2), .setPriority("old", 12), .refresh,
        ])
    }

    func testRePinPreservesRecordedPrePinPriorityAboveLivePriority() async throws {
        let target = managedRoutingAccount("target", priority: 3)
        let peer = managedRoutingAccount("peer", priority: 12)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 8, pinnedPriority: 10)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [target, peer])

        let result = await model.applyGatewayProviderPinToggle(
            providerID: "claude", memberKey: target.stableGroupKey, existingRecord: record,
            fetchLiveSnapshot: { self.routingRuntime([target, peer]).connection }
        ) { proposed in
            XCTAssertEqual(proposed, GatewayProviderPinRecord(
                memberKey: target.stableGroupKey, previousPriority: 8, pinnedPriority: 13
            ))
            return true
        }

        let saved = try result.get()
        XCTAssertEqual(saved, .pinned(providerID: "claude", memberKey: target.stableGroupKey, pinnedPriority: 13))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setPriority("target", 13), .refresh])
    }

    func testProviderPinFirstWriteConflictOrAuthorizationRejectionDoesNotRequireRecovery() async {
        let target = managedRoutingAccount("target", priority: 2)
        for rejection in [GatewayError.accountConflict, .managementKeyRejected, .managementAccessDenied] {
            let calls = ActionRecorder<RoutingCall>()
            let model = makeModel(runtime: routingRuntime([target]), actions: GatewayViewModelActions(
                refreshAccounts: { await calls.record(.refresh) },
                setPriority: { priority, account in
                    await calls.record(.setPriority(account.id, priority))
                    throw rejection
                }
            ))

            let result = await model.applyGatewayProviderPinToggle(
                providerID: "claude", memberKey: target.stableGroupKey, existingRecord: nil,
                fetchLiveSnapshot: { self.routingRuntime([target]).connection }
            ) { _ in
                XCTFail("A rejected write cannot commit a pin")
                return false
            }

            guard case let .failure(error) = result else { return XCTFail("Expected \(rejection)") }
            XCTAssertNil(error.recovery)
            XCTAssertFalse(error.requiresRecovery)
            XCTAssertEqual(error.message, rejection.localizedDescription)
            let recorded = await calls.values
            XCTAssertEqual(recorded, [.setPriority("target", 2), .refresh])
        }
    }

    func testProviderPinWithUnreachableAuthoritativeSnapshotStopsBeforeWriting() async {
        let target = managedRoutingAccount("target", priority: 2)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [target])

        let result = await model.applyGatewayProviderPinToggle(
            providerID: "claude", memberKey: target.stableGroupKey, existingRecord: nil,
            fetchLiveSnapshot: { GatewaySnapshot(status: .unreachable, accounts: [target]) }
        ) { _ in
            XCTFail("An unreachable gateway cannot commit a pin")
            return false
        }

        guard case let .failure(error) = result else { return XCTFail("Expected unreachable gateway") }
        XCTAssertNil(error.recovery)
        let recorded = await calls.values
        XCTAssertTrue(recorded.isEmpty)
    }

    func testPausingVerifiedPinRestoresPriorityDisablesAndRemovesRecord() async {
        let target = managedRoutingAccount("target", priority: 12)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [target])
        let url = AppPaths.gatewayProviderPinsFile(supportDir: directory)
        var pinStore = GatewayProviderPinStore(url: url)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        XCTAssertTrue(pinStore.setRecord(record, forProvider: "anthropic"))

        let failure = await model.disableGatewayAccountRestoringPinIfNeeded(
            true, for: target, pinStore: pinStore, fetchLiveSnapshot: { self.routingRuntime([target]).connection }
        )

        XCTAssertNil(failure)
        XCTAssertNil(GatewayProviderPinStore(url: url).record(forProvider: "claude"))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setPriority("target", 4), .setDisabled("target", true), .refresh])
    }

    func testPausingOutrankedPinRestoresAppliedBoostAndRemovesRecord() async {
        let target = managedRoutingAccount("target", priority: 9)
        let peer = managedRoutingAccount("peer", priority: 12)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [target, peer])
        let url = AppPaths.gatewayProviderPinsFile(supportDir: directory)
        var pinStore = GatewayProviderPinStore(url: url)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        XCTAssertTrue(pinStore.setRecord(record, forProvider: "claude"))

        let failure = await model.disableGatewayAccountRestoringPinIfNeeded(
            true, for: target, pinStore: pinStore, fetchLiveSnapshot: { self.routingRuntime([target, peer]).connection }
        )

        XCTAssertNil(failure)
        XCTAssertNil(GatewayProviderPinStore(url: url).record(forProvider: "claude"))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setPriority("target", 4), .setDisabled("target", true), .refresh])
    }

    func testPausingPinRollsBackToAuthoritativePriorityWhenDisableFails() async throws {
        let target = managedRoutingAccount("target", priority: 12)
        let liveTarget = managedRoutingAccount("target", priority: 15)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(runtime: routingRuntime([target]), actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in
                await calls.record(.setDisabled(account.id, disabled))
                if disabled { throw GatewayError.invalidResponse }
            },
            setPriority: { priority, account in await calls.record(.setPriority(account.id, priority)) }
        ))
        let url = AppPaths.gatewayProviderPinsFile(supportDir: directory)
        var pinStore = GatewayProviderPinStore(url: url)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        XCTAssertTrue(pinStore.setRecord(record, forProvider: "claude"))

        let failure = await model.disableGatewayAccountRestoringPinIfNeeded(
            true, for: target, pinStore: pinStore, fetchLiveSnapshot: { self.routingRuntime([liveTarget]).connection }
        )

        let error = try XCTUnwrap(failure)
        let recovery = try XCTUnwrap(error.recovery)
        XCTAssertFalse(error.rollbackFailed)
        XCTAssertEqual(recovery.expectedPriorities, [target.stableGroupKey: 15])
        XCTAssertEqual(recovery.expectedDisabled, [target.stableGroupKey: false])
        XCTAssertEqual(recovery.expectedPin, .rollback(record))
        XCTAssertEqual(GatewayProviderPinStore(url: url).record(forProvider: "anthropic"), record)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("target", 4), .setDisabled("target", true),
            .setDisabled("target", false), .setPriority("target", 15), .refresh,
        ])
    }

    func testReplacingGroupPausedPinRestoresBoostedPrioritySoResumingGroupKeepsNewPinValid() async throws {
        // Account A was boosted 1 -> 9, then paused by its group while retaining priority 9 and its pin record.
        let pausedA = managedRoutingAccount("alpha", disabled: true, priority: 9)
        let activeB = managedRoutingAccount("beta", disabled: false, priority: 8)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [pausedA, activeB])
        let url = AppPaths.gatewayProviderPinsFile(supportDir: directory)
        var pinStore = GatewayProviderPinStore(url: url)
        let recordA = GatewayProviderPinRecord(memberKey: pausedA.stableGroupKey, previousPriority: 1, pinnedPriority: 9)
        XCTAssertTrue(pinStore.setRecord(recordA, forProvider: "claude"))

        // Pinning B replaces A's record and restores paused A back to 1 before writing B's pin.
        let result = await model.applyGatewayProviderPinToggle(
            providerID: "claude",
            memberKey: activeB.stableGroupKey,
            existingRecord: recordA,
            fetchLiveSnapshot: { self.routingRuntime([pausedA, activeB]).connection }
        ) { proposed in
            if let proposed {
                return pinStore.setRecord(proposed, forProvider: "claude")
            }
            return pinStore.removeRecord(forProvider: "claude")
        }

        let toggle = try result.get()
        XCTAssertEqual(toggle, .pinned(providerID: "claude", memberKey: activeB.stableGroupKey, pinnedPriority: 8))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("alpha", 1),
            .setPriority("beta", 8),
            .refresh,
        ])

        // After resuming A's group (A re-enabled at restored priority 1), B's pin still verifies strictly ahead of A.
        let resumedA = managedRoutingAccount("alpha", disabled: false, priority: 1)
        let reloadedStore = GatewayProviderPinStore(url: url)
        XCTAssertEqual(
            reloadedStore.verifiedPinnedMemberKey(forProvider: "claude", in: [resumedA, activeB]),
            activeB.stableGroupKey
        )
    }

    func testReplacingGroupPausedPinWithTiedBaselineRaisesNewPinAboveRestoredPriority() async throws {
        // Start with A and B tied at 8. Pinning A raised it to 9, then A's group was paused.
        let pausedA = managedRoutingAccount("alpha", disabled: true, priority: 9)
        let activeB = managedRoutingAccount("beta", disabled: false, priority: 8)
        let calls = ActionRecorder<RoutingCall>()
        let model = makeRoutingModel(recording: calls, accounts: [pausedA, activeB])
        let url = AppPaths.gatewayProviderPinsFile(supportDir: directory)
        var pinStore = GatewayProviderPinStore(url: url)
        let recordA = GatewayProviderPinRecord(memberKey: pausedA.stableGroupKey, previousPriority: 8, pinnedPriority: 9)
        XCTAssertTrue(pinStore.setRecord(recordA, forProvider: "claude"))

        let result = await model.applyGatewayProviderPinToggle(
            providerID: "claude",
            memberKey: activeB.stableGroupKey,
            existingRecord: recordA,
            fetchLiveSnapshot: { self.routingRuntime([pausedA, activeB]).connection }
        ) { proposed in
            if let proposed {
                return pinStore.setRecord(proposed, forProvider: "claude")
            }
            return pinStore.removeRecord(forProvider: "claude")
        }

        // B must be raised to 9 (strictly above A's restored 8), not left tied at 8.
        let toggle = try result.get()
        XCTAssertEqual(toggle, .pinned(providerID: "claude", memberKey: activeB.stableGroupKey, pinnedPriority: 9))
        let recorded = await calls.values
        XCTAssertEqual(recorded, [
            .setPriority("alpha", 8),
            .setPriority("beta", 9),
            .refresh,
        ])

        // Resuming A's group at 8 preserves B's strict lead at 9.
        let resumedA = managedRoutingAccount("alpha", disabled: false, priority: 8)
        let pinnedB = managedRoutingAccount("beta", disabled: false, priority: 9)
        let reloadedStore = GatewayProviderPinStore(url: url)
        XCTAssertEqual(
            reloadedStore.verifiedPinnedMemberKey(forProvider: "claude", in: [resumedA, pinnedB]),
            activeB.stableGroupKey
        )
    }

    func testPausingAccountFirstWriteAuthorizationRejectionDoesNotRequireRecovery() async throws {
        let target = managedRoutingAccount("target")
        let calls = ActionRecorder<RoutingCall>()
        let model = makeModel(runtime: routingRuntime([target]), actions: GatewayViewModelActions(
            refreshAccounts: { await calls.record(.refresh) },
            setDisabled: { disabled, account in
                await calls.record(.setDisabled(account.id, disabled))
                throw GatewayError.managementAccessDenied
            }
        ))

        let failure = await model.disableGatewayAccountRestoringPinIfNeeded(
            true, for: target, pinStore: GatewayProviderPinStore(url: nil),
            fetchLiveSnapshot: { self.routingRuntime([target]).connection }
        )

        let error = try XCTUnwrap(failure)
        XCTAssertNil(error.recovery)
        XCTAssertEqual(error.message, GatewayError.managementAccessDenied.localizedDescription)
        let recorded = await calls.values
        XCTAssertEqual(recorded, [.setDisabled("target", true), .refresh])
    }

    func testRankingPinRecoveryRequiresAbsenceAndClearsEvenVerifiedPinOnAdoption() {
        let target = managedRoutingAccount("target", priority: 9)
        let record = GatewayProviderPinRecord(memberKey: target.stableGroupKey, previousPriority: 4, pinnedPriority: 9)
        let expectation = GatewayProviderPriorityRecovery.PinExpectation.absent

        XCTAssertFalse(expectation.matches(record))
        XCTAssertTrue(expectation.matches(nil))
        XCTAssertTrue(expectation.clearsPinOnAdoption(verifiedMemberKey: target.stableGroupKey))
    }

    func testGivenVerificationResultsWhenFormattedThenToneAndNotesMatch() {
        XCTAssertEqual(
            GatewayAccountActionPresentation.verification(.init(verified: true), identity: "a@b.c"),
            GatewayAccountActionFeedback(tone: .success, message: "Verified a@b.c")
        )
        XCTAssertEqual(
            GatewayAccountActionPresentation.verification(.init(verified: true, quotaBlocked: true), identity: "a@b.c"),
            GatewayAccountActionFeedback(tone: .warning, message: "Verified a@b.c · quota blocked")
        )
        XCTAssertEqual(
            GatewayAccountActionPresentation.verification(
                .init(verified: false, recoveryStage: "refresh", renewalState: "expired"), identity: "a@b.c"
            ),
            GatewayAccountActionFeedback(tone: .failure,
                                         message: "Verification failed for a@b.c · stage: refresh · renewal: expired")
        )
    }

    func testGivenMaintenanceResultsWhenFormattedThenConfirmationsReadNaturally() {
        XCTAssertEqual(GatewayAccountActionPresentation.cooldownReset(identity: "a").message, "Cooldown reset for a")
        XCTAssertEqual(GatewayAccountActionPresentation.stickySessionsCleared(0, identity: "a").message,
                       "No active sticky sessions for a")
        XCTAssertEqual(GatewayAccountActionPresentation.stickySessionsCleared(1, identity: "a").message,
                       "Cleared 1 sticky session for a")
        XCTAssertEqual(GatewayAccountActionPresentation.stickySessionsCleared(4, identity: "a").message,
                       "Cleared 4 sticky sessions for a")
    }

    func testGivenFailuresWhenFormattedThenOnlyAppAuthoredCopyIsShown() {
        struct Leaky: Error, LocalizedError { var errorDescription: String? { "raw body sk-secret" } }
        let leaky = GatewayAccountActionPresentation.failure(.verify, identity: "a", error: Leaky())
        XCTAssertEqual(leaky, GatewayAccountActionFeedback(tone: .failure, message: "Couldn’t verify a. The gateway request failed."))
        XCTAssertFalse(leaky.message.contains("sk-secret"))
        let gateway = GatewayAccountActionPresentation.failure(.clearStickySessions, identity: "a", error: GatewayError.unavailable)
        XCTAssertTrue(gateway.message.hasPrefix("Couldn’t clear sticky sessions for a. "))
        XCTAssertTrue(gateway.message.hasSuffix(GatewayError.unavailable.localizedDescription))
    }

    func testGivenSettingsActionsWhenListedThenTitlesAndResetCooldownAvailabilityMatch() {
        XCTAssertEqual(GatewaySettingsAccountAction.allCases.map(\.title),
                       ["Verify Credential", "Reset Cooldown", "Clear Sticky Sessions"])
        XCTAssertNil(GatewaySettingsAccountAction.resetCooldown.unavailableReason(for: account()))
        XCTAssertEqual(GatewaySettingsAccountAction.resetCooldown.unavailableReason(for: account(authIndex: nil)),
                       GatewaySettingsAccountAction.resetCooldownUnavailableHelp)
        XCTAssertEqual(GatewaySettingsAccountAction.resetCooldown.unavailableReason(for: account(authIndex: "")),
                       GatewaySettingsAccountAction.resetCooldownUnavailableHelp)
        XCTAssertNil(GatewaySettingsAccountAction.verify.unavailableReason(for: account(authIndex: nil)))
        XCTAssertNil(GatewaySettingsAccountAction.clearStickySessions.unavailableReason(for: account(authIndex: nil)))

        let unmanaged = GatewayAccount(id: "ext-1", provider: "codex", email: "ext@example.com")
        XCTAssertEqual(GatewaySettingsAccountAction.verify.unavailableReason(for: unmanaged),
                       GatewayAccountListPresentation.unmanagedHelp)
        XCTAssertEqual(GatewaySettingsAccountAction.clearStickySessions.unavailableReason(for: unmanaged),
                       GatewayAccountListPresentation.unmanagedHelp)
    }

    func testGivenStoppedGatewayWhenVerifyingThenSanitizedFailureFeedbackAppearsAndCanBeDismissed() async throws {
        let model = makeModel()
        model.perform(.verify, on: account())
        XCTAssertTrue(model.accountOperationInFlight)
        try await waitUntil { !model.accountOperationInFlight }

        XCTAssertEqual(model.accountActionFeedback?.tone, .failure)
        XCTAssertEqual(model.accountActionFeedback?.message,
                       "Couldn’t verify dev@example.com. \(GatewayError.unavailable.localizedDescription)")
        model.dismissAccountActionFeedback()
        XCTAssertNil(model.accountActionFeedback)
    }

    func testGivenMissingAuthIndexWhenResettingCooldownThenNoRequestStartsAndReasonIsShown() {
        let model = makeModel()
        model.perform(.resetCooldown, on: account(authIndex: nil))
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertEqual(model.accountActionFeedback,
                       GatewayAccountActionFeedback(tone: .failure,
                                                    message: GatewaySettingsAccountAction.resetCooldownUnavailableHelp))
    }

    func testGivenLockedSettingsWhenRunningAccountActionThenNothingHappens() {
        let model = makeModel(locked: true)
        model.perform(.clearStickySessions, on: account())
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountActionFeedback)
    }

    func testGivenPreviousFeedbackWhenStartingNextActionThenFeedbackIsCleared() async throws {
        let model = makeModel()
        model.perform(.resetCooldown, on: account(authIndex: nil))
        XCTAssertNotNil(model.accountActionFeedback)
        model.perform(.clearStickySessions, on: account())
        XCTAssertNil(model.accountActionFeedback)
        try await waitUntil { !model.accountOperationInFlight }
        XCTAssertEqual(model.accountActionFeedback?.tone, .failure)
    }

    func testGivenActionInFlightWhenQuittingThenItIsCancelledWithoutFeedback() async throws {
        let gate = AsyncCancellationGate()
        let refreshed = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await refreshed.increment() },
            verifyAccount: { _ in
                try await gate.wait()
                return GatewayCredentialVerificationResult(verified: true)
            }
        ))
        model.perform(.verify, on: account())
        try await waitUntil { await gate.isWaiting() }
        XCTAssertTrue(model.accountOperationInFlight)
        XCTAssertEqual(model.accountOperationSummary, "Verifying dev@example.com…")

        let action = try XCTUnwrap(model.credentialTask)
        _ = model.prepareForQuit()
        await action.value
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountOperationSummary)
        XCTAssertNil(model.accountActionFeedback)
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled)
        let refreshCount = await refreshed.value
        XCTAssertEqual(refreshCount, 0)
    }

    func testGivenAllThreeSettingsAccountActionsWhenSucceededThenBusySummaryFeedbackRefreshAndConcurrencyGuardWork() async throws {
        let gate = AsyncCancellationGate()
        let refreshed = ActionCounter()
        let cooldownCalls = ActionCounter()
        let affinityCalls = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await refreshed.increment() },
            verifyAccount: { _ in
                try await gate.wait()
                return GatewayCredentialVerificationResult(verified: true, recoveryStage: "healthy")
            },
            resetCooldown: { _ in
                await cooldownCalls.increment()
            },
            clearSessionAffinity: { _ in
                await affinityCalls.increment()
                return 2
            }
        ))
        let acc = account()

        // 1. Verify enters in-flight state, exposes busy summary, and rejects concurrent actions.
        model.perform(.verify, on: acc)
        try await waitUntil { await gate.isWaiting() }
        XCTAssertTrue(model.accountOperationInFlight)
        XCTAssertEqual(model.accountOperationSummary, "Verifying dev@example.com…")

        model.perform(.resetCooldown, on: acc)
        let concurrentCooldownCount = await cooldownCalls.value
        XCTAssertEqual(concurrentCooldownCount, 0, "concurrent account action must be rejected while one is in flight")

        await gate.resume()
        try await waitUntil { !model.accountOperationInFlight }
        XCTAssertNil(model.accountOperationSummary)
        XCTAssertEqual(
            model.accountActionFeedback,
            GatewayAccountActionFeedback(tone: .success, message: "Verified dev@example.com · stage: healthy")
        )
        let refreshAfterVerify = await refreshed.value
        XCTAssertEqual(refreshAfterVerify, 1)

        // 2. Reset Cooldown succeeds and refreshes accounts.
        model.perform(.resetCooldown, on: acc)
        try await waitUntil { !model.accountOperationInFlight }
        XCTAssertNil(model.accountOperationSummary)
        XCTAssertEqual(
            model.accountActionFeedback,
            GatewayAccountActionFeedback(tone: .success, message: "Cooldown reset for dev@example.com")
        )
        let cooldownCount = await cooldownCalls.value
        let refreshAfterCooldown = await refreshed.value
        XCTAssertEqual(cooldownCount, 1)
        XCTAssertEqual(refreshAfterCooldown, 2)

        // 3. Clear Sticky Sessions succeeds and refreshes accounts.
        model.perform(.clearStickySessions, on: acc)
        try await waitUntil { !model.accountOperationInFlight }
        XCTAssertNil(model.accountOperationSummary)
        XCTAssertEqual(
            model.accountActionFeedback,
            GatewayAccountActionFeedback(tone: .success, message: "Cleared 2 sticky sessions for dev@example.com")
        )
        let affinityCount = await affinityCalls.value
        let refreshAfterAffinity = await refreshed.value
        XCTAssertEqual(affinityCount, 1)
        XCTAssertEqual(refreshAfterAffinity, 3)
    }

    func testGivenShutdownLockOrUnmanagedAccountWhenRunningSettingsActionThenItIsBlocked() async {
        let verifyCalls = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            verifyAccount: { _ in
                await verifyCalls.increment()
                return GatewayCredentialVerificationResult(verified: true)
            }
        ))
        model.setTerminating(true)
        model.perform(.verify, on: account())
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountActionFeedback)

        model.setTerminating(false)
        let unmanaged = GatewayAccount(id: "ext", provider: "codex", email: "ext@example.com")
        model.perform(.verify, on: unmanaged)
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertEqual(
            model.accountActionFeedback,
            GatewayAccountActionFeedback(tone: .failure, message: GatewayAccountListPresentation.unmanagedHelp)
        )
        let calls = await verifyCalls.value
        XCTAssertEqual(calls, 0)
    }

    func testGivenMenuAccountCommandWhenCancelledMidFlightThenFeedbackClearsSummaryClearsAndNoAlertFires() async throws {
        let gate = AsyncCancellationGate()
        let refreshed = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await refreshed.increment() },
            refreshCredential: { _ in
                try await gate.wait()
            }
        ))
        model.updateAccountActionFeedback(GatewayAccountActionFeedback(tone: .success, message: "Stale"))
        model.perform(GatewayMenuAccountCommand(action: .refresh, account: account()))
        XCTAssertNil(model.accountActionFeedback)
        XCTAssertEqual(model.accountOperationSummary, "Refreshing credentials for dev@example.com…")
        try await waitUntil { await gate.isWaiting() }

        let action = try XCTUnwrap(model.credentialTask)
        _ = model.prepareForQuit()
        await action.value
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountOperationSummary)
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled)
        let refreshCount = await refreshed.value
        XCTAssertEqual(refreshCount, 0)
    }

    func testCodexSignInCallbacksRunOnSuccessOnlyAndSkipNonCodexProviders() async throws {
        // 1. Successful Codex OAuth captures previous names before startOAuth and completes before refreshAccounts.
        let events = ActionRecorder<String>()
        let completedNames = ActionRecorder<Set<String>>()
        let model = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await events.record("refreshAccounts") },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    await events.record("\(method) \(path)")
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/codex","state":"state-codex","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            },
            openURL: { _ in await events.record("openURL") }
        ))
        model.onCodexSignInWillStart = {
            await events.record("willStart")
            return ["codex-existing.json"]
        }
        model.onCodexSignInCompleted = { names in
            await events.record("completed")
            await completedNames.record(names)
        }

        model.beginSignIn(provider: GatewayOAuthProvider(id: "codex", name: "Codex"), presentUI: false)
        try await waitUntil { model.signInTask == nil }
        try await waitUntil { await events.values.contains("refreshAccounts") }

        let codexEvents = await events.values
        let willStartIndex = try XCTUnwrap(codexEvents.firstIndex(of: "willStart"))
        let startOAuthIndex = try XCTUnwrap(codexEvents.firstIndex(of: "POST oauth/auth-url"))
        let completedIndex = try XCTUnwrap(codexEvents.firstIndex(of: "completed"))
        let refreshIndex = try XCTUnwrap(codexEvents.firstIndex(of: "refreshAccounts"))
        XCTAssertLessThan(willStartIndex, startOAuthIndex)
        XCTAssertLessThan(startOAuthIndex, completedIndex)
        XCTAssertLessThan(completedIndex, refreshIndex)
        let recordedNames = await completedNames.values
        XCTAssertEqual(recordedNames, [["codex-existing.json"]])

        // 2. Non-Codex provider (Claude) skips both Codex callbacks.
        let nonCodexEvents = ActionRecorder<String>()
        let claudeModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await nonCodexEvents.record("refreshAccounts") },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/claude","state":"state-claude","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        claudeModel.onCodexSignInWillStart = {
            await nonCodexEvents.record("willStart")
            return []
        }
        claudeModel.onCodexSignInCompleted = { _ in
            await nonCodexEvents.record("completed")
        }
        claudeModel.beginSignIn(provider: GatewayOAuthProvider(id: "claude", name: "Claude"), presentUI: false)
        try await waitUntil { claudeModel.signInTask == nil }
        try await waitUntil { await nonCodexEvents.values.contains("refreshAccounts") }
        let claudeRecorded = await nonCodexEvents.values
        XCTAssertFalse(claudeRecorded.contains("willStart"))
        XCTAssertFalse(claudeRecorded.contains("completed"))

        // 3. Failed Codex OAuth invokes willStart but NEVER completed.
        let failedEvents = ActionRecorder<String>()
        let failingModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await failedEvents.record("refreshAccounts") },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/fail","state":"state-fail","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        return Data(#"{"status":"error"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        failingModel.onCodexSignInWillStart = {
            await failedEvents.record("willStart")
            return ["old.json"]
        }
        failingModel.onCodexSignInCompleted = { _ in
            await failedEvents.record("completed")
        }
        failingModel.beginSignIn(provider: GatewayOAuthProvider(id: "codex", name: "Codex"), presentUI: false)
        try await waitUntil { failingModel.signInTask == nil }
        let failedRecorded = await failedEvents.values
        XCTAssertTrue(failedRecorded.contains("willStart"))
        XCTAssertFalse(failedRecorded.contains("completed"))

        // 4. Cancelled Codex OAuth NEVER invokes completed.
        let cancelGate = AsyncCancellationGate()
        let cancelEvents = ActionRecorder<String>()
        let cancelModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await cancelEvents.record("refreshAccounts") },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/cancel","state":"state-cancel","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        try await cancelGate.wait()
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        cancelModel.onCodexSignInWillStart = {
            await cancelEvents.record("willStart")
            return ["old.json"]
        }
        cancelModel.onCodexSignInCompleted = { _ in
            await cancelEvents.record("completed")
        }
        cancelModel.beginSignIn(provider: GatewayOAuthProvider(id: "codex", name: "Codex"), presentUI: false)
        try await waitUntil { await cancelGate.isWaiting() }
        cancelModel.cancelGatewaySignIn()
        try await waitUntil { cancelModel.signInTask == nil }
        let cancelRecorded = await cancelEvents.values
        XCTAssertTrue(cancelRecorded.contains("willStart"))
        XCTAssertFalse(cancelRecorded.contains("completed"))
        XCTAssertFalse(cancelRecorded.contains("refreshAccounts"))
    }

    func testLifecycleCancellationDuringOAuthAndFinalizationSkipsAccountRefresh() async throws {
        // Cancel during the OAuth poll and wait for sign-in cleanup.
        let oauthGate = AsyncCancellationGate()
        let oauthRefreshes = ActionCounter()
        let oauthModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await oauthRefreshes.increment() },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/cancel","state":"state-cancel","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        try await oauthGate.wait()
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        oauthModel.beginSignIn(provider: GatewayOAuthProvider(id: "codex", name: "Codex"), presentUI: false)
        try await waitUntil { await oauthGate.isWaiting() }
        XCTAssertNotNil(oauthModel.signInTask)

        let oauthTask = try XCTUnwrap(oauthModel.signInTask)
        oauthModel.cancelSignInForLifecycle()
        await oauthTask.value
        XCTAssertNil(oauthModel.signInTask)
        XCTAssertNil(oauthModel.signIn)
        let oauthCancelled = await oauthGate.wasCancelled()
        XCTAssertTrue(oauthCancelled)
        let oauthRefreshCount = await oauthRefreshes.value
        XCTAssertEqual(oauthRefreshCount, 0)

        // Finalization blocks user cancellation while lifecycle cancellation still stops the task.
        let finalizeGate = AsyncCancellationGate()
        let finalizeRefreshes = ActionCounter()
        var observedFinalizing = false
        var observedTitle: String?
        var signInSnapshots: [String?] = []
        let finalizeModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: { await finalizeRefreshes.increment() },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/finalize","state":"state-finalize","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        finalizeModel.onSignInChange = { [weak finalizeModel] in
            signInSnapshots.append(finalizeModel?.signIn?.title)
        }
        finalizeModel.onCodexSignInCompleted = { [weak finalizeModel] _ in
            observedFinalizing = finalizeModel?.signIn?.finalizing ?? false
            observedTitle = finalizeModel?.signIn?.title
            try? await finalizeGate.wait()
        }
        finalizeModel.beginSignIn(provider: GatewayOAuthProvider(id: "codex", name: "Codex"), presentUI: false)
        try await waitUntil { await finalizeGate.isWaiting() }
        XCTAssertTrue(observedFinalizing)
        XCTAssertEqual(observedTitle, "Finishing Codex sign-in…")
        XCTAssertNotNil(finalizeModel.signInTask)

        // User-triggered cancelGatewaySignIn() MUST be ignored while finalizing.
        finalizeModel.cancelGatewaySignIn()
        XCTAssertEqual(finalizeModel.signIn?.finalizing, true)
        XCTAssertEqual(finalizeModel.signIn?.cancelling, false)
        let cancelledByUser = await finalizeGate.wasCancelled()
        XCTAssertFalse(cancelledByUser)

        let finalizeTask = try XCTUnwrap(finalizeModel.signInTask)
        finalizeModel.cancelSignInForLifecycle()
        await finalizeTask.value
        XCTAssertNil(finalizeModel.signInTask)
        XCTAssertNil(finalizeModel.signIn)
        let finalizeCancelled = await finalizeGate.wasCancelled()
        XCTAssertTrue(finalizeCancelled)
        let finalizeRefreshCount = await finalizeRefreshes.value
        XCTAssertEqual(finalizeRefreshCount, 0)
        XCTAssertTrue(signInSnapshots.contains("Signing in to Codex…"))
        XCTAssertTrue(signInSnapshots.contains("Finishing Codex sign-in…"))
        XCTAssertEqual(signInSnapshots.last ?? "non-nil", nil)

        // Other providers stay in finalization until the account refresh completes.
        let claudeRefreshGate = AsyncCancellationGate()
        var claudeTransitions: [String?] = []
        let claudeModel = makeModel(actions: GatewayViewModelActions(
            refreshAccounts: {
                try? await claudeRefreshGate.wait()
            },
            accountManagement: {
                GatewayAccountManagement(request: { method, path, _, _ in
                    switch (method, path) {
                    case ("POST", "oauth/auth-url"):
                        return Data(#"{"status":"ok","url":"https://auth.example.test/claude","state":"state-claude","flow":"browser","expires_in":60}"#.utf8)
                    case ("GET", "oauth/status"):
                        return Data(#"{"status":"ok"}"#.utf8)
                    default:
                        return Data(#"{"status":"ok","cancelled":true}"#.utf8)
                    }
                })
            }
        ))
        claudeModel.onSignInChange = { [weak claudeModel] in
            claudeTransitions.append(claudeModel?.signIn?.title)
        }
        claudeModel.beginSignIn(provider: GatewayOAuthProvider(id: "claude", name: "Claude"), presentUI: false)
        try await waitUntil { await claudeRefreshGate.isWaiting() }
        XCTAssertEqual(claudeModel.signIn?.finalizing, true)
        XCTAssertEqual(claudeModel.signIn?.title, "Finishing Claude sign-in…")
        await claudeRefreshGate.resume()
        try await waitUntil { claudeModel.signInTask == nil }
        XCTAssertNil(claudeModel.signIn)
        XCTAssertTrue(claudeTransitions.contains("Finishing Claude sign-in…"))
        XCTAssertEqual(claudeTransitions.last ?? "non-nil", nil)
    }
}

private actor ActionCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor ActionRecorder<Element: Sendable> {
    private(set) var values: [Element] = []
    func record(_ value: Element) { values.append(value) }
    func count() -> Int { values.count }
}

private actor AsyncCancellationGate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var waiting = false
    private var cancelled = false
    private var resumed = false

    func isWaiting() -> Bool { waiting }
    func wasCancelled() -> Bool { cancelled }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if cancelled {
                    cont.resume(throwing: CancellationError())
                } else if resumed {
                    cont.resume()
                } else {
                    waiting = true
                    continuation = cont
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func resume() {
        resumed = true
        waiting = false
        continuation?.resume()
        continuation = nil
    }

    private func cancel() {
        cancelled = true
        waiting = false
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
