import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class GatewayRoutingPresentationTests: XCTestCase {
    func testGivenEveryStrategyWhenPresentedThenTitleAndDistinctHelperExist() {
        XCTAssertEqual(GatewayRoutingStrategy.allCases.map(GatewayRoutingPresentation.title),
                       ["Round-robin", "Fill-first", "Weighted round-robin"])
        let helpers = GatewayRoutingStrategy.allCases.map(GatewayRoutingPresentation.helper)
        XCTAssertEqual(Set(helpers).count, helpers.count)
        XCTAssertTrue(helpers.allSatisfy { !$0.isEmpty && !$0.contains("\n") })
    }

    func testGivenAffinityChoicesWhenPresentedThenTitlesMatchTheMenus() {
        XCTAssertEqual(GatewaySessionAffinityTTL.allCases.map(GatewayRoutingPresentation.title),
                       ["30 minutes", "1 hour", "2 hours", "6 hours", "24 hours"])
        XCTAssertEqual(GatewayAffinityRebindPolicy.allCases.map(GatewayRoutingPresentation.title),
                       ["Any failure", "Quota exhausted only", "Never"])
    }

    func testGivenDefaultOptionsWhenSummarizedThenSummaryIsCompact() {
        XCTAssertEqual(GatewayRoutingPresentation.summary(GatewayRoutingOptions()),
                       "Round-robin · 3× retry · cooldown on")
        XCTAssertTrue(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions()))
    }

    func testGivenCustomOptionsWhenSummarizedThenAffinityRetriesAndCooldownAreReflected() {
        let options = GatewayRoutingOptions(
            strategy: .fillFirst, sessionAffinity: true, sessionAffinityTTL: .twoHours,
            requestRetry: 0, disableCooling: true
        )
        XCTAssertEqual(GatewayRoutingPresentation.summary(options),
                       "Fill-first · sticky sessions 2h · no retries · no cooldown")
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(options))
    }

    func testGivenOutOfRangeRetryValuesWhenSummarizedThenValuesAreClamped() {
        let options = GatewayRoutingOptions(requestRetry: 99, maxRetryInterval: 999)
        XCTAssertEqual(options.requestRetry, 5)
        XCTAssertEqual(options.maxRetryInterval, 120)
        XCTAssertEqual(GatewayRoutingPresentation.summary(options), "Round-robin · 5× retry · cooldown on")
    }

    func testGivenRetryWaitWhenSteppedThenValuesSnapToFiveSecondsInsideRange() {
        XCTAssertEqual(GatewayRoutingPresentation.steppedRetryInterval(37), 35)
        XCTAssertEqual(GatewayRoutingPresentation.steppedRetryInterval(32), 30)
        XCTAssertEqual(GatewayRoutingPresentation.steppedRetryInterval(120), 120)
        XCTAssertEqual(GatewayRoutingPresentation.steppedRetryInterval(125), 120)
        XCTAssertEqual(GatewayRoutingPresentation.steppedRetryInterval(-3), 0)
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryIntervalStep, 5)
    }

    func testGivenRetryValuesWhenLabeledThenZeroReadsAsOff() {
        XCTAssertEqual(GatewayRoutingPresentation.retryRoundsLabel(0), "No retries")
        XCTAssertEqual(GatewayRoutingPresentation.retryRoundsLabel(1), "1 retry")
        XCTAssertEqual(GatewayRoutingPresentation.retryRoundsLabel(3), "3 retries")
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryWaitLabel(0), "No wait")
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryWaitLabel(30), "30s")
    }

    func testGivenStrategyWhenCheckingWeightThenOnlyWeightedRoundRobinUsesIt() {
        XCTAssertTrue(GatewayRoutingPresentation.weightIsActive(.weightedRoundRobin))
        XCTAssertFalse(GatewayRoutingPresentation.weightIsActive(.roundRobin))
        XCTAssertFalse(GatewayRoutingPresentation.weightIsActive(.fillFirst))
    }

    func testGivenPriorityCopyWhenShownThenHigherNumbersAreTriedFirst() {
        XCTAssertEqual(GatewayRoutingPresentation.priorityHelp, "Higher numbers are tried first.")
    }

    func testGivenCutoverStateWhenCheckingRoutingEditsThenPostCutoverIsEditableAndLocksBlockIt() {
        XCTAssertTrue(GatewayRoutingPresentation.canEditRouting(settingsLocked: false, cutoverOperation: nil))
        XCTAssertFalse(GatewayRoutingPresentation.canEditRouting(settingsLocked: true, cutoverOperation: nil))
        XCTAssertFalse(GatewayRoutingPresentation.canEditRouting(settingsLocked: false, cutoverOperation: .apply))
        XCTAssertFalse(GatewayRoutingPresentation.canEditRouting(settingsLocked: false, cutoverOperation: .rollback))
        XCTAssertFalse(GatewayRoutingPresentation.canEditRouting(settingsLocked: true, cutoverOperation: .apply))
    }

    func testGivenSaveStatusesWhenPresentedThenMessagesMatch() {
        XCTAssertNil(GatewayRoutingSaveStatus.idle.message)
        XCTAssertEqual(GatewayRoutingSaveStatus.applied.message, "Applied")
        XCTAssertEqual(GatewayRoutingSaveStatus.failed("Nope").message, "Nope")
        XCTAssertEqual(GatewayRoutingSaveStatus.pending.message, "Saving…")
        XCTAssertEqual(GatewayRoutingSaveStatus.savedPendingRestart.message,
                       "Saved — takes effect when the gateway starts")
    }

    func testGivenMaxRetryCredentialsWhenLabeledThenZeroMeansAllAvailable() {
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryCredentialsLabel(0), "All available")
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryCredentialsLabel(1), "1 account")
        XCTAssertEqual(GatewayRoutingPresentation.maxRetryCredentialsLabel(50), "50 accounts")
    }

    func testGivenTransientCooldownValuesWhenLabeledThenSentinelsReadClearly() {
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(-1), "Disabled")
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(0), "Default (60s)")
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(45), "45s")
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(120), "2 min")
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(3600), "60 min")
        XCTAssertEqual(GatewayRoutingPresentation.transientCooldownLabel(90), "1 min 30s")
    }

    func testGivenTransientCooldownPresetsWhenListedThenTheyCoverSentinelsAndStayInRange() {
        let presets = GatewayRoutingPresentation.transientCooldownPresets
        XCTAssertEqual(presets.map(\.value), [-1, 0, 15, 30, 120, 300])
        XCTAssertEqual(presets.first?.title, "Disabled")
        XCTAssertEqual(presets[1].title, "Default (60s)")
        XCTAssertTrue(presets.allSatisfy { GatewayRoutingOptions.transientErrorCooldownSecondsRange.contains($0.value) })
        XCTAssertEqual(Set(presets.map(\.title)).count, presets.count)
    }

    func testGivenCustomTransientCooldownWhenParsedThenOnlyOneToThirtySixHundredIsAccepted() {
        XCTAssertEqual(GatewayRoutingPresentation.parseTransientCooldown("45"), .valid(45))
        XCTAssertEqual(GatewayRoutingPresentation.parseTransientCooldown(" 3600 "), .valid(3600))
        XCTAssertEqual(GatewayRoutingPresentation.parseTransientCooldown("1"), .valid(1))
        for bad in ["0", "-1", "3601", "", "abc", "4.5"] {
            XCTAssertEqual(GatewayRoutingPresentation.parseTransientCooldown(bad),
                           .invalid(GatewayRoutingPresentation.transientCooldownError), bad)
        }
    }

    func testGivenPinnedModelEntryWhenValidatedThenTrimmedValueIsAccepted() {
        XCTAssertEqual(GatewayRoutingPresentation.validatePinnedModel("  gpt-5-codex ", existing: []), .valid("gpt-5-codex"))
    }

    func testGivenInvalidPinnedModelWhenValidatedThenInlineErrorExplainsTheRule() {
        for bad in ["", "   ", "two words", "tab\tmodel", "line\nbreak", String(repeating: "a", count: 161), "modèle"] {
            XCTAssertEqual(GatewayRoutingPresentation.validatePinnedModel(bad, existing: []),
                           .invalid(GatewayRoutingPresentation.pinnedModelInvalidError), bad)
        }
    }

    func testGivenDuplicatePinnedModelWhenValidatedThenCaseInsensitiveDuplicateIsRejected() {
        XCTAssertEqual(GatewayRoutingPresentation.validatePinnedModel("GPT-5", existing: ["gpt-5"]),
                       .invalid(GatewayRoutingPresentation.pinnedModelDuplicateError("GPT-5")))
    }

    func testGivenFullPinnedListWhenValidatedThenCapIsEnforced() {
        let full = (0..<GatewayRoutingOptions.maxSessionAffinityRebindOnModels).map { "model-\($0)" }
        XCTAssertEqual(GatewayRoutingPresentation.validatePinnedModel("model-new", existing: full),
                       .invalid(GatewayRoutingPresentation.pinnedModelCapError))
        XCTAssertEqual(GatewayRoutingPresentation.pinnedModelCapError, "You can pin up to 100 models.")
        XCTAssertEqual(GatewayRoutingPresentation.pinnedModelsCount(3), "3 of 100")
    }

    func testGivenNewRoutingFieldsWhenChangedThenOptionsAreNoLongerDefault() {
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(forceModelPrefix: true)))
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(maxRetryCredentials: 2)))
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(saveCooldownStatus: true)))
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(transientErrorCooldownSeconds: -1)))
        XCTAssertFalse(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(sessionAffinityRebindOnModels: ["a"])))
        XCTAssertTrue(GatewayRoutingPresentation.isDefault(GatewayRoutingOptions(sessionAffinityRebindOnModels: [" "])))
    }
}

@MainActor
final class GatewayRoutingSaveTests: XCTestCase {
    private var directory: URL!
    private var store: GatewaySettingsStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexswap-routing-\(UUID().uuidString)", isDirectory: true)
        store = GatewaySettingsStore(url: directory.appendingPathComponent("gateway-settings.json"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel(locked: Bool = false) -> GatewayViewModel {
        GatewayViewModel(
            runtime: GatewayRuntime(),
            cutoverSettingsLocked: locked,
            settingsStore: store,
            actions: GatewayViewModelActions()
        )
    }

    private func waitForSave(_ model: GatewayViewModel) async throws {
        for _ in 0..<40 where model.routingSaveStatus == .pending {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testGivenRoutingEditWhenDebounceElapsesThenPolicyPersistsWithoutClobberingEngineFields() async throws {
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, port: 61_234, engine: .gateway))
        let model = makeModel()

        model.updateRouting { $0.strategy = .fillFirst }
        model.updateRouting { $0.requestRetry = 1 }
        XCTAssertEqual(model.configuration.routing.strategy, .fillFirst)
        XCTAssertEqual(model.routingSaveStatus, .pending)

        try await waitForSave(model)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.routing.strategy, .fillFirst)
        XCTAssertEqual(stored.routing.requestRetry, 1)
        XCTAssertEqual(stored.engine, .gateway)
        XCTAssertEqual(stored.port, 61_234)
        XCTAssertEqual(model.configuration.engine, .gateway)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
    }

    func testGivenRunningCutoverWhenEditingRoutingThenNothingChangesOrPersists() async throws {
        let model = makeModel()
        model.setCutoverOperation(.apply)
        XCTAssertFalse(model.canEditRouting)

        model.updateRouting { $0.strategy = .weightedRoundRobin }
        XCTAssertEqual(model.configuration.routing.strategy, .roundRobin)
        XCTAssertEqual(model.routingSaveStatus, .idle)

        model.saveRouting()
        XCTAssertEqual(model.routingSaveStatus, .failed(CutoverPresentation.switchingLockReason))
        XCTAssertNil(try store.load())
    }

    func testGivenPostCutoverGatewayEngineWhenUnlockedThenRoutingRemainsEditable() async throws {
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false, engine: .gateway))
        let model = makeModel(locked: false)
        model.reloadAfterCutover(allowsGatewayStartup: true)
        XCTAssertEqual(model.configuration.engine, .gateway)
        XCTAssertFalse(model.cutoverSettingsLocked)
        XCTAssertNil(model.cutoverOperation)
        XCTAssertTrue(model.canEditRouting)

        model.updateRouting { $0.sessionAffinity = true }
        try await waitForSave(model)
        XCTAssertEqual(try store.load()?.routing.sessionAffinity, true)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
    }

    func testGivenInterruptedCutoverLockWhenEditingRoutingThenEditsAndSaveAreBlocked() async throws {
        try store.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, engine: .gateway))
        let model = makeModel(locked: true)
        XCTAssertFalse(model.canEditRouting)

        model.updateRouting { $0.sessionAffinity = true }
        XCTAssertFalse(model.configuration.routing.sessionAffinity)
        XCTAssertEqual(model.routingSaveStatus, .idle)

        model.saveRouting()
        XCTAssertEqual(model.routingSaveStatus, .failed(CutoverPresentation.unresolvedLockReason))
        XCTAssertEqual(try store.load()?.routing.sessionAffinity, false)
    }

    func testGivenPendingRoutingSaveWhenSavingGatewaySettingsThenDebounceIsCancelled() throws {
        let model = makeModel()
        model.updateRouting { $0.strategy = .fillFirst }
        XCTAssertNotNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .pending)

        model.setPort("59123")
        XCTAssertNil(model.routingSaveTask)
        XCTAssertEqual(model.routingSaveStatus, .savedPendingRestart)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(stored.port, 59_123)
        XCTAssertEqual(stored.routing.strategy, .fillFirst)
    }

    func testGivenAbortedDraftWhenReloadingAfterCutoverWithEmptyStoreThenConfigurationResetsToDefaults() {
        let model = makeModel()
        model.updateRouting { $0.strategy = .fillFirst }
        model.cancelPendingRoutingSave()
        XCTAssertEqual(model.configuration.routing.strategy, .fillFirst)

        model.reloadAfterCutover(allowsGatewayStartup: true)
        XCTAssertEqual(model.configuration, EmbeddedGatewaySettings())
    }

    func testGivenLoadingModelCatalogWhenPausingForCutoverThenStateResetsToIdle() async {
        let model = makeModel()
        model.updateModelCatalog(.loading)
        await model.pauseForCutover()
        XCTAssertTrue(model.cutoverSettingsLocked)
        XCTAssertEqual(model.modelCatalog, .idle)
        XCTAssertNil(model.modelCatalogTask)
    }

    func testGivenCustomRoutingWhenRestoringDefaultsThenDefaultsPersist() async throws {
        let model = makeModel()
        model.updateRouting { $0.disableCooling = true }
        try await waitForSave(model)
        XCTAssertEqual(try store.load()?.routing.disableCooling, true)

        model.restoreDefaultRouting()
        XCTAssertTrue(GatewayRoutingPresentation.isDefault(model.configuration.routing))
        try await waitForSave(model)
        XCTAssertEqual(try store.load()?.routing, GatewayRoutingOptions())
    }

    func testGivenUnchangedValueWhenEditingRoutingThenNoSaveIsScheduled() {
        let model = makeModel()
        model.updateRouting { $0.strategy = .roundRobin }
        XCTAssertEqual(model.routingSaveStatus, .idle)
    }

    func testGivenPendingSaveWhenCutoverPausesThenTheSaveIsCancelled() async throws {
        let model = makeModel()
        model.updateRouting { $0.strategy = .fillFirst }
        model.cancelPendingRoutingSave()
        XCTAssertEqual(model.routingSaveStatus, .idle)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(try store.load())
    }
}
