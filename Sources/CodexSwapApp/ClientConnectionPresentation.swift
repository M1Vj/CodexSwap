import Foundation
import SwapKit

struct ClientEndpoint: Identifiable, Equatable {
    let id: String
    let title: String
    let url: String
    let detail: String
}

struct ClientSetupSnippet: Identifiable, Equatable {
    let id: String
    let title: String
    let language: String
    let body: String
}

enum ClientConnectionPresentation {
    static let apiKeyEnvironmentVariable = "CODEXSWAP_API_KEY"
    static let maskedKey = "••••••••••••"
    static let revealDuration: Duration = .seconds(30)
    static let modelPlaceholder = "<model-id>"
    static let codexFrontDoorPath = "/backend-api/codex"
    static let environmentHint = "Copy the key, then run export \(apiKeyEnvironmentVariable)=… in your shell profile. Snippets read the key from that variable and never contain it."

    /// Same loopback URLs `GatewaySupervisor.clientAccess()` returns, without touching the Keychain.
    static func endpoints(port: Int, codexProxyURL: URL?) -> [ClientEndpoint] {
        let base = "http://127.0.0.1:\(port)"
        return [
            ClientEndpoint(id: "openai", title: "OpenAI / Responses", url: "\(base)/v1",
                           detail: "Chat Completions, Responses, and /v1/models"),
            ClientEndpoint(id: "anthropic", title: "Anthropic", url: base,
                           detail: "Messages API root for Claude-compatible clients"),
            ClientEndpoint(id: "gemini", title: "Gemini", url: "\(base)/v1beta",
                           detail: "Gemini generateContent API"),
            ClientEndpoint(id: "codex", title: "Codex front door", url: codexFrontDoor(proxyURL: codexProxyURL),
                           detail: "CodexSwap's local proxy; Codex routing uses this automatically"),
        ]
    }

    static func endpoints(access: GatewayClientAccess, codexProxyURL: URL?) -> [ClientEndpoint] {
        endpoints(port: port(of: access) ?? EmbeddedGatewaySettings.defaultPort, codexProxyURL: codexProxyURL)
    }

    static func codexFrontDoor(proxyURL: URL?) -> String {
        if let proxyURL, let host = proxyURL.host, let port = proxyURL.port {
            return "http://\(host):\(port)\(codexFrontDoorPath)"
        }
        return "http://127.0.0.1:\(SwapKit.Settings.defaultProxyPort)\(codexFrontDoorPath)"
    }

    static func isSafeSnippetModelID(_ id: String) -> Bool {
        !id.unicodeScalars.contains(where: CharacterSet.newlines.contains)
            && id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,159}$"#, options: .regularExpression) != nil
    }

    static func snippets(port: Int, model: String? = nil) -> [ClientSetupSnippet] {
        let base = "http://127.0.0.1:\(port)"
        let chosenModel = model.flatMap { isSafeSnippetModelID($0) ? $0 : nil } ?? modelPlaceholder
        let env = apiKeyEnvironmentVariable
        return [
            ClientSetupSnippet(id: "claude-code", title: "Claude Code", language: "shell", body: """
            export ANTHROPIC_BASE_URL="\(base)"
            export ANTHROPIC_AUTH_TOKEN="$\(env)"
            claude --model "\(chosenModel)"
            """),
            ClientSetupSnippet(id: "codex", title: "Codex", language: "toml", body: """
            # ~/.codex/config.toml
            model = "\(chosenModel)"
            model_provider = "codexswap-gateway"

            [model_providers.codexswap-gateway]
            name = "CodexSwap Gateway"
            base_url = "\(base)/v1"
            env_key = "\(env)"
            wire_api = "responses"
            """),
            ClientSetupSnippet(id: "opencode", title: "OpenCode", language: "json", body: """
            {
              "$schema": "https://opencode.ai/config.json",
              "provider": {
                "codexswap": {
                  "npm": "@ai-sdk/openai-compatible",
                  "name": "CodexSwap Gateway",
                  "options": {
                    "baseURL": "\(base)/v1",
                    "apiKey": "{env:\(env)}"
                  },
                  "models": { "\(chosenModel)": {} }
                }
              }
            }
            """),
            ClientSetupSnippet(id: "openai-sdk", title: "OpenAI SDK (Python)", language: "python", body: """
            import os
            from openai import OpenAI

            client = OpenAI(base_url="\(base)/v1", api_key=os.environ["\(env)"])
            reply = client.responses.create(model="\(chosenModel)", input="Hello")
            """),
            ClientSetupSnippet(id: "curl", title: "curl", language: "shell", body: """
            curl \(base)/v1/models \\
              -H "Authorization: Bearer $\(env)"
            """),
        ]
    }

    static func revealButtonTitle(isRevealed: Bool) -> String {
        isRevealed ? "Hide" : "Reveal"
    }

    static func displayedKey(_ key: String?, isRevealed: Bool) -> String {
        guard isRevealed, let key, !key.isEmpty else { return maskedKey }
        return key
    }

    private static func port(of access: GatewayClientAccess) -> Int? {
        URLComponents(string: access.baseURL)?.port
    }
}
