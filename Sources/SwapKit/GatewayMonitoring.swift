import Foundation

/// Deterministic retry policy shared by the menu timer and its tests.
public struct GatewayPollSchedule: Sendable {
    public static let maximumDelay = 300
    private let interval: Int
    private var failures = 0

    public init(interval: Int) {
        self.interval = min(max(GatewayConfiguration.pollRange.lowerBound, interval), Self.maximumDelay)
    }

    public mutating func nextDelay(after status: GatewayStatus) -> Duration {
        if status == .reachable {
            failures = 0
        } else {
            failures = min(failures + 1, 5)
        }
        if status == .managementKeyRejected || status == .managementAccessDenied {
            return .seconds(Self.maximumDelay)
        }
        return .seconds(min(interval * (1 << failures), Self.maximumDelay))
    }
}

public enum GatewayConnection {
    public static func snapshot(
        settings: GatewaySettingsStore = GatewaySettingsStore(),
        includeLatestRelease: Bool = false
    ) async -> GatewaySnapshot {
        await snapshot(settings: settings, dataDirectory: GatewaySupervisor.defaultDataDirectory,
                       keys: GatewayKeychain(), includeLatestRelease: includeLatestRelease)
    }

    static func snapshot(
        settings: GatewaySettingsStore, dataDirectory: URL, keys: any EmbeddedGatewayKeyStore,
        includeLatestRelease: Bool = false
    ) async -> GatewaySnapshot {
        do {
            guard let configuration = try settings.load(), configuration.embeddedGatewayEnabled else {
                return GatewaySnapshot(status: .notConfigured)
            }
            let instanceFile = GatewayInstance.file(in: dataDirectory)
            guard let data = try? Data(contentsOf: instanceFile),
                  let instance = try? JSONDecoder().decode(GatewayInstance.self, from: data),
                  instance.port == configuration.port else {
                return GatewaySnapshot(status: .unreachable)
            }
            guard let key = try keys.readEmbedded() else {
                return GatewaySnapshot(status: .managementKeyMissing)
            }
            let client = try CLIProxyAPIClient(
                configuration: configuration.connection, managementKey: key, embeddedInstanceSecret: instance.secret
            )
            return await client.snapshot(includeLatestRelease: includeLatestRelease)
        } catch GatewayError.keychainUnavailable {
            return GatewaySnapshot(status: .keychainUnavailable)
        } catch {
            return GatewaySnapshot(status: .invalidConfiguration)
        }
    }
}

public enum GatewayAgentCLI {
    /// Run these commands before constructing the existing account/engine stores.
    public static func runIfRequested(_ arguments: [String]) async -> AgentCLIResult? {
        guard arguments.first == "agent", arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) == "gateway" else {
            return nil
        }
        do {
            return await run(try AgentCLIParser.parse(arguments))
        } catch {
            return AgentCLIResult(
                envelope: .failure(command: "agent", code: "usage", message: "invalid agent gateway command"),
                exitCode: .usage
            )
        }
    }

    static func run(_ command: AgentCLICommand) async -> AgentCLIResult {
        let snapshot = await GatewayConnection.snapshot(includeLatestRelease: command.operation == .gatewayStatus)
        return result(for: command, snapshot: snapshot)
    }

    static func result(for command: AgentCLICommand, snapshot: GatewaySnapshot) -> AgentCLIResult {
        let reachable = snapshot.status == .reachable
        var data: [String: AgentCLIJSONValue] = [
            "state": .string(snapshot.status.rawValue),
            "version": snapshot.version.map(AgentCLIJSONValue.string) ?? .null,
        ]
        if command.operation == .gatewayAccounts {
            data["accounts"] = reachable ? .array(snapshot.accounts.map(accountJSON)) : .null
        } else {
            data["latestVersion"] = snapshot.latestVersion.map(AgentCLIJSONValue.string) ?? .null
            data["accountCount"] = reachable ? .integer(snapshot.accounts.count) : .null
        }
        return AgentCLIResult(envelope: .success(command: command.canonicalName, data: .object(data)), exitCode: .ok)
    }

    private static func accountJSON(_ account: GatewayAccount) -> AgentCLIJSONValue {
        .object([
            "id": .string(account.id),
            "provider": .string(account.provider),
            "disabled": account.disabled.map(AgentCLIJSONValue.bool) ?? .null,
            "success": account.success.map(AgentCLIJSONValue.integer) ?? .null,
            "failed": account.failed.map(AgentCLIJSONValue.integer) ?? .null,
            "recentRequests": (try? .fromEncodable(account.recentRequests)) ?? .array([]),
            "quota": (try? .fromEncodable(account.quota)) ?? .null,
            "modelQuotas": (try? .fromEncodable(account.modelQuotas)) ?? .object([:]),
        ])
    }
}
