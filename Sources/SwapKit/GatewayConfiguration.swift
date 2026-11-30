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

public struct EmbeddedGatewaySettings: Codable, Equatable, Sendable {
    public static let defaultPort = 58_433
    public static let portRange = 1...65_535

    public var embeddedGatewayEnabled: Bool
    public var port: Int
    public var pollSeconds: Int

    public init(embeddedGatewayEnabled: Bool = false, port: Int = Self.defaultPort,
                pollSeconds: Int = GatewayConfiguration.defaultPollSeconds) {
        self.embeddedGatewayEnabled = embeddedGatewayEnabled
        self.port = port
        self.pollSeconds = pollSeconds
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            embeddedGatewayEnabled: try values.decodeIfPresent(Bool.self, forKey: .embeddedGatewayEnabled) ?? false,
            port: try values.decodeIfPresent(Int.self, forKey: .port) ?? Self.defaultPort,
            pollSeconds: try values.decodeIfPresent(Int.self, forKey: .pollSeconds)
                ?? GatewayConfiguration.defaultPollSeconds
        )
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
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw GatewayError.settingsUnavailable
        }
        guard let configuration = try? JSONDecoder().decode(EmbeddedGatewaySettings.self, from: data),
              EmbeddedGatewaySettings.portRange.contains(configuration.port) else {
            throw GatewayError.settingsUnavailable
        }
        return configuration
    }

    public func save(_ configuration: EmbeddedGatewaySettings) throws {
        guard EmbeddedGatewaySettings.portRange.contains(configuration.port) else { throw GatewayError.invalidEndpoint }
        let normalized = EmbeddedGatewaySettings(
            embeddedGatewayEnabled: configuration.embeddedGatewayEnabled, port: configuration.port,
            pollSeconds: configuration.connection.pollingInterval
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(normalized).write(to: url, options: .atomic)
        } catch {
            throw GatewayError.settingsUnavailable
        }
    }
}

protocol EmbeddedGatewayKeyStore: Sendable {
    func readEmbedded() throws -> String?
    func saveEmbedded(_ key: String) throws
}

public struct GatewayKeychain: Sendable, EmbeddedGatewayKeyStore {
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
