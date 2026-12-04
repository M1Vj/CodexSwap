import Foundation
import SwapKit

/// Copy and validation for CLIProxyAPI `requests:` and `server.response-compression` settings.
enum GatewayNetworkPresentation {
    static let proxyURLError = "Enter an http, https, socks5, or socks5h URL without embedded credentials."
    static let proxyURLPrompt = "socks5://127.0.0.1:1080"
    static let proxyURLHelp = "Route every upstream request through this proxy. Leave empty for a direct connection."
    static let directConnection = "Direct connection"
    static let heartbeatNeedsKeepaliveCaption = "Turn on SSE keep-alive to send a heartbeat before the first token."
    static let compressionMinBytesError = "Enter a size from 0 to 1048576 bytes."
    static let compressionMinBytesNonStreamingCaption =
        "Applies to non-streaming responses; SSE streams compress regardless of size."
    static let kvStoreDisabledTitle = "Disable local KV store (in-memory only)"
    static let kvStoreDisabledHelp =
        "When enabled, thought signatures and Claude session date pins stay in memory instead of persisting in local bbolt storage."
    static let compressionMinBytesPresets: [GatewayPreset] = [256, 1024, 4096, 16_384, 65_536].map {
        GatewayPreset(value: $0, title: GatewayPolicyFormat.bytesLabel($0))
    }

    /// Trims surrounding whitespace, then applies the gateway's proxy URL rules. Empty clears the proxy.
    static func validateProxyURL(_ raw: String) -> GatewayInputValidation<String> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = GatewayNetworkOptions.validatedProxyURL(trimmed) else {
            return .invalid(proxyURLError)
        }
        return .valid(normalized)
    }

    static func proxyLabel(_ proxyURL: String) -> String {
        proxyURL.isEmpty ? directConnection : proxyURL
    }

    static func steppedSeconds(_ value: Int) -> Int {
        GatewayPolicyFormat.stepped(value, step: GatewayPolicyFormat.secondsStep,
                                    in: GatewayNetworkOptions.tlsHandshakeTimeoutSecondsRange)
    }

    static func parseCompressionMinBytes(_ text: String) -> GatewayInputValidation<Int> {
        GatewayPolicyFormat.parseInteger(text, in: GatewayNetworkOptions.responseCompressionMinBytesRange,
                                         message: compressionMinBytesError)
    }

    static func heartbeatAvailable(_ options: GatewayNetworkOptions) -> Bool {
        options.streamKeepaliveSeconds > 0
    }

    static func bootstrapRetriesLabel(_ value: Int) -> String {
        switch value {
        case ...0: "No retries"
        case 1: "1 retry"
        default: "\(value) retries"
        }
    }

    static func summary(_ options: GatewayNetworkOptions) -> String {
        let network = options.normalized()
        var parts = [network.proxyURL.isEmpty ? directConnection : "Proxy"]
        parts.append(network.streamKeepaliveSeconds == 0
                     ? "SSE keep-alive off"
                     : "SSE keep-alive \(GatewayPolicyFormat.duration(network.streamKeepaliveSeconds))")
        parts.append(network.responseCompressionEnabled
                     ? "compression ≥ \(GatewayPolicyFormat.bytesLabel(network.responseCompressionMinBytes))"
                     : "compression off")
        if network.kvStoreDisabled {
            parts.append("in-memory KV")
        }
        return parts.joined(separator: " · ")
    }

    static func isDefault(_ options: GatewayNetworkOptions) -> Bool {
        options.normalized() == GatewayNetworkOptions()
    }
}
