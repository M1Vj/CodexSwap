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
        XCTAssertNotNil(GatewayRoutingSaveStatus.savedPendingRestart.message)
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
        GatewayViewModel(runtime: GatewayRuntime(), cutoverSettingsLocked: locked, settingsStore: store)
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
        XCTAssertEqual(model.routingSaveStatus, .idle)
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
