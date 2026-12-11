import AppKit
import SwiftUI
import SwapKit

struct GatewayProviderPinError: LocalizedError {
    let message: String
    var rollbackFailed = false
    var recovery: GatewayProviderPriorityRecovery?

    var requiresRecovery: Bool { recovery != nil }
    var errorDescription: String? { message }
}

struct GatewayProviderPriorityRecovery: Sendable {
    enum PinExpectation: Equatable, Sendable {
        case any
        case rollback(GatewayProviderPinRecord?)
        case absent

        func matches(_ record: GatewayProviderPinRecord?) -> Bool {
            switch self {
            case .any: true
            case .rollback(let expected): record == expected
            case .absent: record == nil
            }
        }

        func clearsPinOnAdoption(verifiedMemberKey: String?) -> Bool {
            switch self {
            case .any: false
            case .rollback: verifiedMemberKey == nil
            case .absent: true
            }
        }
    }

    let id = UUID()
    let providerID: String
    let expectedPriorities: [String: Int]
    var expectedDisabled: [String: Bool] = [:]
    let expectedPin: PinExpectation
}

private enum GatewayProviderWrite: Sendable {
    case priority(GatewayAccount, new: Int, original: Int)
    case disabled(GatewayAccount, new: Bool, original: Bool)

    func apply(using actions: GatewayViewModelActions, restoring: Bool = false) async throws {
        switch self {
        case let .priority(account, new, original):
            try await actions.setPriority(restoring ? original : new, account)
        case let .disabled(account, new, original):
            try await actions.setDisabled(restoring ? original : new, account)
        }
    }
}

enum GatewayMenuAccountAction: Equatable {
    case setDisabled(Bool)
    case setPriority
    case refresh
    case remove

    static func available(for account: GatewayAccount, showsPriority: Bool = false) -> [Self] {
        (account.disabled.map { [.setDisabled(!$0)] } ?? [])
            + (showsPriority ? [.setPriority] : [])
            + [.refresh, .remove]
    }

    var title: String {
        switch self {
        case .setDisabled(true): "Disable"
        case .setDisabled(false): "Enable"
        case .setPriority: "Set Priority…"
        case .refresh: "Refresh Credentials"
        case .remove: "Remove Account…"
        }
    }

    func operationSummary(for identity: String) -> String {
        switch self {
        case .setDisabled(true): "Disabling \(identity)…"
        case .setDisabled(false): "Enabling \(identity)…"
        case .setPriority: "Updating priority for \(identity)…"
        case .refresh: "Refreshing credentials for \(identity)…"
        case .remove: "Removing \(identity)…"
        }
    }
}

struct GatewayMenuAccountCommand {
    let action: GatewayMenuAccountAction
    let account: GatewayAccount

    @MainActor
    func run(
        confirmRemoval: (String) -> Bool,
        perform: (GatewayMenuAccountAction, GatewayAccount) async throws -> Void
    ) async rethrows {
        if action == .remove {
            let provider = GatewayMenuPresentation.providerName(account.provider)
            let identity = account.email ?? "email unavailable"
            guard confirmRemoval("\(provider) · \(identity)") else { return }
        }
        try await perform(action, account)
    }
}

/// Per-credential CLIProxyAPI v8 maintenance actions offered only in Settings, kept apart from
/// `GatewayMenuAccountAction` so the status-menu action list stays unchanged.
enum GatewaySettingsAccountAction: Equatable, CaseIterable {
    case verify
    case resetCooldown
    case clearStickySessions

    static let resetCooldownUnavailableHelp =
        "The gateway hasn’t assigned this credential an auth index yet, so its cooldown can’t be reset."

    var title: String {
        switch self {
        case .verify: "Verify Credential"
        case .resetCooldown: "Reset Cooldown"
        case .clearStickySessions: "Clear Sticky Sessions"
        }
    }

    var systemImage: String {
        switch self {
        case .verify: "checkmark.shield"
        case .resetCooldown: "timer"
        case .clearStickySessions: "pin.slash"
        }
    }

    var help: String {
        switch self {
        case .verify: "Ask the gateway to verify this credential with its provider."
        case .resetCooldown: "Make this credential eligible for requests again right away."
        case .clearStickySessions: "Let conversations pinned to this credential move to other accounts."
        }
    }

    func operationSummary(for identity: String) -> String {
        switch self {
        case .verify: "Verifying \(identity)…"
        case .resetCooldown: "Resetting cooldown for \(identity)…"
        case .clearStickySessions: "Clearing sticky sessions for \(identity)…"
        }
    }

    func unavailableReason(for account: GatewayAccount) -> String? {
        switch self {
        case .verify, .clearStickySessions:
            account.canManage ? nil : GatewayAccountListPresentation.unmanagedHelp
        case .resetCooldown:
            account.hasAuthIndex ? nil : Self.resetCooldownUnavailableHelp
        }
    }
}

struct GatewayAccountActionFeedback: Equatable {
    enum Tone: Equatable {
        case success
        case warning
        case failure
    }

    let tone: Tone
    let message: String
}

/// Short, non-secret result lines for Settings account actions. Raw gateway bodies never reach the UI.
enum GatewayAccountActionPresentation {
    static let genericFailure = "The gateway request failed."

    static func verification(_ result: GatewayCredentialVerificationResult, identity: String) -> GatewayAccountActionFeedback {
        var notes: [String] = []
        if result.quotaBlocked == true { notes.append("quota blocked") }
        if let stage = result.recoveryStage { notes.append("stage: \(stage)") }
        if let renewal = result.renewalState { notes.append("renewal: \(renewal)") }
        let headline = result.verified ? "Verified \(identity)" : "Verification failed for \(identity)"
        let message = ([headline] + notes).joined(separator: " · ")
        let tone: GatewayAccountActionFeedback.Tone =
            !result.verified ? .failure : (result.quotaBlocked == true ? .warning : .success)
        return GatewayAccountActionFeedback(tone: tone, message: message)
    }

    static func cooldownReset(identity: String) -> GatewayAccountActionFeedback {
        GatewayAccountActionFeedback(tone: .success, message: "Cooldown reset for \(identity)")
    }

    static func stickySessionsCleared(_ count: Int, identity: String) -> GatewayAccountActionFeedback {
        guard count > 0 else {
            return GatewayAccountActionFeedback(tone: .success, message: "No active sticky sessions for \(identity)")
        }
        let noun = count == 1 ? "sticky session" : "sticky sessions"
        return GatewayAccountActionFeedback(tone: .success, message: "Cleared \(count) \(noun) for \(identity)")
    }

    static func failure(
        _ action: GatewaySettingsAccountAction, identity: String, error: Error
    ) -> GatewayAccountActionFeedback {
        let lead = switch action {
        case .verify: "Couldn’t verify \(identity)."
        case .resetCooldown: "Couldn’t reset the cooldown for \(identity)."
        case .clearStickySessions: "Couldn’t clear sticky sessions for \(identity)."
        }
        let detail = (error as? GatewayError)?.localizedDescription ?? genericFailure
        return GatewayAccountActionFeedback(tone: .failure, message: "\(lead) \(detail)")
    }
}

struct GatewaySignInPresentation {
    let provider: String
    var session: GatewayOAuthSession?
    var cancelling = false
    var finalizing = false

    var title: String {
        if cancelling { return "Cancelling \(provider) sign-in…" }
        if finalizing { return "Finishing \(provider) sign-in…" }
        return "Signing in to \(provider)…"
    }
}

extension GatewayViewModel {
    @objc func addGatewayAccount(_ sender: NSMenuItem) {
        guard let provider = sender.representedObject as? GatewayOAuthProvider else { return }
        beginSignIn(provider: provider)
    }

    func beginSignIn(provider: GatewayOAuthProvider, presentUI: Bool = true) {
        guard canEditRouting else { return }
        guard signInTask == nil else { return }
        updateSignIn(GatewaySignInPresentation(provider: provider.name))
        if presentUI { showGatewaySignIn() }
        signInTask = Task { [weak self, actions] in
            guard let self else { return }
            defer {
                self.signInWindow?.orderOut(nil)
                self.signInWindow = nil
                self.updateSignIn(nil)
                self.signInTask = nil
            }
            var shouldRefreshAccounts = true
            do {
                let management = try await actions.accountManagement()
                try Task.checkCancellation()
                let isCodex = provider.id.lowercased() == "codex"
                let previousCodexNames: Set<String>
                if isCodex {
                    previousCodexNames = await self.onCodexSignInWillStart?() ?? []
                    try Task.checkCancellation()
                } else {
                    previousCodexNames = []
                }
                // Keep the POST alive long enough to get its state if Cancel is pressed during startup.
                let session = try await Task.detached { try await management.startOAuth(provider) }.value
                if Task.isCancelled {
                    _ = await Task.detached { try? await management.cancelOAuth(session) }.value
                    shouldRefreshAccounts = false
                    return
                }
                updateSignIn(GatewaySignInPresentation(provider: provider.name, session: session))
                if session.presentation == .browser { await actions.openURL(session.url) }
                try await management.waitForOAuth(session)
                try Task.checkCancellation()
                updateSignIn(GatewaySignInPresentation(provider: provider.name, session: session, finalizing: true))
                if isCodex {
                    await self.onCodexSignInCompleted?(previousCodexNames)
                }
            } catch is CancellationError {
                shouldRefreshAccounts = false
            } catch {
                if !Task.isCancelled && presentUI {
                    signInWindow?.orderOut(nil)
                    showGatewayError(error, title: "Couldn’t sign in to \(provider.name)")
                }
            }
            if shouldRefreshAccounts && !Task.isCancelled && self.canEditRouting {
                await actions.refreshAccounts()
            }
        }
    }

    @objc func showGatewaySignIn() {
        guard signIn != nil else { return }
        if signInWindow == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 410, height: 170),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            panel.title = "Gateway Sign-in"
            panel.contentView = NSHostingView(rootView: GatewaySignInView(model: self))
            panel.isReleasedWhenClosed = false
            panel.center()
            signInWindow = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        signInWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func cancelGatewaySignIn() {
        guard var signIn, !signIn.cancelling, !signIn.finalizing else { return }
        signIn.cancelling = true
        updateSignIn(signIn)
        signInTask?.cancel()
    }

    func cancelSignInForLifecycle() {
        if var signIn, !signIn.cancelling {
            signIn.cancelling = true
            updateSignIn(signIn)
        }
        signInTask?.cancel()
    }

    @objc func manageGatewayAccount(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? GatewayMenuAccountCommand else { return }
        perform(command)
    }

    /// Runs one account command; `confirmRemoval` defaults to the modal alert used by the menu.
    func perform(_ command: GatewayMenuAccountCommand, confirmRemoval: ((String) -> Bool)? = nil) {
        if case .setDisabled(let disabled) = command.action {
            // Settings uses the same app-wide mutation and quit tracking as the menu.
            if let delegate = NSApp?.delegate as? AppDelegate,
               delegate.setGatewayAccountDisabledFromSettings(disabled, for: command.account, model: self) {
                return
            }
            Task { [weak self] in
                guard let self else { return }
                if let error = await self.disableGatewayAccountRestoringPinIfNeeded(disabled, for: command.account),
                   !Task.isCancelled, !self.isTerminating {
                    self.showGatewayError(error, title: "Couldn’t manage gateway account")
                }
            }
            return
        }
        guard canEditRouting else { return }
        guard credentialTask == nil else { return }
        let identity = GatewayAccountListPresentation.identity(command.account)
        updateAccountActionFeedback(nil)
        updateAccountOperationSummary(command.action.operationSummary(for: identity))
        credentialTask = Task { [weak self, actions] in
            guard let self else { return }
            defer {
                self.credentialTask = nil
                self.updateAccountOperationSummary(nil)
            }
            do {
                try await command.run(confirmRemoval: confirmRemoval ?? confirmGatewayRemoval) { action, account in
                    try Task.checkCancellation()
                    switch action {
                    case .setDisabled: return // Handled by the tracked routing transaction above.
                    case .setPriority:
                        guard let priority = requestGatewayPriority() else { return }
                        try Task.checkCancellation()
                        try await actions.setPriority(priority, account)
                    case .refresh: try await actions.refreshCredential(account)
                    case .remove:
                        try await actions.removeAccount(account)
                        self.onAccountRemoved?(account)
                    }
                    guard !Task.isCancelled else { return }
                    await actions.refreshAccounts()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await actions.refreshAccounts()
                guard !Task.isCancelled else { return }
                showGatewayError(error, title: "Couldn’t manage gateway account")
            }
        }
    }

    /// Runs one Settings-only maintenance action and reports a sanitized result line.
    func perform(_ action: GatewaySettingsAccountAction, on account: GatewayAccount) {
        guard canEditRouting, credentialTask == nil else { return }
        let identity = GatewayAccountListPresentation.identity(account)
        if let reason = action.unavailableReason(for: account) {
            updateAccountActionFeedback(GatewayAccountActionFeedback(tone: .failure, message: reason))
            return
        }
        updateAccountActionFeedback(nil)
        updateAccountOperationSummary(action.operationSummary(for: identity))
        credentialTask = Task { [weak self, actions] in
            guard let self else { return }
            defer {
                self.credentialTask = nil
                self.updateAccountOperationSummary(nil)
            }
            var feedback: GatewayAccountActionFeedback?
            do {
                try Task.checkCancellation()
                switch action {
                case .verify:
                    let result = try await actions.verifyAccount(account)
                    feedback = GatewayAccountActionPresentation.verification(result, identity: identity)
                case .resetCooldown:
                    try await actions.resetCooldown(account)
                    feedback = GatewayAccountActionPresentation.cooldownReset(identity: identity)
                case .clearStickySessions:
                    let removed = try await actions.clearSessionAffinity(account)
                    feedback = GatewayAccountActionPresentation.stickySessionsCleared(removed, identity: identity)
                }
            } catch is CancellationError {
                feedback = nil
            } catch {
                feedback = GatewayAccountActionPresentation.failure(action, identity: identity, error: error)
            }
            guard !Task.isCancelled else { return }
            await actions.refreshAccounts()
            guard !Task.isCancelled, let feedback else { return }
            updateAccountActionFeedback(feedback)
        }
    }

    func dismissAccountActionFeedback() {
        updateAccountActionFeedback(nil)
    }

    /// Applies priority and weight edits from Settings; returns a user-facing error or nil on success.
    func updateGatewayAccountRouting(_ account: GatewayAccount, priority: Int, weight: Int) async -> String? {
        let identity = GatewayAccountListPresentation.identity(account)
        return await performGatewayRoutingUpdate("Saving priority and weight for \(identity)…", account: account) { actions in
            if priority != (account.priority ?? 0) {
                try Task.checkCancellation()
                try await actions.setPriority(priority, account)
            }
            if weight != (account.weight ?? 1) {
                try Task.checkCancellation()
                try await actions.setWeight(weight, account)
            }
        }
    }

    func applyGatewayProviderRanking(_ orderedAccounts: [GatewayAccount]) async -> String? {
        await applyGatewayGroupMutation("Saving gateway account ranking…", disable: [], enable: [], rankedAccounts: orderedAccounts)
    }

    func applyGatewayProviderPinToggle(
        providerID: String,
        memberKey: String,
        existingRecord: GatewayProviderPinRecord?,
        fetchLiveSnapshot: (@MainActor () async -> GatewaySnapshot?)? = nil,
        onCommitStore: @escaping @MainActor @Sendable (GatewayProviderPinRecord?) async -> Bool
    ) async -> Result<GatewayProviderPinToggleResult, GatewayProviderPinError> {
        if let gatewayEditLockReason { return .failure(.init(message: gatewayEditLockReason)) }
        guard credentialTask == nil else {
            return .failure(.init(message: "Another account change is still running."))
        }
        guard snapshot.status == .reachable else {
            return .failure(.init(message: "The embedded gateway is unreachable."))
        }
        let liveSnapshot = await readAuthoritativeAccountSnapshot(fetchLiveSnapshot: fetchLiveSnapshot)
        guard !Task.isCancelled else { return .failure(.init(message: "The account update was cancelled.")) }
        guard let liveSnapshot, liveSnapshot.status == .reachable else {
            return .failure(.init(message: "The embedded gateway is unreachable."))
        }
        let provider = GatewayProviderPinStore.normalizeProviderID(providerID)
        let providerAccounts = liveSnapshot.accounts.filter {
            GatewayProviderPinStore.normalizeProviderID($0.provider) == provider
        }
        let enabledAccounts = providerAccounts.filter { $0.disabled != true }
        guard let target = enabledAccounts.first(where: { $0.stableGroupKey == memberKey && $0.canManage }) else {
            return .failure(.init(message: "That account is no longer available to pin."))
        }

        var verificationStore = GatewayProviderPinStore(url: nil)
        if let existingRecord {
            verificationStore.setRecord(existingRecord, forProvider: provider)
        }
        let verifiedKey = verificationStore.verifiedPinnedMemberKey(forProvider: provider, in: providerAccounts)
        let targetLivePriority = max(0, target.priority ?? 0)
        var expectedPriorities = [target.stableGroupKey: targetLivePriority]
        var writes: [GatewayProviderWrite] = []
        let recordToSave: GatewayProviderPinRecord?
        let accountsToClear: [GatewayAccount]
        let result: GatewayProviderPinToggleResult
        if let existingRecord, verifiedKey == memberKey {
            writes.append(.priority(target, new: existingRecord.previousPriority, original: targetLivePriority))
            recordToSave = nil
            accountsToClear = [target]
            result = .unpinned(providerID: provider, memberKey: memberKey, restoredPriority: existingRecord.previousPriority)
        } else {
            let oldPinned: GatewayAccount?
            if let existingRecord, existingRecord.memberKey != memberKey,
               let candidate = providerAccounts.first(where: {
                   $0.stableGroupKey == existingRecord.memberKey && $0.canManage
               }) {
                let candidatePriority = max(0, candidate.priority ?? 0)
                let carriesBoost = verifiedKey == existingRecord.memberKey
                    || (candidatePriority == existingRecord.pinnedPriority && candidatePriority != existingRecord.previousPriority)
                oldPinned = carriesBoost ? candidate : nil
            } else {
                oldPinned = nil
            }
            let replacedRecord = oldPinned == nil ? nil : existingRecord
            guard let pinnedPriority = GatewayProviderPinStore.nextPinnedPriority(
                for: target, in: providerAccounts, replacing: replacedRecord
            ) else {
                return .failure(.init(message: "Couldn’t assign a priority above the other enabled accounts."))
            }
            let previousPriority = if let existingRecord, existingRecord.memberKey == memberKey {
                existingRecord.previousPriority
            } else {
                targetLivePriority
            }
            if let oldPinned, let replacedRecord {
                let oldLivePriority = max(0, oldPinned.priority ?? 0)
                expectedPriorities[oldPinned.stableGroupKey] = oldLivePriority
                writes.append(.priority(oldPinned, new: replacedRecord.previousPriority, original: oldLivePriority))
            }
            writes.append(.priority(target, new: pinnedPriority, original: targetLivePriority))
            recordToSave = GatewayProviderPinRecord(
                memberKey: memberKey, previousPriority: previousPriority, pinnedPriority: pinnedPriority
            )
            accountsToClear = enabledAccounts.filter { $0.stableGroupKey != memberKey }
            result = .pinned(providerID: provider, memberKey: memberKey, pinnedPriority: pinnedPriority)
        }

        let recovery = GatewayProviderPriorityRecovery(
            providerID: provider, expectedPriorities: expectedPriorities, expectedPin: .rollback(existingRecord)
        )
        if let failure = await performGatewayProviderMutation(
            "Updating gateway account pin…", recovery: recovery, writes: writes,
            clearAffinityFor: accountsToClear, commit: { await onCommitStore(recordToSave) }
        ) {
            return .failure(failure)
        }
        return .success(result)
    }

    private func performGatewayProviderMutation(
        _ summary: String,
        recovery: GatewayProviderPriorityRecovery,
        writes: [GatewayProviderWrite],
        clearAffinityFor accounts: [GatewayAccount] = [],
        commit: (@MainActor @Sendable () async -> Bool)? = nil
    ) async -> GatewayProviderPinError? {
        let failure = await performGatewayRoutingUpdateReportingRollback(summary, refreshAfterCancellation: true) { [weak self] actions in
            var rollbackWrites: [GatewayProviderWrite] = []
            var requiresRecovery = false
            do {
                for write in writes {
                    try Task.checkCancellation()
                    do {
                        try await write.apply(using: actions)
                    } catch {
                        let gatewayError = error as? GatewayError
                        // A cancelled or lost response can leave the write applied.
                        if error is CancellationError || gatewayError == .unavailable || gatewayError == .invalidResponse {
                            rollbackWrites.append(write)
                        }
                        switch gatewayError {
                        case .accountNotFound, .accountConflict, .managementKeyRejected, .managementAccessDenied,
                             .invalidManagementKey, .invalidEndpoint, .unsupported:
                            break
                        default:
                            requiresRecovery = true
                        }
                        throw error
                    }
                    requiresRecovery = true
                    rollbackWrites.append(write)
                }
                if let commit {
                    try Task.checkCancellation()
                    requiresRecovery = true
                    guard await commit() else {
                        throw GatewayProviderPinError(message: "Couldn’t save the gateway account pin.")
                    }
                }
            } catch {
                let rollbackFailed = await Task.detached { [rollbackWrites] in
                    var failed = false
                    for write in rollbackWrites.reversed() {
                        do {
                            try await write.apply(using: actions, restoring: true)
                        } catch {
                            failed = true
                        }
                    }
                    return failed
                }.value
                let message = if let error = error as? GatewayProviderPinError {
                    error.message
                } else if error is CancellationError {
                    "The account update was cancelled."
                } else {
                    (error as? GatewayError)?.localizedDescription ?? GatewayAccountActionPresentation.genericFailure
                }
                throw GatewayProviderPinError(
                    message: message, rollbackFailed: rollbackFailed, recovery: requiresRecovery ? recovery : nil
                )
            }
            await Self.clearGatewayPinAffinity(for: accounts, using: actions) { [weak self] in
                self?.isTerminating ?? true
            }
        }
        guard let failure else { return nil }
        return .init(message: failure.message, rollbackFailed: failure.rollbackFailed, recovery: failure.recovery)
    }

    private nonisolated static func clearGatewayPinAffinity(
        for accounts: [GatewayAccount], using actions: GatewayViewModelActions,
        isTerminating: @escaping @MainActor @Sendable () -> Bool
    ) async {
        guard !accounts.isEmpty, !Task.isCancelled else { return }
        let (completion, finish) = AsyncStream<Void>.makeStream()
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(1_500)
        let cleanup = Task.detached {
            defer { finish.finish() }
            for account in accounts {
                guard !Task.isCancelled, clock.now < deadline, !(await isTerminating()), !Task.isCancelled else { return }
                _ = try? await actions.clearSessionAffinity(account)
            }
        }
        let timeout = Task.detached {
            try? await clock.sleep(until: deadline, tolerance: .zero)
            finish.finish()
        }
        defer {
            cleanup.cancel()
            timeout.cancel()
        }
        await withTaskCancellationHandler {
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
        } onCancel: {
            cleanup.cancel()
            finish.finish()
        }
    }

    func applyGatewayGroupRoutingChanges(disable: [GatewayAccount], enable: [GatewayAccount]) async -> String? {
        await applyGatewayGroupMutation("Updating gateway account group routing…", disable: disable, enable: enable, rankedAccounts: [])
    }

    func applyGatewayGroupMutation(
        disable: [GatewayAccount],
        enable: [GatewayAccount],
        rankedAccounts: [GatewayAccount],
        commit: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> String? {
        await applyGatewayGroupMutation(
            "Updating gateway account group routing…",
            disable: disable,
            enable: enable,
            rankedAccounts: rankedAccounts,
            commit: commit
        )
    }

    private struct GatewayRoutingRollbackError: Error {
        let cause: any Error
    }

    private struct GatewayGroupMetadataCommitError: LocalizedError {
        var errorDescription: String? { "Couldn’t save account group changes." }
    }

    private func applyGatewayGroupMutation(
        _ summary: String,
        disable: [GatewayAccount],
        enable: [GatewayAccount],
        rankedAccounts: [GatewayAccount],
        commit: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> String? {
        await performGatewayRoutingUpdate(summary, refreshAfterCancellation: true) { actions in
            var disabledApplied: [GatewayAccount] = []
            var enabledApplied: [GatewayAccount] = []
            var priorityApplied: [(account: GatewayAccount, previousPriority: Int)] = []
            var attemptedDisable: GatewayAccount?
            var attemptedEnable: GatewayAccount?
            var attemptedPriority: (account: GatewayAccount, previousPriority: Int)?
            do {
                for account in disable where account.canManage && account.disabled != true {
                    try Task.checkCancellation()
                    attemptedDisable = account
                    try await actions.setDisabled(true, account)
                    attemptedDisable = nil
                    disabledApplied.append(account)
                }
                for account in enable where account.canManage && account.disabled != false {
                    try Task.checkCancellation()
                    attemptedEnable = account
                    try await actions.setDisabled(false, account)
                    attemptedEnable = nil
                    enabledApplied.append(account)
                }
                let managedAccounts = rankedAccounts.filter(\.canManage)
                for (index, account) in managedAccounts.enumerated() {
                    let priority = managedAccounts.count - index
                    let previousPriority = account.priority ?? 0
                    guard previousPriority != priority else { continue }
                    try Task.checkCancellation()
                    attemptedPriority = (account, previousPriority)
                    try await actions.setPriority(priority, account)
                    attemptedPriority = nil
                    priorityApplied.append((account, previousPriority))
                }
                if let commit {
                    try Task.checkCancellation()
                    let saved = await MainActor.run { commit() }
                    guard saved else { throw GatewayGroupMetadataCommitError() }
                }
            } catch {
                // Restore confirmed and in-flight attempted writes in reverse order even if
                // the original task was cancelled or a response was lost after taking effect.
                let prioritiesToRestore = priorityApplied + (attemptedPriority.map { [$0] } ?? [])
                let enablesToRestore = enabledApplied + (attemptedEnable.map { [$0] } ?? [])
                let disablesToRestore = disabledApplied + (attemptedDisable.map { [$0] } ?? [])
                let rollbackFailed = await Task.detached { [prioritiesToRestore, enablesToRestore, disablesToRestore] in
                    var failed = false
                    for (account, previousPriority) in prioritiesToRestore.reversed() {
                        do {
                            try await actions.setPriority(previousPriority, account)
                        } catch {
                            failed = true
                        }
                    }
                    for account in enablesToRestore.reversed() {
                        do {
                            try await actions.setDisabled(true, account)
                        } catch {
                            failed = true
                        }
                    }
                    for account in disablesToRestore.reversed() {
                        do {
                            try await actions.setDisabled(false, account)
                        } catch {
                            failed = true
                        }
                    }
                    return failed
                }.value
                if rollbackFailed {
                    throw GatewayRoutingRollbackError(cause: error)
                }
                throw error
            }
        }
    }

    func disableGatewayAccountRestoringPinIfNeeded(
        _ disabled: Bool, for account: GatewayAccount, pinStore: GatewayProviderPinStore? = nil,
        fetchLiveSnapshot: (@MainActor () async -> GatewaySnapshot?)? = nil
    ) async -> GatewayProviderPinError? {
        if let gatewayEditLockReason { return .init(message: gatewayEditLockReason) }
        guard account.canManage else { return .init(message: GatewayAccountListPresentation.unmanagedHelp) }
        guard credentialTask == nil else { return .init(message: "Another account change is still running.") }
        guard snapshot.status == .reachable else { return .init(message: "The embedded gateway is unreachable.") }
        let liveSnapshot = await readAuthoritativeAccountSnapshot(fetchLiveSnapshot: fetchLiveSnapshot)
        guard !Task.isCancelled else { return .init(message: "The account update was cancelled.") }
        guard let liveSnapshot, liveSnapshot.status == .reachable else {
            return .init(message: "The embedded gateway is unreachable.")
        }

        let provider = GatewayProviderPinStore.normalizeProviderID(account.provider)
        let store: GatewayProviderPinStore
        let checksPin = disabled && provider != "codex"
        if checksPin {
            let loaded: GatewayProviderPinStore?
            if let pinStore {
                loaded = await pinStore.reloaded()
            } else {
                loaded = await Task.detached {
                    var store = GatewayProviderPinStore()
                    return store.reload() ? store : nil
                }.value
            }
            guard let loaded else { return .init(message: "Couldn’t read the gateway account pins.") }
            store = loaded
        } else {
            store = GatewayProviderPinStore(url: nil)
        }

        let providerAccounts = liveSnapshot.accounts.filter {
            GatewayProviderPinStore.normalizeProviderID($0.provider) == provider
        }
        let memberKey = account.stableGroupKey
        guard let live = providerAccounts.first(where: { $0.stableGroupKey == memberKey && $0.canManage }) else {
            return .init(message: "That account is no longer available to update.")
        }
        let existingRecord = store.record(forProvider: provider)
        let livePriority = max(0, live.priority ?? 0)
        let wasDisabled = live.disabled == true
        var writes: [GatewayProviderWrite] = []
        var commit: (@MainActor @Sendable () async -> Bool)?
        if disabled, let existingRecord, existingRecord.memberKey == memberKey {
            let stillCarriesPinPriority = livePriority == existingRecord.pinnedPriority
            let isVerifiedPin = store.verifiedPinnedMemberKey(forProvider: provider, in: providerAccounts) == memberKey
            if existingRecord.previousPriority != livePriority, stillCarriesPinPriority || isVerifiedPin {
                writes.append(.priority(live, new: existingRecord.previousPriority, original: livePriority))
            }
            commit = {
                await Task.detached {
                    var updated = store
                    return updated.replaceRecord(forProvider: provider, expected: existingRecord, with: nil)
                }.value
            }
        }
        if wasDisabled != disabled {
            writes.append(.disabled(live, new: disabled, original: wasDisabled))
        }
        let recovery = GatewayProviderPriorityRecovery(
            providerID: provider, expectedPriorities: [memberKey: livePriority],
            expectedDisabled: [memberKey: wasDisabled], expectedPin: checksPin ? .rollback(existingRecord) : .any
        )
        let identity = GatewayAccountListPresentation.identity(live)
        let summary = GatewayMenuAccountAction.setDisabled(disabled).operationSummary(for: identity)
        return await performGatewayProviderMutation(summary, recovery: recovery, writes: writes, commit: commit)
    }

    private func readAuthoritativeAccountSnapshot(
        fetchLiveSnapshot: (@MainActor () async -> GatewaySnapshot?)?
    ) async -> GatewaySnapshot? {
        guard !Task.isCancelled else { return nil }
        if let fetchLiveSnapshot { return await fetchLiveSnapshot() }
        guard await actions.refreshAccountsAuthoritatively() else { return nil }
        // The supervisor publishes before the view model receives its update stream.
        return await supervisor.runtime.connection
    }

    private func performGatewayRoutingUpdate(
        _ summary: String,
        account: GatewayAccount? = nil,
        refreshAfterCancellation: Bool = false,
        update: @escaping @Sendable (GatewayViewModelActions) async throws -> Void
    ) async -> String? {
        await performGatewayRoutingUpdateReportingRollback(
            summary, account: account, refreshAfterCancellation: refreshAfterCancellation, update: update
        )?.message
    }

    private func performGatewayRoutingUpdateReportingRollback(
        _ summary: String,
        account: GatewayAccount? = nil,
        refreshAfterCancellation: Bool = false,
        update: @escaping @Sendable (GatewayViewModelActions) async throws -> Void
    ) async -> (message: String, rollbackFailed: Bool, recovery: GatewayProviderPriorityRecovery?)? {
        if let gatewayEditLockReason { return (gatewayEditLockReason, false, nil) }
        if let account, !account.canManage { return (GatewayAccountListPresentation.unmanagedHelp, false, nil) }
        guard credentialTask == nil else { return ("Another account change is still running.", false, nil) }
        guard !Task.isCancelled else { return ("The account update was cancelled.", false, nil) }
        updateAccountOperationSummary(summary)
        let work = Task { [actions] () -> (writesCommitted: Bool, failure: (any Error)?) in
            var writesCommitted = false
            var failure: (any Error)?
            do {
                try Task.checkCancellation()
                try await update(actions)
                writesCommitted = true
            } catch {
                failure = error
            }
            if Task.isCancelled {
                if refreshAfterCancellation {
                    await Task.detached { await actions.refreshAccounts() }.value
                }
            } else {
                await actions.refreshAccounts()
            }
            return (writesCommitted, failure)
        }
        let tracked = Task {
            await withTaskCancellationHandler {
                _ = await work.value
            } onCancel: {
                work.cancel()
            }
        }
        credentialTask = tracked
        defer {
            if credentialTask == tracked {
                credentialTask = nil
                updateAccountOperationSummary(nil)
            }
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        if result.writesCommitted { return nil }

        let rollbackError = result.failure as? GatewayRoutingRollbackError
        let cause = rollbackError?.cause ?? result.failure
        let pinError = cause as? GatewayProviderPinError
        var message: String
        if let commitError = cause as? GatewayGroupMetadataCommitError {
            message = commitError.localizedDescription
        } else if let pinError {
            message = pinError.message
        } else if work.isCancelled || cause is CancellationError {
            message = gatewayEditLockReason ?? "The account update was cancelled."
        } else {
            message = (cause as? GatewayError)?.localizedDescription ?? GatewayAccountActionPresentation.genericFailure
        }
        let rollbackFailed = rollbackError != nil || pinError?.rollbackFailed == true
        if rollbackFailed {
            message += " Some changes could not be rolled back; refresh accounts to verify state."
        }
        return (message, rollbackFailed, pinError?.recovery)
    }

    func refreshGatewayAccounts() {
        Task { [actions] in await actions.refreshAccounts() }
    }

    func refreshGatewayAccountsAuthoritatively() async -> Bool {
        await actions.refreshAccountsAuthoritatively()
    }

    private func requestGatewayPriority() -> Int? {
        let alert = NSAlert()
        alert.messageText = "Set gateway account priority"
        alert.informativeText = "CLIProxyAPI tries higher priorities first."
        let field = NSTextField(string: "0")
        field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Set Priority")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        guard let priority = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              priority >= 0 else {
            let invalid = NSAlert()
            invalid.messageText = "Enter a nonnegative whole number."
            invalid.runModal()
            return nil
        }
        return priority
    }

    private func confirmGatewayRemoval(_ identity: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Remove gateway account?"
        alert.informativeText = "Remove \(identity) from the embedded gateway."
        alert.alertStyle = .warning
        let remove = alert.addButton(withTitle: "Remove Account")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showGatewayError(_ error: Error, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = (error as? GatewayError)?.localizedDescription ?? "The gateway request failed."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private struct GatewaySignInView: View {
    @ObservedObject var model: GatewayViewModel

    var body: some View {
        if let signIn = model.signIn {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(signIn.title).font(.headline)
                }
                if signIn.finalizing && !signIn.cancelling {
                    Text("Finishing sign-in and syncing accounts…")
                } else if let session = signIn.session, !signIn.cancelling {
                    if case .device(let code) = session.presentation {
                        Text("Open the verification page and follow the provider’s instructions.")
                        if let code {
                            Text(code).font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                                .accessibilityLabel("Device code \(code)")
                        }
                        Button("Open Verification Page") { NSWorkspace.shared.open(session.url) }
                    } else {
                        Text("Finish signing in in your browser.")
                        Button("Open Browser") { NSWorkspace.shared.open(session.url) }
                    }
                } else if !signIn.cancelling {
                    Text("Waiting for the gateway to start sign-in.")
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: model.cancelGatewaySignIn)
                        .keyboardShortcut(.cancelAction)
                        .disabled(signIn.cancelling || signIn.finalizing)
                }
            }
            .padding(20)
            .frame(width: 410)
        }
    }
}
