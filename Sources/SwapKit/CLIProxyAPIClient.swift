import CryptoKit
import Foundation

public enum GatewayError: String, LocalizedError, Sendable {
    case invalidEndpoint
    case invalidManagementKey
    case managementKeyRejected
    case managementAccessDenied
    case unavailable
    case unsupported
    case invalidResponse
    case keychainUnavailable
    case settingsUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Use a loopback HTTP(S) origin or explicitly allow a remote HTTPS origin."
        case .invalidManagementKey: "Enter a management key without spaces or control characters."
        case .managementKeyRejected: "Management key rejected"
        case .managementAccessDenied: "Management access denied"
        case .unavailable: "Gateway unreachable"
        case .unsupported: "Gateway management API unavailable"
        case .invalidResponse: "Gateway returned an invalid response"
        case .keychainUnavailable: "The gateway key could not be accessed in Keychain."
        case .settingsUnavailable: "The gateway settings could not be accessed."
        }
    }
}

public enum GatewayStatus: String, Codable, Equatable, Sendable {
    case notConfigured
    case managementKeyMissing
    case managementKeyRejected
    case managementAccessDenied
    case unreachable
    case unsupported
    case invalidResponse
    case invalidConfiguration
    case keychainUnavailable
    case reachable

    public var message: String {
        switch self {
        case .notConfigured: "Not configured"
        case .managementKeyMissing: "Management key not set"
        case .managementKeyRejected: "Management key rejected"
        case .managementAccessDenied: "Management access denied"
        case .unreachable: "Unreachable"
        case .unsupported: "Management API unavailable"
        case .invalidResponse: "Invalid management response"
        case .invalidConfiguration: "Invalid gateway settings"
        case .keychainUnavailable: "Keychain unavailable"
        case .reachable: "Reachable"
        }
    }
}

public struct GatewayQuota: Codable, Equatable, Sendable {
    public let observedAt: Date?
    /// Only recognized utilization signals are projected, normalized to 0...100.
    public let usedPercentByWindow: [String: Double]

    public init(observedAt: Date?, usedPercentByWindow: [String: Double]) {
        self.observedAt = observedAt
        self.usedPercentByWindow = usedPercentByWindow
    }
}

public struct GatewayRequestBucket: Codable, Equatable, Sendable {
    public let time: String?
    public let success: Int?
    public let failed: Int?
}

public struct GatewayAccount: Equatable, Identifiable, Sendable {
    public let id: String
    public let provider: String
    public let email: String?
    public let disabled: Bool?
    public let success: Int?
    public let failed: Int?
    public let recentRequests: [GatewayRequestBucket]
    public let quota: GatewayQuota?
    public let modelQuotas: [String: GatewayQuota]

    public init(
        id: String, provider: String, email: String? = nil, disabled: Bool? = nil, success: Int? = nil,
        failed: Int? = nil, recentRequests: [GatewayRequestBucket] = [],
        quota: GatewayQuota? = nil, modelQuotas: [String: GatewayQuota] = [:]
    ) {
        self.id = id
        self.provider = provider
        self.email = email
        self.disabled = disabled
        self.success = success
        self.failed = failed
        self.recentRequests = recentRequests
        self.quota = quota
        self.modelQuotas = modelQuotas
    }
}

public struct GatewaySnapshot: Equatable, Sendable {
    public let status: GatewayStatus
    public let version: String?
    public let latestVersion: String?
    public let accounts: [GatewayAccount]

    public init(
        status: GatewayStatus, version: String? = nil, latestVersion: String? = nil, accounts: [GatewayAccount] = []
    ) {
        self.status = status
        self.version = version
        self.latestVersion = latestVersion
        self.accounts = accounts
    }
}

/// This client uses dedicated, nonpersistent HTTP state and never follows redirects.
public struct CLIProxyAPIClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let endpoint: URL
    private let managementKey: String
    private let embeddedInstanceSecret: String?

    public var description: String { "CLIProxyAPIClient" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public init(configuration: GatewayConfiguration, managementKey: String) throws {
        try self.init(configuration: configuration, managementKey: managementKey, embeddedInstanceSecret: nil)
    }

    init(configuration: GatewayConfiguration, managementKey: String, embeddedInstanceSecret: String?) throws {
        endpoint = try configuration.validatedEndpoint()
        guard Self.isValidManagementKey(managementKey) else { throw GatewayError.invalidManagementKey }
        self.managementKey = managementKey
        self.embeddedInstanceSecret = embeddedInstanceSecret
    }

    static func isValidManagementKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 4096 && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    public func snapshot(includeLatestRelease: Bool = false) async -> GatewaySnapshot {
        do {
            guard let (body, response) = try await request(.credentials),
                  let payload = try? JSONDecoder().decode(Credentials.self, from: body) else {
                throw GatewayError.invalidResponse
            }
            let version = self.version(response.value(forHTTPHeaderField: "X-CPA-VERSION"))
            let latestVersion = includeLatestRelease ? await latestRelease() : nil
            let accounts = payload.files.enumerated().compactMap { index, entry in
                entry?.account(index: index, excluding: managementKey)
            }
            return GatewaySnapshot(status: .reachable, version: version, latestVersion: latestVersion, accounts: accounts)
        } catch GatewayError.managementKeyRejected {
            return GatewaySnapshot(status: .managementKeyRejected)
        } catch GatewayError.managementAccessDenied {
            return GatewaySnapshot(status: .managementAccessDenied)
        } catch GatewayError.unsupported {
            return GatewaySnapshot(status: .unsupported)
        } catch GatewayError.invalidResponse {
            return GatewaySnapshot(status: .invalidResponse)
        } catch {
            return GatewaySnapshot(status: .unreachable)
        }
    }

    private enum Route: String {
        case credentials = "credentials"
        case latestVersion = "server/latest-version"
    }

    private func latestRelease() async -> String? {
        struct Release: Decodable {
            let version: String
            enum CodingKeys: String, CodingKey { case version = "latest-version" }
        }
        guard let (body, _) = try? await request(.latestVersion),
              let release = try? JSONDecoder().decode(Release.self, from: body) else { return nil }
        return version(release.version)
    }

    private func version(_ value: String?) -> String? {
        guard let value, !value.contains(managementKey), value.utf8.count <= 80,
              value.range(of: #"^v?\d+\.\d+\.\d+(?:[-+][a-zA-Z0-9.-]+)*$"#, options: .regularExpression) != nil else {
            return nil
        }
        return value
    }

    private func embeddedChallenge(_ secret: String) async -> String? {
        guard let key = GatewaySecret.decodeHex(secret), let nonce = try? GatewaySecret.generate() else { return nil }
        let session = Self.session(requestTimeout: 1)
        defer { session.invalidateAndCancel() }
        do {
            let url = endpoint.appending(path: "healthz").appending(queryItems: [URLQueryItem(name: "nonce", value: nonce)])
            let (_, response) = try await session.bytes(for: URLRequest(url: url))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let header = http.value(forHTTPHeaderField: "X-CodexSwap-Gateway-Proof"),
                  let proof = GatewaySecret.decodeHex(header) else { return nil }
            guard HMAC<SHA256>.isValidAuthenticationCode(
                proof, authenticating: Data(nonce.utf8), using: SymmetricKey(data: key)
            ), let challenge = http.value(forHTTPHeaderField: "X-CodexSwap-Challenge"),
                  GatewaySecret.decodeHex(challenge) != nil else { return nil }
            return challenge
        } catch {
            return nil
        }
    }

    static func managementSignature(key: String, challenge: String, method: String, target: String, body: Data) -> String {
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let message = Data("\(challenge)\n\(method)\n\(target)\n\(digest)".utf8)
        let signature = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(key.utf8)))
        return signature.map { String(format: "%02x", $0) }.joined()
    }

    private static func session(requestTimeout: TimeInterval = 5) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout + 3
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    private func request(_ route: Route, method: String = "GET", body: Data? = nil) async throws -> (Data, HTTPURLResponse)? {
        let url = endpoint.appending(path: "v8/management/\(route.rawValue)")
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let secret = embeddedInstanceSecret {
            guard let challenge = await embeddedChallenge(secret), !Task.isCancelled else { throw GatewayError.unavailable }
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let method = request.httpMethod else { throw GatewayError.invalidEndpoint }
            let target = components.percentEncodedPath + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
            request.setValue(challenge, forHTTPHeaderField: "X-CodexSwap-Challenge")
            request.setValue(Self.managementSignature(key: managementKey, challenge: challenge, method: method,
                                                      target: target, body: body ?? Data()),
                             forHTTPHeaderField: "X-CodexSwap-Signature")
        } else {
            // The public initializer connects to independently managed CLIProxyAPI servers.
            request.setValue("Bearer \(managementKey)", forHTTPHeaderField: "Authorization")
        }
        let session = Self.session()
        defer { session.invalidateAndCancel() }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw GatewayError.invalidResponse }
            switch http.statusCode {
            case 200:
                var body = Data()
                for try await byte in bytes {
                    guard body.count < 4 * 1024 * 1024 else { throw GatewayError.invalidResponse }
                    body.append(byte)
                }
                return (body, http)
            case 401: throw GatewayError.managementKeyRejected
            case 403: throw GatewayError.managementAccessDenied
            case 404:
                if route == .latestVersion { return nil }
                throw GatewayError.unsupported
            default: throw GatewayError.unavailable
            }
        } catch let error as GatewayError {
            throw error
        } catch {
            // Foundation errors can include request metadata. Keep them inside this boundary.
            throw GatewayError.unavailable
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

private struct Credentials: Decodable {
    let files: [Credential?]

    private enum CodingKeys: String, CodingKey { case files }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var entries = try container.nestedUnkeyedContainer(forKey: .files)
        var files: [Credential?] = []
        while !entries.isAtEnd {
            files.append(try? Credential(from: entries.superDecoder()))
        }
        self.files = files
    }
}

private struct Credential: Decodable {
    let id: String?
    let provider: String?
    let email: String?
    let disabled: Bool?
    let success: Int?
    let failed: Int?
    let recentRequests: [GatewayRequestBucket]
    let quota: Observation?
    let modelQuotas: [String: Observation]

    private enum CodingKeys: String, CodingKey {
        case id, provider, type, email, disabled, success, failed, quota
        case authIndex = "auth_index"
        case recentRequests = "recent_requests"
        case modelQuotas = "model_quotas"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? fields.decode(String.self, forKey: .authIndex)) ?? (try? fields.decode(String.self, forKey: .id))
        provider = (try? fields.decode(String.self, forKey: .provider)) ?? (try? fields.decode(String.self, forKey: .type))
        email = try? fields.decode(String.self, forKey: .email)
        disabled = try? fields.decode(Bool.self, forKey: .disabled)
        success = try? fields.decode(Int.self, forKey: .success)
        failed = try? fields.decode(Int.self, forKey: .failed)
        recentRequests = (try? fields.decode([GatewayRequestBucket].self, forKey: .recentRequests)) ?? []
        quota = try? fields.decode(Observation.self, forKey: .quota)
        modelQuotas = (try? fields.decode([String: Observation].self, forKey: .modelQuotas)) ?? [:]
    }

    func account(index: Int, excluding key: String) -> GatewayAccount {
        let provider = safe(provider?.lowercased(), limit: 48, excluding: key.lowercased(), pattern: #"^[a-z0-9_-]+$"#)
            ?? "unknown"
        let safeEmail = safe(email, limit: 254, excluding: key, pattern: #"^[^\s@]+@[^\s@]+$"#)
        let reference = SHA256.hash(data: Data("\(provider):\(id ?? safeEmail ?? String(index))".utf8))
        let accountID = reference.prefix(12).map { String(format: "%02x", $0) }.joined()
        let buckets = recentRequests.map {
            GatewayRequestBucket(
                time: safe($0.time, limit: 48, excluding: key, pattern: #"^[0-9T:.-]+(?:Z|[+-][0-9:]+)?$"#),
                success: nonnegative($0.success), failed: nonnegative($0.failed)
            )
        }
        let models = modelQuotas.reduce(into: [String: GatewayQuota]()) { result, entry in
            if let name = safe(entry.key, limit: 128, excluding: key, pattern: #"^[a-zA-Z0-9_./:-]+$"#) {
                result[name] = entry.value.projected
            }
        }
        return GatewayAccount(
            id: accountID, provider: provider, email: safeEmail, disabled: disabled,
            success: nonnegative(success), failed: nonnegative(failed), recentRequests: buckets,
            quota: quota?.projected, modelQuotas: models
        )
    }

    private func nonnegative(_ value: Int?) -> Int? { value.flatMap { $0 >= 0 ? $0 : nil } }

    private func safe(_ value: String?, limit: Int, excluding key: String, pattern: String) -> String? {
        guard let value, value.utf8.count <= limit, !value.contains(key),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return value
    }
}

private struct Observation: Decodable {
    let projected: GatewayQuota

    private enum CodingKeys: String, CodingKey { case observedAt = "observed_at", signals }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let observedAt = (try? fields.decode(String.self, forKey: .observedAt)).flatMap { value in
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = parser.date(from: value) { return date }
            parser.formatOptions = [.withInternetDateTime]
            return parser.date(from: value)
        }
        let fieldsBySignal = try? fields.nestedContainer(keyedBy: Signal.self, forKey: .signals)
        var windows: [String: Double] = [:]
        for signal in Signal.allCases {
            guard let fieldsBySignal else { break }
            let value = (try? fieldsBySignal.decode(Double.self, forKey: signal))
                ?? (try? fieldsBySignal.decode(String.self, forKey: signal)).flatMap(Double.init)
            if let value, (0...signal.maximum).contains(value) {
                windows[signal.window] = signal.maximum == 1 ? value * 100 : value
            }
        }
        projected = GatewayQuota(observedAt: observedAt, usedPercentByWindow: windows)
    }

    private enum Signal: String, CodingKey, CaseIterable {
        case codexPrimary = "x-codex-primary-used-percent"
        case codexSecondary = "x-codex-secondary-used-percent"
        case claudeFiveHour = "anthropic-ratelimit-unified-5h-utilization"
        case claudeSevenDay = "anthropic-ratelimit-unified-7d-utilization"

        var maximum: Double {
            switch self {
            case .codexPrimary, .codexSecondary: 100
            case .claudeFiveHour, .claudeSevenDay: 1
            }
        }

        var window: String {
            switch self {
            case .codexPrimary: "primary"
            case .codexSecondary: "secondary"
            case .claudeFiveHour: "5h"
            case .claudeSevenDay: "7d"
            }
        }
    }
}
