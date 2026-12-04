import Foundation
import SwapKit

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
        case .savedPendingRestart: "Saved — applies when the gateway next starts"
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

    static func canEditRouting(settingsLocked: Bool, cutoverOperation: CutoverOperation?) -> Bool {
        !settingsLocked && cutoverOperation == nil
    }

    private static func shortTTL(_ ttl: GatewaySessionAffinityTTL) -> String {
        ttl.rawValue
    }
}
