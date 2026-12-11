import AppKit
import CryptoKit
import SwiftUI
import SwapKit

/// One recovery step matched to the Providers failure mode.
enum ProvidersRecoveryAction: Equatable {
    case restartGateway
    case openGatewaySettings

    var title: String {
        switch self {
        case .restartGateway: "Restart Gateway"
        case .openGatewaySettings: "Open Gateway Settings…"
        }
    }
}

/// NSMenuItem holds its target weakly; the item's representedObject keeps this alive.
@MainActor
final class ClosureMenuTarget: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke(_ sender: Any?) { handler() }
}

struct EmbeddedMenuRosterPolicy: Equatable {
    let isEnabled: Bool
    let caption: String
    let disabledReason: String?
}

enum GatewayActiveAccountSource: Equatable, Sendable {
    case pinned
    case lastRouted
    case nextInRotation
}

struct GatewayActiveAccountSelection: Equatable, Sendable {
    /// Codex roster alias, or the gateway `memberKey` (`stableGroupKey`) for other providers.
    let alias: String?
    let source: GatewayActiveAccountSource?

    var menuSelectionLabel: String {
        switch source {
        case .pinned: "Pinned"
        case .lastRouted: "Currently in use"
        case .nextInRotation: "Next in rotation"
        case nil: "Unpinned"
        }
    }
}

/// Tracks which embedded-gateway account each provider is currently using (or will route to next)
/// so menu-bar rows and Settings cards highlight the active account even when unpinned.
struct GatewayActiveAccountTracker: Sendable {
    private static let codexProviderID = "codex"

    /// Last observed success counter per normalized provider, then gateway account id
    /// (ids are only unique within a provider).
    private var previousSuccessCounts: [String: [String: Int]] = [:]
    private var hasBaseline = false
    private(set) var lastDeltaGatewayIDByProvider: [String: String] = [:]
    private var lastObservedPinnedAlias: String?
    private var lastObservedPinnedMemberByProvider: [String: String] = [:]

    /// Codex account id with the freshest live success delta.
    var lastDeltaGatewayID: String? { lastDeltaGatewayIDByProvider[Self.codexProviderID] }

    mutating func observeGatewaySnapshot(_ snapshot: GatewaySnapshot) {
        guard snapshot.status == .reachable else {
            previousSuccessCounts.removeAll()
            hasBaseline = false
            lastDeltaGatewayIDByProvider.removeAll()
            return
        }
        let accountsByProvider = Dictionary(grouping: snapshot.accounts) {
            GatewayMenuPresentation.normalizeProviderID($0.provider)
        }
        var currentCounts: [String: [String: Int]] = [:]
        for (provider, accounts) in accountsByProvider {
            var counts: [String: Int] = [:]
            counts.reserveCapacity(accounts.count)
            for account in accounts {
                counts[account.id] = max(0, account.success ?? 0)
            }
            currentCounts[provider] = counts
        }
        if hasBaseline {
            for (provider, accounts) in accountsByProvider {
                observeDelta(
                    provider: provider,
                    accounts: accounts,
                    currentCounts: currentCounts[provider] ?? [:],
                    previousCounts: previousSuccessCounts[provider] ?? [:]
                )
            }
            for provider in lastDeltaGatewayIDByProvider.keys where accountsByProvider[provider] == nil {
                lastDeltaGatewayIDByProvider[provider] = nil
            }
        }
        previousSuccessCounts = currentCounts
        hasBaseline = true
    }

    private mutating func observeDelta(
        provider: String,
        accounts: [GatewayAccount],
        currentCounts: [String: Int],
        previousCounts: [String: Int]
    ) {
        let gatewayRestarted = currentCounts.contains { id, count in
            guard let previous = previousCounts[id] else { return false }
            return count < previous
        }
        if gatewayRestarted {
            lastDeltaGatewayIDByProvider[provider] = nil
        } else {
            var bestDelta: (account: GatewayAccount, delta: Int)?
            for account in accounts where account.disabled != true {
                let current = currentCounts[account.id] ?? 0
                let previous = previousCounts[account.id] ?? 0
                let delta = current - previous
                guard delta > 0 else { continue }
                if let existing = bestDelta {
                    let existingPriority = existing.account.priority ?? 0
                    let candidatePriority = account.priority ?? 0
                    if delta > existing.delta
                        || (delta == existing.delta && candidatePriority > existingPriority)
                        || (delta == existing.delta && candidatePriority == existingPriority && account.id < existing.account.id) {
                        bestDelta = (account, delta)
                    }
                } else {
                    bestDelta = (account, delta)
                }
            }
            if let winner = bestDelta {
                lastDeltaGatewayIDByProvider[provider] = winner.account.id
            }
        }
        if let activeID = lastDeltaGatewayIDByProvider[provider],
           !accounts.contains(where: { $0.id == activeID && $0.disabled != true }) {
            lastDeltaGatewayIDByProvider[provider] = nil
        }
    }

    mutating func notePinnedAlias(_ pinnedAlias: String?) {
        guard pinnedAlias != lastObservedPinnedAlias else { return }
        lastObservedPinnedAlias = pinnedAlias
        if pinnedAlias != nil {
            lastDeltaGatewayIDByProvider[Self.codexProviderID] = nil
        }
    }

    /// Non-Codex counterpart of `notePinnedAlias`: a new pin wins over a stale live delta.
    mutating func notePinnedMember(_ memberKey: String?, forProvider providerID: String) {
        let provider = GatewayMenuPresentation.normalizeProviderID(providerID)
        guard memberKey != lastObservedPinnedMemberByProvider[provider] else { return }
        lastObservedPinnedMemberByProvider[provider] = memberKey
        if memberKey != nil {
            lastDeltaGatewayIDByProvider[provider] = nil
        }
    }

    mutating func clearObservedActivity() {
        lastDeltaGatewayIDByProvider.removeAll()
    }

    /// Active account for one gateway provider. `alias` carries the winning `memberKey`
    /// (`stableGroupKey`); rotation order is descending priority, then ascending email.
    /// Mirrors `resolve`: a live delta reports the account actually serving (labelled `.pinned`
    /// only when it is the pin), then the pin, then recent activity, then the top eligible
    /// account. `ineligibleMemberKeys` (needs sign-in / exhausted) never wins pin, recent, or rotation.
    func resolveGateway(
        providerID: String,
        accounts: [GatewayAccount],
        pinnedMemberKey: String?,
        ineligibleMemberKeys: Set<String> = [],
        now: Date = Date()
    ) -> GatewayActiveAccountSelection {
        let provider = GatewayMenuPresentation.normalizeProviderID(providerID)
        let enabled = accounts.enumerated()
            .filter { $0.element.disabled != true && GatewayMenuPresentation.normalizeProviderID($0.element.provider) == provider }
            .sorted { lhs, rhs in
                let lhsPriority = lhs.element.priority ?? 0
                let rhsPriority = rhs.element.priority ?? 0
                if lhsPriority != rhsPriority { return lhsPriority > rhsPriority }
                let lhsEmail = (lhs.element.email ?? "").lowercased()
                let rhsEmail = (rhs.element.email ?? "").lowercased()
                if lhsEmail != rhsEmail { return lhsEmail < rhsEmail }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        let selection: (GatewayAccount) -> GatewayActiveAccountSelection = { account in
            GatewayActiveAccountSelection(
                alias: account.stableGroupKey,
                source: account.stableGroupKey == pinnedMemberKey ? .pinned : .lastRouted
            )
        }

        // 1. Fresh live request counter delta: the account the gateway is actually serving from.
        if let deltaID = lastDeltaGatewayIDByProvider[provider],
           let account = enabled.first(where: { $0.id == deltaID }) {
            return selection(account)
        }

        let eligible = enabled.filter { !ineligibleMemberKeys.contains($0.stableGroupKey) }
        guard !eligible.isEmpty else {
            return GatewayActiveAccountSelection(alias: nil, source: nil)
        }

        // 2. Explicit manual pin override, unless it needs sign-in or is exhausted.
        if let pinnedMemberKey, eligible.contains(where: { $0.stableGroupKey == pinnedMemberKey }) {
            return GatewayActiveAccountSelection(alias: pinnedMemberKey, source: .pinned)
        }

        // 3. Most recent gateway activity bucket (or cumulative success), Codex tie-breaks.
        var bestRecent: (account: GatewayAccount, bucketIndex: Int, bucketSuccess: Int, totalSuccess: Int, order: Int)?
        for (order, account) in eligible.enumerated() {
            let totalSuccess = max(0, account.success ?? 0)
            var newestBucketIndex = -1
            var newestBucketSuccess = 0
            for (index, bucket) in account.recentRequests.enumerated() {
                let success = max(0, bucket.success ?? 0)
                if success > 0 {
                    newestBucketIndex = index
                    newestBucketSuccess = success
                }
            }
            guard newestBucketIndex >= 0 || totalSuccess > 0 else { continue }
            let candidate = (account, newestBucketIndex, newestBucketSuccess, totalSuccess, order)
            if let existing = bestRecent {
                if candidate.1 > existing.bucketIndex
                    || (candidate.1 == existing.bucketIndex && candidate.2 > existing.bucketSuccess)
                    || (candidate.1 == existing.bucketIndex && candidate.2 == existing.bucketSuccess && candidate.3 > existing.totalSuccess)
                    || (candidate.1 == existing.bucketIndex && candidate.2 == existing.bucketSuccess && candidate.3 == existing.totalSuccess && candidate.4 < existing.order) {
                    bestRecent = candidate
                }
            } else {
                bestRecent = candidate
            }
        }
        if let winner = bestRecent {
            return selection(winner.account)
        }

        // 4. Idle fallback: the top eligible account the gateway will route to next.
        return GatewayActiveAccountSelection(alias: eligible[0].stableGroupKey, source: .nextInRotation)
    }

    func resolve(
        roster: [Account],
        gatewaySnapshot: GatewaySnapshot,
        pinnedAlias: String?,
        now: Date = Date()
    ) -> GatewayActiveAccountSelection {
        let enabledRoster = roster.filter { !$0.isArchived && $0.routingEnabled }
        guard !enabledRoster.isEmpty else {
            return GatewayActiveAccountSelection(alias: nil, source: nil)
        }

        let reachableAccounts = gatewaySnapshot.status == .reachable ? gatewaySnapshot.accounts : []
        var matchedByAlias: [String: GatewayAccount] = [:]
        var aliasByGatewayID: [String: String] = [:]
        if !reachableAccounts.isEmpty {
            for account in enabledRoster {
                if let matched = SettingsPresentation.matchGatewayAccount(for: account, in: reachableAccounts),
                   matched.disabled != true {
                    matchedByAlias[account.alias] = matched
                    aliasByGatewayID[matched.id] = account.alias
                }
            }
        }

        // 1. Fresh live request counter delta observed on the running gateway.
        if let deltaID = lastDeltaGatewayID,
           let alias = aliasByGatewayID[deltaID],
           let account = enabledRoster.first(where: { $0.alias == alias }),
           !account.needsLogin {
            return GatewayActiveAccountSelection(
                alias: alias,
                source: alias == pinnedAlias ? .pinned : .lastRouted
            )
        }

        // 2. Explicit manual pin override.
        if let pinnedAlias,
           enabledRoster.contains(where: { $0.alias == pinnedAlias }) {
            return GatewayActiveAccountSelection(alias: pinnedAlias, source: .pinned)
        }

        let isHealthyCandidate: (Account) -> Bool = { account in
            !account.needsLogin
                && account.cooldownUntil(now: now) == nil
                && !account.usage.contains(where: { $0.usedPercent >= 100 })
        }

        // 3. Most recent gateway activity bucket (or cumulative success) among healthy accounts.
        if !matchedByAlias.isEmpty {
            var bestRecent: (alias: String, bucketIndex: Int, bucketSuccess: Int, totalSuccess: Int, rosterIndex: Int)?
            for (rosterIndex, account) in enabledRoster.enumerated() where isHealthyCandidate(account) {
                guard let gw = matchedByAlias[account.alias] else { continue }
                let totalSuccess = max(0, gw.success ?? 0)
                var newestBucketIndex = -1
                var newestBucketSuccess = 0
                for (idx, bucket) in gw.recentRequests.enumerated() {
                    let s = max(0, bucket.success ?? 0)
                    if s > 0 {
                        newestBucketIndex = idx
                        newestBucketSuccess = s
                    }
                }
                guard newestBucketIndex >= 0 || totalSuccess > 0 else { continue }
                let candidate = (account.alias, newestBucketIndex, newestBucketSuccess, totalSuccess, rosterIndex)
                if let existing = bestRecent {
                    if candidate.1 > existing.bucketIndex
                        || (candidate.1 == existing.bucketIndex && candidate.2 > existing.bucketSuccess)
                        || (candidate.1 == existing.bucketIndex && candidate.2 == existing.bucketSuccess && candidate.3 > existing.totalSuccess)
                        || (candidate.1 == existing.bucketIndex && candidate.2 == existing.bucketSuccess && candidate.3 == existing.totalSuccess && candidate.4 < existing.rosterIndex) {
                        bestRecent = candidate
                    }
                } else {
                    bestRecent = candidate
                }
            }
            if let winner = bestRecent {
                return GatewayActiveAccountSelection(alias: winner.alias, source: .lastRouted)
            }
        }

        // 4. Idle fallback: highlight the top eligible account CLIProxyAPI will route to next.
        if let topHealthy = enabledRoster.first(where: isHealthyCandidate) {
            return GatewayActiveAccountSelection(alias: topHealthy.alias, source: .nextInRotation)
        }
        if let topAvailable = enabledRoster.first(where: { !$0.needsLogin && $0.cooldownUntil(now: now) == nil }) {
            return GatewayActiveAccountSelection(alias: topAvailable.alias, source: .nextInRotation)
        }
        return GatewayActiveAccountSelection(alias: enabledRoster[0].alias, source: .nextInRotation)
    }
}

struct MenuPinToggleGate: Equatable {
    private(set) var inFlight: Bool

    init(inFlight: Bool = false) {
        self.inFlight = inFlight
    }

    func canBegin(
        settingsLocked: Bool,
        gatewayReachable: Bool,
        accountOperationInFlight: Bool
    ) -> Bool {
        !inFlight && !settingsLocked && gatewayReachable && !accountOperationInFlight
    }

    mutating func tryBegin(
        settingsLocked: Bool,
        gatewayReachable: Bool,
        accountOperationInFlight: Bool
    ) -> Bool {
        guard canBegin(
            settingsLocked: settingsLocked,
            gatewayReachable: gatewayReachable,
            accountOperationInFlight: accountOperationInFlight
        ) else {
            return false
        }
        inFlight = true
        return true
    }

    mutating func finish() {
        inFlight = false
    }
}

struct RankingRequest: Equatable, Sendable {
    let orderedAliases: [String]
    let fromMenu: Bool
}

enum RankingEnqueueDecision: Equatable, Sendable {
    case rejected(shouldRevertMenu: Bool, alertMessage: String?)
    case startDrain(generation: UInt64)
    case coalesced
}

struct RankingRequestCoalescer: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var isRunning = false
    private(set) var pending: RankingRequest?

    mutating func enqueue(
        _ request: RankingRequest,
        gatewaySettingsLocked: Bool,
        gatewayLockReason: String?,
        gatewayReachable: Bool,
        accountOperationInFlight: Bool
    ) -> RankingEnqueueDecision {
        if gatewaySettingsLocked || !gatewayReachable || accountOperationInFlight {
            let message = request.fromMenu
                ? nil
                : (gatewayLockReason ?? "The embedded gateway isn’t ready to update rankings right now.")
            return .rejected(shouldRevertMenu: request.fromMenu, alertMessage: message)
        }
        pending = request
        if isRunning {
            return .coalesced
        }
        generation &+= 1
        isRunning = true
        return .startDrain(generation: generation)
    }

    mutating func nextRequest(generation expectedGeneration: UInt64) -> RankingRequest? {
        guard generation == expectedGeneration else { return nil }
        guard let next = pending else {
            isRunning = false
            return nil
        }
        pending = nil
        return next
    }

    mutating func finishDrain(generation expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        isRunning = false
        pending = nil
    }

    mutating func reset() {
        generation &+= 1
        isRunning = false
        pending = nil
    }
}

/// Handle for a tracked non-`@MainActor` engine mutation task.
struct TrackedEngineOperation: Sendable {
    let id: UUID
    let task: Task<String?, Never>
}

/// Outcome of draining in-flight engine mutation operations during quit.
enum TerminationDrainOutcome: Equatable, Sendable {
    case clean
    case timedOut
    case failed([String])
}

/// Tracks active non-`@MainActor` engine mutation operations (ranking and pin writes)
/// plus unreconciled recovery errors so quit can drain them without
/// main-thread deadlocks, fence conflicting mutations until authoritative reconciliation
/// succeeds, prevent ghost re-insertion by completion observers, and reject pre-start
/// spawns when cancelled.
@MainActor
final class EngineMutationLifecycleTracker {
    private var inFlightOps: [UUID: TrackedEngineOperation] = [:]
    private var pendingRecoveryErrorsByID: [UUID: String] = [:]
    private var pendingRecoveryOrder: [UUID] = []
    private var recoveryEpoch: UInt64 = 0
    private(set) var preparingToTerminate = false

    var hasInFlightOperation: Bool { !inFlightOps.isEmpty }
    var inFlightCount: Int { inFlightOps.count }
    var hasUnresolvedRecoveryErrors: Bool { !pendingRecoveryOrder.isEmpty }
    var unresolvedRecoveryErrors: [String] {
        var seen = Set<String>()
        var messages: [String] = []
        for id in pendingRecoveryOrder {
            if let message = pendingRecoveryErrorsByID[id], seen.insert(message).inserted {
                messages.append(message)
            }
        }
        return messages
    }

    /// Spawns a detached non-`@MainActor` engine mutation only if caller is not cancelled,
    /// termination is inactive, no prior tracked mutation is still settling,
    /// and no unreconciled recovery error is pending.
    func launch(
        isCallerCancelled: Bool = Task.isCancelled,
        operation: @escaping @Sendable () async -> String?
    ) -> TrackedEngineOperation? {
        guard !isCallerCancelled,
              !preparingToTerminate,
              inFlightOps.isEmpty,
              pendingRecoveryOrder.isEmpty else {
            return nil
        }
        let id = UUID()
        let task = Task.detached {
            await operation()
        }
        let tracked = TrackedEngineOperation(id: id, task: task)
        inFlightOps[id] = tracked
        Task { @MainActor [weak self] in
            let errorMessage = await task.value
            guard let self else { return }
            // Ownership check: only process completion if not already claimed by a drainer
            // or foreground caller, preventing ghost re-insertion into pending recovery state.
            guard self.inFlightOps.removeValue(forKey: id) != nil else { return }
            if let errorMessage, !errorMessage.isEmpty {
                self.recordRecoveryError(id: id, message: errorMessage)
            }
        }
        return tracked
    }

    /// Claims ownership of a finished tracked operation on `@MainActor`, preventing the
    /// background completion observer or a late cancelled wrapper from re-inserting an
    /// already claimed or reconciled error.
    func claimFinishedOperation(_ operation: TrackedEngineOperation, errorMessage: String?) {
        guard inFlightOps.removeValue(forKey: operation.id) != nil else { return }
        if let errorMessage, !errorMessage.isEmpty {
            recordRecoveryError(id: operation.id, message: errorMessage)
        }
    }

    /// Runs an authoritative verification closure against a captured recovery epoch and
    /// clears pending recovery errors ONLY if the verification returns `true` with no
    /// in-flight mutations or newer recovery errors recorded in the meantime.
    @discardableResult
    func reconcileAuthoritatively(
        verify: @MainActor () async -> Bool
    ) async -> Bool {
        guard let epoch = beginAuthoritativeReconciliation() else { return false }
        let verified = await verify()
        return completeAuthoritativeReconciliation(epoch: epoch, succeeded: verified)
    }

    /// Production reconciliation sequence shared by `AppDelegate` and regression tests:
    /// awaits live gateway reachability (in gateway mode), an uncancelled snapshot read,
    /// and engine-side authoritative routing verification before clearing the recovery gate.
    @discardableResult
    func reconcileRecoveryState(
        isGatewayMode: @MainActor () -> Bool,
        isBlockedByLifecycle: @MainActor () -> Bool,
        refreshGatewayAuthoritatively: @MainActor () async -> Bool,
        refreshSnapshotAuthoritatively: @MainActor () async -> Bool,
        verifyEngineRoutingState: @MainActor () async -> Bool
    ) async -> Bool {
        await reconcileAuthoritatively {
            guard !isBlockedByLifecycle(), !Task.isCancelled else { return false }
            if isGatewayMode() {
                let gatewayReachable = await refreshGatewayAuthoritatively()
                guard !isBlockedByLifecycle(), !Task.isCancelled else { return false }
                let snapshotRefreshed = await refreshSnapshotAuthoritatively()
                guard gatewayReachable, snapshotRefreshed else { return false }
                return await verifyEngineRoutingState()
            } else {
                let snapshotRefreshed = await refreshSnapshotAuthoritatively()
                guard snapshotRefreshed else { return false }
                return await verifyEngineRoutingState()
            }
        }
    }

    /// Manual refresh reconciliation flow: always verifies read-only first, and ONLY offers
    /// deliberate user confirmation to adopt verified live/disk parity when unresolved
    /// rollback expectations remain after read-only verification.
    @discardableResult
    func reconcileManualRefresh(
        runReadOnlyReconciliation: @MainActor () async -> Bool,
        canExplicitlyAdopt: @MainActor () async -> Bool,
        confirmExplicitAdoption: @MainActor () -> Bool,
        runExplicitAdoption: @MainActor () async -> Bool
    ) async -> Bool {
        if await runReadOnlyReconciliation() {
            return true
        }
        guard hasUnresolvedRecoveryErrors else { return true }
        guard await canExplicitlyAdopt() else { return false }
        guard confirmExplicitAdoption() else { return false }
        return await runExplicitAdoption()
    }

    /// Captures a reconciliation epoch only when no engine mutations are still running.
    func beginAuthoritativeReconciliation() -> UInt64? {
        guard inFlightOps.isEmpty else { return nil }
        return recoveryEpoch
    }

    /// Clears pending recovery errors ONLY after an authoritative readback succeeds
    /// with no in-flight mutations and no newer recovery error recorded since `epoch`.
    @discardableResult
    func completeAuthoritativeReconciliation(epoch: UInt64, succeeded: Bool) -> Bool {
        guard succeeded, inFlightOps.isEmpty, epoch == recoveryEpoch else { return false }
        pendingRecoveryErrorsByID.removeAll()
        pendingRecoveryOrder.removeAll()
        recoveryEpoch &+= 1
        return true
    }

    func beginTermination() -> [TrackedEngineOperation] {
        preparingToTerminate = true
        let ops = Array(inFlightOps.values)
        for op in ops {
            op.task.cancel()
        }
        return ops
    }

    func cancelTermination() {
        preparingToTerminate = false
    }

    /// Drains active ops (captured synchronously via `beginTermination()`) and checks
    /// retained unreconciled recovery errors for quit. Delivers `replyToTerminate(false)`
    /// synchronously BEFORE `cancelTermination()` or any async refresh work, and NEVER
    /// clears pending recovery errors merely by displaying them — reconciliation must
    /// explicitly succeed via `completeAuthoritativeReconciliation(epoch:succeeded:)`.
    func settleQuit(
        pendingOps: [TrackedEngineOperation],
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        replyToTerminate: @MainActor (Bool) -> Void,
        onCleanBeforeReply: @MainActor () async -> Void,
        onTimedOutAfterRefusal: @MainActor () -> Void,
        onFailedAfterRefusal: @MainActor ([String]) -> Void
    ) async -> TerminationDrainOutcome {
        let drainOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
            pendingOps,
            timeoutNanoseconds: timeoutNanoseconds
        )
        switch drainOutcome {
        case .timedOut:
            let existingErrors = unresolvedRecoveryErrors
            if !existingErrors.isEmpty {
                replyToTerminate(false)
                cancelTermination()
                onFailedAfterRefusal(existingErrors)
                return .failed(existingErrors)
            }
            replyToTerminate(false)
            cancelTermination()
            onTimedOutAfterRefusal()
            return .timedOut
        case let .failed(drained):
            for (op, message) in drained {
                claimFinishedOperation(op, errorMessage: message)
            }
            for op in pendingOps {
                _ = inFlightOps.removeValue(forKey: op.id)
            }
            let allErrors = unresolvedRecoveryErrors
            replyToTerminate(false)
            cancelTermination()
            onFailedAfterRefusal(allErrors)
            return .failed(allErrors)
        case .clean:
            for op in pendingOps {
                _ = inFlightOps.removeValue(forKey: op.id)
            }
            let existingErrors = unresolvedRecoveryErrors
            if !existingErrors.isEmpty {
                replyToTerminate(false)
                cancelTermination()
                onFailedAfterRefusal(existingErrors)
                return .failed(existingErrors)
            }
            await onCleanBeforeReply()
            replyToTerminate(true)
            return .clean
        }
    }

    private func recordRecoveryError(id: UUID, message: String) {
        if pendingRecoveryErrorsByID[id] == nil {
            pendingRecoveryOrder.append(id)
        }
        pendingRecoveryErrorsByID[id] = message
        recoveryEpoch &+= 1
    }
}

/// Awaits cancelled in-flight non-`@MainActor` mutation tasks (such as ranking rollback
/// writes) before termination tears down the gateway or local proxy, bounded by a real
/// deadline that returns immediately if a task remains unfinished and propagates any
/// non-nil failure/incomplete-rollback error messages.
enum TerminationDrainCoordinator {
    enum RawDrainOutcome: Sendable {
        case clean
        case timedOut
        case failed([(TrackedEngineOperation, String)])
    }

    static func awaitPendingOperations(
        _ ops: [TrackedEngineOperation],
        timeoutNanoseconds: UInt64 = 5_000_000_000
    ) async -> RawDrainOutcome {
        guard !ops.isEmpty else { return .clean }
        final class Settler: @unchecked Sendable {
            private let lock = NSLock()
            private var settled = false
            private var continuation: CheckedContinuation<RawDrainOutcome, Never>?

            func install(_ continuation: CheckedContinuation<RawDrainOutcome, Never>) {
                lock.lock()
                self.continuation = continuation
                lock.unlock()
            }

            func settle(_ outcome: RawDrainOutcome) {
                lock.lock()
                guard !settled, let continuation = self.continuation else {
                    lock.unlock()
                    return
                }
                settled = true
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: outcome)
            }
        }
        let settler = Settler()
        return await withCheckedContinuation { continuation in
            settler.install(continuation)
            let timerTask = Task.detached {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                guard !Task.isCancelled else { return }
                settler.settle(.timedOut)
            }
            Task.detached {
                var failures: [(TrackedEngineOperation, String)] = []
                for op in ops {
                    if let message = await op.task.value, !message.isEmpty {
                        failures.append((op, message))
                    }
                }
                timerTask.cancel()
                settler.settle(failures.isEmpty ? .clean : .failed(failures))
            }
        }
    }
}

struct SnapshotRefreshCoalescer: Equatable {
    private(set) var generation: UInt64 = 0
    private(set) var isRunning = false
    private(set) var fetchStarted = false
    private(set) var pending = false

    /// Returns a new generation when the caller should start the drain loop, or `nil` when coalesced.
    mutating func requestRefresh() -> UInt64? {
        if isRunning {
            if fetchStarted {
                pending = true
            }
            return nil
        }
        generation &+= 1
        isRunning = true
        fetchStarted = false
        pending = false
        return generation
    }

    /// Marks the start of a fetch pass before the first async suspension.
    mutating func beginPass(generation expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        pending = false
        fetchStarted = true
        return true
    }

    /// Returns `true` when another pass must run for this generation; otherwise clears running state.
    mutating func finishPass(generation expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        if pending {
            return true
        }
        isRunning = false
        fetchStarted = false
        pending = false
        return false
    }

    mutating func finishDrain(generation expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        isRunning = false
        fetchStarted = false
        pending = false
    }

    mutating func reset() {
        generation &+= 1
        isRunning = false
        fetchStarted = false
        pending = false
    }
}

struct GatewayUsageAutoRefreshTracker: Equatable {
    struct Attempt: Equatable {
        let tokenDigest: String
        let generation: UInt64
    }

    private(set) var generation: UInt64 = 0
    private(set) var attempts: [UUID: Attempt] = [:]

    mutating func reset() {
        generation &+= 1
        attempts.removeAll()
    }

    @discardableResult
    mutating func beginManualRefresh() -> UInt64 {
        generation &+= 1
        return generation
    }

    mutating func recordManualRefreshResult(accounts: [Account], generation expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        prune(accounts: accounts)
        for account in accounts where account.routingEnabled && !account.needsLogin && account.usage.isEmpty {
            attempts[account.telemetryID] = Attempt(
                tokenDigest: Self.tokenDigest(for: account.accessToken),
                generation: expectedGeneration
            )
        }
    }

    mutating func nextBatch(
        accounts: [Account],
        isGatewayMode: Bool,
        isGatewayReachable: Bool,
        isTaskInFlight: Bool
    ) -> (generation: UInt64, accountIDs: Set<UUID>, aliases: Set<String>)? {
        guard isGatewayMode else {
            reset()
            return nil
        }
        prune(accounts: accounts)
        guard isGatewayReachable, !isTaskInFlight else { return nil }

        let candidates = accounts.filter { account in
            guard account.routingEnabled, !account.needsLogin, account.usage.isEmpty else {
                return false
            }
            let digest = Self.tokenDigest(for: account.accessToken)
            return attempts[account.telemetryID]?.tokenDigest != digest
        }
        guard !candidates.isEmpty else { return nil }

        generation &+= 1
        let batchGeneration = generation
        var accountIDs = Set<UUID>()
        var aliases = Set<String>()
        for account in candidates {
            let digest = Self.tokenDigest(for: account.accessToken)
            attempts[account.telemetryID] = Attempt(tokenDigest: digest, generation: batchGeneration)
            accountIDs.insert(account.telemetryID)
            aliases.insert(account.alias)
        }
        return (generation: batchGeneration, accountIDs: accountIDs, aliases: aliases)
    }

    mutating func revertCancelled(accountIDs: Set<UUID>, generation: UInt64) {
        for id in accountIDs where attempts[id]?.generation == generation {
            attempts.removeValue(forKey: id)
        }
    }

    private mutating func prune(accounts: [Account]) {
        let currentIDs = Set(accounts.map(\.telemetryID))
        attempts = attempts.filter { currentIDs.contains($0.key) }
        for account in accounts where !account.usage.isEmpty || account.needsLogin || !account.routingEnabled {
            attempts.removeValue(forKey: account.telemetryID)
        }
    }

    static func tokenDigest(for accessToken: String) -> String {
        let digest = SHA256.hash(data: Data("CodexSwap gateway auto-refresh v1\n\(accessToken)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

struct GatewayMenuPresentation {
    struct Group {
        let provider: String
        let accounts: [GatewayAccount]
    }

    static let embeddedRosterCaption = "Click to collapse · drag to rank · double-click to pin."

    static func rosterPolicy(
        settingsLocked: Bool = false,
        lockReason: String? = nil,
        gatewaySnapshot: GatewaySnapshot,
        gatewayPhase: GatewayRuntime.Phase?
    ) -> EmbeddedMenuRosterPolicy {
        if settingsLocked {
            let reason = lockReason ?? GatewayEditLock.fallbackReason
            return EmbeddedMenuRosterPolicy(isEnabled: false, caption: reason, disabledReason: reason)
        }
        if gatewaySnapshot.status != .reachable {
            let status = statusText(gatewaySnapshot, phase: gatewayPhase)
            return EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded gateway — \(status)",
                disabledReason: "Embedded gateway: \(status)"
            )
        }
        return EmbeddedMenuRosterPolicy(isEnabled: true, caption: embeddedRosterCaption, disabledReason: nil)
    }

    static func routingDetailsTitles(pinnedAlias: String?) -> [String] {
        [
            "Routing: Embedded gateway",
            pinnedAlias.map { "Pinned account: \($0) · highest priority until released or unavailable" }
                ?? "Pinned account: none",
        ]
    }

    let title: String
    let groups: [Group]
    let collapsed: Bool
    let needsAttention: Bool
    let recoveryAction: ProvidersRecoveryAction?
    let settingsLocked: Bool

    init(
        _ snapshot: GatewaySnapshot,
        phase: GatewayRuntime.Phase? = nil,
        settingsLocked: Bool = false
    ) {
        self.settingsLocked = settingsLocked
        needsAttention = Self.needsAttention(status: snapshot.status, phase: phase)
        recoveryAction = Self.recoveryAction(status: snapshot.status, phase: phase, settingsLocked: settingsLocked)
        title = (needsAttention ? "⚠ " : "") + "Providers · \(Self.statusText(snapshot, phase: phase))"
        let accounts = snapshot.status == .reachable ? snapshot.accounts : []
        groups = Dictionary(grouping: accounts, by: \.provider).map { provider, accounts in
            Group(provider: provider,
                  accounts: GatewayAccountListPresentation.sortedAccounts(accounts, forProvider: provider))
        }.sorted { $0.provider < $1.provider }
        collapsed = accounts.count > 6
    }

    static func providerTabs(
        codexAccounts: [Account], gatewaySnapshot: GatewaySnapshot
    ) -> [(providerID: String, title: String, totalCount: Int, activeCount: Int)] {
        let gatewayAccounts = gatewaySnapshot.status == .reachable ? gatewaySnapshot.accounts : []
        let otherProviders = Dictionary(
            grouping: gatewayAccounts.filter { normalizeProviderID($0.provider) != "codex" },
            by: { normalizeProviderID($0.provider) }
        )
        let sortedProviders = otherProviders.sorted { lhs, rhs in
            let lhsKey = GatewayAccountListPresentation.providerSortKey(lhs.key)
            let rhsKey = GatewayAccountListPresentation.providerSortKey(rhs.key)
            return lhsKey == rhsKey ? lhs.key < rhs.key : lhsKey < rhsKey
        }
        var tabs: [(providerID: String, title: String, totalCount: Int, activeCount: Int)] = []
        let activeRoster = codexAccounts.filter { !$0.isArchived }
        let enabledCount = activeRoster.filter(\.routingEnabled).count
        let gatewayCodex = gatewayAccounts.filter { normalizeProviderID($0.provider) == "codex" }
        if enabledCount == 0 && !gatewayCodex.isEmpty {
            tabs.append(("codex", providerName("codex"), gatewayCodex.count,
                         gatewayCodex.filter { $0.disabled != true }.count))
        } else if !codexAccounts.isEmpty || otherProviders.isEmpty {
            tabs.append(("codex", providerName("codex"), activeRoster.count, enabledCount))
        }
        for (provider, accounts) in sortedProviders {
            let enabledCount = accounts.filter { $0.disabled != true }.count
            tabs.append((provider, providerName(provider), accounts.count, enabledCount))
        }
        return tabs
    }

    /// Splits a provider's gateway accounts into rows visible in the main menubar roster
    /// (enabled accounts plus accounts inside disabled groups so the group can be toggled
    /// back on in place) and individually paused accounts for that provider's `Paused Accounts` submenu.
    static func splitVisibleAndPausedGatewayAccounts(
        _ accounts: [GatewayAccount],
        isMemberInDisabledGroup: (String) -> Bool
    ) -> (visible: [GatewayAccount], paused: [GatewayAccount]) {
        var visible: [GatewayAccount] = []
        var paused: [GatewayAccount] = []
        for account in accounts {
            if account.disabled == true && !isMemberInDisabledGroup(account.stableGroupKey) {
                paused.append(account)
            } else {
                visible.append(account)
            }
        }
        return (visible, paused)
    }

    /// Merges a reordered list of visible ungrouped member keys back into the full
    /// ungrouped order while preserving hidden (individually paused) accounts at their
    /// original relative positions. Any keys newly moved from a group into Ungrouped
    /// are inserted immediately before the next visible neighbor (or appended if last).
    static func mergeVisibleUngroupedOrder(
        currentUngrouped: [String],
        visibleUngrouped: [String]
    ) -> [String] {
        guard !visibleUngrouped.isEmpty else { return currentUngrouped }
        var seenVisible: Set<String> = []
        let dedupedVisible = visibleUngrouped.filter { seenVisible.insert($0).inserted }
        let currentSet = Set(currentUngrouped)
        let existingVisible = dedupedVisible.filter { currentSet.contains($0) }
        let existingVisibleSet = Set(existingVisible)

        // First refill slots of previously-ungrouped visible keys in place, keeping hidden keys fixed.
        var refill = existingVisible.makeIterator()
        var merged = currentUngrouped.map { key -> String in
            if existingVisibleSet.contains(key), let next = refill.next() {
                return next
            }
            return key
        }

        // Then insert any keys newly moved out of a group into Ungrouped at their visible position.
        // Leading newly-ungrouped keys (formerly higher-priority grouped accounts dropped at the
        // top of Ungrouped) stay ahead of leading hidden accounts so paused ranks don't shift up.
        var leadingInsertIndex = 0
        for (index, key) in dedupedVisible.enumerated() {
            guard !currentSet.contains(key) else { continue }
            let allPrecedingWereNew = dedupedVisible[..<index].allSatisfy { !currentSet.contains($0) }
            if allPrecedingWereNew {
                merged.insert(key, at: leadingInsertIndex)
                leadingInsertIndex += 1
            } else if let anchor = dedupedVisible[(index + 1)...].first(where: { merged.contains($0) }),
                      let anchorIndex = merged.firstIndex(of: anchor) {
                merged.insert(key, at: anchorIndex)
            } else {
                merged.append(key)
            }
        }
        return merged
    }

    static func pausedGatewayAccountRow(
        account: GatewayAccount,
        among providerAccounts: [GatewayAccount],
        isEnabled: Bool,
        disabledReason: String?,
        liveQuota: GatewayProviderQuotaSnapshot? = nil,
        now: Date = Date()
    ) -> MenuPausedAccountRow {
        let displayIdentity = GatewayAccountListPresentation.disambiguatedIdentity(account, among: providerAccounts)
        let planLabel = GatewayAccountListPresentation.planBadge(account)
        let providerID = normalizeProviderID(account.provider)
        let windows = liveUsageWindows(for: account, liveQuota: liveQuota, now: now)
        let quota = quotaSummary(account, now: now)
        let counts = compactCounts(account)
        let notice = liveQuotaNoticeText(for: providerID, liveQuota: liveQuota, windows: windows, now: now)
        let freshness = liveQuotaFreshnessText(for: account, liveQuota: liveQuota, now: now)
        let canEnable = isEnabled && account.canManage
        let effectiveDisabledReason: String?
        let actionLabel: String?
        if !account.canManage {
            effectiveDisabledReason = "Managed externally — edit or re-enable outside CodexSwap"
            actionLabel = "Unmanaged"
        } else {
            effectiveDisabledReason = disabledReason
            actionLabel = nil
        }

        var detailParts: [String] = []
        if !account.canManage {
            detailParts.append("Managed externally")
        }
        if let notice {
            detailParts.append(notice)
        } else if let observed = quota.percent {
            detailParts.append("Observed usage \(observed)%")
        }
        if !counts.isEmpty {
            detailParts.append(counts)
        }
        if notice == nil, !freshness.isEmpty {
            detailParts.append(freshness)
        }
        if detailParts.isEmpty {
            detailParts.append("Paused")
        }

        return MenuPausedAccountRow(
            alias: displayIdentity,
            planLabel: planLabel,
            isEnabled: canEnable,
            needsLogin: liveQuota?.needsLogin == true,
            cooldownUntil: nil,
            windows: windows,
            usageLimitSettings: .disabled,
            embeddedRouting: true,
            disabledReason: effectiveDisabledReason,
            customEmptyCaption: detailParts.joined(separator: " · "),
            actionLabel: actionLabel,
            reportsMissingFiveHourWeekly: providerID != "antigravity"
        )
    }

    // MARK: Live provider quota (Claude / Antigravity)

    static func normalizeProviderID(_ raw: String) -> String {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return id == "anthropic" ? "claude" : id
    }

    /// Live buckets when the snapshot is fresh and measured something; otherwise the
    /// gateway's own recent quota observations. Claude lists account-wide windows
    /// (5h before Weekly) ahead of model-scoped buckets so compact pairing stays correct.
    static func liveUsageWindows(
        for account: GatewayAccount,
        liveQuota: GatewayProviderQuotaSnapshot?,
        now: Date = Date()
    ) -> [UsageWindow] {
        guard let liveQuota, liveQuota.isFresh(now: now), !liveQuota.buckets.isEmpty else {
            return usageWindows(for: account, now: now)
        }
        switch normalizeProviderID(account.provider) {
        case "claude":
            let accountWide = liveQuota.buckets.enumerated()
                .filter { $0.element.scope == .accountWide }
                .sorted { lhs, rhs in
                    let l = accountWideRank(lhs.element), r = accountWideRank(rhs.element)
                    return l == r ? lhs.offset < rhs.offset : l < r
                }
                .map(\.element)
            let modelScoped = liveQuota.buckets.filter { $0.scope == .modelScoped }
            return (accountWide + modelScoped).map(usageWindow(from:))
        case "antigravity":
            return liveQuota.usageWindows
        default:
            return usageWindows(for: account, now: now)
        }
    }

    static func gatewayCollapseKey(providerID: String, memberKey: String) -> String {
        "provider:\(normalizeProviderID(providerID)):\(memberKey)"
    }

    static func legacyGatewayCollapseKey(rawProviderID: String, memberKey: String) -> String? {
        let raw = rawProviderID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = normalizeProviderID(raw)
        guard !raw.isEmpty, raw != normalized else { return nil }
        return "provider:\(raw):\(memberKey)"
    }

    static func compactQuotaPair(
        for providerID: String,
        windows: [UsageWindow],
        liveQuota: GatewayProviderQuotaSnapshot?,
        now: Date = Date()
    ) -> (primary: UsageWindow?, secondary: UsageWindow?) {
        let normalized = normalizeProviderID(providerID)
        if normalized == "claude",
           let liveQuota, liveQuota.isFresh(now: now), !liveQuota.buckets.isEmpty {
            let accountWide = liveQuota.buckets.filter { $0.scope == .accountWide }
            let fiveHour = accountWide.first(where: isClaudeFiveHour).map(usageWindow(from:))
            let weekly = claudeWeeklyBucket(in: accountWide).map(usageWindow(from:))
            return (fiveHour, weekly)
        }
        guard normalized == "antigravity" else {
            let pair = MenuAccountPresentation.compactWindowPair(from: windows)
            return (pair.fiveHour, pair.weekly)
        }
        let candidates: [(id: String, window: UsageWindow)]
        if let liveQuota, liveQuota.isFresh(now: now), !liveQuota.buckets.isEmpty {
            candidates = liveQuota.buckets.map { ($0.id, usageWindow(from: $0)) }
        } else {
            candidates = windows.map { ($0.label, $0) }
        }
        var seen = Set<String>()
        let sorted = candidates
            .filter { seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                if lhs.window.usedPercent != rhs.window.usedPercent {
                    return lhs.window.usedPercent > rhs.window.usedPercent
                }
                switch (lhs.window.resetAt, rhs.window.resetAt) {
                case let (l?, r?) where l != r: return l < r
                case (.some, nil): return true
                case (nil, .some): return false
                default: break
                }
                let labelOrder = lhs.window.label.caseInsensitiveCompare(rhs.window.label)
                if labelOrder != .orderedSame { return labelOrder == .orderedAscending }
                return lhs.id < rhs.id
            }
            .map(\.window)
        return (sorted.first, sorted.count > 1 ? sorted[1] : nil)
    }

    static func shouldAutoCollapse(
        providerID: String,
        liveQuota: GatewayProviderQuotaSnapshot?,
        windows: [UsageWindow],
        now: Date = Date()
    ) -> Bool {
        if liveQuota?.needsLogin == true { return true }
        let freshBuckets = liveQuota.flatMap { $0.isFresh(now: now) && !$0.buckets.isEmpty ? $0.buckets : nil }
        switch normalizeProviderID(providerID) {
        case "claude":
            if let freshBuckets {
                return (claudeWeeklyBucket(in: freshBuckets)?.usedPercent ?? 0) >= 100
            }
            return (AccountUsageLimitPresentation.usageWindow(for: .weekly, in: windows)?.usedPercent ?? 0) >= 100
        case "antigravity":
            return freshBuckets?.allSatisfy { $0.usedPercent >= 100 } ?? false
        default:
            return false
        }
    }

    static func hasConfirmedRecovery(
        providerID: String,
        liveQuota: GatewayProviderQuotaSnapshot?,
        windows: [UsageWindow],
        now: Date = Date()
    ) -> Bool {
        guard let liveQuota, liveQuota.state == .measured, liveQuota.isFresh(now: now), !liveQuota.needsLogin else {
            return false
        }
        switch normalizeProviderID(providerID) {
        case "claude":
            return claudeWeeklyBucket(in: liveQuota.buckets).map { $0.usedPercent < 100 } ?? false
        case "antigravity":
            return liveQuota.buckets.contains { $0.usedPercent < 100 }
        default:
            return false
        }
    }

    static func liveQuotaFreshnessText(
        for account: GatewayAccount,
        liveQuota: GatewayProviderQuotaSnapshot?,
        now: Date = Date()
    ) -> String {
        guard let liveQuota else { return quotaSummary(account, now: now).freshness }
        switch liveQuota.state {
        case .needsLogin:
            return "Sign-in required"
        case .rateLimited:
            if let until = liveQuota.cooldownUntil, until > now {
                return "Rate-limited · retry in \(retryCountdown(until: until, now: now))"
            }
            return "Quota rate-limited"
        case .measured where liveQuota.isFresh(now: now) && !liveQuota.buckets.isEmpty:
            let minutes = max(0, Int(now.timeIntervalSince(liveQuota.fetchedAt) / 60))
            return minutes == 0 ? "Updated just now" : "Updated \(minutes)m ago"
        default:
            return quotaSummary(account, now: now).freshness
        }
    }

    static func liveQuotaNoticeText(
        for providerID: String,
        liveQuota: GatewayProviderQuotaSnapshot?,
        windows: [UsageWindow],
        now: Date = Date()
    ) -> String? {
        guard windows.isEmpty, ["claude", "antigravity"].contains(normalizeProviderID(providerID)),
              let liveQuota else { return nil }
        if liveQuota.needsLogin { return "Sign-in required · re-authenticate in Providers" }
        if liveQuota.state == .rateLimited {
            if let until = liveQuota.cooldownUntil, until > now {
                return "Quota rate-limited · retry in \(retryCountdown(until: until, now: now))"
            }
            return "Quota rate-limited · refresh later"
        }
        return "Quota unavailable · refresh usage"
    }

    static func retryCountdown(until: Date, now: Date) -> String {
        let rawInterval = until.timeIntervalSince(now)
        guard rawInterval.isFinite, rawInterval > 0 else { return "1s" }
        let ceiling = rawInterval.rounded(.up)
        if ceiling < 60 { return "\(max(1, Int(ceiling)))s" }
        let minutesDouble = (ceiling / 60).rounded(.up)
        if minutesDouble < 60 { return "\(max(1, Int(minutesDouble)))m" }
        let maxDisplayMinutes = Double(Int.max / 2)
        let totalMinutes = Int(min(minutesDouble, maxDisplayMinutes))
        let hours = totalMinutes / 60
        let rest = totalMinutes % 60
        if hours >= 24 {
            let days = hours / 24
            let remHours = hours % 24
            return remHours == 0 ? "\(days)d" : "\(days)d \(remHours)h"
        }
        return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
    }

    private static func isClaudeFiveHour(_ bucket: GatewayProviderQuotaBucket) -> Bool {
        bucket.scope == .accountWide
            && (bucket.id == "five_hour" || bucket.label.lowercased() == "5h" || bucket.windowSeconds == 18_000)
    }

    private static func isClaudeWeekly(_ bucket: GatewayProviderQuotaBucket) -> Bool {
        bucket.scope == .accountWide
            && (bucket.id == "seven_day" || bucket.label.lowercased() == "weekly" || bucket.windowSeconds == 604_800)
    }

    private static func claudeWeeklyBucket(in buckets: [GatewayProviderQuotaBucket]) -> GatewayProviderQuotaBucket? {
        buckets.first(where: isClaudeWeekly)
    }

    private static func accountWideRank(_ bucket: GatewayProviderQuotaBucket) -> Int {
        if bucket.windowSeconds == 18_000 || bucket.id == "five_hour" || bucket.label.lowercased() == "5h" { return 0 }
        return isClaudeWeekly(bucket) ? 1 : 2
    }

    /// Model-scoped buckets keep their reset/percent but never claim the 5h/Weekly
    /// window length, so they cannot be mistaken for the account-wide compact bars or
    /// trip the account-wide Weekly collapse rule.
    private static func usageWindow(from bucket: GatewayProviderQuotaBucket) -> UsageWindow {
        var seconds = bucket.windowSeconds ?? UsageWindow.windowSeconds(forLabel: bucket.label)
        if bucket.scope == .modelScoped, seconds == 18_000 || seconds == 604_800 { seconds = 0 }
        return UsageWindow(label: bucket.label, usedPercent: bucket.usedPercent, windowSeconds: seconds, resetAt: bucket.resetAt)
    }

    static func statusText(_ snapshot: GatewaySnapshot, phase: GatewayRuntime.Phase? = nil) -> String {
        if phase == .crashed { return "Gateway crashed" }
        if phase == .starting, snapshot.status != .reachable { return "Starting…" }
        if snapshot.status == .reachable, let version = snapshot.version { return "Reachable · \(version)" }
        return snapshot.status.message
    }

    /// The embedded gateway routes Codex, so any non-reachable state warns.
    static func needsAttention(status: GatewayStatus, phase: GatewayRuntime.Phase?) -> Bool {
        if phase == .crashed { return true }
        return phase != .starting && status != .reachable
    }

    static func recoveryAction(
        status: GatewayStatus,
        phase: GatewayRuntime.Phase?,
        settingsLocked: Bool = false
    ) -> ProvidersRecoveryAction? {
        guard needsAttention(status: status, phase: phase) else { return nil }
        if phase == .crashed || status == .unreachable {
            return settingsLocked ? .openGatewaySettings : .restartGateway
        }
        switch status {
        case .notConfigured, .managementKeyMissing, .managementKeyRejected, .managementAccessDenied, .invalidConfiguration,
             .unsupported, .invalidResponse, .keychainUnavailable:
            return .openGatewaySettings
        case .unreachable:
            return settingsLocked ? .openGatewaySettings : .restartGateway
        case .reachable:
            return nil
        }
    }

    /// Worst signal across request failures and recent quota; nil when disabled or unknown.
    static func accountHealth(_ account: GatewayAccount, now: Date = Date()) -> HealthTier? {
        guard account.disabled != true else { return nil }
        var tiers: [HealthTier] = []
        if let success = account.success, let failed = account.failed, success + failed > 0 {
            let rate = Double(failed) / Double(success + failed)
            tiers.append(rate >= 0.5 ? .critical : rate >= 0.1 ? .strained : .healthy)
        }
        if let percent = quotaSummary(account, now: now).percent {
            tiers.append(UsageAnalytics.healthTier(usedPercent: Int(percent.rounded())))
        }
        if tiers.contains(.critical) { return .critical }
        if tiers.contains(.strained) { return .strained }
        return tiers.isEmpty ? nil : .healthy
    }

    static func requestCountsDescription(_ account: GatewayAccount) -> String {
        guard let success = account.success, let failed = account.failed else {
            return "Request counts unavailable"
        }
        let total = success + failed
        let base = "\(success) succeeded, \(failed) failed"
        guard total > 0 else { return "No requests yet" }
        let rate = Int((Double(failed) / Double(total) * 100).rounded())
        return "\(base) (\(rate)% failed)"
    }

    static func compactCounts(_ account: GatewayAccount) -> String {
        "\(account.success.map(String.init) ?? "—") ok · \(account.failed.map(String.init) ?? "—") failed"
    }

    static func providerName(_ provider: String) -> String {
        if let builtIn = GatewayOAuthProvider.builtIn.first(where: { $0.id == provider }) { return builtIn.name }
        switch provider {
        case "anthropic": return "Claude"
        case "gemini", "gemini-cli": return "Gemini"
        case "unknown": return "Unknown provider"
        default: return provider
        }
    }

    static func quotaSummary(_ account: GatewayAccount, now: Date = Date()) -> (percent: Double?, freshness: String) {
        let recent = recentQuotaObservations(for: account, now: now)
        guard let observation = recent.max(by: { ($0.observedAt ?? .distantPast) < ($1.observedAt ?? .distantPast) }),
              let timestamp = observation.observedAt, let percent = observation.usedPercentByWindow.values.max() else {
            return (nil, "No recent quota data")
        }
        let minutes = Int(now.timeIntervalSince(timestamp) / 60)
        return (percent, minutes == 0 ? "Updated just now" : "Updated \(minutes)m ago")
    }

    static func usageWindows(for account: GatewayAccount, now: Date = Date()) -> [UsageWindow] {
        let observations = recentQuotaObservations(for: account, now: now)
        let windows: [(label: String, keys: [String])] = [
            ("5h", ["5h", "primary"]),
            ("Weekly", ["7d", "secondary"]),
        ]
        return windows.compactMap { window in
            let readings = observations.compactMap { observation -> (timestamp: Date, percent: Double)? in
                let validPercents = window.keys.compactMap { observation.usedPercentByWindow[$0] }
                    .filter { (0...100).contains($0) }
                guard let timestamp = observation.observedAt, let percent = validPercents.max() else { return nil }
                return (timestamp, percent)
            }
            guard let latest = readings.max(by: { $0 < $1 }) else { return nil }
            return UsageWindow(label: window.label, usedPercent: Int(latest.percent.rounded()),
                               windowSeconds: UsageWindow.windowSeconds(forLabel: window.label), resetAt: nil)
        }
    }

    private static func recentQuotaObservations(for account: GatewayAccount, now: Date) -> [GatewayQuota] {
        ([account.quota].compactMap { $0 } + account.modelQuotas.values).filter {
            guard !$0.usedPercentByWindow.isEmpty, let timestamp = $0.observedAt else { return false }
            return (0..<900).contains(now.timeIntervalSince(timestamp))
        }
    }

    static func healthSymbolName(for tier: HealthTier?) -> String? {
        switch tier {
        case .strained: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        case .healthy, nil: nil
        }
    }

    static func accountHelp(_ account: GatewayAccount, now: Date = Date()) -> String {
        let health = accountHealth(account, now: now)
        let counts = requestCountsDescription(account)
        let quota = quotaSummary(account, now: now)
        return [
            health.map { "Health: \($0.rawValue)" },
            counts,
            quota.percent.map { "\(Int($0.rounded()))% observed usage" },
            quota.freshness,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    static func menuDisplayIdentity(for account: GatewayAccount, among peers: [GatewayAccount]) -> String? {
        guard let email = account.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            return nil
        }
        let disambiguated = GatewayAccountListPresentation.disambiguatedIdentity(account, among: peers)
        return disambiguated != account.id ? disambiguated : email
    }

    static func accountAccessibilityLabel(
        provider: String,
        account: GatewayAccount,
        displayIdentity: String? = nil,
        now: Date = Date()
    ) -> String {
        let name = [provider, displayIdentity ?? account.email].compactMap { $0 }.joined(separator: " · ")
        let state = account.disabled.map { $0 ? "Disabled" : "Enabled" } ?? "State unavailable"
        let counts = requestCountsDescription(account)
        let quota = quotaSummary(account, now: now)
        let health = accountHealth(account, now: now)
        return [
            name, state, health.map { "health \($0.rawValue)" }, counts, quota.freshness,
            quota.percent.map { "\(Int($0.rounded())) percent observed usage" },
        ].compactMap { $0 }.joined(separator: ", ")
    }

    @MainActor
    func append(
        to menu: NSMenu,
        model: GatewayViewModel? = nil,
        includeAccountRows: Bool = true,
        recovery: ((ProvidersRecoveryAction) -> Void)? = nil
    ) {
        let locked = settingsLocked || (model?.isGatewayEditLocked ?? false)
        let lockTip = model?.gatewayEditLockReason ?? GatewayEditLock.fallbackReason
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if needsAttention { header.toolTip = "The providers gateway needs attention." }
        menu.addItem(header)
        let list: NSMenu
        if includeAccountRows && collapsed {
            list = NSMenu()
            header.submenu = list
        } else {
            list = menu
            header.isEnabled = false
        }
        if let model, let signIn = model.signIn {
            let progress = NSMenuItem(title: signIn.title, action: #selector(GatewayViewModel.showGatewaySignIn), keyEquivalent: "")
            progress.target = model
            list.addItem(progress)
            if !signIn.finalizing && !signIn.cancelling {
                let cancel = NSMenuItem(title: "Cancel Sign-in", action: #selector(GatewayViewModel.cancelGatewaySignIn), keyEquivalent: "")
                cancel.target = model
                list.addItem(cancel)
            }
        } else if let model, model.snapshot.status == .reachable {
            let item = NSMenuItem(title: "Add Account", action: nil, keyEquivalent: "")
            if locked {
                item.isEnabled = false
                item.toolTip = lockTip
            } else {
                let providers = NSMenu()
                for provider in GatewayOAuthProvider.builtIn + model.snapshot.pluginOAuthProviders {
                    let entry = NSMenuItem(title: provider.name, action: #selector(GatewayViewModel.addGatewayAccount(_:)), keyEquivalent: "")
                    entry.target = model
                    entry.representedObject = provider
                    providers.addItem(entry)
                }
                item.submenu = providers
            }
            list.addItem(item)
        }
        if let recoveryAction, let recovery {
            let target = ClosureMenuTarget { recovery(recoveryAction) }
            let item = NSMenuItem(title: recoveryAction.title, action: #selector(ClosureMenuTarget.invoke(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = target
            item.indentationLevel = 1
            list.addItem(item)
        }
        guard includeAccountRows else { return }
        for group in groups {
            let provider = Self.providerName(group.provider)
            let heading = NSMenuItem(title: provider, action: nil, keyEquivalent: "")
            heading.indentationLevel = 1
            heading.isEnabled = false
            list.addItem(heading)
            for account in group.accounts {
                let displayIdentity = Self.menuDisplayIdentity(for: account, among: group.accounts)
                let row = GatewayAccountRow(provider: provider, account: account, displayIdentity: displayIdentity)
                let view = MenuFluidContainer(content: row, initialWidth: 360)
                let item = NSMenuItem(title: displayIdentity ?? provider, action: nil, keyEquivalent: "")
                item.view = view
                guard let model, account.canManage else {
                    list.addItem(item)
                    continue
                }
                let manage = NSMenuItem(title: displayIdentity ?? "\(provider) account", action: nil, keyEquivalent: "")
                manage.indentationLevel = 1
                let actions = NSMenu()
                actions.autoenablesItems = false
                actions.addItem(item)
                actions.addItem(.separator())
                for action in GatewayMenuAccountAction.available(
                    for: account, showsPriority: true
                ) {
                    let command = NSMenuItem(title: action.title, action: #selector(GatewayViewModel.manageGatewayAccount(_:)), keyEquivalent: "")
                    command.target = model
                    command.representedObject = GatewayMenuAccountCommand(action: action, account: account)
                    command.isEnabled = model.credentialTask == nil && !locked
                    if locked { command.toolTip = lockTip }
                    actions.addItem(command)
                }
                manage.submenu = actions
                list.addItem(manage)
            }
        }
    }
}

private struct GatewayAccountRow: View {
    let provider: String
    let account: GatewayAccount
    let displayIdentity: String?

    var body: some View {
        let now = Date()
        let name = [provider, displayIdentity].compactMap { $0 }.joined(separator: " · ")
        let state = account.disabled.map { $0 ? "Disabled" : "Enabled" } ?? "State unavailable"
        let quota = GatewayMenuPresentation.quotaSummary(account, now: now)
        let health = GatewayMenuPresentation.accountHealth(account, now: now)
        let healthSymbol = GatewayMenuPresentation.healthSymbolName(for: health)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let healthSymbol, let health {
                    Image(systemName: healthSymbol)
                        .font(.caption2)
                        .foregroundStyle(health.color)
                        .accessibilityHidden(true)
                } else if account.disabled == true {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(state)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            HStack(spacing: 6) {
                Text(GatewayMenuPresentation.compactCounts(account))
                    .monospacedDigit()
                    .lineLimit(1)
                if let percent = quota.percent {
                    ProgressView(value: min(100, max(0, percent)), total: 100)
                        .controlSize(.mini)
                        .tint(health?.color)
                        .frame(maxWidth: 70)
                }
                Spacer(minLength: 4)
                Text(quota.freshness).lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 11)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(health?.color ?? Color.secondary.opacity(0.4))
                .frame(width: 3)
                .accessibilityHidden(true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(GatewayMenuPresentation.accountHelp(account, now: now))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(GatewayMenuPresentation.accountAccessibilityLabel(
            provider: provider,
            account: account,
            displayIdentity: displayIdentity,
            now: now
        ))
    }
}

// MARK: - Menu bar status

/// Single health tier for the menu bar icon and summary. Each tier has its own
/// glyph so state never depends on color alone.
enum MenuHealthTier: String, Equatable, CaseIterable {
    case ok, working, degraded, error, offline

    var label: String {
        switch self {
        case .ok: "Ready"
        case .working: "Working"
        case .degraded: "Degraded"
        case .error: "Needs attention"
        case .offline: "Offline"
        }
    }
}

enum MenuStatusTint: Equatable {
    case none, green, orange, red

    var color: NSColor? {
        switch self {
        case .none: nil
        case .green: .systemGreen
        case .orange: .systemOrange
        case .red: .systemRed
        }
    }
}

struct MenuStatusInput {
    var proxyPort: Int?
    var routingState: CodexRoutingState = .enabled
    var servedCount = 0
    var lastActivityAt: Date?
    var lastActivityAlias: String?
    var tasksRunning = false
    var gatewayEnabled = true
    var gatewayPhase: GatewayRuntime.Phase = .stopped
    var gatewayStatus: GatewayStatus = .notConfigured
    /// Set while an interrupted legacy engine-switch journal blocks the gateway.
    var gatewayBlockedReason: String?
    var settingsLocked = false
    var localProxyRestoreFailed = false
    var accountCount = 0
    var eligibleAccountCount = 0
    var now = Date()
}

struct MenuStatusPresentation: Equatable {
    let tier: MenuHealthTier
    let reason: String
    let symbolName: String
    let tint: MenuStatusTint
    let summaryTitle: String
    let accessibilityDescription: String

    var usesTemplateImage: Bool { tint == .none }

    static let recentActivityWindow: TimeInterval = 90

    init(_ input: MenuStatusInput) {
        let (tier, reason) = Self.tier(input)
        self.tier = tier
        self.reason = reason
        switch tier {
        case .ok:
            symbolName = "arrow.triangle.2.circlepath.circle.fill"
            tint = .none
        case .working:
            symbolName = input.tasksRunning ? "play.circle.fill" : "bolt.horizontal.circle.fill"
            tint = .green
        case .degraded:
            symbolName = "exclamationmark.circle.fill"
            tint = .orange
        case .error:
            symbolName = "xmark.octagon.fill"
            tint = .red
        case .offline:
            symbolName = "bolt.slash.circle"
            tint = .none
        }
        summaryTitle = Self.summaryTitle(input)
        let state = reason.isEmpty ? tier.label : "\(tier.label) — \(reason)"
        accessibilityDescription = "CodexSwap, \(state)"
    }

    private static func blockedReason(_ input: MenuStatusInput) -> String? {
        guard let reason = input.gatewayBlockedReason?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reason.isEmpty else { return nil }
        return reason
    }

    private static func isRecentlyActive(_ input: MenuStatusInput) -> Bool {
        input.routingState == .enabled && input.lastActivityAt.map {
            input.now.timeIntervalSince($0) < recentActivityWindow
        } == true
    }

    static func tier(_ input: MenuStatusInput) -> (MenuHealthTier, String) {
        guard input.proxyPort != nil else { return (.offline, "proxy not running") }
        if blockedReason(input) != nil { return (.error, "gateway blocked") }
        if case .needsRepair = input.routingState { return (.error, "routing needs repair") }
        if !input.gatewayEnabled { return (.error, "gateway off") }
        if input.gatewayPhase == .crashed { return (.error, "gateway crashed") }
        if input.gatewayPhase == .starting { return (.degraded, "gateway starting") }
        if input.gatewayStatus != .reachable {
            return (.degraded, "gateway \(input.gatewayStatus.message.lowercased())")
        }
        if input.localProxyRestoreFailed { return (.degraded, "local proxy didn't start") }
        if input.accountCount > 0, input.eligibleAccountCount == 0 { return (.degraded, "no accounts available") }
        if input.tasksRunning { return (.working, "tasks running") }
        if isRecentlyActive(input) { return (.working, "routing requests") }
        return (.ok, "")
    }

    static func summaryTitle(_ input: MenuStatusInput) -> String {
        guard let port = input.proxyPort else { return "○ Offline — proxy not running" }
        if let blocked = blockedReason(input) { return "⚠ Gateway blocked — \(blocked)" }
        if case .needsRepair = input.routingState {
            return "⚠ Proxy ready — routing needs repair"
        }
        if !input.gatewayEnabled { return "⚠ Embedded gateway off — turn it on in Gateway settings" }
        let crashAction = input.settingsLocked ? "open Gateway settings" : "restart from Providers"
        switch input.gatewayPhase {
        case .crashed: return "⚠ Gateway crashed — \(crashAction)"
        case .starting: return "◌ Gateway starting…"
        case .stopped, .running:
            if input.gatewayStatus != .reachable {
                return "⚠ Gateway \(input.gatewayStatus.message.lowercased())"
            }
        }
        if input.localProxyRestoreFailed {
            return "⚠ Local proxy didn't start — open Gateway settings"
        }
        if input.accountCount > 0, input.eligibleAccountCount == 0 {
            return "⚠ Degraded — no accounts available"
        }
        switch input.routingState {
        case .disabled:
            return "● Proxy ready — routing disabled"
        case .needsRepair:
            return "⚠ Proxy ready — routing needs repair"
        case .enabled:
            if input.servedCount == 0 { return "● Ready — waiting for Codex on :\(port)" }
            if let last = input.lastActivityAt, input.now.timeIntervalSince(last) < recentActivityWindow {
                return "● Working — \(input.lastActivityAlias ?? "account") · \(ago(last, now: input.now))"
            }
            return "● Ready — idle · \(input.servedCount) served"
        }
    }

    static func ago(_ date: Date, now: Date) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 5 { return "just now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        return "\(s / 3600)h ago"
    }
}
