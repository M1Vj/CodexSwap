import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct StoreData: Codable {
    var schemaVersion: Int = 2
    var activeAlias: String?
    /// Persisted control-plane sticky selection.  The menu UI still treats the
    /// value as runtime state, but persisting it lets a separate agent CLI
    /// process hand the selection to the live app safely.
    var stickyAlias: String?
    /// True only when the sticky account was explicitly pinned after reaching a
    /// configured usage cap. It is coupled to `stickyAlias` and cleared with it.
    var stickyUsageLimitOverride: Bool
    var accounts: [Account] = []

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, activeAlias, stickyAlias, stickyUsageLimitOverride, accounts
    }

    init(
        schemaVersion: Int = 2,
        activeAlias: String? = nil,
        stickyAlias: String? = nil,
        stickyUsageLimitOverride: Bool = false,
        accounts: [Account] = []
    ) {
        self.schemaVersion = schemaVersion
        self.activeAlias = activeAlias
        self.stickyAlias = stickyAlias
        self.stickyUsageLimitOverride = stickyUsageLimitOverride
        self.accounts = accounts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A missing version identifies the original account store format.
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        activeAlias = try c.decodeIfPresent(String.self, forKey: .activeAlias)
        stickyAlias = try c.decodeIfPresent(String.self, forKey: .stickyAlias)
        stickyUsageLimitOverride = try c.decodeIfPresent(Bool.self, forKey: .stickyUsageLimitOverride) ?? false
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
    }
}

public struct AccountRemovalResult: Sendable, Equatable {
    public let removedAliases: [String]
    public let removedTelemetryIDs: [UUID]

    public init(removedAliases: [String] = [], removedTelemetryIDs: [UUID] = []) {
        self.removedAliases = removedAliases
        self.removedTelemetryIDs = removedTelemetryIDs
    }
}

enum AccountRemovalWriteResult: Sendable, Equatable {
    case removed(AccountRemovalResult)
    case accountNotFound
    case accountChanged
    case persistenceFailed
}

public struct RotationResult: Sendable {
    public let next: Account?
    public let rotated: Bool
}

/// Internal filesystem seam used by the atomic usage-limit transaction. The
/// production initializer supplies AccountStore's throwing atomic writer;
/// tests can inject a deterministic failure without changing file permissions
/// or touching a user-owned store.
typealias AccountStorePersistenceWriter = @Sendable (Data, URL) throws -> Void

private enum AccountStorePersistenceError: Error {
    case verificationFailed
}

/// Result of a usage-limit write that validates its confirmation requirement
/// against the latest persisted control-plane state while holding the store
/// lock. The CLI maps these cases to its stable, sanitized envelope.
public enum AccountUsageLimitWriteResult: Sendable {
    case updated(Account)
    case confirmationRequired(Account)
    case accountNotFound
    case persistenceFailed
}

enum ConditionalNeedsLoginResult: Sendable {
    case quarantined(next: Account?)
    case stale(current: Account?, next: Account?)
    case notFound
    case persistenceFailed
}

public actor AccountStore {
    private let url: URL
    nonisolated var credentialSupportDirectory: URL { url.deletingLastPathComponent() }
    private let clock: @Sendable () -> Date
    private let persistDelay: Duration
    private let persistenceWriter: AccountStorePersistenceWriter
    private var usageFlushTask: Task<Void, Never>?
    private var usageStatsDirty = false
    private let beforeReserveBestEligibleTouch: (@Sendable (String) async -> Void)?
    private let ambientNativeAccountProvider: @Sendable () -> Account?
    private var data: StoreData
    /// The last document this actor loaded or successfully persisted. A write
    /// can be based on an older in-memory snapshot when another process has
    /// updated the file, so persistence compares the current document with
    /// this baseline and applies only fields changed by this actor to the
    /// latest locked document.
    private var persistedData: StoreData
    private var persistedModificationDate: Date?
    public private(set) var strategy: RotationStrategy
    /// Aliases currently assessed as draining from other users' activity (smart switch).
    private var drainingAliases: Set<String> = []
    /// Runtime-only confirmation times for drain observations. These are never
    /// persisted and let restricted polls expire an unrefreshed observation
    /// without clearing aliases that were not assessed.
    private var drainingObservedAt: [String: Date] = [:]
    /// Explicit user-selected runtime hold. This is deliberately not persisted.
    private var stickyAliasRuntime: String?
    /// Coupled to the persisted sticky alias. A true value means the user
    /// explicitly pinned an account after it crossed its usage cap.
    private var stickyUsageLimitOverrideRuntime = false
    /// Runtime latch for the account Smart Switch identified as actively draining.
    private var drainingHoldAlias: String?
    /// Cooling accounts that already rejected a Luna probe, keyed by retry time.
    private var lunaRejectedUntil: [String: Date] = [:]
    /// Reference-counted routing leases held by in-flight proxy or Task Board
    /// work. A lease defers automatic archival without changing the persisted
    /// pause timestamp; overlapping attempts on one alias remain protected
    /// until the final attempt releases its lease.
    private var routingLeases: [String: Int] = [:]
    /// Reservations made by atomic selection and waiting to be consumed by the
    /// corresponding attempt. These stay in-memory and are reference-counted.
    private var routingReservations: [String: Int] = [:]
    private static let historyCap = 64
    private static let currentSchemaVersion = 2
    public static let automaticArchiveDelay: TimeInterval = 604_800

    public init(
        url: URL = AppPaths.storeFile(),
        strategy: RotationStrategy = .priority,
        persistDelay: Duration = .seconds(3),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            url: url,
            strategy: strategy,
            clock: clock,
            persistDelay: persistDelay,
            persistenceWriter: { raw, target in
                try Self.persistUnlockedThrowing(raw, to: target)
            },
            ambientNativeAccountProvider: { AccountImporter.currentCodexAccount() }
        )
    }

    /// Internal interleaving seam used by reservation race tests. Production
    /// construction leaves the hook unset through the public initializer.
    init(
        url: URL = AppPaths.storeFile(),
        strategy: RotationStrategy = .priority,
        clock: @escaping @Sendable () -> Date = { Date() },
        beforeReserveBestEligibleTouch: @escaping @Sendable (String) async -> Void
    ) {
        self.init(
            url: url,
            strategy: strategy,
            clock: clock,
            persistenceWriter: { raw, target in
                try Self.persistUnlockedThrowing(raw, to: target)
            },
            beforeReserveBestEligibleTouch: beforeReserveBestEligibleTouch,
            ambientNativeAccountProvider: { AccountImporter.currentCodexAccount() }
        )
    }

    init(
        url: URL = AppPaths.storeFile(),
        strategy: RotationStrategy = .priority,
        clock: @escaping @Sendable () -> Date = { Date() },
        ambientNativeAccountProvider: @escaping @Sendable () -> Account?
    ) {
        self.init(
            url: url,
            strategy: strategy,
            clock: clock,
            persistenceWriter: { raw, target in
                try Self.persistUnlockedThrowing(raw, to: target)
            },
            ambientNativeAccountProvider: ambientNativeAccountProvider
        )
    }

    /// Internal initializer reserved for deterministic persistence-failure
    /// tests. Production callers use the public initializer above.
    init(
        url: URL = AppPaths.storeFile(),
        strategy: RotationStrategy = .priority,
        clock: @escaping @Sendable () -> Date = { Date() },
        persistDelay: Duration = .seconds(3),
        persistenceWriter: @escaping AccountStorePersistenceWriter,
        beforeReserveBestEligibleTouch: (@Sendable (String) async -> Void)? = nil,
        ambientNativeAccountProvider: @escaping @Sendable () -> Account? = { AccountImporter.currentCodexAccount() }
    ) {
        self.url = url
        self.clock = clock
        self.persistDelay = persistDelay
        self.persistenceWriter = persistenceWriter
        self.beforeReserveBestEligibleTouch = beforeReserveBestEligibleTouch
        self.ambientNativeAccountProvider = ambientNativeAccountProvider
        self.strategy = strategy
        var loaded = AccountStore.loadFrom(url) ?? StoreData()
        let migrationDate = clock()
        var needsMigration = loaded.schemaVersion < Self.currentSchemaVersion
        if loaded.stickyAlias == nil, loaded.stickyUsageLimitOverride {
            // Older builds could persist the override bit after removing its
            // alias. Repair the coupled control-plane fields on reload.
            loaded.stickyUsageLimitOverride = false
            needsMigration = true
        }
        loaded.accounts = loaded.accounts.map { account in
            var normalized = account
            normalized.priority = max(0, account.priority)
            if normalized.telemetryID == Account.missingTelemetryID {
                normalized.telemetryID = UUID()
                needsMigration = true
            }
            if normalized.routingPausedAt == nil,
               normalized.archivedAt == nil,
               !normalized.routingEnabled {
                // Legacy paused accounts receive a deterministic grace period;
                // usage timestamps must never be used to backdate this value.
                normalized.routingPausedAt = migrationDate
                needsMigration = true
            }
            return normalized
        }
        if Self.migrateLegacyStandaloneSources(
            in: &loaded.accounts,
            supportDirectory: url.deletingLastPathComponent(),
            now: migrationDate
        ) {
            needsMigration = true
        }
        if let activeAlias = loaded.activeAlias,
           !loaded.accounts.contains(where: { $0.alias == activeAlias && !$0.isArchived }) {
            // The active alias is part of the active-roster invariant. Clear stale
            // references left by a previous archive/removal instead of allowing a
            // historical record back into routing state.
            loaded.activeAlias = nil
            needsMigration = true
        }
        if loaded.schemaVersion < Self.currentSchemaVersion {
            loaded.schemaVersion = Self.currentSchemaVersion
            needsMigration = true
        }
        if !Self.hasDenseActiveRanks(loaded) {
            // Only repair legacy or malformed rank sets. A valid dense ranking is
            // user-owned state and must survive every process restart unchanged.
            Self.renumberRanks(&loaded)
            needsMigration = true
        }
        self.data = loaded
        self.persistedData = loaded
        self.persistedModificationDate = Self.modificationDate(for: url)
        self.stickyAliasRuntime = loaded.stickyAlias
        self.stickyUsageLimitOverrideRuntime = loaded.stickyUsageLimitOverride && loaded.stickyAlias != nil
        if needsMigration { Self.persist(loaded, to: url) }
    }

    public func setStrategy(_ s: RotationStrategy) {
        refreshExternalStateIfNeeded()
        strategy = s
    }

    /// Picks up account/routing/sticky changes made by another CodexSwap
    /// process (notably the agent CLI) without disturbing in-memory leases.
    /// AccountStore remains the sole writer; this is a read-side handoff.
    private func refreshExternalStateIfNeeded() {
        let currentDate = Self.modificationDate(for: url)
        guard currentDate != persistedModificationDate,
              var loaded = Self.loadFrom(url) else { return }
        let needsStickyOverrideRepair = loaded.stickyAlias == nil && loaded.stickyUsageLimitOverride
        if needsStickyOverrideRepair {
            loaded.stickyUsageLimitOverride = false
        }
        adoptPersistedState(loaded, modificationDate: currentDate)
        if needsStickyOverrideRepair {
            persist(repairingStickyUsageLimitOverride: true)
            stickyAliasRuntime = data.stickyAlias
            stickyUsageLimitOverrideRuntime = data.stickyUsageLimitOverride && data.stickyAlias != nil
        }
    }

    private static func modificationDate(for url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    // MARK: - Persistence

    private static func loadFrom(_ url: URL) -> StoreData? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.codex.decode(StoreData.self, from: raw)
    }

    private func persist(
        preservingRanking: Bool = true,
        preservingActiveAlias: Bool = true,
        preservingStickyAlias: Bool = true,
        clearingActiveAliases: Set<String> = [],
        repairingStickyUsageLimitOverride: Bool = false
    ) {
        let encoder = JSONEncoder.codex
        _ = Self.withStoreLock(url) {
            let latest = Self.loadFrom(url)
            var snapshot = Self.mergePersistedChanges(
                local: data,
                baseline: persistedData,
                latest: latest,
                preservingRanking: preservingRanking,
                preservingActiveAlias: preservingActiveAlias,
                preservingStickyAlias: preservingStickyAlias,
                clearingActiveAliases: clearingActiveAliases,
                supportDirectory: url.deletingLastPathComponent(),
                now: clock()
            )
            if repairingStickyUsageLimitOverride, snapshot.stickyAlias == nil {
                snapshot.stickyUsageLimitOverride = false
            }
            guard let raw = try? encoder.encode(snapshot) else {
                Self.recordPersistenceFailure()
                return
            }
            // JSON's ISO-8601 encoding intentionally drops sub-second Date
            // precision. Keep only the merge baseline in the same canonical
            // form as the bytes on disk; the actor's public in-memory snapshot
            // must retain exact dates returned by its mutation APIs.
            let committed = (try? JSONDecoder.codex.decode(StoreData.self, from: raw)) ?? snapshot
            do {
                try persistenceWriter(raw, url)
            } catch {
                DiagnosticsLog.shared.record(component: .storage, operation: .persistence, outcome: .failed, level: .error, code: .io)
                guard (try? Data(contentsOf: url)) == raw else { return }
            }
            data = snapshot
            persistedData = committed
            persistedModificationDate = Self.modificationDate(for: url)
            usageStatsDirty = false
            usageFlushTask?.cancel()
            usageFlushTask = nil
        }
    }

    private static func persist(_ data: StoreData, to url: URL) {
        let encoder = JSONEncoder.codex
        guard let raw = try? encoder.encode(data) else {
            recordPersistenceFailure()
            return
        }
        persist(raw, to: url)
    }

    private static func persist(_ raw: Data, to url: URL) {
        _ = withStoreLock(url) {
            persistUnlocked(raw, to: url)
        }
    }

    /// Serializes every account-store writer across the app and headless helper
    /// processes. The lock file is a stable 0600 sentinel; the descriptor owns
    /// the lock lifetime so a crashed process cannot strand it.
    @discardableResult
    private static func withStoreLock(_ url: URL, _ body: () -> Void) -> Bool {
        let fileManager = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            recordPersistenceFailure()
            return false
        }
        let lockURL = dir.appendingPathComponent("." + url.lastPathComponent + ".lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, mode_t(0o600))
        guard descriptor >= 0 else {
            recordPersistenceFailure()
            return false
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            recordPersistenceFailure()
            return false
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockURL.path)
        body()
        return true
    }

    private static func recordPersistenceFailure() {
        DiagnosticsLog.shared.record(
            component: .accounts,
            operation: .persistence,
            outcome: .failed,
            level: .error,
            code: .io
        )
    }

    private static func persistUnlocked(_ raw: Data, to url: URL) {
        do {
            try persistUnlockedThrowing(raw, to: url)
        } catch {
            DiagnosticsLog.shared.record(component: .storage, operation: .persistence, outcome: .failed, level: .error, code: .io)
        }
    }

    /// Performs the same-directory temporary-file write and atomic replacement
    /// while preserving errors for callers that need to report a failed
    /// transaction. The legacy non-throwing path above intentionally retains
    /// its historical best-effort behavior.
    private static func persistUnlockedThrowing(_ raw: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(
            "." + url.lastPathComponent + ".tmp-" + UUID().uuidString
        )
        do {
            try raw.write(to: tmp, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: url)
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    private func persistAtomically(_ raw: Data) throws {
        var saved = false
        defer {
            if !saved {
                DiagnosticsLog.shared.record(component: .accounts, operation: .persistence, outcome: .failed, level: .error, code: .io)
            }
        }
        try persistenceWriter(raw, url)
        guard let persisted = try? Data(contentsOf: url), persisted == raw else {
            throw AccountStorePersistenceError.verificationFailed
        }
        saved = true
    }

    /// Merges a stale actor's changed fields onto the newest document while the
    /// caller holds the store lock. The old implementation started from the
    /// actor's whole `data` value and preserved only a few special fields,
    /// allowing stale token/usage writes to roll back newer routing state. This
    /// merge treats the actor's last loaded document as a three-way baseline:
    /// unchanged local fields come from `latest`, while changed local fields
    /// carry the actor's explicit mutation forward.
    private static func mergePersistedChanges(
        local: StoreData,
        baseline: StoreData,
        latest: StoreData?,
        preservingRanking: Bool,
        preservingActiveAlias: Bool,
        preservingStickyAlias: Bool,
        clearingActiveAliases: Set<String>,
        supportDirectory: URL,
        now: Date
    ) -> StoreData {
        guard let latest else { return local }
        var merged = latest

        if !preservingActiveAlias {
            merged.activeAlias = mergeValue(
                local.activeAlias,
                baseline: baseline.activeAlias,
                latest: latest.activeAlias
            )
        }
        if !clearingActiveAliases.isEmpty {
            merged.activeAlias = Self.activeAliasAfterClearing(
                latest: latest,
                baseline: baseline,
                clearing: clearingActiveAliases
            )
        }

        if !preservingStickyAlias {
            merged.stickyAlias = mergeValue(
                local.stickyAlias,
                baseline: baseline.stickyAlias,
                latest: latest.stickyAlias
            )
            merged.stickyUsageLimitOverride = mergeValue(
                local.stickyUsageLimitOverride,
                baseline: baseline.stickyUsageLimitOverride,
                latest: latest.stickyUsageLimitOverride
            )
        }
        if merged.stickyAlias == nil {
            // The override bit is coupled to its alias. Preserve this invariant
            // even when a stale writer clears only one side of the pair.
            merged.stickyUsageLimitOverride = false
        }

        merged.accounts = mergePersistedAccounts(
            local: local.accounts,
            baseline: baseline.accounts,
            latest: latest.accounts,
            preservingRanking: preservingRanking,
            supportDirectory: supportDirectory,
            now: now
        )
        return merged
    }

    /// A three-way field merge. A field changed by only one writer carries
    /// forward; when both writers changed it, the document read under the
    /// lock is newer and wins the conflict.
    private static func mergeValue<Value: Equatable>(
        _ local: Value,
        baseline: Value,
        latest: Value
    ) -> Value {
        if local == baseline { return latest }
        if latest == baseline { return local }
        return latest
    }

    private static func mergePersistedAccounts(
        local: [Account],
        baseline: [Account],
        latest: [Account],
        preservingRanking: Bool,
        supportDirectory: URL,
        now: Date
    ) -> [Account] {
        let localBaseline = pairAccounts(baseline, with: local)
        let latestBaseline = pairAccounts(baseline, with: latest)
        var consumedLocal = Set<Int>()
        var result: [Account] = []

        for latestIndex in latest.indices {
            let latestAccount = latest[latestIndex]
            if let baselineIndex = latestBaseline.firstIndex(of: latestIndex) {
                // The local writer removed a baseline row. Keep that removal;
                // never reintroduce an account another writer intentionally
                // deleted from its own snapshot. If the latest writer changed
                // the row instead of deleting it, its newer row wins over the
                // stale removal.
                guard let localIndex = localBaseline[baselineIndex] else {
                    if latestAccount != baseline[baselineIndex] {
                        result.append(latestAccount)
                    }
                    continue
                }
                consumedLocal.insert(localIndex)
                result.append(
                    mergePersistedAccount(
                        local: local[localIndex],
                        baseline: baseline[baselineIndex],
                        latest: latestAccount,
                        preservingRanking: preservingRanking,
                        supportDirectory: supportDirectory,
                        now: now
                    )
                )
                continue
            }

            // This row was added after the baseline. If both writers added the
            // same stable account, keep the locked document as the winner;
            // otherwise retain the latest writer's new row unchanged.
            if let localIndex = local.indices.first(where: {
                !consumedLocal.contains($0)
                    && !localBaseline.contains($0)
                    && accountsMatch(local[$0], latestAccount)
            }) {
                consumedLocal.insert(localIndex)
            }
            result.append(latestAccount)
        }

        // Append accounts added only by this actor. Rows that were in the
        // baseline but disappeared from `latest` are deliberately omitted.
        for localIndex in local.indices where !localBaseline.contains(localIndex)
                                           && !consumedLocal.contains(localIndex) {
            let localAccount = local[localIndex]
            // Aliases are user-facing keys and must remain unique even when an
            // external writer replaced an account with a new stable identity.
            guard !latest.contains(where: {
                accountsMatch($0, localAccount) || $0.alias == localAccount.alias
            }) else { continue }
            result.append(localAccount)
        }
        return normalizeMergedActiveRanks(result, latest: latest, preservingRanking: preservingRanking)
    }

    /// Keeps latest explicit order when a stale writer adds an account and leaves
    /// gaps or duplicate values in the visible priorities. When the writer owns
    /// ranking, sort the merged priorities first so its explicit reorder remains
    /// intact.
    private static func normalizeMergedActiveRanks(
        _ accounts: [Account],
        latest: [Account],
        preservingRanking: Bool
    ) -> [Account] {
        guard accounts.contains(where: { !$0.isArchived }) else { return accounts }
        guard !hasDenseActiveRanks(StoreData(accounts: accounts)) else { return accounts }

        let orderedIndices: [Int]
        if preservingRanking {
            let latestOrder = latest.indices
                .filter { !latest[$0].isArchived }
                .sorted {
                    if latest[$0].priority != latest[$1].priority {
                        return latest[$0].priority > latest[$1].priority
                    }
                    return $0 < $1
                }
            var consumed = Set<Int>()
            var order: [Int] = []
            for latestIndex in latestOrder {
                guard let resultIndex = accounts.indices.first(where: {
                    !consumed.contains($0)
                        && !accounts[$0].isArchived
                        && (accountsMatch(accounts[$0], latest[latestIndex])
                            || accounts[$0].alias == latest[latestIndex].alias)
                }) else { continue }
                consumed.insert(resultIndex)
                order.append(resultIndex)
            }
            order.append(contentsOf: accounts.indices.filter {
                !accounts[$0].isArchived && !consumed.contains($0)
            })
            orderedIndices = order
        } else {
            orderedIndices = accounts.indices
                .filter { !accounts[$0].isArchived }
                .sorted {
                    if accounts[$0].priority != accounts[$1].priority {
                        return accounts[$0].priority > accounts[$1].priority
                    }
                    return $0 < $1
                }
        }

        var normalized = accounts
        for (position, index) in orderedIndices.enumerated() {
            normalized[index].priority = orderedIndices.count - position
        }
        return normalized
    }

    /// Applies an explicit active-alias clear without clearing a newer account
    /// that reused the same user-facing alias after the stale writer's snapshot.
    private static func activeAliasAfterClearing(
        latest: StoreData,
        baseline: StoreData,
        clearing aliases: Set<String>
    ) -> String? {
        guard let activeAlias = latest.activeAlias,
              aliases.contains(activeAlias) else {
            return latest.activeAlias
        }
        guard let baselineAccount = baseline.accounts.first(where: { $0.alias == activeAlias }) else {
            return nil
        }
        guard let latestAccount = latest.accounts.first(where: { $0.alias == activeAlias }) else {
            return nil
        }
        // A stale removal/archive may clear an active alias only when the
        // latest row is still exactly the baseline row. If the newer writer
        // changed or replaced that row, its active selection is newer state
        // and must win the conflict.
        return latestAccount == baselineAccount ? nil : activeAlias
    }

    /// Returns, for each reference row, the unique candidate index that
    /// represents it, or nil when that writer removed the row.
    private static func pairAccounts(_ reference: [Account], with candidates: [Account]) -> [Int?] {
        var consumed = Set<Int>()
        return reference.map { account in
            guard let index = candidates.indices
                .filter({ !consumed.contains($0) && accountsMatch(account, candidates[$0]) })
                .sorted(by: { accountMatchStrength(account, candidates[$0]) > accountMatchStrength(account, candidates[$1]) })
                .first else {
                return nil
            }
            consumed.insert(index)
            return index
        }
    }

    private static func accountsConflict(_ lhs: Account, _ rhs: Account) -> Bool {
        if !lhs.userID.isEmpty && !rhs.userID.isEmpty && lhs.userID != rhs.userID {
            return true
        }
        if !lhs.email.isEmpty && !rhs.email.isEmpty
            && lhs.email.caseInsensitiveCompare(rhs.email) != .orderedSame {
            return true
        }
        return false
    }

    private static func accountMatchStrength(_ lhs: Account, _ rhs: Account) -> Int {
        if !lhs.accountID.isEmpty && !rhs.accountID.isEmpty && lhs.accountID == rhs.accountID {
            if accountsConflict(lhs, rhs) { return 0 }
            if !lhs.userID.isEmpty && !rhs.userID.isEmpty && lhs.userID == rhs.userID { return 6 }
            if !lhs.email.isEmpty && !rhs.email.isEmpty
                && lhs.email.caseInsensitiveCompare(rhs.email) == .orderedSame { return 5 }
            if lhs.alias == rhs.alias { return 4 }
            return 3
        }
        if lhs.telemetryID != Account.missingTelemetryID,
           rhs.telemetryID != Account.missingTelemetryID,
           lhs.telemetryID == rhs.telemetryID {
            if accountsConflict(lhs, rhs) { return 0 }
            return 2
        }
        if lhs.accountID.isEmpty || rhs.accountID.isEmpty { return lhs.alias == rhs.alias ? 1 : 0 }
        return 0
    }

    private static func mergePersistedAccount(
        local: Account,
        baseline: Account,
        latest: Account,
        preservingRanking: Bool,
        supportDirectory: URL,
        now: Date
    ) -> Account {
        var merged = latest
        merged.alias = mergeValue(local.alias, baseline: baseline.alias, latest: latest.alias)
        merged.email = mergeValue(local.email, baseline: baseline.email, latest: latest.email)
        merged.accountID = mergeValue(local.accountID, baseline: baseline.accountID, latest: latest.accountID)
        merged.userID = mergeValue(local.userID, baseline: baseline.userID, latest: latest.userID)
        merged.credentialAccountID = mergeValue(
            local.credentialAccountID,
            baseline: baseline.credentialAccountID,
            latest: latest.credentialAccountID
        )
        merged.planType = mergeValue(local.planType, baseline: baseline.planType, latest: latest.planType)
        let credentialsChanged = local.accessToken != baseline.accessToken
            || local.refreshToken != baseline.refreshToken || local.idToken != baseline.idToken
            || local.credentialAccountID != baseline.credentialAccountID
            || local.managedHomePath != baseline.managedHomePath || local.credentialSource != baseline.credentialSource
        let latestCredentialsChanged = latest.accessToken != baseline.accessToken
            || latest.refreshToken != baseline.refreshToken || latest.idToken != baseline.idToken
            || latest.credentialAccountID != baseline.credentialAccountID
            || latest.managedHomePath != baseline.managedHomePath || latest.credentialSource != baseline.credentialSource
        let localPriority = credentialSourcePriority(local, supportDirectory: supportDirectory, now: now)
        let latestPriority = credentialSourcePriority(latest, supportDirectory: supportDirectory, now: now)
        let credentials: Account
        if localPriority > latestPriority {
            credentials = local
        } else if latestPriority > localPriority {
            credentials = latest
        } else {
            credentials = credentialsChanged && !latestCredentialsChanged ? local : latest
        }
        merged.accessToken = credentials.accessToken
        merged.refreshToken = credentials.refreshToken
        merged.idToken = credentials.idToken
        merged.credentialAccountID = credentials.credentialAccountID
        if !preservingRanking {
            merged.priority = mergeValue(local.priority, baseline: baseline.priority, latest: latest.priority)
        }
        merged.disabledUntil = mergeCooldowns(
            local: local.disabledUntil,
            baseline: baseline.disabledUntil,
            latest: latest.disabledUntil
        )
        merged.needsLogin = mergeValue(local.needsLogin, baseline: baseline.needsLogin, latest: latest.needsLogin)
        merged.lastUsedAt = mergeValue(local.lastUsedAt, baseline: baseline.lastUsedAt, latest: latest.lastUsedAt)
        merged.usage = mergeUsageWindows(local: local.usage, baseline: baseline.usage, latest: latest.usage)
        merged.managedHomePath = credentials.managedHomePath
        merged.credentialSource = credentials.credentialSource
        if let managedHomePath = merged.managedHomePath {
            merged.credentialSource = AccountCredentialSource(kind: .managedHome, path: managedHomePath)
        }
        merged.routingEnabled = mergeValue(local.routingEnabled, baseline: baseline.routingEnabled, latest: latest.routingEnabled)
        merged.usageStats = mergeUsageStats(
            local: local.usageStats,
            baseline: baseline.usageStats,
            latest: latest.usageStats
        )
        merged.usageHistory = mergeUsageHistory(
            local: local.usageHistory,
            baseline: baseline.usageHistory,
            latest: latest.usageHistory
        )
        merged.lastServedByUs = mergeValue(local.lastServedByUs, baseline: baseline.lastServedByUs, latest: latest.lastServedByUs)
        merged.archivedAt = mergeValue(local.archivedAt, baseline: baseline.archivedAt, latest: latest.archivedAt)
        merged.routingPausedAt = mergeValue(local.routingPausedAt, baseline: baseline.routingPausedAt, latest: latest.routingPausedAt)
        merged.telemetryID = mergeValue(local.telemetryID, baseline: baseline.telemetryID, latest: latest.telemetryID)
        merged.usageLimitSettings = mergeValue(
            local.usageLimitSettings,
            baseline: baseline.usageLimitSettings,
            latest: latest.usageLimitSettings
        )
        merged.authGeneration = mergeValue(
            local.authGeneration,
            baseline: baseline.authGeneration,
            latest: latest.authGeneration
        )
        if local.authGeneration != baseline.authGeneration, local.needsLogin {
            merged.needsLogin = true
        }
        if localPriority < latestPriority, credentialsChanged {
            merged.accountID = latest.accountID
        }
        return merged
    }

    private static func mergeCooldowns(
        local: [String: Date],
        baseline: [String: Date],
        latest: [String: Date]
    ) -> [String: Date] {
        let keys = Set(local.keys).union(baseline.keys).union(latest.keys)
        var merged: [String: Date] = [:]
        for key in keys {
            let value = mergeValue(local[key], baseline: baseline[key], latest: latest[key])
            if let value { merged[key] = value }
        }
        return merged
    }

    /// Folds cumulative telemetry from concurrent writers. Each counter is
    /// merged as a baseline-relative delta so independent model updates survive
    /// without replacing the newest account-control fields.
    private static func mergeUsageStats(
        local: UsageStats?,
        baseline: UsageStats?,
        latest: UsageStats?
    ) -> UsageStats? {
        if local == baseline { return latest }
        if latest == baseline { return local }
        guard let local, let latest else { return latest }
        let baseline = baseline ?? UsageStats()
        var merged = latest
        merged.totalRequests = mergeUsageCounter(local.totalRequests, baseline: baseline.totalRequests, latest: latest.totalRequests)
        merged.inputTokens = mergeUsageCounter(local.inputTokens, baseline: baseline.inputTokens, latest: latest.inputTokens)
        merged.cachedInputTokens = mergeUsageCounter(local.cachedInputTokens, baseline: baseline.cachedInputTokens, latest: latest.cachedInputTokens)
        merged.cacheWriteInputTokens = mergeUsageCounter(local.cacheWriteInputTokens, baseline: baseline.cacheWriteInputTokens, latest: latest.cacheWriteInputTokens)
        merged.outputTokens = mergeUsageCounter(local.outputTokens, baseline: baseline.outputTokens, latest: latest.outputTokens)
        merged.cachedInputCompleteness = mergeUsageCompleteness(
            local.cachedInputCompleteness,
            baseline: baseline.cachedInputCompleteness,
            latest: latest.cachedInputCompleteness
        )
        merged.cacheWriteInputCompleteness = mergeUsageCompleteness(
            local.cacheWriteInputCompleteness,
            baseline: baseline.cacheWriteInputCompleteness,
            latest: latest.cacheWriteInputCompleteness
        )
        merged.models = mergeModelUsages(local: local.models, baseline: baseline.models, latest: latest.models)
        merged.updatedAt = [local.updatedAt, latest.updatedAt].compactMap { $0 }.max()
        return merged
    }

    private func preservingPendingUsage(in latest: StoreData) -> StoreData {
        guard usageStatsDirty else { return latest }
        let localMatches = Self.pairAccounts(persistedData.accounts, with: data.accounts)
        let latestMatches = Self.pairAccounts(persistedData.accounts, with: latest.accounts)
        var merged = latest
        for (baselineIndex, baseline) in persistedData.accounts.enumerated() {
            guard let localIndex = localMatches[baselineIndex],
                  let latestIndex = latestMatches[baselineIndex] else { continue }
            merged.accounts[latestIndex].usageStats = Self.mergeUsageStats(
                local: data.accounts[localIndex].usageStats,
                baseline: baseline.usageStats,
                latest: latest.accounts[latestIndex].usageStats
            )
        }
        return merged
    }

    private static func mergeUsageCounter(_ local: Int, baseline: Int, latest: Int) -> Int {
        guard local >= baseline, latest >= baseline else { return latest }
        return UsageSafety.saturatingAdd(latest, local - baseline)
    }

    private static func mergeUsageCompleteness(
        _ local: TokenFieldCompleteness,
        baseline: TokenFieldCompleteness,
        latest: TokenFieldCompleteness
    ) -> TokenFieldCompleteness {
        if local == baseline { return latest }
        if latest == baseline { return local }
        return UsageAnalytics.combineCompleteness(latest, local, hasExistingContributor: true)
    }

    private static func mergeModelUsages(
        local: [ModelUsage],
        baseline: [ModelUsage],
        latest: [ModelUsage]
    ) -> [ModelUsage] {
        let localByName = modelUsagesByName(local)
        let baselineByName = modelUsagesByName(baseline)
        let latestByName = modelUsagesByName(latest)
        var names: [String] = []
        for row in latest + local + baseline where !names.contains(row.model) {
            names.append(row.model)
        }
        var merged: [ModelUsage] = []
        for name in names {
            guard let value = mergeModelUsage(
                localByName[name],
                baseline: baselineByName[name],
                latest: latestByName[name]
            ) else { continue }
            merged.append(value)
        }
        return merged.sorted {
            if $0.outputTokens != $1.outputTokens { return $0.outputTokens > $1.outputTokens }
            return $0.model < $1.model
        }
    }

    private static func modelUsagesByName(_ rows: [ModelUsage]) -> [String: ModelUsage] {
        var grouped: [String: ModelUsage] = [:]
        for row in rows { grouped[row.model] = row }
        return grouped
    }

    private static func mergeModelUsage(
        _ local: ModelUsage?,
        baseline: ModelUsage?,
        latest: ModelUsage?
    ) -> ModelUsage? {
        if local == baseline { return latest }
        if latest == baseline { return local }
        guard let local, let latest else { return latest }
        let baseline = baseline ?? ModelUsage(model: latest.model)
        var merged = latest
        merged.requests = mergeUsageCounter(local.requests, baseline: baseline.requests, latest: latest.requests)
        merged.inputTokens = mergeUsageCounter(local.inputTokens, baseline: baseline.inputTokens, latest: latest.inputTokens)
        merged.cachedInputTokens = mergeUsageCounter(local.cachedInputTokens, baseline: baseline.cachedInputTokens, latest: latest.cachedInputTokens)
        merged.cacheWriteInputTokens = mergeUsageCounter(local.cacheWriteInputTokens, baseline: baseline.cacheWriteInputTokens, latest: latest.cacheWriteInputTokens)
        merged.outputTokens = mergeUsageCounter(local.outputTokens, baseline: baseline.outputTokens, latest: latest.outputTokens)
        merged.cachedInputCompleteness = mergeUsageCompleteness(
            local.cachedInputCompleteness,
            baseline: baseline.cachedInputCompleteness,
            latest: latest.cachedInputCompleteness
        )
        merged.cacheWriteInputCompleteness = mergeUsageCompleteness(
            local.cacheWriteInputCompleteness,
            baseline: baseline.cacheWriteInputCompleteness,
            latest: latest.cacheWriteInputCompleteness
        )
        return merged
    }

    /// Merges history samples by event identity. Different writers' samples
    /// are retained, while duplicate observations at one timestamp use the
    /// same deterministic last-observation rule as usage windows.
    private static func mergeUsageHistory(
        local: [WindowSample]?,
        baseline: [WindowSample]?,
        latest: [WindowSample]?
    ) -> [WindowSample]? {
        if local == baseline { return latest }
        if latest == baseline { return local }
        guard let local, let latest else { return latest }
        let baseline = baseline ?? []
        let localByKey = windowSamplesByIdentity(local)
        let baselineByKey = windowSamplesByIdentity(baseline)
        let latestByKey = windowSamplesByIdentity(latest)
        var keys: [String] = []
        for sample in latest + local + baseline {
            let key = usageHistoryIdentity(sample)
            if !keys.contains(key) { keys.append(key) }
        }
        var merged: [WindowSample] = []
        for key in keys {
            guard let value = mergeValue(
                localByKey[key],
                baseline: baselineByKey[key],
                latest: latestByKey[key]
            ) else { continue }
            merged.append(value)
        }
        merged.sort {
            if $0.capturedAt != $1.capturedAt { return $0.capturedAt < $1.capturedAt }
            if normalizedUsageLabel($0.label) != normalizedUsageLabel($1.label) {
                return normalizedUsageLabel($0.label) < normalizedUsageLabel($1.label)
            }
            return $0.usedPercent < $1.usedPercent
        }
        if merged.count > historyCap { merged = Array(merged.suffix(historyCap)) }
        return merged
    }

    private static func windowSamplesByIdentity(_ samples: [WindowSample]) -> [String: WindowSample] {
        var grouped: [String: WindowSample] = [:]
        for sample in samples { grouped[usageHistoryIdentity(sample)] = sample }
        return grouped
    }

    private static func mergeUsageWindows(
        local: [UsageWindow],
        baseline: [UsageWindow],
        latest: [UsageWindow]
    ) -> [UsageWindow] {
        let localByKey = usageWindowsByIdentity(local)
        let baselineByKey = usageWindowsByIdentity(baseline)
        let latestByKey = usageWindowsByIdentity(latest)
        let keys = Set(localByKey.keys).union(baselineByKey.keys).union(latestByKey.keys)
        var selected: [String: UsageWindow] = [:]
        for key in keys {
            guard let value = mergeValue(localByKey[key], baseline: baselineByKey[key], latest: latestByKey[key]) else {
                continue
            }
            selected[key] = value
        }
        var merged = latest.compactMap { selected.removeValue(forKey: usageWindowIdentity($0)) }
        merged.append(contentsOf: local.compactMap { selected.removeValue(forKey: usageWindowIdentity($0)) })
        return merged
    }

    /// Groups usage windows by their normalized identity without trapping on
    /// duplicate provider/legacy rows. Iterating in source order makes the
    /// final duplicate deterministic: the last observation wins.
    private static func usageWindowsByIdentity(_ windows: [UsageWindow]) -> [String: UsageWindow] {
        var grouped: [String: UsageWindow] = [:]
        for window in windows {
            grouped[usageWindowIdentity(window)] = window
        }
        return grouped
    }

    private static func stableUsageWindows(_ windows: [UsageWindow]) -> [UsageWindow] {
        var grouped: [String: UsageWindow] = [:]
        var order: [String] = []
        for window in windows {
            let key = usageWindowIdentity(window)
            if grouped[key] == nil { order.append(key) }
            grouped[key] = window
        }
        return order.compactMap { grouped[$0] }
    }

    private static func accountsMatch(_ lhs: Account, _ rhs: Account) -> Bool {
        if !lhs.accountID.isEmpty && !rhs.accountID.isEmpty {
            if lhs.accountID == rhs.accountID {
                if accountsConflict(lhs, rhs) { return false }
                return true
            }
            if lhs.telemetryID != Account.missingTelemetryID,
               rhs.telemetryID != Account.missingTelemetryID,
               lhs.telemetryID == rhs.telemetryID {
                return !accountsConflict(lhs, rhs)
            }
            return false
        }
        if lhs.telemetryID != Account.missingTelemetryID,
           rhs.telemetryID != Account.missingTelemetryID,
           lhs.telemetryID == rhs.telemetryID {
            return !accountsConflict(lhs, rhs)
        }
        return lhs.alias == rhs.alias
    }

    private static func hasDenseActiveRanks(_ data: StoreData) -> Bool {
        let ranks = data.accounts
            .filter { !$0.isArchived }
            .map(\.priority)
        if ranks.isEmpty { return true }
        guard ranks.count == Set(ranks).count else { return false }
        return Set(ranks) == Set(1...ranks.count)
    }

    // MARK: - Reads

    public func all() -> [Account] { refreshExternalStateIfNeeded(); return data.accounts }
    public func activeAlias() -> String? { refreshExternalStateIfNeeded(); return data.activeAlias }
    public func stickyAlias() -> String? { refreshExternalStateIfNeeded(); return stickyAliasRuntime }
    public func stickyUsageLimitOverride() -> Bool {
        refreshExternalStateIfNeeded()
        return stickyAliasRuntime != nil && stickyUsageLimitOverrideRuntime
    }
    public func currentDrainingHoldAlias() -> String? { refreshExternalStateIfNeeded(); return drainingHoldAlias }
    public func account(_ alias: String) -> Account? { refreshExternalStateIfNeeded(); return data.accounts.first { $0.alias == alias } }

    /// Applies user-owned per-account usage caps. A currently sticky account
    /// that becomes capped loses a pre-cap sticky selection; a sticky account
    /// explicitly pinned after the cap remains an override until unpinned or a
    /// provider limit error clears it.
    @discardableResult
    public func setUsageLimitSettings(
        _ alias: String,
        settings: AccountUsageLimitSettings
    ) -> Account? {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return nil }
        data.accounts[i].usageLimitSettings = settings
        var stickyCleared = false
        if stickyAliasRuntime == alias,
           !stickyUsageLimitOverrideRuntime,
           data.accounts[i].isUsageLimitReached {
            stickyCleared = clearStickyIfNeeded(alias)
        }
        persist(
            preservingStickyAlias: !stickyCleared
        )
        return data.accounts[i]
    }

    /// Validates and persists a usage-limit update as one interprocess
    /// transaction. The latest account usage, active alias, and coupled sticky
    /// override are loaded only after acquiring the shared lock, so a CLI
    /// snapshot cannot bypass the confirmation requirement when another store
    /// changes state between projection and write.
    @discardableResult
    public func setUsageLimitSettingsAtomically(
        _ alias: String,
        settings: AccountUsageLimitSettings,
        confirming: Bool
    ) -> AccountUsageLimitWriteResult {
        var result: AccountUsageLimitWriteResult = .persistenceFailed
        let didLock = Self.withStoreLock(url) {
            guard var latest = Self.loadFrom(url) else {
                result = .accountNotFound
                return
            }
            guard let index = latest.accounts.firstIndex(where: { $0.alias == alias }) else {
                result = .accountNotFound
                return
            }

            let existing = latest.accounts[index]
            var projected = existing
            projected.usageLimitSettings = settings
            let hasStickyUsageLimitOverride = latest.stickyAlias == alias
                && latest.stickyUsageLimitOverride
            let immediatelyPausesCurrent = latest.activeAlias == alias
                && !hasStickyUsageLimitOverride
                && !existing.isUsageLimitReached
                && projected.isUsageLimitReached
            guard confirming || !immediatelyPausesCurrent else {
                adoptPersistedState(latest)
                result = .confirmationRequired(projected)
                return
            }

            latest.accounts[index] = projected
            if latest.stickyAlias == alias,
               !latest.stickyUsageLimitOverride,
               projected.isUsageLimitReached {
                latest.stickyAlias = nil
                latest.stickyUsageLimitOverride = false
            }
            guard let raw = try? JSONEncoder.codex.encode(latest) else {
                result = .persistenceFailed
                return
            }
            do {
                try persistAtomically(raw)
            } catch {
                result = .persistenceFailed
                return
            }
            adoptPersistedState(latest)
            result = .updated(projected)
        }
        return didLock ? result : .persistenceFailed
    }

    /// Toggles the menu hold. A held account remains selected while it is
    /// hard-eligible, regardless of displayed usage or in-flight leases. The
    /// selected alias is persisted so a separate agent process can hand the
    /// preference to the live app.
    @discardableResult
    public func toggleStickyAlias(_ alias: String, now: Date = Date()) -> Bool {
        refreshExternalStateIfNeeded()
        if stickyAliasRuntime == alias {
            stickyAliasRuntime = nil
            stickyUsageLimitOverrideRuntime = false
            data.stickyAlias = nil
            data.stickyUsageLimitOverride = false
            persist(preservingStickyAlias: false)
            return true
        }
        guard let selected = account(alias), selected.isEligible(now: now, ignoringUsageLimit: true) else { return false }
        stickyAliasRuntime = alias
        stickyUsageLimitOverrideRuntime = selected.isUsageLimitReached
        data.stickyAlias = alias
        data.stickyUsageLimitOverride = stickyUsageLimitOverrideRuntime
        activate(alias, now: now, preservingStickyAlias: false)
        return true
    }

    @discardableResult
    private func clearStickyIfNeeded(_ alias: String) -> Bool {
        if stickyAliasRuntime == alias {
            stickyAliasRuntime = nil
            stickyUsageLimitOverrideRuntime = false
            data.stickyAlias = nil
            data.stickyUsageLimitOverride = false
            return true
        }
        if data.stickyAlias == alias {
            data.stickyAlias = nil
            data.stickyUsageLimitOverride = false
            stickyUsageLimitOverrideRuntime = false
            return true
        }
        return false
    }

    @discardableResult
    private func clearRuntimeHolds(_ alias: String) -> Bool {
        let stickyCleared = clearStickyIfNeeded(alias)
        if drainingHoldAlias == alias { drainingHoldAlias = nil }
        // A semantic provider invalidation supersedes a prior smart-switch
        // observation. Leaving the alias in this runtime set would make it the
        // first candidate again after its cooldown expires.
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)
        lunaRejectedUntil.removeValue(forKey: alias)
        return stickyCleared
    }

    public func reserveLunaOpportunity(excluding alias: String? = nil, now: Date = Date()) -> Account? {
        refreshExternalStateIfNeeded()
        lunaRejectedUntil = lunaRejectedUntil.filter { $0.value > now }
        let candidates = data.accounts.filter { account in
            account.alias != alias && account.isRoutableIgnoringCooldown
                && !account.isUsageLimitReached
                && account.cooldownUntil(now: now) != nil
                && lunaRejectedUntil[account.alias] == nil
                && routingLeases[account.alias, default: 0] == 0
        }
        guard let selected = strategySorted(candidates, strategy: strategy).first else { return nil }
        reserveLease(selected.alias)
        touchLastUsed(selected.alias, now: now)
        return selected
    }

    public func recordLunaRejection(_ alias: String, until: Date) {
        lunaRejectedUntil[alias] = until
    }

    /// Returns the persisted instant at which a paused account becomes eligible for
    /// automatic archival. The later routed-use timestamp wins, so a request that
    /// was already in flight when routing was paused gets a full seven-day grace
    /// period from that attempt. Missing timestamps are never treated as due.
    public static func automaticArchiveDeadline(for account: Account) -> Date? {
        guard account.archivedAt == nil,
              !account.routingEnabled,
              let pausedAt = account.routingPausedAt else {
            return nil
        }
        let baseline = max(pausedAt, account.lastServedByUs ?? pausedAt)
        return baseline.addingTimeInterval(automaticArchiveDelay)
    }

    /// Acquires a lease for work that has already selected an account. Leases are
    /// intentionally in-memory runtime state and never alter account persistence.
    public func acquireRoutingLease(_ alias: String) {
        guard data.accounts.contains(where: { $0.alias == alias }) else { return }
        routingLeases[alias, default: 0] += 1
    }

    public func releaseRoutingLease(_ alias: String) {
        guard let count = routingLeases[alias] else { return }
        if count <= 1 {
            routingLeases.removeValue(forKey: alias)
        } else {
            routingLeases[alias] = count - 1
        }
    }

    /// Selects and leases an account in one actor transaction. This closes the
    /// selection-to-lease race when several proxy clients start at once.
    public func reserveCurrent(avoidingLeased: Bool = false, now: Date = Date()) -> Account? {
        guard let selected = current(now: now, avoidingLeased: avoidingLeased) else { return nil }
        reserveLease(selected.alias)
        return selected
    }

    public func reserveEligible(_ alias: String, now: Date = Date()) -> Account? {
        guard let selected = account(alias), selected.isEligible(now: now) else { return nil }
        reserveLease(alias)
        return selected
    }

    public func reserveBestEligible(
        among aliases: [String],
        excluding excludedAlias: String? = nil,
        primaryThreshold: Int = Int.max,
        secondaryThreshold: Int = Int.max,
        avoidingLeased: Bool = false,
        now: Date = Date()
    ) async -> Account? {
        var remaining = aliases.filter { $0 != excludedAlias }
        while !remaining.isEmpty {
            guard let selected = bestEligible(
                among: remaining,
                primaryThreshold: primaryThreshold,
                secondaryThreshold: secondaryThreshold,
                avoidingLeased: avoidingLeased,
                now: now
            ) else { return nil }
            await beforeReserveBestEligibleTouch?(selected.alias)
            reserveLease(selected.alias)
            // Refreshing in touchLastUsed observes an external archive, login
            // requirement, or cooldown that landed after selection. Recheck the
            // final leased snapshot before handing it to a routed attempt; if it
            // became ineligible, release the provisional lease and try the next
            // candidate instead of returning a stale account.
            touchLastUsed(selected.alias, now: now)
            guard let refreshed = account(selected.alias), refreshed.isEligible(now: now) else {
                _ = consumeRoutingReservation(selected.alias)
                releaseRoutingLease(selected.alias)
                remaining.removeAll { $0 == selected.alias }
                continue
            }
            return refreshed
        }
        return nil
    }

    private func reserveLease(_ alias: String) {
        acquireRoutingLease(alias)
        routingReservations[alias, default: 0] += 1
    }

    public func consumeRoutingReservation(_ alias: String) -> Bool {
        guard let count = routingReservations[alias], count > 0 else { return false }
        if count == 1 { routingReservations.removeValue(forKey: alias) }
        else { routingReservations[alias] = count - 1 }
        return true
    }

    public func routingLeaseAliases() -> Set<String> {
        Set(routingLeases.compactMap { alias, count in count > 0 ? alias : nil })
    }

    /// Archives every account whose persisted pause/use deadline has passed. The
    /// comparison is inclusive at exactly seven days. A supplied lease set is a
    /// snapshot for this transaction; when omitted, the store's active leases are
    /// used. When no protection snapshot is supplied, load the group pauses from
    /// the account store's support directory. Deferred accounts retain their pause timestamp.
    @discardableResult
    public func archiveDueAccounts(
        now: Date? = nil,
        leasedAliases: Set<String>? = nil,
        protectedAliases: Set<String>? = nil
    ) -> [Account] {
        refreshExternalStateIfNeeded()
        let timestamp = now ?? clock()
        let leases = leasedAliases ?? routingLeaseAliases()
        let groupPausedAliases: Set<String>
        if let protectedAliases {
            groupPausedAliases = protectedAliases
        } else {
            let groupsURL = AppPaths.accountGroupsFile(supportDir: credentialSupportDirectory)
            guard let accountGroups = AccountGroupStore(validating: groupsURL) else { return [] }
            groupPausedAliases = accountGroups.allGroupPausedMemberKeys(provider: "codex")
        }
        let dueAliases = data.accounts.compactMap { account -> String? in
            guard !leases.contains(account.alias),
                  !groupPausedAliases.contains(account.alias),
                  let deadline = Self.automaticArchiveDeadline(for: account),
                  timestamp >= deadline else {
                return nil
            }
            return account.alias
        }
        guard !dueAliases.isEmpty else { return [] }

        var archived: [Account] = []
        for alias in dueAliases {
            guard let i = index(alias), !data.accounts[i].isArchived else { continue }
            data.accounts[i].archivedAt = timestamp
            data.accounts[i].routingEnabled = false
            if data.activeAlias == alias { data.activeAlias = nil }
            clearRuntimeHolds(alias)
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
            archived.append(data.accounts[i])
        }
        guard !archived.isEmpty else { return [] }
        renumberRanks()
        persist(preservingRanking: false, preservingStickyAlias: false, clearingActiveAliases: Set(dueAliases))
        return archived
    }

    /// Accounts in the operational roster, in their dense visible rank order.
    /// Routing-paused accounts remain active until they are explicitly archived.
    public func activeAccounts() -> [Account] {
        refreshExternalStateIfNeeded()
        return rankedAccounts(data.accounts.filter { !$0.isArchived })
    }

    /// Accounts retained for history and ownership, excluded from all active
    /// routing and quota consumers.
    public func archivedAccounts() -> [Account] {
        refreshExternalStateIfNeeded()
        return data.accounts
            .filter(\.isArchived)
            .sorted {
                switch ($0.archivedAt, $1.archivedAt) {
                case let (left?, right?) where left != right: return left > right
                case (nil, _?): return false
                case (_?, nil): return true
                default: return $0.alias < $1.alias
                }
            }
    }

    private func rankedAccounts(_ accounts: [Account]) -> [Account] {
        accounts.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return Self.selectionOrder($0, $1, strategy: .priority)
        }
    }

    private func index(_ alias: String) -> Int? { data.accounts.firstIndex { $0.alias == alias } }

    private func advanceAuthGeneration(at index: Int) {
        data.accounts[index].authGeneration = UUID()
    }

    private static func authSnapshotMatches(_ current: Account, _ snapshot: Account) -> Bool {
        current.telemetryID == snapshot.telemetryID
            && current.alias == snapshot.alias
            && current.accountID == snapshot.accountID
            && current.credentialAccountID == snapshot.credentialAccountID
            && current.authGeneration == snapshot.authGeneration
            && current.accessToken == snapshot.accessToken
            && current.refreshToken == snapshot.refreshToken
            && current.idToken == snapshot.idToken
            && current.managedHomePath == snapshot.managedHomePath
            && current.credentialSource == snapshot.credentialSource
    }

    private static func nextEligibleAccount(
        in data: StoreData,
        excluding alias: String,
        strategy: RotationStrategy,
        now: Date,
        drainingAliases: Set<String>
    ) -> Account? {
        let candidates = data.accounts
            .filter { $0.alias != alias && $0.isEligible(now: now) }
            .sorted { selectionOrder($0, $1, strategy: strategy) }
        guard !drainingAliases.isEmpty else { return candidates.first }
        let drainState = Dictionary(uniqueKeysWithValues: candidates.map { ($0.alias, drainingAliases.contains($0.alias)) })
        return SmartSwitchPolicy.sortWithDrainingFirst(candidates, drainState: drainState).first
    }

    private func adoptPersistedState(_ latest: StoreData, modificationDate: Date? = nil) {
        data = preservingPendingUsage(in: latest)
        persistedData = latest
        persistedModificationDate = modificationDate ?? Self.modificationDate(for: url)
        stickyAliasRuntime = latest.stickyAlias
        stickyUsageLimitOverrideRuntime = latest.stickyUsageLimitOverride && latest.stickyAlias != nil
    }

    func markNeedsLoginOnlyIfCurrent(_ snapshot: Account) -> ConditionalNeedsLoginResult {
        var result: ConditionalNeedsLoginResult = .notFound
        let locked = Self.withStoreLock(url) {
            guard let latest = Self.loadFrom(url),
                  let index = latest.accounts.firstIndex(where: { $0.telemetryID == snapshot.telemetryID }) else {
                result = .notFound
                return
            }
            let current = latest.accounts[index]
            guard Self.authSnapshotMatches(current, snapshot) else {
                adoptPersistedState(latest)
                result = .stale(current: current, next: nil)
                return
            }

            var committed = latest
            committed.accounts[index].needsLogin = true
            committed.accounts[index].authGeneration = UUID()
            if committed.stickyAlias == snapshot.alias {
                committed.stickyAlias = nil
                committed.stickyUsageLimitOverride = false
            }
            do {
                let raw = try JSONEncoder.codex.encode(committed)
                try persistAtomically(raw)
                adoptPersistedState(committed)
                clearRuntimeHolds(snapshot.alias)
                result = .quarantined(next: nil)
            } catch {
                result = .persistenceFailed
            }
        }
        return locked ? result : .persistenceFailed
    }

    func markNeedsLoginIfCurrent(
        _ snapshot: Account,
        now: Date = Date()
    ) -> ConditionalNeedsLoginResult {
        var result: ConditionalNeedsLoginResult = .notFound
        let locked = Self.withStoreLock(url) {
            guard let latest = Self.loadFrom(url),
                  let index = latest.accounts.firstIndex(where: { $0.telemetryID == snapshot.telemetryID }) else {
                result = .notFound
                return
            }
            let current = latest.accounts[index]
            guard Self.authSnapshotMatches(current, snapshot) else {
                let next = Self.nextEligibleAccount(
                    in: latest,
                    excluding: snapshot.alias,
                    strategy: strategy,
                    now: now,
                    drainingAliases: drainingAliases
                )
                adoptPersistedState(latest)
                result = .stale(current: current, next: next)
                return
            }

            var committed = latest
            committed.accounts[index].needsLogin = true
            committed.accounts[index].authGeneration = UUID()
            if committed.stickyAlias == snapshot.alias {
                committed.stickyAlias = nil
                committed.stickyUsageLimitOverride = false
            }
            let next = Self.nextEligibleAccount(
                in: committed,
                excluding: snapshot.alias,
                strategy: strategy,
                now: now,
                drainingAliases: drainingAliases
            )
            if let next,
               let nextIndex = committed.accounts.firstIndex(where: { $0.telemetryID == next.telemetryID }) {
                committed.activeAlias = next.alias
                committed.accounts[nextIndex].lastUsedAt = now
            }
            do {
                let raw = try JSONEncoder.codex.encode(committed)
                try persistAtomically(raw)
                adoptPersistedState(committed)
                clearRuntimeHolds(snapshot.alias)
                result = .quarantined(next: next)
            } catch {
                result = .persistenceFailed
            }
        }
        return locked ? result : .persistenceFailed
    }

    func commitVerifiedAuthentication(snapshot: Account, candidate: Account,
                                      windows: [UsageWindow],
                                      sourceIsCurrent: @Sendable () -> Bool = { true }) -> AuthenticationRecovery.RecoveryResult {
        var result = AuthenticationRecovery.RecoveryResult.staleSnapshot
        let locked = Self.withStoreLock(url) {
            guard var latest = Self.loadFrom(url),
                  let position = latest.accounts.firstIndex(where: { $0.telemetryID == snapshot.telemetryID }),
                  !windows.isEmpty else { return }
            let current = latest.accounts[position]
            guard current.alias == snapshot.alias, current.accountID == snapshot.accountID,
                  current.credentialAccountID == snapshot.credentialAccountID,
                  current.authGeneration == snapshot.authGeneration,
                  current.accessToken == snapshot.accessToken,
                  current.refreshToken == snapshot.refreshToken, current.idToken == snapshot.idToken,
                  AuthenticationRecovery.source(for: current) == AuthenticationRecovery.source(for: snapshot),
                  AuthenticationRecovery.accepts(candidate, for: current, now: clock()),
                  sourceIsCurrent() else { return }
            latest.accounts[position].accessToken = candidate.accessToken
            latest.accounts[position].refreshToken = candidate.refreshToken
            latest.accounts[position].idToken = candidate.idToken
            latest.accounts[position].credentialAccountID = candidate.credentialAccountID
            latest.accounts[position].needsLogin = false
            latest.accounts[position].usage = windows
            latest.accounts[position].authGeneration = UUID()
            do {
                let raw = try JSONEncoder.codex.encode(latest)
                try persistAtomically(raw)
                data = preservingPendingUsage(in: latest)
                persistedData = try JSONDecoder.codex.decode(StoreData.self, from: raw)
                persistedModificationDate = Self.modificationDate(for: url)
                stickyAliasRuntime = latest.stickyAlias
                stickyUsageLimitOverrideRuntime = latest.stickyUsageLimitOverride
                result = .committed
            } catch { result = .persistenceFailed }
        }
        return locked ? result : .persistenceFailed
    }

    private static func credentialSource(for account: Account) -> AccountCredentialSource? {
        if let managedHomePath = account.managedHomePath, !managedHomePath.isEmpty {
            return AccountCredentialSource(kind: .managedHome, path: managedHomePath)
        }
        guard let source = account.credentialSource,
              source.kind != .unknown,
              let path = source.path,
              !path.isEmpty else { return nil }
        return source
    }

    private static func migrateLegacyStandaloneSources(
        in accounts: inout [Account],
        supportDirectory: URL,
        now: Date
    ) -> Bool {
        var migrated = false
        for index in accounts.indices {
            guard accounts[index].credentialSource?.kind == .nativeAuth,
                  let authURL = StandaloneAccountRemoval.verifiedLegacyAuthURL(
                      accounts[index],
                      supportDirectory: supportDirectory
                  ),
                  standaloneCredentialIsValid(
                      accounts[index],
                      supportDirectory: supportDirectory,
                      now: now,
                      acceptingLegacyNativeAuth: true
                  ) else { continue }
            accounts[index].credentialSource = AccountCredentialSource(
                kind: .standaloneHome,
                path: authURL.path
            )
            migrated = true
        }
        return migrated
    }

    private static func standaloneCredentialIsValid(
        _ account: Account,
        supportDirectory: URL,
        now: Date,
        acceptingLegacyNativeAuth: Bool = false
    ) -> Bool {
        let authURL: URL?
        if acceptingLegacyNativeAuth {
            authURL = StandaloneAccountRemoval.verifiedLegacyAuthURL(
                account,
                supportDirectory: supportDirectory
            )
        } else {
            authURL = StandaloneAccountRemoval.verifiedAuthURL(
                account,
                supportDirectory: supportDirectory
            )
        }
        guard let authURL,
              let file = StandaloneAccountRemoval.readBoundedAuthFile(authURL),
              let sourceTokens = file.tokens,
              let sourceExpiry = JWT.expiry(sourceTokens.accessToken),
              sourceExpiry > now,
              !account.accessToken.isEmpty,
              !account.refreshToken.isEmpty,
              let candidateIdentity = JWT.identity(fromAccessToken: account.accessToken).accountID,
              let candidateExpiry = JWT.expiry(account.accessToken),
              candidateExpiry > now,
              let credentialAccountID = account.credentialAccountID
                  ?? (account.accountID.isEmpty ? nil : account.accountID),
              !credentialAccountID.isEmpty,
              candidateIdentity == credentialAccountID,
              JWT.identity(fromAccessToken: sourceTokens.accessToken).accountID == credentialAccountID,
              sourceTokens.accountId == credentialAccountID else { return false }
        return true
    }

    private static func credentialAuthURL(for source: AccountCredentialSource) -> URL? {
        guard let rawPath = source.path,
              rawPath.hasPrefix("/"),
              !rawPath.contains("\0") else { return nil }
        let path = URL(fileURLWithPath: rawPath, isDirectory: source.kind == .managedHome)
        if source.kind == .managedHome, path.lastPathComponent != "auth.json" {
            return path.appendingPathComponent("auth.json", isDirectory: false)
        }
        return path
    }

    private static func credentialSourceTokens(_ source: AccountCredentialSource) -> CodexTokens? {
        guard let authURL = credentialAuthURL(for: source) else { return nil }
        return StandaloneAccountRemoval.readBoundedAuthFile(authURL)?.tokens
    }

    private static func credentialOwner(for account: Account) -> String? {
        let owner = account.credentialAccountID
            ?? JWT.identity(fromAccessToken: account.accessToken).accountID
            ?? (account.accountID.isEmpty ? nil : account.accountID)
        guard let owner, !owner.isEmpty else { return nil }
        return owner
    }

    private static func credentialBundleIsValid(
        _ account: Account,
        tokens: CodexTokens,
        now: Date
    ) -> Bool {
        guard AccountImporter.managedCredentialBundleIsValid(tokens, now: now),
              let owner = credentialOwner(for: account),
              let claimed = JWT.identity(fromAccessToken: tokens.accessToken).accountID
                  ?? (tokens.accountId.isEmpty ? nil : tokens.accountId),
              claimed == owner,
              tokens.accountId.isEmpty || tokens.accountId == owner else { return false }
        return true
    }

    private static func credentialSourcePriority(
        _ account: Account,
        supportDirectory: URL,
        now: Date
    ) -> Int {
        switch credentialSource(for: account)?.kind {
        case .standaloneHome:
            return standaloneCredentialIsValid(account, supportDirectory: supportDirectory, now: now) ? 3 : 0
        case .managedHome:
            return 2
        case .nativeAuth, .legacySnapshot:
            return 1
        case .unknown, nil:
            return 0
        }
    }

    private static func incomingSourceMayReplaceOwner(
        existing: Account,
        incoming: Account,
        acceptingManagedSource: Bool,
        supportDirectory: URL,
        now: Date
    ) -> Bool {
        guard let incomingSource = credentialSource(for: incoming) else {
            return credentialSourcePriority(existing, supportDirectory: supportDirectory, now: now) <= 1
        }
        switch incomingSource.kind {
        case .managedHome:
            if let existingPath = existing.managedHomePath, !existingPath.isEmpty,
               incomingSource.path == existingPath {
                // A generic upsert may refresh the same already-owned managed
                // source. A different managed home still requires a validated
                // reconciliation so it cannot silently replace ownership.
            } else {
                guard acceptingManagedSource else { return false }
            }
        case .standaloneHome:
            guard standaloneCredentialIsValid(incoming, supportDirectory: supportDirectory, now: now) else {
                return false
            }
        case .nativeAuth, .legacySnapshot, .unknown:
            break
        }
        let existingPriority = credentialSourcePriority(existing, supportDirectory: supportDirectory, now: now)
        let incomingPriority = credentialSourcePriority(incoming, supportDirectory: supportDirectory, now: now)
        if incomingPriority != existingPriority {
            return incomingPriority > existingPriority
        }
        if incomingSource.kind == .managedHome,
           let incomingPath = incomingSource.path,
           let existingPath = existing.managedHomePath,
           !existingPath.isEmpty {
            return incomingPath == existingPath
        }
        return true
    }

    /// Shared ordering for picking the next account: priority strategy ranks by priority
    /// first, with ties broken stably by alias; round-robin spreads by least-recently-used.
    static func selectionOrder(_ a: Account, _ b: Account, strategy: RotationStrategy) -> Bool {
        if strategy == .priority {
            if a.priority != b.priority { return a.priority > b.priority }
            return a.alias.localizedCaseInsensitiveCompare(b.alias) == .orderedAscending
        }
        let la = a.lastUsedAt ?? .distantPast
        let lb = b.lastUsedAt ?? .distantPast
        if la != lb { return la < lb }
        return a.alias < b.alias
    }

    private func eligibleSorted(now: Date) -> [Account] {
        strategySorted(data.accounts.filter { $0.isEligible(now: now) }, strategy: .priority)
    }

    /// Applies the configured strategy order, then floats smart-switch draining accounts ahead.
    private func strategySorted(_ accounts: [Account], strategy: RotationStrategy) -> [Account] {
        let base = accounts.sorted { Self.selectionOrder($0, $1, strategy: strategy) }
        guard !drainingAliases.isEmpty else { return base }
        let drainState = Dictionary(uniqueKeysWithValues: base.map { ($0.alias, drainingAliases.contains($0.alias)) })
        return SmartSwitchPolicy.sortWithDrainingFirst(base, drainState: drainState)
    }

    /// Best allowed account under the configured rotation strategy, preferring accounts
    /// still under the pre-emptive usage thresholds; when every allowed account is over
    /// threshold, falls back to the best one anyway — same as normal traffic, which keeps
    /// serving on an over-threshold account when nothing else is eligible.
    public func bestEligible(
        among aliases: [String],
        primaryThreshold: Int = Int.max,
        secondaryThreshold: Int = Int.max,
        avoidingLeased: Bool = false,
        now: Date = Date()
    ) -> Account? {
        refreshExternalStateIfNeeded()
        let allowed = Set(aliases)
        let eligible = data.accounts.filter { allowed.contains($0.alias) && $0.isEligible(now: now) }
        let unleased = eligible.filter { routingLeases[$0.alias, default: 0] == 0 }
        let ordered = strategySorted(
            avoidingLeased && !unleased.isEmpty ? unleased : eligible,
            strategy: strategy
        )
        return ordered.first {
            $0.isWithinRotationThresholds(primaryPercent: primaryThreshold, secondaryPercent: secondaryThreshold)
        } ?? ordered.first
    }

    private func eligibleOrdered(now: Date, excluding: String? = nil) -> [Account] {
        strategySorted(
            data.accounts.filter { $0.isEligible(now: now) && $0.alias != excluding },
            strategy: strategy
        )
    }

    // MARK: - Selection

    /// The account the proxy should use right now, applying the configured strategy and stickiness.
    /// New requests can avoid accounts that already have in-flight routed work so parallel
    /// clients do not pile onto one account before upstream quota can react.
    public func current(now: Date = Date(), avoidingLeased: Bool = false) -> Account? {
        refreshExternalStateIfNeeded()
        if let stickyAliasRuntime {
            if let sticky = account(stickyAliasRuntime),
               sticky.isEligible(now: now, ignoringUsageLimit: stickyUsageLimitOverrideRuntime) {
                if data.activeAlias != sticky.alias { activate(sticky.alias, now: now) }
                return sticky
            } else {
                self.stickyAliasRuntime = nil
                self.stickyUsageLimitOverrideRuntime = false
                data.stickyAlias = nil
                data.stickyUsageLimitOverride = false
                // Clearing an invalid sticky is an explicit control-plane
                // mutation. Do not merge a stale value from another process
                // back into the file while persisting the clear.
                persist(preservingStickyAlias: false)
            }
        }
        if let drainingHoldAlias {
            if let held = account(drainingHoldAlias), held.isEligible(now: now) {
                if data.activeAlias != held.alias { activate(held.alias, now: now) }
                return held
            } else {
                self.drainingHoldAlias = nil
            }
        }
        switch strategy {
        case .priority:
            let eligible = eligibleSorted(now: now)
            let unleased = eligible.filter { routingLeases[$0.alias, default: 0] == 0 }
            let ranked = avoidingLeased && !unleased.isEmpty ? unleased : eligible
            guard let best = ranked.first else { return nil }
            let hasEligibleDraining = ranked.contains { drainingAliases.contains($0.alias) }
            if let active = account(data.activeAlias ?? ""), active.isEligible(now: now),
               (!avoidingLeased || routingLeases[active.alias, default: 0] == 0),
               active.alias == best.alias ||
                (!hasEligibleDraining && active.priority == best.priority) {
                return active
            }
            if data.activeAlias != best.alias {
                activate(best.alias, now: now)
            }
            return account(best.alias)
        case .roundRobin:
            let eligible = eligibleOrdered(now: now)
            let unleased = eligible.filter { routingLeases[$0.alias, default: 0] == 0 }
            let ordered = avoidingLeased && !unleased.isEmpty ? unleased : eligible
            guard let best = ordered.first else { return nil }
            let hasEligibleDraining = ordered.contains { drainingAliases.contains($0.alias) }
            if let active = account(data.activeAlias ?? ""), active.isEligible(now: now),
               (!avoidingLeased || routingLeases[active.alias, default: 0] == 0),
               (!hasEligibleDraining || active.alias == best.alias) {
                return active
            }
            activate(best.alias, now: now)
            return account(best.alias)
        }
    }

    private func activate(_ alias: String, now: Date, preservingStickyAlias: Bool = true) {
        refreshExternalStateIfNeeded()
        data.activeAlias = alias
        if let i = index(alias) { data.accounts[i].lastUsedAt = now }
        persist(preservingActiveAlias: false, preservingStickyAlias: preservingStickyAlias)
    }

    public func touchLastUsed(_ alias: String, now: Date = Date()) {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return }
        data.accounts[i].lastUsedAt = now
        persist()
    }

    /// Round-robin load balancing: at a new turn, move to the next least-recently-used eligible
    /// account so usage spreads evenly across all of them. Stays put if nothing else is eligible.
    @discardableResult
    public func advanceRoundRobin(now: Date = Date()) -> Account? {
        refreshExternalStateIfNeeded()
        if let next = eligibleOrdered(now: now, excluding: data.activeAlias).first {
            activate(next.alias, now: now)
            return account(next.alias)
        }
        if let active = data.activeAlias, let acc = account(active), acc.isEligible(now: now) { return acc }
        return current(now: now)
    }

    /// Disable `alias` for `limit` until `resetAt`, then pick the next eligible account.
    public func rotateFrom(_ alias: String, limit: String, resetAt: Date?, now: Date = Date(), fallbackCooldown: TimeInterval) -> RotationResult {
        refreshExternalStateIfNeeded()
        clearRuntimeHolds(alias)
        if let i = index(alias) {
            let until = Self.cooldownDeadline(resetAt: resetAt, now: now, fallbackCooldown: fallbackCooldown)
            data.accounts[i].disabledUntil[limit] = until
        }
        let next: Account?
        switch strategy {
        case .priority:
            next = eligibleSorted(now: now).first { $0.alias != alias }
        case .roundRobin:
            next = eligibleOrdered(now: now, excluding: alias).first
        }
        guard let picked = next else {
            persist(preservingStickyAlias: false)
            return RotationResult(next: nil, rotated: false)
        }
        activate(picked.alias, now: now, preservingStickyAlias: false)
        return RotationResult(next: account(picked.alias), rotated: true)
    }

    public func markLimited(_ alias: String, limit: String, resetAt: Date?, now: Date = Date(), fallbackCooldown: TimeInterval) {
        guard let i = index(alias) else { return }
        clearRuntimeHolds(alias)
        data.accounts[i].disabledUntil[limit] = Self.cooldownDeadline(
            resetAt: resetAt,
            now: now,
            fallbackCooldown: fallbackCooldown
        )
        persist(preservingStickyAlias: false)
    }

    private static func cooldownDeadline(
        resetAt: Date?,
        now: Date,
        fallbackCooldown: TimeInterval
    ) -> Date {
        guard let resetAt, resetAt > now else {
            return now.addingTimeInterval(fallbackCooldown)
        }
        return resetAt
    }

    public func markNeedsLoginOnly(_ alias: String) {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return }
        advanceAuthGeneration(at: i)
        clearRuntimeHolds(alias)
        data.accounts[i].needsLogin = true
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)
        persist(preservingStickyAlias: false)
    }

    public func markNeedsLogin(_ alias: String, now: Date = Date()) -> RotationResult {
        refreshExternalStateIfNeeded()
        clearRuntimeHolds(alias)
        if let i = index(alias) {
            advanceAuthGeneration(at: i)
            data.accounts[i].needsLogin = true
        }
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)
        let next: Account?
        switch strategy {
        case .priority: next = eligibleSorted(now: now).first { $0.alias != alias }
        case .roundRobin: next = eligibleOrdered(now: now, excluding: alias).first
        }
        guard let picked = next else {
            persist(preservingStickyAlias: false)
            return RotationResult(next: nil, rotated: false)
        }
        activate(picked.alias, now: now, preservingStickyAlias: false)
        return RotationResult(next: account(picked.alias), rotated: true)
    }

    /// Manual switch: clears the target's cooldowns and needs-login, then activates it.
    @discardableResult
    public func setActive(_ alias: String, now: Date = Date()) -> Account? {
        refreshExternalStateIfNeeded()
        guard let i = index(alias),
              data.accounts[i].routingEnabled,
              !data.accounts[i].isUsageLimitReached,
              !data.accounts[i].isArchived else { return nil }
        advanceAuthGeneration(at: i)
        data.accounts[i].disabledUntil = [:]
        data.accounts[i].needsLogin = false
        data.accounts[i].routingPausedAt = nil
        data.accounts[i].lastUsedAt = now
        data.activeAlias = alias
        persist(preservingActiveAlias: false)
        return data.accounts[i]
    }

    /// Clears routing cooldowns for one active account without changing activation or login state.
    @discardableResult
    public func clearCooldown(telemetryID: UUID) -> Bool {
        refreshExternalStateIfNeeded()
        guard let i = data.accounts.firstIndex(where: { $0.telemetryID == telemetryID && !$0.isArchived }) else {
            return false
        }
        if !data.accounts[i].disabledUntil.isEmpty {
            data.accounts[i].disabledUntil = [:]
            persist()
        }
        return true
    }

    /// Archive an account locally while retaining its credentials, managed-home ownership,
    /// usage history, and user preferences. Repeating the operation is a no-op.
    @discardableResult
    public func archive(alias: String, now: Date? = nil) -> Account? {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return nil }
        var changed = false
        if !data.accounts[i].isArchived {
            let timestamp = now ?? clock()
            data.accounts[i].archivedAt = timestamp
            data.accounts[i].routingEnabled = false
            if data.accounts[i].routingPausedAt == nil {
                data.accounts[i].routingPausedAt = timestamp
            }
            changed = true
        } else {
            // Repair malformed/legacy archived rows without changing an existing
            // archive timestamp, keeping repeated archive calls idempotent.
            if data.accounts[i].routingEnabled {
                data.accounts[i].routingEnabled = false
                changed = true
            }
            if data.accounts[i].routingPausedAt == nil {
                data.accounts[i].routingPausedAt = now ?? clock()
                changed = true
            }
        }
        if data.activeAlias == alias {
            data.activeAlias = nil
            changed = true
        }
        let stickyCleared = clearRuntimeHolds(alias)
        if drainingAliases.remove(alias) != nil { changed = true }
        if drainingObservedAt.removeValue(forKey: alias) != nil { changed = true }
        if changed || stickyCleared {
            if changed { advanceAuthGeneration(at: i) }
            renumberRanks()
            persist(preservingRanking: false, preservingStickyAlias: false, clearingActiveAliases: [alias])
        }
        return data.accounts[i]
    }

    /// Restore an archived account to the bottom of the active ranking. It remains paused
    /// until the owner explicitly enables routing. Repeating restore is a no-op.
    @discardableResult
    public func restore(alias: String, now: Date? = nil) -> Account? {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return nil }
        guard data.accounts[i].isArchived else { return data.accounts[i] }

        let timestamp = now ?? clock()
        data.accounts[i].archivedAt = nil
        data.accounts[i].routingEnabled = false
        data.accounts[i].routingPausedAt = timestamp
        advanceAuthGeneration(at: i)
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)

        let activeOthers = data.accounts.filter { !$0.isArchived && $0.alias != alias }
        let minimumRank = activeOthers.map(\.priority).min() ?? 1
        data.accounts[i].priority = minimumRank - 1
        renumberRanks()
        persist(preservingRanking: false)
        return data.accounts[i]
    }

    // MARK: - Mutations

    /// Adopt a fresher token from an explicitly imported external source.
    public func hydrateFromManagedHome(_ alias: String) -> Account? {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return nil }
        let current = data.accounts[i]
        let source: AccountCredentialSource?
        if let home = current.managedHomePath, !home.isEmpty {
            source = AccountCredentialSource(kind: .managedHome, path: home)
        } else {
            source = current.credentialSource
        }
        guard let source,
              source.kind != .unknown,
              let path = source.path,
              !path.isEmpty else {
            return current
        }
        let now = clock()
        let sourceURL: URL
        switch source.kind {
        case .managedHome:
            sourceURL = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("auth.json", isDirectory: false)
        case .standaloneHome, .nativeAuth, .legacySnapshot:
            sourceURL = URL(fileURLWithPath: path, isDirectory: false)
        case .unknown:
            return current
        }
        let file: CodexAuthFile?
        file = StandaloneAccountRemoval.readBoundedAuthFile(sourceURL)
        guard let file, let tokens = file.tokens, !tokens.accessToken.isEmpty else {
            if source.kind == .managedHome {
                return runtimeNativeFallback(for: current, now: now)
            }
            return current
        }
        let claimedAccountID = JWT.identity(fromAccessToken: tokens.accessToken).accountID
        guard !current.accountID.isEmpty else { return current }
        switch source.kind {
        case .managedHome:
            guard Self.credentialBundleIsValid(current, tokens: tokens, now: now) else {
                return runtimeNativeFallback(for: current, now: now)
            }
        case .standaloneHome:
            let currentCredentialAccountID = current.credentialAccountID ?? current.accountID
            guard StandaloneAccountRemoval.verifiedAuthURL(
                current,
                supportDirectory: url.deletingLastPathComponent()
            ) != nil,
            !currentCredentialAccountID.isEmpty,
            (claimedAccountID ?? tokens.accountId) == currentCredentialAccountID,
            tokens.accountId.isEmpty || tokens.accountId == currentCredentialAccountID else { return current }
        case .nativeAuth, .legacySnapshot:
            guard (claimedAccountID ?? tokens.accountId) == current.accountID,
                  tokens.accountId.isEmpty || tokens.accountId == current.accountID else { return current }
        case .unknown:
            return current
        }
        let ours = JWT.expiry(current.accessToken) ?? .distantPast
        let theirs = JWT.expiry(tokens.accessToken) ?? .distantPast
        let bundleChanged = tokens.accessToken != current.accessToken
            || tokens.refreshToken != current.refreshToken
            || tokens.idToken != current.idToken
        let expiryAllowsAdoption = theirs > ours
            || (source.kind == .managedHome && theirs == ours)
        if bundleChanged, expiryAllowsAdoption, theirs > now {
            data.accounts[i].idToken = tokens.idToken
            data.accounts[i].accessToken = tokens.accessToken
            data.accounts[i].refreshToken = tokens.refreshToken
            data.accounts[i].credentialAccountID = claimedAccountID ?? tokens.accountId
            advanceAuthGeneration(at: i)
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
            persist()
            return index(alias).map { data.accounts[$0] }
        }
        return data.accounts[i]
    }

    private func runtimeNativeFallback(for current: Account, now: Date) -> Account {
        guard Self.credentialSource(for: current)?.kind == .managedHome,
              let candidate = ambientNativeAccountProvider(),
              let source = Self.credentialSource(for: candidate),
              source.kind == .nativeAuth,
              let tokens = Self.credentialSourceTokens(source),
              candidate.accessToken == tokens.accessToken,
              candidate.refreshToken == tokens.refreshToken,
              candidate.idToken == tokens.idToken,
              Self.credentialBundleIsValid(candidate, tokens: tokens, now: now),
              let currentOwner = Self.credentialOwner(for: current),
              let candidateOwner = Self.credentialOwner(for: candidate),
              currentOwner == candidateOwner else {
            return current
        }
        var fallback = current
        fallback.accessToken = candidate.accessToken
        fallback.refreshToken = candidate.refreshToken
        fallback.idToken = candidate.idToken
        fallback.credentialAccountID = current.credentialAccountID ?? candidate.credentialAccountID ?? currentOwner
        return fallback
    }

    public func managedHome(_ alias: String) -> String? { account(alias)?.managedHomePath }

    public func updateTokens(_ alias: String, tokens: CodexTokens, clearNeedsLogin: Bool = true) {
        guard let i = index(alias) else { return }
        advanceAuthGeneration(at: i)
        data.accounts[i].idToken = tokens.idToken
        data.accounts[i].accessToken = tokens.accessToken
        data.accounts[i].refreshToken = tokens.refreshToken
        data.accounts[i].credentialAccountID = JWT.identity(fromAccessToken: tokens.accessToken).accountID
            ?? (tokens.accountId.isEmpty ? nil : tokens.accountId)
        if data.accounts[i].credentialSource?.kind != .managedHome,
           data.accounts[i].credentialSource?.kind != .standaloneHome,
           !tokens.accountId.isEmpty {
            data.accounts[i].accountID = tokens.accountId
        }
        if clearNeedsLogin {
            data.accounts[i].needsLogin = false
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
        }
        persist()
    }

    func commitStandaloneRefresh(
        snapshot: Account,
        sourcePath: String,
        credentialAccountID: String,
        tokens: CodexTokens
    ) -> Account? {
        var result: Account?
        let locked = Self.withStoreLock(url) {
            guard var latest = Self.loadFrom(url),
                  let index = latest.accounts.firstIndex(where: {
                      $0.credentialSource?.kind == .standaloneHome
                          && $0.credentialSource?.path == sourcePath
                          && $0.credentialAccountID == credentialAccountID
                  }),
                  JWT.identity(fromAccessToken: tokens.accessToken).accountID == credentialAccountID,
                  tokens.accountId == credentialAccountID,
                  (JWT.expiry(tokens.accessToken) ?? .distantPast) > clock() else { return }
            let current = latest.accounts[index]
            if current.accessToken == tokens.accessToken,
               current.refreshToken == tokens.refreshToken,
               current.idToken == tokens.idToken {
                adoptPersistedState(latest)
                result = current
                return
            }
            guard Self.authSnapshotMatches(current, snapshot) else { return }
            latest.accounts[index].idToken = tokens.idToken
            latest.accounts[index].accessToken = tokens.accessToken
            latest.accounts[index].refreshToken = tokens.refreshToken
            latest.accounts[index].credentialAccountID = credentialAccountID
            latest.accounts[index].needsLogin = false
            latest.accounts[index].authGeneration = UUID()
            do {
                let raw = try JSONEncoder.codex.encode(latest)
                try persistAtomically(raw)
                adoptPersistedState(latest)
                drainingAliases.remove(latest.accounts[index].alias)
                drainingObservedAt.removeValue(forKey: latest.accounts[index].alias)
                result = latest.accounts[index]
            } catch {
                result = nil
            }
        }
        return locked ? result : nil
    }

    public func updateUsage(_ alias: String, windows: [UsageWindow]) {
        guard let i = index(alias) else { return }
        // wham/usage always reports at least one window for an entitled account; a transient
        // empty response must not wipe a real reading off the display.
        if windows.isEmpty, !data.accounts[i].usage.isEmpty { return }
        let previousWindows = data.accounts[i].usage
        let previouslyCapped = data.accounts[i].isUsageLimitReached
        let mergedWindows = Self.mergeUsageWindows(previous: previousWindows, current: windows, now: clock())
        let resetLabels = Self.usageResetOrDecreaseLabels(previous: previousWindows, current: mergedWindows)
        if !resetLabels.isEmpty {
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
            data.accounts[i].usageHistory = (data.accounts[i].usageHistory ?? []).filter {
                !resetLabels.contains($0.label)
            }
        }
        data.accounts[i].usage = mergedWindows
        appendHistorySamples(at: i, windows: windows)
        let nowCapped = data.accounts[i].isUsageLimitReached
        var stickyCleared = false
        if !previouslyCapped,
           nowCapped,
           stickyAliasRuntime == alias,
           !stickyUsageLimitOverrideRuntime {
            stickyCleared = clearStickyIfNeeded(alias)
        }
        // Fresh usage reporting headroom supersedes a recorded cooldown: a limit hit before
        // an early reset (or lifted upstream) must not park the account until the stale
        // resets_at. A limit that still holds re-establishes its cooldown on the next 429.
        if !windows.isEmpty, windows.allSatisfy({ $0.usedPercent < 100 }),
           !data.accounts[i].disabledUntil.isEmpty {
            data.accounts[i].disabledUntil = [:]
        }
        persist(preservingStickyAlias: !stickyCleared)
    }

    /// Appends fresh window readings to the burn-rate history ring (newest last).
    private func appendHistorySamples(at i: Int, windows: [UsageWindow]) {
        let capturedAt = clock()
        let samples = windows.map {
            WindowSample(
                capturedAt: capturedAt,
                label: $0.label,
                usedPercent: $0.usedPercent,
                resetAt: $0.resetAt
            )
        }
        var history = data.accounts[i].usageHistory ?? []
        history.append(contentsOf: samples)
        if history.count > Self.historyCap {
            history.removeFirst(history.count - Self.historyCap)
        }
        data.accounts[i].usageHistory = history
    }

    /// Folds one completed proxied response into the account's lifetime token totals.
    public func updateUsageStats(
        _ alias: String,
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        cacheWriteInputTokens: Int = 0,
        outputTokens: Int,
        cachedInputPresence: TokenFieldPresence = .present,
        cacheWriteInputPresence: TokenFieldPresence? = nil
    ) {
        guard let i = index(alias) else { return }
        var stats = data.accounts[i].usageStats ?? UsageStats()
        stats.accumulate(
            model: model,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            cacheWriteInputTokens: cacheWriteInputTokens,
            outputTokens: outputTokens,
            cachedInputPresence: cachedInputPresence,
            cacheWriteInputPresence: cacheWriteInputPresence
        )
        data.accounts[i].usageStats = stats
        usageStatsDirty = true
        guard usageFlushTask == nil else { return }
        usageFlushTask = Task { [persistDelay] in
            try? await Task.sleep(for: persistDelay)
            guard !Task.isCancelled else { return }
            self.flushPendingUsage()
        }
    }

    public func flushPendingUsage() {
        usageFlushTask?.cancel()
        usageFlushTask = nil
        guard usageStatsDirty else { return }
        persist()
    }

    /// Stamps when CodexSwap itself last routed traffic on this account (drain attribution).
    public func markServed(_ alias: String, date: Date = Date()) {
        guard let i = index(alias) else { return }
        data.accounts[i].lastServedByUs = date
        persist()
    }

    public func setDrainingAliases(_ aliases: Set<String>) {
        drainingAliases = aliases
        if aliases.isEmpty {
            drainingObservedAt.removeAll()
            drainingHoldAlias = nil
            return
        }
        if drainingHoldAlias == nil {
            drainingHoldAlias = data.activeAlias.flatMap { aliases.contains($0) ? $0 : nil }
                ?? aliases.sorted().first
        }
        let observedAt = clock()
        drainingObservedAt = Dictionary(uniqueKeysWithValues: aliases.map { alias in
            (alias, drainingObservedAt[alias] ?? observedAt)
        })
    }

    public func currentDrainingAliases() -> Set<String> { drainingAliases }

    /// Merges assessments from one usage poll into the runtime-only drain state.
    /// Aliases omitted from a restricted poll remain observed until expiry.
    public func mergeDrainingAssessments(
        _ assessments: [DrainAssessment],
        assessedAt: Date = Date(),
        lookbackSeconds: TimeInterval = SmartSwitchPolicy.lookbackSeconds
    ) {
        for assessment in assessments {
            guard let account = account(assessment.alias), !account.isArchived else {
                drainingAliases.remove(assessment.alias)
                drainingObservedAt.removeValue(forKey: assessment.alias)
                continue
            }
            if assessment.isDraining {
                drainingAliases.insert(assessment.alias)
                drainingObservedAt[assessment.alias] = assessedAt
                if drainingHoldAlias == nil {
                    drainingHoldAlias = assessment.alias
                }
            } else {
                drainingAliases.remove(assessment.alias)
                drainingObservedAt.removeValue(forKey: assessment.alias)
            }
        }
        expireDrainingObservations(now: assessedAt, lookbackSeconds: lookbackSeconds)
    }

    public func expireDrainingObservations(
        now: Date = Date(),
        lookbackSeconds: TimeInterval = SmartSwitchPolicy.lookbackSeconds
    ) {
        let expired = drainingObservedAt.compactMap { alias, observedAt -> String? in
            now.timeIntervalSince(observedAt) >= lookbackSeconds ? alias : nil
        }
        for alias in expired {
            drainingObservedAt.removeValue(forKey: alias)
            drainingAliases.remove(alias)
        }
    }

    public func clearDrainingObservation(_ alias: String) {
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)
    }

    private static func usageResetOrDecreaseLabels(previous: [UsageWindow], current: [UsageWindow]) -> Set<String> {
        var oldByLabel: [String: UsageWindow] = [:]
        for window in previous { oldByLabel[window.label] = window }
        let currentLabels = Set(current.map(\.label))
        var changed = Set(previous.filter { !currentLabels.contains($0.label) }.map(\.label))
        for window in current {
            guard let old = oldByLabel[window.label] else { continue }
            if old.resetAt != window.resetAt || window.usedPercent < old.usedPercent {
                changed.insert(window.label)
            }
        }
        return changed
    }

    private static func mergeUsageWindows(previous: [UsageWindow], current: [UsageWindow], now: Date) -> [UsageWindow] {
        let normalizedPrevious = stableUsageWindows(previous)
        guard !current.isEmpty else { return normalizedPrevious }
        let normalizedCurrent = stableUsageWindows(current)
        let currentKeys = Set(normalizedCurrent.map(usageWindowIdentity))
        let retained = normalizedPrevious.filter {
            !currentKeys.contains(usageWindowIdentity($0)) && ($0.resetAt.map { $0 > now } ?? true)
        }
        return normalizedCurrent + retained
    }

    private static func usageWindowIdentity(_ window: UsageWindow) -> String {
        let normalized = normalizedUsageLabel(window.label)
        if window.windowSeconds == 18_000 || normalized == "5h" {
            return "5h"
        }
        if window.windowSeconds == 604_800 || normalized == "weekly" {
            return "weekly"
        }
        return window.windowSeconds > 0 ? "seconds:\(window.windowSeconds)" : "label:\(normalized)"
    }

    private static func normalizedUsageLabel(_ label: String) -> String {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "5-hour", "5 hour": return "5h"
        case "7d", "7-day", "7 day": return "weekly"
        default: return normalized
        }
    }

    private static func usageHistoryIdentity(_ sample: WindowSample) -> String {
        // AccountStore persists dates through JSONEncoder.iso8601, which omits
        // fractional seconds. Use the same second-precision representation for
        // event identity so an exact in-memory timestamp and its decoded
        // on-disk baseline still match during a later stale-writer merge.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let canonicalCapturedAt = formatter.string(from: sample.capturedAt)
        return "\(canonicalCapturedAt)|\(normalizedUsageLabel(sample.label))"
    }

    /// Applies a complete ranking (top first) to the active roster, or a complete ranking of
    /// all routing-enabled active accounts (preserving paused active accounts below them in
    /// their existing priority-sorted order). Archived accounts stay outside this rank sequence.
    public func applyRanking(_ orderedAliases: [String]) {
        refreshExternalStateIfNeeded()
        guard !orderedAliases.isEmpty else { return }
        let uniqueOrdered = Set(orderedAliases)
        guard uniqueOrdered.count == orderedAliases.count else { return }

        let activeAccounts = data.accounts.filter { !$0.isArchived }
        let activeAliases = Set(activeAccounts.map(\.alias))
        let enabledAliases = Set(activeAccounts.filter(\.routingEnabled).map(\.alias))

        let resolvedOrder: [String]
        if uniqueOrdered == activeAliases {
            resolvedOrder = orderedAliases
        } else if !enabledAliases.isEmpty && uniqueOrdered == enabledAliases {
            let pausedAliases = activeAccounts
                .filter { !$0.routingEnabled }
                .sorted { lhs, rhs in
                    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                    let cmp = lhs.alias.localizedCaseInsensitiveCompare(rhs.alias)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.alias < rhs.alias
                }
                .map(\.alias)
            resolvedOrder = orderedAliases + pausedAliases
        } else {
            return
        }

        let count = resolvedOrder.count
        for (position, alias) in resolvedOrder.enumerated() {
            if let i = index(alias) {
                data.accounts[i].priority = count - position
            }
        }
        persist(preservingRanking: false)
    }

    /// Moves an active account within the priority-sorted ranking and renumbers every rank
    /// densely so the change is always visible. `toIndex` is a position where 0 is top.
    public func reorderAccount(_ alias: String, toIndex target: Int) {
        refreshExternalStateIfNeeded()
        let ranked = data.accounts
            .filter { !$0.isArchived }
            .sorted { Self.selectionOrder($0, $1, strategy: .priority) }
        guard ranked.count > 1, let from = ranked.firstIndex(where: { $0.alias == alias }) else { return }
        let to = min(max(target, 0), ranked.count - 1)
        guard from != to else { return }
        var reordered = ranked
        let moved = reordered.remove(at: from)
        reordered.insert(moved, at: to)
        // Write back dense ranks by alias so data.accounts ordering itself is untouched.
        let count = reordered.count
        for (position, entry) in reordered.enumerated() {
            if let i = index(entry.alias) {
                data.accounts[i].priority = count - position
            }
        }
        persist(preservingRanking: false)
    }

    public func setPriority(_ alias: String, priority: Int) {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return }
        // Legacy numeric setter: keep the value in a sane range, then renumber so the
        // ranking stays dense and every rank change stays visible.
        data.accounts[i].priority = max(0, priority)
        renumberRanks()
        persist(preservingRanking: false)
    }

    /// Rewrites active priorities to dense ordinals (N…1), leaving archived records out of
    /// the visible ranking sequence.
    nonisolated private static func renumberRanks(_ data: inout StoreData) {
        let ranked = data.accounts
            .filter { !$0.isArchived }
            .sorted { selectionOrder($0, $1, strategy: .priority) }
        let count = ranked.count
        guard count > 0 else { return }
        var newPriorities: [String: Int] = [:]
        for (position, entry) in ranked.enumerated() {
            newPriorities[entry.alias] = count - position
        }
        for i in data.accounts.indices where !data.accounts[i].isArchived {
            data.accounts[i].priority = newPriorities[data.accounts[i].alias] ?? data.accounts[i].priority
        }
    }

    private func renumberRanks() {
        Self.renumberRanks(&data)
    }

    @discardableResult
    func remove(_ alias: String) -> UUID? {
        let removedAccounts = data.accounts.filter { $0.alias == alias }
        // A stale actor may attempt to remove an alias that another process
        // added after this actor's snapshot. Treat that operation as a true
        // no-op: emitting a clearing intent here could erase the newer active
        // selection even though this actor removed no row of its own.
        guard !removedAccounts.isEmpty else { return nil }
        let removedTelemetryID = removedAccounts.first?.telemetryID
        data.accounts.removeAll { $0.alias == alias }
        if data.activeAlias == alias { data.activeAlias = nil }
        clearRuntimeHolds(alias)
        drainingAliases.remove(alias)
        drainingObservedAt.removeValue(forKey: alias)
        renumberRanks()
        persist(preservingRanking: false, preservingStickyAlias: false, clearingActiveAliases: [alias])
        return removedTelemetryID
    }

    @discardableResult
    func removeWithTelemetryAtomically(
        _ alias: String,
        expectedTelemetryID: UUID,
        expectedAccountID: String,
        expectedCredentialSource: AccountCredentialSource?
    ) -> AccountRemovalWriteResult {
        var result: AccountRemovalWriteResult = .persistenceFailed
        let didLock = Self.withStoreLock(url) {
            guard var latest = Self.loadFrom(url),
                  let account = latest.accounts.first(where: { $0.alias == alias }) else {
                result = .accountNotFound
                return
            }
            guard account.telemetryID == expectedTelemetryID,
                  account.accountID == expectedAccountID,
                  account.credentialSource == expectedCredentialSource else {
                result = .accountChanged
                return
            }
            latest.accounts.removeAll { $0.alias == alias }
            if latest.activeAlias == alias { latest.activeAlias = nil }
            if latest.stickyAlias == alias {
                latest.stickyAlias = nil
                latest.stickyUsageLimitOverride = false
            }
            Self.renumberRanks(&latest)
            guard let previousRaw = try? JSONEncoder.codex.encode(Self.loadFrom(url) ?? data),
                  let raw = try? JSONEncoder.codex.encode(latest) else {
                result = .persistenceFailed
                return
            }
            do {
                try persistAtomically(raw)
            } catch {
                do {
                    try Self.persistUnlockedThrowing(previousRaw, to: url)
                    guard (try? Data(contentsOf: url)) == previousRaw else {
                        throw AccountStorePersistenceError.verificationFailed
                    }
                } catch {
                    Self.recordPersistenceFailure()
                }
                result = .persistenceFailed
                return
            }
            adoptPersistedState(latest)
            clearRuntimeHolds(alias)
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
            result = .removed(AccountRemovalResult(
                removedAliases: [account.alias],
                removedTelemetryIDs: [account.telemetryID]
            ))
        }
        return didLock ? result : .persistenceFailed
    }

    /// Drop CodexBar-managed accounts whose accountID is no longer in CodexBar's roster.
    /// Non-managed accounts (e.g. imported from live auth.json) are left untouched.
    @discardableResult
    public func reconcileManaged(present: Set<String>) -> [String] {
        reconcileManagedWithTelemetry(present: present).removedAliases
    }

    /// Reconcile CodexBar's managed roster while returning stable telemetry IDs for a
    /// subsequent scoped purge. Non-managed accounts are intentionally left untouched.
    @discardableResult
    public func reconcileManagedWithTelemetry(present: Set<String>) -> AccountRemovalResult {
        refreshExternalStateIfNeeded()
        let removedAccounts = data.accounts.filter {
            $0.managedHomePath != nil && !present.contains($0.accountID)
        }
        guard !removedAccounts.isEmpty else { return AccountRemovalResult() }
        let removed = Set(removedAccounts.map(\.alias))
        data.accounts.removeAll { removed.contains($0.alias) }
        if let active = data.activeAlias, removed.contains(active) { data.activeAlias = nil }
        let removedStickyAlias = (stickyAliasRuntime.map { removed.contains($0) } ?? false)
            || (data.stickyAlias.map { removed.contains($0) } ?? false)
        if removedStickyAlias {
            self.stickyAliasRuntime = nil
            self.stickyUsageLimitOverrideRuntime = false
            data.stickyAlias = nil
            data.stickyUsageLimitOverride = false
        }
        if let drainingHoldAlias, removed.contains(drainingHoldAlias) { self.drainingHoldAlias = nil }
        for alias in removed { lunaRejectedUntil.removeValue(forKey: alias) }
        drainingAliases.subtract(removed)
        for alias in removed { drainingObservedAt.removeValue(forKey: alias) }
        renumberRanks()
        persist(preservingRanking: false, preservingStickyAlias: false, clearingActiveAliases: removed)
        return AccountRemovalResult(
            removedAliases: removedAccounts.map(\.alias),
            removedTelemetryIDs: removedAccounts.map(\.telemetryID)
        )
    }

    /// Insert or update an account keyed by accountID (falling back to alias). Preserves priority on update.
    @discardableResult
    public func upsert(_ account: Account) -> Account {
        upsert(account, acceptingManagedSource: false)
    }

    @discardableResult
    func reconcileManagedAccount(
        _ account: Account,
        presentAccountIDs: Set<String>? = nil
    ) -> Account {
        let source = AuthenticationRecovery.source(for: account)
        let valid = source?.kind == .managedHome
            && !account.accountID.isEmpty && !account.refreshToken.isEmpty
            && account.credentialAccountID != nil
            && JWT.identity(fromAccessToken: account.accessToken).accountID == account.credentialAccountID
            && (JWT.expiry(account.accessToken) ?? .distantPast) > clock()
        return upsert(
            account,
            acceptingManagedSource: valid,
            presentManagedAccountIDs: presentAccountIDs
        )
    }

    private func upsert(
        _ account: Account,
        acceptingManagedSource: Bool,
        presentManagedAccountIDs: Set<String>? = nil
    ) -> Account {
        refreshExternalStateIfNeeded()
        var account = account
        if let source = account.credentialSource, source.kind == .managedHome {
            account.managedHomePath = source.path
        } else if account.credentialSource?.kind == .nativeAuth,
                  let authURL = StandaloneAccountRemoval.verifiedLegacyAuthURL(
                      account,
                      supportDirectory: url.deletingLastPathComponent()
                  ) {
            account.credentialSource = AccountCredentialSource(
                kind: .standaloneHome,
                path: authURL.path
            )
        }
        account.priority = AccountPriority.normalize(account.priority)
        let matchingAccountID: Int? = {
            guard !account.accountID.isEmpty else { return nil }
            let candidates = data.accounts.indices.filter {
                !data.accounts[$0].accountID.isEmpty
                    && data.accounts[$0].accountID == account.accountID
                    && !Self.accountsConflict(data.accounts[$0], account)
            }
            if !account.userID.isEmpty,
               let userMatch = candidates.first(where: { data.accounts[$0].userID == account.userID }) {
                return userMatch
            }
            if !account.email.isEmpty,
               let emailMatch = candidates.first(where: {
                   data.accounts[$0].email.caseInsensitiveCompare(account.email) == .orderedSame
               }) {
                return emailMatch
            }
            if let aliasMatch = candidates.first(where: { data.accounts[$0].alias == account.alias }) {
                return aliasMatch
            }
            return candidates.count == 1 ? candidates[0] : nil
        }()
        let matchingRetiredManagedSource: Int? = {
            guard acceptingManagedSource,
                  let presentManagedAccountIDs,
                  let incomingSource = Self.credentialSource(for: account),
                  incomingSource.kind == .managedHome else { return nil }
            return data.accounts.firstIndex {
                $0.alias == account.alias
                    && Self.credentialSource(for: $0) == incomingSource
                    && !presentManagedAccountIDs.contains($0.accountID)
            }
        }()
        let matchingAlias = data.accounts.firstIndex { $0.alias == account.alias }
        let matchingCredentialOwner: Int? = {
            guard let incomingSource = Self.credentialSource(for: account),
                  incomingSource.kind == .standaloneHome || incomingSource.kind == .managedHome,
                  let credentialAccountID = account.credentialAccountID,
                  !credentialAccountID.isEmpty else { return nil }
            let candidates = data.accounts.indices.filter {
                data.accounts[$0].accountID != account.accountID
                    && data.accounts[$0].credentialAccountID == credentialAccountID
                    && !Self.accountsConflict(data.accounts[$0], account)
            }
            if !account.userID.isEmpty,
               let userMatch = candidates.first(where: { data.accounts[$0].userID == account.userID }) {
                return userMatch
            }
            if !account.email.isEmpty,
               let emailMatch = candidates.first(where: {
                   data.accounts[$0].email.caseInsensitiveCompare(account.email) == .orderedSame
               }) {
                return emailMatch
            }
            if let aliasMatch = candidates.first(where: { data.accounts[$0].alias == account.alias }) {
                return aliasMatch
            }
            return candidates.count == 1 && (account.alias == data.accounts[candidates[0]].alias || (account.email.isEmpty && account.userID.isEmpty)) ? candidates[0] : nil
        }()
        let matchingIndex = matchingAccountID ?? matchingRetiredManagedSource ?? matchingCredentialOwner ?? matchingAlias.flatMap { index in
            guard account.accountID.isEmpty || data.accounts[index].accountID.isEmpty else { return nil }
            return index
        }
        if let i = matchingIndex {
            let existing = data.accounts[i]
            let matchedByCredentialOwner = matchingCredentialOwner == i
            let migratingManagedWorkspaceIdentity = acceptingManagedSource
                && matchingRetiredManagedSource == i
                && !existing.accountID.isEmpty
                && !account.accountID.isEmpty
                && existing.accountID != account.accountID
            var merged = account
            merged.priority = existing.priority
            merged.alias = existing.alias
            if merged.userID.isEmpty { merged.userID = existing.userID }
            if merged.email.isEmpty { merged.email = existing.email }
            merged.routingEnabled = existing.routingEnabled
            merged.archivedAt = existing.archivedAt
            merged.routingPausedAt = existing.routingPausedAt
            merged.telemetryID = existing.telemetryID == Account.missingTelemetryID
                ? UUID()
                : existing.telemetryID
            // Usage limits are user-owned control-plane state. CodexBar/import
            // snapshots do not carry this field and must never reset a cap.
            merged.usageLimitSettings = existing.usageLimitSettings
            if !migratingManagedWorkspaceIdentity {
                merged.disabledUntil = existing.disabledUntil
                merged.lastUsedAt = existing.lastUsedAt
            }
            merged.credentialAccountID = account.credentialAccountID ?? existing.credentialAccountID
            let existingSource = Self.credentialSource(for: existing)
            let incomingSource = Self.credentialSource(for: account)
            let replacingManagedSource = acceptingManagedSource
                && existing.accountID == account.accountID
                && existingSource?.kind == .managedHome
                && incomingSource?.kind == .managedHome
                && existingSource != incomingSource
            let incomingMayReplaceOwner = replacingManagedSource || Self.incomingSourceMayReplaceOwner(
                existing: existing,
                incoming: account,
                acceptingManagedSource: acceptingManagedSource,
                supportDirectory: url.deletingLastPathComponent(),
                now: clock()
            )
            if !existing.accountID.isEmpty,
               (matchedByCredentialOwner && incomingSource?.kind == .standaloneHome || !incomingMayReplaceOwner) {
                merged.accountID = existing.accountID
            }
            if incomingMayReplaceOwner {
                merged.managedHomePath = incomingSource?.kind == .managedHome ? incomingSource?.path : nil
                merged.credentialSource = incomingSource
            } else {
                merged.managedHomePath = existing.managedHomePath
                merged.credentialSource = existing.credentialSource
            }
            // needsLogin is runtime overlay state, not import data: the periodic CodexBar
            // sync upserts every account, and imports always carry false, so copying the
            // incoming value here silently re-arms a logged-out account every poll cycle.
            merged.needsLogin = migratingManagedWorkspaceIdentity || existing.needsLogin
            // Imported records never carry usage; the periodic CodexBar sync upserts every
            // account, so dropping the stored windows here blanks the display (and the
            // banked-window gate's input) for up to a poll interval each minute.
            if migratingManagedWorkspaceIdentity {
                merged.disabledUntil = [:]
                merged.lastUsedAt = nil
                merged.usage = []
                merged.usageStats = nil
                merged.usageHistory = nil
                merged.lastServedByUs = nil
            } else {
                if merged.usage.isEmpty { merged.usage = existing.usage }
                // Same preservation for locally observed telemetry: imports never carry it.
                if merged.usageStats == nil { merged.usageStats = existing.usageStats }
                if (merged.usageHistory ?? []).isEmpty { merged.usageHistory = existing.usageHistory }
                if merged.lastServedByUs == nil { merged.lastServedByUs = existing.lastServedByUs }
            }
            // Keep whichever token bundle expires later so a stale on-disk copy never
            // clobbers a fresher one, independent of import order.
            let existingExp = JWT.expiry(existing.accessToken) ?? .distantPast
            let incomingExp = JWT.expiry(account.accessToken) ?? .distantPast
            let existingPriority = Self.credentialSourcePriority(
                existing,
                supportDirectory: url.deletingLastPathComponent(),
                now: clock()
            )
            let incomingPriority = Self.credentialSourcePriority(
                account,
                supportDirectory: url.deletingLastPathComponent(),
                now: clock()
            )
            let shouldAdoptIncomingCredentials = incomingMayReplaceOwner
                && (incomingPriority > existingPriority || replacingManagedSource || existingExp <= incomingExp)
            if !shouldAdoptIncomingCredentials {
                merged.accessToken = existing.accessToken
                merged.refreshToken = existing.refreshToken
                merged.idToken = existing.idToken
                merged.credentialAccountID = existing.credentialAccountID
                merged.managedHomePath = existing.managedHomePath
                merged.credentialSource = existing.credentialSource
            }
            merged.authGeneration = existing.authGeneration
            if merged.accessToken != existing.accessToken
                || merged.refreshToken != existing.refreshToken
                || merged.idToken != existing.idToken
                || merged.credentialAccountID != existing.credentialAccountID
                || merged.accountID != existing.accountID
                || merged.managedHomePath != existing.managedHomePath
                || merged.credentialSource != existing.credentialSource
                || merged.needsLogin != existing.needsLogin {
                merged.authGeneration = UUID()
            }
            if migratingManagedWorkspaceIdentity {
                drainingAliases.remove(merged.alias)
                drainingObservedAt.removeValue(forKey: merged.alias)
                if drainingHoldAlias == merged.alias { drainingHoldAlias = nil }
            }
            let usageResetLabels = Self.usageResetOrDecreaseLabels(
                previous: data.accounts[i].usage,
                current: merged.usage
            )
            data.accounts[i] = merged
            if !migratingManagedWorkspaceIdentity && !usageResetLabels.isEmpty {
                drainingAliases.remove(merged.alias)
                drainingObservedAt.removeValue(forKey: merged.alias)
                data.accounts[i].usageHistory = (data.accounts[i].usageHistory ?? []).filter {
                    !usageResetLabels.contains($0.label)
                }
            }
            if data.accounts[i].routingPausedAt == nil,
               data.accounts[i].archivedAt == nil,
               !data.accounts[i].routingEnabled {
                data.accounts[i].routingPausedAt = clock()
            }
            persist()
            return data.accounts[i]
        }
        if matchingAlias != nil {
            let baseAlias = account.alias
            var candidate = "\(baseAlias)-2"
            var suffixIndex = 3
            while data.accounts.contains(where: { $0.alias == candidate }) {
                candidate = "\(baseAlias)-\(suffixIndex)"
                suffixIndex += 1
            }
            account.alias = candidate
        }
        if account.telemetryID == Account.missingTelemetryID {
            account.telemetryID = UUID()
        }
        if account.routingPausedAt == nil, account.archivedAt == nil, !account.routingEnabled {
            account.routingPausedAt = clock()
        }
        data.accounts.append(account)
        // Newcomers enter at the BOTTOM of the ranking: their raw priority comes from an
        // incompatible scale (legacy 0–10, CodexBar rosters), so comparing it against the
        // dense ranks would scramble ordering. Rank changes belong to the ranking editor.
        let minimumRank = data.accounts.filter { !$0.isArchived }.map(\.priority).min() ?? 2
        if let i = index(account.alias) {
            data.accounts[i].priority = minimumRank - 1
        }
        renumberRanks()
        persist(preservingRanking: false)
        guard let stored = index(account.alias) else { return account }
        return data.accounts[stored]
    }

    public func expireCooldowns(now: Date = Date()) -> [Account] {
        refreshExternalStateIfNeeded()
        var reset: [Account] = []
        for i in data.accounts.indices {
            let before = data.accounts[i].disabledUntil.count
            data.accounts[i].disabledUntil = data.accounts[i].disabledUntil.filter { $0.value > now }
            if data.accounts[i].disabledUntil.count != before { reset.append(data.accounts[i]) }
        }
        if !reset.isEmpty { persist() }
        return reset
    }

    public func setRoutingEnabled(_ alias: String, enabled: Bool, now: Date? = nil) {
        refreshExternalStateIfNeeded()
        guard let i = index(alias) else { return }
        if data.accounts[i].isArchived, enabled { return }
        let wasEnabled = data.accounts[i].routingEnabled
        let previousPausedAt = data.accounts[i].routingPausedAt
        data.accounts[i].routingEnabled = enabled
        if enabled {
            data.accounts[i].routingPausedAt = nil
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
        } else if wasEnabled {
            data.accounts[i].routingPausedAt = now ?? clock()
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
        } else if data.accounts[i].routingPausedAt == nil {
            data.accounts[i].routingPausedAt = now ?? clock()
            drainingAliases.remove(alias)
            drainingObservedAt.removeValue(forKey: alias)
        }
        if !enabled, data.activeAlias == alias { data.activeAlias = nil }
        if !enabled { clearRuntimeHolds(alias) }
        if wasEnabled != data.accounts[i].routingEnabled || previousPausedAt != data.accounts[i].routingPausedAt {
            advanceAuthGeneration(at: i)
        }
        // Disabling an account also clears a local active selection. Keep that
        // intent when it does not conflict with a newer active-alias change;
        // enabling leaves the latest active selection untouched.
        persist(preservingActiveAlias: enabled, preservingStickyAlias: enabled)
    }
}

extension JSONDecoder {
    static var codex: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
extension JSONEncoder {
    static var codex: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }
}
