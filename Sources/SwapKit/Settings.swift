import Darwin
import Foundation

public enum QuotaExhaustionPolicy: String, Codable, Sendable, CaseIterable {
    case resetCurrentFirst
    case switchFirst
    case stopAndNotify
}

/// Structured upstream metadata reported for a bridged or local OpenCode Proxy model.
/// All fields are optional so legacy/manual bridged models stay backward-compatible.
public struct BridgedModelCapabilities: Codable, Sendable, Equatable {
    /// Upstream model category when reported (e.g. "chat", "decision", "embedding", "image").
    public var modelType: String?
    /// Whether the upstream model supports reasoning at all (`capabilities.reasoning.supported`).
    public var reasoningSupported: Bool?
    /// Authoritative ordered reasoning effort values accepted by the model.
    /// `nil` means unknown (legacy fallback); `[]` means the model exposes no selectable effort tiers.
    public var supportedReasoningEfforts: [String]?
    /// Default reasoning effort within `supportedReasoningEfforts`, if any.
    public var defaultReasoningEffort: String?
    /// Whether the upstream model supports mid-session reasoning effort updates.
    public var supportsReasoningEffortUpdates: Bool?
    /// Context window in tokens when reported by upstream (`limit.context`).
    public var contextWindow: Int?
    /// Input modalities normalized to Codex vocabulary (`["text"]` or `["text", "image"]`).
    public var inputModalities: [String]?
    /// Whether upstream reports zero input and output text token cost.
    public var isFreeCost: Bool?
    /// Wire APIs explicitly advertised by upstream for this model (e.g. `["chat-completions"]`, `["responses"]`).
    /// `nil` means the catalog did not declare per-API capability metadata.
    public var supportedAPIs: [String]?

    public var supportsChatCompletions: Bool? {
        guard let supportedAPIs, !supportedAPIs.isEmpty else { return nil }
        return supportedAPIs.contains("chat-completions")
    }

    public init(
        modelType: String? = nil,
        reasoningSupported: Bool? = nil,
        supportedReasoningEfforts: [String]? = nil,
        defaultReasoningEffort: String? = nil,
        supportsReasoningEffortUpdates: Bool? = nil,
        contextWindow: Int? = nil,
        inputModalities: [String]? = nil,
        isFreeCost: Bool? = nil,
        supportedAPIs: [String]? = nil
    ) {
        self.modelType = modelType
        self.reasoningSupported = reasoningSupported
        self.supportedReasoningEfforts = supportedReasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
        self.supportsReasoningEffortUpdates = supportsReasoningEffortUpdates
        self.contextWindow = contextWindow
        self.inputModalities = inputModalities
        self.isFreeCost = isFreeCost
        self.supportedAPIs = supportedAPIs
    }
}

/// A non-Codex model served through the proxy's translation lane
/// (Responses API on the client side, Chat Completions upstream).
public struct BridgedModel: Codable, Sendable, Equatable, Identifiable {
    public enum UpstreamWire: String, Codable, Sendable {
        case chatCompletions
        case responsesPassthrough
    }

    public var modelID: String
    public var displayName: String
    /// Base URL ending at the version segment, e.g. https://opencode.ai/zen/v1
    public var baseURL: String
    /// Optional bearer credential; empty means anonymous (typical for free tiers).
    public var apiKey: String
    public var enabled: Bool
    /// Which upstream wire protocol this bridged model speaks.
    public var upstream: UpstreamWire
    /// Optional pricing in currency units per million input tokens (nil/0 = free tier).
    public var inputPricePerMillion: Double?
    /// Optional pricing in currency units per million output tokens.
    public var outputPricePerMillion: Double?
    /// Optional cache-read pricing; nil falls back to input pricing for estimates.
    public var cachedInputPricePerMillion: Double?
    /// Optional cache-write pricing; nil falls back to input pricing for estimates.
    public var cacheWriteInputPricePerMillion: Double?
    /// Optional rich capabilities discovered from the upstream model catalog.
    public var capabilities: BridgedModelCapabilities?

    public init(
        modelID: String,
        displayName: String = "",
        baseURL: String,
        apiKey: String = "",
        enabled: Bool = true,
        upstream: UpstreamWire = .chatCompletions,
        inputPricePerMillion: Double? = nil,
        outputPricePerMillion: Double? = nil,
        cachedInputPricePerMillion: Double? = nil,
        cacheWriteInputPricePerMillion: Double? = nil,
        capabilities: BridgedModelCapabilities? = nil
    ) {
        self.modelID = modelID
        self.displayName = displayName.isEmpty ? modelID : displayName
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.enabled = enabled
        self.upstream = upstream
        self.inputPricePerMillion = inputPricePerMillion
        self.outputPricePerMillion = outputPricePerMillion
        self.cachedInputPricePerMillion = cachedInputPricePerMillion
        self.cacheWriteInputPricePerMillion = cacheWriteInputPricePerMillion
        self.capabilities = capabilities
    }

    public var id: String { modelID }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelID = try c.decode(String.self, forKey: .modelID)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? modelID
        baseURL = try c.decode(String.self, forKey: .baseURL)
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        upstream = try c.decodeIfPresent(UpstreamWire.self, forKey: .upstream) ?? .chatCompletions
        inputPricePerMillion = try c.decodeIfPresent(Double.self, forKey: .inputPricePerMillion)
        outputPricePerMillion = try c.decodeIfPresent(Double.self, forKey: .outputPricePerMillion)
        cachedInputPricePerMillion = try c.decodeIfPresent(Double.self, forKey: .cachedInputPricePerMillion)
        cacheWriteInputPricePerMillion = try c.decodeIfPresent(Double.self, forKey: .cacheWriteInputPricePerMillion)
        capabilities = try c.decodeIfPresent(BridgedModelCapabilities.self, forKey: .capabilities)
    }

    /// Returns a bridged endpoint URL only when its transport is safe for use by
    /// the proxy. Remote gateways must use HTTPS; plain HTTP is limited to
    /// loopback addresses for local development.
    public static func validatedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return nil
        }

        if scheme == "https" {
            return url
        }
        guard scheme == "http", isLoopbackHost(host) else { return nil }
        return url
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" {
            return true
        }

        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets[0] == "127" else { return false }
        return octets.dropFirst().allSatisfy { octet in
            let digits = octet.utf8
            guard !digits.isEmpty,
                  digits.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let value = Int(octet) else {
                return false
            }
            return value <= 255
        }
    }
}

public struct Settings: Codable, Sendable, Equatable {
    public var rotationStrategy: RotationStrategy
    /// Pre-emptively rotate away from the active account when its primary (5h) window reaches this percent.
    public var primaryThresholdPercent: Int
    /// Pre-emptively rotate when the secondary (weekly) window reaches this percent.
    public var secondaryThresholdPercent: Int
    /// Seconds between usage polls of the active account (conservative default matches Codex's own TUI).
    public var usagePollSeconds: Int
    /// Fallback cooldown when a 429 gives no reset timestamp.
    public var defaultCooldownSeconds: Int
    /// Round-robin: a model call arriving more than this many seconds after the previous one starts a
    /// new turn and rotates to the next account. Keeps a single turn (and its tool loop) on one account.
    public var roundRobinTurnGapSeconds: Int
    public var notifyOnRotate: Bool
    public var notifyOnExhausted: Bool
    public var notifyOnWindowReset: Bool
    public var launchAtLogin: Bool
    public var routeCodexAutomatically: Bool
    public var automaticallyWarmAccounts: Bool
    public var warmDisabledRoutingAccounts: Bool
    public var warmupExcludedAccounts: [String]
    public var automaticallyResetExhaustedAccounts: Bool
    public var automaticallyResetExpiringCredits: Bool
    public var interactiveExhaustionPolicy: QuotaExhaustionPolicy
    public var taskBoardExhaustionPolicy: QuotaExhaustionPolicy
    public var autoResetProtectedAccounts: [String]
    public var automationEnabled: Bool
    public var automationAccounts: [String]
    public var automationMaxConcurrent: Int
    public var automationConsumeBankedWindow: Bool
    /// Minimum unused percent every reported window must retain for a run START to be admitted;
    /// mid-run proxy failover is not gated by this.
    public var automationMinHeadroomPercent: Int
    public var automationDefaultModel: String
    public var notifyOnTaskEvents: Bool
    /// Post a notification when an account is flagged as needing sign-in (deduplicated per episode).
    public var notifyOnNeedsLogin: Bool
    /// Prefer accounts whose quota is draining from other users' activity when picking the next account.
    public var smartSwitchEnabled: Bool
    public var proxyPort: Int
    /// Free/gateway models served through the Responses<->Chat bridge instead of Codex accounts.
    public var bridgedModels: [BridgedModel]
    public var subagentModelPolicy: SubagentPolicyProfiles
    /// Local metadata-only usage telemetry is explicit opt-in.
    public var metadataTelemetryEnabled: Bool
    /// Whether models discovered from the local OpenCode Proxy are exposed to Codex and routed.
    public var openCodeProxyModelsEnabled: Bool
    /// When true, only free chat models from the local OpenCode Proxy are exposed and routed.
    public var openCodeProxyFreeModelsOnly: Bool
    /// Case-insensitive model IDs excluded from local OpenCode Proxy exposure and routing.
    public var openCodeProxyExcludedModels: [String]

    public static let defaultProxyPort = 58_432

    public static let `default` = Settings(
        rotationStrategy: .priority,
        primaryThresholdPercent: 95,
        secondaryThresholdPercent: 98,
        usagePollSeconds: 60,
        defaultCooldownSeconds: 18000,
        roundRobinTurnGapSeconds: 6,
        notifyOnRotate: true,
        notifyOnExhausted: true,
        notifyOnWindowReset: true,
        launchAtLogin: false,
        routeCodexAutomatically: false,
        automaticallyWarmAccounts: false,
        warmDisabledRoutingAccounts: false,
        warmupExcludedAccounts: [],
        automaticallyResetExhaustedAccounts: false,
        automaticallyResetExpiringCredits: false,
        interactiveExhaustionPolicy: .resetCurrentFirst,
        taskBoardExhaustionPolicy: .stopAndNotify,
        autoResetProtectedAccounts: [],
        automationEnabled: false,
        automationAccounts: [],
        automationMaxConcurrent: 1,
        automationConsumeBankedWindow: false,
        automationMinHeadroomPercent: 5,
        automationDefaultModel: "gpt-5.6-sol",
        notifyOnTaskEvents: true,
        notifyOnNeedsLogin: true,
        smartSwitchEnabled: false,
        proxyPort: defaultProxyPort,
        bridgedModels: [
            BridgedModel(
                modelID: "x-preview-f-free",
                displayName: "Ox Alpha Free",
                baseURL: "https://opencode.ai/zen/v1",
                enabled: false
            )
        ],
        metadataTelemetryEnabled: false,
        openCodeProxyModelsEnabled: true,
        openCodeProxyFreeModelsOnly: false,
        openCodeProxyExcludedModels: []
    )

    public init(
        rotationStrategy: RotationStrategy,
        primaryThresholdPercent: Int,
        secondaryThresholdPercent: Int,
        usagePollSeconds: Int,
        defaultCooldownSeconds: Int,
        roundRobinTurnGapSeconds: Int,
        notifyOnRotate: Bool,
        notifyOnExhausted: Bool,
        notifyOnWindowReset: Bool,
        launchAtLogin: Bool,
        routeCodexAutomatically: Bool,
        automaticallyWarmAccounts: Bool,
        warmDisabledRoutingAccounts: Bool = false,
        warmupExcludedAccounts: [String],
        automaticallyResetExhaustedAccounts: Bool = false,
        automaticallyResetExpiringCredits: Bool = false,
        interactiveExhaustionPolicy: QuotaExhaustionPolicy = .resetCurrentFirst,
        taskBoardExhaustionPolicy: QuotaExhaustionPolicy = .stopAndNotify,
        autoResetProtectedAccounts: [String] = [],
        automationEnabled: Bool,
        automationAccounts: [String],
        automationMaxConcurrent: Int,
        automationConsumeBankedWindow: Bool,
        automationMinHeadroomPercent: Int = 5,
        automationDefaultModel: String,
        notifyOnTaskEvents: Bool,
        notifyOnNeedsLogin: Bool = true,
        smartSwitchEnabled: Bool = false,
        proxyPort: Int,
        bridgedModels: [BridgedModel]? = nil,
        subagentModelPolicy: SubagentPolicyProfiles = .default,
        metadataTelemetryEnabled: Bool = false,
        openCodeProxyModelsEnabled: Bool = true,
        openCodeProxyFreeModelsOnly: Bool = false,
        openCodeProxyExcludedModels: [String] = []
    ) {
        self.rotationStrategy = rotationStrategy
        self.primaryThresholdPercent = primaryThresholdPercent
        self.secondaryThresholdPercent = secondaryThresholdPercent
        self.usagePollSeconds = usagePollSeconds
        self.defaultCooldownSeconds = defaultCooldownSeconds
        self.roundRobinTurnGapSeconds = roundRobinTurnGapSeconds
        self.notifyOnRotate = notifyOnRotate
        self.notifyOnExhausted = notifyOnExhausted
        self.notifyOnWindowReset = notifyOnWindowReset
        self.launchAtLogin = launchAtLogin
        self.routeCodexAutomatically = routeCodexAutomatically
        self.automaticallyWarmAccounts = automaticallyWarmAccounts
        self.warmDisabledRoutingAccounts = warmDisabledRoutingAccounts
        self.warmupExcludedAccounts = warmupExcludedAccounts
        self.automaticallyResetExhaustedAccounts = automaticallyResetExhaustedAccounts
        self.automaticallyResetExpiringCredits = automaticallyResetExpiringCredits
        self.interactiveExhaustionPolicy = interactiveExhaustionPolicy
        self.taskBoardExhaustionPolicy = taskBoardExhaustionPolicy
        self.autoResetProtectedAccounts = autoResetProtectedAccounts
        self.automationEnabled = automationEnabled
        self.automationAccounts = automationAccounts
        self.automationMaxConcurrent = automationMaxConcurrent
        self.automationConsumeBankedWindow = automationConsumeBankedWindow
        self.automationMinHeadroomPercent = min(max(automationMinHeadroomPercent, 0), 50)
        self.automationDefaultModel = automationDefaultModel
        self.notifyOnTaskEvents = notifyOnTaskEvents
        self.notifyOnNeedsLogin = notifyOnNeedsLogin
        self.smartSwitchEnabled = smartSwitchEnabled
        self.proxyPort = proxyPort
        self.bridgedModels = bridgedModels ?? Settings.default.bridgedModels
        self.subagentModelPolicy = subagentModelPolicy
        self.metadataTelemetryEnabled = metadataTelemetryEnabled
        self.openCodeProxyModelsEnabled = openCodeProxyModelsEnabled
        self.openCodeProxyFreeModelsOnly = openCodeProxyFreeModelsOnly
        self.openCodeProxyExcludedModels = Self.normalizeOpenCodeProxyExcludedModels(openCodeProxyExcludedModels)
    }

    /// Tolerant decoder: missing keys fall back to defaults so new fields never invalidate an old file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings.default
        rotationStrategy = try c.decodeIfPresent(RotationStrategy.self, forKey: .rotationStrategy) ?? d.rotationStrategy
        primaryThresholdPercent = try c.decodeIfPresent(Int.self, forKey: .primaryThresholdPercent) ?? d.primaryThresholdPercent
        secondaryThresholdPercent = try c.decodeIfPresent(Int.self, forKey: .secondaryThresholdPercent) ?? d.secondaryThresholdPercent
        usagePollSeconds = try c.decodeIfPresent(Int.self, forKey: .usagePollSeconds) ?? d.usagePollSeconds
        defaultCooldownSeconds = try c.decodeIfPresent(Int.self, forKey: .defaultCooldownSeconds) ?? d.defaultCooldownSeconds
        roundRobinTurnGapSeconds = try c.decodeIfPresent(Int.self, forKey: .roundRobinTurnGapSeconds) ?? d.roundRobinTurnGapSeconds
        notifyOnRotate = try c.decodeIfPresent(Bool.self, forKey: .notifyOnRotate) ?? d.notifyOnRotate
        notifyOnExhausted = try c.decodeIfPresent(Bool.self, forKey: .notifyOnExhausted) ?? d.notifyOnExhausted
        notifyOnWindowReset = try c.decodeIfPresent(Bool.self, forKey: .notifyOnWindowReset) ?? d.notifyOnWindowReset
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        routeCodexAutomatically = try c.decodeIfPresent(Bool.self, forKey: .routeCodexAutomatically) ?? d.routeCodexAutomatically
        automaticallyWarmAccounts = try c.decodeIfPresent(Bool.self, forKey: .automaticallyWarmAccounts) ?? d.automaticallyWarmAccounts
        warmDisabledRoutingAccounts = try c.decodeIfPresent(Bool.self, forKey: .warmDisabledRoutingAccounts) ?? d.warmDisabledRoutingAccounts
        warmupExcludedAccounts = try c.decodeIfPresent([String].self, forKey: .warmupExcludedAccounts) ?? d.warmupExcludedAccounts
        automaticallyResetExhaustedAccounts = try c.decodeIfPresent(Bool.self, forKey: .automaticallyResetExhaustedAccounts) ?? d.automaticallyResetExhaustedAccounts
        automaticallyResetExpiringCredits = try c.decodeIfPresent(Bool.self, forKey: .automaticallyResetExpiringCredits) ?? d.automaticallyResetExpiringCredits
        let interactivePolicyRaw = try c.decodeIfPresent(String.self, forKey: .interactiveExhaustionPolicy)
        interactiveExhaustionPolicy = interactivePolicyRaw.flatMap(QuotaExhaustionPolicy.init(rawValue:)) ?? d.interactiveExhaustionPolicy
        let taskBoardPolicyRaw = try c.decodeIfPresent(String.self, forKey: .taskBoardExhaustionPolicy)
        taskBoardExhaustionPolicy = taskBoardPolicyRaw.flatMap(QuotaExhaustionPolicy.init(rawValue:)) ?? d.taskBoardExhaustionPolicy
        autoResetProtectedAccounts = try c.decodeIfPresent([String].self, forKey: .autoResetProtectedAccounts) ?? d.autoResetProtectedAccounts
        automationEnabled = try c.decodeIfPresent(Bool.self, forKey: .automationEnabled) ?? d.automationEnabled
        automationAccounts = try c.decodeIfPresent([String].self, forKey: .automationAccounts) ?? d.automationAccounts
        let decodedMaxConcurrent = try c.decodeIfPresent(Int.self, forKey: .automationMaxConcurrent) ?? d.automationMaxConcurrent
        automationMaxConcurrent = (1...4).contains(decodedMaxConcurrent) ? decodedMaxConcurrent : d.automationMaxConcurrent
        automationConsumeBankedWindow = try c.decodeIfPresent(Bool.self, forKey: .automationConsumeBankedWindow) ?? d.automationConsumeBankedWindow
        let decodedHeadroom = try c.decodeIfPresent(Int.self, forKey: .automationMinHeadroomPercent) ?? d.automationMinHeadroomPercent
        automationMinHeadroomPercent = (0...50).contains(decodedHeadroom) ? decodedHeadroom : d.automationMinHeadroomPercent
        automationDefaultModel = try c.decodeIfPresent(String.self, forKey: .automationDefaultModel) ?? d.automationDefaultModel
        notifyOnTaskEvents = try c.decodeIfPresent(Bool.self, forKey: .notifyOnTaskEvents) ?? d.notifyOnTaskEvents
        notifyOnNeedsLogin = try c.decodeIfPresent(Bool.self, forKey: .notifyOnNeedsLogin) ?? d.notifyOnNeedsLogin
        smartSwitchEnabled = try c.decodeIfPresent(Bool.self, forKey: .smartSwitchEnabled) ?? d.smartSwitchEnabled
        let decodedPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort) ?? d.proxyPort
        proxyPort = (1...65_535).contains(decodedPort) ? decodedPort : d.proxyPort
        let decodedBridged = try c.decodeIfPresent([BridgedModel].self, forKey: .bridgedModels) ?? d.bridgedModels
        bridgedModels = decodedBridged.filter {
            !$0.modelID.isEmpty && BridgedModel.validatedBaseURL($0.baseURL) != nil
        }
        do {
            subagentModelPolicy = try c.decodeIfPresent(SubagentPolicyProfiles.self, forKey: .subagentModelPolicy)
                ?? d.subagentModelPolicy
        } catch {
            subagentModelPolicy = d.subagentModelPolicy
        }
        metadataTelemetryEnabled = try c.decodeIfPresent(Bool.self, forKey: .metadataTelemetryEnabled) ?? d.metadataTelemetryEnabled
        openCodeProxyModelsEnabled = try c.decodeIfPresent(Bool.self, forKey: .openCodeProxyModelsEnabled) ?? d.openCodeProxyModelsEnabled
        openCodeProxyFreeModelsOnly = try c.decodeIfPresent(Bool.self, forKey: .openCodeProxyFreeModelsOnly) ?? d.openCodeProxyFreeModelsOnly
        let decodedExcluded = try c.decodeIfPresent([String].self, forKey: .openCodeProxyExcludedModels) ?? d.openCodeProxyExcludedModels
        openCodeProxyExcludedModels = Self.normalizeOpenCodeProxyExcludedModels(decodedExcluded)
    }

    public static func normalizeOpenCodeProxyExcludedModels(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var normalized: [String] = []
        normalized.reserveCapacity(raw.count)
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                normalized.append(trimmed)
            }
        }
        return normalized
    }
}

public enum AppPaths {
    public static func supportDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("CodexSwap", isDirectory: true)
    }
    public static func storeFile() -> URL { supportDir().appendingPathComponent("accounts.json") }
    public static func settingsFile() -> URL { supportDir().appendingPathComponent("settings.json") }
    public static func historyFile() -> URL { supportDir().appendingPathComponent("history.jsonl") }
    public static func warmupFile() -> URL { supportDir().appendingPathComponent("warmup.json") }
    public static func warmupLockFile() -> URL { supportDir().appendingPathComponent("warmup.lock") }
    public static func usageTelemetryFile() -> URL { supportDir().appendingPathComponent("usage-telemetry-v1.json") }
    public static func menuCollapseFile(supportDir: URL = AppPaths.supportDir()) -> URL {
        supportDir.appendingPathComponent("menu-collapse-v1.json")
    }
    public static func accountGroupsFile(supportDir: URL = AppPaths.supportDir()) -> URL {
        supportDir.appendingPathComponent("account-groups-v1.json")
    }
    public static func gatewayProviderPinsFile(supportDir: URL = AppPaths.supportDir()) -> URL {
        supportDir.appendingPathComponent("gateway-provider-pins-v1.json")
    }
}

/// Persists menu-bar row collapse preferences inside CodexSwap's application-support
/// directory while auto-collapsing accounts whose weekly quota is fully consumed
/// (`>= 100%`) or that require sign-in. Manual overrides stay respected until the
/// account has a confirmed recovery, is archived, or is removed.
public struct MenuAccountCollapseStore: Sendable {
    private struct Payload: Codable, Equatable {
        var explicitlyCollapsed: [String]
        var explicitlyExpanded: [String]
    }

    private let fileURL: URL?
    public private(set) var explicitlyCollapsed: Set<String>
    public private(set) var explicitlyExpanded: Set<String>

    public init(url: URL? = AppPaths.menuCollapseFile()) {
        self.fileURL = url
        let loaded = Self.load(from: url)
        self.explicitlyCollapsed = Set(loaded.explicitlyCollapsed)
        self.explicitlyExpanded = Set(loaded.explicitlyExpanded)
    }

    public mutating func reload() {
        let loaded = Self.load(from: fileURL)
        self.explicitlyCollapsed = Set(loaded.explicitlyCollapsed)
        self.explicitlyExpanded = Set(loaded.explicitlyExpanded)
    }

    public static func shouldAutoCollapse(needsLogin: Bool, windows: [UsageWindow]) -> Bool {
        if needsLogin { return true }
        if let weekly = AccountUsageLimitPresentation.usageWindow(for: .weekly, in: windows),
           weekly.usedPercent >= 100 {
            return true
        }
        return false
    }

    /// True only when an account has no auth error AND has a concrete weekly quota
    /// reading strictly below 100%. Unknown/unfetched quota (`usage: []`, e.g. right
    /// after an embedded gateway restart) does NOT count as recovery, preserving
    /// saved manual expansions until live quota actually resets.
    public static func hasConfirmedRecovery(needsLogin: Bool, windows: [UsageWindow]) -> Bool {
        guard !needsLogin else { return false }
        guard let weekly = AccountUsageLimitPresentation.usageWindow(for: .weekly, in: windows) else {
            return false
        }
        return weekly.usedPercent < 100
    }

    public func isCollapsed(alias: String, needsLogin: Bool, windows: [UsageWindow]) -> Bool {
        isCollapsed(key: alias, autoCollapse: Self.shouldAutoCollapse(needsLogin: needsLogin, windows: windows))
    }

    public mutating func setCollapsed(_ collapsed: Bool, for alias: String, needsLogin: Bool, windows: [UsageWindow]) {
        setCollapsed(collapsed, for: alias, autoCollapse: Self.shouldAutoCollapse(needsLogin: needsLogin, windows: windows))
    }

    @discardableResult
    public mutating func toggle(alias: String, needsLogin: Bool, windows: [UsageWindow]) -> Bool {
        toggle(key: alias, autoCollapse: Self.shouldAutoCollapse(needsLogin: needsLogin, windows: windows))
    }

    public func isCollapsed(key: String, autoCollapse: Bool) -> Bool {
        if autoCollapse {
            return !explicitlyExpanded.contains(key)
        }
        return explicitlyCollapsed.contains(key)
    }

    public mutating func setCollapsed(_ collapsed: Bool, for key: String, autoCollapse: Bool) {
        mutateAndPersist { collapsedSet, expandedSet in
            Self.applyCollapse(
                collapsed, key: key, autoCollapse: autoCollapse, collapsedSet: &collapsedSet, expandedSet: &expandedSet
            )
        }
    }

    @discardableResult
    public mutating func toggle(key: String, autoCollapse: Bool) -> Bool {
        var nextCollapsed: Bool?
        mutateAndPersist { collapsedSet, expandedSet in
            let collapsed = autoCollapse ? expandedSet.contains(key) : !collapsedSet.contains(key)
            nextCollapsed = collapsed
            return Self.applyCollapse(
                collapsed, key: key, autoCollapse: autoCollapse, collapsedSet: &collapsedSet, expandedSet: &expandedSet
            )
        }
        return nextCollapsed ?? isCollapsed(key: key, autoCollapse: autoCollapse)
    }

    private static func applyCollapse(
        _ collapsed: Bool, key: String, autoCollapse: Bool,
        collapsedSet: inout Set<String>, expandedSet: inout Set<String>
    ) -> Bool {
        if autoCollapse {
            let removed = collapsedSet.remove(key) != nil
            let changed = collapsed ? expandedSet.remove(key) != nil : expandedSet.insert(key).inserted
            return removed || changed
        }
        let removed = expandedSet.remove(key) != nil
        let changed = collapsed ? collapsedSet.insert(key).inserted : collapsedSet.remove(key) != nil
        return removed || changed
    }

    public mutating func reconcile(confirmedRecoveryKeys: Set<String>, removedKeys: Set<String> = []) {
        mutateAndPersist { collapsedSet, expandedSet in
            let nextCollapsed = collapsedSet.subtracting(removedKeys)
            let nextExpanded = expandedSet.subtracting(removedKeys).subtracting(confirmedRecoveryKeys)
            guard nextCollapsed != collapsedSet || nextExpanded != expandedSet else { return false }
            collapsedSet = nextCollapsed
            expandedSet = nextExpanded
            return true
        }
    }

    /// Clears explicit-expand overrides once an account has a confirmed recovery
    /// (no login error and weekly quota `< 100%`) and prunes accounts explicitly
    /// marked archived. Aliases merely absent from a partial/transient snapshot
    /// are preserved so unreadable credentials never wipe saved preferences.
    public mutating func reconcile(accounts: [Account]) {
        let accountsByAlias = Dictionary(
            accounts.map { ($0.alias, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let archivedAliases = Set(accounts.filter(\.isArchived).map(\.alias))
        mutateAndPersist { collapsedSet, expandedSet in
            let nextCollapsed = collapsedSet.subtracting(archivedAliases)
            let nextExpanded = expandedSet.filter { alias in
                if archivedAliases.contains(alias) { return false }
                guard let account = accountsByAlias[alias] else { return true }
                return !Self.hasConfirmedRecovery(needsLogin: account.needsLogin, windows: account.usage)
            }
            guard nextCollapsed != collapsedSet || nextExpanded != expandedSet else { return false }
            collapsedSet = nextCollapsed
            expandedSet = nextExpanded
            return true
        }
    }

    public mutating func removePreference(for alias: String) {
        mutateAndPersist { collapsedSet, expandedSet in
            let removedCollapsed = collapsedSet.remove(alias) != nil
            let removedExpanded = expandedSet.remove(alias) != nil
            return removedCollapsed || removedExpanded
        }
    }

    /// Migrates any persisted collapse/expand override stored under a legacy key
    /// (for example `"provider:anthropic:<memberKey>"`) to its canonical key
    /// (`"provider:claude:<memberKey>"`) without writing when absent.
    public mutating func migrateKey(from legacyKey: String, to canonicalKey: String) {
        guard legacyKey != canonicalKey,
              explicitlyCollapsed.contains(legacyKey) || explicitlyExpanded.contains(legacyKey) else {
            return
        }
        mutateAndPersist { collapsedSet, expandedSet in
            let hadCollapsed = collapsedSet.remove(legacyKey) != nil
            let hadExpanded = expandedSet.remove(legacyKey) != nil
            guard hadCollapsed || hadExpanded else { return false }
            let canonicalExists = collapsedSet.contains(canonicalKey) || expandedSet.contains(canonicalKey)
            if !canonicalExists {
                if hadCollapsed { collapsedSet.insert(canonicalKey) }
                if hadExpanded { expandedSet.insert(canonicalKey) }
            }
            return true
        }
    }

    private mutating func mutateAndPersist(_ mutate: (inout Set<String>, inout Set<String>) -> Bool) {
        guard let fileURL else {
            _ = mutate(&explicitlyCollapsed, &explicitlyExpanded)
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { return }
        _ = fchmod(lockFD, 0o600)
        var locked = false
        while true {
            if flock(lockFD, LOCK_EX) == 0 {
                locked = true
                break
            }
            if errno != EINTR { break }
        }
        guard locked else {
            _ = Darwin.close(lockFD)
            return
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
        let loaded = Self.load(from: fileURL)
        explicitlyCollapsed = Set(loaded.explicitlyCollapsed)
        explicitlyExpanded = Set(loaded.explicitlyExpanded)
        guard mutate(&explicitlyCollapsed, &explicitlyExpanded) else { return }
        Self.writeAtomicallyPrivate(
            Payload(
                explicitlyCollapsed: explicitlyCollapsed.sorted(),
                explicitlyExpanded: explicitlyExpanded.sorted()
            ),
            to: fileURL
        )
    }

    private static func load(from url: URL?) -> Payload {
        guard let url,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return Payload(explicitlyCollapsed: [], explicitlyExpanded: [])
        }
        return payload
    }

    /// Creates a sibling temporary file already restricted to mode `0600` before
    /// writing any bytes, then atomically renames it into place so alias lists
    /// are never published with broader permissions.
    private static func writeAtomicallyPrivate(_ payload: Payload, to fileURL: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        let dir = fileURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        guard fchmod(fd, 0o600) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tempURL.path)
            return
        }
        var published = false
        defer {
            if !published {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        let wroteAll: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
                remaining -= written
            }
            return true
        }
        let closed = Darwin.close(fd) == 0
        guard wroteAll && closed else { return }
        guard Darwin.rename(tempURL.path, fileURL.path) == 0 else { return }
        published = true
    }
}

/// Settings-path spelling used by the design documentation. `AppPaths` remains
/// the established path owner for the existing application stores.
public enum SettingsPaths {
    public static func supportDir() -> URL { AppPaths.supportDir() }
    public static func usageTelemetryFile() -> URL { AppPaths.usageTelemetryFile() }
}
