import CryptoKit
import Darwin
import Foundation

public enum GatewayPinToggleResult: Equatable, Sendable {
    case pinned(alias: String, priority: Int)
    case unpinned(alias: String, restoredPriority: Int)
}

struct GatewayPinRecord: Codable, Equatable, Sendable {
    let credentialName: String
    let previousPriority: Int
    let pinnedPriority: Int
}

/// Read-only credential source for the quota/reset clients and pinned warm-up.
/// CLIProxyAPI remains the sole writer and refresher of these files.
public actor GatewayCodexAccounts {
    typealias ManagementProvider = @Sendable () async throws -> (GatewaySnapshot, GatewayAccountManagement)
    static let maxPinPriority = 1_000_000_000

    private nonisolated let settingsStore: GatewaySettingsStore
    public nonisolated var isSelected: Bool {
        do { return try settingsStore.load()?.engine == .gateway }
        catch { return true }
    }
    private let supportDirectory: URL
    private let dataDirectory: URL
    private let legacyStore: AccountStore
    private let managementProvider: ManagementProvider
    private var windows: [UUID: [UsageWindow]] = [:]
    private static let pinFileName = "gateway-pin.json"

    private var mutationInFlight = false
    private var mutationGeneration: UInt64 = 0
    private var pendingWaiterIDs: Set<UUID> = []
    private var cancelledWaiterIDs: Set<UUID> = []
    private var mutationWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    public init(supportDirectory: URL, legacyStore: AccountStore) {
        let settingsStore = GatewaySettingsStore(url: supportDirectory.appendingPathComponent("gateway-settings.json"))
        let dataDirectory = supportDirectory.appendingPathComponent("Gateway", isDirectory: true)
        self.init(supportDirectory: supportDirectory, legacyStore: legacyStore) {
            let client = try GatewayConnection.embeddedClient(
                settings: settingsStore,
                dataDirectory: dataDirectory,
                keys: GatewayKeychain()
            )
            let snapshot = await client.snapshot()
            try Task.checkCancellation()
            guard snapshot.status == .reachable else { throw GatewayError.unavailable }
            return (snapshot, try client.accountManagement())
        }
    }

    init(supportDirectory: URL, legacyStore: AccountStore, supervisor: GatewaySupervisor) {
        self.init(supportDirectory: supportDirectory, legacyStore: legacyStore) {
            try await supervisor.managementSession()
        }
    }

    init(supportDirectory: URL, legacyStore: AccountStore, managementProvider: @escaping ManagementProvider) {
        self.supportDirectory = supportDirectory
        self.settingsStore = GatewaySettingsStore(url: supportDirectory.appendingPathComponent("gateway-settings.json"))
        self.dataDirectory = supportDirectory.appendingPathComponent("Gateway", isDirectory: true)
        self.legacyStore = legacyStore
        self.managementProvider = managementProvider
    }

    public func all() async -> [Account] { await entries().map(\.account) }

    public func account(_ alias: String) async -> Account? {
        await entries().first { $0.account.alias == alias }?.account
    }

    public func pinnedAlias() async -> String? {
        guard readPinRecord() != nil else { return nil }
        let generationBefore = mutationGeneration
        let inFlightBefore = mutationInFlight
        let currentEntries = await entries()
        return resolvePinnedAlias(
            in: currentEntries,
            generationBefore: generationBefore,
            inFlightBefore: inFlightBefore
        )
    }

    public func rosterAndPinnedAlias() async -> ([Account], String?) {
        let generationBefore = mutationGeneration
        let inFlightBefore = mutationInFlight
        let currentEntries = await entries()
        let pinned = resolvePinnedAlias(
            in: currentEntries,
            generationBefore: generationBefore,
            inFlightBefore: inFlightBefore
        )
        return (currentEntries.map(\.account), pinned)
    }

    private func resolvePinnedAlias(
        in currentEntries: [Entry],
        generationBefore: UInt64,
        inFlightBefore: Bool
    ) -> String? {
        guard !currentEntries.isEmpty else { return nil }
        guard let record = readPinRecord() else { return nil }
        if let alias = Self.verifiedPinnedAlias(for: record, in: currentEntries) {
            return alias
        }
        if !inFlightBefore && !mutationInFlight && mutationGeneration == generationBefore {
            deletePinRecord()
        }
        return nil
    }

    public func togglePin(alias: String) async throws -> GatewayPinToggleResult {
        try await beginMutation()
        defer { endMutation() }

        let initialEntries = await entries()
        guard let initialTarget = initialEntries.first(where: { $0.account.alias == alias && $0.account.routingEnabled }) else {
            throw GatewayError.accountNotFound
        }
        let (snapshot, management) = try await managementProvider()
        try Task.checkCancellation()
        let currentEntries = await entries()
        guard let targetCredential = snapshot.accounts.first(where: {
            $0.provider.lowercased() == "codex" && $0.credentialName == initialTarget.name && $0.disabled != true
        }),
              let targetEntry = currentEntries.first(where: {
                  $0.name == initialTarget.name && $0.account.routingEnabled
              }),
              targetEntry.account.telemetryID == initialTarget.account.telemetryID else {
            throw GatewayError.accountNotFound
        }

        let targetPriority = max(targetEntry.account.priority, max(0, targetCredential.priority ?? 0))
        let existingRecord = readPinRecord()

        if let existingRecord,
           existingRecord.credentialName == targetEntry.name,
           Self.verifiedPinnedAlias(for: existingRecord, in: currentEntries, snapshotAccounts: snapshot.accounts) != nil {
            try await management.setPriority(existingRecord.previousPriority, for: targetCredential)
            deletePinRecord()
            if targetCredential.canManage || targetCredential.hasAuthIndex {
                _ = await Task.detached {
                    try? await management.clearSessionAffinity(for: targetCredential)
                }.value
            }
            return .unpinned(alias: targetEntry.account.alias, restoredPriority: existingRecord.previousPriority)
        }

        let oldCredential: GatewayAccount?
        let willRestoreOld: Bool
        if let existingRecord,
           existingRecord.credentialName != targetEntry.name,
           Self.verifiedPinnedAlias(for: existingRecord, in: currentEntries, snapshotAccounts: snapshot.accounts) != nil,
           let matchedOldCredential = snapshot.accounts.first(where: {
               $0.provider.lowercased() == "codex" && $0.credentialName == existingRecord.credentialName
           }) {
            oldCredential = matchedOldCredential
            willRestoreOld = true
        } else {
            oldCredential = nil
            willRestoreOld = false
        }

        var maxOtherPriority = 0
        for entry in currentEntries where entry.name != targetEntry.name && entry.account.routingEnabled {
            let effectivePriority: Int
            if willRestoreOld, let existingRecord, entry.name == existingRecord.credentialName {
                effectivePriority = existingRecord.previousPriority
            } else {
                effectivePriority = entry.account.priority
            }
            maxOtherPriority = max(maxOtherPriority, effectivePriority)
        }
        for account in snapshot.accounts where account.provider.lowercased() == "codex"
            && account.credentialName != targetEntry.name
            && account.disabled != true {
            let effectivePriority: Int
            if willRestoreOld, let existingRecord, account.credentialName == existingRecord.credentialName {
                effectivePriority = existingRecord.previousPriority
            } else {
                effectivePriority = max(0, account.priority ?? 0)
            }
            maxOtherPriority = max(maxOtherPriority, effectivePriority)
        }

        let pinnedPriority: Int
        if targetPriority > maxOtherPriority, targetPriority >= 1 {
            pinnedPriority = targetPriority
        } else {
            guard maxOtherPriority < Self.maxPinPriority else {
                throw GatewayError.accountConflict
            }
            pinnedPriority = max(maxOtherPriority + 1, 1)
        }

        if willRestoreOld, let oldCredential, let existingRecord {
            try await management.setPriority(existingRecord.previousPriority, for: oldCredential)
        }

        do {
            try await management.setPriority(pinnedPriority, for: targetCredential)
        } catch {
            if willRestoreOld, let oldCredential, let existingRecord {
                let rolledBack = await Task.detached {
                    do {
                        try await management.setPriority(existingRecord.pinnedPriority, for: oldCredential)
                        return true
                    } catch {
                        return false
                    }
                }.value
                if !rolledBack {
                    deletePinRecord()
                }
            }
            throw error
        }

        let newRecord = GatewayPinRecord(
            credentialName: targetEntry.name,
            previousPriority: targetPriority,
            pinnedPriority: pinnedPriority
        )
        do {
            try writePinRecord(newRecord)
        } catch {
            let targetRolledBack = await Task.detached {
                do {
                    try await management.setPriority(targetPriority, for: targetCredential)
                    return true
                } catch {
                    return false
                }
            }.value
            if willRestoreOld, let oldCredential, let existingRecord, targetRolledBack {
                let oldRolledBack = await Task.detached {
                    do {
                        try await management.setPriority(existingRecord.pinnedPriority, for: oldCredential)
                        return true
                    } catch {
                        return false
                    }
                }.value
                if !oldRolledBack {
                    deletePinRecord()
                }
            } else {
                deletePinRecord()
            }
            throw GatewayError.settingsUnavailable
        }

        let peersToClear = snapshot.accounts.filter { other in
            other.provider.lowercased() == "codex"
                && other.credentialName != targetEntry.name
                && (other.canManage || other.hasAuthIndex)
        }
        if !peersToClear.isEmpty {
            await Task.detached {
                for other in peersToClear {
                    _ = try? await management.clearSessionAffinity(for: other)
                }
            }.value
        }

        return .pinned(alias: targetEntry.account.alias, priority: pinnedPriority)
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
        try await beginMutation()
        defer { endMutation() }

        let (entry, credential, management) = try await managedAccount(alias)
        try await management.setDisabled(disabled, for: credential)
        if let record = readPinRecord() {
            if disabled && record.credentialName == entry.name {
                deletePinRecord()
            } else {
                let currentEntries = await entries()
                if !currentEntries.isEmpty && Self.verifiedPinnedAlias(for: record, in: currentEntries) == nil {
                    deletePinRecord()
                }
            }
        }
    }

    public func setPriority(_ priority: Int, alias: String) async throws {
        try await beginMutation()
        defer { endMutation() }

        let (entry, credential, management) = try await managedAccount(alias)
        try await management.setPriority(priority, for: credential)
        if let record = readPinRecord() {
            if record.credentialName == entry.name {
                deletePinRecord()
            } else {
                let currentEntries = await entries()
                if !currentEntries.isEmpty && Self.verifiedPinnedAlias(for: record, in: currentEntries) == nil {
                    deletePinRecord()
                }
            }
        }
    }

    private func beginMutation() async throws {
        try Task.checkCancellation()
        if mutationInFlight {
            let waiterID = UUID()
            pendingWaiterIDs.insert(waiterID)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    pendingWaiterIDs.remove(waiterID)
                    if cancelledWaiterIDs.remove(waiterID) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if !mutationInFlight {
                        mutationInFlight = true
                        continuation.resume()
                        return
                    }
                    mutationWaiters.append((id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelMutationWaiter(waiterID) }
            }
            if Task.isCancelled {
                endMutation()
                throw CancellationError()
            }
        } else {
            mutationInFlight = true
        }
        mutationGeneration &+= 1
    }

    private func cancelMutationWaiter(_ waiterID: UUID) {
        if let index = mutationWaiters.firstIndex(where: { $0.id == waiterID }) {
            let waiter = mutationWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        if pendingWaiterIDs.contains(waiterID) {
            cancelledWaiterIDs.insert(waiterID)
        }
    }

    private func endMutation() {
        mutationGeneration &+= 1
        if !mutationWaiters.isEmpty {
            let next = mutationWaiters.removeFirst()
            next.continuation.resume()
        } else {
            mutationInFlight = false
        }
    }

    private func managedAccount(_ alias: String) async throws -> (Entry, GatewayAccount, GatewayAccountManagement) {
        guard let entry = await entries().first(where: { $0.account.alias == alias }) else {
            throw GatewayError.accountNotFound
        }
        let (snapshot, management) = try await managementProvider()
        try Task.checkCancellation()
        guard let credential = snapshot.accounts.first(where: { $0.provider.lowercased() == "codex" && $0.credentialName == entry.name }),
              let current = await entries().first(where: { $0.name == entry.name }),
              current.account.telemetryID == entry.account.telemetryID else {
            throw GatewayError.accountNotFound
        }
        return (current, credential, management)
    }

    private static func verifiedPinnedAlias(
        for record: GatewayPinRecord,
        in entries: [Entry],
        snapshotAccounts: [GatewayAccount]? = nil
    ) -> String? {
        guard let pinnedEntry = entries.first(where: { $0.name == record.credentialName }),
              pinnedEntry.account.routingEnabled,
              pinnedEntry.account.priority == record.pinnedPriority else {
            return nil
        }
        let strictlyHighestOnDisk = entries.allSatisfy { entry in
            entry.name == record.credentialName
                || !entry.account.routingEnabled
                || entry.account.priority < record.pinnedPriority
        }
        guard strictlyHighestOnDisk else { return nil }

        if let snapshotAccounts {
            let codexAccounts = snapshotAccounts.filter { $0.provider.lowercased() == "codex" }
            if let livePinned = codexAccounts.first(where: { $0.credentialName == record.credentialName }) {
                guard livePinned.disabled != true,
                      max(0, livePinned.priority ?? 0) == record.pinnedPriority else {
                    return nil
                }
            }
            let strictlyHighestLive = codexAccounts.allSatisfy { account in
                account.credentialName == record.credentialName
                    || account.disabled == true
                    || max(0, account.priority ?? 0) < record.pinnedPriority
            }
            guard strictlyHighestLive else { return nil }
        }

        return pinnedEntry.account.alias
    }

    private static func normalizedDirectoryPath(_ url: URL) -> String {
        let path = url.path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func currentDirectoryPathMatches(_ url: URL, _ expected: stat) -> Bool {
        var current = stat()
        guard lstat(normalizedDirectoryPath(url), &current) == 0 else { return false }
        return (current.st_mode & S_IFMT) == S_IFDIR
            && current.st_uid == geteuid()
            && current.st_dev == expected.st_dev
            && current.st_ino == expected.st_ino
    }

    private func openVerifiedSupportDirectory(create: Bool) -> (fd: Int32, info: stat)? {
        let dirPath = Self.normalizedDirectoryPath(supportDirectory)
        var preCheck = stat()
        if lstat(dirPath, &preCheck) == 0 && (preCheck.st_mode & S_IFMT) == S_IFLNK {
            return nil
        }
        if create {
            try? FileManager.default.createDirectory(
                at: supportDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        var info = stat()
        guard fstat(dirFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid() else {
            _ = close(dirFD)
            return nil
        }
        if create || (info.st_mode & 0o077) != 0 {
            guard fchmod(dirFD, 0o700) == 0,
                  fstat(dirFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == geteuid(),
                  (info.st_mode & 0o077) == 0 else {
                _ = close(dirFD)
                return nil
            }
        }
        guard Self.currentDirectoryPathMatches(supportDirectory, info) else {
            _ = close(dirFD)
            return nil
        }
        return (dirFD, info)
    }

    private func readPinRecord() -> GatewayPinRecord? {
        guard let opened = openVerifiedSupportDirectory(create: false) else { return nil }
        defer { _ = close(opened.fd) }
        let fd = openat(opened.fd, Self.pinFileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 65_536
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 1,
              info.st_size <= off_t(limit),
              Self.currentDirectoryPathMatches(supportDirectory, opened.info),
              let data = try? handle.read(upToCount: limit + 1),
              (1...limit).contains(data.count),
              let record = try? JSONDecoder().decode(GatewayPinRecord.self, from: data),
              GatewayAccountManagement.safeCredentialName(record.credentialName) != nil,
              record.previousPriority >= 0,
              record.pinnedPriority >= 1,
              record.previousPriority <= record.pinnedPriority else {
            return nil
        }
        return record
    }

    private func writePinRecord(_ record: GatewayPinRecord) throws {
        guard let opened = openVerifiedSupportDirectory(create: true) else {
            throw GatewayError.settingsUnavailable
        }
        defer { _ = close(opened.fd) }

        let data: Data
        do {
            data = try JSONEncoder().encode(record)
        } catch {
            throw GatewayError.settingsUnavailable
        }

        let tempName = ".gateway-pin.\(UUID().uuidString).tmp"
        let fd = openat(opened.fd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw GatewayError.settingsUnavailable }

        var closed = false
        var renamed = false
        defer {
            if !closed { _ = close(fd) }
            if !renamed { _ = unlinkat(opened.fd, tempName, 0) }
        }

        let wroteAll = data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return rawBuffer.isEmpty }
            var written = 0
            while written < rawBuffer.count {
                let result = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                written += result
            }
            return true
        }

        guard wroteAll,
              fchmod(fd, 0o600) == 0,
              fsync(fd) == 0 else {
            throw GatewayError.settingsUnavailable
        }
        closed = true
        guard close(fd) == 0 else {
            throw GatewayError.settingsUnavailable
        }
        guard Self.currentDirectoryPathMatches(supportDirectory, opened.info),
              renameat(opened.fd, tempName, opened.fd, Self.pinFileName) == 0 else {
            throw GatewayError.settingsUnavailable
        }
        renamed = true
        _ = fsync(opened.fd)
    }

    private func deletePinRecord() {
        guard let opened = openVerifiedSupportDirectory(create: false) else { return }
        defer { _ = close(opened.fd) }
        guard Self.currentDirectoryPathMatches(supportDirectory, opened.info) else { return }
        _ = unlinkat(opened.fd, Self.pinFileName, 0)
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

        private enum CodingKeys: String, CodingKey {
            case type, access_token, account_id, email, plan_type, disabled, priority
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            access_token = try container.decode(String.self, forKey: .access_token)
            account_id = try container.decodeIfPresent(String.self, forKey: .account_id)
            email = try container.decodeIfPresent(String.self, forKey: .email)
            plan_type = try container.decodeIfPresent(String.self, forKey: .plan_type)
            disabled = try container.decodeIfPresent(Bool.self, forKey: .disabled)
            priority = Self.decodePriority(from: container)
        }

        private static func decodePriority(from container: KeyedDecodingContainer<CodingKeys>) -> Int? {
            guard container.contains(.priority) else { return nil }
            if (try? container.decodeNil(forKey: .priority)) == true { return nil }
            if (try? container.decode(Bool.self, forKey: .priority)) != nil { return nil }
            if let intValue = try? container.decode(Int.self, forKey: .priority) {
                return intValue
            }
            if let doubleValue = try? container.decode(Double.self, forKey: .priority) {
                return Int(exactly: doubleValue)
            }
            if let stringValue = try? container.decode(String.self, forKey: .priority) {
                let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return Int(trimmed)
            }
            return nil
        }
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
