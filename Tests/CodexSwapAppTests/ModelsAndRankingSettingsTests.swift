import XCTest
import SwapKit
@testable import CodexSwapApp

final class ModelsAndRankingSettingsTests: XCTestCase {
    func testModelsSettingsTabsExcludeSubagentsAndReplaceBridgedWithOpenCodeProxy() {
        XCTAssertEqual(ModelsSettingsTab.allCases, [.catalog, .aliases, .connect, .openCodeProxy])
        XCTAssertEqual(ModelsSettingsTab.allCases.map(\.title), ["Catalog", "Aliases", "Connect", "OpenCode Proxy"])
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "bridged"), .openCodeProxy)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "subagents"), .catalog)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "unknown"), .catalog)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "openCodeProxy"), .openCodeProxy)
    }

    func testOpenCodeProxySettingsPresentationFiltersAndSummarizesAccurately() {
        let discovered = [
            BridgedModel(modelID: "deepseek-v4.1-flash-free", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "big-pickle", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "claude-opus-5", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "text-embedding-3-small", baseURL: "http://127.0.0.1:18080/zen/v1"),
        ]

        XCTAssertTrue(
            OpenCodeProxySettingsPresentation.exposedModels(
                discovered: discovered,
                enabled: false,
                freeModelsOnly: false,
                excludedModels: []
            ).isEmpty
        )

        let freeOnly = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: []
        )
        XCTAssertEqual(freeOnly.map(\.modelID), ["deepseek-v4.1-flash-free", "big-pickle"])

        let excluded = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: ["BIG-PICKLE"]
        )
        XCTAssertEqual(excluded.map(\.modelID), ["deepseek-v4.1-flash-free"])

        XCTAssertEqual(
            OpenCodeProxySettingsPresentation.statusSummary(reachable: false, discoveredCount: 0, exposedCount: 0),
            "Offline — local OpenCode Proxy is not listening"
        )
        XCTAssertEqual(
            OpenCodeProxySettingsPresentation.statusSummary(reachable: true, discoveredCount: 4, exposedCount: 2),
            "Reachable · 4 discovered · 2 exposed to Codex"
        )

        let rows = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: ["big-pickle"],
            search: ""
        )
        XCTAssertEqual(rows.map(\.modelID), ["big-pickle", "claude-opus-5", "deepseek-v4.1-flash-free", "text-embedding-3-small"])
        XCTAssertEqual(rows[0].isExcluded, true)
        XCTAssertEqual(rows[0].isExposed, false)
        XCTAssertEqual(rows[1].isBlockedByFreeOnly, true)
        XCTAssertEqual(rows[1].isExposed, false)
        XCTAssertEqual(rows[2].isFreeChat, true)
        XCTAssertEqual(rows[2].isExposed, true)
        XCTAssertEqual(rows[3].isNonChat, true)
        XCTAssertEqual(rows[3].isExposed, false)

        let filteredSearch = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: false,
            excludedModels: [],
            search: "embed"
        )
        XCTAssertEqual(filteredSearch.map(\.modelID), ["text-embedding-3-small"])
    }

    func testOpenCodeProxySettingsPresentationExcludesAndFlagsReservedCodexSlugs() {
        let discovered = [
            BridgedModel(modelID: "deepseek-v4.1-flash-free", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "gpt-6.1-sol", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "GPT-6.2-Sol", baseURL: "http://127.0.0.1:18080/zen/v1"),
        ]
        let reserved: Set<String> = ["gpt-6.1-sol", "gpt-6.2-sol"]

        let exposed = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: false,
            excludedModels: [],
            reservedCodexSlugs: reserved
        )
        XCTAssertEqual(exposed.map(\.modelID), ["deepseek-v4.1-flash-free"])

        let rows = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: false,
            excludedModels: [],
            search: "",
            reservedCodexSlugs: reserved
        )
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.modelID, $0) })
        XCTAssertEqual(byID["deepseek-v4.1-flash-free"]?.isReservedForCodex, false)
        XCTAssertEqual(byID["deepseek-v4.1-flash-free"]?.isExposed, true)
        XCTAssertEqual(byID["gpt-6.1-sol"]?.isReservedForCodex, true)
        XCTAssertEqual(byID["gpt-6.1-sol"]?.isExposed, false)
        XCTAssertEqual(byID["GPT-6.2-Sol"]?.isReservedForCodex, true)
        XCTAssertEqual(byID["GPT-6.2-Sol"]?.isExposed, false)
    }

    func testRankingRequestCoalescerHandlesCoalescingCutoverRejectionAndReset() {
        var coalescer = RankingRequestCoalescer()

        // 1. Cutover rejection from menu reverts optimistic menu row order without alert.
        let cutoverReject = coalescer.enqueue(
            RankingRequest(orderedAliases: ["b", "a"], expectedEngine: .legacy, fromMenu: true),
            cutoverActive: true,
            gatewaySettingsLocked: false,
            gatewayLockReason: nil,
            gatewayReachable: true,
            accountOperationInFlight: false
        )
        XCTAssertEqual(cutoverReject, .rejected(shouldRevertMenu: true, alertMessage: nil))

        // 2. Gateway accountOperationInFlight rejects menu drop with revert, and settings drop with message.
        let busyMenu = coalescer.enqueue(
            RankingRequest(orderedAliases: ["b", "a"], expectedEngine: .gateway, fromMenu: true),
            cutoverActive: false,
            gatewaySettingsLocked: false,
            gatewayLockReason: nil,
            gatewayReachable: true,
            accountOperationInFlight: true
        )
        XCTAssertEqual(busyMenu, .rejected(shouldRevertMenu: true, alertMessage: nil))

        let busySettings = coalescer.enqueue(
            RankingRequest(orderedAliases: ["b", "a"], expectedEngine: .gateway, fromMenu: false),
            cutoverActive: false,
            gatewaySettingsLocked: true,
            gatewayLockReason: "Switch in progress.",
            gatewayReachable: true,
            accountOperationInFlight: false
        )
        XCTAssertEqual(busySettings, .rejected(shouldRevertMenu: false, alertMessage: "Switch in progress."))

        // 3. Valid drops coalesce latest order while a drain is running.
        let first = coalescer.enqueue(
            RankingRequest(orderedAliases: ["b", "a", "c"], expectedEngine: .gateway, fromMenu: true),
            cutoverActive: false,
            gatewaySettingsLocked: false,
            gatewayLockReason: nil,
            gatewayReachable: true,
            accountOperationInFlight: false
        )
        guard case let .startDrain(gen1) = first else {
            return XCTFail("Expected .startDrain, got \(first)")
        }
        XCTAssertEqual(
            coalescer.nextRequest(generation: gen1)?.orderedAliases,
            ["b", "a", "c"]
        )

        XCTAssertEqual(
            coalescer.enqueue(
                RankingRequest(orderedAliases: ["c", "b", "a"], expectedEngine: .gateway, fromMenu: true),
                cutoverActive: false,
                gatewaySettingsLocked: false,
                gatewayLockReason: nil,
                gatewayReachable: true,
                accountOperationInFlight: false
            ),
            .coalesced
        )
        XCTAssertEqual(
            coalescer.enqueue(
                RankingRequest(orderedAliases: ["c", "a", "b"], expectedEngine: .gateway, fromMenu: true),
                cutoverActive: false,
                gatewaySettingsLocked: false,
                gatewayLockReason: nil,
                gatewayReachable: true,
                accountOperationInFlight: false
            ),
            .coalesced
        )
        XCTAssertEqual(coalescer.nextRequest(generation: gen1)?.orderedAliases, ["c", "a", "b"])
        XCTAssertNil(coalescer.nextRequest(generation: gen1))
        XCTAssertFalse(coalescer.isRunning)

        // 4. Reset cancels pending work and isolates stale generations.
        let second = coalescer.enqueue(
            RankingRequest(orderedAliases: ["a", "b"], expectedEngine: .legacy, fromMenu: false),
            cutoverActive: false,
            gatewaySettingsLocked: false,
            gatewayLockReason: nil,
            gatewayReachable: false,
            accountOperationInFlight: false
        )
        guard case let .startDrain(gen2) = second else {
            return XCTFail("Expected .startDrain")
        }
        coalescer.reset()
        XCTAssertFalse(coalescer.isRunning)
        XCTAssertNil(coalescer.pending)
        XCTAssertNil(coalescer.nextRequest(generation: gen2))
    }

    func testPlanBadgeWordBoundaryDeduplicationPreservesSubstringsAndSuppressesStandaloneTokens() {
        XCTAssertEqual(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "pro", alias: "professor"),
            "Pro"
        )
        XCTAssertEqual(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "free", alias: "freeman"),
            "Free"
        )
        XCTAssertNil(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "team", alias: "work-team")
        )
        XCTAssertNil(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "team", alias: "work_team")
        )
        XCTAssertNil(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "plus", alias: "alice (Plus)")
        )
        XCTAssertEqual(
            MenuAccountPresentation.deduplicatedPlanBadge(planType: "team", alias: "teammate"),
            "Team"
        )
    }

    func testTerminationDrainCoordinatorAwaitsDelayedRankingRollbackBeforeShutdown() async {
        final class Timeline: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [String] = []
            func append(_ value: String) {
                lock.lock(); entries.append(value); lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock(); defer { lock.unlock() }; return entries
            }
        }
        let timeline = Timeline()

        // Simulate a cancelled ranking task running an uncancelled detached rollback write.
        let rankingTask = Task<Void, Never> {
            await Task.detached {
                try? await Task.sleep(nanoseconds: 60_000_000)
                timeline.append("rollback-complete")
            }.value
        }
        rankingTask.cancel()

        let finishedInTime = await TerminationDrainCoordinator.awaitPendingTasks(
            [rankingTask],
            timeoutNanoseconds: 2_000_000_000
        )
        timeline.append("gateway-stop")

        XCTAssertTrue(finishedInTime)
        XCTAssertEqual(timeline.snapshot(), ["rollback-complete", "gateway-stop"])

        // Bounded timeout returns false without hanging if a task never exits.
        let hungTask = Task<Void, Never> {
            await Task.detached {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }.value
        }
        let timedOut = await TerminationDrainCoordinator.awaitPendingTasks(
            [hungTask],
            timeoutNanoseconds: 40_000_000
        )
        XCTAssertFalse(timedOut)
    }

    func testOpenCodeProxySettingsDraftBlocksEditsBeforeDelayedHydrationAndPreservesSavedExclusions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SettingsStore(url: dir.appendingPathComponent("settings.json"))
        _ = try await store.updatePersisting { settings in
            settings.openCodeProxyModelsEnabled = true
            settings.openCodeProxyFreeModelsOnly = true
            settings.openCodeProxyExcludedModels = ["paid-model", "embed-v1"]
        }
        let coordinator = OpenCodeProxySettingsPersistenceCoordinator(store: store, writeDelayNanoseconds: 40_000_000)

        var draft = OpenCodeProxySettingsDraft()
        XCTAssertFalse(draft.hasHydrated)
        // Early click while hydration is still in flight MUST be ignored (no default overwrite).
        XCTAssertNil(draft.setEnabled(false))
        XCTAssertNil(draft.setFreeModelsOnly(false))
        XCTAssertNil(draft.setModel("other-model", enabled: false))
        XCTAssertNil(draft.enableAll())

        let token = draft.reloadToken
        let loaded = await coordinator.current()
        XCTAssertTrue(draft.applyHydration(loaded, token: token))
        XCTAssertTrue(draft.hasHydrated)
        XCTAssertEqual(draft.freeModelsOnly, true)
        XCTAssertEqual(draft.excludedModels, ["paid-model", "embed-v1"])

        // Now toggling the master switch preserves saved freeModelsOnly and excludedModels.
        let payload = try XCTUnwrap(draft.setEnabled(false))
        XCTAssertEqual(payload.snapshot.modelsEnabled, false)
        XCTAssertEqual(payload.snapshot.freeModelsOnly, true)
        XCTAssertEqual(payload.snapshot.excludedModels, ["paid-model", "embed-v1"])
        let accepted = try await coordinator.persist(payload.snapshot)
        XCTAssertTrue(accepted)

        let persisted = await coordinator.current()
        XCTAssertFalse(persisted.openCodeProxyModelsEnabled)
        XCTAssertTrue(persisted.openCodeProxyFreeModelsOnly)
        XCTAssertEqual(persisted.openCodeProxyExcludedModels, ["paid-model", "embed-v1"])
    }
}
