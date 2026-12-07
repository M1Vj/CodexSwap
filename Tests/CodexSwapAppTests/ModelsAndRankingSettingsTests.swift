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

    func testDisplayAliasAndPlanBadgeRendersUniformTeamPlusAndK12BadgesAndStripsAutoPlanSuffix() {
        let plus = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "alice", planType: "plus")
        XCTAssertEqual(plus.displayAlias, "alice")
        XCTAssertEqual(plus.planBadge, "Plus")

        let k12 = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "campus-id", planType: "k12")
        XCTAssertEqual(k12.displayAlias, "campus-id")
        XCTAssertEqual(k12.planBadge, "K12")

        // Auto-generated " - team" disambiguation suffix moves cleanly into the uniform Team badge.
        let teamAuto = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "campus-id - team", planType: "team")
        XCTAssertEqual(teamAuto.displayAlias, "campus-id")
        XCTAssertEqual(teamAuto.planBadge, "Team")

        // Auto-generated " - team - ab12" retains the short ID disambiguator while showing the Team badge.
        let teamShortID = MenuAccountPresentation.displayAliasAndPlanBadge(
            alias: "campus-id - team - ab12",
            planType: "team"
        )
        XCTAssertEqual(teamShortID.displayAlias, "campus-id - ab12")
        XCTAssertEqual(teamShortID.planBadge, "Team")

        // Custom aliases keep their name intact AND still show the uniform plan badge.
        let customTeam = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "work-team", planType: "team")
        XCTAssertEqual(customTeam.displayAlias, "work-team")
        XCTAssertEqual(customTeam.planBadge, "Team")

        let professor = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "professor", planType: "pro")
        XCTAssertEqual(professor.displayAlias, "professor")
        XCTAssertEqual(professor.planBadge, "Pro")

        let emptyBase = MenuAccountPresentation.displayAliasAndPlanBadge(alias: " - team", planType: "team")
        XCTAssertEqual(emptyBase.displayAlias, " - team")
        XCTAssertEqual(emptyBase.planBadge, "Team")

        let noPlan = MenuAccountPresentation.displayAliasAndPlanBadge(alias: "alpha", planType: nil)
        XCTAssertEqual(noPlan.displayAlias, "alpha")
        XCTAssertNil(noPlan.planBadge)
    }

    func testGatewayActiveAccountTrackerHighlightsLiveRoutedPinnedAndNextEligibleAccount() throws {
        func makeAccount(
            alias: String,
            email: String,
            accountID: String,
            planType: String,
            priority: Int,
            needsLogin: Bool = false,
            usedPercent: Int = 10
        ) -> Account {
            var acc = Account(
                alias: alias,
                email: email,
                accountID: accountID,
                planType: planType,
                accessToken: "tok-\(alias)",
                needsLogin: needsLogin,
                usage: [UsageWindow(label: "5h", usedPercent: usedPercent, windowSeconds: 18_000, resetAt: nil)],
                routingEnabled: true
            )
            acc.priority = priority
            return acc
        }

        func makeGW(
            id: String,
            email: String,
            accountID: String,
            planType: String,
            priority: Int,
            success: Int = 0,
            recentRequests: [GatewayRequestBucket] = [],
            disabled: Bool = false
        ) -> GatewayAccount {
            GatewayAccount(
                id: id,
                provider: "codex",
                email: email,
                disabled: disabled,
                success: success,
                failed: 0,
                recentRequests: recentRequests,
                priority: priority,
                accountID: accountID,
                planType: planType
            )
        }

        let first = makeAccount(alias: "alpha", email: "alpha@example.com", accountID: "acct-a", planType: "plus", priority: 3)
        let second = makeAccount(alias: "beta", email: "beta@example.com", accountID: "acct-b", planType: "k12", priority: 2)
        let team = makeAccount(alias: "beta - team", email: "beta@example.com", accountID: "acct-t", planType: "team", priority: 1)
        let roster = [first, second, team]

        var tracker = GatewayActiveAccountTracker()
        let baselineSnap = GatewaySnapshot(
            status: .reachable,
            version: "8.1.14",
            accounts: [
                makeGW(id: "gw-a", email: "alpha@example.com", accountID: "acct-a", planType: "plus", priority: 3, success: 0),
                makeGW(id: "gw-b", email: "beta@example.com", accountID: "acct-b", planType: "k12", priority: 2, success: 0),
                makeGW(id: "gw-t", email: "beta@example.com", accountID: "acct-t", planType: "team", priority: 1, success: 0),
            ]
        )
        tracker.observeGatewaySnapshot(baselineSnap)

        // 1. Idle (0 requests, unpinned) -> highlights top healthy account in rotation.
        let idle = tracker.resolve(roster: roster, gatewaySnapshot: baselineSnap, pinnedAlias: nil)
        XCTAssertEqual(idle, GatewayActiveAccountSelection(alias: "alpha", source: .nextInRotation))

        // 2. When #1 is 100% exhausted while idle -> highlights next healthy eligible account (#2).
        let exhaustedFirst = makeAccount(alias: "alpha", email: "alpha@example.com", accountID: "acct-a", planType: "plus", priority: 3, usedPercent: 100)
        let exhaustedIdle = tracker.resolve(roster: [exhaustedFirst, second, team], gatewaySnapshot: baselineSnap, pinnedAlias: nil)
        XCTAssertEqual(exhaustedIdle, GatewayActiveAccountSelection(alias: "beta", source: .nextInRotation))

        // 3. Live request delta on Team account -> highlights exact Team account as currently in use!
        let liveTeamSnap = GatewaySnapshot(
            status: .reachable,
            version: "8.1.14",
            accounts: [
                makeGW(id: "gw-a", email: "alpha@example.com", accountID: "acct-a", planType: "plus", priority: 3, success: 0),
                makeGW(id: "gw-b", email: "beta@example.com", accountID: "acct-b", planType: "k12", priority: 2, success: 0),
                makeGW(id: "gw-t", email: "beta@example.com", accountID: "acct-t", planType: "team", priority: 1, success: 2),
            ]
        )
        tracker.observeGatewaySnapshot(liveTeamSnap)
        let activeTeam = tracker.resolve(roster: roster, gatewaySnapshot: liveTeamSnap, pinnedAlias: nil)
        XCTAssertEqual(activeTeam, GatewayActiveAccountSelection(alias: "beta - team", source: .lastRouted))
        XCTAssertEqual(activeTeam.menuSelectionLabel, "Currently in use")

        // 4. Pinning another account immediately shifts highlight to the pinned account until a newer request runs.
        tracker.notePinnedAlias("beta")
        let pinned = tracker.resolve(roster: roster, gatewaySnapshot: liveTeamSnap, pinnedAlias: "beta")
        XCTAssertEqual(pinned, GatewayActiveAccountSelection(alias: "beta", source: .pinned))

        func makeBucket(_ time: String, success: Int, failed: Int = 0) throws -> GatewayRequestBucket {
            let json = #"{"time":"\#(time)","success":\#(success),"failed":\#(failed)}"#
            return try JSONDecoder().decode(GatewayRequestBucket.self, from: Data(json.utf8))
        }

        // 5. Cold launch without a delta uses the most recent active recentRequests bucket.
        var coldTracker = GatewayActiveAccountTracker()
        let coldSnap = GatewaySnapshot(
            status: .reachable,
            version: "8.1.14",
            accounts: [
                makeGW(
                    id: "gw-a", email: "alpha@example.com", accountID: "acct-a", planType: "plus", priority: 3, success: 5,
                    recentRequests: [
                        try makeBucket("19:00-19:10", success: 5),
                        try makeBucket("19:10-19:20", success: 0),
                    ]
                ),
                makeGW(
                    id: "gw-b", email: "beta@example.com", accountID: "acct-b", planType: "k12", priority: 2, success: 1,
                    recentRequests: [
                        try makeBucket("19:00-19:10", success: 0),
                        try makeBucket("19:10-19:20", success: 1),
                    ]
                ),
            ]
        )
        coldTracker.observeGatewaySnapshot(coldSnap)
        let coldResolved = coldTracker.resolve(roster: roster, gatewaySnapshot: coldSnap, pinnedAlias: nil)
        XCTAssertEqual(coldResolved, GatewayActiveAccountSelection(alias: "beta", source: .lastRouted))

        // 6. Gateway disconnect resets baseline cleanly without crashing and falls back safely.
        let offlineSnap = GatewaySnapshot(status: .unreachable, accounts: [])
        tracker.observeGatewaySnapshot(offlineSnap)
        XCTAssertNil(tracker.lastDeltaGatewayID)
        let offlineResolved = tracker.resolve(roster: roster, gatewaySnapshot: offlineSnap, pinnedAlias: nil)
        XCTAssertEqual(offlineResolved, GatewayActiveAccountSelection(alias: "alpha", source: .nextInRotation))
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

        // 6. Late cancelled foreground wrapper calling `claimFinishedOperation` AFTER drainer
        //    claimed the op and reconciliation cleared it MUST NOT ghost-reinsert the error!
        let ghostTracker = EngineMutationLifecycleTracker()
        let ghostGate = Gate()
        let ghostErr = "Partial ranking rollback for alpha."
        let ghostOp = try XCTUnwrap(ghostTracker.launch(cutoverActive: false) {
            await ghostGate.waitUntilReleased()
            return ghostErr
        })
        let ghostPending = ghostTracker.cancelAndSnapshotForCutover()
        ghostGate.release()
        let drainedGhostErrors = await ghostTracker.drainAndCheckCutoverPrecondition(pendingOps: ghostPending)
        XCTAssertEqual(drainedGhostErrors, [ghostErr])
        let ghostEpoch = try XCTUnwrap(ghostTracker.beginAuthoritativeReconciliation())
        XCTAssertTrue(ghostTracker.completeAuthoritativeReconciliation(epoch: ghostEpoch, succeeded: true))
        XCTAssertFalse(ghostTracker.hasUnresolvedRecoveryErrors)
        // Now simulate the cancelled foreground Task waking up on @MainActor and calling claimFinishedOperation.
        let lateErrorMessage = await ghostOp.task.value
        ghostTracker.claimFinishedOperation(ghostOp, errorMessage: lateErrorMessage)
        XCTAssertFalse(
            ghostTracker.hasUnresolvedRecoveryErrors,
            "Late cancelled foreground claimFinishedOperation must be idempotent and never ghost-reinsert reconciled error"
        )
    }

    @MainActor
    func testProductionRecoveryReconciliationBlocksOnStaleReachableSnapshotAndUnreconciledState() async throws {
        final class AtomicBool: @unchecked Sendable {
            private let lock = NSLock()
            private var flag: Bool
            init(_ initial: Bool) { self.flag = initial }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return flag }
            func set(_ newValue: Bool) { lock.lock(); flag = newValue; lock.unlock() }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let probeReachable = AtomicBool(false)
        let engineStateVerified = AtomicBool(false)
        let snapshotOK = AtomicBool(true)

        // Construct a real GatewayViewModel whose CACHED snapshot is STALE `.reachable`!
        let staleReachableRuntime = GatewayRuntime(
            .running,
            connection: GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: [])
        )
        let gatewayVM = GatewayViewModel(
            runtime: staleReachableRuntime,
            settingsStore: GatewaySettingsStore(url: dir.appendingPathComponent("gateway-settings.json")),
            actions: GatewayViewModelActions(
                refreshAccountsAuthoritatively: {
                    probeReachable.get()
                }
            )
        )
        XCTAssertEqual(gatewayVM.snapshot.status, .reachable, "Precondition: cached snapshot starts stale .reachable")

        let tracker = EngineMutationLifecycleTracker()
        let err = "Account ranking failed and partial priority changes could not be rolled back for alpha."
        let failedOp = try XCTUnwrap(tracker.launch(cutoverActive: false) { err })
        let returnedErr = await failedOp.task.value
        tracker.claimFinishedOperation(failedOp, errorMessage: returnedErr)
        XCTAssertTrue(tracker.hasUnresolvedRecoveryErrors)

        func runProductionReconciliation() async -> Bool {
            await tracker.reconcileRecoveryState(
                isGatewayMode: { true },
                isBlockedByLifecycle: { false },
                refreshGatewayAuthoritatively: { await gatewayVM.refreshGatewayAccountsAuthoritatively() },
                refreshSnapshotAuthoritatively: { snapshotOK.get() },
                verifyEngineRoutingState: { engineStateVerified.get() }
            )
        }

        // 1. Stale `.reachable` snapshot + failing live probe -> MUST stay blocked across quit, cutover, and mutations!
        probeReachable.set(false)
        engineStateVerified.set(true)
        let clearedWhenProbeFails = await runProductionReconciliation()
        XCTAssertFalse(clearedWhenProbeFails, "Failing live gateway probe must not trust stale cached .reachable snapshot")
        XCTAssertTrue(tracker.hasUnresolvedRecoveryErrors)
        XCTAssertNil(tracker.launch(cutoverActive: false) { nil })
        let blockedCutover1 = await tracker.drainAndCheckCutoverPrecondition(pendingOps: tracker.cancelAndSnapshotForCutover())
        XCTAssertEqual(blockedCutover1, [err])

        // 2. Live gateway IS reachable, BUT engine authoritative verification fails (mismatched / unrecovered priorities)
        //    -> MUST STILL stay blocked across quit, cutover, and mutations!
        probeReachable.set(true)
        engineStateVerified.set(false)
        let clearedWhenMismatched = await runProductionReconciliation()
        XCTAssertFalse(clearedWhenMismatched, "Reachable gateway with unreconciled priorities must keep recovery gate closed")
        XCTAssertTrue(tracker.hasUnresolvedRecoveryErrors)
        var quitBlockedReplies: [Bool] = []
        let quitWhileMismatched = await tracker.settleQuit(
            pendingOps: tracker.beginTermination(),
            timeoutNanoseconds: 1_000_000_000,
            replyToTerminate: { quitBlockedReplies.append($0) },
            onCleanBeforeReply: { XCTFail("Mismatched authoritative state must block quit") },
            onTimedOutAfterRefusal: { XCTFail("Expected retained failure") },
            onFailedAfterRefusal: { _ in }
        )
        XCTAssertEqual(quitWhileMismatched, .failed([err]))
        XCTAssertEqual(quitBlockedReplies, [false])

        // 3. Snapshot read aborted/failed (even when live probe and engine check would pass) -> MUST stay blocked!
        snapshotOK.set(false)
        engineStateVerified.set(true)
        let clearedWhenSnapshotFails = await runProductionReconciliation()
        XCTAssertFalse(clearedWhenSnapshotFails)
        XCTAssertTrue(tracker.hasUnresolvedRecoveryErrors)

        // 4. Live probe reachable + snapshot read succeeds + authoritative verification passes -> UNLOCKS!
        snapshotOK.set(true)
        let clearedWhenVerified = await runProductionReconciliation()
        XCTAssertTrue(clearedWhenVerified, "Full live probe + snapshot + authoritative parity check must unlock")
        XCTAssertFalse(tracker.hasUnresolvedRecoveryErrors)
        let unlockedCutover = await tracker.drainAndCheckCutoverPrecondition(pendingOps: tracker.cancelAndSnapshotForCutover())
        XCTAssertTrue(unlockedCutover.isEmpty)
        var cleanQuitReplies: [Bool] = []
        let cleanQuit = await tracker.settleQuit(
            pendingOps: tracker.beginTermination(),
            timeoutNanoseconds: 1_000_000_000,
            replyToTerminate: { cleanQuitReplies.append($0) },
            onCleanBeforeReply: {},
            onTimedOutAfterRefusal: { XCTFail("Expected clean quit after verified reconciliation") },
            onFailedAfterRefusal: { _ in XCTFail("Expected clean quit after verified reconciliation") }
        )
        XCTAssertEqual(cleanQuit, .clean)
        XCTAssertEqual(cleanQuitReplies, [true])

        // 5. Legacy mode also blocks if snapshot refresh fails/aborts and unlocks once fresh readback succeeds.
        let legacyTracker = EngineMutationLifecycleTracker()
        let legacyErr = "Legacy ranking update failed."
        let legacyOp = try XCTUnwrap(legacyTracker.launch(cutoverActive: false) { legacyErr })
        let legacyReturned = await legacyOp.task.value
        legacyTracker.claimFinishedOperation(legacyOp, errorMessage: legacyReturned)
        XCTAssertTrue(legacyTracker.hasUnresolvedRecoveryErrors)
        let legacyFailedRefresh = await legacyTracker.reconcileRecoveryState(
            isGatewayMode: { false },
            isBlockedByLifecycle: { false },
            refreshGatewayAuthoritatively: { XCTFail("Legacy mode must not probe gateway"); return false },
            refreshSnapshotAuthoritatively: { false },
            verifyEngineRoutingState: { true }
        )
        XCTAssertFalse(legacyFailedRefresh)
        XCTAssertTrue(legacyTracker.hasUnresolvedRecoveryErrors)
        let legacyVerifiedRefresh = await legacyTracker.reconcileRecoveryState(
            isGatewayMode: { false },
            isBlockedByLifecycle: { false },
            refreshGatewayAuthoritatively: { XCTFail("Legacy mode must not probe gateway"); return false },
            refreshSnapshotAuthoritatively: { true },
            verifyEngineRoutingState: { true }
        )
        XCTAssertTrue(legacyVerifiedRefresh)
        XCTAssertFalse(legacyTracker.hasUnresolvedRecoveryErrors)

        // 6. Manual Refresh Usage stays strictly read-only and NEVER silently adopts unrecovered state:
        //    only deliberate confirmation when disk == live parity holds may invoke explicit adoption.
        let manualTracker = EngineMutationLifecycleTracker()
        let manualErr = "Account ranking failed and partial priority changes could not be rolled back for alpha."
        let manualOp = try XCTUnwrap(manualTracker.launch(cutoverActive: false) { manualErr })
        manualTracker.claimFinishedOperation(manualOp, errorMessage: await manualOp.task.value)
        XCTAssertTrue(manualTracker.hasUnresolvedRecoveryErrors)

        var confirmPrompts = 0
        var explicitAdoptCalls = 0
        var userConfirms = false
        var readOnlySucceeds = false
        var parityAllowsAdopt = false

        func triggerManualRefresh() async -> Bool {
            await manualTracker.reconcileManualRefresh(
                runReadOnlyReconciliation: {
                    await manualTracker.reconcileAuthoritatively { readOnlySucceeds }
                },
                canExplicitlyAdopt: { parityAllowsAdopt },
                confirmExplicitAdoption: {
                    confirmPrompts += 1
                    return userConfirms
                },
                runExplicitAdoption: {
                    explicitAdoptCalls += 1
                    return await manualTracker.reconcileAuthoritatively { true }
                }
            )
        }

        // (a) Parity broken / offline -> no prompt, stays locked.
        let r1 = await triggerManualRefresh()
        XCTAssertFalse(r1)
        XCTAssertEqual(confirmPrompts, 0)
        XCTAssertEqual(explicitAdoptCalls, 0)
        XCTAssertTrue(manualTracker.hasUnresolvedRecoveryErrors)

        // (b) Parity holds, user clicks "Keep Locked" -> prompted once, NO explicit adoption, stays locked!
        parityAllowsAdopt = true
        userConfirms = false
        let r2 = await triggerManualRefresh()
        XCTAssertFalse(r2)
        XCTAssertEqual(confirmPrompts, 1)
        XCTAssertEqual(explicitAdoptCalls, 0)
        XCTAssertTrue(manualTracker.hasUnresolvedRecoveryErrors)
        XCTAssertNil(manualTracker.launch(cutoverActive: false) { nil })

        // (c) Parity holds, user clicks "Adopt Current Order" -> deliberate confirmation unlocks!
        userConfirms = true
        let r3 = await triggerManualRefresh()
        XCTAssertTrue(r3)
        XCTAssertEqual(confirmPrompts, 2)
        XCTAssertEqual(explicitAdoptCalls, 1)
        XCTAssertFalse(manualTracker.hasUnresolvedRecoveryErrors)

        // (d) When read-only verification succeeds directly (e.g. external repair), NO prompt is shown.
        let repairedOp = try XCTUnwrap(manualTracker.launch(cutoverActive: false) { manualErr })
        manualTracker.claimFinishedOperation(repairedOp, errorMessage: await repairedOp.task.value)
        readOnlySucceeds = true
        let r4 = await triggerManualRefresh()
        XCTAssertTrue(r4)
        XCTAssertEqual(confirmPrompts, 2, "Read-only recovery must not prompt for explicit adoption")
        XCTAssertEqual(explicitAdoptCalls, 1)
        XCTAssertFalse(manualTracker.hasUnresolvedRecoveryErrors)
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

    func testOpenCodeProxySettingsPresentationUsesStructuredCapabilitiesAndFormatsSummaries() {
        let base = "http://127.0.0.1:18080/zen/v1"
        let discovered = [
            BridgedModel(
                modelID: "deepseek-v4.1-flash-free",
                displayName: "DeepSeek V4.1 Flash Free",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["low", "high", "max"],
                    defaultReasoningEffort: "high",
                    contextWindow: 200_000,
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "tinsel-alpha-free",
                displayName: "Tinsel Alpha Free",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["max"],
                    defaultReasoningEffort: "max",
                    contextWindow: 1_048_576,
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "big-pickle",
                displayName: "Big Pickle",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: [],
                    defaultReasoningEffort: nil,
                    contextWindow: 200_000,
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "jev-1.13-free",
                displayName: "Jev 1.13 Free",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "decision",
                    reasoningSupported: false,
                    supportedReasoningEfforts: [],
                    defaultReasoningEffort: nil,
                    contextWindow: 64_000,
                    isFreeCost: true
                )
            ),
            BridgedModel(
                modelID: "zero-cost-unnamed",
                displayName: "Zero Cost Unnamed",
                baseURL: base,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["none", "high"],
                    defaultReasoningEffort: "high",
                    contextWindow: 4_194_304,
                    isFreeCost: true
                )
            ),
        ]

        // Free chat models only excludes decision model jev-1.13-free and includes zero-cost chat model.
        let exposed = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: []
        )
        XCTAssertEqual(
            exposed.map(\.modelID),
            ["deepseek-v4.1-flash-free", "tinsel-alpha-free", "big-pickle", "zero-cost-unnamed"]
        )

        let rows = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: [],
            search: ""
        )
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.modelID, $0) })

        XCTAssertEqual(
            byID["deepseek-v4.1-flash-free"]?.capabilitySummary,
            "Reasoning: low, high, max (default high) · 200K ctx"
        )
        XCTAssertEqual(
            byID["tinsel-alpha-free"]?.capabilitySummary,
            "Reasoning: max · 1M ctx"
        )
        XCTAssertEqual(
            byID["big-pickle"]?.capabilitySummary,
            "Reasoning: built-in · 200K ctx"
        )
        XCTAssertEqual(byID["jev-1.13-free"]?.isNonChat, true)
        XCTAssertEqual(byID["jev-1.13-free"]?.isFreeChat, false)
        XCTAssertEqual(byID["jev-1.13-free"]?.isExposed, false)
        XCTAssertEqual(
            byID["jev-1.13-free"]?.capabilitySummary,
            "Decision · No reasoning · 64K ctx"
        )
        XCTAssertEqual(
            byID["zero-cost-unnamed"]?.capabilitySummary,
            "Reasoning: none, high (default high) · 4M ctx"
        )

        var draft = OpenCodeProxySettingsDraft()
        _ = draft.applyHydration(.default, token: draft.reloadToken)
        let hidden = draft.hideNonChat(in: discovered)
        XCTAssertEqual(hidden?.snapshot.excludedModels, ["jev-1.13-free"])
    }
}
