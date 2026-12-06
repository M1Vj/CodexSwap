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

    @MainActor
    func testTerminationDrainAndMutationLifecycleEnforceDeadlineFailurePropagationFencingAndPreStartCancel() async throws {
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
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var released = false
            private var finished = false
            private var continuation: CheckedContinuation<Void, Never>?

            func waitUntilReleased() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if released {
                        lock.unlock()
                        cont.resume()
                    } else {
                        continuation = cont
                        lock.unlock()
                    }
                }
            }

            func release() {
                lock.lock()
                released = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume()
            }

            func markFinished() {
                lock.lock(); finished = true; lock.unlock()
            }

            var isFinished: Bool {
                lock.lock(); defer { lock.unlock() }; return finished
            }
        }

        // 1. Delayed rollback inside an inner uncancelled detached task (mirroring GatewayCodexAccounts)
        //    completes cleanly BEFORE shutdown runs.
        let cleanTracker = EngineMutationLifecycleTracker()
        let timeline = Timeline()
        let op1 = try XCTUnwrap(cleanTracker.launch(cutoverActive: false) {
            await Task.detached {
                try? await Task.sleep(nanoseconds: 60_000_000)
                timeline.append("rollback-complete")
            }.value
            return nil
        })
        let cleanOps = cleanTracker.beginTermination()
        XCTAssertEqual(cleanOps.count, 1)
        let startedClean = Date()
        let cleanOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
            cleanOps,
            timeoutNanoseconds: 2_000_000_000
        )
        let cleanElapsed = Date().timeIntervalSince(startedClean)
        timeline.append("gateway-stop")
        XCTAssertEqual(cleanOutcome, .clean)
        XCTAssertGreaterThanOrEqual(cleanElapsed, 0.04, "Must genuinely await inner uncancelled rollback")
        XCTAssertEqual(timeline.snapshot(), ["rollback-complete", "gateway-stop"])
        _ = await op1.value

        // 2. Incomplete rollback finishing BEFORE the deadline propagates `.failed([message])`
        //    so quit is cancelled and recovery error is surfaced (never silently `.clean`).
        let failedTracker = EngineMutationLifecycleTracker()
        let incompleteMsg = "Account ranking failed and partial priority changes could not be rolled back for alpha."
        let failOp = try XCTUnwrap(failedTracker.launch(cutoverActive: false) {
            await Task.detached {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }.value
            return incompleteMsg
        })
        let failOps = failedTracker.beginTermination()
        let failOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
            failOps,
            timeoutNanoseconds: 2_000_000_000
        )
        XCTAssertEqual(failOutcome, .failed([incompleteMsg]))
        _ = await failOp.value

        // 3. Timed-out quit returns `.timedOut` promptly while held mutation stays unfinished,
        //    keeps the original handle tracked, fences new pin/rank work, lets cutover await it,
        //    and lets a retry quit drain the exact same handle once released.
        let fencedTracker = EngineMutationLifecycleTracker()
        let gate = Gate()
        let fencedCounter = Counter()
        let heldOp = try XCTUnwrap(fencedTracker.launch(cutoverActive: false) {
            await gate.waitUntilReleased()
            gate.markFinished()
            return nil
        })

        let firstQuitOps = fencedTracker.beginTermination()
        let startedAt = Date()
        let timeoutOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
            firstQuitOps,
            timeoutNanoseconds: 50_000_000
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertEqual(timeoutOutcome, .timedOut)
        XCTAssertLessThan(elapsed, 0.5, "Deadline must return promptly without waiting for held task (took \(elapsed)s)")
        XCTAssertFalse(gate.isFinished, "Held mutation must still be unfinished at deadline return")

        // Quit cancels after timeout, reopening UI — original handle must STILL fence new mutations.
        fencedTracker.cancelTermination()
        XCTAssertTrue(fencedTracker.hasInFlightOperation)
        XCTAssertEqual(fencedTracker.inFlightCount, 1)
        let fencedAttempt = fencedTracker.launch(cutoverActive: false) {
            fencedCounter.increment()
            return nil
        }
        XCTAssertNil(fencedAttempt, "Conflicting pin/rank work must be fenced until timed-out op finishes")
        XCTAssertEqual(fencedCounter.value, 0)

        // Cutover snapshot still observes the exact original held op.
        XCTAssertEqual(fencedTracker.cancelAndSnapshotForCutover().count, 1)

        // Second quit drains the SAME original held op once released.
        let retryQuitOps = fencedTracker.beginTermination()
        XCTAssertEqual(retryQuitOps.count, 1)
        gate.release()
        let retryOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
            retryQuitOps,
            timeoutNanoseconds: 1_000_000_000
        )
        XCTAssertEqual(retryOutcome, .clean)
        XCTAssertTrue(gate.isFinished)
        _ = await heldOp.value
        // Allow MainActor cleanup task to clear the finished op entry.
        await Task.yield()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(fencedTracker.hasInFlightOperation)

        // 4. Pre-start cancellation before first @MainActor tick produces ZERO engine calls.
        let preCancelTracker = EngineMutationLifecycleTracker()
        let preCancelCalls = Counter()
        let queuedPinWrapper = Task { @MainActor in
            guard let op = preCancelTracker.launch(cutoverActive: false, operation: {
                preCancelCalls.increment()
                return nil
            }) else { return }
            _ = await op.value
        }
        queuedPinWrapper.cancel()
        _ = preCancelTracker.beginTermination()
        await queuedPinWrapper.value
        XCTAssertEqual(preCancelCalls.value, 0, "Cancelled pre-start pin wrapper must never invoke the engine")
    }

    func testTerminationDrainCoordinatorCompletesDetachedRollbackWhileMainThreadBlocks() {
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
        // Mirrors applicationWillTerminate: main thread blocks on DispatchSemaphore while
        // a detached task awaits a non-@MainActor engine rollback before stopping the gateway.
        let sem = DispatchSemaphore(value: 0)
        let detachedTimeline = Timeline()
        let detachedOp = Task<String?, Never>.detached {
            try? await Task.sleep(nanoseconds: 40_000_000)
            detachedTimeline.append("detached-rollback-done")
            return nil
        }
        let startedBlocked = Date()
        Task.detached {
            let outcome = await TerminationDrainCoordinator.awaitPendingOperations(
                [detachedOp],
                timeoutNanoseconds: 1_500_000_000
            )
            if outcome == .clean {
                detachedTimeline.append("gateway-stopped")
            }
            sem.signal()
        }
        let waitResult = sem.wait(timeout: .now() + 1.0)
        let blockedElapsed = Date().timeIntervalSince(startedBlocked)
        XCTAssertEqual(waitResult, .success)
        XCTAssertLessThan(blockedElapsed, 0.8)
        XCTAssertEqual(detachedTimeline.snapshot(), ["detached-rollback-done", "gateway-stopped"])
    }

    func testWriteControlBoundaryKeepsIncompleteSingleCandidateTeamRowsReadOnly() {
        let gwTeam = GatewayAccount(
            id: "gw-team-a",
            provider: "codex",
            email: "member@example.com",
            priority: 4,
            accountID: "acct-team-a",
            planType: "team"
        )
        let completeRow = AccountSettingsRow(
            alias: "member-team",
            email: "member@example.com",
            accountID: "acct-team-a",
            planType: "team",
            priority: 4,
            rank: 1,
            rankCount: 1,
            ownership: .standalone,
            canRemoveStandalone: false,
            isActive: false,
            isSticky: false,
            needsLogin: false,
            routingEnabled: true,
            isDraining: false,
            usageSummary: "",
            usageWindows: [],
            usageLimitSettings: .disabled,
            usageLimitReachedWindows: [],
            resetCreditStatus: .unavailable
        )
        let missingIDRow = AccountSettingsRow(
            alias: "member-team-missing-id",
            email: "member@example.com",
            accountID: "",
            planType: "team",
            priority: 4,
            rank: 1,
            rankCount: 1,
            ownership: .standalone,
            canRemoveStandalone: false,
            isActive: false,
            isSticky: false,
            needsLogin: false,
            routingEnabled: true,
            isDraining: false,
            usageSummary: "",
            usageWindows: [],
            usageLimitSettings: .disabled,
            usageLimitReachedWindows: [],
            resetCreditStatus: .unavailable
        )
        let missingEmailRow = AccountSettingsRow(
            alias: "member-team-missing-email",
            email: "",
            accountID: "acct-team-a",
            planType: "team",
            priority: 4,
            rank: 1,
            rankCount: 1,
            ownership: .standalone,
            canRemoveStandalone: false,
            isActive: false,
            isSticky: false,
            needsLogin: false,
            routingEnabled: true,
            isDraining: false,
            usageSummary: "",
            usageWindows: [],
            usageLimitSettings: .disabled,
            usageLimitReachedWindows: [],
            resetCreditStatus: .unavailable
        )

        XCTAssertEqual(SettingsPresentation.matchGatewayAccount(for: completeRow, in: [gwTeam])?.id, "gw-team-a")
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: missingIDRow, in: [gwTeam]))
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: missingEmailRow, in: [gwTeam]))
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
