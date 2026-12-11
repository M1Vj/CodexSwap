import Foundation
import SwapKit

/// Fallback copy when gateway settings are locked without a more specific reason.
enum GatewayEditLock {
    static let fallbackReason = "Gateway settings are locked while the embedded gateway is busy."
}

enum GatewayRoutingSaveStatus: Equatable {
    case idle
    case pending
    case applied
    case savedPendingRestart
    case failed(String)

    var message: String? {
        switch self {
        case .idle: nil
        case .pending: "Saving…"
        case .applied: "Applied"
        case .savedPendingRestart: "Saved — takes effect when the gateway starts"
        case let .failed(message): message
        }
    }
}

enum GatewayRoutingPresentation {
    static let saveDebounce: Duration = .milliseconds(450)
    static let maxRetryIntervalStep = 5
    static let priorityHelp = "Higher numbers are tried first."
    static let weightInactiveCaption = "Weight only applies with Weighted round-robin."

    static func title(_ strategy: GatewayRoutingStrategy) -> String {
        switch strategy {
        case .roundRobin: "Round-robin"
        case .fillFirst: "Fill-first"
        case .weightedRoundRobin: "Weighted round-robin"
        }
    }

    static func helper(_ strategy: GatewayRoutingStrategy) -> String {
        switch strategy {
        case .roundRobin: "Spread requests evenly across healthy accounts."
        case .fillFirst: "Use one account until it is exhausted, then move to the next."
        case .weightedRoundRobin: "Spread requests in proportion to each account's weight."
        }
    }

    static func title(_ ttl: GatewaySessionAffinityTTL) -> String {
        switch ttl {
        case .thirtyMinutes: "30 minutes"
        case .oneHour: "1 hour"
        case .twoHours: "2 hours"
        case .sixHours: "6 hours"
        case .twentyFourHours: "24 hours"
        }
    }

    static func title(_ policy: GatewayAffinityRebindPolicy) -> String {
        switch policy {
        case .any: "Any failure"
        case .quota: "Quota exhausted only"
        case .never: "Never"
        }
    }

    static func retryRoundsLabel(_ value: Int) -> String {
        value == 0 ? "No retries" : "\(value) retr\(value == 1 ? "y" : "ies")"
    }

    static func maxRetryWaitLabel(_ seconds: Int) -> String {
        seconds == 0 ? "No wait" : "\(seconds)s"
    }

    /// Steps the wait in 5 s increments inside the supported range.
    static func steppedRetryInterval(_ value: Int) -> Int {
        let range = GatewayRoutingOptions.maxRetryIntervalRange
        let snapped = (value / maxRetryIntervalStep) * maxRetryIntervalStep
        return min(max(range.lowerBound, snapped), range.upperBound)
    }

    static func weightIsActive(_ strategy: GatewayRoutingStrategy) -> Bool {
        strategy == .weightedRoundRobin
    }

    static func summary(_ options: GatewayRoutingOptions) -> String {
        let routing = options.normalized()
        var parts = [title(routing.strategy)]
        if routing.sessionAffinity {
            parts.append("sticky sessions \(shortTTL(routing.sessionAffinityTTL))")
        }
        parts.append(routing.requestRetry == 0 ? "no retries" : "\(routing.requestRetry)× retry")
        parts.append(routing.disableCooling ? "no cooldown" : "cooldown on")
        return parts.joined(separator: " · ")
    }

    static func isDefault(_ options: GatewayRoutingOptions) -> Bool {
        options.normalized() == GatewayRoutingOptions()
    }

    static func canEditRouting(settingsLocked: Bool) -> Bool {
        !settingsLocked
    }

    // MARK: Retries

    static func maxRetryCredentialsLabel(_ value: Int) -> String {
        switch value {
        case ...0: "All available"
        case 1: "1 account"
        default: "\(value) accounts"
        }
    }

    // MARK: Transient cooldown

    static let defaultTransientCooldownSeconds = 60
    static let customTransientCooldownRange = 1...3600
    static let transientCooldownError = "Enter a cooldown from 1 to 3600 seconds."
    static let transientCooldownPresets: [GatewayPreset] = [
        GatewayPreset(value: -1, title: "Disabled"),
        GatewayPreset(value: 0, title: "Default (60s)"),
        GatewayPreset(value: 15, title: "15s"),
        GatewayPreset(value: 30, title: "30s"),
        GatewayPreset(value: 120, title: "2 min"),
        GatewayPreset(value: 300, title: "5 min"),
    ]

    static func transientCooldownLabel(_ seconds: Int) -> String {
        switch seconds {
        case ..<0: "Disabled"
        case 0: "Default (\(defaultTransientCooldownSeconds)s)"
        default: GatewayPolicyFormat.duration(seconds)
        }
    }

    static func parseTransientCooldown(_ text: String) -> GatewayInputValidation<Int> {
        GatewayPolicyFormat.parseInteger(text, in: customTransientCooldownRange, message: transientCooldownError)
    }

    // MARK: Pinned models (never rebind)

    static let maxPinnedModels = GatewayRoutingOptions.maxSessionAffinityRebindOnModels
    static let pinnedModelInvalidError = "Enter one model ID without spaces, up to 160 characters."
    static let pinnedModelCapError = "You can pin up to \(GatewayRoutingOptions.maxSessionAffinityRebindOnModels) models."

    static func pinnedModelDuplicateError(_ model: String) -> String {
        "\(model) is already pinned."
    }

    static func pinnedModelsCount(_ count: Int) -> String {
        "\(count) of \(maxPinnedModels)"
    }

    /// Validates a model typed into the pinned-models editor against the current list.
    static func validatePinnedModel(_ raw: String, existing: [String]) -> GatewayInputValidation<String> {
        guard let model = GatewayRoutingOptions.sanitizeRebindModel(raw) else {
            return .invalid(pinnedModelInvalidError)
        }
        if existing.contains(where: { $0.caseInsensitiveCompare(model) == .orderedSame }) {
            return .invalid(pinnedModelDuplicateError(model))
        }
        guard existing.count < maxPinnedModels else { return .invalid(pinnedModelCapError) }
        return .valid(model)
    }

    private static func shortTTL(_ ttl: GatewaySessionAffinityTTL) -> String {
        ttl.rawValue
    }
}
