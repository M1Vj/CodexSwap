import Foundation
import SwapKit

/// Provider groups shown on the Providers tab; each can be restored to its defaults on its own.
enum GatewayProviderSection: String, CaseIterable, Identifiable {
    case codex
    case claude
    case antigravity
    case xaiDevin
    case multimedia

    var id: Self { self }

    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .xaiDevin: "xAI & Devin"
        case .multimedia: "Multimedia"
        }
    }

    /// Copies this section's default values into `options`, leaving other providers untouched.
    func restoreDefaults(_ options: inout GatewayProviderOptions) {
        let defaults = GatewayProviderOptions()
        switch self {
        case .codex:
            options.codexEnableApplyPatch = defaults.codexEnableApplyPatch
            options.codexOptimizeMultiAgentV2 = defaults.codexOptimizeMultiAgentV2
            options.codexWebSearchCacheEnabled = defaults.codexWebSearchCacheEnabled
            options.codexWebSearchCacheTTL = defaults.codexWebSearchCacheTTL
            options.codexWebSearchCacheLimit = defaults.codexWebSearchCacheLimit
            options.codexStreamBootstrapBuffering = defaults.codexStreamBootstrapBuffering
            options.codexStreamBootstrapTimeout = defaults.codexStreamBootstrapTimeout
            options.codexModelLevelCooling = defaults.codexModelLevelCooling
            options.codexUpstreamRequestCompression = defaults.codexUpstreamRequestCompression
            options.codexUpstreamRequestCompressionMinBytes = defaults.codexUpstreamRequestCompressionMinBytes
            options.codexWebsocketCompression = defaults.codexWebsocketCompression
            options.codexDisableCloaking = defaults.codexDisableCloaking
            options.codexOrphanDelegationCompatibility = defaults.codexOrphanDelegationCompatibility
            options.codexResponseSteering = defaults.codexResponseSteering
        case .claude:
            options.claudeShowCodexCommentary = defaults.claudeShowCodexCommentary
            options.claudeModelLevelCooling = defaults.claudeModelLevelCooling
            options.claudeToolSearch = defaults.claudeToolSearch
            options.claudeServerSideFallback = defaults.claudeServerSideFallback
            options.claudeDisableCloakMode = defaults.claudeDisableCloakMode
            options.claudeDisableCloakingModelList = defaults.claudeDisableCloakingModelList
            options.claudeSessionDatePinDays = defaults.claudeSessionDatePinDays
            options.claudeOAuthIncludeCreateAPIKey = defaults.claudeOAuthIncludeCreateAPIKey
        case .antigravity:
            options.antigravityCredits = defaults.antigravityCredits
            options.antigravityEndpointMode = defaults.antigravityEndpointMode
            options.antigravityConnectionPoolEnabled = defaults.antigravityConnectionPoolEnabled
            options.antigravitySkipRefreshOnTOSViolation = defaults.antigravitySkipRefreshOnTOSViolation
            options.antigravityTOSPauseWindow = defaults.antigravityTOSPauseWindow
            options.antigravitySignatureCacheEnabled = defaults.antigravitySignatureCacheEnabled
        case .xaiDevin:
            options.xaiInjectXSearch = defaults.xaiInjectXSearch
            options.devinModelLevelCooling = defaults.devinModelLevelCooling
        case .multimedia:
            options.disableImageGeneration = defaults.disableImageGeneration
            options.videoResultAuthCacheTTL = defaults.videoResultAuthCacheTTL
        }
    }
}

/// Copy for CLIProxyAPI `client:`, `upstream:`, `oauth.providers:` and `multimedia:` settings.
enum GatewayProvidersPresentation {
    static let defaultsSummary = "Defaults"
    static let customizedSummary = "Customized"
    static let webSearchCacheLimitStep = 64
    static let compressionMinBytesError = "Enter a size from 0 to 1048576 bytes."
    static let claudeSessionDatePinKVStoreCaption =
        "Applies only when the local KV store is disabled in Gateway › Network; otherwise session date pins persist permanently."

    static func title(_ ttl: GatewayWebSearchCacheTTL) -> String {
        switch ttl {
        case .oneHour: "1 hour"
        case .sixHours: "6 hours"
        case .twentyFourHours: "24 hours"
        case .seventyTwoHours: "72 hours"
        }
    }

    static func title(_ timeout: GatewayStreamBootstrapTimeout) -> String {
        switch timeout {
        case .unlimited: "No limit"
        case .tenSeconds: "10 seconds"
        case .twentySeconds: "20 seconds"
        case .thirtySeconds: "30 seconds"
        case .sixtySeconds: "60 seconds"
        }
    }

    static func title(_ mode: GatewayAntigravityEndpointMode) -> String {
        switch mode {
        case .v1internal: "v1internal (Default)"
        case .auto: "Auto"
        case .v1alpha: "v1alpha"
        }
    }

    static func helper(_ mode: GatewayAntigravityEndpointMode) -> String {
        switch mode {
        case .v1internal: "Use the standard v1internal upstream inference protocol."
        case .auto: "Stay on v1internal unless upstream migration or endpoint flags enable v1alpha for the account."
        case .v1alpha: "Prefer the v1alpha directory; auth, permission, location, and quota denials do not fall back."
        }
    }

    static func title(_ window: GatewayTOSPauseWindow) -> String {
        switch window {
        case .disabled: "Off"
        case .oneHour: "1 hour"
        case .sixHours: "6 hours"
        case .twelveHours: "12 hours"
        case .twentyFourHours: "24 hours"
        }
    }

    static func title(_ mode: GatewayImageGenerationMode) -> String {
        switch mode {
        case .enabled: "Enabled"
        case .chatDisabled: "Images API only"
        case .passthrough: "Passthrough"
        case .disabledAll: "Disabled everywhere"
        }
    }

    static func helper(_ mode: GatewayImageGenerationMode) -> String {
        switch mode {
        case .enabled: "Auto-inject hosted image_generation on supported routes and keep /v1/images/* enabled."
        case .chatDisabled: "Disable image_generation on chat and Responses endpoints while keeping /v1/images/* enabled."
        case .passthrough: "Forward non-image payloads unchanged without injecting, stripping, or validating image_generation; /v1/images/* stays enabled."
        case .disabledAll: "Disable image_generation on all routes and return 404 for /v1/images/*."
        }
    }

    static func title(_ ttl: GatewayVideoCacheTTL) -> String {
        switch ttl {
        case .oneHour: "1 hour"
        case .threeHours: "3 hours"
        case .sixHours: "6 hours"
        case .twelveHours: "12 hours"
        case .twentyFourHours: "24 hours"
        }
    }

    static func sessionDatePinLabel(_ days: Int) -> String {
        switch days {
        case ...0: "Off (1h continuity)"
        case 1: "1 day"
        default: "\(days) days"
        }
    }

    static func webSearchCacheLimitLabel(_ value: Int) -> String {
        "\(value) entries"
    }

    static func steppedWebSearchCacheLimit(_ value: Int) -> Int {
        GatewayPolicyFormat.stepped(value, step: webSearchCacheLimitStep,
                                    in: GatewayProviderOptions.codexWebSearchCacheLimitRange)
    }

    static let compressionMinBytesPresets: [GatewayPreset] = GatewayNetworkPresentation.compressionMinBytesPresets

    static func parseCompressionMinBytes(_ text: String) -> GatewayInputValidation<Int> {
        GatewayPolicyFormat.parseInteger(
            text, in: GatewayProviderOptions.codexUpstreamRequestCompressionMinBytesRange,
            message: compressionMinBytesError
        )
    }

    static func isDefault(_ section: GatewayProviderSection, _ options: GatewayProviderOptions) -> Bool {
        let normalized = options.normalized()
        var defaults = normalized
        section.restoreDefaults(&defaults)
        return defaults == normalized
    }

    static func isDefault(_ options: GatewayProviderOptions) -> Bool {
        options.normalized() == GatewayProviderOptions()
    }

    /// Lists what differs from the defaults in one provider group, or "Defaults".
    static func summary(_ section: GatewayProviderSection, _ options: GatewayProviderOptions) -> String {
        let normalized = options.normalized()
        let parts: [String]
        switch section {
        case .codex: parts = codexChanges(normalized)
        case .claude: parts = claudeChanges(normalized)
        case .antigravity: parts = antigravityChanges(normalized)
        case .xaiDevin: parts = xaiDevinChanges(normalized)
        case .multimedia: parts = multimediaChanges(normalized)
        }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return isDefault(section, normalized) ? defaultsSummary : customizedSummary
    }

    private static func codexChanges(_ o: GatewayProviderOptions) -> [String] {
        let defaults = GatewayProviderOptions()
        var parts: [String] = []
        if o.codexOptimizeMultiAgentV2 { parts.append("Multi-Agent v2") }
        if o.codexEnableApplyPatch { parts.append("apply_patch") }
        if o.codexModelLevelCooling { parts.append("model cooling") }
        if o.codexStreamBootstrapBuffering {
            if o.codexStreamBootstrapTimeout != defaults.codexStreamBootstrapTimeout {
                parts.append("bootstrap buffering \(o.codexStreamBootstrapTimeout.rawValue)")
            } else {
                parts.append("bootstrap buffering")
            }
        }
        if o.codexWebSearchCacheEnabled {
            if o.codexWebSearchCacheLimit != defaults.codexWebSearchCacheLimit {
                parts.append("search cache \(o.codexWebSearchCacheTTL.rawValue), \(o.codexWebSearchCacheLimit) entries")
            } else {
                parts.append("search cache \(o.codexWebSearchCacheTTL.rawValue)")
            }
        }
        if o.codexUpstreamRequestCompression {
            if o.codexUpstreamRequestCompressionMinBytes != defaults.codexUpstreamRequestCompressionMinBytes {
                parts.append("zstd ≥ \(GatewayPolicyFormat.bytesLabel(o.codexUpstreamRequestCompressionMinBytes))")
            } else {
                parts.append("zstd")
            }
        }
        if !o.codexWebsocketCompression { parts.append("no WebSocket deflate") }
        if o.codexDisableCloaking { parts.append("no cloaking") }
        if o.codexOrphanDelegationCompatibility { parts.append("orphan delegation") }
        if o.codexResponseSteering { parts.append("steering") }
        return parts
    }

    private static func claudeChanges(_ o: GatewayProviderOptions) -> [String] {
        let defaults = GatewayProviderOptions()
        var parts: [String] = []
        if o.claudeModelLevelCooling { parts.append("model cooling") }
        if o.claudeToolSearch { parts.append("tool_search") }
        if o.claudeServerSideFallback { parts.append("refusal fallback") }
        if o.claudeShowCodexCommentary { parts.append("commentary") }
        if o.claudeSessionDatePinDays != defaults.claudeSessionDatePinDays {
            parts.append("date pin \(sessionDatePinLabel(o.claudeSessionDatePinDays))")
        }
        if !o.claudeOAuthIncludeCreateAPIKey { parts.append("no create_api_key scope") }
        if o.claudeDisableCloakMode { parts.append("no cloaking") }
        if o.claudeDisableCloakingModelList { parts.append("original model IDs") }
        return parts
    }

    private static func antigravityChanges(_ o: GatewayProviderOptions) -> [String] {
        let defaults = GatewayProviderOptions()
        var parts: [String] = []
        if !o.antigravityCredits { parts.append("no credits") }
        if o.antigravityEndpointMode != defaults.antigravityEndpointMode { parts.append(title(o.antigravityEndpointMode)) }
        if o.antigravityConnectionPoolEnabled { parts.append("pooling") }
        if !o.antigravitySignatureCacheEnabled { parts.append("no signature checks") }
        if o.antigravitySkipRefreshOnTOSViolation { parts.append("skip refresh on TOS") }
        if o.antigravityTOSPauseWindow != defaults.antigravityTOSPauseWindow {
            parts.append("TOS pause \(o.antigravityTOSPauseWindow.rawValue)")
        }
        return parts
    }

    private static func xaiDevinChanges(_ o: GatewayProviderOptions) -> [String] {
        var parts: [String] = []
        if o.xaiInjectXSearch { parts.append("x_search") }
        if o.devinModelLevelCooling { parts.append("Devin model cooling") }
        return parts
    }

    private static func multimediaChanges(_ o: GatewayProviderOptions) -> [String] {
        let defaults = GatewayProviderOptions()
        var parts: [String] = []
        if o.disableImageGeneration != defaults.disableImageGeneration { parts.append(title(o.disableImageGeneration)) }
        if o.videoResultAuthCacheTTL != defaults.videoResultAuthCacheTTL {
            parts.append("video cache \(title(o.videoResultAuthCacheTTL))")
        }
        return parts
    }
}
