import Foundation
import SwapKit

/// Which routing engine a setting actually affects.
enum EngineScope: Equatable {
    case legacyOnly
    case gatewayOnly

    func isActive(for engine: CodexRoutingEngine) -> Bool {
        switch self {
        case .legacyOnly: engine == .legacy
        case .gatewayOnly: engine == .gateway
        }
    }
}

enum EngineScopedFeature: Equatable {
    case interactiveExhaustionPolicy
    case legacyRotation
    case taskBoardAllowedAccounts
    case gatewayRoutingPolicy

    var scope: EngineScope {
        switch self {
        case .interactiveExhaustionPolicy, .legacyRotation, .taskBoardAllowedAccounts: .legacyOnly
        case .gatewayRoutingPolicy: .gatewayOnly
        }
    }
}

enum GatewayOffContext: Equatable {
    case accounts
    case clientConnection
}

enum EngineScopeAction: Equatable {
    case openGateway

    var title: String {
        switch self {
        case .openGateway: "Open Gateway"
        }
    }
}

struct EngineScopeBannerCopy: Equatable {
    let title: String
    let message: String
    let systemImage: String
    let action: EngineScopeAction?
}

enum EngineScopePresentation {
    static let legacyOnlyTitle = "Legacy engine only"
    static let gatewayOnlyTitle = "Embedded gateway only"
    static let interactiveExhaustionMessage = "Gateway handles 429s via Retries & Cooldown"

    /// Nil while the feature's engine is the active one: the control needs no caveat.
    static func banner(for feature: EngineScopedFeature, engine: CodexRoutingEngine) -> EngineScopeBannerCopy? {
        guard !feature.scope.isActive(for: engine) else { return nil }
        switch feature {
        case .interactiveExhaustionPolicy:
            return EngineScopeBannerCopy(
                title: legacyOnlyTitle,
                message: interactiveExhaustionMessage,
                systemImage: "info.circle",
                action: .openGateway
            )
        case .legacyRotation:
            return EngineScopeBannerCopy(
                title: legacyOnlyTitle,
                message: "The embedded gateway routes with its Routing Policy. These choices are kept and apply again after a rollback to legacy routing.",
                systemImage: "info.circle",
                action: nil
            )
        case .taskBoardAllowedAccounts:
            return EngineScopeBannerCopy(
                title: legacyOnlyTitle,
                message: "Gateway mode suspends account-scoped Task Board runs. Allowed Accounts applies again after rollback.",
                systemImage: "info.circle",
                action: .openGateway
            )
        case .gatewayRoutingPolicy:
            return EngineScopeBannerCopy(
                title: gatewayOnlyTitle,
                message: "Applies to requests served by the embedded gateway. Codex keeps the legacy rotation until you switch engines in Cutover on the Overview tab.",
                systemImage: "info.circle",
                action: nil
            )
        }
    }

    /// Call to action shown while the embedded gateway is switched off.
    static func gatewayOffCallout(_ context: GatewayOffContext) -> EngineScopeBannerCopy {
        switch context {
        case .accounts:
            EngineScopeBannerCopy(
                title: "Embedded gateway is off",
                message: "Turn it on to sign in to Claude, Antigravity, Kimi, GitHub Copilot, and other providers.",
                systemImage: "network",
                action: .openGateway
            )
        case .clientConnection:
            EngineScopeBannerCopy(
                title: "Embedded gateway is off",
                message: "OpenAI, Anthropic, and Gemini endpoints and Quick Setup snippets answer once the embedded gateway runs. Codex front door and T3 Code Quota Hub already answer on CodexSwap's local proxy.",
                systemImage: "network",
                action: .openGateway
            )
        }
    }

    static func engineSummary(engine: CodexRoutingEngine, gatewayVersion: String?) -> String {
        switch engine {
        case .gateway:
            let version = gatewayVersion.flatMap { $0.isEmpty || $0 == "Unavailable" ? nil : $0 }
            return version.map { "Embedded Gateway · CLIProxyAPI \($0)" } ?? "Embedded Gateway · CLIProxyAPI"
        case .legacy:
            return "Legacy Swift proxy"
        }
    }
}
