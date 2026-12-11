import Foundation
import Security

public struct GatewayConfiguration: Codable, Equatable, Sendable {
    public static let defaultEndpoint = "http://127.0.0.1:\(EmbeddedGatewaySettings.defaultPort)"
    public static let defaultPollSeconds = 30
    public static let pollRange = 15...300

    public var endpoint: String
    public var allowsRemote: Bool
    public var pollSeconds: Int

    public init(
        endpoint: String = Self.defaultEndpoint, allowsRemote: Bool = false,
        pollSeconds: Int = Self.defaultPollSeconds
    ) {
        self.endpoint = endpoint
        self.allowsRemote = allowsRemote
        self.pollSeconds = pollSeconds
    }

    public func validatedEndpoint() throws -> URL {
        guard var origin = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = origin.scheme?.lowercased(), let host = origin.host?.lowercased(),
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.percentEncodedPath.isEmpty || origin.percentEncodedPath == "/",
              origin.port.map({ (1...65_535).contains($0) }) ?? true,
              !host.isEmpty, host.utf8.allSatisfy({
                  (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58, 91, 93].contains($0)
              }) else {
            throw GatewayError.invalidEndpoint
        }
        let loopback = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        guard (loopback && (scheme == "http" || scheme == "https")) || (allowsRemote && scheme == "https") else {
            throw GatewayError.invalidEndpoint
        }
        origin.scheme = scheme
        origin.host = host
        origin.path = ""
        if origin.port == (scheme == "https" ? 443 : 80) { origin.port = nil }
        guard let url = origin.url else { throw GatewayError.invalidEndpoint }
        return url
    }

    public var pollingInterval: Int {
        min(max(Self.pollRange.lowerBound, pollSeconds), Self.pollRange.upperBound)
    }
}

public enum GatewayRoutingStrategy: String, Codable, Equatable, CaseIterable, Sendable {
    case roundRobin = "round-robin"
    case fillFirst = "fill-first"
    case weightedRoundRobin = "weighted-round-robin"
}

public enum GatewayAffinityRebindPolicy: String, Codable, Equatable, CaseIterable, Sendable {
    case any = "any"
    case quota = "quota"
    case never = "never"
}

public enum GatewaySessionAffinityTTL: String, Codable, Equatable, CaseIterable, Sendable {
    case thirtyMinutes = "30m"
    case oneHour = "1h"
    case twoHours = "2h"
    case sixHours = "6h"
    case twentyFourHours = "24h"
}

public struct GatewayRoutingOptions: Codable, Equatable, Sendable {
    public static let requestRetryRange = 0...5
    public static let maxRetryCredentialsRange = 0...50
    public static let maxRetryIntervalRange = 0...120
    public static let transientErrorCooldownSecondsRange = -1...3600
    public static let maxSessionAffinityRebindOnModels = 100

    public var strategy: GatewayRoutingStrategy
    public var sessionAffinity: Bool
    public var sessionAffinityTTL: GatewaySessionAffinityTTL
    public var sessionAffinitySubagents: Bool
    public var sessionAffinityRebindOn: GatewayAffinityRebindPolicy
    public var requestRetry: Int
    public var maxRetryInterval: Int
    public var disableCooling: Bool
    public var forceModelPrefix: Bool
    public var maxRetryCredentials: Int
    public var saveCooldownStatus: Bool
    public var transientErrorCooldownSeconds: Int
    public var sessionAffinityRebindOnModels: [String]

    public init(
        strategy: GatewayRoutingStrategy = .roundRobin,
        sessionAffinity: Bool = false,
        sessionAffinityTTL: GatewaySessionAffinityTTL = .oneHour,
        sessionAffinitySubagents: Bool = true,
        sessionAffinityRebindOn: GatewayAffinityRebindPolicy = .any,
        requestRetry: Int = 3,
        maxRetryInterval: Int = 30,
        disableCooling: Bool = false,
        forceModelPrefix: Bool = false,
        maxRetryCredentials: Int = 0,
        saveCooldownStatus: Bool = false,
        transientErrorCooldownSeconds: Int = 0,
        sessionAffinityRebindOnModels: [String] = []
    ) {
        self.strategy = strategy
        self.sessionAffinity = sessionAffinity
        self.sessionAffinityTTL = sessionAffinityTTL
        self.sessionAffinitySubagents = sessionAffinitySubagents
        self.sessionAffinityRebindOn = sessionAffinityRebindOn
        self.requestRetry = Self.clamp(requestRetry, to: Self.requestRetryRange)
        self.maxRetryInterval = Self.clamp(maxRetryInterval, to: Self.maxRetryIntervalRange)
        self.disableCooling = disableCooling
        self.forceModelPrefix = forceModelPrefix
        self.maxRetryCredentials = Self.clamp(maxRetryCredentials, to: Self.maxRetryCredentialsRange)
        self.saveCooldownStatus = saveCooldownStatus
        self.transientErrorCooldownSeconds = Self.clamp(
            transientErrorCooldownSeconds, to: Self.transientErrorCooldownSecondsRange
        )
        self.sessionAffinityRebindOnModels = Self.normalizeRebindModels(sessionAffinityRebindOnModels)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            strategy: (try? values.decodeIfPresent(GatewayRoutingStrategy.self, forKey: .strategy)) ?? .roundRobin,
            sessionAffinity: (try? values.decodeIfPresent(Bool.self, forKey: .sessionAffinity)) ?? false,
            sessionAffinityTTL: (try? values.decodeIfPresent(GatewaySessionAffinityTTL.self, forKey: .sessionAffinityTTL))
                ?? .oneHour,
            sessionAffinitySubagents: (try? values.decodeIfPresent(Bool.self, forKey: .sessionAffinitySubagents)) ?? true,
            sessionAffinityRebindOn: (try? values.decodeIfPresent(GatewayAffinityRebindPolicy.self, forKey: .sessionAffinityRebindOn))
                ?? .any,
            requestRetry: (try? values.decodeIfPresent(Int.self, forKey: .requestRetry)) ?? 3,
            maxRetryInterval: (try? values.decodeIfPresent(Int.self, forKey: .maxRetryInterval)) ?? 30,
            disableCooling: (try? values.decodeIfPresent(Bool.self, forKey: .disableCooling)) ?? false,
            forceModelPrefix: (try? values.decodeIfPresent(Bool.self, forKey: .forceModelPrefix)) ?? false,
            maxRetryCredentials: (try? values.decodeIfPresent(Int.self, forKey: .maxRetryCredentials)) ?? 0,
            saveCooldownStatus: (try? values.decodeIfPresent(Bool.self, forKey: .saveCooldownStatus)) ?? false,
            transientErrorCooldownSeconds: (try? values.decodeIfPresent(Int.self, forKey: .transientErrorCooldownSeconds)) ?? 0,
            sessionAffinityRebindOnModels: (try? values.decodeIfPresent([String].self, forKey: .sessionAffinityRebindOnModels)) ?? []
        )
    }

    public func normalized() -> GatewayRoutingOptions {
        GatewayRoutingOptions(
            strategy: strategy,
            sessionAffinity: sessionAffinity,
            sessionAffinityTTL: sessionAffinityTTL,
            sessionAffinitySubagents: sessionAffinitySubagents,
            sessionAffinityRebindOn: sessionAffinityRebindOn,
            requestRetry: requestRetry,
            maxRetryInterval: maxRetryInterval,
            disableCooling: disableCooling,
            forceModelPrefix: forceModelPrefix,
            maxRetryCredentials: maxRetryCredentials,
            saveCooldownStatus: saveCooldownStatus,
            transientErrorCooldownSeconds: transientErrorCooldownSeconds,
            sessionAffinityRebindOnModels: sessionAffinityRebindOnModels
        )
    }

    public static func sanitizeRebindModel(_ raw: String) -> String? {
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 160,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespaces.contains($0) }),
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func normalizeRebindModels(_ models: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(models.count, maxSessionAffinityRebindOnModels))
        for raw in models {
            guard result.count < maxSessionAffinityRebindOnModels else { break }
            guard let clean = sanitizeRebindModel(raw) else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(range.lowerBound, value), range.upperBound)
    }
}

public struct GatewayNetworkOptions: Codable, Equatable, Sendable {
    public static let maxProxyURLBytes = 512
    public static let tlsHandshakeTimeoutSecondsRange = 0...120
    public static let nonstreamKeepaliveIntervalRange = 0...120
    public static let streamKeepaliveSecondsRange = 0...120
    public static let streamBootstrapRetriesRange = 0...5
    public static let responseCompressionMinBytesRange = 0...1_048_576

    public var proxyURL: String
    public var tlsHandshakeTimeoutSeconds: Int
    public var passthroughHeaders: Bool
    public var nonstreamKeepaliveInterval: Int
    public var streamKeepaliveSeconds: Int
    public var streamBootstrapRetries: Int
    public var sendKeepaliveBeforeFirstToken: Bool
    public var responseCompressionEnabled: Bool
    public var responseCompressionMinBytes: Int
    public var kvStoreDisabled: Bool

    public init(
        proxyURL: String = "",
        tlsHandshakeTimeoutSeconds: Int = 0,
        passthroughHeaders: Bool = false,
        nonstreamKeepaliveInterval: Int = 0,
        streamKeepaliveSeconds: Int = 0,
        streamBootstrapRetries: Int = 0,
        sendKeepaliveBeforeFirstToken: Bool = false,
        responseCompressionEnabled: Bool = true,
        responseCompressionMinBytes: Int = 1024,
        kvStoreDisabled: Bool = false
    ) {
        self.proxyURL = Self.validatedProxyURL(proxyURL) ?? ""
        self.tlsHandshakeTimeoutSeconds = Self.clamp(tlsHandshakeTimeoutSeconds, to: Self.tlsHandshakeTimeoutSecondsRange)
        self.passthroughHeaders = passthroughHeaders
        self.nonstreamKeepaliveInterval = Self.clamp(nonstreamKeepaliveInterval, to: Self.nonstreamKeepaliveIntervalRange)
        self.streamKeepaliveSeconds = Self.clamp(streamKeepaliveSeconds, to: Self.streamKeepaliveSecondsRange)
        self.streamBootstrapRetries = Self.clamp(streamBootstrapRetries, to: Self.streamBootstrapRetriesRange)
        self.sendKeepaliveBeforeFirstToken = sendKeepaliveBeforeFirstToken
        self.responseCompressionEnabled = responseCompressionEnabled
        self.responseCompressionMinBytes = Self.clamp(
            responseCompressionMinBytes, to: Self.responseCompressionMinBytesRange
        )
        self.kvStoreDisabled = kvStoreDisabled
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            proxyURL: (try? values.decodeIfPresent(String.self, forKey: .proxyURL)) ?? "",
            tlsHandshakeTimeoutSeconds: (try? values.decodeIfPresent(Int.self, forKey: .tlsHandshakeTimeoutSeconds)) ?? 0,
            passthroughHeaders: (try? values.decodeIfPresent(Bool.self, forKey: .passthroughHeaders)) ?? false,
            nonstreamKeepaliveInterval: (try? values.decodeIfPresent(Int.self, forKey: .nonstreamKeepaliveInterval)) ?? 0,
            streamKeepaliveSeconds: (try? values.decodeIfPresent(Int.self, forKey: .streamKeepaliveSeconds)) ?? 0,
            streamBootstrapRetries: (try? values.decodeIfPresent(Int.self, forKey: .streamBootstrapRetries)) ?? 0,
            sendKeepaliveBeforeFirstToken: (try? values.decodeIfPresent(Bool.self, forKey: .sendKeepaliveBeforeFirstToken)) ?? false,
            responseCompressionEnabled: (try? values.decodeIfPresent(Bool.self, forKey: .responseCompressionEnabled)) ?? true,
            responseCompressionMinBytes: (try? values.decodeIfPresent(Int.self, forKey: .responseCompressionMinBytes)) ?? 1024,
            kvStoreDisabled: (try? values.decodeIfPresent(Bool.self, forKey: .kvStoreDisabled)) ?? false
        )
    }

    public func normalized() -> GatewayNetworkOptions {
        GatewayNetworkOptions(
            proxyURL: proxyURL,
            tlsHandshakeTimeoutSeconds: tlsHandshakeTimeoutSeconds,
            passthroughHeaders: passthroughHeaders,
            nonstreamKeepaliveInterval: nonstreamKeepaliveInterval,
            streamKeepaliveSeconds: streamKeepaliveSeconds,
            streamBootstrapRetries: streamBootstrapRetries,
            sendKeepaliveBeforeFirstToken: sendKeepaliveBeforeFirstToken,
            responseCompressionEnabled: responseCompressionEnabled,
            responseCompressionMinBytes: responseCompressionMinBytes,
            kvStoreDisabled: kvStoreDisabled
        )
    }

    public static func validatedProxyURL(_ raw: String) -> String? {
        if raw.isEmpty { return "" }
        guard raw.utf8.count <= maxProxyURLBytes,
              !raw.contains("@"),
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
                      || CharacterSet.newlines.contains($0)
                      || CharacterSet.whitespaces.contains($0)
              }) else {
            return nil
        }
        guard var components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "socks5", "socks5h"].contains(scheme),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              let host = components.host?.lowercased(),
              !host.isEmpty,
              !host.hasPrefix("-"), !host.hasSuffix("-"),
              !host.hasPrefix("."), !host.hasSuffix("."),
              host.utf8.allSatisfy({
                  (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58, 91, 93].contains($0)
              }) else {
            return nil
        }
        components.scheme = scheme
        components.host = host
        components.path = ""
        guard let normalized = components.url?.absoluteString,
              normalized.utf8.count <= maxProxyURLBytes else {
            return nil
        }
        return normalized
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(range.lowerBound, value), range.upperBound)
    }
}

public enum GatewayWebSearchCacheTTL: String, Codable, Equatable, CaseIterable, Sendable {
    case oneHour = "1h"
    case sixHours = "6h"
    case twentyFourHours = "24h"
    case seventyTwoHours = "72h"
}

public enum GatewayStreamBootstrapTimeout: String, Codable, Equatable, CaseIterable, Sendable {
    case unlimited = "0"
    case tenSeconds = "10s"
    case twentySeconds = "20s"
    case thirtySeconds = "30s"
    case sixtySeconds = "60s"
}

public enum GatewayAntigravityEndpointMode: String, Codable, Equatable, CaseIterable, Sendable {
    case v1internal = "v1internal"
    case auto = "auto"
    case v1alpha = "v1alpha"
}

public enum GatewayTOSPauseWindow: String, Codable, Equatable, CaseIterable, Sendable {
    case disabled = "0"
    case oneHour = "1h"
    case sixHours = "6h"
    case twelveHours = "12h"
    case twentyFourHours = "24h"
}

public enum GatewayImageGenerationMode: String, Codable, Equatable, CaseIterable, Sendable {
    case enabled = "false"
    case chatDisabled = "chat"
    case passthrough = "passthrough"
    case disabledAll = "true"

    var yamlScalar: String {
        switch self {
        case .enabled: "false"
        case .chatDisabled: "\"chat\""
        case .passthrough: "\"passthrough\""
        case .disabledAll: "true"
        }
    }
}

public enum GatewayVideoCacheTTL: String, Codable, Equatable, CaseIterable, Sendable {
    case oneHour = "1h"
    case threeHours = "3h"
    case sixHours = "6h"
    case twelveHours = "12h"
    case twentyFourHours = "24h"
}

public struct GatewayProviderOptions: Codable, Equatable, Sendable {
    public static let codexWebSearchCacheLimitRange = 64...4096
    public static let codexUpstreamRequestCompressionMinBytesRange = 0...1_048_576
    public static let claudeSessionDatePinDaysRange = 0...30

    // Codex
    public var codexEnableApplyPatch: Bool
    public var codexOptimizeMultiAgentV2: Bool
    public var codexWebSearchCacheEnabled: Bool
    public var codexWebSearchCacheTTL: GatewayWebSearchCacheTTL
    public var codexWebSearchCacheLimit: Int
    public var codexStreamBootstrapBuffering: Bool
    public var codexStreamBootstrapTimeout: GatewayStreamBootstrapTimeout
    public var codexModelLevelCooling: Bool
    public var codexUpstreamRequestCompression: Bool
    public var codexUpstreamRequestCompressionMinBytes: Int
    public var codexWebsocketCompression: Bool
    public var codexDisableCloaking: Bool
    public var codexOrphanDelegationCompatibility: Bool
    public var codexResponseSteering: Bool

    // Claude
    public var claudeShowCodexCommentary: Bool
    public var claudeModelLevelCooling: Bool
    public var claudeToolSearch: Bool
    public var claudeServerSideFallback: Bool
    public var claudeDisableCloakMode: Bool
    public var claudeDisableCloakingModelList: Bool
    public var claudeSessionDatePinDays: Int
    public var claudeOAuthIncludeCreateAPIKey: Bool

    // Antigravity
    public var antigravityCredits: Bool
    public var antigravityEndpointMode: GatewayAntigravityEndpointMode
    public var antigravityConnectionPoolEnabled: Bool
    public var antigravitySkipRefreshOnTOSViolation: Bool
    public var antigravityTOSPauseWindow: GatewayTOSPauseWindow
    public var antigravitySignatureCacheEnabled: Bool

    // xAI & Devin
    public var xaiInjectXSearch: Bool
    public var devinModelLevelCooling: Bool

    // Multimedia
    public var disableImageGeneration: GatewayImageGenerationMode
    public var videoResultAuthCacheTTL: GatewayVideoCacheTTL

    public init(
        codexEnableApplyPatch: Bool = false,
        codexOptimizeMultiAgentV2: Bool = false,
        codexWebSearchCacheEnabled: Bool = false,
        codexWebSearchCacheTTL: GatewayWebSearchCacheTTL = .twentyFourHours,
        codexWebSearchCacheLimit: Int = 1024,
        codexStreamBootstrapBuffering: Bool = false,
        codexStreamBootstrapTimeout: GatewayStreamBootstrapTimeout = .unlimited,
        codexModelLevelCooling: Bool = false,
        codexUpstreamRequestCompression: Bool = false,
        codexUpstreamRequestCompressionMinBytes: Int = 1024,
        codexWebsocketCompression: Bool = true,
        codexDisableCloaking: Bool = false,
        codexOrphanDelegationCompatibility: Bool = false,
        codexResponseSteering: Bool = false,
        claudeShowCodexCommentary: Bool = false,
        claudeModelLevelCooling: Bool = false,
        claudeToolSearch: Bool = false,
        claudeServerSideFallback: Bool = false,
        claudeDisableCloakMode: Bool = false,
        claudeDisableCloakingModelList: Bool = false,
        claudeSessionDatePinDays: Int = 7,
        claudeOAuthIncludeCreateAPIKey: Bool = true,
        antigravityCredits: Bool = true,
        antigravityEndpointMode: GatewayAntigravityEndpointMode = .v1internal,
        antigravityConnectionPoolEnabled: Bool = false,
        antigravitySkipRefreshOnTOSViolation: Bool = false,
        antigravityTOSPauseWindow: GatewayTOSPauseWindow = .disabled,
        antigravitySignatureCacheEnabled: Bool = true,
        xaiInjectXSearch: Bool = false,
        devinModelLevelCooling: Bool = false,
        disableImageGeneration: GatewayImageGenerationMode = .enabled,
        videoResultAuthCacheTTL: GatewayVideoCacheTTL = .threeHours
    ) {
        self.codexEnableApplyPatch = codexEnableApplyPatch
        self.codexOptimizeMultiAgentV2 = codexOptimizeMultiAgentV2
        self.codexWebSearchCacheEnabled = codexWebSearchCacheEnabled
        self.codexWebSearchCacheTTL = codexWebSearchCacheTTL
        self.codexWebSearchCacheLimit = Self.clamp(codexWebSearchCacheLimit, to: Self.codexWebSearchCacheLimitRange)
        self.codexStreamBootstrapBuffering = codexStreamBootstrapBuffering
        self.codexStreamBootstrapTimeout = codexStreamBootstrapTimeout
        self.codexModelLevelCooling = codexModelLevelCooling
        self.codexUpstreamRequestCompression = codexUpstreamRequestCompression
        self.codexUpstreamRequestCompressionMinBytes = Self.clamp(
            codexUpstreamRequestCompressionMinBytes, to: Self.codexUpstreamRequestCompressionMinBytesRange
        )
        self.codexWebsocketCompression = codexWebsocketCompression
        self.codexDisableCloaking = codexDisableCloaking
        self.codexOrphanDelegationCompatibility = codexOrphanDelegationCompatibility
        self.codexResponseSteering = codexResponseSteering
        self.claudeShowCodexCommentary = claudeShowCodexCommentary
        self.claudeModelLevelCooling = claudeModelLevelCooling
        self.claudeToolSearch = claudeToolSearch
        self.claudeServerSideFallback = claudeServerSideFallback
        self.claudeDisableCloakMode = claudeDisableCloakMode
        self.claudeDisableCloakingModelList = claudeDisableCloakingModelList
        self.claudeSessionDatePinDays = Self.clamp(claudeSessionDatePinDays, to: Self.claudeSessionDatePinDaysRange)
        self.claudeOAuthIncludeCreateAPIKey = claudeOAuthIncludeCreateAPIKey
        self.antigravityCredits = antigravityCredits
        self.antigravityEndpointMode = antigravityEndpointMode
        self.antigravityConnectionPoolEnabled = antigravityConnectionPoolEnabled
        self.antigravitySkipRefreshOnTOSViolation = antigravitySkipRefreshOnTOSViolation
        self.antigravityTOSPauseWindow = antigravityTOSPauseWindow
        self.antigravitySignatureCacheEnabled = antigravitySignatureCacheEnabled
        self.xaiInjectXSearch = xaiInjectXSearch
        self.devinModelLevelCooling = devinModelLevelCooling
        self.disableImageGeneration = disableImageGeneration
        self.videoResultAuthCacheTTL = videoResultAuthCacheTTL
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            codexEnableApplyPatch: (try? values.decodeIfPresent(Bool.self, forKey: .codexEnableApplyPatch)) ?? false,
            codexOptimizeMultiAgentV2: (try? values.decodeIfPresent(Bool.self, forKey: .codexOptimizeMultiAgentV2)) ?? false,
            codexWebSearchCacheEnabled: (try? values.decodeIfPresent(Bool.self, forKey: .codexWebSearchCacheEnabled)) ?? false,
            codexWebSearchCacheTTL: (try? values.decodeIfPresent(GatewayWebSearchCacheTTL.self, forKey: .codexWebSearchCacheTTL)) ?? .twentyFourHours,
            codexWebSearchCacheLimit: (try? values.decodeIfPresent(Int.self, forKey: .codexWebSearchCacheLimit)) ?? 1024,
            codexStreamBootstrapBuffering: (try? values.decodeIfPresent(Bool.self, forKey: .codexStreamBootstrapBuffering)) ?? false,
            codexStreamBootstrapTimeout: (try? values.decodeIfPresent(GatewayStreamBootstrapTimeout.self, forKey: .codexStreamBootstrapTimeout)) ?? .unlimited,
            codexModelLevelCooling: (try? values.decodeIfPresent(Bool.self, forKey: .codexModelLevelCooling)) ?? false,
            codexUpstreamRequestCompression: (try? values.decodeIfPresent(Bool.self, forKey: .codexUpstreamRequestCompression)) ?? false,
            codexUpstreamRequestCompressionMinBytes: (try? values.decodeIfPresent(Int.self, forKey: .codexUpstreamRequestCompressionMinBytes)) ?? 1024,
            codexWebsocketCompression: (try? values.decodeIfPresent(Bool.self, forKey: .codexWebsocketCompression)) ?? true,
            codexDisableCloaking: (try? values.decodeIfPresent(Bool.self, forKey: .codexDisableCloaking)) ?? false,
            codexOrphanDelegationCompatibility: (try? values.decodeIfPresent(Bool.self, forKey: .codexOrphanDelegationCompatibility)) ?? false,
            codexResponseSteering: (try? values.decodeIfPresent(Bool.self, forKey: .codexResponseSteering)) ?? false,
            claudeShowCodexCommentary: (try? values.decodeIfPresent(Bool.self, forKey: .claudeShowCodexCommentary)) ?? false,
            claudeModelLevelCooling: (try? values.decodeIfPresent(Bool.self, forKey: .claudeModelLevelCooling)) ?? false,
            claudeToolSearch: (try? values.decodeIfPresent(Bool.self, forKey: .claudeToolSearch)) ?? false,
            claudeServerSideFallback: (try? values.decodeIfPresent(Bool.self, forKey: .claudeServerSideFallback)) ?? false,
            claudeDisableCloakMode: (try? values.decodeIfPresent(Bool.self, forKey: .claudeDisableCloakMode)) ?? false,
            claudeDisableCloakingModelList: (try? values.decodeIfPresent(Bool.self, forKey: .claudeDisableCloakingModelList)) ?? false,
            claudeSessionDatePinDays: (try? values.decodeIfPresent(Int.self, forKey: .claudeSessionDatePinDays)) ?? 7,
            claudeOAuthIncludeCreateAPIKey: (try? values.decodeIfPresent(Bool.self, forKey: .claudeOAuthIncludeCreateAPIKey)) ?? true,
            antigravityCredits: (try? values.decodeIfPresent(Bool.self, forKey: .antigravityCredits)) ?? true,
            antigravityEndpointMode: (try? values.decodeIfPresent(GatewayAntigravityEndpointMode.self, forKey: .antigravityEndpointMode)) ?? .v1internal,
            antigravityConnectionPoolEnabled: (try? values.decodeIfPresent(Bool.self, forKey: .antigravityConnectionPoolEnabled)) ?? false,
            antigravitySkipRefreshOnTOSViolation: (try? values.decodeIfPresent(Bool.self, forKey: .antigravitySkipRefreshOnTOSViolation)) ?? false,
            antigravityTOSPauseWindow: (try? values.decodeIfPresent(GatewayTOSPauseWindow.self, forKey: .antigravityTOSPauseWindow)) ?? .disabled,
            antigravitySignatureCacheEnabled: (try? values.decodeIfPresent(Bool.self, forKey: .antigravitySignatureCacheEnabled)) ?? true,
            xaiInjectXSearch: (try? values.decodeIfPresent(Bool.self, forKey: .xaiInjectXSearch)) ?? false,
            devinModelLevelCooling: (try? values.decodeIfPresent(Bool.self, forKey: .devinModelLevelCooling)) ?? false,
            disableImageGeneration: (try? values.decodeIfPresent(GatewayImageGenerationMode.self, forKey: .disableImageGeneration)) ?? .enabled,
            videoResultAuthCacheTTL: (try? values.decodeIfPresent(GatewayVideoCacheTTL.self, forKey: .videoResultAuthCacheTTL)) ?? .threeHours
        )
    }

    public func normalized() -> GatewayProviderOptions {
        GatewayProviderOptions(
            codexEnableApplyPatch: codexEnableApplyPatch,
            codexOptimizeMultiAgentV2: codexOptimizeMultiAgentV2,
            codexWebSearchCacheEnabled: codexWebSearchCacheEnabled,
            codexWebSearchCacheTTL: codexWebSearchCacheTTL,
            codexWebSearchCacheLimit: codexWebSearchCacheLimit,
            codexStreamBootstrapBuffering: codexStreamBootstrapBuffering,
            codexStreamBootstrapTimeout: codexStreamBootstrapTimeout,
            codexModelLevelCooling: codexModelLevelCooling,
            codexUpstreamRequestCompression: codexUpstreamRequestCompression,
            codexUpstreamRequestCompressionMinBytes: codexUpstreamRequestCompressionMinBytes,
            codexWebsocketCompression: codexWebsocketCompression,
            codexDisableCloaking: codexDisableCloaking,
            codexOrphanDelegationCompatibility: codexOrphanDelegationCompatibility,
            codexResponseSteering: codexResponseSteering,
            claudeShowCodexCommentary: claudeShowCodexCommentary,
            claudeModelLevelCooling: claudeModelLevelCooling,
            claudeToolSearch: claudeToolSearch,
            claudeServerSideFallback: claudeServerSideFallback,
            claudeDisableCloakMode: claudeDisableCloakMode,
            claudeDisableCloakingModelList: claudeDisableCloakingModelList,
            claudeSessionDatePinDays: claudeSessionDatePinDays,
            claudeOAuthIncludeCreateAPIKey: claudeOAuthIncludeCreateAPIKey,
            antigravityCredits: antigravityCredits,
            antigravityEndpointMode: antigravityEndpointMode,
            antigravityConnectionPoolEnabled: antigravityConnectionPoolEnabled,
            antigravitySkipRefreshOnTOSViolation: antigravitySkipRefreshOnTOSViolation,
            antigravityTOSPauseWindow: antigravityTOSPauseWindow,
            antigravitySignatureCacheEnabled: antigravitySignatureCacheEnabled,
            xaiInjectXSearch: xaiInjectXSearch,
            devinModelLevelCooling: devinModelLevelCooling,
            disableImageGeneration: disableImageGeneration,
            videoResultAuthCacheTTL: videoResultAuthCacheTTL
        )
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(range.lowerBound, value), range.upperBound)
    }
}

public enum GatewayOAuthChannel: String, Codable, Equatable, CaseIterable, Identifiable, Sendable {
    case codex
    case claude
    case antigravity
    case vertex
    case aistudio
    case kimi
    case kimiAI = "kimi-ai"
    case xai
    case meta
    case copilot
    case devin

    public var id: String { rawValue }
}

public struct GatewayModelAliasRule: Codable, Equatable, Identifiable, Sendable {
    public var channel: GatewayOAuthChannel
    public var name: String
    public var alias: String
    public var displayName: String?
    public var fork: Bool
    public var forceMapping: Bool

    public var id: String { "\(channel.rawValue):\(name)->\(alias)" }

    public init(
        channel: GatewayOAuthChannel,
        name: String,
        alias: String,
        displayName: String? = nil,
        fork: Bool = false,
        forceMapping: Bool = false
    ) {
        self.channel = channel
        self.name = name
        self.alias = alias
        self.displayName = displayName
        self.fork = fork
        self.forceMapping = forceMapping
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.channel = try values.decode(GatewayOAuthChannel.self, forKey: .channel)
        self.name = try values.decode(String.self, forKey: .name)
        self.alias = try values.decode(String.self, forKey: .alias)
        self.displayName = try? values.decodeIfPresent(String.self, forKey: .displayName)
        self.fork = (try? values.decodeIfPresent(Bool.self, forKey: .fork)) ?? false
        self.forceMapping = (try? values.decodeIfPresent(Bool.self, forKey: .forceMapping)) ?? false
    }
}

public struct GatewayExcludedModelRule: Codable, Equatable, Identifiable, Sendable {
    public var channel: GatewayOAuthChannel
    public var pattern: String

    public var id: String { "\(channel.rawValue):\(pattern)" }

    public init(channel: GatewayOAuthChannel, pattern: String) {
        self.channel = channel
        self.pattern = pattern
    }
}

public struct GatewayModelRulesOptions: Codable, Equatable, Sendable {
    public static let maxAliases = 100
    public static let maxExcludedModels = 200
    public static let maxModelTokenBytes = 160
    public static let maxDisplayNameBytes = 120

    public var aliases: [GatewayModelAliasRule]
    public var excludedModels: [GatewayExcludedModelRule]

    private enum CodingKeys: String, CodingKey {
        case aliases
        case excludedModels
    }

    public init(
        aliases: [GatewayModelAliasRule] = [],
        excludedModels: [GatewayExcludedModelRule] = []
    ) {
        self.aliases = Self.normalizeAliases(aliases)
        self.excludedModels = Self.normalizeExcludedModels(excludedModels)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedAliases = Self.decodeLossyArray(GatewayModelAliasRule.self, from: values, forKey: .aliases)
        let decodedExclusions = Self.decodeLossyArray(GatewayExcludedModelRule.self, from: values, forKey: .excludedModels)
        self.init(aliases: decodedAliases, excludedModels: decodedExclusions)
    }

    public func normalized() -> GatewayModelRulesOptions {
        GatewayModelRulesOptions(aliases: aliases, excludedModels: excludedModels)
    }

    public static func sanitizeModelToken(_ raw: String, allowWildcard: Bool) -> String? {
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxModelTokenBytes,
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        if !allowWildcard, trimmed.contains("*") {
            return nil
        }
        return trimmed
    }

    public static func sanitizeDisplayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxDisplayNameBytes else {
            return nil
        }
        return trimmed
    }

    private static func normalizeAliases(_ rules: [GatewayModelAliasRule]) -> [GatewayModelAliasRule] {
        var seen: Set<String> = []
        var result: [GatewayModelAliasRule] = []
        result.reserveCapacity(min(rules.count, maxAliases))
        for rule in rules {
            guard result.count < maxAliases else { break }
            guard let cleanName = sanitizeModelToken(rule.name, allowWildcard: false),
                  let cleanAlias = sanitizeModelToken(rule.alias, allowWildcard: false),
                  cleanName != cleanAlias else {
                continue
            }
            let cleanDisplayName = sanitizeDisplayName(rule.displayName)
            let dedupeKey = "\(rule.channel.rawValue)\0\(cleanAlias.lowercased())"
            if seen.insert(dedupeKey).inserted {
                result.append(GatewayModelAliasRule(
                    channel: rule.channel,
                    name: cleanName,
                    alias: cleanAlias,
                    displayName: cleanDisplayName,
                    fork: rule.fork,
                    forceMapping: rule.forceMapping
                ))
            }
        }
        return result
    }

    private static func normalizeExcludedModels(_ rules: [GatewayExcludedModelRule]) -> [GatewayExcludedModelRule] {
        var seen: Set<String> = []
        var result: [GatewayExcludedModelRule] = []
        result.reserveCapacity(min(rules.count, maxExcludedModels))
        for rule in rules {
            guard result.count < maxExcludedModels else { break }
            guard let cleanPattern = sanitizeModelToken(rule.pattern, allowWildcard: true) else {
                continue
            }
            let dedupeKey = "\(rule.channel.rawValue)\0\(cleanPattern.lowercased())"
            if seen.insert(dedupeKey).inserted {
                result.append(GatewayExcludedModelRule(channel: rule.channel, pattern: cleanPattern))
            }
        }
        return result
    }

    private static func decodeLossyArray<T: Decodable>(
        _ type: T.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> [T] {
        guard var list = try? container.nestedUnkeyedContainer(forKey: key) else { return [] }
        var items: [T] = []
        while !list.isAtEnd {
            if let value = try? list.decode(T.self) {
                items.append(value)
            } else {
                _ = try? list.decode(IgnoredJSONValue.self)
            }
        }
        return items
    }

    private struct IgnoredJSONValue: Decodable {}
}

public struct EmbeddedGatewaySettings: Codable, Equatable, Sendable {
    public static let defaultPort = 58_433
    public static let portRange = 1...65_535
    fileprivate static let proxyPortKey = CodingUserInfoKey(rawValue: "frontDoorProxyPort")!

    public static func nonCollidingDefaultPort(avoiding proxyPort: Int) -> Int {
        proxyPort == defaultPort ? defaultPort + 1 : defaultPort
    }

    public func conflictsWithProxyPort(_ proxyPort: Int) -> Bool { port == proxyPort }

    public var embeddedGatewayEnabled: Bool
    public var port: Int
    public var pollSeconds: Int
    public private(set) var schemaVersion = 2
    public var routing: GatewayRoutingOptions
    public var network: GatewayNetworkOptions
    public var providers: GatewayProviderOptions
    public var modelRules: GatewayModelRulesOptions

    public init(
        embeddedGatewayEnabled: Bool = true,
        port: Int = Self.defaultPort,
        pollSeconds: Int = GatewayConfiguration.defaultPollSeconds,
        routing: GatewayRoutingOptions = .init(),
        network: GatewayNetworkOptions = .init(),
        providers: GatewayProviderOptions = .init(),
        modelRules: GatewayModelRulesOptions = .init()
    ) {
        self.embeddedGatewayEnabled = embeddedGatewayEnabled
        self.port = port
        self.pollSeconds = pollSeconds
        self.routing = routing.normalized()
        self.network = network.normalized()
        self.providers = providers.normalized()
        self.modelRules = modelRules.normalized()
    }

    private enum LegacyCodingKeys: String, CodingKey { case engine }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let legacyValues = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let version = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let wasGateway = (try? legacyValues.decodeIfPresent(String.self, forKey: .engine)) == "gateway"
        let upgradesLegacyEngine = version < 2 && !wasGateway
        let enabled = !upgradesLegacyEngine
            ? try values.decodeIfPresent(Bool.self, forKey: .embeddedGatewayEnabled) ?? true
            : true
        let decodedPort = try values.decodeIfPresent(Int.self, forKey: .port)
        var port = decodedPort ?? Self.defaultPort
        if (upgradesLegacyEngine || decodedPort == nil),
           let proxyPort = decoder.userInfo[Self.proxyPortKey] as? Int,
           port == proxyPort, Self.portRange.contains(port) {
            port = Self.nonCollidingDefaultPort(avoiding: proxyPort)
        }
        self.init(
            embeddedGatewayEnabled: enabled,
            port: port,
            pollSeconds: try values.decodeIfPresent(Int.self, forKey: .pollSeconds)
                ?? GatewayConfiguration.defaultPollSeconds,
            routing: try values.decodeIfPresent(GatewayRoutingOptions.self, forKey: .routing) ?? .init(),
            network: (try? values.decodeIfPresent(GatewayNetworkOptions.self, forKey: .network)) ?? .init(),
            providers: (try? values.decodeIfPresent(GatewayProviderOptions.self, forKey: .providers)) ?? .init(),
            modelRules: (try? values.decodeIfPresent(GatewayModelRulesOptions.self, forKey: .modelRules)) ?? .init()
        )
        schemaVersion = max(schemaVersion, version)
    }

    public var connection: GatewayConfiguration {
        GatewayConfiguration(endpoint: "http://127.0.0.1:\(port)", pollSeconds: pollSeconds)
    }
}

/// Separate from the existing proxy settings. This file never contains a management key.
public struct GatewaySettingsStore: Sendable {
    private let url: URL

    public init(url: URL = AppPaths.supportDir().appendingPathComponent("gateway-settings.json")) {
        self.url = url
    }

    public func load() throws -> EmbeddedGatewaySettings? {
        try load(avoidingProxyPort: nil)
    }

    public func load(avoidingProxyPort proxyPort: Int?) throws -> EmbeddedGatewaySettings? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw GatewayError.settingsUnavailable
        }
        let decoder = JSONDecoder()
        decoder.userInfo[EmbeddedGatewaySettings.proxyPortKey] = proxyPort
        guard let configuration = try? decoder.decode(EmbeddedGatewaySettings.self, from: data),
              EmbeddedGatewaySettings.portRange.contains(configuration.port) else {
            throw GatewayError.settingsUnavailable
        }
        return configuration
    }

    public func loadOrDefault(avoidingProxyPort proxyPort: Int? = nil) throws -> EmbeddedGatewaySettings {
        if let configuration = try load(avoidingProxyPort: proxyPort) { return configuration }
        let port = proxyPort.map(EmbeddedGatewaySettings.nonCollidingDefaultPort(avoiding:))
            ?? EmbeddedGatewaySettings.defaultPort
        return EmbeddedGatewaySettings(port: port)
    }

    static func configuredProxyPort(in supportDirectory: URL) -> Int {
        SettingsStore.readSettings(from: supportDirectory.appendingPathComponent("settings.json"))?.proxyPort
            ?? Settings.defaultProxyPort
    }

    public func save(_ configuration: EmbeddedGatewaySettings) throws {
        guard EmbeddedGatewaySettings.portRange.contains(configuration.port) else { throw GatewayError.invalidEndpoint }
        var normalized = configuration
        normalized.pollSeconds = configuration.connection.pollingInterval
        normalized.routing = configuration.routing.normalized()
        normalized.network = configuration.network.normalized()
        normalized.providers = configuration.providers.normalized()
        normalized.modelRules = configuration.modelRules.normalized()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(normalized).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw GatewayError.settingsUnavailable
        }
    }
}

protocol EmbeddedGatewayKeyStore: Sendable {
    func readEmbedded() throws -> String?
    func saveEmbedded(_ key: String) throws
    func readEmbeddedClient() throws -> String?
    func saveEmbeddedClient(_ key: String) throws -> String
}

/// Dedicated Keychain seam for the local T3 Code Quota Hub compatibility bridge.
/// Kept separate from both the embedded gateway management key and inference client key.
public protocol QuotaHubKeyStore: Sendable {
    func readQuotaHubKey() throws -> String?
    func saveQuotaHubKey(_ key: String) throws -> String
}

public extension QuotaHubKeyStore {
    func ensureQuotaHubKey() throws -> String {
        if let existing = try readQuotaHubKey() { return existing }
        return try saveQuotaHubKey(GatewaySecret.generate())
    }
}

enum GatewaySecret {
    static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw GatewayError.keychainUnavailable
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func decodeHex(_ value: String) -> [UInt8]? {
        let hex = Array(value.utf8)
        guard hex.count == 64 else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let high = nibble(hex[index]), let low = nibble(hex[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

public struct GatewayKeychain: Sendable, EmbeddedGatewayKeyStore, QuotaHubKeyStore {
    private static let embeddedClientAccount = "embedded-gateway-client"
    private static let quotaHubClientAccount = "quota-hub-client"

    public init() {}

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.codexswap.cliproxyapi.management.v1",
            kSecAttrAccount as String: account,
        ]
    }

    public func read(for endpoint: URL) throws -> String? {
        try read(account: endpoint.absoluteString)
    }

    func readEmbedded() throws -> String? {
        try read(account: "embedded-gateway")
    }

    func readEmbeddedClient() throws -> String? {
        try readHexKey(account: Self.embeddedClientAccount)
    }

    func saveEmbeddedClient(_ key: String) throws -> String {
        try saveHexKey(key, account: Self.embeddedClientAccount)
    }

    public func readQuotaHubKey() throws -> String? {
        try readHexKey(account: Self.quotaHubClientAccount)
    }

    public func saveQuotaHubKey(_ key: String) throws -> String {
        try saveHexKey(key, account: Self.quotaHubClientAccount)
    }

    private func readHexKey(account: String) throws -> String? {
        guard let key = try read(account: account) else { return nil }
        guard GatewaySecret.decodeHex(key) != nil else { throw GatewayError.keychainUnavailable }
        return key
    }

    private func saveHexKey(_ key: String, account: String) throws -> String {
        guard GatewaySecret.decodeHex(key) != nil else { throw GatewayError.keychainUnavailable }
        var item = query(account: account)
        item[kSecValueData as String] = Data(key.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecSuccess { return key }
        if status == errSecDuplicateItem, let existing = try readHexKey(account: account) { return existing }
        throw GatewayError.keychainUnavailable
    }

    private func read(account: String) throws -> String? {
        var find = query(account: account)
        find[kSecReturnData as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8), CLIProxyAPIClient.isValidManagementKey(key) else {
            throw GatewayError.keychainUnavailable
        }
        return key
    }

    public func save(_ key: String, for endpoint: URL) throws {
        try save(key, account: endpoint.absoluteString)
    }

    func saveEmbedded(_ key: String) throws {
        try save(key, account: "embedded-gateway")
    }

    private func save(_ key: String, account: String) throws {
        guard CLIProxyAPIClient.isValidManagementKey(key) else { throw GatewayError.invalidManagementKey }
        let match = query(account: account)
        let value: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        let updated = SecItemUpdate(match as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound,
              SecItemAdd(match.merging(value) { current, _ in current } as CFDictionary, nil) == errSecSuccess else {
            throw GatewayError.keychainUnavailable
        }
    }
}
