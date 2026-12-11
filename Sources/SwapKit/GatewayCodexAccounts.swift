import CryptoKit
import Darwin
import Foundation

public enum GatewayPinToggleResult: Equatable, Sendable {
    case pinned(alias: String, priority: Int)
    case unpinned(alias: String, restoredPriority: Int)
}

public enum GatewayCodexAccountsError: Error, LocalizedError, Equatable, Sendable {
    case rankingRollbackIncomplete(reason: String, unrecoveredAliases: [String])

    public var errorDescription: String? {
        switch self {
        case let .rankingRollbackIncomplete(reason, unrecoveredAliases):
            let accountsList = unrecoveredAliases.isEmpty
                ? "one or more accounts"
                : unrecoveredAliases.joined(separator: ", ")
            return "Account ranking failed (\(reason)) and partial priority changes could not be rolled back for \(accountsList). Refresh accounts to inspect the current order."
        }
    }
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
    public nonisolated var isRosterAvailable: Bool {
        guard let settings = try? settingsStore.loadOrDefault(), settings.embeddedGatewayEnabled else { return false }
        return LocalProxyLifecycle.legacyJournalStatus(in: supportDirectory).allowsGatewayStartup
    }

    private let supportDirectory: URL
    private let dataDirectory: URL
    private let legacyStore: AccountStore
    private let managementProvider: ManagementProvider
    private var windows: [UUID: [UsageWindow]] = [:]
    private var capWindows: [UUID: [UsageWindow]] = [:]
    // Keep sequence watermarks when pruning caches, since a fetch may still be in flight.
    private var nextUsageSequence: [UUID: UInt64] = [:]
    private var latestAppliedUsageSequence: [UUID: UInt64] = [:]
    private var latestAppliedCapWindowSequence: [UUID: [String: UInt64]] = [:]
    private var unauthorizedTokens: [UUID: String] = [:]
    private var refreshAttemptedTokens: [UUID: String] = [:]
    private static let pinFileName = "gateway-pin.json"

    private struct RecoveryExpectation: Sendable {
        var expectedPriorities: [String: Int]
        var requiresExplicitAdoption: Bool
    }

    private struct RollbackEntry: Sendable {
        let alias: String
        let credential: GatewayAccount
        let previousPriority: Int
        let hadPreExistingDrift: Bool
    }

    private struct RollbackReport: Sendable {
        let unrecoveredAliases: [String]
        let expectedPriorities: [String: Int]
        let requiresExplicitAdoption: Bool
    }

    private var mutationInFlight = false
    private var mutationGeneration: UInt64 = 0
    private var pendingRecovery: RecoveryExpectation?
    private var pendingWaiterIDs: Set<UUID> = []
    private var cancelledWaiterIDs: Set<UUID> = []
    private var mutationWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    private var inFlightRefreshIDs: Set<UUID> = []
    private var pendingRefreshWaiterIDs: Set<UUID> = []
    private var cancelledRefreshWaiterIDs: Set<UUID> = []
    private var refreshWaiters: [UUID: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)]] = [:]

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

    public func credentialFileNames() async -> Set<String> {
        Set(await entries().map(\.name))
    }

    public func reconcileDuplicateCredentialsAfterSignIn(
        previousCredentialNames: Set<String>
    ) async throws -> Int {
        try await beginMutation()
        defer { endMutation() }

        let currentEntries = await entries()
        let initialFreshEntries = currentEntries.filter {
            !previousCredentialNames.contains($0.name)
                && $0.account.routingEnabled
                && !JWT.isStale($0.account.accessToken)
                && !$0.account.needsLogin
        }
        guard !initialFreshEntries.isEmpty else { return 0 }

        let (snapshot, management) = try await managementProvider()
        try Task.checkCancellation()

        let liveEntries = await entries()
        let liveFreshEntries = liveEntries.filter {
            !previousCredentialNames.contains($0.name)
                && $0.account.routingEnabled
                && !JWT.isStale($0.account.accessToken)
                && !$0.account.needsLogin
        }
        guard !liveFreshEntries.isEmpty else { return 0 }

        var removedCount = 0
        var removedNames = Set<String>()
        var freshNonDuplicateCandidates: [(entry: Entry, credential: GatewayAccount)] = []
        var livePriorityByName: [String: Int] = Dictionary(
            snapshot.accounts
                .filter { $0.provider.lowercased() == "codex" }
                .compactMap { account in
                    guard let name = account.credentialName else { return nil }
                    return (name, max(0, account.priority ?? 0))
                },
            uniquingKeysWith: max
        )

        for fresh in liveFreshEntries {
            try Task.checkCancellation()
            guard let freshCredential = snapshot.accounts.first(where: {
                $0.provider.lowercased() == "codex"
                    && $0.credentialName == fresh.name
                    && $0.disabled != true
                    && $0.canManage
            }) else { continue }

            var freshCurrentPriority = max(fresh.account.priority, max(0, freshCredential.priority ?? 0))
            let freshOwnerID = fresh.account.credentialAccountID ?? fresh.account.accountID
            let matchingStale = liveEntries
                .filter { stale in
                    guard previousCredentialNames.contains(stale.name),
                          !removedNames.contains(stale.name),
                          stale.name != fresh.name else { return false }
                    let staleOwnerID = stale.account.credentialAccountID ?? stale.account.accountID
                    guard stale.account.accountID == fresh.account.accountID,
                          staleOwnerID == freshOwnerID else { return false }
                    if !stale.account.userID.isEmpty && !fresh.account.userID.isEmpty {
                        return stale.account.userID == fresh.account.userID
                    }
                    return !stale.account.email.isEmpty
                        && stale.account.email.lowercased() == fresh.account.email.lowercased()
                }
                .sorted { lhs, rhs in
                    let lhsPriority = max(lhs.account.priority, livePriorityByName[lhs.name] ?? 0)
                    let rhsPriority = max(rhs.account.priority, livePriorityByName[rhs.name] ?? 0)
                    if lhsPriority != rhsPriority {
                        return lhsPriority > rhsPriority
                    }
                    return lhs.name < rhs.name
                }

            for stale in matchingStale {
                try Task.checkCancellation()
                guard readCurrentCredential(name: fresh.name, expectedID: fresh.account.telemetryID) != nil else {
                    break
                }
                guard let staleCredential = snapshot.accounts.first(where: {
                    $0.provider.lowercased() == "codex"
                        && $0.credentialName == stale.name
                        && $0.canManage
                }) else { continue }

                let previousFreshPriority = freshCurrentPriority
                let staleEnabled = stale.account.routingEnabled && staleCredential.disabled != true
                let stalePriority = max(stale.account.priority, max(0, staleCredential.priority ?? 0))
                let targetPriority = staleEnabled ? max(stalePriority, previousFreshPriority) : previousFreshPriority
                let existingPin = readPinRecord()
                let migratedPinSource: GatewayPinRecord?
                if staleEnabled,
                   let pin = existingPin,
                   pin.credentialName == stale.name,
                   Self.verifiedPinnedAlias(for: pin, in: liveEntries, snapshotAccounts: snapshot.accounts) != nil {
                    migratedPinSource = pin
                } else {
                    migratedPinSource = nil
                }

                var raisedFreshPriority = false
                if staleEnabled && targetPriority > freshCurrentPriority {
                    try await management.setPriority(targetPriority, for: freshCredential)
                    raisedFreshPriority = true
                    freshCurrentPriority = targetPriority
                }

                var migratedPin = false
                if let pin = migratedPinSource {
                    let migratedRecord = GatewayPinRecord(
                        credentialName: fresh.name,
                        previousPriority: pin.previousPriority,
                        pinnedPriority: pin.pinnedPriority
                    )
                    do {
                        try writePinRecord(migratedRecord)
                        migratedPin = true
                    } catch {
                        if raisedFreshPriority {
                            let freshRolledBack = await Task.detached {
                                do {
                                    try await management.setPriority(previousFreshPriority, for: freshCredential)
                                    return true
                                } catch {
                                    return false
                                }
                            }.value
                            if freshRolledBack {
                                freshCurrentPriority = previousFreshPriority
                            } else {
                                deletePinRecord()
                            }
                        }
                        throw GatewayError.settingsUnavailable
                    }
                }

                if staleCredential.canManage || staleCredential.hasAuthIndex {
                    _ = await Task.detached {
                        try? await management.clearSessionAffinity(for: staleCredential)
                    }.value
                }

                guard readCurrentCredential(name: fresh.name, expectedID: fresh.account.telemetryID) != nil else {
                    let rolledBack = await rollbackFreshMigration(
                        freshCredential: freshCredential,
                        previousFreshPriority: previousFreshPriority,
                        raisedFreshPriority: raisedFreshPriority,
                        migratedPin: migratedPin,
                        originalPin: migratedPinSource,
                        management: management
                    )
                    if rolledBack {
                        freshCurrentPriority = previousFreshPriority
                    }
                    break
                }

                do {
                    try await management.remove(staleCredential)
                } catch {
                    let rolledBack = await rollbackFreshMigration(
                        freshCredential: freshCredential,
                        previousFreshPriority: previousFreshPriority,
                        raisedFreshPriority: raisedFreshPriority,
                        migratedPin: migratedPin,
                        originalPin: migratedPinSource,
                        management: management
                    )
                    if rolledBack {
                        freshCurrentPriority = previousFreshPriority
                    }
                    throw error
                }

                if migratedPin {
                    let peersToClear = snapshot.accounts.filter { other in
                        other.provider.lowercased() == "codex"
                            && other.credentialName != fresh.name
                            && other.credentialName != stale.name
                            && !removedNames.contains(other.credentialName ?? "")
                            && (other.canManage || other.hasAuthIndex)
                    }
                    if !peersToClear.isEmpty {
                        await Task.detached {
                            for other in peersToClear {
                                _ = try? await management.clearSessionAffinity(for: other)
                            }
                        }.value
                    }
                } else if readPinRecord()?.credentialName == stale.name {
                    deletePinRecord()
                }

                pruneCaches(for: stale.account.telemetryID)
                removedNames.insert(stale.name)
                removedCount += 1
            }

            livePriorityByName[fresh.name] = max(livePriorityByName[fresh.name] ?? 0, freshCurrentPriority)
            if matchingStale.isEmpty && freshCurrentPriority == 0 {
                freshNonDuplicateCandidates.append((entry: fresh, credential: freshCredential))
            }
        }

        for candidate in freshNonDuplicateCandidates {
            guard !Task.isCancelled else { break }
            guard readCurrentCredential(name: candidate.entry.name, expectedID: candidate.entry.account.telemetryID) != nil else {
                continue
            }
            let latestEntries = await entries()
            let activePin: GatewayPinRecord? = readPinRecord().flatMap { record in
                guard Self.verifiedPinnedAlias(for: record, in: latestEntries) != nil else { return nil }
                let liveValid = snapshot.accounts.allSatisfy { account in
                    guard account.provider.lowercased() == "codex",
                          let name = account.credentialName,
                          !removedNames.contains(name),
                          account.disabled != true else { return true }
                    let effective = max(max(0, account.priority ?? 0), livePriorityByName[name] ?? 0)
                    if name == record.credentialName {
                        return effective == record.pinnedPriority
                    }
                    return effective < record.pinnedPriority
                }
                return liveValid ? record : nil
            }
            var otherPositivePriorities: [Int] = []
            for entry in liveEntries where entry.name != candidate.entry.name
                && !removedNames.contains(entry.name)
                && entry.account.routingEnabled {
                let effective = max(entry.account.priority, livePriorityByName[entry.name] ?? 0)
                if effective > 0 {
                    otherPositivePriorities.append(effective)
                }
            }
            for account in snapshot.accounts where account.provider.lowercased() == "codex"
                && account.credentialName != candidate.entry.name
                && !removedNames.contains(account.credentialName ?? "")
                && account.disabled != true {
                let effective = max(0, account.priority ?? 0)
                if effective > 0 {
                    otherPositivePriorities.append(effective)
                }
            }
            let targetPriority: Int
            if let minPositive = otherPositivePriorities.min() {
                targetPriority = minPositive > 1 ? minPositive - 1 : 1
            } else {
                targetPriority = 1
            }
            if let activePin, targetPriority >= activePin.pinnedPriority {
                continue
            }
            if (try? await management.setPriority(targetPriority, for: candidate.credential)) != nil {
                livePriorityByName[candidate.entry.name] = targetPriority
            }
        }

        return removedCount
    }

    private func rollbackFreshMigration(
        freshCredential: GatewayAccount,
        previousFreshPriority: Int,
        raisedFreshPriority: Bool,
        migratedPin: Bool,
        originalPin: GatewayPinRecord?,
        management: GatewayAccountManagement
    ) async -> Bool {
        let freshRolledBack: Bool
        if raisedFreshPriority {
            freshRolledBack = await Task.detached {
                do {
                    try await management.setPriority(previousFreshPriority, for: freshCredential)
                    return true
                } catch {
                    return false
                }
            }.value
        } else {
            freshRolledBack = true
        }

        if migratedPin {
            if let originalPin, !raisedFreshPriority || freshRolledBack {
                do {
                    try writePinRecord(originalPin)
                } catch {
                    deletePinRecord()
                }
            } else {
                deletePinRecord()
            }
        }
        return freshRolledBack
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
            do {
                try await management.setPriority(existingRecord.previousPriority, for: targetCredential)
            } catch {
                let restored = await Self.restorePriority(
                    existingRecord.pinnedPriority,
                    for: targetCredential,
                    using: management
                )
                if !restored {
                    recordPendingRecovery(
                        expectedPriorities: [targetEntry.name: existingRecord.pinnedPriority],
                        requiresExplicitAdoption: false
                    )
                    if error is CancellationError {
                        throw GatewayError.unavailable
                    }
                }
                throw error
            }
            deletePinRecord()
            if targetCredential.canManage || targetCredential.hasAuthIndex {
                _ = await Task.detached {
                    try? await management.clearSessionAffinity(for: targetCredential)
                }.value
            }
            let resolvedAlias = (await entries()).first(where: { $0.name == targetEntry.name })?.account.alias
                ?? targetEntry.account.alias
            return .unpinned(alias: resolvedAlias, restoredPriority: existingRecord.previousPriority)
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
            do {
                try await management.setPriority(existingRecord.previousPriority, for: oldCredential)
            } catch {
                let restored = await Self.restorePriority(
                    existingRecord.pinnedPriority,
                    for: oldCredential,
                    using: management
                )
                if !restored {
                    deletePinRecord()
                    recordPendingRecovery(
                        expectedPriorities: [existingRecord.credentialName: existingRecord.pinnedPriority],
                        requiresExplicitAdoption: true
                    )
                    if error is CancellationError {
                        throw GatewayError.unavailable
                    }
                }
                throw error
            }
        }

        do {
            try await management.setPriority(pinnedPriority, for: targetCredential)
        } catch {
            let targetRolledBack = await Self.restorePriority(
                targetPriority,
                for: targetCredential,
                using: management
            )
            var expectedPriorities: [String: Int] = [:]
            var requiresExplicitAdoption = false
            if !targetRolledBack {
                expectedPriorities[targetEntry.name] = targetPriority
            }
            if willRestoreOld, let oldCredential, let existingRecord {
                let oldRolledBack = await Self.restorePriority(
                    existingRecord.pinnedPriority,
                    for: oldCredential,
                    using: management
                )
                if !oldRolledBack {
                    deletePinRecord()
                    expectedPriorities[existingRecord.credentialName] = existingRecord.pinnedPriority
                    requiresExplicitAdoption = true
                }
            }
            if !expectedPriorities.isEmpty || requiresExplicitAdoption {
                recordPendingRecovery(
                    expectedPriorities: expectedPriorities,
                    requiresExplicitAdoption: requiresExplicitAdoption
                )
                if error is CancellationError {
                    throw GatewayError.unavailable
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
            let targetRolledBack = await Self.restorePriority(
                targetPriority,
                for: targetCredential,
                using: management
            )
            var expected: [String: Int] = [:]
            if !targetRolledBack {
                expected[targetEntry.name] = targetPriority
            }
            if willRestoreOld, let oldCredential, let existingRecord {
                let oldRolledBack = targetRolledBack
                    ? await Self.restorePriority(existingRecord.pinnedPriority, for: oldCredential, using: management)
                    : false
                if !oldRolledBack {
                    expected[existingRecord.credentialName] = existingRecord.pinnedPriority
                }
            }
            if !expected.isEmpty || !targetRolledBack {
                deletePinRecord()
                recordPendingRecovery(
                    expectedPriorities: expected,
                    requiresExplicitAdoption: true
                )
            } else if !willRestoreOld {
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

        let resolvedAlias = (await entries()).first(where: { $0.name == targetEntry.name })?.account.alias
            ?? targetEntry.account.alias
        return .pinned(alias: resolvedAlias, priority: pinnedPriority)
    }

    func refreshUsage(using usage: any UsageFetching, aliases: Set<String>? = nil) async -> [Account] {
        let allEntries = await entries()
        if !allEntries.isEmpty {
            let liveIDs = Set(allEntries.map(\.account.telemetryID))
            windows = windows.filter { liveIDs.contains($0.key) }
            capWindows = capWindows.filter { liveIDs.contains($0.key) }
            unauthorizedTokens = unauthorizedTokens.filter { liveIDs.contains($0.key) }
            refreshAttemptedTokens = refreshAttemptedTokens.filter { liveIDs.contains($0.key) }
        }

        var accounts: [Account] = []
        for entry in allEntries where aliases?.contains(entry.account.alias) ?? true {
            if Task.isCancelled { break }
            let id = entry.account.telemetryID
            guard let initialDisk = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                continue
            }
            let initialToken = initialDisk.accessToken
            let needsLogin = JWT.isStale(initialToken) || unauthorizedTokens[id] == initialToken

            if !inFlightRefreshIDs.contains(id) && needsLogin && refreshAttemptedTokens[id] == initialToken {
                windows[id] = []
                accounts.append(account(from: initialDisk, entry: entry, windows: [], needsLogin: true))
                continue
            }

            if needsLogin {
                if let refreshedAccount = (await attemptGatewayRefreshAndUsageFetch(
                    entry: entry,
                    initialToken: initialToken,
                    using: usage
                )).account {
                    if Task.isCancelled { break }
                    accounts.append(refreshedAccount)
                }
                continue
            }

            let sequence = beginUsageSequence(for: id)
            do {
                let fetched = try await usage.fetch(accessToken: initialToken, accountID: initialDisk.accountID)
                guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                    pruneCaches(for: id)
                    continue
                }
                clearUnauthorized(for: id, matching: initialToken)
                clearRefreshAttempted(for: id, matching: initialToken)
                let account: Account
                if current.accessToken == initialToken {
                    let currentUsage = cacheUsage(fetched, for: id, sequence: sequence, storedCapUsage: entry.storedCapUsage)
                    account = self.account(from: current, entry: entry, windows: currentUsage, needsLogin: false)
                } else {
                    account = self.account(
                        from: current,
                        entry: entry,
                        windows: windows[id] ?? [],
                        needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
                    )
                }
                accounts.append(account)
            } catch UsageClient.UsageError.unauthorized {
                if let refreshedAccount = (await attemptGatewayRefreshAndUsageFetch(
                    entry: entry,
                    initialToken: initialToken,
                    using: usage
                )).account {
                    if Task.isCancelled { break }
                    accounts.append(refreshedAccount)
                }
            } catch is CancellationError {
                break
            } catch {
                guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                    pruneCaches(for: id)
                    continue
                }
                accounts.append(account(
                    from: current,
                    entry: entry,
                    windows: windows[id] ?? [],
                    needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
                ))
            }
        }
        return accounts
    }

    /// Targeted live usage fetch for the local Quota Hub bridge. Unlike `refreshUsage`,
    /// non-401 upstream errors return `.failed` instead of falling back to cached windows.
    func fetchLiveUsage(telemetryID: UUID, using usage: any UsageFetching) async -> QuotaHubUsageFetchResult {
        guard let entry = await entries().first(where: { $0.account.telemetryID == telemetryID }) else {
            return .notFound
        }
        let id = entry.account.telemetryID
        guard let initialDisk = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return .notFound
        }
        let initialToken = initialDisk.accessToken
        let isStaleOrUnauthorized = JWT.isStale(initialToken) || unauthorizedTokens[id] == initialToken

        if !inFlightRefreshIDs.contains(id) && isStaleOrUnauthorized && refreshAttemptedTokens[id] == initialToken {
            windows[id] = []
            return .unauthorized
        }

        if isStaleOrUnauthorized {
            let outcome = await attemptGatewayRefreshAndUsageFetch(
                entry: entry,
                initialToken: initialToken,
                using: usage
            )
            return Self.mapLiveFetchOutcome(outcome)
        }

        let sequence = beginUsageSequence(for: id)
        do {
            let fetched = try await usage.fetch(accessToken: initialToken, accountID: initialDisk.accountID)
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return .notFound
            }
            clearUnauthorized(for: id, matching: initialToken)
            clearRefreshAttempted(for: id, matching: initialToken)
            guard !fetched.isEmpty else { return .failed }
            if current.accessToken == initialToken {
                let currentUsage = cacheUsage(fetched, for: id, sequence: sequence, storedCapUsage: entry.storedCapUsage)
                return .ok(self.account(from: current, entry: entry, windows: currentUsage, needsLogin: false))
            }
            // Token rotated while usage.fetch was in flight: never attach `needsLogin: false`
            // to an unvalidated rotated token or cache under it.
            if JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken {
                let outcome = await attemptGatewayRefreshAndUsageFetch(
                    entry: entry,
                    initialToken: current.accessToken,
                    using: usage
                )
                return Self.mapLiveFetchOutcome(outcome)
            }
            // Return keyed to `initialDisk` so QuotaHubBridge caches under `initialToken` and
            // validates the newly rotated `current` token cleanly on the next poll.
            return .ok(self.account(from: initialDisk, entry: entry, windows: fetched, needsLogin: false))
        } catch UsageClient.UsageError.unauthorized {
            let outcome = await attemptGatewayRefreshAndUsageFetch(
                entry: entry,
                initialToken: initialToken,
                using: usage
            )
            return Self.mapLiveFetchOutcome(outcome)
        } catch {
            return .failed
        }
    }

    private func isHealthyCredentialToken(_ token: String, for id: UUID) -> Bool {
        !token.isEmpty && !JWT.isStale(token) && unauthorizedTokens[id] != token
    }

    /// Reads the live on-disk credential and refreshes it through gateway management when
    /// stale or explicitly requested (e.g. after a 401 on WHAM credits/consume).
    /// When `failedAccessToken` is provided on a forced retry, an already-rotated healthy token
    /// on disk is returned immediately without forcing a redundant refresh or poisoning it.
    func prepareCredentialForQuotaHub(
        telemetryID: UUID,
        forceRefresh: Bool,
        failedAccessToken: String? = nil
    ) async -> QuotaHubCredentialResult {
        guard let entry = await entries().first(where: { $0.account.telemetryID == telemetryID }) else {
            return .notFound
        }
        let id = entry.account.telemetryID
        guard let initialDisk = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return .notFound
        }
        let initialToken = initialDisk.accessToken
        if forceRefresh,
           let failedAccessToken,
           !failedAccessToken.isEmpty,
           initialToken != failedAccessToken,
           isHealthyCredentialToken(initialToken, for: id) {
            clearUnauthorized(for: id, matching: failedAccessToken)
            clearRefreshAttempted(for: id, matching: failedAccessToken)
            return .ready(self.account(from: initialDisk, entry: entry, windows: windows[id] ?? [], needsLogin: false))
        }
        let needsRefresh = forceRefresh || JWT.isStale(initialToken) || unauthorizedTokens[id] == initialToken
        if !needsRefresh {
            return .ready(self.account(from: initialDisk, entry: entry, windows: windows[id] ?? [], needsLogin: false))
        }
        if !forceRefresh && !inFlightRefreshIDs.contains(id) && refreshAttemptedTokens[id] == initialToken {
            return .unauthorized
        }

        do {
            try await beginRefresh(for: id)
        } catch {
            return .failed
        }
        defer { endRefresh(for: id) }

        guard let beforeRefresh = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return .notFound
        }
        let expectedFailedToken = forceRefresh ? (failedAccessToken ?? initialToken) : initialToken
        if beforeRefresh.accessToken != expectedFailedToken,
           isHealthyCredentialToken(beforeRefresh.accessToken, for: id) {
            clearUnauthorized(for: id, matching: expectedFailedToken)
            clearRefreshAttempted(for: id, matching: expectedFailedToken)
            return .ready(self.account(from: beforeRefresh, entry: entry, windows: windows[id] ?? [], needsLogin: false))
        }
        let tokenToRefresh = beforeRefresh.accessToken
        if !forceRefresh && refreshAttemptedTokens[id] == tokenToRefresh
            && (JWT.isStale(tokenToRefresh) || unauthorizedTokens[id] == tokenToRefresh) {
            return .unauthorized
        }

        let snapshot: GatewaySnapshot
        let management: GatewayAccountManagement
        do {
            (snapshot, management) = try await managementProvider()
        } catch {
            return .failed
        }
        guard snapshot.status == .reachable else { return .failed }

        guard let credential = snapshot.accounts.first(where: {
            $0.provider.lowercased() == "codex" && $0.credentialName == entry.name
        }), credential.canManage else {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return .notFound
            }
            if current.accessToken != tokenToRefresh,
               isHealthyCredentialToken(current.accessToken, for: id) {
                clearUnauthorized(for: id, matching: tokenToRefresh)
                clearRefreshAttempted(for: id, matching: tokenToRefresh)
                return .ready(self.account(from: current, entry: entry, windows: windows[id] ?? [], needsLogin: false))
            }
            return .unauthorized
        }

        guard let preCall = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return .notFound
        }
        if preCall.accessToken != tokenToRefresh,
           isHealthyCredentialToken(preCall.accessToken, for: id) {
            clearUnauthorized(for: id, matching: tokenToRefresh)
            clearRefreshAttempted(for: id, matching: tokenToRefresh)
            return .ready(self.account(from: preCall, entry: entry, windows: windows[id] ?? [], needsLogin: false))
        }

        let refreshedTokenSource = preCall.accessToken
        do {
            try await management.refresh(credential)
        } catch is CancellationError {
            return .failed
        } catch {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return .notFound
            }
            if current.accessToken != refreshedTokenSource,
               isHealthyCredentialToken(current.accessToken, for: id) {
                clearUnauthorized(for: id, matching: refreshedTokenSource)
                clearRefreshAttempted(for: id, matching: refreshedTokenSource)
                return .ready(self.account(from: current, entry: entry, windows: windows[id] ?? [], needsLogin: false))
            }
            unauthorizedTokens[id] = refreshedTokenSource
            refreshAttemptedTokens[id] = refreshedTokenSource
            return .unauthorized
        }

        guard let refreshed = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return .notFound
        }
        guard refreshed.accessToken != refreshedTokenSource,
              isHealthyCredentialToken(refreshed.accessToken, for: id) else {
            unauthorizedTokens[id] = refreshed.accessToken
            refreshAttemptedTokens[id] = refreshed.accessToken
            return .unauthorized
        }
        clearUnauthorized(for: id, matching: refreshedTokenSource)
        clearRefreshAttempted(for: id, matching: refreshedTokenSource)
        return .ready(self.account(from: refreshed, entry: entry, windows: windows[id] ?? [], needsLogin: false))
    }

    private static func mapLiveFetchOutcome(
        _ outcome: (account: Account?, liveFetched: Bool, transientGatewayFailure: Bool)
    ) -> QuotaHubUsageFetchResult {
        if outcome.transientGatewayFailure { return .failed }
        guard let account = outcome.account else {
            return Task.isCancelled ? .failed : .notFound
        }
        if account.needsLogin { return .unauthorized }
        guard outcome.liveFetched, !account.usage.isEmpty else { return .failed }
        return .ok(account)
    }

    private func attemptGatewayRefreshAndUsageFetch(
        entry: Entry,
        initialToken: String,
        using usage: any UsageFetching
    ) async -> (account: Account?, liveFetched: Bool, transientGatewayFailure: Bool) {
        let id = entry.account.telemetryID
        do {
            try await beginRefresh(for: id)
        } catch {
            return (nil, false, false)
        }
        defer { endRefresh(for: id) }

        guard let beforeRefresh = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return (nil, false, false)
        }

        // If another concurrent refresh or external rotation already replaced the token with a fresh one,
        // skip management.refresh and either honor existing suppression or retry usage.fetch directly.
        if beforeRefresh.accessToken != initialToken && !JWT.isStale(beforeRefresh.accessToken) {
            if unauthorizedTokens[id] == beforeRefresh.accessToken && refreshAttemptedTokens[id] == beforeRefresh.accessToken {
                windows[id] = []
                return (self.account(from: beforeRefresh, entry: entry, windows: [], needsLogin: true), false, false)
            }
            let r = await fetchUsageForRotatedCredential(
                beforeRefresh,
                entry: entry,
                previousToken: initialToken,
                using: usage
            )
            return (r.account, r.liveFetched, false)
        }

        let tokenToRefresh = beforeRefresh.accessToken
        if refreshAttemptedTokens[id] == tokenToRefresh
            && (JWT.isStale(tokenToRefresh) || unauthorizedTokens[id] == tokenToRefresh) {
            windows[id] = []
            return (self.account(from: beforeRefresh, entry: entry, windows: [], needsLogin: true), false, false)
        }

        let snapshot: GatewaySnapshot
        let management: GatewayAccountManagement
        do {
            (snapshot, management) = try await managementProvider()
        } catch is CancellationError {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, true)
            }
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false, true)
        } catch {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, true)
            }
            if current.accessToken == tokenToRefresh {
                unauthorizedTokens[id] = tokenToRefresh
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false, true)
            }
            if !JWT.isStale(current.accessToken) {
                let r = await fetchUsageForRotatedCredential(
                    current,
                    entry: entry,
                    previousToken: tokenToRefresh,
                    using: usage
                )
                return (r.account, r.liveFetched, false)
            }
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: true
            ), false, true)
        }

        guard snapshot.status == .reachable else {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, true)
            }
            if current.accessToken == tokenToRefresh {
                unauthorizedTokens[id] = tokenToRefresh
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false, true)
            }
            if !JWT.isStale(current.accessToken) {
                let r = await fetchUsageForRotatedCredential(
                    current,
                    entry: entry,
                    previousToken: tokenToRefresh,
                    using: usage
                )
                return (r.account, r.liveFetched, false)
            }
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: true
            ), false, true)
        }

        let matchingCredential = snapshot.accounts.first {
            $0.provider.lowercased() == "codex" && $0.credentialName == entry.name
        }

        guard let credential = matchingCredential else {
            // Reachable snapshot does not yet list this credential: if deleted on disk, prune;
            // if still on disk (unindexed race), mark unauthorized without setting refreshAttemptedTokens
            // so the next poll retries once indexed.
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, false)
            }
            if current.accessToken == tokenToRefresh {
                unauthorizedTokens[id] = tokenToRefresh
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false, false)
            }
            if !JWT.isStale(current.accessToken) {
                let r = await fetchUsageForRotatedCredential(
                    current,
                    entry: entry,
                    previousToken: tokenToRefresh,
                    using: usage
                )
                return (r.account, r.liveFetched, false)
            }
            return (self.account(from: current, entry: entry, windows: windows[id] ?? [], needsLogin: true), false, false)
        }

        guard credential.canManage else {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, false)
            }
            if current.accessToken == tokenToRefresh {
                unauthorizedTokens[id] = tokenToRefresh
                refreshAttemptedTokens[id] = tokenToRefresh
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false, false)
            }
            if !JWT.isStale(current.accessToken) {
                let r = await fetchUsageForRotatedCredential(
                    current,
                    entry: entry,
                    previousToken: tokenToRefresh,
                    using: usage
                )
                return (r.account, r.liveFetched, false)
            }
            return (self.account(from: current, entry: entry, windows: windows[id] ?? [], needsLogin: true), false, false)
        }

        // Re-verify immediately before invoking management.refresh(credential).
        guard let preCall = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return (nil, false, false)
        }
        if preCall.accessToken != tokenToRefresh && !JWT.isStale(preCall.accessToken) {
            if unauthorizedTokens[id] == preCall.accessToken && refreshAttemptedTokens[id] == preCall.accessToken {
                windows[id] = []
                return (self.account(from: preCall, entry: entry, windows: [], needsLogin: true), false, false)
            }
            let r = await fetchUsageForRotatedCredential(
                preCall,
                entry: entry,
                previousToken: tokenToRefresh,
                using: usage
            )
            return (r.account, r.liveFetched, false)
        }

        let refreshedTokenSource = preCall.accessToken
        do {
            try await management.refresh(credential)
        } catch is CancellationError {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, true)
            }
            clearRefreshAttempted(for: id, matching: refreshedTokenSource)
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false, true)
        } catch {
            guard let current = readCurrentCredential(name: entry.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false, false)
            }
            if current.accessToken == refreshedTokenSource {
                unauthorizedTokens[id] = refreshedTokenSource
                refreshAttemptedTokens[id] = refreshedTokenSource
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false, false)
            }
            clearUnauthorized(for: id, matching: refreshedTokenSource)
            clearRefreshAttempted(for: id, matching: refreshedTokenSource)
            if !JWT.isStale(current.accessToken) {
                let r = await fetchUsageForRotatedCredential(
                    current,
                    entry: entry,
                    previousToken: refreshedTokenSource,
                    using: usage
                )
                return (r.account, r.liveFetched, false)
            }
            return (self.account(from: current, entry: entry, windows: windows[id] ?? [], needsLogin: true), false, false)
        }

        guard let refreshed = readCurrentCredential(name: entry.name, expectedID: id) else {
            pruneCaches(for: id)
            return (nil, false, false)
        }

        guard refreshed.accessToken != refreshedTokenSource,
              !JWT.isStale(refreshed.accessToken) else {
            let finalToken = refreshed.accessToken
            unauthorizedTokens[id] = finalToken
            refreshAttemptedTokens[id] = finalToken
            windows[id] = []
            return (self.account(from: refreshed, entry: entry, windows: [], needsLogin: true), false, false)
        }

        let r = await fetchUsageForRotatedCredential(
            refreshed,
            entry: entry,
            previousToken: refreshedTokenSource,
            using: usage
        )
        return (r.account, r.liveFetched, false)
    }

    private func fetchUsageForRotatedCredential(
        _ refreshed: DiskCredentialState,
        entry: Entry,
        previousToken: String,
        using usage: any UsageFetching
    ) async -> (account: Account?, liveFetched: Bool) {
        let id = refreshed.telemetryID
        let rotatedToken = refreshed.accessToken
        clearUnauthorized(for: id, matching: previousToken)
        clearRefreshAttempted(for: id, matching: previousToken)
        let sequence = beginUsageSequence(for: id)
        do {
            let fetched = try await usage.fetch(
                accessToken: rotatedToken,
                accountID: refreshed.accountID
            )
            guard let current = readCurrentCredential(name: refreshed.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false)
            }
            clearUnauthorized(for: id, matching: rotatedToken)
            clearRefreshAttempted(for: id, matching: rotatedToken)
            if current.accessToken == rotatedToken {
                let currentUsage = cacheUsage(fetched, for: id, sequence: sequence, storedCapUsage: entry.storedCapUsage)
                return (self.account(from: current, entry: entry, windows: currentUsage, needsLogin: false), !currentUsage.isEmpty)
            }
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false)
        } catch UsageClient.UsageError.unauthorized {
            guard let current = readCurrentCredential(name: refreshed.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false)
            }
            if current.accessToken == rotatedToken {
                unauthorizedTokens[id] = rotatedToken
                refreshAttemptedTokens[id] = rotatedToken
                windows[id] = []
                return (self.account(from: current, entry: entry, windows: [], needsLogin: true), false)
            }
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false)
        } catch is CancellationError {
            guard let current = readCurrentCredential(name: refreshed.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false)
            }
            clearRefreshAttempted(for: id, matching: rotatedToken)
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false)
        } catch {
            guard let current = readCurrentCredential(name: refreshed.name, expectedID: id) else {
                pruneCaches(for: id)
                return (nil, false)
            }
            clearRefreshAttempted(for: id, matching: rotatedToken)
            return (self.account(
                from: current,
                entry: entry,
                windows: windows[id] ?? [],
                needsLogin: JWT.isStale(current.accessToken) || unauthorizedTokens[id] == current.accessToken
            ), false)
        }
    }

    private func pruneCaches(for id: UUID) {
        windows.removeValue(forKey: id)
        capWindows.removeValue(forKey: id)
        unauthorizedTokens.removeValue(forKey: id)
        refreshAttemptedTokens.removeValue(forKey: id)
    }

    private func clearUnauthorized(for id: UUID, matching token: String) {
        if unauthorizedTokens[id] == token {
            unauthorizedTokens.removeValue(forKey: id)
        }
    }

    private func clearRefreshAttempted(for id: UUID, matching token: String) {
        if refreshAttemptedTokens[id] == token {
            refreshAttemptedTokens.removeValue(forKey: id)
        }
    }

    private func beginRefresh(for id: UUID) async throws {
        try Task.checkCancellation()
        if inFlightRefreshIDs.contains(id) {
            let waiterID = UUID()
            pendingRefreshWaiterIDs.insert(waiterID)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    pendingRefreshWaiterIDs.remove(waiterID)
                    if cancelledRefreshWaiterIDs.remove(waiterID) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if !inFlightRefreshIDs.contains(id) {
                        inFlightRefreshIDs.insert(id)
                        continuation.resume()
                        return
                    }
                    refreshWaiters[id, default: []].append((id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelRefreshWaiter(waiterID, for: id) }
            }
            if Task.isCancelled {
                endRefresh(for: id)
                throw CancellationError()
            }
        } else {
            inFlightRefreshIDs.insert(id)
        }
    }

    private func cancelRefreshWaiter(_ waiterID: UUID, for id: UUID) {
        if var waiters = refreshWaiters[id],
           let index = waiters.firstIndex(where: { $0.id == waiterID }) {
            let waiter = waiters.remove(at: index)
            if waiters.isEmpty {
                refreshWaiters.removeValue(forKey: id)
            } else {
                refreshWaiters[id] = waiters
            }
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        if pendingRefreshWaiterIDs.contains(waiterID) {
            cancelledRefreshWaiterIDs.insert(waiterID)
        }
    }

    private func endRefresh(for id: UUID) {
        if var waiters = refreshWaiters[id], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                refreshWaiters.removeValue(forKey: id)
            } else {
                refreshWaiters[id] = waiters
            }
            next.continuation.resume()
        } else {
            inFlightRefreshIDs.remove(id)
        }
    }

    func beginUsageSequence(for account: Account) -> UInt64 {
        beginUsageSequence(for: account.telemetryID)
    }

    func observe(_ account: Account, windows: [UsageWindow], sequence: UInt64? = nil) {
        let id = account.telemetryID
        let appliedSequence = sequence ?? beginUsageSequence(for: id)
        cacheUsage(windows, for: id, sequence: appliedSequence, storedCapUsage: account.retainedCapUsage)
        guard latestAppliedUsageSequence[id] == appliedSequence, !windows.isEmpty else { return }
        clearUnauthorized(for: id, matching: account.accessToken)
        clearRefreshAttempted(for: id, matching: account.accessToken)
    }

    private func beginUsageSequence(for id: UUID) -> UInt64 {
        nextUsageSequence[id, default: 0] += 1
        return nextUsageSequence[id, default: 0]
    }

    @discardableResult
    private func cacheUsage(
        _ fetched: [UsageWindow], for id: UUID, sequence: UInt64, storedCapUsage: [UsageWindow]
    ) -> [UsageWindow] {
        let acceptedCapWindows = fetched.filter { window in
            let key = Self.usageWindowIdentity(window)
            guard sequence >= (latestAppliedCapWindowSequence[id]?[key] ?? 0) else { return false }
            latestAppliedCapWindowSequence[id, default: [:]][key] = sequence
            return true
        }
        if !acceptedCapWindows.isEmpty {
            capWindows[id] = Self.mergeRetainedCapWindows(
                previous: capWindows[id] ?? storedCapUsage,
                current: acceptedCapWindows
            )
        }
        guard sequence >= latestAppliedUsageSequence[id, default: 0] else { return windows[id] ?? [] }
        latestAppliedUsageSequence[id] = sequence
        windows[id] = fetched
        return fetched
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

    public func applyRanking(_ orderedAliases: [String]) async throws {
        try await beginMutation()
        defer { endMutation() }

        let currentEntries = await entries()
        try await applyRankingLocked(orderedAliases, currentEntries: currentEntries)
    }

    public func reorderAccount(_ alias: String, toIndex target: Int) async throws {
        try await beginMutation()
        defer { endMutation() }

        let currentEntries = await entries()
        guard let from = currentEntries.firstIndex(where: { $0.account.alias == alias }) else {
            throw GatewayError.accountNotFound
        }
        guard currentEntries.count > 1 else { return }
        let to = min(max(target, 0), currentEntries.count - 1)
        guard from != to else { return }

        var reorderedAliases = currentEntries.map(\.account.alias)
        let moved = reorderedAliases.remove(at: from)
        reorderedAliases.insert(moved, at: to)
        try await applyRankingLocked(reorderedAliases, currentEntries: currentEntries)
    }

    private func applyRankingLocked(
        _ orderedAliases: [String],
        currentEntries: [Entry]
    ) async throws {
        guard !orderedAliases.isEmpty, !currentEntries.isEmpty else {
            throw GatewayError.accountConflict
        }
        let uniqueRequested = Set(orderedAliases)
        guard uniqueRequested.count == orderedAliases.count else {
            throw GatewayError.accountConflict
        }

        let entryByAlias = Dictionary(uniqueKeysWithValues: currentEntries.map { ($0.account.alias, $0) })
        var requestedEntries: [Entry] = []
        requestedEntries.reserveCapacity(orderedAliases.count)
        for alias in orderedAliases {
            guard let entry = entryByAlias[alias] else {
                throw GatewayError.accountConflict
            }
            requestedEntries.append(entry)
        }

        let allAliases = Set(currentEntries.map(\.account.alias))
        let enabledAliases = Set(currentEntries.filter { $0.account.routingEnabled }.map(\.account.alias))
        let initialEnabledNames = Set(currentEntries.filter { $0.account.routingEnabled }.map(\.name))
        let resolvedInitialEntries: [Entry]
        if uniqueRequested == allAliases {
            resolvedInitialEntries = requestedEntries
        } else if !enabledAliases.isEmpty && uniqueRequested == enabledAliases {
            let disabledEntries = currentEntries.filter { !$0.account.routingEnabled }
            resolvedInitialEntries = requestedEntries + disabledEntries
        } else {
            throw GatewayError.accountConflict
        }

        let (snapshot, management) = try await managementProvider()
        try Task.checkCancellation()
        guard snapshot.status == .reachable else { throw GatewayError.unavailable }

        let liveEntries = await entries()
        guard Set(liveEntries.map(\.name)) == Set(resolvedInitialEntries.map(\.name)),
              Set(liveEntries.filter { $0.account.routingEnabled }.map(\.name)) == initialEnabledNames else {
            throw GatewayError.accountConflict
        }
        struct PlannedEntry {
            let entry: Entry
            let credential: GatewayAccount
            let diskPriority: Int
            let livePriority: Int
            let currentEffectivePriority: Int
            var targetPriority: Int

            var needsWrite: Bool {
                diskPriority != targetPriority || livePriority != targetPriority
            }
        }

        var plan: [PlannedEntry] = []
        plan.reserveCapacity(resolvedInitialEntries.count)
        for initialEntry in resolvedInitialEntries {
            guard let liveEntry = liveEntries.first(where: {
                $0.name == initialEntry.name && $0.account.telemetryID == initialEntry.account.telemetryID
            }),
                  readCurrentCredential(name: liveEntry.name, expectedID: liveEntry.account.telemetryID) != nil,
                  let credential = snapshot.accounts.first(where: {
                      $0.provider.lowercased() == "codex"
                          && $0.credentialName == liveEntry.name
                          && $0.canManage
                  }) else {
                throw GatewayError.accountNotFound
            }
            let diskPriority = liveEntry.account.priority
            let livePriority = max(0, credential.priority ?? 0)
            let currentEffective = max(diskPriority, livePriority)
            plan.append(PlannedEntry(
                entry: liveEntry,
                credential: credential,
                diskPriority: diskPriority,
                livePriority: livePriority,
                currentEffectivePriority: currentEffective,
                targetPriority: 0
            ))
        }

        let count = plan.count
        for index in 0..<count {
            plan[index].targetPriority = count - index
        }

        let existingRecord = readPinRecord()
        let validPin = existingRecord.flatMap { record in
            Self.verifiedPinnedAlias(for: record, in: liveEntries, snapshotAccounts: snapshot.accounts) != nil
                ? record : nil
        }

        let updatedPinRecord: GatewayPinRecord?
        if let pin = validPin, plan.first?.entry.name == pin.credentialName {
            let targetPriority0 = max(pin.pinnedPriority, count + 1)
            plan[0].targetPriority = targetPriority0
            updatedPinRecord = GatewayPinRecord(
                credentialName: pin.credentialName,
                previousPriority: count,
                pinnedPriority: targetPriority0
            )
        } else {
            updatedPinRecord = nil
        }

        var mutated: [RollbackEntry] = []
        var attempted: RollbackEntry?
        do {
            for item in plan where item.needsWrite {
                try Task.checkCancellation()
                let entryRecord = RollbackEntry(
                    alias: item.entry.account.alias,
                    credential: item.credential,
                    previousPriority: item.livePriority,
                    hadPreExistingDrift: item.diskPriority != item.livePriority
                )
                attempted = entryRecord
                try await management.setPriority(item.targetPriority, for: item.credential)
                mutated.append(entryRecord)
                attempted = nil
            }
        } catch {
            var rollbackTargets = Array(mutated.reversed())
            if let uncertain = attempted {
                rollbackTargets.insert(uncertain, at: 0)
            }
            if !rollbackTargets.isEmpty {
                let report = await Self.rollbackEntries(rollbackTargets, using: management)
                if !report.unrecoveredAliases.isEmpty {
                    recordPendingRecovery(
                        expectedPriorities: report.expectedPriorities,
                        requiresExplicitAdoption: report.requiresExplicitAdoption
                    )
                    let reason = (error as? GatewayError)?.errorDescription ?? "the gateway request failed"
                    throw GatewayCodexAccountsError.rankingRollbackIncomplete(
                        reason: reason,
                        unrecoveredAliases: report.unrecoveredAliases
                    )
                }
            }
            throw error
        }

        if let updatedPinRecord {
            if updatedPinRecord != validPin {
                do {
                    try writePinRecord(updatedPinRecord)
                } catch {
                    if !mutated.isEmpty {
                        let report = await Self.rollbackEntries(Array(mutated.reversed()), using: management)
                        if !report.unrecoveredAliases.isEmpty {
                            recordPendingRecovery(
                                expectedPriorities: report.expectedPriorities,
                                requiresExplicitAdoption: report.requiresExplicitAdoption
                            )
                            let reason = GatewayError.settingsUnavailable.errorDescription
                                ?? "the gateway pin record could not be updated"
                            throw GatewayCodexAccountsError.rankingRollbackIncomplete(
                                reason: reason,
                                unrecoveredAliases: report.unrecoveredAliases
                            )
                        }
                    }
                    throw GatewayError.settingsUnavailable
                }
            }
        } else if existingRecord != nil {
            deletePinRecord()
        }

        if !mutated.isEmpty {
            var seenKeys = Set<String>()
            var credentialsToClear: [GatewayAccount] = []
            for account in snapshot.accounts where account.provider.lowercased() == "codex"
                && (account.canManage || account.hasAuthIndex) {
                let key = account.credentialName ?? account.authIndex ?? account.id
                if seenKeys.insert(key).inserted {
                    credentialsToClear.append(account)
                }
            }
            if !credentialsToClear.isEmpty {
                let toClear = credentialsToClear
                await Task.detached {
                    for credential in toClear {
                        _ = try? await management.clearSessionAffinity(for: credential)
                    }
                }.value
            }
        }
    }

    private func recordPendingRecovery(
        expectedPriorities: [String: Int],
        requiresExplicitAdoption: Bool
    ) {
        if var existing = pendingRecovery {
            for (name, priority) in expectedPriorities where existing.expectedPriorities[name] == nil {
                existing.expectedPriorities[name] = priority
            }
            existing.requiresExplicitAdoption = existing.requiresExplicitAdoption || requiresExplicitAdoption
            pendingRecovery = existing
        } else {
            pendingRecovery = RecoveryExpectation(
                expectedPriorities: expectedPriorities,
                requiresExplicitAdoption: requiresExplicitAdoption
            )
        }
    }

    private static func restorePriority(
        _ priority: Int,
        for credential: GatewayAccount,
        using management: GatewayAccountManagement
    ) async -> Bool {
        await Task.detached {
            do {
                try await management.setPriority(priority, for: credential)
                return true
            } catch {
                return false
            }
        }.value
    }

    private static func rollbackEntries(
        _ targets: [RollbackEntry],
        using management: GatewayAccountManagement
    ) async -> RollbackReport {
        await Task.detached {
            var failed: [String] = []
            var seen = Set<String>()
            var expectedPriorities: [String: Int] = [:]
            var requiresExplicitAdoption = false
            for entry in targets {
                do {
                    try await management.setPriority(entry.previousPriority, for: entry.credential)
                    // When disk and live gateway priorities already disagreed before mutation,
                    // a single priority write cannot restore both distinct pre-existing values.
                    if entry.hadPreExistingDrift {
                        requiresExplicitAdoption = true
                        if seen.insert(entry.alias).inserted {
                            failed.append(entry.alias)
                        }
                    }
                } catch {
                    if entry.hadPreExistingDrift {
                        requiresExplicitAdoption = true
                    } else if let credentialName = entry.credential.credentialName {
                        expectedPriorities[credentialName] = entry.previousPriority
                    }
                    if seen.insert(entry.alias).inserted {
                        failed.append(entry.alias)
                    }
                }
            }
            return RollbackReport(
                unrecoveredAliases: failed,
                expectedPriorities: expectedPriorities,
                requiresExplicitAdoption: requiresExplicitAdoption
            )
        }.value
    }

    /// Performs a read-only check verifying live gateway reachability and disk-vs-live
    /// parity (without modifying `pendingRecovery`), used to decide whether explicit user
    /// adoption of the live order may be offered.
    public func canExplicitlyAdoptRoutingState() async -> Bool {
        await evaluateAuthoritativeRoutingState(explicitAdoption: true, consumePendingRecovery: false)
    }

    /// Performs a fresh live gateway management readback and verifies that on-disk Codex
    /// credential priorities, disabled flags, pin records, and any unrecovered rollback
    /// expectations agree before clearing a recovery gate.
    /// - Parameter explicitAdoption: Pass `true` ONLY after an explicit user confirmation
    ///   adopting the verified consistent live/disk state.
    public func verifyAuthoritativeRoutingState(explicitAdoption: Bool = false) async -> Bool {
        await evaluateAuthoritativeRoutingState(
            explicitAdoption: explicitAdoption,
            consumePendingRecovery: true
        )
    }

    private func evaluateAuthoritativeRoutingState(
        explicitAdoption: Bool,
        consumePendingRecovery: Bool
    ) async -> Bool {
        guard !mutationInFlight else { return false }
        let generationBefore = mutationGeneration
        let snapshot: GatewaySnapshot
        do {
            (snapshot, _) = try await managementProvider()
        } catch {
            return false
        }
        guard !Task.isCancelled, !mutationInFlight, mutationGeneration == generationBefore,
              snapshot.status == .reachable else {
            return false
        }

        let liveCodexAccounts = snapshot.accounts.filter { $0.provider.lowercased() == "codex" }
        var liveByName: [String: GatewayAccount] = [:]
        for account in liveCodexAccounts {
            if let name = account.credentialName, liveByName[name] == nil {
                liveByName[name] = account
            }
        }
        let currentEntries = await entries()
        guard !Task.isCancelled, !mutationInFlight, mutationGeneration == generationBefore else {
            return false
        }
        // Fail closed if the live gateway reports Codex credentials while on-disk reading
        // returned empty (e.g. transient permission/directory read failure).
        if !liveCodexAccounts.isEmpty && currentEntries.isEmpty {
            return false
        }
        var diskByName: [String: Entry] = [:]
        for entry in currentEntries {
            diskByName[entry.name] = entry
            guard let live = liveByName[entry.name] else { return false }
            let livePriority = max(0, live.priority ?? 0)
            let liveEnabled = live.disabled != true
            guard entry.account.priority == livePriority,
                  entry.account.routingEnabled == liveEnabled else {
                return false
            }
        }
        let pinRecord = readPinRecord()
        let hasStalePinRecord: Bool
        if let pin = pinRecord {
            hasStalePinRecord = Self.verifiedPinnedAlias(
                for: pin,
                in: currentEntries,
                snapshotAccounts: snapshot.accounts
            ) == nil
        } else {
            hasStalePinRecord = false
        }
        if hasStalePinRecord && !explicitAdoption {
            return false
        }

        if let pending = pendingRecovery {
            // Every unrecovered target still present in the live gateway must have verified disk parity.
            for credentialName in pending.expectedPriorities.keys {
                if let live = liveByName[credentialName] {
                    guard let disk = diskByName[credentialName],
                          disk.account.priority == max(0, live.priority ?? 0) else {
                        return false
                    }
                }
            }
            if !explicitAdoption {
                if pending.requiresExplicitAdoption {
                    return false
                }
                for (credentialName, expectedPriority) in pending.expectedPriorities {
                    guard let live = liveByName[credentialName],
                          let disk = diskByName[credentialName],
                          max(0, live.priority ?? 0) == expectedPriority,
                          disk.account.priority == expectedPriority else {
                        return false
                    }
                }
            }
            if consumePendingRecovery {
                if hasStalePinRecord {
                    deletePinRecord()
                }
                pendingRecovery = nil
            }
        } else if hasStalePinRecord && explicitAdoption && consumePendingRecovery {
            deletePinRecord()
        }
        return true
    }

    func resetCooldown(telemetryID: UUID) async throws -> Bool {
        try await beginMutation()
        defer { endMutation() }

        guard let entry = await entries().first(where: { $0.account.telemetryID == telemetryID }) else {
            return false
        }
        let (snapshot, management) = try await managementProvider()
        try Task.checkCancellation()
        guard let credential = snapshot.accounts.first(where: {
            $0.provider.lowercased() == "codex" && $0.credentialName == entry.name
        }),
              readCurrentCredential(name: entry.name, expectedID: telemetryID) != nil else {
            throw GatewayError.accountNotFound
        }
        try await management.resetCooldown(for: credential)
        return true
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
        let storedCapUsage: [UsageWindow]
    }

    private struct DiskCredentialState {
        let name: String
        let telemetryID: UUID
        let accountID: String
        let credentialOwnerID: String
        let userID: String
        let email: String
        let planType: String?
        let accessToken: String
        let priority: Int
        let routingEnabled: Bool
    }

    private struct WorkspaceDuplicateKey: Hashable {
        let accountID: String
        let credentialOwnerID: String
        let identityKey: String
    }

    private struct ParsedCredential {
        let name: String
        let credential: Credential
        let accountID: String
        let credentialOwnerID: String
        let userID: String
        let email: String
        let planType: String?
        let previousAccount: Account?
        let protectionAccount: Account?
        let telemetryID: UUID
        let shortID: String
        let priority: Int
        let routingEnabled: Bool
        let needsLogin: Bool
        let lastRefreshDate: Date

        var workspaceDuplicateKey: WorkspaceDuplicateKey {
            let trimmedUserID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let identityKey: String
            if !trimmedUserID.isEmpty {
                identityKey = "user:\(trimmedUserID)"
            } else if !trimmedEmail.isEmpty {
                identityKey = "email:\(trimmedEmail)"
            } else {
                identityKey = "file:\(name)"
            }
            return WorkspaceDuplicateKey(
                accountID: accountID,
                credentialOwnerID: credentialOwnerID,
                identityKey: identityKey
            )
        }
    }

    private struct Credential: Decodable {
        let type: String
        let access_token: String
        let account_id: String?
        let email: String?
        let plan_type: String?
        let disabled: Bool?
        let priority: Int?
        let last_refresh: String?

        private enum CodingKeys: String, CodingKey {
            case type, access_token, account_id, email, plan_type, disabled, priority, last_refresh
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
            last_refresh = try container.decodeIfPresent(String.self, forKey: .last_refresh)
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
        let previous = await legacyStore.all()
        guard isRosterAvailable else { return [] }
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

        let parsed: [ParsedCredential] = names.compactMap { rawName in
            guard let name = GatewayAccountManagement.safeCredentialName(rawName),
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
            let protectionMatches = exactMatches.isEmpty ? compatiblePrevious.filter {
                $0.accountID == accountID
            } : exactMatches
            let protectionAccount = protectionMatches.count == 1 ? protectionMatches.first : nil
            let digest = Array(SHA256.hash(data: Data("CodexSwap gateway credential v1\n\(name)\n\(accountID)\n\(identity.userID ?? "")".utf8)))
            let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                 digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
            let shortID = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            let isUnauthorized = unauthorizedTokens[id] == credential.access_token
            return ParsedCredential(
                name: name,
                credential: credential,
                accountID: accountID,
                credentialOwnerID: credentialOwnerID,
                userID: identity.userID ?? "",
                email: identity.email ?? credential.email ?? "",
                planType: identity.planType ?? credential.plan_type,
                previousAccount: previousAccount,
                protectionAccount: protectionAccount,
                telemetryID: id,
                shortID: shortID,
                priority: max(0, credential.priority ?? 0),
                routingEnabled: credential.disabled != true,
                needsLogin: JWT.isStale(credential.access_token) || isUnauthorized,
                lastRefreshDate: Self.parseLastRefresh(credential.last_refresh)
            )
        }

        let sensitiveIDs = Set(
            parsed.flatMap { [$0.accountID, $0.credentialOwnerID] }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        struct DuplicateGroup {
            let key: WorkspaceDuplicateKey
            let members: [ParsedCredential]
            let legacyAlias: String?
            let canonicalName: String

            var leader: ParsedCredential { members[0] }
            var followers: ArraySlice<ParsedCredential> { members.dropFirst() }
        }

        let groupedByWorkspace = Dictionary(grouping: parsed, by: \.workspaceDuplicateKey)
        let groups: [DuplicateGroup] = groupedByWorkspace.map { key, rawMembers in
            let orderedMembers = rawMembers.sorted(by: Self.isPreferredDuplicate)
            let leader = orderedMembers[0]
            let legacyAlias = Self.preferredLegacyAlias(for: leader, sensitiveIDs: sensitiveIDs)
            let canonicalName = orderedMembers.map(\.name).min() ?? leader.name
            return DuplicateGroup(
                key: key,
                members: orderedMembers,
                legacyAlias: legacyAlias,
                canonicalName: canonicalName
            )
        }

        let legacyGroups = groups
            .filter { $0.legacyAlias != nil }
            .sorted { lhs, rhs in
                let lhsAlias = lhs.legacyAlias!.lowercased()
                let rhsAlias = rhs.legacyAlias!.lowercased()
                if lhsAlias != rhsAlias { return lhsAlias < rhsAlias }
                if lhs.key.accountID != rhs.key.accountID { return lhs.key.accountID < rhs.key.accountID }
                if lhs.key.credentialOwnerID != rhs.key.credentialOwnerID {
                    return lhs.key.credentialOwnerID < rhs.key.credentialOwnerID
                }
                return lhs.canonicalName < rhs.canonicalName
            }

        let nonLegacyGroups = groups
            .filter { $0.legacyAlias == nil }
            .sorted { lhs, rhs in
                if lhs.key.accountID != rhs.key.accountID { return lhs.key.accountID < rhs.key.accountID }
                if lhs.key.credentialOwnerID != rhs.key.credentialOwnerID {
                    return lhs.key.credentialOwnerID < rhs.key.credentialOwnerID
                }
                if lhs.key.identityKey != rhs.key.identityKey { return lhs.key.identityKey < rhs.key.identityKey }
                return lhs.canonicalName < rhs.canonicalName
            }

        let orderedForAliasing: [(item: ParsedCredential, legacyAlias: String?)] =
            legacyGroups.map { ($0.leader, $0.legacyAlias) }
            + nonLegacyGroups.map { ($0.leader, nil) }
            + legacyGroups.flatMap { group in group.followers.map { ($0, group.legacyAlias) } }
            + nonLegacyGroups.flatMap { group in group.followers.map { ($0, nil) } }

        var usedAliases = Set<String>()
        return orderedForAliasing.map { entryItem in
            let item = entryItem.item
            let baseAlias: String
            if let legacyAlias = entryItem.legacyAlias {
                baseAlias = legacyAlias
            } else if let emailAlias = Self.sanitizedEmailAlias(item.email, sensitiveIDs: sensitiveIDs) {
                baseAlias = emailAlias
            } else {
                baseAlias = "Gateway \(item.shortID)"
            }

            let alias = Self.assignUniqueAlias(
                baseAlias: baseAlias,
                planType: item.planType,
                shortID: item.shortID,
                sensitiveIDs: sensitiveIDs,
                usedAliases: &usedAliases
            )

            let usageLimitSettings = item.protectionAccount?.usageLimitSettings ?? .disabled
            let storedCapUsage = usageLimitSettings.enabled ? (item.protectionAccount?.usage ?? []) : []
            let gatewayUsage = windows[item.telemetryID] ?? []
            var account = Account(
                alias: alias,
                email: item.email,
                accountID: item.accountID,
                userID: item.userID,
                credentialAccountID: item.credentialOwnerID,
                planType: item.planType,
                accessToken: item.credential.access_token,
                needsLogin: item.needsLogin,
                usage: gatewayUsage,
                retainedCapUsage: Self.mergeRetainedCapWindows(
                    previous: capWindows[item.telemetryID] ?? storedCapUsage,
                    current: gatewayUsage
                ),
                routingEnabled: item.routingEnabled,
                archivedAt: item.protectionAccount?.archivedAt,
                telemetryID: item.telemetryID,
                usageLimitSettings: usageLimitSettings
            )
            account.priority = item.priority
            return Entry(name: item.name, account: account, storedCapUsage: storedCapUsage)
        }.sorted { lhs, rhs in
            if lhs.account.priority != rhs.account.priority {
                return lhs.account.priority > rhs.account.priority
            }
            let cmp = lhs.account.alias.localizedCaseInsensitiveCompare(rhs.account.alias)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.account.alias < rhs.account.alias
        }
    }

    private func readCurrentCredential(name: String, expectedID: UUID) -> DiskCredentialState? {
        guard isRosterAvailable else { return nil }
        guard let safeName = GatewayAccountManagement.safeCredentialName(name) else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let gatewayDirectory = open(dataDirectory.path, flags)
        guard gatewayDirectory >= 0 else { return nil }
        defer { close(gatewayDirectory) }
        let directory = openat(gatewayDirectory, "auth", flags)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var directoryInfo = stat()
        guard fstat(directory, &directoryInfo) == 0, directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o077 == 0,
              let credential = Self.readCredential(safeName, in: directory),
              credential.type.lowercased() == "codex",
              Self.safeHeaderValue(credential.access_token) else { return nil }
        let identity = JWT.identity(fromAccessToken: credential.access_token)
        let configuredAccountID = credential.account_id.flatMap { $0.isEmpty ? nil : $0 }
        let jwtAccountID = identity.accountID.flatMap { $0.isEmpty ? nil : $0 }
        guard let accountID = configuredAccountID ?? jwtAccountID,
              Self.safeHeaderValue(accountID) else { return nil }
        let credentialOwnerID = jwtAccountID ?? accountID
        guard Self.safeHeaderValue(credentialOwnerID) else { return nil }
        let digest = Array(SHA256.hash(data: Data("CodexSwap gateway credential v1\n\(safeName)\n\(accountID)\n\(identity.userID ?? "")".utf8)))
        let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                             digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
        guard id == expectedID else { return nil }
        return DiskCredentialState(
            name: safeName,
            telemetryID: id,
            accountID: accountID,
            credentialOwnerID: credentialOwnerID,
            userID: identity.userID ?? "",
            email: identity.email ?? credential.email ?? "",
            planType: identity.planType ?? credential.plan_type,
            accessToken: credential.access_token,
            priority: max(0, credential.priority ?? 0),
            routingEnabled: credential.disabled != true
        )
    }

    private func account(
        from state: DiskCredentialState,
        entry: Entry,
        windows: [UsageWindow],
        needsLogin: Bool
    ) -> Account {
        var account = Account(
            alias: entry.account.alias,
            email: state.email,
            accountID: state.accountID,
            userID: state.userID,
            credentialAccountID: state.credentialOwnerID,
            planType: state.planType,
            accessToken: state.accessToken,
            needsLogin: needsLogin,
            usage: windows,
            retainedCapUsage: Self.mergeRetainedCapWindows(
                previous: capWindows[state.telemetryID] ?? entry.storedCapUsage,
                current: windows
            ),
            routingEnabled: state.routingEnabled,
            archivedAt: entry.account.archivedAt,
            telemetryID: state.telemetryID,
            usageLimitSettings: entry.account.usageLimitSettings
        )
        account.priority = state.priority
        return account
    }

    private static func mergeRetainedCapWindows(
        previous: [UsageWindow],
        current: [UsageWindow],
        now: Date = Date()
    ) -> [UsageWindow] {
        let currentIdentities = Set(current.map(usageWindowIdentity))
        let retained = previous.filter { window in
            !currentIdentities.contains(usageWindowIdentity(window)) && (window.resetAt.map { $0 > now } ?? true)
        }
        return current + retained
    }

    private static func usageWindowIdentity(_ window: UsageWindow) -> String {
        if window.isFiveHourUsageWindow { return "5h" }
        if window.isWeeklyUsageWindow { return "weekly" }
        if window.windowSeconds > 0 { return "seconds:\(window.windowSeconds)" }
        let label = window.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "label:\(label)"
    }

    private static func isPreferredDuplicate(_ lhs: ParsedCredential, over rhs: ParsedCredential) -> Bool {
        if lhs.routingEnabled != rhs.routingEnabled { return lhs.routingEnabled }
        if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
        if lhs.needsLogin != rhs.needsLogin { return !lhs.needsLogin }
        if lhs.lastRefreshDate != rhs.lastRefreshDate { return lhs.lastRefreshDate > rhs.lastRefreshDate }
        return lhs.name < rhs.name
    }

    private static let forbiddenAliasKeywords = [
        "email", "token", "accountid", "account id", "account-id", "account_id",
        "creditid", "credit id", "credit-id", "credit_id", "authorization", "bearer",
    ]

    private static func looksLikeReference(_ normalizedValue: String) -> Bool {
        let parts = normalizedValue.split(separator: " ", omittingEmptySubsequences: true)
        return parts.count == 2 && parts[0] == "account" && Int(parts[1]) != nil
    }

    private static func matchesSensitiveID(_ normalizedValue: String, sensitiveIDs: Set<String>) -> Bool {
        guard !normalizedValue.isEmpty else { return false }
        for id in sensitiveIDs {
            if normalizedValue == id { return true }
            if normalizedValue.unicodeScalars.count >= 6 {
                if normalizedValue.contains(id) { return true }
                if id.hasPrefix(normalizedValue) { return true }
                let prefix8 = String(id.prefix(8))
                if prefix8.unicodeScalars.count >= 6 && normalizedValue.contains(prefix8) {
                    return true
                }
            }
        }
        return false
    }

    private static func isSafeAliasCandidate(_ value: String, sensitiveIDs: Set<String>) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(trimmed.unicodeScalars.count),
              trimmed.unicodeScalars.allSatisfy(Self.isSafeAliasScalar) else {
            return false
        }
        let normalized = trimmed.lowercased()
        guard !looksLikeReference(normalized),
              !forbiddenAliasKeywords.contains(where: { normalized.contains($0) }),
              !matchesSensitiveID(normalized, sensitiveIDs: sensitiveIDs) else {
            return false
        }
        return true
    }

    private static func preferredLegacyAlias(
        for item: ParsedCredential,
        sensitiveIDs: Set<String>
    ) -> String? {
        guard item.previousAccount?.isArchived == false,
              let legacy = item.previousAccount?.alias else {
            return nil
        }
        guard !legacy.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else { return nil }
        let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let capped = truncateScalars(trimmed, limit: 64)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeAliasCandidate(capped, sensitiveIDs: sensitiveIDs) else { return nil }
        return capped
    }

    private static func assignUniqueAlias(
        baseAlias: String,
        planType: String?,
        shortID: String,
        sensitiveIDs: Set<String>,
        usedAliases: inout Set<String>
    ) -> String {
        let plan = normalizedPlan(planType, sensitiveIDs: sensitiveIDs)
        var candidates: [String] = [baseAlias]
        if let plan {
            candidates.append(composedAlias(base: baseAlias, suffix: " - \(plan)"))
        }
        let shortSuffix = plan.map { " - \($0) - \(shortID.prefix(4))" } ?? " - \(shortID.prefix(4))"
        candidates.append(composedAlias(base: baseAlias, suffix: shortSuffix))
        candidates.append(composedAlias(base: baseAlias, suffix: " - \(shortID)"))
        let opaquePrefixes = ["Gateway \(shortID)", "Codex \(shortID)", "Profile \(shortID)"]
        candidates.append(contentsOf: opaquePrefixes)

        if let chosen = candidates.first(where: {
            isSafeAliasCandidate($0, sensitiveIDs: sensitiveIDs) && usedAliases.insert($0.lowercased()).inserted
        }) {
            return chosen
        }
        for prefix in opaquePrefixes where isSafeAliasCandidate(prefix, sensitiveIDs: sensitiveIDs) {
            let maxAttempts = usedAliases.count + 16
            for counter in 2...(maxAttempts + 1) {
                for suffix in [" - \(counter)", " \(counter)"] {
                    let numbered = composedAlias(base: prefix, suffix: suffix)
                    if isSafeAliasCandidate(numbered, sensitiveIDs: sensitiveIDs)
                        && usedAliases.insert(numbered.lowercased()).inserted {
                        return numbered
                    }
                }
            }
        }
        let baseFallback = "Gateway \(shortID)"
        if usedAliases.insert(baseFallback.lowercased()).inserted {
            return baseFallback
        }
        var counter = 2
        var fallback = composedAlias(base: baseFallback, suffix: " - \(counter)")
        while !usedAliases.insert(fallback.lowercased()).inserted {
            counter += 1
            fallback = composedAlias(base: baseFallback, suffix: " - \(counter)")
        }
        return fallback
    }

    private static func sanitizedEmailAlias(_ email: String, sensitiveIDs: Set<String>) -> String? {
        guard !email.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else { return nil }
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let atIndex = trimmed.firstIndex(of: "@") else { return nil }
        let domain = trimmed[trimmed.index(after: atIndex)...]
        guard !domain.isEmpty,
              !domain.contains("@"),
              !domain.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains) else {
            return nil
        }
        let localPart = trimmed[..<atIndex]
        let filteredScalars = localPart.unicodeScalars.filter(Self.isSafeAliasScalar)
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let truncated = truncateScalars(cleaned, limit: 64)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeAliasCandidate(truncated, sensitiveIDs: sensitiveIDs) else { return nil }
        return truncated
    }

    private static func normalizedPlan(_ planType: String?, sensitiveIDs: Set<String>) -> String? {
        guard let raw = planType else { return nil }
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.range(of: #"^[a-z0-9][a-z0-9 _-]{0,23}$"#, options: .regularExpression) != nil else {
            return nil
        }
        guard !forbiddenAliasKeywords.contains(where: { normalized.contains($0) }),
              !matchesSensitiveID(normalized, sensitiveIDs: sensitiveIDs) else {
            return nil
        }
        return normalized
    }

    private static func composedAlias(base: String, suffix: String) -> String {
        let maxBaseScalars = max(0, 64 - suffix.unicodeScalars.count)
        let truncatedBase = truncateScalars(base, limit: maxBaseScalars)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !truncatedBase.isEmpty else {
            return truncateScalars(suffix, limit: 64)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "\(truncatedBase)\(suffix)"
    }

    private static func truncateScalars(_ value: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard value.unicodeScalars.count > limit else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(limit)))
    }

    private static func isSafeAliasScalar(_ scalar: Unicode.Scalar) -> Bool {
        guard !CharacterSet.controlCharacters.contains(scalar),
              !CharacterSet.newlines.contains(scalar) else { return false }
        if CharacterSet.alphanumerics.contains(scalar) { return true }
        switch scalar.value {
        case 0x20, 0x2E, 0x5F, 0x2B, 0x2D: return true
        default: return false
        }
    }

    private static func parseLastRefresh(_ raw: String?) -> Date {
        guard let raw else { return .distantPast }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .distantPast }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: trimmed) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: trimmed) ?? .distantPast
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
