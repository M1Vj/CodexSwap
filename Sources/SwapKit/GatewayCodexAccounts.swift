import CryptoKit
import Darwin
import Foundation

/// Read-only credential source for the quota/reset clients and pinned warm-up.
/// CLIProxyAPI remains the sole writer and refresher of these files.
public actor GatewayCodexAccounts {
    private nonisolated let settingsStore: GatewaySettingsStore
    public nonisolated var isSelected: Bool {
        do { return try settingsStore.load()?.engine == .gateway }
        catch { return true }
    }
    private let dataDirectory: URL
    private let legacyStore: AccountStore
    private var windows: [UUID: [UsageWindow]] = [:]

    public init(supportDirectory: URL, legacyStore: AccountStore) {
        let settingsStore = GatewaySettingsStore(url: supportDirectory.appendingPathComponent("gateway-settings.json"))
        self.settingsStore = settingsStore
        self.dataDirectory = supportDirectory.appendingPathComponent("Gateway", isDirectory: true)
        self.legacyStore = legacyStore
    }

    public func all() async -> [Account] { await entries().map(\.account) }

    public func account(_ alias: String) async -> Account? {
        await entries().first { $0.account.alias == alias }?.account
    }

    func refreshUsage(using usage: any UsageFetching, aliases: Set<String>? = nil) async -> [Account] {
        var accounts: [Account] = []
        for var account in await all() where aliases?.contains(account.alias) ?? true {
            if Task.isCancelled { break }
            if !account.needsLogin {
                account.usage = (try? await usage.fetch(accessToken: account.accessToken, accountID: account.accountID)) ?? []
            } else {
                account.usage = []
            }
            windows[account.telemetryID] = account.usage
            accounts.append(account)
        }
        return accounts
    }

    func observe(_ account: Account, windows: [UsageWindow]) {
        self.windows[account.telemetryID] = windows
    }

    func setDisabled(_ disabled: Bool, alias: String) async throws {
        let (credential, management) = try await managedAccount(alias)
        try await management.setDisabled(disabled, for: credential)
    }

    public func setPriority(_ priority: Int, alias: String) async throws {
        let (credential, management) = try await managedAccount(alias)
        try await management.setPriority(priority, for: credential)
    }

    private func managedAccount(_ alias: String) async throws -> (GatewayAccount, GatewayAccountManagement) {
        guard let entry = await entries().first(where: { $0.account.alias == alias }) else {
            throw GatewayError.accountNotFound
        }
        let client = try GatewayConnection.embeddedClient(settings: settingsStore, dataDirectory: dataDirectory,
                                                        keys: GatewayKeychain())
        let snapshot = await client.snapshot()
        guard snapshot.status == .reachable else { throw GatewayError.unavailable }
        guard let credential = snapshot.accounts.first(where: { $0.provider.lowercased() == "codex" && $0.credentialName == entry.name }),
              let current = await entries().first(where: { $0.name == entry.name }),
              current.account.telemetryID == entry.account.telemetryID else {
            throw GatewayError.accountNotFound
        }
        return (credential, try client.accountManagement())
    }

    private struct Entry {
        let name: String
        let account: Account
    }

    private struct Credential: Decodable {
        let type: String
        let access_token: String
        let account_id: String?
        let email: String?
        let plan_type: String?
        let disabled: Bool?
        let priority: Int?
    }

    private func entries() async -> [Entry] {
        guard let live = try? settingsStore.load(), live.engine == .gateway, live.embeddedGatewayEnabled else { return [] }
        let previous = await legacyStore.all()
        let auth = dataDirectory.appendingPathComponent("auth", isDirectory: true)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let gatewayDirectory = open(dataDirectory.path, flags)
        guard gatewayDirectory >= 0 else { return [] }
        defer { close(gatewayDirectory) }
        let directory = openat(gatewayDirectory, "auth", flags)
        guard directory >= 0 else { return [] }
        defer { close(directory) }
        var directoryInfo = stat()
        guard fstat(directory, &directoryInfo) == 0, directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o077 == 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: auth.path) else { return [] }

        var usedAliases = Set<String>()
        return names.sorted().compactMap { name in
            guard let name = GatewayAccountManagement.safeCredentialName(name),
                  let credential = Self.readCredential(name, in: directory),
                  credential.type.lowercased() == "codex",
                  Self.safeHeaderValue(credential.access_token) else { return nil }
            let identity = JWT.identity(fromAccessToken: credential.access_token)
            let configuredAccountID = credential.account_id.flatMap { $0.isEmpty ? nil : $0 }
            let jwtAccountID = identity.accountID.flatMap { $0.isEmpty ? nil : $0 }
            guard let accountID = configuredAccountID ?? jwtAccountID,
                  Self.safeHeaderValue(accountID) else { return nil }
            let credentialOwnerID = jwtAccountID ?? accountID
            guard Self.safeHeaderValue(credentialOwnerID) else { return nil }
            let compatiblePrevious = previous.filter {
                identity.userID == nil || $0.userID.isEmpty || $0.userID == identity.userID
            }
            let exactMatches = compatiblePrevious.filter {
                $0.accountID == accountID && ($0.credentialAccountID ?? $0.accountID) == credentialOwnerID
            }
            let matches = !exactMatches.isEmpty ? exactMatches : compatiblePrevious.filter {
                ($0.credentialAccountID ?? $0.accountID) == credentialOwnerID || $0.accountID == accountID
            }
            let previousAccount = matches.count == 1 ? matches.first : nil
            let digest = Array(SHA256.hash(data: Data("CodexSwap gateway credential v1\n\(name)\n\(accountID)\n\(identity.userID ?? "")".utf8)))
            let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                 digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
            let shortID = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            let matchesNonArchived = previousAccount?.isArchived == false
            let preferredAlias = matchesNonArchived ? previousAccount?.alias : nil
            let alias = preferredAlias.flatMap { usedAliases.insert($0.lowercased()).inserted ? $0 : nil }
                ?? "Gateway \(shortID)"
            usedAliases.insert(alias.lowercased())
            var account = Account(alias: alias, email: identity.email ?? credential.email ?? "", accountID: accountID,
                                  userID: identity.userID ?? "", credentialAccountID: credentialOwnerID,
                                  planType: identity.planType ?? credential.plan_type,
                                  accessToken: credential.access_token, needsLogin: JWT.isStale(credential.access_token),
                                  usage: windows[id] ?? [], routingEnabled: credential.disabled != true,
                                  telemetryID: id)
            account.priority = max(0, credential.priority ?? 0)
            return Entry(name: name, account: account)
        }.sorted {
            if $0.account.priority != $1.account.priority { return $0.account.priority > $1.account.priority }
            return $0.account.alias < $1.account.alias
        }
    }

    private static func readCredential(_ name: String, in directory: Int32) -> Credential? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return try? JSONDecoder().decode(Credential.self, from: data)
    }

    private static func safeHeaderValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}
