import AppKit
import SwapKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class CutoverPresentationTests: XCTestCase {
    private func plan(
        _ operation: String = "plan",
        status: String,
        steps: [String] = [],
        completed: [String] = [],
        ready: Int = 0,
        alreadyPresent: Int = 0,
        skipped: Int = 0,
        conflict: Int = 0,
        failureStep: String? = nil,
        code: String? = nil
    ) throws -> CutoverPlan {
        var object: [String: Any] = [
            "schemaVersion": 1,
            "operation": operation,
            "status": status,
            "steps": steps,
            "completedSteps": completed,
            "accounts": ["ready": ready, "alreadyPresent": alreadyPresent, "skipped": skipped, "conflict": conflict],
        ]
        if let failureStep { object["failureStep"] = failureStep }
        if let code { object["failureCode"] = code }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(CutoverPlan.self, from: data)
    }

    private let allSteps = ["preflight", "gatewayAccounts", "retireExternalGateway", "engine", "localProxy", "finalize"]
    private let phase2Steps = ["localProxy", "finalize"]

    // MARK: Failure copy

    func testEveryKnownFailureCodeHasDistinctPlainLanguageCopy() {
        XCTAssertEqual(CutoverPresentation.knownFailureCodes.count, 26)
        XCTAssertEqual(Set(CutoverPresentation.knownFailureCodes).count, 26)
        var headlines: Set<String> = []
        for code in CutoverPresentation.knownFailureCodes {
            let copy = CutoverPresentation.failureCopy(for: code)
            XCTAssertNotEqual(copy, CutoverPresentation.fallbackFailureCopy, code)
            XCTAssertFalse(copy.headline.isEmpty, code)
            XCTAssertFalse(copy.recovery.isEmpty, code)
            XCTAssertFalse(copy.headline.contains(code), "\(code) leaks its raw code into the headline")
            XCTAssertFalse(copy.recovery.contains(code), "\(code) leaks its raw code into the recovery")
            XCTAssertTrue(copy.headline.hasSuffix("."), code)
            XCTAssertTrue(copy.recovery.hasSuffix("."), code)
            headlines.insert(copy.headline)
        }
        XCTAssertEqual(headlines.count, 26)
    }

    func testExhaustiveCutoverErrorAllCasesCoverage() {
        XCTAssertEqual(CutoverPresentation.knownFailureCodes, CutoverError.allCases.map(\.rawValue))
        var headlines: Set<String> = []
        for error in CutoverError.allCases {
            let typed = CutoverPresentation.failureCopy(for: error)
            let byCode = CutoverPresentation.failureCopy(for: error.rawValue)
            XCTAssertEqual(typed, byCode, error.rawValue)
            XCTAssertNotEqual(typed, CutoverPresentation.fallbackFailureCopy, error.rawValue)
            XCTAssertFalse(typed.headline.contains(error.rawValue), error.rawValue)
            XCTAssertFalse(typed.recovery.contains(error.rawValue), error.rawValue)
            headlines.insert(typed.headline)
        }
        XCTAssertEqual(headlines.count, CutoverError.allCases.count)
        let routing = CutoverPresentation.failureCopy(for: .routingUnavailable)
        XCTAssertEqual(routing.headline, "Automatic Codex routing isn't enabled or couldn't be switched.")
        XCTAssertEqual(routing.recovery, "Enable or repair Codex routing in Settings › General, then retry.")
    }

    func testChangedPlanOutcomeRefreshesWithoutMakingClaimsAboutPriorEffects() throws {
        let result = try plan("apply", status: "planned", code: "configChanged")
        let outcome = CutoverPresentation.outcome(for: result)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.title, "The switch plan changed")
        XCTAssertTrue(outcome.message.contains("Refresh the plan"))
        XCTAssertTrue(outcome.message.contains("If a switch is already in progress"))
        XCTAssertFalse(outcome.message.contains("Nothing was changed"))

        let interrupted = try plan("apply", status: "applying", steps: allSteps, code: "configChanged")
        let recovery = CutoverPresentation.outcome(for: interrupted)
        XCTAssertFalse(recovery.succeeded)
        XCTAssertTrue(recovery.message.contains("Restore the previous configuration or roll back"))
    }

    func testChangedPlanUsesTheSameGuidanceInGatewaySettings() throws {
        let cases: [([String], CodexRoutingEngine)] = [(allSteps, .legacy), (phase2Steps, .gateway)]
        for (steps, engine) in cases {
            let result = try plan("apply", status: "planned", steps: steps, code: "configChanged")
            let state = CutoverPresentation.sectionState(plan: result, runningOperation: nil, engine: engine)
            guard case .unavailable(let copy) = state else {
                XCTFail("Changed plan should show refresh guidance")
                continue
            }
            let outcome = CutoverPresentation.outcome(for: result)
            XCTAssertEqual(copy.headline, outcome.title)
            XCTAssertEqual(copy.recovery, outcome.message)
        }
    }

    func testOriginalAndStructuredCodesAreAllCovered() {
        let original = ["invalidConfig", "unsafeJournal", "busy", "unavailable", "invalidState", "configChanged",
                        "accountConflict", "sourceChanged", "serviceUnavailable", "portUnavailable", "gatewayUnhealthy",
                        "credentialHealth", "catalogUnhealthy", "routingUnavailable", "localProxyUnhealthy",
                        "journalWrite", "timeout"]
        let structured = ["importSourceUnavailable", "importDestinationUnavailable", "importWriteFailed",
                          "gatewaySettingsUnavailable", "localProxyUnsafeState", "localProxyUnavailable",
                          "appNotRunning", "noAccountsReady", "accountsAlreadyPresent"]
        XCTAssertEqual(CutoverPresentation.knownFailureCodes, original + structured)
    }

    func testUnknownCodesFallBackToSafeGenericCopy() {
        for code in ["", "somethingNew", "INVALIDCONFIG", "invalid_config"] {
            XCTAssertEqual(CutoverPresentation.failureCopy(for: code), CutoverPresentation.fallbackFailureCopy)
        }
    }

    // MARK: Section state

    func testPlannedReadyPlanOffersTheSwitch() throws {
        let state = CutoverPresentation.sectionState(
            plan: try plan(status: "planned", steps: allSteps, ready: 3, skipped: 1),
            runningOperation: nil, engine: .legacy
        )
        guard case let .ready(counts, blocked, lastAttempt) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(counts.ready, 3)
        XCTAssertEqual(counts.skipped, 1)
        XCTAssertNil(blocked)
        XCTAssertNil(lastAttempt)
    }

    func testBlockedPlansExplainWhyInPlainEnglish() throws {
        let conflict = CutoverPresentation.blockedReason(for: try plan(status: "planned", ready: 2, conflict: 1))
        XCTAssertEqual(conflict, "1 account conflicts with credentials already in the embedded gateway. Resolve them in Providers, then refresh.")
        let present = CutoverPresentation.blockedReason(for: try plan(status: "planned", ready: 2, alreadyPresent: 2))
        XCTAssertEqual(present, "The embedded gateway already holds 2 accounts. Resolve them in Providers, then refresh.")
        let empty = CutoverPresentation.blockedReason(for: try plan(status: "planned"))
        XCTAssertEqual(empty, "No accounts are ready to move. Add or sign in to an account, then refresh.")
        XCTAssertNil(CutoverPresentation.blockedReason(for: try plan(status: "planned", ready: 1)))

        let state = CutoverPresentation.sectionState(plan: try plan(status: "planned", ready: 2, conflict: 1),
                                                     runningOperation: nil, engine: .legacy)
        guard case let .ready(_, blocked, _) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(blocked, conflict)
    }

    func testRolledBackPlanShowsTheLastAttemptAndAllowsRetry() throws {
        let state = CutoverPresentation.sectionState(
            plan: try plan("apply", status: "rolledBack", steps: allSteps, completed: ["preflight"], ready: 1,
                           failureStep: "engine", code: "gatewayUnhealthy"),
            runningOperation: nil, engine: .legacy
        )
        guard case let .ready(_, blocked, lastAttempt) = state else { return XCTFail("\(state)") }
        XCTAssertNil(blocked)
        XCTAssertEqual(lastAttempt, CutoverPresentation.failureCopy(for: "gatewayUnhealthy"))
    }

    func testPlanFailuresAreUnavailableWithRecovery() throws {
        let state = CutoverPresentation.sectionState(plan: try plan(status: "planned", code: "portUnavailable"),
                                                     runningOperation: nil, engine: .legacy)
        XCTAssertEqual(state, .unavailable(CutoverPresentation.failureCopy(for: "portUnavailable")))

        let external = CutoverPresentation.sectionState(plan: try plan(status: "planned", code: "invalidState"),
                                                        runningOperation: nil, engine: .gateway)
        guard case let .unavailable(copy) = external else { return XCTFail("\(external)") }
        XCTAssertTrue(copy.headline.contains("wasn't turned on by the switch assistant"))
    }

    func testRunningStatesRequireActiveRunningOperationAndShowStepProgress() throws {
        let applying = try plan("apply", status: "applying", steps: allSteps, completed: ["preflight", "gatewayAccounts"])
        XCTAssertEqual(CutoverPresentation.sectionState(plan: applying, runningOperation: .apply, engine: .legacy),
                       .running(title: "Switching to the embedded engine…",
                                progress: "Step 3 of 6: \(CutoverStep.retireExternalGateway.title)"))

        let rolling = try plan("rollback", status: "rollingBack", steps: allSteps)
        XCTAssertEqual(CutoverPresentation.sectionState(plan: rolling, runningOperation: .rollback, engine: .gateway),
                       .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…"))

        XCTAssertEqual(CutoverPresentation.sectionState(plan: nil, runningOperation: .apply, engine: .legacy),
                       .running(title: "Switching to the embedded engine…", progress: "Preparing…"))
        XCTAssertEqual(CutoverPresentation.sectionState(plan: nil, runningOperation: .rollback, engine: .gateway),
                       .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…"))
        let done = try plan("apply", status: "applying", steps: allSteps, completed: allSteps)
        XCTAssertEqual(CutoverPresentation.progressText(done), "Finishing up…")
    }

    func testInterruptedApplyAndRollbackNeverRenderInfiniteSpinnerWhenIdle() throws {
        let applying = try plan("apply", status: "applying", steps: allSteps, completed: ["preflight", "gatewayAccounts"])
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: applying, runningOperation: nil, engine: .legacy),
            .interruptedApply(
                copy: CutoverPresentation.interruptedApplyCopy(localProxyAdoption: false),
                progress: "Step 3 of 6: \(CutoverStep.retireExternalGateway.title)",
                details: nil
            )
        )

        let codedApplying = try plan("apply", status: "applying", steps: allSteps, completed: ["preflight"], code: "gatewayUnhealthy")
        guard case let .interruptedApply(applyCopy, progress, applyDetails) = CutoverPresentation.sectionState(
            plan: codedApplying, runningOperation: nil, engine: .legacy
        ) else { return XCTFail("expected interruptedApply") }
        XCTAssertEqual(applyCopy.title, "Engine switch was interrupted")
        XCTAssertEqual(applyCopy.resumeTitle, "Resume Switch…")
        XCTAssertEqual(applyCopy.rollbackTitle, "Roll Back…")
        XCTAssertEqual(progress, "Step 2 of 6: \(CutoverStep.gatewayAccounts.title)")
        let expectedGatewayCopy = CutoverPresentation.failureCopy(for: .gatewayUnhealthy)
        XCTAssertEqual(applyDetails, "\(expectedGatewayCopy.headline) \(expectedGatewayCopy.recovery)")

        let rolling = try plan("rollback", status: "rollingBack", steps: allSteps)
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: rolling, runningOperation: nil, engine: .gateway),
            .interruptedRollback(
                copy: CutoverPresentation.interruptedRollbackCopy(localProxyAdoption: false),
                details: nil
            )
        )

        let codedRolling = try plan("rollback", status: "rollingBack", steps: allSteps, code: "serviceUnavailable")
        guard case let .interruptedRollback(rollbackCopy, rollbackDetails) = CutoverPresentation.sectionState(
            plan: codedRolling, runningOperation: nil, engine: .gateway
        ) else { return XCTFail("expected interruptedRollback") }
        XCTAssertEqual(rollbackCopy.title, "Rollback was interrupted")
        XCTAssertEqual(rollbackCopy.retryTitle, "Retry Rollback")
        let expectedServiceCopy = CutoverPresentation.failureCopy(for: .serviceUnavailable)
        XCTAssertEqual(rollbackDetails, "\(expectedServiceCopy.headline) \(expectedServiceCopy.recovery)")

        for status in ["planned", "applying", "applied", "rollingBack", "rolledBack", "rollbackFailed"] {
            let state = CutoverPresentation.sectionState(
                plan: try plan(status: status, steps: allSteps), runningOperation: nil, engine: .legacy
            )
            if case .running = state {
                XCTFail("idle status \(status) must never render .running")
            }
        }
    }

    func testActiveOperationWinsOverAStaleDisplayedPlan() throws {
        let stale = try plan(status: "applied", steps: allSteps, completed: allSteps, ready: 2)
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: stale, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…")
        )
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: stale, runningOperation: .apply, engine: .legacy),
            .running(title: "Switching to the embedded engine…", progress: "Preparing…")
        )
    }

    func testPhase2LocalProxyAdoptionSectionConfirmationRunningAndOutcomeCopy() throws {
        let fullPlan = try plan(status: "planned", steps: allSteps, ready: 2)
        let phase2 = try plan(status: "planned", steps: phase2Steps, ready: 2)
        XCTAssertFalse(CutoverPresentation.isLocalProxyAdoption(fullPlan))
        XCTAssertTrue(CutoverPresentation.isLocalProxyAdoption(phase2))
        XCTAssertNil(CutoverPresentation.blockedReason(for: try plan(status: "planned", steps: phase2Steps, ready: 0, alreadyPresent: 2)))

        guard case let .appliedWithLocalProxyAdoption(summary, lastAttempt, details) = CutoverPresentation.sectionState(
            plan: phase2, runningOperation: nil, engine: .gateway
        ) else { return XCTFail("expected appliedWithLocalProxyAdoption") }
        XCTAssertEqual(summary, "Codex routes through the embedded CLIProxyAPI gateway. 2 accounts moved over.")
        XCTAssertNil(lastAttempt)
        XCTAssertNotNil(details)

        let phase2Undone = try plan("apply", status: "rolledBack", steps: phase2Steps, ready: 2,
                                    failureStep: "localProxy", code: "localProxyUnhealthy")
        guard case let .appliedWithLocalProxyAdoption(_, undoneAttempt, _) = CutoverPresentation.sectionState(
            plan: phase2Undone, runningOperation: nil, engine: .gateway
        ) else { return XCTFail("expected appliedWithLocalProxyAdoption after Phase-2 undo") }
        XCTAssertEqual(undoneAttempt, CutoverPresentation.failureCopy(for: .localProxyUnhealthy))

        let phase2Unavailable = try plan(status: "planned", steps: phase2Steps, code: "localProxyUnavailable")
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2Unavailable, runningOperation: nil, engine: .gateway),
            .unavailable(CutoverPresentation.failureCopy(for: .localProxyUnavailable))
        )

        XCTAssertEqual(CutoverPresentation.applyConfirmationTitle(for: phase2), "Adopt the bundled local proxy?")
        XCTAssertEqual(CutoverPresentation.applyConfirmationButtonTitle(for: phase2), "Adopt Local Proxy")
        let phase2Message = CutoverPresentation.applyConfirmationMessage(phase2)
        XCTAssertTrue(phase2Message.contains("bundled local proxy"))
        XCTAssertTrue(phase2Message.contains("stays on the embedded engine"))
        XCTAssertFalse(phase2Message.contains(CutoverPlan.rotationNotice))

        let phase2Resuming = try plan("apply", status: "applying", steps: phase2Steps, completed: ["localProxy"])
        XCTAssertEqual(CutoverPresentation.applyConfirmationTitle(for: phase2Resuming), "Resume adopting the bundled local proxy?")
        XCTAssertEqual(CutoverPresentation.applyConfirmationButtonTitle(for: phase2Resuming), "Resume Adoption")
        XCTAssertEqual(CutoverPresentation.rollbackConfirmationTitle(for: phase2Resuming), "Roll back local proxy adoption?")
        XCTAssertTrue(CutoverPresentation.rollbackConfirmationMessage(for: phase2Resuming).contains("embedded gateway will stay active"))
        XCTAssertEqual(CutoverPresentation.rollbackConfirmationTitle(for: phase2), CutoverPresentation.rollbackConfirmationTitle)
        XCTAssertEqual(CutoverPresentation.rollbackConfirmationMessage(for: phase2), CutoverPresentation.rollbackConfirmationMessage)

        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2, runningOperation: .apply, engine: .gateway),
            .running(title: "Adopting the bundled local proxy…", progress: "Step 1 of 2: \(CutoverStep.localProxy.title)")
        )
        // Rolling back from settled .appliedWithLocalProxyAdoption (.planned or .rolledBack) always rolls back to legacy routing.
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…")
        )
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2Undone, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…")
        )
        XCTAssertEqual(
            CutoverPresentation.progressText(phase2, runningOperation: .rollback),
            "Restoring legacy routing and services…"
        )
        let phase2CompletedPlan = try plan("apply", status: "applied", steps: phase2Steps, completed: phase2Steps, ready: 2)
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2CompletedPlan, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back to legacy routing…", progress: "Restoring legacy routing and services…")
        )

        // Mid-flight Phase-2 (.applying, .rollingBack, .rollbackFailed) shows local-proxy adoption running & rollback copy.
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2Resuming, runningOperation: .apply, engine: .gateway),
            .running(title: "Adopting the bundled local proxy…", progress: "Step 2 of 2: \(CutoverStep.finalize.title)")
        )
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2Resuming, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back local proxy adoption…", progress: "Restoring previous local proxy services…")
        )
        let phase2RollingBack = try plan("rollback", status: "rollingBack", steps: phase2Steps, completed: ["localProxy"])
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2RollingBack, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back local proxy adoption…", progress: "Restoring previous local proxy services…")
        )
        XCTAssertEqual(
            CutoverPresentation.progressText(phase2RollingBack, runningOperation: .apply),
            "Restoring previous local proxy services…"
        )
        let phase2RollbackFailedPlan = try plan("rollback", status: "rollbackFailed", steps: phase2Steps, code: "serviceUnavailable")
        XCTAssertEqual(
            CutoverPresentation.sectionState(plan: phase2RollbackFailedPlan, runningOperation: .rollback, engine: .gateway),
            .running(title: "Rolling back local proxy adoption…", progress: "Restoring previous local proxy services…")
        )

        // Interrupted Phase-2 apply/rollback cards branch cleanly without legacy-routing or token-rotation copy.
        guard case let .interruptedApply(p2ApplyCopy, p2Progress, p2ApplyDetails) = CutoverPresentation.sectionState(
            plan: phase2Resuming, runningOperation: nil, engine: .gateway
        ) else { return XCTFail("expected Phase-2 interruptedApply") }
        XCTAssertEqual(p2ApplyCopy.title, "Local proxy adoption was interrupted")
        XCTAssertEqual(p2ApplyCopy.resumeTitle, "Resume Adoption…")
        XCTAssertEqual(p2ApplyCopy.rollbackTitle, "Cancel Adoption…")
        XCTAssertTrue(p2ApplyCopy.message.contains("embedded gateway active"))
        XCTAssertFalse(p2ApplyCopy.message.contains("legacy routing"))
        XCTAssertFalse(p2ApplyCopy.message.contains(CutoverPlan.rotationNotice))
        XCTAssertEqual(p2Progress, "Step 2 of 2: \(CutoverStep.finalize.title)")
        XCTAssertNil(p2ApplyDetails)

        guard case let .interruptedRollback(p2RollbackCopy, p2RollbackDetails) = CutoverPresentation.sectionState(
            plan: phase2RollingBack, runningOperation: nil, engine: .gateway
        ) else { return XCTFail("expected Phase-2 interruptedRollback") }
        XCTAssertEqual(p2RollbackCopy.title, "Local proxy rollback was interrupted")
        XCTAssertEqual(p2RollbackCopy.retryTitle, "Retry Rollback")
        XCTAssertTrue(p2RollbackCopy.message.contains("previous local proxy services"))
        XCTAssertFalse(p2RollbackCopy.message.contains("legacy routing"))
        XCTAssertFalse(p2RollbackCopy.message.contains(CutoverPlan.rotationNotice))
        XCTAssertNil(p2RollbackDetails)

        let uncodedPhase2RollbackFailed = CutoverPresentation.sectionState(
            plan: try plan("rollback", status: "rollbackFailed", steps: phase2Steps),
            runningOperation: nil, engine: .gateway
        )
        guard case let .rollbackFailed(p2UncodedCopy) = uncodedPhase2RollbackFailed else {
            return XCTFail("expected Phase-2 rollbackFailed")
        }
        XCTAssertTrue(p2UncodedCopy.headline.contains("previous local proxy services"))
        XCTAssertFalse(p2UncodedCopy.headline.contains("legacy routing"))

        let phase2Applied = CutoverPresentation.outcome(for: phase2CompletedPlan)
        XCTAssertTrue(phase2Applied.succeeded)
        XCTAssertEqual(phase2Applied.title, "Bundled local proxy enabled")
        XCTAssertTrue(phase2Applied.message.contains("bundled local proxy"))
        XCTAssertTrue(phase2Applied.details.contains("steps: 2/2"))

        let phase2RolledBack = CutoverPresentation.outcome(
            for: try plan("rollback", status: "rolledBack", steps: phase2Steps)
        )
        XCTAssertTrue(phase2RolledBack.succeeded)
        XCTAssertEqual(phase2RolledBack.title, "Local proxy adoption rolled back")
        XCTAssertFalse(phase2RolledBack.title.contains("Legacy routing restored"))
        XCTAssertFalse(phase2RolledBack.message.contains("Legacy routing restored"))
        XCTAssertTrue(phase2RolledBack.message.contains("stays active"))

        let phase2UndoneOutcome = CutoverPresentation.outcome(for: phase2Undone)
        XCTAssertFalse(phase2UndoneOutcome.succeeded)
        XCTAssertEqual(phase2UndoneOutcome.title, "Local proxy adoption was undone")
        XCTAssertFalse(phase2UndoneOutcome.message.contains("Legacy routing restored"))
        XCTAssertFalse(phase2UndoneOutcome.message.contains("localProxyUnhealthy"))
        XCTAssertTrue(phase2UndoneOutcome.message.contains("embedded gateway stays active"))

        let phase2RollbackFailed = CutoverPresentation.outcome(
            for: try plan("rollback", status: "rollbackFailed", steps: phase2Steps, code: "serviceUnavailable")
        )
        XCTAssertFalse(phase2RollbackFailed.succeeded)
        XCTAssertEqual(phase2RollbackFailed.title, "Local proxy rollback needs attention")
    }

    func testAppliedAndRollbackFailedStates() throws {
        let applied = CutoverPresentation.sectionState(
            plan: try plan("apply", status: "applied", steps: allSteps, completed: allSteps, ready: 2),
            runningOperation: nil, engine: .gateway
        )
        XCTAssertEqual(applied, .applied(summary: "Codex routes through the embedded CLIProxyAPI gateway. 2 accounts moved over."))

        let failed = CutoverPresentation.sectionState(
            plan: try plan("rollback", status: "rollbackFailed", code: "serviceUnavailable"),
            runningOperation: nil, engine: .gateway
        )
        XCTAssertEqual(failed, .rollbackFailed(CutoverPresentation.failureCopy(for: "serviceUnavailable")))

        let uncoded = CutoverPresentation.sectionState(plan: try plan(status: "rollbackFailed"),
                                                       runningOperation: nil, engine: .gateway)
        guard case let .rollbackFailed(copy) = uncoded else { return XCTFail("\(uncoded)") }
        XCTAssertTrue(copy.recovery.contains("Retry"))
        XCTAssertEqual(CutoverPresentation.sectionState(plan: nil, runningOperation: nil, engine: .legacy), .loading)
    }

    // MARK: Outcomes

    func testOutcomesUseOutcomeTextAndKeepRawDetailsSecondary() throws {
        let applied = CutoverPresentation.outcome(for: try plan("apply", status: "applied", steps: allSteps, completed: allSteps))
        XCTAssertTrue(applied.succeeded)
        XCTAssertEqual(applied.title, "Embedded engine enabled")
        XCTAssertFalse(applied.message.contains("State:"))

        let restored = CutoverPresentation.outcome(for: try plan("rollback", status: "rolledBack"))
        XCTAssertTrue(restored.succeeded)
        XCTAssertEqual(restored.title, "Legacy routing restored")

        let undone = CutoverPresentation.outcome(
            for: try plan("apply", status: "rolledBack", steps: allSteps, failureStep: "engine", code: "catalogUnhealthy")
        )
        XCTAssertFalse(undone.succeeded)
        XCTAssertEqual(undone.title, "Engine switch was undone")
        XCTAssertTrue(undone.message.contains(CutoverPresentation.failureCopy(for: "catalogUnhealthy").headline))
        XCTAssertFalse(undone.message.contains("catalogUnhealthy"))
        XCTAssertTrue(undone.details.contains("code: catalogUnhealthy"))
        XCTAssertTrue(undone.details.contains("failed step: engine"))

        let rollbackFailed = CutoverPresentation.outcome(for: try plan("rollback", status: "rollbackFailed", code: "timeout"))
        XCTAssertEqual(rollbackFailed.title, "Rollback needs attention")
        XCTAssertTrue(rollbackFailed.message.contains("Retry Rollback"))

        let notStarted = CutoverPresentation.outcome(for: try plan("apply", status: "planned", code: "noAccountsReady"))
        XCTAssertEqual(notStarted.title, "Engine switch didn't start")
        XCTAssertTrue(notStarted.message.contains("Nothing was changed."))

        let busy = CutoverPresentation.outcome(for: CutoverPlan.busy(.apply))
        XCTAssertEqual(busy.title, "Another engine switch is running")

        let interruptedRollback = CutoverPresentation.outcome(for: try plan("plan", status: "rollingBack"))
        XCTAssertEqual(interruptedRollback.title, "Rollback was interrupted")
        let interruptedApply = CutoverPresentation.outcome(for: try plan("plan", status: "applying", steps: allSteps))
        XCTAssertEqual(interruptedApply.title, "Engine switch was interrupted")
    }

    func testEveryCodeProducesAnOutcomeWithoutRawCodeInTheMessage() throws {
        for code in CutoverPresentation.knownFailureCodes + ["unknownFutureCode"] {
            for status in ["planned", "rolledBack", "rollbackFailed", "applying", "applied"] {
                let outcome = CutoverPresentation.outcome(for: try plan("apply", status: status, code: code))
                XCTAssertFalse(outcome.succeeded, "\(code) \(status)")
                XCTAssertFalse(outcome.message.contains(code), "\(code) \(status)")
                XCTAssertTrue(outcome.details.contains("code: \(code)"), "\(code) \(status)")
            }
        }
    }

    // MARK: Confirmation, names, lock copy

    func testConfirmationLeadsWithConsequenceAndTokenRotation() throws {
        let message = CutoverPresentation.applyConfirmationMessage(try plan(status: "planned", steps: allSteps, ready: 2))
        XCTAssertTrue(message.hasPrefix("2 accounts will move into the bundled CLIProxyAPI gateway"))
        XCTAssertTrue(message.contains(CutoverPlan.rotationNotice))
        XCTAssertFalse(message.contains("•"), "Steps belong in the secondary accessory view")
        XCTAssertEqual(CutoverPresentation.stepsList(try plan(status: "planned", steps: ["preflight", "finalize"])),
                       "• \(CutoverStep.preflight.title)\n• \(CutoverStep.finalize.title)")
        XCTAssertEqual(
            CutoverPresentation.stepsList(try plan("apply", status: "applying",
                                                   steps: ["preflight", "gatewayAccounts", "finalize"],
                                                   completed: ["preflight", "gatewayAccounts"])),
            "✓ \(CutoverStep.preflight.title)\n✓ \(CutoverStep.gatewayAccounts.title)\n• \(CutoverStep.finalize.title)"
        )
        XCTAssertTrue(CutoverPresentation.rollbackConfirmationMessage.contains(CutoverPlan.rotationNotice))
    }

    func testStartupLocalProxyRestoreErrorCopyAndViewModelLifecycle() throws {
        XCTAssertNil(CutoverPresentation.localProxyRestoreFailureCopy(for: CutoverError.unsafeJournal))
        XCTAssertNil(CutoverPresentation.localProxyRestoreFailureCopy(
            for: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt"))
        ))
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: CutoverError.portUnavailable),
            CutoverPresentation.failureCopy(for: .portUnavailable)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.unsafeDataDirectory),
            CutoverPresentation.failureCopy(for: .localProxyUnsafeState)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.launcherUnavailable),
            CutoverPresentation.failureCopy(for: .localProxyUnavailable)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.portUnavailable),
            CutoverPresentation.failureCopy(for: .portUnavailable)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.invalidPort),
            CutoverPresentation.failureCopy(for: .invalidConfig)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.cutoverRequired),
            CutoverPresentation.failureCopy(for: .invalidState)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: OpenCodeProxyError.alreadyStarted),
            CutoverPresentation.failureCopy(for: .busy)
        )
        XCTAssertEqual(
            CutoverPresentation.localProxyRestoreFailureCopy(for: NSError(domain: "test", code: 1)),
            CutoverPresentation.failureCopy(for: .localProxyUnhealthy)
        )

        XCTAssertTrue(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: try plan("apply", status: "applied", steps: allSteps, completed: allSteps)
        ))
        XCTAssertTrue(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: try plan("rollback", status: "rolledBack", steps: allSteps)
        ))
        XCTAssertFalse(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: try plan("apply", status: "planned", code: "invalidConfig")
        ))
        XCTAssertFalse(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: CutoverPlan.busy(.rollback)
        ))
        XCTAssertFalse(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: try plan("rollback", status: "rollbackFailed", code: "serviceUnavailable")
        ))
        XCTAssertFalse(CutoverPresentation.shouldClearLocalProxyRestoreError(
            after: try plan("apply", status: "rolledBack", steps: allSteps, code: "gatewayUnhealthy")
        ))

        let model = GatewayViewModel()
        XCTAssertNil(model.localProxyRestoreError)
        XCTAssertFalse(model.retryingLocalProxyRestore)
        let copy = CutoverPresentation.failureCopy(for: .localProxyUnhealthy)
        model.setLocalProxyRestoreError(copy)
        model.setRetryingLocalProxyRestore(true)
        XCTAssertEqual(model.localProxyRestoreError, copy)
        XCTAssertTrue(model.retryingLocalProxyRestore)
        model.setRetryingLocalProxyRestore(false)
        model.setLocalProxyRestoreError(nil)
        XCTAssertNil(model.localProxyRestoreError)
        XCTAssertFalse(model.retryingLocalProxyRestore)
        model.setLocalProxyRestoreError(copy)
        model.reloadAfterCutover(allowsGatewayStartup: true)
        XCTAssertEqual(model.localProxyRestoreError, copy, "Failed preflight or cancelled cutover must preserve restore error")
        model.reloadAfterCutover(allowsGatewayStartup: true, clearLocalProxyRestoreError: true)
        XCTAssertNil(model.localProxyRestoreError)
    }

    func testEngineNamesAndMenuTitles() {
        XCTAssertEqual(CutoverPresentation.engineDisplayName(.gateway), "Embedded (bundled CLIProxyAPI)")
        XCTAssertEqual(CutoverPresentation.engineDisplayName(.legacy), "Legacy (CodexSwap proxy)")
        XCTAssertEqual(CutoverPresentation.engineMenuTitle(engine: .legacy, cutoverActive: false), "Engine: Legacy · Switch to Embedded…")
        XCTAssertEqual(CutoverPresentation.engineMenuTitle(engine: .gateway, cutoverActive: false), "Engine: Embedded · Manage…")
        XCTAssertEqual(CutoverPresentation.engineMenuTitle(engine: .legacy, cutoverActive: true), "Switching engine…")
        XCTAssertEqual(CutoverPresentation.engineMenuTitle(engine: .gateway, cutoverActive: true), "Switching engine…")
    }

    func testLockReasonsExplainDisabledGatewayControls() {
        XCTAssertNil(CutoverPresentation.lockReason(engine: .legacy, settingsLocked: false, operationRunning: false, planStatus: .planned))
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .gateway, settingsLocked: false, operationRunning: false, planStatus: .applied),
                       "Managed by the embedded engine — roll back to change.")
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .legacy, settingsLocked: true, operationRunning: true, planStatus: nil),
                       "Locked while the engine switch runs.")
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .legacy, settingsLocked: true, operationRunning: false, planStatus: .applying),
                       CutoverPresentation.interruptedApplyLockReason)
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .gateway, settingsLocked: true, operationRunning: false, planStatus: .rollingBack),
                       CutoverPresentation.interruptedRollbackLockReason)
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .gateway, settingsLocked: true, operationRunning: false, planStatus: .rollbackFailed),
                       CutoverPresentation.rollbackLockReason)
        XCTAssertEqual(CutoverPresentation.lockReason(engine: .legacy, settingsLocked: true, operationRunning: false, planStatus: nil),
                       CutoverPresentation.unresolvedLockReason)
    }

    // MARK: Menu status

    private func input(_ configure: (inout MenuStatusInput) -> Void = { _ in }) -> MenuStatusInput {
        var value = MenuStatusInput(proxyPort: 58_432, routingState: .enabled, servedCount: 5,
                                    lastActivityAt: nil, engine: .legacy, gatewayStatus: .notConfigured,
                                    accountCount: 2, eligibleAccountCount: 2,
                                    now: Date(timeIntervalSince1970: 100_000))
        configure(&value)
        return value
    }

    func testHealthTierDerivationCoversEveryTier() {
        let now = Date(timeIntervalSince1970: 100_000)
        let cases: [(MenuStatusInput, MenuHealthTier)] = [
            (input(), .ok),
            (input { $0.tasksRunning = true }, .working),
            (input { $0.lastActivityAt = now.addingTimeInterval(-10) }, .working),
            (input { $0.cutoverActive = true; $0.proxyPort = nil }, .working),
            (input { $0.proxyPort = nil }, .offline),
            (input { $0.routingState = .needsRepair("fixture") }, .error),
            (input { $0.cutoverStatus = .rollbackFailed }, .error),
            (input { $0.cutoverStatus = .applying }, .error),
            (input { $0.cutoverStatus = .rollingBack }, .error),
            (input { $0.engine = .gateway; $0.gatewayPhase = .crashed }, .error),
            (input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .unreachable }, .degraded),
            (input { $0.engine = .gateway; $0.gatewayPhase = .starting }, .degraded),
            (input { $0.gatewayEnabled = true; $0.gatewayPhase = .crashed }, .degraded),
            (input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .reachable; $0.localProxyRestoreFailed = true }, .degraded),
            (input { $0.eligibleAccountCount = 0 }, .degraded),
            (input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .reachable }, .ok),
        ]
        for (index, (value, expected)) in cases.enumerated() {
            XCTAssertEqual(MenuStatusPresentation(value).tier, expected, "case \(index)")
        }
    }

    func testEachTierHasADistinctGlyphNotJustColor() {
        let ok = MenuStatusPresentation(input())
        let degraded = MenuStatusPresentation(input { $0.eligibleAccountCount = 0 })
        let error = MenuStatusPresentation(input { $0.routingState = .needsRepair("fixture") })
        let offline = MenuStatusPresentation(input { $0.proxyPort = nil })
        let working = MenuStatusPresentation(input { $0.tasksRunning = true })
        let switching = MenuStatusPresentation(input { $0.cutoverActive = true })
        let routing = MenuStatusPresentation(input { $0.lastActivityAt = Date(timeIntervalSince1970: 99_990) })
        XCTAssertEqual(routing.tier, .working)
        XCTAssertEqual(Set([ok, degraded, error, offline, working, switching, routing].map(\.symbolName)).count, 7)
        XCTAssertEqual(degraded.tint, .orange)
        XCTAssertEqual(degraded.tint.color, .systemOrange)
        XCTAssertEqual(error.tint, .red)
        XCTAssertEqual(error.tint.color, .systemRed)
        XCTAssertEqual(working.tint, .green)
        XCTAssertEqual(switching.symbolName, "hourglass.circle.fill")
        XCTAssertTrue(ok.usesTemplateImage)
        XCTAssertTrue(offline.usesTemplateImage)
        XCTAssertFalse(error.usesTemplateImage)
    }

    func testAccessibilityDescriptionNamesEngineAndState() {
        XCTAssertEqual(MenuStatusPresentation(input()).accessibilityDescription, "CodexSwap, Legacy engine, Ready")
        XCTAssertEqual(
            MenuStatusPresentation(input { $0.engine = .gateway; $0.gatewayPhase = .crashed }).accessibilityDescription,
            "CodexSwap, Embedded engine, Needs attention — gateway crashed"
        )
        XCTAssertEqual(
            MenuStatusPresentation(input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .unreachable })
                .accessibilityDescription,
            "CodexSwap, Embedded engine, Degraded — gateway unreachable"
        )
    }

    func testSummaryTitleIsEngineAware() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(MenuStatusPresentation(input()).summaryTitle, "● Legacy · Ready — idle · 5 served")
        XCTAssertEqual(MenuStatusPresentation(input { $0.servedCount = 0 }).summaryTitle,
                       "● Legacy · Ready — waiting for Codex on :58432")
        XCTAssertEqual(MenuStatusPresentation(input {
            $0.lastActivityAt = now.addingTimeInterval(-120 + 60); $0.lastActivityAlias = "fixture"
        }).summaryTitle, "● Legacy · Working — fixture · 1m ago")
        XCTAssertEqual(MenuStatusPresentation(input { $0.routingState = .disabled }).summaryTitle,
                       "● Legacy · Proxy ready — routing disabled")
        XCTAssertEqual(MenuStatusPresentation(input {
            $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .reachable
        }).summaryTitle, "● Embedded · Ready — idle · 5 served")
        XCTAssertEqual(MenuStatusPresentation(input { $0.engine = .gateway; $0.gatewayPhase = .crashed }).summaryTitle,
                       "⚠ Embedded · Gateway crashed — restart from Providers")
        XCTAssertEqual(MenuStatusPresentation(input {
            $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .unreachable
        }).summaryTitle, "⚠ Embedded · Gateway unreachable")
        XCTAssertEqual(MenuStatusPresentation(input { $0.cutoverActive = true }).summaryTitle,
                       "◐ Switching engine… — locked until it finishes")
        XCTAssertEqual(MenuStatusPresentation(input { $0.proxyPort = nil }).summaryTitle, "○ Offline — proxy not running")
    }

    func testTierAndSummaryTitlePrecedenceStayAlignedAcrossInterruptedAndDegradedStates() {
        let interruptedApply = MenuStatusPresentation(input { $0.cutoverStatus = .applying })
        XCTAssertEqual(interruptedApply.tier, .error)
        XCTAssertEqual(interruptedApply.summaryTitle, "⚠ Engine switch interrupted — review in Gateway settings")

        let interruptedRollback = MenuStatusPresentation(input { $0.cutoverStatus = .rollingBack })
        XCTAssertEqual(interruptedRollback.tier, .error)
        XCTAssertEqual(interruptedRollback.summaryTitle, "⚠ Engine switch interrupted — review in Gateway settings")

        let repairOverUnreachable = MenuStatusPresentation(input {
            $0.engine = .gateway
            $0.gatewayPhase = .running
            $0.gatewayStatus = .unreachable
            $0.routingState = .needsRepair("fixture")
        })
        XCTAssertEqual(repairOverUnreachable.tier, .error)
        XCTAssertEqual(repairOverUnreachable.reason, "routing needs repair")
        XCTAssertEqual(repairOverUnreachable.summaryTitle, "⚠ Embedded · Proxy ready — routing needs repair")

        let repairOverStarting = MenuStatusPresentation(input {
            $0.engine = .gateway
            $0.gatewayPhase = .starting
            $0.routingState = .needsRepair("fixture")
        })
        XCTAssertEqual(repairOverStarting.tier, .error)
        XCTAssertEqual(repairOverStarting.summaryTitle, "⚠ Embedded · Proxy ready — routing needs repair")

        let crashedLocked = MenuStatusPresentation(input {
            $0.engine = .gateway
            $0.gatewayPhase = .crashed
            $0.settingsLocked = true
        })
        XCTAssertEqual(crashedLocked.tier, .error)
        XCTAssertEqual(crashedLocked.summaryTitle, "⚠ Embedded · Gateway crashed — open Gateway settings")

        let legacyCrashed = MenuStatusPresentation(input {
            $0.engine = .legacy
            $0.gatewayEnabled = true
            $0.gatewayPhase = .crashed
        })
        XCTAssertEqual(legacyCrashed.tier, .degraded)
        XCTAssertEqual(legacyCrashed.summaryTitle, "⚠ Legacy · Providers gateway crashed — restart from Providers")
        XCTAssertFalse(legacyCrashed.summaryTitle.hasPrefix("●"))

        let legacyCrashedLocked = MenuStatusPresentation(input {
            $0.engine = .legacy
            $0.gatewayEnabled = true
            $0.gatewayPhase = .crashed
            $0.settingsLocked = true
        })
        XCTAssertEqual(legacyCrashedLocked.tier, .degraded)
        XCTAssertEqual(legacyCrashedLocked.summaryTitle, "⚠ Legacy · Providers gateway crashed — open Gateway settings")

        let localProxyDegraded = MenuStatusPresentation(input {
            $0.engine = .gateway
            $0.gatewayPhase = .running
            $0.gatewayStatus = .reachable
            $0.localProxyRestoreFailed = true
        })
        XCTAssertEqual(localProxyDegraded.tier, .degraded)
        XCTAssertEqual(localProxyDegraded.reason, "local proxy didn't start")
        XCTAssertEqual(localProxyDegraded.summaryTitle, "⚠ Embedded · Local proxy didn't start — open Gateway settings")
        XCTAssertFalse(localProxyDegraded.summaryTitle.hasPrefix("●"))

        let crashOverLocalProxy = MenuStatusPresentation(input {
            $0.engine = .gateway
            $0.gatewayPhase = .crashed
            $0.localProxyRestoreFailed = true
        })
        XCTAssertEqual(crashOverLocalProxy.tier, .error)
        XCTAssertEqual(crashOverLocalProxy.reason, "gateway crashed")

        let zeroEligible = MenuStatusPresentation(input {
            $0.accountCount = 3
            $0.eligibleAccountCount = 0
        })
        XCTAssertEqual(zeroEligible.tier, .degraded)
        XCTAssertEqual(zeroEligible.summaryTitle, "⚠ Legacy · Degraded — no accounts available")
        XCTAssertFalse(zeroEligible.summaryTitle.contains("Ready"))

        let degradedOrErrorInputs: [MenuStatusInput] = [
            input { $0.cutoverStatus = .rollbackFailed },
            input { $0.cutoverStatus = .applying },
            input { $0.cutoverStatus = .rollingBack },
            input { $0.routingState = .needsRepair("fixture") },
            input { $0.engine = .gateway; $0.gatewayPhase = .crashed },
            input { $0.engine = .gateway; $0.gatewayPhase = .starting },
            input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .unreachable },
            input { $0.gatewayEnabled = true; $0.gatewayPhase = .crashed },
            input { $0.engine = .gateway; $0.gatewayPhase = .running; $0.gatewayStatus = .reachable; $0.localProxyRestoreFailed = true },
            input { $0.accountCount = 2; $0.eligibleAccountCount = 0 },
            input { $0.accountCount = 2; $0.eligibleAccountCount = 0; $0.routingState = .disabled },
        ]
        for (index, sample) in degradedOrErrorInputs.enumerated() {
            let presentation = MenuStatusPresentation(sample)
            XCTAssertTrue(presentation.tier == .degraded || presentation.tier == .error, "case \(index)")
            XCTAssertFalse(presentation.summaryTitle.hasPrefix("●"), "case \(index): \(presentation.summaryTitle)")
        }
    }
}
