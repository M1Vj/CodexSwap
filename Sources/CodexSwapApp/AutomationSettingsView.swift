import SwiftUI
import SwapKit

struct QuotaResetsSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel

    var body: some View {
        Form {
            SettingsSection(title: "Quota Windows") {
                Toggle("Automatically Warm Allowed Accounts", isOn: automaticWarmupBinding)
                    .disabled(model.snapshot.warmupInProgress)
                Text("Sends one small real request per allowed and eligible account when a new five-hour cycle is observed. Protected accounts are always skipped.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Warm Accounts with Routing Paused", isOn: warmDisabledRoutingAccountsBinding)
                    .disabled(model.snapshot.warmupInProgress)
                Text("Allows automatic and manual warm-up to start five-hour cycles on paused accounts that aren’t protected below. Paused accounts remain excluded from normal routing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !warmupAccountRows.isEmpty {
                    Text("Quota warm-up access")
                        .font(.callout.weight(.semibold))
                    ForEach(warmupAccountRows) { row in
                        WarmupAccountAccessRow(
                            account: row.account,
                            isAllowed: warmupAllowedBinding(row.account),
                            warmsWhenRoutingPaused: model.settings.warmDisabledRoutingAccounts
                        )
                    }
                }
                Button(model.snapshot.warmupInProgress ? "Warming Accounts…" : "Warm Allowed Accounts Now…") {
                    model.actions.warmAllAccounts()
                }
                .disabled(model.snapshot.warmupInProgress)
                if let summary = model.snapshot.warmupSummary {
                    Text("Last run: \(summary.statusText)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text("Reset-credit availability and earliest expiry are shown per account in Accounts.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            SettingsSection(title: "Automatic Resets") {
                Toggle("Automatically use reset credits when exhausted", isOn: automaticResetBinding)
                Text("Per-account protection in Accounts prevents automatic resets only; manual reset remains available.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Automatically use reset credits before expiry", isOn: automaticExpiryResetBinding)
                Text("Automatically redeems available reset credits ~5 minutes before they expire, provided the account has active usage that can benefit.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                LabeledContent("Interactive exhaustion") {
                    Button("Retries & Cooldown…") {
                        gateway.requestedGatewayTab = .routing
                        model.requestedPane = .gateway
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Open Gateway routing retries and cooldown")
                }
                Text("The embedded gateway fails over interactive 429s using its Retries & Cooldown policy.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            SettingsSection(title: "Notifications") {
                Toggle("When CodexSwap switches accounts", isOn: notifyOnRotateBinding)
                Toggle("When every account is exhausted", isOn: notifyOnExhaustedBinding)
                Toggle("When a quota window resets", isOn: notifyOnResetBinding)
                Toggle("When an account needs sign-in", isOn: notifyOnNeedsLoginBinding)
                Text("Sign-in reminders fire once per logged-out episode, not on every failed request.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var automaticWarmupBinding: Binding<Bool> {
        Binding(get: { model.settings.automaticallyWarmAccounts }, set: { value in model.actions.setAutomaticWarmup(value) })
    }

    private var warmDisabledRoutingAccountsBinding: Binding<Bool> {
        Binding(
            get: { model.settings.warmDisabledRoutingAccounts },
            set: { model.actions.setWarmDisabledRoutingAccounts($0) }
        )
    }

    private var automaticResetBinding: Binding<Bool> {
        Binding(get: { model.settings.automaticallyResetExhaustedAccounts }, set: { model.actions.setAutomaticReset($0) })
    }

    private var automaticExpiryResetBinding: Binding<Bool> {
        Binding(get: { model.settings.automaticallyResetExpiringCredits }, set: { model.actions.setAutomaticExpiryReset($0) })
    }

    private var warmupAccountRows: [WarmupAccountRow] {
        model.snapshot.accounts
            .filter { !$0.isArchived }
            .sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
            .map(WarmupAccountRow.init(account:))
    }

    private func warmupAllowed(_ account: Account) -> Bool {
        !model.settings.warmupExcludedAccounts.contains(account.id)
            && !model.settings.warmupExcludedAccounts.contains(account.alias)
            && (account.accountID.isEmpty || !model.settings.warmupExcludedAccounts.contains(account.accountID))
    }

    private func warmupAllowedBinding(_ account: Account) -> Binding<Bool> {
        Binding(
            get: { warmupAllowed(account) },
            set: { allowed in
                var excluded = model.settings.warmupExcludedAccounts
                if allowed {
                    excluded.removeAll { $0 == account.id || $0 == account.alias || (!account.accountID.isEmpty && $0 == account.accountID) }
                } else if !excluded.contains(account.id) {
                    excluded.append(account.id)
                }
                model.actions.setWarmupExcludedAccounts(excluded)
            }
        )
    }

    private var notifyOnRotateBinding: Binding<Bool> {
        Binding(get: { model.settings.notifyOnRotate }, set: { value in model.actions.setNotifyOnRotate(value) })
    }

    private var notifyOnExhaustedBinding: Binding<Bool> {
        Binding(get: { model.settings.notifyOnExhausted }, set: { value in model.actions.setNotifyOnExhausted(value) })
    }

    private var notifyOnResetBinding: Binding<Bool> {
        Binding(get: { model.settings.notifyOnWindowReset }, set: { value in model.actions.setNotifyOnWindowReset(value) })
    }

    private var notifyOnNeedsLoginBinding: Binding<Bool> {
        Binding(get: { model.settings.notifyOnNeedsLogin }, set: { value in model.actions.setNotifyOnNeedsLogin(value) })
    }

}

struct TaskBoardSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel

    var body: some View {
        Form {
            SettingsSection(title: "Task Automation") {
                if let reason = model.taskRunBlockReason {
                    TintedStatusLabel(reason, systemImage: "info.circle", tint: .accentColor, font: .callout)
                }
                Group {
                    Toggle("Automation", isOn: automationEnabledBinding)
                    Toggle("Notify on task events", isOn: notifyOnTaskEventsBinding)
                    Toggle("May consume banked window", isOn: consumeBankedBinding)
                    Stepper("Maximum concurrent tasks: \(model.settings.automationMaxConcurrent)", value: maxConcurrentBinding, in: 1...4)
                    Picker("When Task Board accounts are exhausted", selection: taskBoardPolicyBinding) {
                        ExhaustionPolicyChoices()
                    }
                }
                .disabled(model.taskRunBlockReason != nil)
            }

            SettingsSection(title: "Allowed Accounts") {
                if model.snapshot.accounts.isEmpty {
                    Text("No accounts available for Task Board automation.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.snapshot.accounts.sorted { $0.alias < $1.alias }) { account in
                        Toggle(account.email.isEmpty ? account.alias : account.email, isOn: automationAccountBinding(account.alias))
                    }
                    .disabled(model.taskRunBlockReason != nil)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var automationEnabledBinding: Binding<Bool> {
        Binding(get: { model.settings.automationEnabled }, set: { model.actions.setAutomationEnabled($0) })
    }

    private var notifyOnTaskEventsBinding: Binding<Bool> {
        Binding(get: { model.settings.notifyOnTaskEvents }, set: { model.actions.setNotifyOnTaskEvents($0) })
    }

    private var consumeBankedBinding: Binding<Bool> {
        Binding(get: { model.settings.automationConsumeBankedWindow }, set: { model.actions.setAutomationConsumeBankedWindow($0) })
    }

    private var maxConcurrentBinding: Binding<Int> {
        Binding(get: { model.settings.automationMaxConcurrent }, set: { model.actions.setAutomationMaxConcurrent($0) })
    }

    private var taskBoardPolicyBinding: Binding<QuotaExhaustionPolicy> {
        Binding(get: { model.settings.taskBoardExhaustionPolicy }, set: { model.actions.setTaskBoardExhaustionPolicy($0) })
    }

    private func automationAccountBinding(_ alias: String) -> Binding<Bool> {
        Binding(
            get: { model.settings.automationAccounts.contains(alias) },
            set: { allowed in
                var aliases = Set(model.settings.automationAccounts)
                if allowed { aliases.insert(alias) } else { aliases.remove(alias) }
                model.actions.setAutomationAccounts(aliases.sorted())
            }
        )
    }
}

private struct ExhaustionPolicyChoices: View {
    var body: some View {
        Text("Use reset on current account first").tag(QuotaExhaustionPolicy.resetCurrentFirst)
        Text("Switch account first").tag(QuotaExhaustionPolicy.switchFirst)
        Text("Stop and notify").tag(QuotaExhaustionPolicy.stopAndNotify)
    }
}

private struct WarmupAccountRow: Identifiable {
    let account: Account
    var id: String { account.alias }
}

enum WarmupAccountAccessPresentation: Equatable {
    case protected
    case archived
    case allowed
    case routingPausedWillWarm
    case routingPausedSkipped

    init(isAllowed: Bool, isArchived: Bool = false, routingEnabled: Bool, warmsWhenRoutingPaused: Bool) {
        if !isAllowed {
            self = .protected
        } else if isArchived {
            self = .archived
        } else if routingEnabled {
            self = .allowed
        } else {
            self = warmsWhenRoutingPaused ? .routingPausedWillWarm : .routingPausedSkipped
        }
    }

    var statusText: String {
        switch self {
        case .protected: "Protected — no warm-up requests"
        case .archived: "Archived — skipped"
        case .allowed: "Allowed"
        case .routingPausedWillWarm: "Routing paused · warm-up allowed"
        case .routingPausedSkipped: "Routing paused · skipped (turn on paused warm-up above)"
        }
    }

    var accessibilityStatusText: String {
        switch self {
        case .protected: "Protected, no warm-up requests"
        case .archived: "Archived, skipped"
        case .allowed: "Allowed"
        case .routingPausedWillWarm: "Routing paused, warm-up allowed"
        case .routingPausedSkipped: "Routing paused, skipped, turn on paused warm-up above"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .protected: "Protected. No warm-up requests are sent."
        case .archived: "Archived. Warm-up requests are never sent."
        case .allowed: "Allowed."
        case .routingPausedWillWarm: "Routing paused. Eligible for warm-up."
        case .routingPausedSkipped: "Routing paused. Skipped. Turn on Warm Accounts with Routing Paused above to include it."
        }
    }
}

struct WarmupConfirmationCopy: Equatable {
    let title: String
    let message: String
    let button: String

    private static let pausedAccountsNote = " Accounts with routing paused that aren’t protected will also be warmed and stay excluded from normal routing."

    static func automatic(warmDisabledRoutingAccounts: Bool) -> WarmupConfirmationCopy {
        WarmupConfirmationCopy(
            title: "Automatically warm allowed accounts?",
            message: "CodexSwap will send one small, real Codex request per allowed and eligible account when a new 5-hour cycle is available. Protected accounts are never warmed."
                + (warmDisabledRoutingAccounts ? pausedAccountsNote : "")
                + " This consumes a small amount of quota. OpenAI does not guarantee that one request starts every displayed quota window.",
            button: "Enable Automatic Warm-up"
        )
    }

    static func manual(warmDisabledRoutingAccounts: Bool) -> WarmupConfirmationCopy {
        WarmupConfirmationCopy(
            title: "Warm all allowed accounts now?",
            message: "This forces one small, real Codex request through each allowed and eligible account, even if it was already warmed during the current cycle. Protected accounts are never warmed."
                + (warmDisabledRoutingAccounts ? pausedAccountsNote : ""),
            button: "Warm Accounts"
        )
    }

    static let warmPausedWhileAutomaticEnabled = WarmupConfirmationCopy(
        title: "Warm accounts with routing paused?",
        message: "Automatic warm-up is already enabled, so allowed accounts with routing paused will begin receiving one small, real Codex warm-up request per new 5-hour cycle while remaining excluded from normal routing. Protected accounts are never warmed. This consumes a small amount of quota.",
        button: "Enable for Paused Accounts"
    )
}

private struct WarmupAccountAccessRow: View {
    let account: Account
    @Binding var isAllowed: Bool
    let warmsWhenRoutingPaused: Bool

    private var presentation: WarmupAccountAccessPresentation {
        WarmupAccountAccessPresentation(
            isAllowed: isAllowed,
            isArchived: account.isArchived,
            routingEnabled: account.routingEnabled,
            warmsWhenRoutingPaused: warmsWhenRoutingPaused
        )
    }

    var body: some View {
        Toggle(isOn: $isAllowed) {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.email.isEmpty ? account.alias : account.email)
                    .lineLimit(1)
                if presentation == .protected {
                    TintedStatusLabel(presentation.statusText, systemImage: "shield.fill", tint: .orange)
                } else {
                    Text(presentation.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel("Allow quota warm-up for \(account.alias), \(presentation.accessibilityStatusText)")
        .accessibilityHint(presentation.accessibilityHint)
    }
}
