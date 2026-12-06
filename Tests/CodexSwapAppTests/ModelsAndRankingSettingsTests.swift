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
        guard case .clean = cleanOutcome else {
            return XCTFail("Expected .clean drain outcome")
        }
        XCTAssertGreaterThanOrEqual(cleanElapsed, 0.04, "Must genuinely await inner uncancelled rollback")
        XCTAssertEqual(timeline.snapshot(), ["rollback-complete", "gateway-stop"])
        _ = await op1.task.value

        // 2. Pre-deadline incomplete rollback delivers `replyToTerminate(false)` BEFORE any
        //    held async snapshot refresh completes, keeps `preparingToTerminate == true`
        //    until refusal is delivered, and retains the recovery gate until explicitly reconciled.
        let failedTracker = EngineMutationLifecycleTracker()
        let incompleteMsg = "Account ranking failed and partial priority changes could not be rolled back for alpha."
        let failOp = try XCTUnwrap(failedTracker.launch(cutoverActive: false) {
            await Task.detached {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }.value
            return incompleteMsg
        })
        let failTimeline = Timeline()
        let heldRefreshGate = Gate()
        var refreshTask: Task<Void, Never>?
        let failPending = failedTracker.beginTermination()
        XCTAssertTrue(failedTracker.preparingToTerminate, "Second quit must see preparingToTerminate immediately")
        let failOutcome = await failedTracker.settleQuit(
            pendingOps: failPending,
            timeoutNanoseconds: 2_000_000_000,
            replyToTerminate: { shouldQuit in
                XCTAssertFalse(shouldQuit)
                XCTAssertTrue(failedTracker.preparingToTerminate, "preparingToTerminate must stay true until refusal is sent")
                failTimeline.append("replied-false")
            },
            onCleanBeforeReply: {
                XCTFail("Incomplete rollback must never take clean quit branch")
            },
            onTimedOutAfterRefusal: {
                XCTFail("Pre-deadline failure must not be reported as timeout")
            },
            onFailedAfterRefusal: { errors in
                XCTAssertEqual(errors, [incompleteMsg])
                failTimeline.append("alert-shown")
                refreshTask = Task {
                    await heldRefreshGate.waitUntilReleased()
                    failTimeline.append("refresh-finished")
                }
            }
        )
        XCTAssertEqual(failOutcome, .failed([incompleteMsg]))
        XCTAssertFalse(failedTracker.preparingToTerminate)
        // Refusal was already delivered while async snapshot refresh is still held!
        XCTAssertEqual(failTimeline.snapshot(), ["replied-false", "alert-shown"])
        XCTAssertTrue(failedTracker.hasUnresolvedRecoveryErrors, "Displaying recovery error must NOT clear recovery gate")
        heldRefreshGate.release()
        await refreshTask?.value
        XCTAssertEqual(failTimeline.snapshot(), ["replied-false", "alert-shown", "refresh-finished"])
        _ = await failOp.task.value

        // Authoritative reconciliation clears the gate, and yielding afterwards proves ZERO
        // ghost re-insertion from `launch()`'s completion observer!
        let failEpoch = try XCTUnwrap(failedTracker.beginAuthoritativeReconciliation())
        XCTAssertTrue(failedTracker.completeAuthoritativeReconciliation(epoch: failEpoch, succeeded: true))
        await Task.yield()
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(failedTracker.hasUnresolvedRecoveryErrors, "Completion observer must not re-insert claimed error")

        // 3. Timed-out quit -> held op finishes late with incomplete rollback -> handle disappears ->
        //    BOTH consecutive quit attempts AND an alternating cutover attempt AND conflicting
        //    pin/rank launches ALL stay blocked until authoritative reconciliation succeeds!
        let lateFailTracker = EngineMutationLifecycleTracker()
        let lateGate = Gate()
        let lateErrMsg = "Partial rollback failure for team-work."
        let lateOp = try XCTUnwrap(lateFailTracker.launch(cutoverActive: false) {
            await lateGate.waitUntilReleased()
            lateGate.markFinished()
            return lateErrMsg
        })
        let firstQuitPending = lateFailTracker.beginTermination()
        var firstQuitReplies: [Bool] = []
        let startedLate = Date()
        let firstLateOutcome = await lateFailTracker.settleQuit(
            pendingOps: firstQuitPending,
            timeoutNanoseconds: 50_000_000,
            replyToTerminate: { firstQuitReplies.append($0) },
            onCleanBeforeReply: { XCTFail("Timed-out quit must not run clean shutdown") },
            onTimedOutAfterRefusal: {},
            onFailedAfterRefusal: { _ in XCTFail("Held op has not returned yet") }
        )
        let elapsedLate = Date().timeIntervalSince(startedLate)
        XCTAssertEqual(firstLateOutcome, .timedOut)
        XCTAssertEqual(firstQuitReplies, [false])
        XCTAssertLessThan(elapsedLate, 0.5, "Deadline must return promptly while op is held (took \(elapsedLate)s)")
        XCTAssertFalse(lateGate.isFinished)

        // While op is still held after timeout, conflicting pin/rank work is fenced.
        let fencedCounter = Counter()
        XCTAssertTrue(lateFailTracker.hasInFlightOperation)
        XCTAssertNil(lateFailTracker.launch(cutoverActive: false) {
            fencedCounter.increment()
            return nil
        })
        XCTAssertEqual(fencedCounter.value, 0)

        // Release held op with incomplete rollback error and wait until its handle is gone.
        lateGate.release()
        _ = await lateOp.task.value
        await Task.yield()
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(lateFailTracker.inFlightCount, 0, "Handle is gone after op finishes")
        XCTAssertTrue(lateFailTracker.hasUnresolvedRecoveryErrors, "Unresolved recovery error must persist")

        // Retry quit #1 (unreconciled) -> blocks teardown!
        let retry1Pending = lateFailTracker.beginTermination()
        XCTAssertTrue(retry1Pending.isEmpty)
        var retry1Replies: [Bool] = []
        let retry1Outcome = await lateFailTracker.settleQuit(
            pendingOps: retry1Pending,
            timeoutNanoseconds: 1_000_000_000,
            replyToTerminate: { retry1Replies.append($0) },
            onCleanBeforeReply: { XCTFail("Unreconciled recovery error must block retry quit #1") },
            onTimedOutAfterRefusal: { XCTFail("Should surface retained failure, not timeout") },
            onFailedAfterRefusal: { _ in }
        )
        XCTAssertEqual(retry1Outcome, .failed([lateErrMsg]))
        XCTAssertEqual(retry1Replies, [false])

        // Retry quit #2 (STILL unreconciled!) -> MUST STILL block teardown!
        let retry2Pending = lateFailTracker.beginTermination()
        var retry2Replies: [Bool] = []
        let retry2Outcome = await lateFailTracker.settleQuit(
            pendingOps: retry2Pending,
            timeoutNanoseconds: 1_000_000_000,
            replyToTerminate: { retry2Replies.append($0) },
            onCleanBeforeReply: { XCTFail("Showing the error once must NOT clear recovery gate for retry quit #2") },
            onTimedOutAfterRefusal: { XCTFail("Should surface retained failure, not timeout") },
            onFailedAfterRefusal: { _ in }
        )
        XCTAssertEqual(retry2Outcome, .failed([lateErrMsg]))
        XCTAssertEqual(retry2Replies, [false])

        // Alternating cutover attempt (STILL unreconciled!) -> MUST STILL abort with 0 cutover calls!
        let altCutoverPending = lateFailTracker.cancelAndSnapshotForCutover()
        let altCutoverErrors = await lateFailTracker.drainAndCheckCutoverPrecondition(pendingOps: altCutoverPending)
        XCTAssertEqual(altCutoverErrors, [lateErrMsg])

        // Conflicting mutation launch while unreconciled -> STILL fenced!
        XCTAssertNil(lateFailTracker.launch(cutoverActive: false) {
            fencedCounter.increment()
            return nil
        })
        XCTAssertEqual(fencedCounter.value, 0)

        // Failed reconciliation keeps everything blocked; successful reconciliation unlocks quit, cutover & launches!
        let lateEpoch = try XCTUnwrap(lateFailTracker.beginAuthoritativeReconciliation())
        XCTAssertFalse(lateFailTracker.completeAuthoritativeReconciliation(epoch: lateEpoch, succeeded: false))
        XCTAssertTrue(lateFailTracker.hasUnresolvedRecoveryErrors)

        XCTAssertTrue(lateFailTracker.completeAuthoritativeReconciliation(epoch: lateEpoch, succeeded: true))
        XCTAssertFalse(lateFailTracker.hasUnresolvedRecoveryErrors)
        let unlockedCutoverErrors = await lateFailTracker.drainAndCheckCutoverPrecondition(
            pendingOps: lateFailTracker.cancelAndSnapshotForCutover()
        )
        XCTAssertTrue(unlockedCutoverErrors.isEmpty)
        var cleanAfterRecoveryReplies: [Bool] = []
        let cleanAfterRecoveryOutcome = await lateFailTracker.settleQuit(
            pendingOps: lateFailTracker.beginTermination(),
            timeoutNanoseconds: 1_000_000_000,
            replyToTerminate: { cleanAfterRecoveryReplies.append($0) },
            onCleanBeforeReply: {},
            onTimedOutAfterRefusal: { XCTFail("Should succeed cleanly after reconciliation") },
            onFailedAfterRefusal: { _ in XCTFail("Should succeed cleanly after reconciliation") }
        )
        XCTAssertEqual(cleanAfterRecoveryOutcome, .clean)
        XCTAssertEqual(cleanAfterRecoveryReplies, [true])

        // 4. Cutover precondition aborts with ZERO cutover.run calls when a held op finishes
        //    with an incomplete rollback error, and after reconciliation no ghost error re-appears.
        let cutoverTracker = EngineMutationLifecycleTracker()
        let cutoverGate = Gate()
        let cutoverErr = "Incomplete ranking rollback for plus-work."
        let cutoverOp = try XCTUnwrap(cutoverTracker.launch(cutoverActive: false) {
            await cutoverGate.waitUntilReleased()
            return cutoverErr
        })
        let cutoverPending = cutoverTracker.cancelAndSnapshotForCutover()
        XCTAssertEqual(cutoverPending.count, 1)
        cutoverGate.release()
        var cutoverRunCount = 0
        let cutoverBlockingErrors = await cutoverTracker.drainAndCheckCutoverPrecondition(pendingOps: cutoverPending)
        if cutoverBlockingErrors.isEmpty {
            cutoverRunCount += 1
        }
        XCTAssertEqual(cutoverBlockingErrors, [cutoverErr])
        XCTAssertEqual(cutoverRunCount, 0, "Cutover must not run after an incomplete rollback")
        _ = await cutoverOp.task.value
        let cutoverEpoch = try XCTUnwrap(cutoverTracker.beginAuthoritativeReconciliation())
        XCTAssertTrue(cutoverTracker.completeAuthoritativeReconciliation(epoch: cutoverEpoch, succeeded: true))
        await Task.yield()
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(cutoverTracker.hasUnresolvedRecoveryErrors, "Observer must not ghost-reinsert claimed cutover error")

        // 5. Pre-start cancellation before first @MainActor tick produces ZERO engine calls.
        let preCancelTracker = EngineMutationLifecycleTracker()
        let preCancelCalls = Counter()
        let queuedPinWrapper = Task { @MainActor in
            guard let op = preCancelTracker.launch(cutoverActive: false, operation: {
                preCancelCalls.increment()
                return nil
            }) else { return }
            _ = await op.task.value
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
        let detachedOp = TrackedEngineOperation(
            id: UUID(),
            task: Task<String?, Never>.detached {
                try? await Task.sleep(nanoseconds: 40_000_000)
                detachedTimeline.append("detached-rollback-done")
                return nil
            }
        )
        let startedBlocked = Date()
        Task.detached {
            let outcome = await TerminationDrainCoordinator.awaitPendingOperations(
                [detachedOp],
                timeoutNanoseconds: 1_500_000_000
            )
            if case .clean = outcome {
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
