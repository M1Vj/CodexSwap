import Foundation

public enum AccountResetCreditStatus: Sendable, Equatable {
    case loading
    case noCredit
    case available(count: Int, earliestExpiry: Date?)
    case unavailable
    case networkFailure
}

public enum SettingsItem: Sendable, Equatable {
    case routing, launchAtLogin
    case identityAndOwnership, activeAccount, accountRouting, priority, resetCreditStatus, manualReset, automaticResetProtection
    case quotaRefreshStatus, creditAvailability, automaticReset, interactiveExhaustionPolicy, notifications
    case automation, allowedAccounts, concurrency, bankedWindow, taskBoardExhaustionPolicy
    case proxyDiagnostics, terminalShim
}

public struct SettingsPaneDefinition: Sendable, Equatable {
    public let title: String
    public let items: [SettingsItem]
}

public enum SettingsInformationArchitecture {
    public static let general: [SettingsItem] = [.routing, .launchAtLogin]
    public static let accounts: [SettingsItem] = [.identityAndOwnership, .activeAccount, .accountRouting, .priority, .resetCreditStatus, .manualReset, .automaticResetProtection]
    public static let quotaAndResets: [SettingsItem] = [.quotaRefreshStatus, .creditAvailability, .automaticReset, .interactiveExhaustionPolicy, .notifications]
    public static let taskBoard: [SettingsItem] = [.automation, .allowedAccounts, .concurrency, .bankedWindow, .taskBoardExhaustionPolicy]
    public static let advanced: [SettingsItem] = [.proxyDiagnostics, .terminalShim]

    public static let panes = [
        SettingsPaneDefinition(title: "General", items: general),
        SettingsPaneDefinition(title: "Accounts", items: accounts),
        SettingsPaneDefinition(title: "Quota & Resets", items: quotaAndResets),
        SettingsPaneDefinition(title: "Task Board", items: taskBoard),
        SettingsPaneDefinition(title: "Advanced", items: advanced),
    ]
}

public enum AccountRoutingPresentation {
    public static func status(routingEnabled: Bool) -> String? {
        routingEnabled ? nil : "Routing Disabled"
    }

    public static func action(routingEnabled: Bool) -> String {
        routingEnabled ? "Disable Routing" : "Enable Routing"
    }

    public static func canMakeActive(routingEnabled: Bool) -> Bool { routingEnabled }

    /// Usage-cap pauses are distinct from a manual routing pause. A capped
    /// account is never activated by the regular Make Active/single-click
    /// path; the menu's explicit double-click action is the only post-cap
    /// manual override path.
    public static func canMakeActive(
        routingEnabled: Bool,
        usageLimitReached: Bool
    ) -> Bool {
        routingEnabled && !usageLimitReached
    }

    /// Compatibility overload for callers that also carry the sticky state.
    /// Sticky state is intentionally ignored here: it must not make the
    /// regular activation control available after a cap is reached.
    public static func canMakeActive(
        routingEnabled: Bool,
        usageLimitReached: Bool,
        stickyOverride: Bool
    ) -> Bool {
        _ = stickyOverride
        return canMakeActive(routingEnabled: routingEnabled, usageLimitReached: usageLimitReached)
    }
}

/// Fresh-snapshot decision used by activation entry points (settings and the
/// status-menu row). Keeping this pure makes the stale-menu race testable:
/// callers evaluate the account returned by the latest engine snapshot before
/// attempting a switch.
public enum AccountActivationGuard: Sendable, Equatable {
    case allowed
    case usageLimitReached
    case routingDisabled
    case unavailable

    public static func evaluate(account: Account?) -> Self {
        guard let account, !account.isArchived else { return .unavailable }
        if account.isUsageLimitReached { return .usageLimitReached }
        if !account.routingEnabled { return .routingDisabled }
        return .allowed
    }

    public static func evaluate(snapshot: EngineSnapshot, alias: String) -> Self {
        evaluate(account: snapshot.accounts.first { $0.alias == alias })
    }
}

/// Presentation helpers shared by the settings card and its validation states.
/// Keeping parsing here prevents the SwiftUI text fields from silently clamping
/// malformed input before the user has a chance to correct it.
public enum AccountUsageLimitPresentation {
    public static let allowedPercentRange = 1...100

    public static func validatedPercent(from raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), allowedPercentRange.contains(value) else { return nil }
        return value
    }

    public static func validationError(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a percentage from 1 to 100." }
        guard let value = Int(trimmed) else { return "Enter a whole-number percentage from 1 to 100." }
        guard allowedPercentRange.contains(value) else { return "Percentage must be between 1 and 100." }
        return nil
    }

    public static func label(for window: AccountUsageLimitWindow) -> String {
        switch window {
        case .fiveHour: "5-hour"
        case .weekly: "Weekly"
        }
    }

    public static func cap(
        for window: AccountUsageLimitWindow,
        settings: AccountUsageLimitSettings
    ) -> Int {
        switch window {
        case .fiveHour: settings.fiveHourPercent
        case .weekly: settings.weeklyPercent
        }
    }

    public static func usageWindow(
        for window: AccountUsageLimitWindow,
        in windows: [UsageWindow]
    ) -> UsageWindow? {
        windows.first { usageWindow in
            switch window {
            case .fiveHour:
                usageWindow.windowSeconds == 18_000
                    || normalizedLabel(usageWindow.label) == "5h"
                    || normalizedLabel(usageWindow.label) == "5-hour"
                    || normalizedLabel(usageWindow.label) == "5 hour"
            case .weekly:
                usageWindow.windowSeconds == 604_800
                    || normalizedLabel(usageWindow.label) == "weekly"
                    || normalizedLabel(usageWindow.label) == "7d"
                    || normalizedLabel(usageWindow.label) == "7-day"
                    || normalizedLabel(usageWindow.label) == "7 day"
            }
        }
    }

    private static func normalizedLabel(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct AccountSettingsRow: Identifiable, Sendable, Equatable {
    public let alias: String
    public let email: String
    public let accountID: String
    public let planType: String?
    public let priority: Int
    /// 1-based position in the ranking (1 = top rank = first picked).
    public let rank: Int
    /// Total ranked accounts, for up/down control bounds.
    public let rankCount: Int
    public let ownership: AccountOwnership
    public let canRemoveStandalone: Bool
    public let isActive: Bool
    /// The account is currently held by the menu's sticky selection. When a
    /// cap is reached, this is the explicit manual-override affordance.
    public let isSticky: Bool
    public let needsLogin: Bool
    public let routingEnabled: Bool
    public let isDraining: Bool
    public let usageSummary: String
    /// Live window readings for usage meters in the accounts settings cards.
    public let usageWindows: [UsageWindow]
    /// User-owned caps shown in the expandable Usage limits editor.
    public let usageLimitSettings: AccountUsageLimitSettings
    /// Windows at or above their configured cap. Empty when caps are disabled.
    public let usageLimitReachedWindows: Set<AccountUsageLimitWindow>
    public let resetCreditStatus: AccountResetCreditStatus

    public init(
        alias: String,
        email: String,
        accountID: String = "",
        planType: String? = nil,
        priority: Int,
        rank: Int,
        rankCount: Int,
        ownership: AccountOwnership,
        canRemoveStandalone: Bool,
        isActive: Bool,
        isSticky: Bool,
        needsLogin: Bool,
        routingEnabled: Bool,
        isDraining: Bool,
        usageSummary: String,
        usageWindows: [UsageWindow],
        usageLimitSettings: AccountUsageLimitSettings,
        usageLimitReachedWindows: Set<AccountUsageLimitWindow>,
        resetCreditStatus: AccountResetCreditStatus
    ) {
        self.alias = alias
        self.email = email
        self.accountID = accountID
        self.planType = planType
        self.priority = priority
        self.rank = rank
        self.rankCount = rankCount
        self.ownership = ownership
        self.canRemoveStandalone = canRemoveStandalone
        self.isActive = isActive
        self.isSticky = isSticky
        self.needsLogin = needsLogin
        self.routingEnabled = routingEnabled
        self.isDraining = isDraining
        self.usageSummary = usageSummary
        self.usageWindows = usageWindows
        self.usageLimitSettings = usageLimitSettings
        self.usageLimitReachedWindows = usageLimitReachedWindows
        self.resetCreditStatus = resetCreditStatus
    }

    public var id: String { alias }

    public var isPausedByUsageLimit: Bool { !usageLimitReachedWindows.isEmpty }

    /// Manual routing disablement is intentionally independent from usage caps.
    /// An account can have both states at once, and the UI should explain both.
    public var isManuallyRoutingDisabled: Bool { !routingEnabled }

    public func usageWindow(for window: AccountUsageLimitWindow) -> UsageWindow? {
        AccountUsageLimitPresentation.usageWindow(for: window, in: usageWindows)
    }
}

public struct SettingsPresentation: Sendable, Equatable {
    public let accounts: [AccountSettingsRow]
    public let archivedAccounts: [AccountSettingsRow]
    public let proxyAddress: String

    public init(
        snapshot: EngineSnapshot,
        resetCreditStatuses: [String: AccountResetCreditStatus]? = nil,
        supportDirectory: URL = AppPaths.supportDir()
    ) {
        let resetCreditStatuses = resetCreditStatuses ?? snapshot.resetCreditStatuses
        let ranked = snapshot.accounts
            .sorted {
                if $0.priority == $1.priority { return $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
                return $0.priority > $1.priority
            }
        let activeRanked = ranked.filter { !$0.isArchived }
        let archived = ranked.filter(\.isArchived)
        func row(for account: Account, rank: Int, rankCount: Int) -> AccountSettingsRow {
            AccountSettingsRow(
                alias: account.alias,
                email: account.email,
                accountID: account.accountID,
                planType: account.planType,
                priority: account.priority,
                rank: rank,
                rankCount: rankCount,
                ownership: AccountOwnership.classify(account: account),
                canRemoveStandalone: StandaloneAccountRemoval.ownsCredentialSource(
                    account,
                    supportDirectory: supportDirectory
                ),
                isActive: account.alias == snapshot.activeAlias,
                isSticky: account.alias == snapshot.stickyAlias,
                needsLogin: account.needsLogin,
                routingEnabled: account.routingEnabled,
                isDraining: snapshot.drainingAliases.contains(account.alias),
                usageSummary: account.usage
                    .map { "\($0.label) \($0.usedPercent)%" }
                    .joined(separator: " · "),
                usageWindows: account.usage,
                usageLimitSettings: account.usageLimitSettings,
                usageLimitReachedWindows: account.usageLimitReachedWindows,
                resetCreditStatus: resetCreditStatuses[account.alias] ?? .unavailable
            )
        }
        accounts = activeRanked.enumerated().map { index, account in
            row(for: account, rank: index + 1, rankCount: activeRanked.count)
        }
        archivedAccounts = archived.map { account in
            row(for: account, rank: 0, rankCount: 0)
        }

        if let url = snapshot.proxyURL, let host = url.host, let port = url.port {
            proxyAddress = "\(host):\(port)"
        } else {
            proxyAddress = "Not running"
        }
    }

    /// Resolves a verified Gateway Codex credential for an account row.
    ///
    /// Because callers use the matched credential to drive writable priority/weight controls,
    /// every identity field present on `row` must be verified on the candidate rather than
    /// falling back across omitted identifiers (which could cross-bind two Team workspaces
    /// for the same email or two Team members sharing a workspace `account_id`).
    public static func matchGatewayAccount(
        for row: AccountSettingsRow,
        in accounts: [GatewayAccount]
    ) -> GatewayAccount? {
        let rowEmail = row.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let rowAccountID = row.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let rowPlan = row.planType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rowEmail.isEmpty || !rowAccountID.isEmpty else { return nil }

        // Reject any Codex candidate that contradicts a known non-empty identity field
        // on the row so partial snapshots can never cross-bind Plus↔Team or Alice↔Bob.
        let codex = accounts.filter { account in
            guard account.provider.lowercased() == "codex" else { return false }
            let accountEmail = account.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !rowEmail.isEmpty && !accountEmail.isEmpty,
               accountEmail.lowercased() != rowEmail.lowercased() {
                return false
            }
            let accountID = account.accountID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !rowAccountID.isEmpty && !accountID.isEmpty,
               accountID != rowAccountID {
                return false
            }
            let accountPlan = account.planType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !rowPlan.isEmpty && !accountPlan.isEmpty,
               accountPlan.lowercased() != rowPlan.lowercased() {
                return false
            }
            return true
        }

        // Verified workspace binding: when the row knows its workspace `accountID`, require
        // an exact `accountID` match (and exact `email` match whenever `row` knows its email).
        if !rowAccountID.isEmpty {
            let matches = codex.filter { account in
                guard let accountID = account.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      accountID == rowAccountID else {
                    return false
                }
                if !rowEmail.isEmpty {
                    guard let email = account.email?.trimmingCharacters(in: .whitespacesAndNewlines),
                          email.lowercased() == rowEmail.lowercased() else {
                        return false
                    }
                } else if !rowPlan.isEmpty {
                    guard let accountPlan = account.planType?.trimmingCharacters(in: .whitespacesAndNewlines),
                          accountPlan.lowercased() == rowPlan.lowercased() else {
                        return false
                    }
                }
                return true
            }
            return matches.count == 1 ? matches[0] : nil
        }

        // Legacy row without `accountID`: require matching `email`, and when `row` knows its
        // plan, require a matching non-empty `planType` so Plus and Team never cross-bind.
        if !rowPlan.isEmpty {
            let matches = codex.filter { account in
                guard let email = account.email?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let accountPlan = account.planType?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return false
                }
                return email.lowercased() == rowEmail.lowercased()
                    && accountPlan.lowercased() == rowPlan.lowercased()
            }
            return matches.count == 1 ? matches[0] : nil
        }

        let matches = codex.filter { account in
            guard let email = account.email?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return email.lowercased() == rowEmail.lowercased()
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

public enum ManualResetOutcomePresentation {
    public static func message(for result: ResetAttemptResult, alias: String) -> String {
        switch result {
        case .reset(let windowsReset): return "Reset \(windowsReset) quota window(s) for \(alias)."
        case .nothingToReset: return "No exhausted quota window needed resetting for \(alias)."
        case .noCredit: return "No reset credit is available for \(alias)."
        case .alreadyRedeemed: return "The selected reset credit for \(alias) was already used. Status was refreshed."
        case .automaticDisabled, .protectedAccount: return "Manual reset for \(alias) was not blocked by automatic-reset settings."
        case .accountUnavailable: return "\(alias) is unavailable. Sign in again, then refresh reset status."
        case .authorizationFailed: return "Authorization failed for \(alias). Sign in again, then refresh reset status."
        case .networkFailure: return "Could not reach the reset service for \(alias). Check your connection and try again."
        case .ambiguousFailure: return "The reset result for \(alias) is uncertain. Status was refreshed; no account switch was attempted."
        case .cancelled: return "Reset cancelled for \(alias). Status was refreshed."
        case .failed: return "Reset failed for \(alias). Status was refreshed."
        }
    }
}
