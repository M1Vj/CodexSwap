import Foundation
import Security

public struct GatewayConfiguration: Codable, Equatable, Sendable {
    public static let defaultEndpoint = "http://127.0.0.1:8317"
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

/// Separate from the existing proxy settings. This file contains only the connection origin and polling options.
public struct GatewaySettingsStore: Sendable {
    private let url: URL

    public init(url: URL = AppPaths.supportDir().appendingPathComponent("gateway-settings.json")) {
        self.url = url
    }

    public func load() throws -> GatewayConfiguration? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw GatewayError.settingsUnavailable
        }
        guard let configuration = try? JSONDecoder().decode(GatewayConfiguration.self, from: data) else {
            throw GatewayError.settingsUnavailable
        }
        return configuration
    }

    public func save(_ configuration: GatewayConfiguration) throws {
        let endpoint = try configuration.validatedEndpoint()
        let normalized = GatewayConfiguration(
            endpoint: endpoint.absoluteString, allowsRemote: configuration.allowsRemote,
            pollSeconds: configuration.pollingInterval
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

public struct GatewayKeychain: Sendable {
    public init() {}

    private func query(for endpoint: URL) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.codexswap.cliproxyapi.management.v1",
            kSecAttrAccount as String: endpoint.absoluteString,
        ]
    }

    public func read(for endpoint: URL) throws -> String? {
        var find = query(for: endpoint)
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
        guard CLIProxyAPIClient.isValidManagementKey(key) else { throw GatewayError.invalidManagementKey }
        let match = query(for: endpoint)
        let value: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        let updated = SecItemUpdate(match as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound,
              SecItemAdd(match.merging(value) { current, _ in current } as CFDictionary, nil) == errSecSuccess else {
            throw GatewayError.keychainUnavailable
        }
    }
}
