import AppKit
import SwapKit

/// Plain-language copy for the engine switch (cutover). Every machine code maps
/// to a human headline plus a concrete recovery step; raw codes stay available
/// as secondary, copyable technical details.
enum CutoverPresentation {
    struct FailureCopy: Equatable {
        let headline: String
        let recovery: String
    }

    struct Outcome: Equatable {
        let title: String
        let message: String
        let details: String
        let succeeded: Bool
    }

    struct InterruptedApplyCopy: Equatable {
        let title: String
        let message: String
        let resumeTitle: String
        let rollbackTitle: String
    }

    struct InterruptedRollbackCopy: Equatable {
        let title: String
        let message: String
        let retryTitle: String
    }

    /// What the Gateway settings Cutover section should show.
    enum SectionState: Equatable {
        case loading
        /// `planned` or `rolledBack`: ready to switch unless `blockedReason` is set.
        case ready(counts: CutoverPlan.Counts, blockedReason: String?, lastAttempt: FailureCopy?)
        /// The plan itself could not be built (configuration, permissions, state).
        case unavailable(FailureCopy)
        /// Actively executing `.apply` or `.rollback` in this process.
        case running(title: String, progress: String)
        /// Durable journal stopped mid-apply without an active operation in progress.
        case interruptedApply(copy: InterruptedApplyCopy, progress: String, details: String?)
        /// Durable journal stopped mid-rollback without an active operation in progress.
        case interruptedRollback(copy: InterruptedRollbackCopy, details: String?)
        case applied(summary: String)
        /// Phase-1 embedded engine is active and Phase-2 local proxy adoption is available.
        case appliedWithLocalProxyAdoption(summary: String, lastAttempt: FailureCopy?, details: String?)
        case rollbackFailed(FailureCopy)
    }

    // MARK: Failure codes

    /// Derived directly from `CutoverError.allCases` so every error stays mapped.
    static let knownFailureCodes: [String] = CutoverError.allCases.map(\.rawValue)

    static let fallbackFailureCopy = FailureCopy(
        headline: "The engine switch needs attention.",
        recovery: "Open Diagnostics for details, then try again."
    )

    static func failureCopy(for code: String) -> FailureCopy {
        guard let error = CutoverError(rawValue: code) else { return fallbackFailureCopy }
        return failureCopy(for: error)
    }

    static func failureCopy(for error: CutoverError) -> FailureCopy {
        switch error {
        case .invalidConfig:
            FailureCopy(headline: "The engine switch configuration file is invalid.",
                        recovery: "Fix or remove cutover.local.json in the CodexSwap support folder, then refresh.")
        case .unsafeJournal:
            FailureCopy(headline: "The engine switch recovery files have unsafe permissions.",
                        recovery: "Make sure the CodexSwap cutover folder belongs to you and is not shared, then try again.")
        case .busy:
            FailureCopy(headline: "Another engine switch is already running.",
                        recovery: "Wait for it to finish, then try again.")
        case .unavailable:
            FailureCopy(headline: "The engine switch could not run right now.",
                        recovery: "Try again in a moment. If it keeps failing, open Diagnostics.")
        case .invalidState:
            FailureCopy(headline: "The engine switch isn't possible from the current state.",
                        recovery: "Refresh the status. If the embedded engine is already active, roll back first.")
        case .configChanged:
            FailureCopy(headline: "The switch configuration changed while a switch was in progress.",
                        recovery: "Restore the previous configuration or roll back, then start again.")
        case .accountConflict:
            FailureCopy(headline: "Some accounts conflict with credentials already in the embedded gateway.",
                        recovery: "Remove or resolve the duplicate gateway credentials in Providers, then refresh.")
        case .sourceChanged:
            FailureCopy(headline: "Your account sources changed during the switch.",
                        recovery: "Nothing was lost. Refresh the plan and try again.")
        case .serviceUnavailable:
            FailureCopy(headline: "A background service could not be stopped or started.",
                        recovery: "Check that the external gateway and local proxy services are installed correctly, then retry.")
        case .portUnavailable:
            FailureCopy(headline: "A required network port is already in use.",
                        recovery: "Quit whatever is using the gateway or proxy port, or choose another port, then retry.")
        case .gatewayUnhealthy:
            FailureCopy(headline: "The embedded gateway didn't become healthy in time.",
                        recovery: "Restart the gateway from Settings › Gateway and try again.")
        case .credentialHealth:
            FailureCopy(headline: "Imported accounts could not be verified in the embedded gateway.",
                        recovery: "Check the accounts in Providers, sign in again if asked, then retry.")
        case .catalogUnhealthy:
            FailureCopy(headline: "The model list didn't load through the embedded engine.",
                        recovery: "Check your network connection, then retry.")
        case .routingUnavailable:
            FailureCopy(headline: "Automatic Codex routing isn't enabled or couldn't be switched.",
                        recovery: "Enable or repair Codex routing in Settings › General, then retry.")
        case .localProxyUnhealthy:
            FailureCopy(headline: "The bundled local proxy didn't become ready.",
                        recovery: "Check that the local proxy port is free and review Diagnostics, then retry.")
        case .journalWrite:
            FailureCopy(headline: "CodexSwap couldn't save its engine switch recovery file.",
                        recovery: "Check free disk space and folder permissions, then retry.")
        case .timeout:
            FailureCopy(headline: "The engine switch took too long to respond.",
                        recovery: "CodexSwap may still be working. Wait a moment, refresh the status, and retry if needed.")
        case .importSourceUnavailable:
            FailureCopy(headline: "Your existing accounts could not be read.",
                        recovery: "Make sure CodexBar or the external gateway folder is available, then refresh.")
        case .importDestinationUnavailable:
            FailureCopy(headline: "The embedded gateway's account folder is unavailable.",
                        recovery: "Restart the embedded gateway and confirm its data folder exists, then retry.")
        case .importWriteFailed:
            FailureCopy(headline: "Accounts could not be copied into the embedded gateway.",
                        recovery: "Check free disk space and permissions on the gateway data folder, then retry.")
        case .gatewaySettingsUnavailable:
            FailureCopy(headline: "Gateway settings could not be read or saved.",
                        recovery: "Review Settings › Gateway, then retry.")
        case .localProxyUnsafeState:
            FailureCopy(headline: "The local proxy's state folder isn't safe to take over.",
                        recovery: "Make sure the folder belongs to you and is not a link to another location, then retry.")
        case .localProxyUnavailable:
            FailureCopy(headline: "The bundled local proxy is unavailable.",
                        recovery: "Reinstall CodexSwap or review Diagnostics, then retry.")
        case .appNotRunning:
            FailureCopy(headline: "CodexSwap needs to be open to switch engines.",
                        recovery: "Open the CodexSwap app, then run the switch again.")
        case .noAccountsReady:
            FailureCopy(headline: "There are no accounts ready to move.",
                        recovery: "Add or sign in to at least one account, then refresh.")
        case .accountsAlreadyPresent:
            FailureCopy(headline: "The embedded gateway already has some of these accounts.",
                        recovery: "Remove the duplicate gateway credentials in Providers, then refresh.")
        }
    }

    static func localProxyRestoreFailureCopy(for error: Error) -> FailureCopy? {
        if let cutoverError = error as? CutoverError {
            if cutoverError == .unsafeJournal { return nil }
            return failureCopy(for: cutoverError)
        }
        if error is DecodingError { return nil }
        if let proxyError = error as? OpenCodeProxyError {
            switch proxyError {
            case .disabled, .launcherUnavailable:
                return failureCopy(for: .localProxyUnavailable)
            case .invalidPort:
                return failureCopy(for: .invalidConfig)
            case .cutoverRequired:
                return failureCopy(for: .invalidState)
            case .alreadyStarted:
                return failureCopy(for: .busy)
            case .unsafeDataDirectory:
                return failureCopy(for: .localProxyUnsafeState)
            case .portUnavailable:
                return failureCopy(for: .portUnavailable)
            }
        }
        return failureCopy(for: .localProxyUnhealthy)
    }

    static func shouldClearLocalProxyRestoreError(after result: CutoverPlan) -> Bool {
        (result.status == .applied || result.status == .rolledBack) && result.failureCode == nil
    }

    // MARK: Plan state

    static func isLocalProxyAdoption(_ plan: CutoverPlan) -> Bool {
        plan.steps == [.localProxy, .finalize]
    }

    static func isActiveLocalProxyAdoption(_ plan: CutoverPlan) -> Bool {
        isLocalProxyAdoption(plan)
            && (plan.status == .applying || plan.status == .rollingBack || plan.status == .rollbackFailed)
    }

    static func interruptedApplyCopy(localProxyAdoption: Bool) -> InterruptedApplyCopy {
        if localProxyAdoption {
            return InterruptedApplyCopy(
                title: "Local proxy adoption was interrupted",
                message: "Local proxy adoption stopped before finishing. Resume from the last completed step or cancel adoption to restore your previous local proxy services while keeping the embedded gateway active.",
                resumeTitle: "Resume Adoption…",
                rollbackTitle: "Cancel Adoption…"
            )
        }
        return InterruptedApplyCopy(
            title: "Engine switch was interrupted",
            message: "The previous switch stopped before finishing. Resume from the last completed step or roll back to legacy routing.",
            resumeTitle: "Resume Switch…",
            rollbackTitle: "Roll Back…"
        )
    }

    static func interruptedRollbackCopy(localProxyAdoption: Bool) -> InterruptedRollbackCopy {
        if localProxyAdoption {
            return InterruptedRollbackCopy(
                title: "Local proxy rollback was interrupted",
                message: "CodexSwap stopped before your previous local proxy services were restored. Retry the rollback while keeping the embedded gateway active.",
                retryTitle: "Retry Rollback"
            )
        }
        return InterruptedRollbackCopy(
            title: "Rollback was interrupted",
            message: "CodexSwap stopped before legacy routing was fully restored. Retry the rollback to finish restoring routing and services.",
            retryTitle: "Retry Rollback"
        )
    }

    static func blockedReason(for plan: CutoverPlan) -> String? {
        if isLocalProxyAdoption(plan) { return nil }
        var reasons: [String] = []
        let counts = plan.accounts
        if counts.conflict > 0 {
            let verb = counts.conflict == 1 ? "conflicts" : "conflict"
            reasons.append("\(accountCount(counts.conflict)) \(verb) with credentials already in the embedded gateway.")
        }
        if counts.alreadyPresent > 0 {
            reasons.append("The embedded gateway already holds \(accountCount(counts.alreadyPresent)).")
        }
        if counts.ready == 0, reasons.isEmpty {
            return "No accounts are ready to move. Add or sign in to an account, then refresh."
        }
        guard !reasons.isEmpty else { return nil }
        return (reasons + ["Resolve them in Providers, then refresh."]).joined(separator: " ")
    }

    private static let changedPlanCopy = FailureCopy(
        headline: "The switch plan changed",
        recovery: "Refresh the plan in Settings › Gateway before trying again. If a switch is already in progress, use the recovery options there."
    )

    static func sectionState(
        plan: CutoverPlan?,
        runningOperation: CutoverOperation?,
        engine: CodexRoutingEngine
    ) -> SectionState {
        if let runningOperation {
            let progress: String
            if runningOperation == .rollback {
                progress = plan.map(isActiveLocalProxyAdoption) == true
                    ? "Restoring previous local proxy services…"
                    : "Restoring legacy routing and services…"
            } else if let plan {
                progress = progressText(plan, runningOperation: runningOperation)
            } else {
                progress = "Preparing…"
            }
            return .running(title: runningTitle(runningOperation, plan: plan), progress: progress)
        }
        guard let plan else { return .loading }
        if plan.status == .planned, plan.failureCode == CutoverError.configChanged.rawValue {
            return .unavailable(changedPlanCopy)
        }
        switch plan.status {
        case .applying:
            let details = plan.failureCode.map { code in
                let copy = failureCopy(for: code)
                return "\(copy.headline) \(copy.recovery)"
            }
            return .interruptedApply(
                copy: interruptedApplyCopy(localProxyAdoption: isLocalProxyAdoption(plan)),
                progress: progressText(plan),
                details: details
            )
        case .rollingBack:
            let details = plan.failureCode.map { code in
                let copy = failureCopy(for: code)
                return "\(copy.headline) \(copy.recovery)"
            }
            return .interruptedRollback(
                copy: interruptedRollbackCopy(localProxyAdoption: isLocalProxyAdoption(plan)),
                details: details
            )
        case .applied:
            return .applied(summary: appliedSummary(plan))
        case .rollbackFailed:
            return .rollbackFailed(plan.failureCode.map(failureCopy) ?? FailureCopy(
                headline: isLocalProxyAdoption(plan)
                    ? "Restoring your previous local proxy services didn't finish."
                    : "Rollback to legacy routing didn't finish.",
                recovery: "Retry the rollback. If it fails again, open Diagnostics."
            ))
        case .planned, .rolledBack:
            if isLocalProxyAdoption(plan) {
                if let code = plan.failureCode, plan.status == .planned {
                    return .unavailable(failureCopy(for: code))
                }
                let lastAttempt = plan.status == .rolledBack ? plan.failureCode.map(failureCopy) : nil
                let details = "A local proxy configuration is available to adopt into CodexSwap while keeping the embedded gateway active."
                return .appliedWithLocalProxyAdoption(
                    summary: appliedSummary(plan),
                    lastAttempt: lastAttempt,
                    details: details
                )
            }
            if let code = plan.failureCode, plan.status == .planned {
                if code == CutoverError.invalidState.rawValue, engine == .gateway {
                    return .unavailable(FailureCopy(
                        headline: "The embedded engine is active, but it wasn't turned on by the switch assistant.",
                        recovery: "In-app rollback is unavailable for this setup. Open Diagnostics for details."
                    ))
                }
                return .unavailable(failureCopy(for: code))
            }
            return .ready(
                counts: plan.accounts,
                blockedReason: blockedReason(for: plan),
                lastAttempt: plan.status == .rolledBack ? plan.failureCode.map(failureCopy) : nil
            )
        }
    }

    static func runningTitle(_ operation: CutoverOperation, plan: CutoverPlan? = nil) -> String {
        if operation == .rollback {
            if let plan, isActiveLocalProxyAdoption(plan) {
                return "Rolling back local proxy adoption…"
            }
            return "Rolling back to legacy routing…"
        }
        if let plan, isLocalProxyAdoption(plan), plan.status != .applied {
            return "Adopting the bundled local proxy…"
        }
        return "Switching to the embedded engine…"
    }

    static func progressText(_ plan: CutoverPlan, runningOperation: CutoverOperation? = nil) -> String {
        if runningOperation == .rollback || plan.status == .rollingBack {
            return isActiveLocalProxyAdoption(plan)
                ? "Restoring previous local proxy services…"
                : "Restoring legacy routing and services…"
        }
        if runningOperation == .apply,
           plan.status == .applied || (plan.status != .applying && !isLocalProxyAdoption(plan) && !plan.completedSteps.isEmpty) {
            return "Preparing…"
        }
        guard !plan.steps.isEmpty else { return "Preparing…" }
        let done = min(plan.completedSteps.count, plan.steps.count)
        guard done < plan.steps.count else { return "Finishing up…" }
        return "Step \(done + 1) of \(plan.steps.count): \(plan.steps[done].title)"
    }

    static func appliedSummary(_ plan: CutoverPlan) -> String {
        let moved = plan.accounts.ready > 0 ? " \(accountCount(plan.accounts.ready).capitalizedFirst) moved over." : ""
        return "Codex routes through the embedded CLIProxyAPI gateway.\(moved)"
    }

    static func technicalDetails(_ plan: CutoverPlan) -> String {
        var parts = [
            "operation: \(plan.operation.rawValue)",
            "status: \(plan.status.rawValue)",
        ]
        if !plan.steps.isEmpty { parts.append("steps: \(plan.completedSteps.count)/\(plan.steps.count)") }
        if let step = plan.failureStep { parts.append("failed step: \(step.rawValue)") }
        if let code = plan.failureCode { parts.append("code: \(code)") }
        let counts = plan.accounts
        parts.append("accounts: ready \(counts.ready), already present \(counts.alreadyPresent), conflict \(counts.conflict), skipped \(counts.skipped)")
        return parts.joined(separator: "\n")
    }

    static func outcome(for result: CutoverPlan) -> Outcome {
        let details = technicalDetails(result)
        let failure = result.failureCode.map(failureCopy)
        if result.status == .planned, result.failureCode == CutoverError.configChanged.rawValue {
            // This result can describe a rejected confirmation or a paused switch with a pending journal.
            // Do not infer from .planned that the runtime made no changes.
            return Outcome(
                title: changedPlanCopy.headline,
                message: changedPlanCopy.recovery,
                details: details, succeeded: false
            )
        }
        if result.failureCode == CutoverError.busy.rawValue {
            let busy = failureCopy(for: .busy)
            return Outcome(title: "Another engine switch is running", message: "\(busy.headline) \(busy.recovery)",
                           details: details, succeeded: false)
        }
        if isLocalProxyAdoption(result) {
            switch result.status {
            case .applied where failure == nil:
                return Outcome(
                    title: "Bundled local proxy enabled",
                    message: "CodexSwap now runs the bundled local proxy alongside the embedded CLIProxyAPI gateway. You can still roll back to legacy routing from Settings › Gateway.",
                    details: details, succeeded: true
                )
            case .rolledBack where failure == nil:
                return Outcome(
                    title: "Local proxy adoption rolled back",
                    message: "The embedded CLIProxyAPI gateway stays active, and your previous local proxy services were restored.",
                    details: details, succeeded: true
                )
            case .rolledBack:
                let copy = failure ?? fallbackFailureCopy
                return Outcome(
                    title: "Local proxy adoption was undone",
                    message: "\(copy.headline) The embedded gateway stays active and your previous local proxy services were restored. \(copy.recovery)",
                    details: details, succeeded: false
                )
            case .rollbackFailed:
                let headline = failure?.headline ?? "Restoring your previous local proxy services didn't finish."
                return Outcome(
                    title: "Local proxy rollback needs attention",
                    message: "\(headline) CodexSwap couldn't finish restoring your previous local proxy services. Use Retry Rollback in Settings › Gateway, or open Diagnostics.",
                    details: details, succeeded: false
                )
            case .planned:
                let copy = failure ?? fallbackFailureCopy
                return Outcome(
                    title: "Local proxy adoption didn't start",
                    message: "\(copy.headline) Nothing was changed. \(copy.recovery)",
                    details: details, succeeded: false
                )
            case .rollingBack:
                return Outcome(
                    title: "Local proxy rollback was interrupted",
                    message: "CodexSwap stopped before your previous local proxy services were restored. Use Retry Rollback to finish it.",
                    details: details, succeeded: false
                )
            case .applying where failure == nil:
                return Outcome(
                    title: "Local proxy adoption was interrupted",
                    message: "Local proxy adoption stopped partway. Resume it or roll it back from Settings › Gateway.",
                    details: details, succeeded: false
                )
            case .applying, .applied:
                let copy = failure ?? fallbackFailureCopy
                return Outcome(title: "Local proxy adoption needs attention", message: "\(copy.headline) \(copy.recovery)",
                               details: details, succeeded: false)
            }
        }
        switch result.status {
        case .applied where failure == nil:
            return Outcome(
                title: "Embedded engine enabled",
                message: "Codex now routes through the bundled CLIProxyAPI gateway. Restart open Codex sessions to pick it up. You can roll back from Settings › Gateway.",
                details: details, succeeded: true
            )
        case .rolledBack where failure == nil:
            return Outcome(
                title: "Legacy routing restored",
                message: "Codex routes through the CodexSwap proxy again. If an account asks you to sign in, its token rotated while the embedded engine ran.",
                details: details, succeeded: true
            )
        case .rolledBack:
            let copy = failure ?? fallbackFailureCopy
            return Outcome(
                title: "Engine switch was undone",
                message: "\(copy.headline) Your previous routing was restored automatically. \(copy.recovery)",
                details: details, succeeded: false
            )
        case .rollbackFailed:
            let headline = failure?.headline ?? "Rollback to legacy routing didn't finish."
            return Outcome(
                title: "Rollback needs attention",
                message: "\(headline) CodexSwap couldn't fully restore legacy routing. Use Retry Rollback in Settings › Gateway, or open Diagnostics.",
                details: details, succeeded: false
            )
        case .planned:
            let copy = failure ?? fallbackFailureCopy
            return Outcome(
                title: "Engine switch didn't start",
                message: "\(copy.headline) Nothing was changed. \(copy.recovery)",
                details: details, succeeded: false
            )
        case .rollingBack:
            return Outcome(
                title: "Rollback was interrupted",
                message: "CodexSwap stopped before legacy routing was fully restored. Use Retry Rollback to finish it.",
                details: details, succeeded: false
            )
        case .applying where failure == nil:
            return Outcome(
                title: "Engine switch was interrupted",
                message: "The switch stopped partway. Resume it from Settings › Gateway; it continues from the last completed step.",
                details: details, succeeded: false
            )
        case .applying, .applied:
            let copy = failure ?? fallbackFailureCopy
            return Outcome(title: "Engine switch needs attention", message: "\(copy.headline) \(copy.recovery)",
                           details: details, succeeded: false)
        }
    }

    // MARK: Confirmation

    static let applyConfirmationTitle = "Switch to the embedded engine?"

    static func applyConfirmationTitle(for plan: CutoverPlan) -> String {
        if isLocalProxyAdoption(plan) {
            return plan.status == .applying ? "Resume adopting the bundled local proxy?" : "Adopt the bundled local proxy?"
        }
        return plan.status == .applying ? "Resume switching to the embedded engine?" : applyConfirmationTitle
    }

    static func applyConfirmationButtonTitle(for plan: CutoverPlan) -> String {
        if isLocalProxyAdoption(plan) {
            return plan.status == .applying ? "Resume Adoption" : "Adopt Local Proxy"
        }
        return plan.status == .applying ? "Resume Switch" : "Switch Engine"
    }

    /// Consequence and token-rotation notice come first; steps are secondary.
    static func applyConfirmationMessage(_ plan: CutoverPlan) -> String {
        if isLocalProxyAdoption(plan) {
            return "CodexSwap will stop your external local proxy services and run the bundled local proxy alongside the active embedded gateway. Codex routing stays on the embedded engine."
        }
        let moving = plan.accounts.ready > 0 ? "\(accountCount(plan.accounts.ready).capitalizedFirst) will move into the bundled CLIProxyAPI gateway, and " : ""
        return "\(moving)Codex routing will switch to the embedded engine. Routing is briefly paused while the switch runs.\n\n\(CutoverPlan.rotationNotice)"
    }

    static let rollbackConfirmationTitle = "Roll back to legacy routing?"

    static let rollbackConfirmationMessage = "Codex routing returns to the CodexSwap proxy and the embedded gateway stops managing your accounts.\n\n\(CutoverPlan.rotationNotice)"

    static func rollbackConfirmationTitle(for plan: CutoverPlan?) -> String {
        if let plan, plan.status == .applying, isLocalProxyAdoption(plan) {
            return "Roll back local proxy adoption?"
        }
        return rollbackConfirmationTitle
    }

    static func rollbackConfirmationMessage(for plan: CutoverPlan?) -> String {
        if let plan, plan.status == .applying, isLocalProxyAdoption(plan) {
            return "CodexSwap will stop adopting the bundled local proxy and restore your previous local proxy services. The embedded gateway will stay active."
        }
        return rollbackConfirmationMessage
    }

    static func stepsList(_ plan: CutoverPlan) -> String {
        let completed = Set(plan.completedSteps)
        return plan.steps.map { step in
            let marker = completed.contains(step) ? "✓" : "•"
            return "\(marker) \(step.title)"
        }.joined(separator: "\n")
    }

    // MARK: Engine names, menu and lock copy

    static func engineName(_ engine: CodexRoutingEngine) -> String {
        engine == .gateway ? "Embedded" : "Legacy"
    }

    static func engineDisplayName(_ engine: CodexRoutingEngine) -> String {
        engine == .gateway ? "Embedded (bundled CLIProxyAPI)" : "Legacy (CodexSwap proxy)"
    }

    static func engineMenuTitle(engine: CodexRoutingEngine, cutoverActive: Bool) -> String {
        if cutoverActive { return "Switching engine…" }
        return engine == .gateway ? "Engine: Embedded · Manage…" : "Engine: Legacy · Switch to Embedded…"
    }

    static let switchingLockReason = "Locked while the engine switch runs."
    static let embeddedLockReason = "Managed by the embedded engine — roll back to change."
    static let rollbackLockReason = "Locked until the rollback finishes — see Cutover below."
    static let interruptedApplyLockReason = "Locked because an engine switch was interrupted — resume or roll back in Cutover below."
    static let interruptedRollbackLockReason = "Locked because a rollback was interrupted — retry rollback in Cutover below."
    static let unresolvedLockReason = "Locked until the engine switch state is resolved — see Cutover below."

    static func lockReason(
        engine: CodexRoutingEngine,
        settingsLocked: Bool,
        operationRunning: Bool,
        planStatus: CutoverPlan.Status?
    ) -> String? {
        if operationRunning { return switchingLockReason }
        if settingsLocked {
            switch planStatus {
            case .rollbackFailed: return rollbackLockReason
            case .rollingBack: return interruptedRollbackLockReason
            case .applying: return interruptedApplyLockReason
            default: return unresolvedLockReason
            }
        }
        return engine == .gateway ? embeddedLockReason : nil
    }

    private static func accountCount(_ count: Int) -> String {
        count == 1 ? "1 account" : "\(count) accounts"
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Menu bar status

/// Single health tier for the menu bar icon and summary. Each tier has its own
/// glyph so state never depends on color alone.
enum MenuHealthTier: String, Equatable, CaseIterable {
    case ok, working, degraded, error, offline

    var label: String {
        switch self {
        case .ok: "Ready"
        case .working: "Working"
        case .degraded: "Degraded"
        case .error: "Needs attention"
        case .offline: "Offline"
        }
    }
}

enum MenuStatusTint: Equatable {
    case none, green, orange, red

    var color: NSColor? {
        switch self {
        case .none: nil
        case .green: .systemGreen
        case .orange: .systemOrange
        case .red: .systemRed
        }
    }
}

struct MenuStatusInput {
    var proxyPort: Int?
    var routingState: CodexRoutingState = .enabled
    var servedCount = 0
    var lastActivityAt: Date?
    var lastActivityAlias: String?
    var tasksRunning = false
    var engine: CodexRoutingEngine = .legacy
    var gatewayEnabled = false
    var gatewayPhase: GatewayRuntime.Phase = .stopped
    var gatewayStatus: GatewayStatus = .notConfigured
    var cutoverActive = false
    var cutoverStatus: CutoverPlan.Status?
    var settingsLocked = false
    var localProxyRestoreFailed = false
    var accountCount = 0
    var eligibleAccountCount = 0
    var now = Date()
}

struct MenuStatusPresentation: Equatable {
    let tier: MenuHealthTier
    let reason: String
    let symbolName: String
    let tint: MenuStatusTint
    let summaryTitle: String
    let accessibilityDescription: String

    var usesTemplateImage: Bool { tint == .none }

    static let recentActivityWindow: TimeInterval = 90

    init(_ input: MenuStatusInput) {
        let engineName = CutoverPresentation.engineName(input.engine)
        let (tier, reason) = Self.tier(input)
        self.tier = tier
        self.reason = reason
        switch tier {
        case .ok:
            symbolName = "arrow.triangle.2.circlepath.circle.fill"
            tint = .none
        case .working:
            symbolName = input.cutoverActive ? "hourglass.circle.fill"
                : input.tasksRunning ? "play.circle.fill" : "bolt.horizontal.circle.fill"
            tint = .green
        case .degraded:
            symbolName = "exclamationmark.circle.fill"
            tint = .orange
        case .error:
            symbolName = "xmark.octagon.fill"
            tint = .red
        case .offline:
            symbolName = "bolt.slash.circle"
            tint = .none
        }
        summaryTitle = Self.summaryTitle(input, engineName: engineName)
        let state = reason.isEmpty ? tier.label : "\(tier.label) — \(reason)"
        accessibilityDescription = "CodexSwap, \(engineName) engine, \(state)"
    }

    private static func isRecentlyActive(_ input: MenuStatusInput) -> Bool {
        input.routingState == .enabled && input.lastActivityAt.map {
            input.now.timeIntervalSince($0) < recentActivityWindow
        } == true
    }

    static func tier(_ input: MenuStatusInput) -> (MenuHealthTier, String) {
        if input.cutoverActive { return (.working, "switching engine") }
        guard input.proxyPort != nil else { return (.offline, "proxy not running") }
        if input.cutoverStatus == .rollbackFailed { return (.error, "rollback needs attention") }
        if input.cutoverStatus == .applying || input.cutoverStatus == .rollingBack {
            return (.error, "engine switch interrupted")
        }
        if case .needsRepair = input.routingState { return (.error, "routing needs repair") }
        if input.engine == .gateway {
            if input.gatewayPhase == .crashed { return (.error, "gateway crashed") }
            if input.gatewayPhase == .starting { return (.degraded, "gateway starting") }
            if input.gatewayStatus != .reachable {
                return (.degraded, "gateway \(input.gatewayStatus.message.lowercased())")
            }
        } else if input.gatewayEnabled, input.gatewayPhase == .crashed {
            return (.degraded, "providers gateway crashed")
        }
        if input.localProxyRestoreFailed { return (.degraded, "local proxy didn't start") }
        if input.accountCount > 0, input.eligibleAccountCount == 0 { return (.degraded, "no accounts available") }
        if input.tasksRunning { return (.working, "tasks running") }
        if isRecentlyActive(input) { return (.working, "routing requests") }
        return (.ok, "")
    }

    static func summaryTitle(_ input: MenuStatusInput, engineName: String) -> String {
        if input.cutoverActive { return "◐ Switching engine… — locked until it finishes" }
        guard let port = input.proxyPort else { return "○ Offline — proxy not running" }
        if input.cutoverStatus == .rollbackFailed { return "⚠ Rollback needs attention — open Settings › Gateway" }
        if input.cutoverStatus == .applying || input.cutoverStatus == .rollingBack {
            return "⚠ Engine switch interrupted — review in Gateway settings"
        }
        if case .needsRepair = input.routingState {
            return "⚠ \(engineName) · Proxy ready — routing needs repair"
        }
        let crashAction = input.settingsLocked ? "open Gateway settings" : "restart from Providers"
        if input.engine == .gateway {
            switch input.gatewayPhase {
            case .crashed: return "⚠ \(engineName) · Gateway crashed — \(crashAction)"
            case .starting: return "◌ \(engineName) · Gateway starting…"
            case .stopped, .running:
                if input.gatewayStatus != .reachable {
                    return "⚠ \(engineName) · Gateway \(input.gatewayStatus.message.lowercased())"
                }
            }
        } else if input.gatewayEnabled, input.gatewayPhase == .crashed {
            return "⚠ \(engineName) · Providers gateway crashed — \(crashAction)"
        }
        if input.localProxyRestoreFailed {
            return "⚠ \(engineName) · Local proxy didn't start — open Gateway settings"
        }
        if input.accountCount > 0, input.eligibleAccountCount == 0 {
            return "⚠ \(engineName) · Degraded — no accounts available"
        }
        switch input.routingState {
        case .disabled:
            return "● \(engineName) · Proxy ready — routing disabled"
        case .needsRepair:
            return "⚠ \(engineName) · Proxy ready — routing needs repair"
        case .enabled:
            if input.servedCount == 0 { return "● \(engineName) · Ready — waiting for Codex on :\(port)" }
            if let last = input.lastActivityAt, input.now.timeIntervalSince(last) < recentActivityWindow {
                return "● \(engineName) · Working — \(input.lastActivityAlias ?? "account") · \(ago(last, now: input.now))"
            }
            return "● \(engineName) · Ready — idle · \(input.servedCount) served"
        }
    }

    static func ago(_ date: Date, now: Date) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 5 { return "just now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        return "\(s / 3600)h ago"
    }
}
