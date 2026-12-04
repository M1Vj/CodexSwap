import Foundation

public struct GatewayOAuthProvider: Equatable, Sendable {
    public let id: String
    public let name: String

    public static let builtIn: [Self] = [
        .init(id: "codex", name: "Codex"),
        .init(id: "claude", name: "Claude"),
        .init(id: "antigravity", name: "Antigravity"),
        .init(id: "kimi", name: "Kimi"),
        .init(id: "kimi-ai", name: "Kimi.ai"),
        .init(id: "xai", name: "xAI"),
        .init(id: "copilot", name: "GitHub Copilot"),
        .init(id: "devin", name: "Devin"),
        .init(id: "meta", name: "Meta"),
    ]

    static func installed(in body: Data, excluding key: String) -> [Self] {
        struct Plugin: Decodable {
            let effective_enabled: Bool
            let supports_oauth: Bool
            let oauth_provider: String
            let oauth_providers: [String]?
        }
        struct Response: Decodable { let plugins: [Plugin] }
        guard let response = try? JSONDecoder().decode(Response.self, from: body) else { return [] }
        let ids = response.plugins.filter { $0.effective_enabled && $0.supports_oauth }.flatMap {
            [$0.oauth_provider] + ($0.oauth_providers ?? [])
        }
        let builtInIDs = Set(builtIn.map(\.id))
        return Set(ids).filter {
            !builtInIDs.contains($0.lowercased()) && !$0.contains(key)
                && $0.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil
        }.sorted().map { .init(id: $0, name: $0) }
    }
}

public struct GatewayOAuthSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum Presentation: Equatable, Sendable {
        case browser
        case device(code: String?)
    }

    public let url: URL
    public let presentation: Presentation
    let state: String
    let expiresAt: ContinuousClock.Instant
    public var description: String { "GatewayOAuthSession" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// A management capability issued for a single running supervisor instance.
public struct GatewayAccountManagement: Sendable {
    typealias Request = @Sendable (String, String, [URLQueryItem], Data?) async throws -> Data
    private let request: Request

    init(request: @escaping Request) { self.request = request }

    public func startOAuth(_ provider: GatewayOAuthProvider) async throws -> GatewayOAuthSession {
        struct Start: Encodable {
            let provider: String
            let is_webui: Bool
        }
        struct Response: Decodable {
            let status: String
            let url: String
            let state: String
            let flow: String?
            let user_code: String?
            let expires_in: Int?
        }
        let data = try JSONEncoder().encode(Start(provider: provider.id, is_webui: false))
        let response: Response
        do {
            response = try decode(Response.self, from: await request("POST", "oauth/auth-url", [], data))
        } catch GatewayError.accountConflict where ["codex", "claude", "antigravity"].contains(provider.id) {
            throw GatewayError.oauthCallbackUnavailable
        }
        guard response.status == "ok",
              !response.state.contains(".."),
              response.state.range(of: #"^[a-zA-Z0-9_.-]{1,128}$"#, options: .regularExpression) != nil else {
            throw GatewayError.invalidResponse
        }
        guard let url = URL(string: response.url), url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty, url.user == nil, url.password == nil else {
            _ = try? await cancel(state: response.state)
            throw GatewayError.invalidResponse
        }
        let code = response.user_code.flatMap {
            $0.range(of: #"^[a-zA-Z0-9 -]{1,64}$"#, options: .regularExpression) != nil ? $0 : nil
        }
        let presentation: GatewayOAuthSession.Presentation =
            response.flow == "device" || code != nil ? .device(code: code) : .browser
        let seconds = min(300, max(1, response.expires_in ?? 300))
        return GatewayOAuthSession(url: url, presentation: presentation, state: response.state,
                                   expiresAt: .now + .seconds(seconds))
    }

    public func waitForOAuth(_ session: GatewayOAuthSession) async throws {
        try await waitForOAuth(session, deadline: session.expiresAt, interval: .seconds(1))
    }

    func waitForOAuth(_ session: GatewayOAuthSession, deadline: ContinuousClock.Instant, interval: Duration) async throws {
        do {
            while .now < deadline {
                try Task.checkCancellation()
                let result = try await status(session)
                try Task.checkCancellation()
                guard .now < deadline else { throw GatewayError.oauthTimedOut }
                if result == "ok" { return }
                guard result == "wait" else { throw GatewayError.oauthFailed }
                try await Task.sleep(until: min(deadline, .now + interval), clock: .continuous)
            }
            throw GatewayError.oauthTimedOut
        } catch {
            // The waiting task may already be cancelled. Use a fresh task for the DELETE.
            _ = await Task.detached { try? await cancelOAuth(session) }.value
            throw error
        }
    }

    func status(_ session: GatewayOAuthSession) async throws -> String {
        let data = try await request("GET", "oauth/status", stateQuery(session.state), nil)
        return try decode(Status.self, from: data).status
    }

    @discardableResult
    public func cancelOAuth(_ session: GatewayOAuthSession) async throws -> Bool {
        try await cancel(state: session.state)
    }

    private func cancel(state: String) async throws -> Bool {
        struct Response: Decodable { let status: String; let cancelled: Bool }
        let data = try await request("DELETE", "oauth/session", stateQuery(state), nil)
        let response = try decode(Response.self, from: data)
        guard response.status == "ok" else { throw GatewayError.invalidResponse }
        return response.cancelled
    }

    public func setDisabled(_ disabled: Bool, for account: GatewayAccount) async throws {
        struct Body: Encodable { let name: String; let auth_index: String?; let disabled: Bool }
        struct Response: Decodable { let status: String; let disabled: Bool }
        let data = try JSONEncoder().encode(Body(name: name(for: account), auth_index: account.authIndex, disabled: disabled))
        let response = try decode(Response.self, from: await request("PATCH", "credentials/status", [], data))
        guard response.status == "ok", response.disabled == disabled else { throw GatewayError.invalidResponse }
    }

    public func setPriority(_ priority: Int, for account: GatewayAccount) async throws {
        guard priority >= 0 else { throw GatewayError.invalidResponse }
        struct Body: Encodable { let name: String; let priority: Int }
        let data = try JSONEncoder().encode(Body(name: name(for: account), priority: priority))
        guard try decode(Status.self, from: await request("PATCH", "credentials/fields", [], data)).status == "ok" else {
            throw GatewayError.invalidResponse
        }
    }

    public func setWeight(_ weight: Int, for account: GatewayAccount) async throws {
        guard (1...1_000_000).contains(weight) else { throw GatewayError.invalidResponse }
        struct Body: Encodable { let name: String; let weight: Int }
        let data = try JSONEncoder().encode(Body(name: name(for: account), weight: weight))
        guard try decode(Status.self, from: await request("PATCH", "credentials/fields", [], data)).status == "ok" else {
            throw GatewayError.invalidResponse
        }
    }

    public func remove(_ account: GatewayAccount) async throws {
        let query = [URLQueryItem(name: "name", value: try name(for: account))]
        let data = try await request("DELETE", "credentials", query, nil)
        guard try decode(Status.self, from: data).status == "ok" else { throw GatewayError.invalidResponse }
    }

    public func refresh(_ account: GatewayAccount) async throws {
        struct Body: Encodable { let name: String; let auth_index: String? }
        struct Response: Decodable { let ok: Bool }
        let data = try JSONEncoder().encode(Body(name: name(for: account), auth_index: account.authIndex))
        guard try decode(Response.self, from: await request("POST", "credentials/refresh", [], data)).ok else {
            throw GatewayError.invalidResponse
        }
    }

    static func safeCredentialName(_ name: String, excluding key: String = "") -> String? {
        guard name.utf8.count <= 255, name.lowercased().hasSuffix(".json"), !name.hasPrefix("."),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              key.isEmpty || !name.contains(key) else { return nil }
        return name
    }

    private func name(for account: GatewayAccount) throws -> String {
        guard let name = account.credentialName else { throw GatewayError.accountNotFound }
        return name
    }

    private func stateQuery(_ state: String) -> [URLQueryItem] { [.init(name: "state", value: state)] }

    private struct Status: Decodable { let status: String }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let response = try? JSONDecoder().decode(type, from: data) else { throw GatewayError.invalidResponse }
        return response
    }
}
