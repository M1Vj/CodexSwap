import Foundation
import SwapKit

enum GatewayAccountStatusTone: Equatable {
    case healthy
    case warning
    case critical
    case inactive
    case unknown
}

struct GatewayAccountRowStatus: Equatable {
    let text: String
    let systemImage: String
    let tone: GatewayAccountStatusTone
}

enum GatewayAccountFieldValidation: Equatable {
    case valid(Int)
    case invalid(String)

    var value: Int? {
        if case let .valid(value) = self { return value }
        return nil
    }

    var message: String? {
        if case let .invalid(message) = self { return message }
        return nil
    }
}

struct GatewayAccountGroupPresentation: Identifiable, Equatable {
    let provider: String
    let title: String
    let accounts: [GatewayAccount]
    let healthSummary: String

    var id: String { provider }
}

enum GatewayAccountListPresentation {
    static let allProvidersTitle = "All Providers"
    static let unmanagedHelp = "Managed outside CodexSwap"
    static let weightRange = 1...1_000_000

    /// Codex first, then the built-in sign-in order, plugin and other providers
    /// alphabetically, and accounts without a known provider last.
    static func providerSortKey(_ provider: String) -> (Int, Int, String) {
        let id = provider.lowercased()
        if id == "unknown" || id.isEmpty { return (3, 0, "") }
        if let index = GatewayOAuthProvider.builtIn.firstIndex(where: { $0.id == id }) {
            return (index == 0 ? 0 : 1, index, id)
        }
        return (2, 0, GatewayMenuPresentation.providerName(provider).lowercased())
    }

    static func providers(in accounts: [GatewayAccount]) -> [String] {
        Array(Set(accounts.map(\.provider))).sorted { providerSortKey($0) < providerSortKey($1) }
    }

    static func matches(_ account: GatewayAccount, search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let haystack = [account.email, account.id, account.provider,
                        GatewayMenuPresentation.providerName(account.provider),
                        planBadge(account), account.planType, account.statusMessage]
        return haystack.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func groups(
        _ accounts: [GatewayAccount],
        provider filter: String? = nil,
        search: String = "",
        now: Date = Date()
    ) -> [GatewayAccountGroupPresentation] {
        let visible = accounts.filter { account in
            (filter == nil || account.provider == filter) && matches(account, search: search)
        }
        return Dictionary(grouping: visible, by: \.provider)
            .sorted { providerSortKey($0.key) < providerSortKey($1.key) }
            .map { provider, members in
                let sorted = sortedAccounts(members, forProvider: provider)
                return GatewayAccountGroupPresentation(
                    provider: provider,
                    title: GatewayMenuPresentation.providerName(provider),
                    accounts: sorted,
                    healthSummary: healthSummary(sorted, now: now)
                )
            }
    }

    static func sortedAccounts(_ accounts: [GatewayAccount], forProvider provider: String) -> [GatewayAccount] {
        if provider.lowercased() == "codex" {
            return accounts.sorted { lhs, rhs in
                let lhsPriority = lhs.priority ?? 0
                let rhsPriority = rhs.priority ?? 0
                if lhsPriority != rhsPriority {
                    return lhsPriority > rhsPriority
                }
                return (
                    lhs.email?.lowercased() ?? "~",
                    lhs.planType?.lowercased() ?? "",
                    lhs.id
                ) < (
                    rhs.email?.lowercased() ?? "~",
                    rhs.planType?.lowercased() ?? "",
                    rhs.id
                )
            }
        }
        return accounts.sorted {
            ($0.email?.lowercased() ?? "~", $0.id) < ($1.email?.lowercased() ?? "~", $1.id)
        }
    }

    static func rowStatus(_ account: GatewayAccount, now: Date = Date()) -> GatewayAccountRowStatus {
        if account.disabled == true {
            return GatewayAccountRowStatus(text: "Disabled", systemImage: "pause.circle.fill", tone: .inactive)
        }
        if let status = account.status?.lowercased(), ["error", "unavailable", "invalid", "expired"].contains(status) {
            return GatewayAccountRowStatus(text: "Needs attention", systemImage: "xmark.octagon.fill", tone: .critical)
        }
        switch GatewayMenuPresentation.accountHealth(account, now: now) {
        case .critical:
            return GatewayAccountRowStatus(text: "Failing", systemImage: "xmark.octagon.fill", tone: .critical)
        case .strained:
            return GatewayAccountRowStatus(text: "Degraded", systemImage: "exclamationmark.triangle.fill", tone: .warning)
        case .healthy:
            return GatewayAccountRowStatus(text: "Healthy", systemImage: "checkmark.circle.fill", tone: .healthy)
        case nil:
            return GatewayAccountRowStatus(text: "No recent data", systemImage: "circle.dashed", tone: .unknown)
        }
    }

    static func healthSummary(_ accounts: [GatewayAccount], now: Date = Date()) -> String {
        let tones = accounts.map { rowStatus($0, now: now).tone }
        let parts: [(GatewayAccountStatusTone, String)] = [
            (.healthy, "healthy"), (.warning, "degraded"), (.critical, "failing"),
            (.inactive, "disabled"), (.unknown, "no data"),
        ]
        let summary = parts.compactMap { tone, label -> String? in
            let count = tones.filter { $0 == tone }.count
            return count > 0 ? "\(count) \(label)" : nil
        }
        let total = "\(accounts.count) account\(accounts.count == 1 ? "" : "s")"
        return ([total] + summary).joined(separator: " · ")
    }

    static func identity(_ account: GatewayAccount) -> String {
        if let email = account.email, !email.isEmpty { return email }
        return account.id
    }

    static func planBadge(_ account: GatewayAccount) -> String? {
        account.workspacePlanLabel
    }

    static func disambiguatedIdentity(_ account: GatewayAccount, among peers: [GatewayAccount]) -> String {
        let base = identity(account)
        guard let plan = account.workspacePlanLabel, !plan.isEmpty else { return base }
        let normalizedEmail = account.email?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let hasSameEmailPeer: Bool
        if let normalizedEmail, !normalizedEmail.isEmpty {
            hasSameEmailPeer = peers.contains { peer in
                peer.id != account.id
                    && peer.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedEmail
            }
        } else {
            hasSameEmailPeer = false
        }
        if hasSameEmailPeer || plan.lowercased() == "team" {
            return "\(base) · \(plan)"
        }
        return base
    }

    static func rowAccessibilityLabel(
        account: GatewayAccount,
        displayIdentity: String? = nil,
        peers: [GatewayAccount]? = nil,
        now: Date = Date()
    ) -> String {
        let provider = GatewayMenuPresentation.providerName(account.provider)
        let resolvedIdentity = displayIdentity
            ?? peers.map { disambiguatedIdentity(account, among: $0) }
            ?? identity(account)
        let name = "\(provider) · \(resolvedIdentity)"
        let status = rowStatus(account, now: now).text
        let message = account.statusMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyMessage = message.flatMap { $0.isEmpty ? nil : $0 }
        let priority = account.priority.map { "priority \($0)" }
        let weight = account.weight.map { "weight \($0)" }
        let counts = GatewayMenuPresentation.requestCountsDescription(account)
        let quota = GatewayMenuPresentation.quotaSummary(account, now: now)
        return [
            name,
            status,
            nonEmptyMessage,
            priority,
            weight,
            counts,
            quota.freshness,
            quota.percent.map { "\(Int($0.rounded())) percent observed usage" },
        ].compactMap { $0 }.joined(separator: ", ")
    }

    static func priorityWeightChip(_ account: GatewayAccount) -> String {
        "P\(account.priority ?? 0) · W\(account.weight ?? 1)"
    }

    static func priorityWeightAccessibilityLabel(_ account: GatewayAccount) -> String {
        "Priority \(account.priority ?? 0), weight \(account.weight ?? 1). Edit priority and weight."
    }

    static func parsePriority(_ text: String) -> GatewayAccountFieldValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid("Enter a priority.") }
        guard let value = Int(trimmed), value >= 0 else {
            return .invalid("Priority must be a whole number of 0 or more.")
        }
        return .valid(value)
    }

    static func parseWeight(_ text: String) -> GatewayAccountFieldValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid("Enter a weight.") }
        guard let value = Int(trimmed), weightRange.contains(value) else {
            return .invalid("Weight must be a whole number from 1 to 1,000,000.")
        }
        return .valid(value)
    }

    /// Why mutation controls are unavailable, or nil when the account can be changed.
    static func mutationDisabledReason(
        _ account: GatewayAccount,
        settingsLocked: Bool,
        lockReason: String?
    ) -> String? {
        if settingsLocked { return lockReason ?? CutoverPresentation.switchingLockReason }
        if !account.canManage { return unmanagedHelp }
        return nil
    }
}
