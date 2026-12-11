import Foundation

public enum AccountPriority {
    public static let allowedValues = 0...10

    public static func normalize(_ value: Int) -> Int {
        min(max(value, allowedValues.lowerBound), allowedValues.upperBound)
    }
}

public struct UsageWindow: Codable, Sendable, Equatable {
    public var label: String
    public var usedPercent: Int
    public var windowSeconds: Int
    public var resetAt: Date?

    public init(label: String, usedPercent: Int, windowSeconds: Int, resetAt: Date?) {
        self.label = label
        self.usedPercent = usedPercent
        self.windowSeconds = windowSeconds
        self.resetAt = resetAt
    }

    public static func label(forWindowSeconds seconds: Int) -> String {
        switch seconds {
        case 0: return "?"
        case 18000: return "5h"
        case 604800: return "Weekly"
        default:
            if seconds % 86400 == 0 { return "\(seconds / 86400)d" }
            if seconds % 3600 == 0 { return "\(seconds / 3600)h" }
            return "\(seconds / 60)m"
        }
    }

    public static func windowSeconds(forLabel label: String) -> Int {
        if label.caseInsensitiveCompare("5h") == .orderedSame {
            return 18000
        }
        if label.caseInsensitiveCompare("Weekly") == .orderedSame {
            return 604800
        }
        if label.hasSuffix("d"), let days = Int(label.dropLast()), days > 0 {
            let (seconds, overflow) = days.multipliedReportingOverflow(by: 86400)
            return overflow ? 0 : seconds
        }
        if label.hasSuffix("h"), let hours = Int(label.dropLast()), hours > 0 {
            let (seconds, overflow) = hours.multipliedReportingOverflow(by: 3600)
            return overflow ? 0 : seconds
        }
        if label.hasSuffix("m"), let mins = Int(label.dropLast()), mins > 0 {
            let (seconds, overflow) = mins.multipliedReportingOverflow(by: 60)
            return overflow ? 0 : seconds
        }
        return 0
    }

    public init(_ report: QuotaWindowReport) {
        self.init(
            label: report.label,
            usedPercent: report.usedPercent,
            windowSeconds: Self.windowSeconds(forLabel: report.label),
            resetAt: report.resetAt
        )
    }
}

/// Cumulative token consumption attributed to one model on an account.
public struct ModelUsage: Codable, Sendable, Equatable {
    public var model: String
    public var requests: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteInputTokens: Int
    public var cachedInputCompleteness: TokenFieldCompleteness
    public var cacheWriteInputCompleteness: TokenFieldCompleteness
    public var outputTokens: Int

    public init(
        model: String,
        requests: Int = 0,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        cacheWriteInputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedInputCompleteness: TokenFieldCompleteness? = nil,
        cacheWriteInputCompleteness: TokenFieldCompleteness? = nil
    ) {
        self.model = model
        self.requests = requests
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
        self.cachedInputCompleteness = cachedInputCompleteness
            ?? (requests > 0 ? .complete : .unknown)
        self.cacheWriteInputCompleteness = cacheWriteInputCompleteness
            ?? (requests > 0 ? .complete : .unknown)
        self.outputTokens = outputTokens
    }

    private enum CodingKeys: String, CodingKey {
        case model, requests, inputTokens, cachedInputTokens, cacheWriteInputTokens
        case cachedInputCompleteness, cacheWriteInputCompleteness, outputTokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        requests = try c.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        cachedInputTokens = try c.decodeIfPresent(Int.self, forKey: .cachedInputTokens) ?? 0
        cacheWriteInputTokens = try c.decodeIfPresent(Int.self, forKey: .cacheWriteInputTokens) ?? 0
        cachedInputCompleteness = try c.decodeIfPresent(TokenFieldCompleteness.self, forKey: .cachedInputCompleteness) ?? .unknown
        cacheWriteInputCompleteness = try c.decodeIfPresent(TokenFieldCompleteness.self, forKey: .cacheWriteInputCompleteness) ?? .unknown
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
    }
}

/// Lifetime token totals observed for an account through the proxy.
public struct UsageStats: Codable, Sendable, Equatable {
    public var totalRequests: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteInputTokens: Int
    public var cachedInputCompleteness: TokenFieldCompleteness
    public var cacheWriteInputCompleteness: TokenFieldCompleteness
    public var outputTokens: Int
    /// Sorted by `outputTokens` descending so the dominant model leads.
    public var models: [ModelUsage]
    public var updatedAt: Date?

    public init(
        totalRequests: Int = 0,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        cacheWriteInputTokens: Int = 0,
        outputTokens: Int = 0,
        models: [ModelUsage] = [],
        updatedAt: Date? = nil,
        cachedInputCompleteness: TokenFieldCompleteness? = nil,
        cacheWriteInputCompleteness: TokenFieldCompleteness? = nil
    ) {
        self.totalRequests = totalRequests
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
        self.cachedInputCompleteness = cachedInputCompleteness
            ?? (totalRequests > 0 ? .complete : .unknown)
        self.cacheWriteInputCompleteness = cacheWriteInputCompleteness
            ?? (totalRequests > 0 ? .complete : .unknown)
        self.outputTokens = outputTokens
        self.models = models
        self.updatedAt = updatedAt
    }

    /// Folds one completed response into the running totals and its per-model row.
    private enum CodingKeys: String, CodingKey {
        case totalRequests, inputTokens, cachedInputTokens, cacheWriteInputTokens, outputTokens, models, updatedAt
        case cachedInputCompleteness, cacheWriteInputCompleteness
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        totalRequests = try c.decodeIfPresent(Int.self, forKey: .totalRequests) ?? 0
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        cachedInputTokens = try c.decodeIfPresent(Int.self, forKey: .cachedInputTokens) ?? 0
        cacheWriteInputTokens = try c.decodeIfPresent(Int.self, forKey: .cacheWriteInputTokens) ?? 0
        cachedInputCompleteness = try c.decodeIfPresent(TokenFieldCompleteness.self, forKey: .cachedInputCompleteness) ?? .unknown
        cacheWriteInputCompleteness = try c.decodeIfPresent(TokenFieldCompleteness.self, forKey: .cacheWriteInputCompleteness) ?? .unknown
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        models = try c.decodeIfPresent([ModelUsage].self, forKey: .models) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    public mutating func accumulate(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        cacheWriteInputTokens: Int = 0,
        outputTokens: Int,
        cachedInputPresence: TokenFieldPresence = .present,
        cacheWriteInputPresence: TokenFieldPresence? = nil
    ) {
        let inputTokens = max(0, inputTokens)
        let cachedInputTokens = min(max(0, cachedInputTokens), inputTokens)
        let cacheWriteInputTokens = min(max(0, cacheWriteInputTokens), inputTokens - cachedInputTokens)
        let outputTokens = max(0, outputTokens)
        let hadExistingRequest = totalRequests > 0
        totalRequests = UsageSafety.saturatingIncrement(totalRequests)
        self.inputTokens = UsageSafety.saturatingAdd(self.inputTokens, inputTokens)
        self.cachedInputTokens = UsageSafety.saturatingAdd(self.cachedInputTokens, cachedInputTokens)
        self.cacheWriteInputTokens = UsageSafety.saturatingAdd(self.cacheWriteInputTokens, cacheWriteInputTokens)
        cachedInputCompleteness = UsageAnalytics.advanceCompleteness(
            cachedInputCompleteness,
            presence: cachedInputPresence,
            hasExistingRequest: hadExistingRequest
        )
        let writePresence = cacheWriteInputPresence
            ?? (cacheWriteInputTokens > 0 ? .present : .absent)
        cacheWriteInputCompleteness = UsageAnalytics.advanceCompleteness(
            cacheWriteInputCompleteness,
            presence: writePresence,
            hasExistingRequest: hadExistingRequest
        )
        self.outputTokens = UsageSafety.saturatingAdd(self.outputTokens, outputTokens)
        if let i = models.firstIndex(where: { $0.model == model }) {
            let hadExistingModelRequest = models[i].requests > 0
            models[i].requests = UsageSafety.saturatingIncrement(models[i].requests)
            models[i].inputTokens = UsageSafety.saturatingAdd(models[i].inputTokens, inputTokens)
            models[i].cachedInputTokens = UsageSafety.saturatingAdd(models[i].cachedInputTokens, cachedInputTokens)
            models[i].cacheWriteInputTokens = UsageSafety.saturatingAdd(models[i].cacheWriteInputTokens, cacheWriteInputTokens)
            models[i].cachedInputCompleteness = UsageAnalytics.advanceCompleteness(
                models[i].cachedInputCompleteness,
                presence: cachedInputPresence,
                hasExistingRequest: hadExistingModelRequest
            )
            models[i].cacheWriteInputCompleteness = UsageAnalytics.advanceCompleteness(
                models[i].cacheWriteInputCompleteness,
                presence: writePresence,
                hasExistingRequest: hadExistingModelRequest
            )
            models[i].outputTokens = UsageSafety.saturatingAdd(models[i].outputTokens, outputTokens)
        } else {
            models.append(ModelUsage(
                model: model,
                requests: 1,
                inputTokens: inputTokens,
                cachedInputTokens: cachedInputTokens,
                cacheWriteInputTokens: cacheWriteInputTokens,
                outputTokens: outputTokens,
                cachedInputCompleteness: cachedInputPresence == .present ? .complete : .unknown,
                cacheWriteInputCompleteness: writePresence == .present ? .complete : .unknown
            ))
        }
        models.sort { $0.outputTokens > $1.outputTokens }
        updatedAt = Date()
    }
}

/// One point-in-time reading of a usage window, kept as a short ring for burn-rate analytics.
public struct WindowSample: Codable, Sendable, Equatable {
    public var capturedAt: Date
    public var label: String
    public var usedPercent: Int
    /// Reset boundary observed with this reading. Keeping the boundary alongside
    /// the usage value prevents a newly-reset window from being compared with the
    /// previous window's baseline.
    public var resetAt: Date?

    public init(capturedAt: Date, label: String, usedPercent: Int, resetAt: Date? = nil) {
        self.capturedAt = capturedAt
        self.label = label
        self.usedPercent = usedPercent
        self.resetAt = resetAt
    }
}

public struct AccountCredentialSource: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case standaloneHome
        case managedHome
        case nativeAuth
        case legacySnapshot
        case unknown
    }

    public let kind: Kind
    public let path: String?

    private enum CodingKeys: String, CodingKey {
        case kind, path, owner
    }

    private static let standaloneOwnerDiscriminator = "codexswapStandalone"

    public init(kind: Kind, path: String? = nil) {
        self.kind = kind
        self.path = path
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .unknown
        let owner = try container.decodeIfPresent(String.self, forKey: .owner)
        if decodedKind == .nativeAuth, owner == Self.standaloneOwnerDiscriminator {
            kind = .standaloneHome
        } else {
            kind = decodedKind
        }
        path = try container.decodeIfPresent(String.self, forKey: .path)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let persistedKind: Kind = kind == .standaloneHome ? .nativeAuth : kind
        try container.encode(persistedKind, forKey: .kind)
        try container.encodeIfPresent(path, forKey: .path)
        if kind == .standaloneHome {
            try container.encode(Self.standaloneOwnerDiscriminator, forKey: .owner)
        }
    }
}

public struct Account: Codable, Sendable, Identifiable, Equatable {
    /// Stable decode-only marker for records written before telemetry IDs existed.
    /// AccountStore replaces it with a random UUID during migration.
    public static let missingTelemetryID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    public var alias: String
    public var email: String
    public var accountID: String
    public var userID: String
    public var credentialAccountID: String?
    public var planType: String?
    public var accessToken: String
    public var refreshToken: String
    public var idToken: String
    public var priority: Int
    public var disabledUntil: [String: Date]
    public var needsLogin: Bool
    public var lastUsedAt: Date?
    public var usage: [UsageWindow]
    /// Fallback readings for hard caps when a gateway poll omits a window.
    var retainedCapUsage: [UsageWindow] = []
    /// If set, this account's tokens are owned by CodexBar and read from this managed CODEX_HOME.
    public var managedHomePath: String?
    /// Exact external credential source recorded during an explicit import.
    /// A nil value is intentionally unknown and grants no refresh authority.
    public var credentialSource: AccountCredentialSource?
    public var routingEnabled: Bool
    /// Lifetime token/cost telemetry observed through the proxy, if any.
    public var usageStats: UsageStats?
    /// Recent window readings ring (newest last), capped by the store for burn-rate analytics.
    public var usageHistory: [WindowSample]?
    /// Last time this account served a request routed by CodexSwap itself.
    public var lastServedByUs: Date?
    public var archivedAt: Date?
    public var routingPausedAt: Date?
    public var telemetryID: UUID
    public var usageLimitSettings: AccountUsageLimitSettings
    public var authGeneration: UUID?

    public var isArchived: Bool { archivedAt != nil }

    public var id: String { alias }

    public init(
        alias: String,
        email: String = "",
        accountID: String = "",
        userID: String = "",
        credentialAccountID: String? = nil,
        planType: String? = nil,
        accessToken: String = "",
        refreshToken: String = "",
        idToken: String = "",
        priority: Int = 0,
        disabledUntil: [String: Date] = [:],
        needsLogin: Bool = false,
        lastUsedAt: Date? = nil,
        usage: [UsageWindow] = [],
        retainedCapUsage: [UsageWindow] = [],
        managedHomePath: String? = nil,
        credentialSource: AccountCredentialSource? = nil,
        routingEnabled: Bool = true,
        archivedAt: Date? = nil,
        routingPausedAt: Date? = nil,
        telemetryID: UUID = UUID(),
        usageLimitSettings: AccountUsageLimitSettings = .disabled,
        authGeneration: UUID? = nil
    ) {
        self.alias = alias
        self.email = email
        self.accountID = accountID
        self.userID = !userID.isEmpty
            ? userID
            : (JWT.identity(fromAccessToken: accessToken).userID ?? "")
        self.credentialAccountID = credentialAccountID
            ?? JWT.identity(fromAccessToken: accessToken).accountID
            ?? (accountID.isEmpty ? nil : accountID)
        self.planType = planType
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.priority = AccountPriority.normalize(priority)
        self.disabledUntil = disabledUntil
        self.needsLogin = needsLogin
        self.lastUsedAt = lastUsedAt
        self.usage = usage
        self.retainedCapUsage = retainedCapUsage
        let resolvedManagedHome = managedHomePath
            ?? (credentialSource?.kind == .managedHome ? credentialSource?.path : nil)
        self.managedHomePath = resolvedManagedHome
        self.credentialSource = resolvedManagedHome.map {
            AccountCredentialSource(kind: .managedHome, path: $0)
        } ?? credentialSource
        self.routingEnabled = routingEnabled
        self.archivedAt = archivedAt
        self.routingPausedAt = routingPausedAt
        self.telemetryID = telemetryID
        self.usageLimitSettings = usageLimitSettings
        self.authGeneration = authGeneration
    }

    private enum CodingKeys: String, CodingKey {
        case alias, email, accountID, userID, credentialAccountID, planType, accessToken, refreshToken, idToken, priority
        case disabledUntil, needsLogin, lastUsedAt, usage, managedHomePath, credentialSource, routingEnabled
        case usageStats, usageHistory, lastServedByUs, archivedAt, routingPausedAt, telemetryID
        case usageLimitSettings, authGeneration
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alias = try c.decode(String.self, forKey: .alias)
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        accountID = try c.decodeIfPresent(String.self, forKey: .accountID) ?? ""
        planType = try c.decodeIfPresent(String.self, forKey: .planType)
        accessToken = try c.decodeIfPresent(String.self, forKey: .accessToken) ?? ""
        let decodedUserID = try c.decodeIfPresent(String.self, forKey: .userID) ?? ""
        userID = decodedUserID.isEmpty && !accessToken.isEmpty
            ? (JWT.identity(fromAccessToken: accessToken).userID ?? "")
            : decodedUserID
        credentialAccountID = try c.decodeIfPresent(String.self, forKey: .credentialAccountID)
            ?? JWT.identity(fromAccessToken: accessToken).accountID
            ?? (accountID.isEmpty ? nil : accountID)
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        idToken = try c.decodeIfPresent(String.self, forKey: .idToken) ?? ""
        // Persisted ranks are dense ordinals (N…1), so they may exceed the
        // legacy 0…10 import range when the roster has more than ten accounts.
        // AccountStore validates/repairs malformed sets at the store boundary;
        // decoding must not collapse a valid rank before that check runs.
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
        disabledUntil = try c.decodeIfPresent([String: Date].self, forKey: .disabledUntil) ?? [:]
        needsLogin = try c.decodeIfPresent(Bool.self, forKey: .needsLogin) ?? false
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        usage = try c.decodeIfPresent([UsageWindow].self, forKey: .usage) ?? []
        retainedCapUsage = []
        managedHomePath = try c.decodeIfPresent(String.self, forKey: .managedHomePath)
        let decodedSource = try c.decodeIfPresent(AccountCredentialSource.self, forKey: .credentialSource)
        credentialSource = managedHomePath.map {
            AccountCredentialSource(kind: .managedHome, path: $0)
        } ?? decodedSource
        routingEnabled = try c.decodeIfPresent(Bool.self, forKey: .routingEnabled) ?? true
        usageStats = try c.decodeIfPresent(UsageStats.self, forKey: .usageStats)
        usageHistory = try c.decodeIfPresent([WindowSample].self, forKey: .usageHistory)
        lastServedByUs = try c.decodeIfPresent(Date.self, forKey: .lastServedByUs)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        routingPausedAt = try c.decodeIfPresent(Date.self, forKey: .routingPausedAt)
        telemetryID = try c.decodeIfPresent(UUID.self, forKey: .telemetryID) ?? Self.missingTelemetryID
        usageLimitSettings = try c.decodeIfPresent(AccountUsageLimitSettings.self, forKey: .usageLimitSettings) ?? .disabled
        authGeneration = try c.decodeIfPresent(UUID.self, forKey: .authGeneration)
    }

    public var tokens: CodexTokens {
        CodexTokens(
            idToken: idToken,
            accessToken: accessToken,
            refreshToken: refreshToken,
            accountId: credentialAccountID ?? accountID
        )
    }

    /// Latest future cooldown across all limit windows, if any.
    public func cooldownUntil(now: Date) -> Date? {
        disabledUntil.values.filter { $0 > now }.max()
    }

    public func isAccessTokenExpired(now: Date = Date()) -> Bool {
        guard let expiry = JWT.expiry(accessToken) else { return false }
        return expiry <= now
    }

    public func isEligible(now: Date, ignoringUsageLimit: Bool = false) -> Bool {
        !isArchived && routingEnabled && !accessToken.isEmpty && !needsLogin && cooldownUntil(now: now) == nil
            && (ignoringUsageLimit || !isUsageLimitReached)
    }

    /// Hard routing checks that intentionally ignore a temporary quota cooldown.
    /// Used only for the bounded GPT-5.6 Luna opportunity probe.
    public var isRoutableIgnoringCooldown: Bool {
        !isArchived && routingEnabled && !accessToken.isEmpty && !needsLogin
    }

    /// Mirrors the proxy's pre-emptive rotation gate: a reported window at or past its
    /// configured threshold means the account should be avoided while an alternative
    /// still has headroom.
    public func isWithinRotationThresholds(primaryPercent: Int, secondaryPercent: Int) -> Bool {
        !usage.contains { window in
            window.usedPercent >= (window.windowSeconds >= 604_800 ? secondaryPercent : primaryPercent)
        }
    }
}

public enum RotationStrategy: String, Codable, Sendable, CaseIterable {
    case priority
    case roundRobin
}
