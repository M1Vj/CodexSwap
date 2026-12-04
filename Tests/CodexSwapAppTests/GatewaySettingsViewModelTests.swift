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
            cutoverSettingsLocked: locked,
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

    func testGivenRapidEditsAcrossEverySectionWhenDebounceElapsesThenOneSavePersistsThemAllWithoutClobberingEngineFields() async throws {
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 61_234, engine: .gateway))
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
        XCTAssertEqual(stored.engine, .gateway)
        XCTAssertEqual(stored.port, 61_234)
        XCTAssertFalse(stored.embeddedGatewayEnabled)
        XCTAssertEqual(model.configuration, stored)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
    }

    func testGivenEngineWrittenByCutoverAfterEditWhenSavingThenStoredEngineAndPortSurvive() async throws {
        let model = makeModel()
        model.updateNetwork { $0.passthroughHeaders = true }
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 60_001, pollSeconds: 90,
                                               engine: .gateway))

        try await waitForSave(model)
        let stored = try XCTUnwrap(store.load())
        XCTAssertTrue(stored.network.passthroughHeaders)
        XCTAssertEqual(stored.engine, .gateway)
        XCTAssertEqual(stored.port, 60_001)
        XCTAssertEqual(stored.pollSeconds, GatewayConfiguration.defaultPollSeconds)
        XCTAssertEqual(model.configuration.engine, .gateway)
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

    // MARK: Cutover lock

    func testGivenCutoverLockWhenEditingAnyPolicyThenNothingChangesOrPersists() async throws {
        for locked in [true, false] {
            let model = makeModel(locked: locked)
            if !locked { model.setCutoverOperation(.rollback) }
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

    func testGivenPendingPolicySaveWhenPausingForCutoverThenTheSaveIsCancelledAndNeverWritten() async throws {
        let model = makeModel()
        model.updateProviders { $0.codexResponseSteering = true }
        XCTAssertNotNil(model.routingSaveTask)

        await model.pauseForCutover()
        XCTAssertNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .idle)
        XCTAssertFalse(model.canEditRouting)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(try store.load())
    }

    func testGivenPendingPolicySaveWhenQuittingThenEditsFlushWithoutInvokingConfigure() async throws {
        let configured = ActionRecorder<EmbeddedGatewaySettings>()
        let model = makeModel(actions: GatewayViewModelActions(
            configure: { await configured.record($0) }
        ))
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 61_444, engine: .gateway))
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
        XCTAssertEqual(stored.engine, .gateway)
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
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 60_555, engine: .gateway))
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

    func testGivenReloadInFlightWhenPausingForCutoverThenItIsCancelledWithoutStatus() async throws {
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

        await model.pauseForCutover()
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

    func testGivenActionInFlightWhenPausingForCutoverThenItIsCancelledWithoutFeedback() async throws {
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

        await model.pauseForCutover()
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

    func testGivenCutoverOperationOrUnmanagedAccountWhenRunningSettingsActionThenItIsBlocked() async {
        let verifyCalls = ActionCounter()
        let model = makeModel(actions: GatewayViewModelActions(
            verifyAccount: { _ in
                await verifyCalls.increment()
                return GatewayCredentialVerificationResult(verified: true)
            }
        ))
        model.setCutoverOperation(.apply)
        model.perform(.verify, on: account())
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountActionFeedback)

        model.setCutoverOperation(nil)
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

        await model.pauseForCutover()
        XCTAssertFalse(model.accountOperationInFlight)
        XCTAssertNil(model.accountOperationSummary)
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled)
        let refreshCount = await refreshed.value
        XCTAssertEqual(refreshCount, 0)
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
