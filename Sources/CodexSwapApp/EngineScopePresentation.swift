import Foundation

/// Settings surfaces that only work while the embedded gateway runs.
enum EngineScopeSurface: Equatable, CaseIterable {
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

struct EngineScopeBannerModel: Equatable {
    let title: String
    let message: String
    let systemImage: String
    let action: EngineScopeAction?
}

enum EngineScopePresentation {
    static let gatewayOffTitle = "Embedded gateway is off"

    /// Nil while the embedded gateway is enabled: the surface needs no caveat.
    static func banner(for surface: EngineScopeSurface, embeddedGatewayEnabled: Bool) -> EngineScopeBannerModel? {
        guard !embeddedGatewayEnabled else { return nil }
        switch surface {
        case .accounts:
            return EngineScopeBannerModel(
                title: gatewayOffTitle,
                message: "Turn it on to sign in to Codex, Claude, Antigravity, Kimi, GitHub Copilot, and other providers.",
                systemImage: "network",
                action: .openGateway
            )
        case .clientConnection:
            return EngineScopeBannerModel(
                title: gatewayOffTitle,
                message: "OpenAI, Anthropic, and Gemini endpoints and Quick Setup snippets answer once the embedded gateway runs. Codex front door and T3 Code Quota Hub already answer on CodexSwap's local proxy.",
                systemImage: "network",
                action: .openGateway
            )
        }
    }

    static func engineSummary(gatewayVersion: String?) -> String {
        let version = gatewayVersion.flatMap { $0.isEmpty || $0 == "Unavailable" ? nil : $0 }
        return version.map { "Embedded Gateway · CLIProxyAPI \($0)" } ?? "Embedded Gateway · CLIProxyAPI"
    }
}
