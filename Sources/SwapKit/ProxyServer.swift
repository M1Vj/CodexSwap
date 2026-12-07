import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import AsyncHTTPClient

enum ProxyRequestMode: Equatable, Sendable {
    static let warmupHeader = "X-CodexSwap-Warmup-Account"
    static let taskHeader = "X-CodexSwap-Task-Accounts"
    static let taskRunHeader = "X-CodexSwap-Task-Run"

    case normal
    case warmup(alias: String)
    case task(allowed: [String], runID: String? = nil)

    init(headers: HTTPHeaders) {
        if let alias = headers.first(name: Self.warmupHeader), !alias.isEmpty {
            self = .warmup(alias: alias)
        } else if let value = headers.first(name: Self.taskHeader) {
            let allowed = value
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let runID = headers.first(name: Self.taskRunHeader)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
            self = allowed.isEmpty ? .normal : .task(allowed: allowed, runID: runID)
        } else {
            self = .normal
        }
    }

    var isWarmup: Bool {
        if case .warmup = self { return true }
        return false
    }

    var isTask: Bool {
        if case .task = self { return true }
        return false
    }

    var taskRunID: String? {
        guard case .task(_, let runID) = self else { return nil }
        return runID
    }
}

private func telemetryCategory(for mode: ProxyRequestMode) -> UsageTelemetryRequestCategory {
    if mode.isWarmup { return .warmup }
    if mode.isTask { return .taskBoard }
    return .interactive
}

struct TopLevelRequestMetadata {
    var model: String?
    var clientMetadata: [String: Any]?
}

func scanTopLevelRequestMetadata(from data: Data, maxScanBytes: Int = 1_048_576) -> TopLevelRequestMetadata {
    var result = TopLevelRequestMetadata()
    let limit = min(data.endIndex, data.startIndex + maxScanBytes)
    guard (limit - data.startIndex) > 2 else { return result }

    var idx = data.startIndex
    while idx < limit && (data[idx] == 0x20 || data[idx] == 0x09 || data[idx] == 0x0A || data[idx] == 0x0D) {
        idx += 1
    }
    guard idx < limit, data[idx] == 0x7B else { return result }
    idx += 1

    while idx < limit {
        while idx < limit && (data[idx] == 0x20 || data[idx] == 0x09 || data[idx] == 0x0A || data[idx] == 0x0D || data[idx] == 0x2C) {
            idx += 1
        }
        guard idx < limit, data[idx] != 0x7D else { break }
        guard data[idx] == 0x22 else { break }

        idx += 1
        let keyStart = idx
        var keyEscaped = false
        while idx < limit {
            if keyEscaped {
                keyEscaped = false
            } else if data[idx] == 0x5C {
                keyEscaped = true
            } else if data[idx] == 0x22 {
                break
            }
            idx += 1
        }
        guard idx < limit, data[idx] == 0x22 else { break }
        let keyData = data[keyStart..<idx]
        idx += 1

        while idx < limit && (data[idx] == 0x20 || data[idx] == 0x09 || data[idx] == 0x0A || data[idx] == 0x0D) {
            idx += 1
        }
        guard idx < limit, data[idx] == 0x3A else { break }
        idx += 1

        while idx < limit && (data[idx] == 0x20 || data[idx] == 0x09 || data[idx] == 0x0A || data[idx] == 0x0D) {
            idx += 1
        }
        guard idx < limit else { break }

        let key = String(decoding: keyData, as: UTF8.self)

        if key == "model" {
            if data[idx] == 0x22 {
                idx += 1
                let valStart = idx
                var valEscaped = false
                while idx < limit {
                    if valEscaped {
                        valEscaped = false
                    } else if data[idx] == 0x5C {
                        valEscaped = true
                    } else if data[idx] == 0x22 {
                        break
                    }
                    idx += 1
                }
                if idx < limit && data[idx] == 0x22 {
                    result.model = String(decoding: data[valStart..<idx], as: UTF8.self)
                    idx += 1
                }
            } else {
                while idx < limit && data[idx] != 0x2C && data[idx] != 0x7D { idx += 1 }
            }
        } else if key == "client_metadata" {
            if data[idx] == 0x7B {
                let objStart = idx
                var objDepth = 0
                var inStr = false
                var strEsc = false
                while idx < limit {
                    let b = data[idx]
                    if inStr {
                        if strEsc {
                            strEsc = false
                        } else if b == 0x5C {
                            strEsc = true
                        } else if b == 0x22 {
                            inStr = false
                        }
                    } else {
                        if b == 0x22 {
                            inStr = true
                        } else if b == 0x7B {
                            objDepth += 1
                        } else if b == 0x7D {
                            objDepth -= 1
                            if objDepth == 0 {
                                idx += 1
                                break
                            }
                        }
                    }
                    idx += 1
                }
                if objDepth == 0 {
                    let metadataSlice = data[objStart..<idx]
                    if let obj = try? JSONSerialization.jsonObject(with: metadataSlice) as? [String: Any] {
                        result.clientMetadata = obj
                    }
                }
            } else {
                while idx < limit && data[idx] != 0x2C && data[idx] != 0x7D { idx += 1 }
            }
        } else {
            if result.model != nil && result.clientMetadata != nil {
                break
            }
            if data[idx] == 0x22 {
                idx += 1
                var inEsc = false
                while idx < limit {
                    if inEsc { inEsc = false }
                    else if data[idx] == 0x5C { inEsc = true }
                    else if data[idx] == 0x22 { idx += 1; break }
                    idx += 1
                }
            } else if data[idx] == 0x7B || data[idx] == 0x5B {
                let openChar = data[idx]
                let closeChar: UInt8 = openChar == 0x7B ? 0x7D : 0x5D
                var nestDepth = 0
                var inStr = false
                var inEsc = false
                while idx < limit {
                    let b = data[idx]
                    if inStr {
                        if inEsc { inEsc = false }
                        else if b == 0x5C { inEsc = true }
                        else if b == 0x22 { inStr = false }
                    } else {
                        if b == 0x22 { inStr = true }
                        else if b == openChar { nestDepth += 1 }
                        else if b == closeChar {
                            nestDepth -= 1
                            if nestDepth == 0 { idx += 1; break }
                        }
                    }
                    idx += 1
                }
            } else {
                while idx < limit && data[idx] != 0x2C && data[idx] != 0x7D { idx += 1 }
            }
        }
    }
    return result
}

private func telemetryModel(from body: Data) -> String {
    let scanned = scanTopLevelRequestMetadata(from: body)
    if let model = scanned.model {
        return UsageTelemetryAttemptEvent.normalizeModel(model)
    }
    guard body.count <= 1_048_576,
          let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          let raw = object["model"] as? String else { return "other" }
    return UsageTelemetryAttemptEvent.normalizeModel(raw)
}

private func accessTokenExpired(_ accessToken: String, now: Date = Date()) -> Bool {
    guard let expiry = JWT.expiry(accessToken) else { return false }
    return expiry <= now
}

private func isRetryableFreshCredential(_ snapshot: Account, _ current: Account, now: Date = Date()) -> Bool {
    snapshot.telemetryID == current.telemetryID
        && snapshot.alias == current.alias
        && snapshot.accountID == current.accountID
        && snapshot.accessToken != current.accessToken
        && !accessTokenExpired(current.accessToken, now: now)
        && current.isEligible(now: now)
}

enum ExhaustionDecision: Equatable, Sendable {
    case retryCurrent
    case switchTo(String)
    case stopAndNotify
}

struct ExhaustionPolicyHandler: Sendable {
    typealias Reset = @Sendable (String) async -> ResetAttemptResult
    private let reset: Reset

    init(reset: @escaping Reset) { self.reset = reset }

    func decide(settings: Settings, mode: ProxyRequestMode, currentAlias: String, alternativeAlias: String?) async -> ExhaustionDecision {
        let policy = mode.isTask ? settings.taskBoardExhaustionPolicy : settings.interactiveExhaustionPolicy
        return await decide(policy: policy, currentAlias: currentAlias, alternativeAlias: alternativeAlias)
    }

    func decide(
        settings: Settings,
        mode: ProxyRequestMode,
        currentAlias: String,
        resolveAlternative: @Sendable () async -> Account?
    ) async -> (decision: ExhaustionDecision, alternative: Account?) {
        let policy = mode.isTask ? settings.taskBoardExhaustionPolicy : settings.interactiveExhaustionPolicy
        if policy == .stopAndNotify { return (.stopAndNotify, nil) }
        if policy == .switchFirst, let alternative = await resolveAlternative() {
            return (.switchTo(alternative.alias), alternative)
        }
        let result = await reset(currentAlias)
        if case .reset = result { return (.retryCurrent, nil) }
        if result == .alreadyRedeemed { return (.retryCurrent, nil) }
        if result == .ambiguousFailure || result == .cancelled { return (.stopAndNotify, nil) }
        if policy == .resetCurrentFirst, let alternative = await resolveAlternative() {
            return (.switchTo(alternative.alias), alternative)
        }
        return (.stopAndNotify, nil)
    }

    func decide(policy: QuotaExhaustionPolicy, currentAlias: String, alternativeAlias: String?) async -> ExhaustionDecision {
        if policy == .stopAndNotify { return .stopAndNotify }
        if policy == .switchFirst, let alternativeAlias { return .switchTo(alternativeAlias) }
        let result = await reset(currentAlias)
        if case .reset = result { return .retryCurrent }
        if result == .alreadyRedeemed { return .retryCurrent }
        if result == .ambiguousFailure || result == .cancelled { return .stopAndNotify }
        if policy == .resetCurrentFirst, let alternativeAlias { return .switchTo(alternativeAlias) }
        return .stopAndNotify
    }
}

func taskTurnKey(for mode: ProxyRequestMode) -> String? {
    guard case .task(let allowed, let runID) = mode else { return nil }
    return runID ?? allowed.joined(separator: ",")
}

func refusesInteractiveTraffic(mode: ProxyRequestMode, routingEnabled: Bool) -> Bool {
    mode == .normal && !routingEnabled
}

/// Upper bound for the advisory `Retry-After` value. The longest quota window a
/// Codex plan reports is one week, so anything beyond it is clock skew or a
/// corrupt reset timestamp rather than a real wait.
let maxNoEligibleAccountRetryAfterSeconds = 604_800

/// Whether one account is a candidate for the current routing mode. Mirrors the
/// structural half of `Account.isEligible(now:)` (archived, routing disabled,
/// missing token, or a pending login never recover on a timer) plus the mode
/// scoping `reserveProxyAccount` applies before selection.
func isNoEligibleAccountCandidate(_ account: Account, mode: ProxyRequestMode) -> Bool {
    guard account.isRoutableIgnoringCooldown else { return false }
    switch mode {
    case .normal:
        return true
    case .warmup(let alias):
        return account.alias == alias
    case .task(let allowed, _):
        return allowed.contains(account.alias)
    }
}

/// A retained usage window that currently forbids routing. Soft rotation
/// thresholds are intentionally absent: `AccountStore.bestEligible` falls back to
/// the best over-threshold account, so only a fully consumed window or a reached
/// configured hard cap actually stops traffic.
func usageWindowBlocksRouting(_ window: UsageWindow, account: Account) -> Bool {
    if window.usedPercent >= 100 { return true }
    let caps = account.usageLimitSettings
    guard caps.enabled else { return false }
    if window.isFiveHourUsageWindow, window.usedPercent >= caps.fiveHourPercent { return true }
    if window.isWeeklyUsageWindow, window.usedPercent >= caps.weeklyPercent { return true }
    return false
}

/// The instant a single account becomes routable again, or `nil` when it is not
/// blocked at all or its recovery cannot be predicted (a blocking window with no
/// reset timestamp, or a structural block the caller already filtered out).
func noEligibleAccountRecoveryDate(_ account: Account, now: Date) -> Date? {
    var deadlines: [Date] = []
    if let cooldown = account.cooldownUntil(now: now) { deadlines.append(cooldown) }
    for window in account.usage where usageWindowBlocksRouting(window, account: account) {
        // A cap with no reset date has no predictable recovery. Never invent one:
        // the whole account drops out instead of producing a fabricated delay.
        guard let resetAt = window.resetAt else { return nil }
        // A reset already in the past means the retained reading is stale; the
        // window has rolled over and no longer blocks.
        if resetAt > now { deadlines.append(resetAt) }
    }
    return deadlines.max()
}

/// Seconds a client should wait before retrying after the proxy answers
/// `503 CodexSwap has no eligible account`.
///
/// Returns the earliest moment any candidate account becomes routable again,
/// rounded up to whole seconds and clamped to a sane positive range. `nil` means
/// no candidate has a finite future recovery (all archived, routing disabled,
/// awaiting login, missing tokens, or holding a cap with no reset date), in which
/// case the response carries no `Retry-After` and keeps today's behavior.
func noEligibleAccountRetryAfterSeconds(
    accounts: [Account],
    mode: ProxyRequestMode,
    now: Date = Date()
) -> Int? {
    var earliest: Date?
    for account in accounts where isNoEligibleAccountCandidate(account, mode: mode) {
        guard let recovery = noEligibleAccountRecoveryDate(account, now: now) else { continue }
        if let current = earliest {
            earliest = min(current, recovery)
        } else {
            earliest = recovery
        }
    }
    guard let earliest else { return nil }
    let seconds = Int(ceil(earliest.timeIntervalSince(now)))
    return min(maxNoEligibleAccountRetryAfterSeconds, max(1, seconds))
}

func isWebSocketPrewarmRequest(headers: HTTPHeaders, method: HTTPMethod, path: String) -> Bool {
    guard method == .GET, splitPathQuery(path).0.hasSuffix("/responses") else { return false }
    return headers[canonicalForm: "upgrade"].contains { value in
        value.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("websocket") == .orderedSame
        }
    }
}

func proxyRequestMode(headers: HTTPHeaders, method: HTTPMethod, path: String, loopbackOnly: Bool) -> ProxyRequestMode {
    guard loopbackOnly, method == .POST, path.hasSuffix("/responses") else { return .normal }
    return ProxyRequestMode(headers: headers)
}

/// Bounds request-body aggregation for management requests and the two JSON
/// endpoints that can carry large Responses or Chat Completions payloads.
/// AlphaBridge has a separate, smaller model-resolution cap; this ceiling
/// protects ordinary OpenAI models without changing their existing contract.
func proxyRequestBodyAggregationLimit(method: HTTPMethod, path: String) -> Int? {
    let rawPath = splitPathQuery(path).0
    if QuotaHubBridge.isManagementPath(rawPath) {
        return QuotaHubBridge.maxRequestBodyBytes
    }
    guard method == .POST else { return nil }
    guard rawPath.hasSuffix("/responses") || rawPath.hasSuffix("/chat/completions") else {
        return nil
    }
    return ProxyServer.maxCandidateRequestBodyBytes
}

func proxyRequestBodyExceedsAggregationLimit(_ head: HTTPRequestHead) -> Bool {
    guard let limit = proxyRequestBodyAggregationLimit(method: head.method, path: head.uri),
          let rawLength = head.headers.first(name: "Content-Length") else {
        return false
    }
    let value = rawLength.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.allSatisfy({ $0.isNumber }) else { return false }
    guard let declared = Int64(value) else { return true }
    return declared > Int64(limit)
}

/// Incrementally collects one request body without ever appending a chunk that
/// would exceed the configured limit.
struct ProxyRequestBodyAccumulator {
    private let limit: Int
    private var buffer = ByteBuffer()

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    var bytes: Data { Data(buffer.readableBytesView) }

    mutating func append(_ chunk: ByteBuffer) -> Bool {
        guard chunk.readableBytes <= limit - buffer.readableBytes else { return false }
        buffer.writeImmutableBuffer(chunk)
        return true
    }
}

func selectProxyAccount(
    store: AccountStore,
    mode: ProxyRequestMode,
    primaryThreshold: Int = Int.max,
    secondaryThreshold: Int = Int.max,
    preferredTaskAlias: String? = nil,
    hardPinnedTaskAlias: String? = nil,
    preferredInteractiveAlias: String? = nil,
    now: Date = Date()
) async -> Account? {
    switch mode {
    case .normal:
        if let preferredInteractiveAlias,
           let pinned = await store.account(preferredInteractiveAlias),
           pinned.isEligible(now: now) {
            return pinned
        }
        // Session-keyed Responses requests use `reserveInteractiveAccount`, which
        // spreads distinct turns atomically. If no turn key is available, keep
        // overlapping work on the active account instead of treating it as a new
        // parallel session and changing accounts without an upstream failure.
        return await store.current(now: now)
    case .warmup(let alias):
        guard let account = await store.hydrateFromManagedHome(alias),
              account.isEligible(now: now),
              !account.isAccessTokenExpired(now: now) else { return nil }
        return account
    case .task(let allowed, _):
        for alias in allowed {
            _ = await store.hydrateFromManagedHome(alias)
        }
        // Round-robin turn stickiness: requests inside the same turn stay on one account
        // (per-account prompt caches upstream), but an account that crossed its threshold
        // loses the turn, matching how proactive rotation ignores turn boundaries.
        if let pinned = hardPinnedTaskAlias, allowed.contains(pinned),
           let account = await store.account(pinned), account.isEligible(now: now) {
            await store.touchLastUsed(pinned, now: now)
            return account
        }
        if let preferred = preferredTaskAlias, allowed.contains(preferred),
           let sticky = await store.account(preferred), sticky.isEligible(now: now),
           sticky.isWithinRotationThresholds(primaryPercent: primaryThreshold, secondaryPercent: secondaryThreshold) {
            await store.touchLastUsed(preferred, now: now)
            return sticky
        }
        guard let account = await store.bestEligible(
            among: allowed,
            primaryThreshold: primaryThreshold,
            secondaryThreshold: secondaryThreshold,
            avoidingLeased: true,
            now: now
        ) else { return nil }
        await store.touchLastUsed(account.alias, now: now)
        return account
    }
}

/// Selects and acquires the initial routing lease before returning. AccountStore
/// performs the unpinned choice and lease increment in one actor transaction.
func reserveProxyAccount(
    store: AccountStore,
    mode: ProxyRequestMode,
    requestModel: String = "other",
    primaryThreshold: Int = Int.max,
    secondaryThreshold: Int = Int.max,
    preferredTaskAlias: String? = nil,
    hardPinnedTaskAlias: String? = nil,
    now: Date = Date()
) async -> Account? {
    switch mode {
    case .normal:
        if await store.stickyAlias() != nil {
            return await store.reserveCurrent(avoidingLeased: false, now: now)
        }
        if await store.currentDrainingHoldAlias() != nil {
            return await store.reserveCurrent(avoidingLeased: false, now: now)
        }
        if requestModel == "gpt-5.6-luna",
           let opportunity = await store.reserveLunaOpportunity(now: now) {
            return opportunity
        }
        // Distinct interactive sessions are lease-aware before reaching this
        // fallback. Unkeyed overlap belongs to the current default session and
        // must not rotate merely because that account already has work in flight.
        return await store.reserveCurrent(now: now)
    case .warmup(let alias):
        guard let hydrated = await store.hydrateFromManagedHome(alias),
              hydrated.isEligible(now: now),
              !hydrated.isAccessTokenExpired(now: now) else { return nil }
        return await store.reserveEligible(alias, now: now)
    case .task(let allowed, _):
        for alias in allowed {
            _ = await store.hydrateFromManagedHome(alias)
        }
        if let pinned = hardPinnedTaskAlias, allowed.contains(pinned),
           let account = await store.reserveEligible(pinned, now: now) {
            await store.touchLastUsed(pinned, now: now)
            return account
        }
        if let preferred = preferredTaskAlias, allowed.contains(preferred),
           let sticky = await store.account(preferred), sticky.isEligible(now: now),
           sticky.isWithinRotationThresholds(primaryPercent: primaryThreshold, secondaryPercent: secondaryThreshold),
           let account = await store.reserveEligible(preferred, now: now) {
            await store.touchLastUsed(preferred, now: now)
            return account
        }
        return await store.reserveBestEligible(
            among: allowed,
            primaryThreshold: primaryThreshold,
            secondaryThreshold: secondaryThreshold,
            avoidingLeased: true,
            now: now
        )
    }
}

/// Runs one routed attempt while holding an in-memory account lease. The lease
/// spans the operation's complete response lifecycle, including body streaming,
/// and is released on both success and failure so an archive tick can never race
/// an in-flight upstream request or strand a failover alias.
func withRoutingLease<T>(
    store: AccountStore,
    alias: String,
    operation: @Sendable () async throws -> T
) async rethrows -> T {
    if !(await store.consumeRoutingReservation(alias)) {
        await store.acquireRoutingLease(alias)
    }
    do {
        let result = try await operation()
        await store.releaseRoutingLease(alias)
        return result
    } catch {
        await store.releaseRoutingLease(alias)
        throw error
    }
}

func proxyUpstreamHeaders(
    _ incoming: HTTPHeaders,
    account: Account,
    forceIdentityEncoding: Bool = false
) -> HTTPHeaders {
    var headers = incoming
    headers.remove(name: "Host")
    headers.remove(name: "Connection")
    headers.remove(name: "Proxy-Connection")
    headers.remove(name: ProxyRequestMode.warmupHeader)
    headers.remove(name: ProxyRequestMode.taskHeader)
    headers.remove(name: ProxyRequestMode.taskRunHeader)
    if forceIdentityEncoding {
        headers.replaceOrAdd(name: "Accept-Encoding", value: "identity")
    }
    headers.replaceOrAdd(name: "Authorization", value: "Bearer \(account.accessToken)")
    if !account.accountID.isEmpty {
        headers.replaceOrAdd(name: "ChatGPT-Account-Id", value: account.accountID)
    } else {
        headers.remove(name: "ChatGPT-Account-Id")
    }
    return headers
}

/// Token totals extracted from one completed upstream response.
public struct ProxyUsageSample: Sendable, Equatable {
    public let model: String
    public let inputTokens: Int
    public let cachedInputTokens: Int
    public let cacheWriteInputTokens: Int
    public let cachedInputPresence: TokenFieldPresence
    public let cacheWriteInputPresence: TokenFieldPresence
    public let outputTokens: Int

    public init(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        cacheWriteInputTokens: Int = 0,
        outputTokens: Int,
        cachedInputPresence: TokenFieldPresence = .present,
        cacheWriteInputPresence: TokenFieldPresence? = nil
    ) {
        self.model = model
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
        self.cachedInputPresence = cachedInputPresence
        self.cacheWriteInputPresence = cacheWriteInputPresence
            ?? (cacheWriteInputTokens > 0 ? .present : .absent)
        self.outputTokens = outputTokens
    }

    public var cacheReadPresence: TokenFieldPresence { cachedInputPresence }
    public var cacheWritePresence: TokenFieldPresence { cacheWriteInputPresence }
}

public struct ProxyEvent: Sendable {
    public enum Kind: Sendable { case rotated, exhausted, needsLogin, refreshed, tokensUpdated, served, usage }
    public let kind: Kind
    public let from: String?
    public let to: String?
    public let limit: String?
    public let resetAt: Date?
    public let runID: String?
    /// Present only for `.usage` events.
    public let usage: ProxyUsageSample?

    public init(
        kind: Kind,
        from: String?,
        to: String?,
        limit: String?,
        resetAt: Date?,
        runID: String? = nil,
        usage: ProxyUsageSample? = nil
    ) {
        self.kind = kind
        self.from = from
        self.to = to
        self.limit = limit
        self.resetAt = resetAt
        self.runID = runID
        self.usage = usage
    }

    static func taskScoped(
        kind: Kind,
        from: String?,
        to: String?,
        limit: String?,
        resetAt: Date?,
        mode: ProxyRequestMode
    ) -> ProxyEvent {
        ProxyEvent(
            kind: kind,
            from: from,
            to: to,
            limit: limit,
            resetAt: resetAt,
            runID: mode.taskRunID
        )
    }
}

public protocol ProxyEventSink: Sendable {
    func handle(_ event: ProxyEvent) async
}

public struct NullEventSink: ProxyEventSink {
    public init() {}
    public func handle(_ event: ProxyEvent) async {}
}

private func normalizedTurnValue(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty,
          normalized.utf8.count <= 4_096,
          normalized.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
        return nil
    }
    return normalized
}

private func namespacedInteractiveKey(namespace: String, value: Any?) -> String? {
    guard let value = value as? String,
          let normalized = normalizedTurnValue(value) else { return nil }
    return "\(namespace):\(normalized)"
}

private func structuredInteractiveKey(from value: Any?) -> String? {
    if let metadata = value as? [String: Any] {
        if let threadKey = namespacedInteractiveKey(namespace: "thread", value: metadata["thread_id"]) {
            return threadKey
        }
        if let sessionKey = namespacedInteractiveKey(namespace: "session", value: metadata["session_id"]) {
            return sessionKey
        }
        return nil
    }
    guard let encoded = value as? String,
          let data = encoded.data(using: .utf8),
          data.count <= 1_048_576,
          let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return structuredInteractiveKey(from: metadata)
}

func interactiveTurnKey(headers: HTTPHeaders, body: Data) -> String? {
    var bodyLegacy: String?
    let scanned = scanTopLevelRequestMetadata(from: body)
    let metadata = scanned.clientMetadata
        ?? (body.count <= 1_048_576 ? (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["client_metadata"] as? [String: Any] : nil)
    if let metadata {
        if let threadKey = namespacedInteractiveKey(namespace: "thread", value: metadata["thread_id"]) {
            return threadKey
        }
        if let sessionKey = namespacedInteractiveKey(namespace: "session", value: metadata["session_id"]) {
            return sessionKey
        }
        if let structuredKey = structuredInteractiveKey(from: metadata["x-codex-turn-metadata"]) {
            return structuredKey
        }
        bodyLegacy = normalizedTurnValue(metadata["x-codex-turn-metadata"] as? String)
    }
    if let bodyLegacy { return bodyLegacy }
    if let structuredKey = structuredInteractiveKey(from: headers.first(name: "x-codex-turn-metadata")) {
        return structuredKey
    }
    return normalizedTurnValue(headers.first(name: "x-codex-turn-metadata"))
        ?? normalizedTurnValue(headers.first(name: "x-codex-turn-state"))
}

struct InteractiveTurnPins {
    private struct Entry { var alias: String; var at: Date }
    private var entries: [String: Entry] = [:]
    private let maxCount: Int
    private let maxAge: TimeInterval

    init(maxCount: Int = 512, maxAge: TimeInterval = 86_400) {
        self.maxCount = max(1, maxCount)
        self.maxAge = max(1, maxAge)
    }

    var count: Int { entries.count }

    mutating func alias(for key: String, now: Date = Date()) -> String? {
        cleanup(now: now, preserving: key)
        guard var entry = entries[key] else { return nil }
        entry.at = now
        entries[key] = entry
        return entry.alias
    }

    mutating func bind(_ key: String, alias: String, now: Date = Date(), preserving currentKey: String?) {
        entries[key] = Entry(alias: alias, at: now)
        cleanup(now: now, preserving: currentKey ?? key)
    }

    private mutating func cleanup(now: Date, preserving currentKey: String?) {
        let cutoff = now.addingTimeInterval(-maxAge)
        entries = entries.filter { key, entry in key == currentKey || entry.at >= cutoff }
        while entries.count > maxCount {
            guard let oldest = entries
                .filter({ $0.key != currentKey })
                .min(by: { $0.value.at < $1.value.at })?.key else { break }
            entries.removeValue(forKey: oldest)
        }
    }
}

actor InteractiveTurnSelector {
    typealias Selection = @Sendable () async -> String?

    struct Result: Sendable {
        let alias: String
        let leaseReservedBySelection: Bool
    }

    private var pins: InteractiveTurnPins
    private var inflight: [String: (id: UUID, task: Task<Result?, Never>)] = [:]
    private var serializedTail: Task<Void, Never>?
    private let maxInflight: Int

    init(maxCount: Int = 512, maxAge: TimeInterval = 86_400) {
        pins = InteractiveTurnPins(maxCount: maxCount, maxAge: maxAge)
        maxInflight = max(1, maxCount)
    }

    func pinnedAlias(for key: String) -> String? {
        pins.alias(for: key)
    }

    func bind(_ key: String, alias: String, preserving currentKey: String?) {
        pins.bind(key, alias: alias, preserving: currentKey)
    }

    func inflightCount() -> Int { inflight.count }

    func selectAlias(for key: String, selection: @escaping Selection) async -> String? {
        await selectAliasWithReservation(for: key, selection: selection)?.alias
    }

    func selectAliasWithReservation(for key: String, selection: @escaping Selection) async -> Result? {
        if let pinned = pins.alias(for: key) {
            return Result(alias: pinned, leaseReservedBySelection: false)
        }
        if let running = inflight[key], let result = await running.task.value {
            return Result(alias: result.alias, leaseReservedBySelection: false)
        }
        guard inflight.count < maxInflight else { return nil }

        let id = UUID()
        let predecessor = serializedTail
        let task = Task<Result?, Never> { [weak self] in
            _ = await predecessor?.value
            guard let self else { return nil }
            return await self.performNewSelection(for: key, selection: selection)
        }
        inflight[key] = (id, task)
        serializedTail = Task { _ = await task.value }

        let result = await task.value
        if inflight[key]?.id == id { inflight.removeValue(forKey: key) }
        return result
    }

    private func performNewSelection(for key: String, selection: Selection) async -> Result? {
        // The key can become pinned while this operation waits behind another new turn.
        if let pinned = pins.alias(for: key) {
            return Result(alias: pinned, leaseReservedBySelection: false)
        }
        guard let alias = await selection() else { return nil }
        pins.bind(key, alias: alias, preserving: key)
        return Result(alias: alias, leaseReservedBySelection: true)
    }
}

struct TaskRunPins {
    private var aliases: [String: String] = [:]
    private var insertionOrder: [String] = []
    private let maxCount: Int
    var count: Int { aliases.count }

    init(maxCount: Int = 512) {
        self.maxCount = max(1, maxCount)
    }

    private func normalized(_ value: String, maxBytes: Int) -> String? {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, result.utf8.count <= maxBytes else { return nil }
        return result
    }

    mutating func pin(runID: String, alias: String) {
        guard let runID = normalized(runID, maxBytes: 128),
              let alias = normalized(alias, maxBytes: 256) else { return }
        if aliases[runID] == nil {
            insertionOrder.append(runID)
        }
        aliases[runID] = alias
        while aliases.count > maxCount, let oldest = insertionOrder.first {
            insertionOrder.removeFirst()
            aliases.removeValue(forKey: oldest)
        }
    }
    mutating func update(runID: String, alias: String) {
        guard let runID = normalized(runID, maxBytes: 128), aliases[runID] != nil,
              let alias = normalized(alias, maxBytes: 256) else { return }
        aliases[runID] = alias
    }
    mutating func unpin(runID: String) {
        guard let runID = normalized(runID, maxBytes: 128) else { return }
        aliases.removeValue(forKey: runID)
        insertionOrder.removeAll { $0 == runID }
    }
    func alias(for runID: String) -> String? {
        guard let runID = normalized(runID, maxBytes: 128) else { return nil }
        return aliases[runID]
    }
}

// Kept as a compatibility seam for persisted/test migration only. Proxy routing no
// longer uses idle-age task turns; run lifecycle pins are authoritative instead.
typealias TaskTurn = (alias: String, at: Date)
func pruneTaskTurns(_ turns: inout [String: TaskTurn], olderThan cutoff: Date) {
    turns = turns.filter { $0.value.at >= cutoff }
}

/// Serializes forced refreshes per alias and suppresses a re-refresh whose prior new token still failed.
actor RefreshBurnGuard {
    private var suppressedUntil: [String: (token: String, until: Date)] = [:]
    private let window: TimeInterval = 60

    func suppressed(alias: String, refreshToken: String, now: Date) -> Bool {
        guard let rec = suppressedUntil[alias] else { return false }
        return rec.token == refreshToken && rec.until > now
    }
    func markUnhelpful(alias: String, refreshToken: String, now: Date) {
        suppressedUntil[alias] = (refreshToken, now.addingTimeInterval(window))
    }
    func clear(alias: String) { suppressedUntil[alias] = nil }
}

/// Shares upstream Retry-After backoff across all requests served by one proxy.
/// Cloudflare edge 429s are often transient and lack Codex's usage-limit JSON;
/// without a shared gate, concurrent clients retry together and extend the throttle.
actor UpstreamRateLimitBackoff {
    private var blockedUntil = Date.distantPast
    private let maximumDelay: TimeInterval = 30

    func waitIfNeeded(now: Date = Date()) async {
        let delay = min(max(0, blockedUntil.timeIntervalSince(now)), maximumDelay)
        guard delay > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    func note(retryAfter: TimeInterval, now: Date = Date()) {
        guard retryAfter.isFinite, retryAfter >= 0 else { return }
        let deadline = now.addingTimeInterval(min(retryAfter, maximumDelay))
        if deadline > blockedUntil { blockedUntil = deadline }
    }
}

private enum ProxyAttemptResult: Sendable {
    case completed(outcome: UsageTelemetryRootOutcome, status: Int?)
    case retry(account: Account, tokenRefreshed: Bool, exhaustionHandled: Bool, finalReplay: Bool)
    case retryOnSuccessfulSelection(account: Account, tokenRefreshed: Bool, exhaustionHandled: Bool, finalReplay: Bool)
    case retryTransient(account: Account, retries: Int)
}

private enum ProxyStreamRelayFailure: Error {
    case upstreamBody(cancelled: Bool)
    case downstreamHead(cancelled: Bool)
    case downstreamBody(cancelled: Bool)
    case downstreamEnd(cancelled: Bool)

    var diagnostic: (outcome: DiagnosticOutcome, code: DiagnosticCode) {
        switch self {
        case .upstreamBody(let cancelled):
            return cancelled ? (.cancelled, .none) : (.failed, .network)
        case .downstreamHead(let cancelled), .downstreamBody(let cancelled), .downstreamEnd(let cancelled):
            return cancelled ? (.cancelled, .none) : (.failed, .unknown)
        }
    }

    var rootOutcome: UsageTelemetryRootOutcome {
        diagnostic.outcome == .cancelled ? .cancelled : .failure
    }

}

/// Tracks account aliases already attempted by one root request. The tracker is
/// intentionally scoped to `serveRequest`, rather than the proxy actor, so
/// concurrent roots cannot exclude one another's accounts.
private actor ProxyAttemptedAccounts {
    private var aliases: Set<String>
    private var candidateAliases: Set<String>

    init(initialAlias: String, candidateAliases: Set<String>) {
        aliases = [initialAlias]
        self.candidateAliases = candidateAliases
        self.candidateAliases.insert(initialAlias)
    }

    func untried(_ candidates: [String]) -> [String] {
        candidates.filter { !aliases.contains($0) }
    }

    func claim(_ alias: String) -> Bool {
        let inserted = aliases.insert(alias).inserted
        if inserted {
            candidateAliases.insert(alias)
        }
        return inserted
    }

    func maxAttempts() -> Int {
        max(8, candidateAliases.count * 4)
    }
}

public actor ProxyServer {
    enum LifecycleError: Error {
        case alreadyStopped
    }

    struct ShutdownTrackingSnapshot: Equatable, Sendable {
        let tasks: Int
        let channels: Int
        let waiters: Int
    }

    public struct Config: Sendable {
        public var host: String = "127.0.0.1"
        public var port: Int = 0
        public var upstream: URL = URL(string: "https://chatgpt.com")!
        public var apiUpstream: URL = URL(string: "https://api.openai.com")!
        var gatewayRoute: (@Sendable () async -> GatewayProxyRoute)?
        var dispatcherCatalog = DispatcherCatalogCache.shared
        var bridgedMaxBodyBytes: Int = AlphaBridge.maxBodyBytes
        var zstdDecompress: @Sendable (Data, Int) -> ZstdRuntime.DecompressResult = ZstdRuntime.decompressResult
        var servedEventCoalesceInterval: TimeInterval = 30
        public init() {}
    }

    /// Global aggregation ceiling for candidate JSON endpoints. This is
    /// intentionally distinct from `AlphaBridge.maxBodyBytes`, which applies
    /// only after a bridged model has been resolved. Matches upstream Cloudflare
    /// and OpenAI gateway default request body ceiling of 100 MB.
    static let maxCandidateRequestBodyBytes = 100 * 1024 * 1024

    private let store: AccountStore
    private let settingsProvider: @Sendable () async -> Settings
    private let routingEnabledProvider: @Sendable () async -> Bool
    private let sink: ProxyEventSink
    private let exhaustionHandler: ExhaustionPolicyHandler
    private let freshAlternative: @Sendable (_ currentAlias: String, _ allowedAliases: [String]?) async -> Account?
    private let standaloneCredentialRenewal: @Sendable (Account, Bool) async -> StandaloneCredentialRenewalResult
    private let telemetry: UsageTelemetryStore?
    private let diagnosticsLog: DiagnosticsLog
    private let bridgedUsageStore: BridgedUsageStore
    private let routingLog: RoutingDecisionLog
    private let config: Config
    private let group: MultiThreadedEventLoopGroup
    private let httpClient: HTTPClient
    private let bridgedHTTPClient: HTTPClient
    private let gatewayHTTPClient: HTTPClient?
    private let gatewayRoute: (@Sendable () async -> GatewayProxyRoute)?
    private let gatewayWarmupAccount: (@Sendable (String) async -> Account?)?
    private let quotaHubBridge: QuotaHubBridge?
    private let burn = RefreshBurnGuard()
    private let upstreamRateLimitBackoff = UpstreamRateLimitBackoff()

    private var boundPort: Int?
    private var serving = false
    private var serverChannel: Channel?
    private var serverTask: Task<Void, Never>?
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    private var connectionChannels: [UUID: Channel] = [:]
    private var connectionTrackingWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var startTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    private var httpClientShutdown = false
    private var eventLoopGroupShutdown = false
    private var lifecycleAfterBindTestHook: (@Sendable () async -> Void)?
    private var lifecycleStopCommittedTestHook: (@Sendable () async -> Void)?
    private var lifecycleStartCallerTestHook: (@Sendable () async -> Void)?
    private var authRecoveryReadTestHook: (@Sendable () async -> Void)?
    private var gatewayCancellationClosedTestHook: (@Sendable () -> Void)?
    static let gatewayActivityAlias = "gateway"

    private let verbose: Bool
    private var servedCount = 0
    private var lastActivityAt: Date?
    private var lastActivityAlias: String?
    private var lastServedEventAt: ContinuousClock.Instant?
    private var lastServedEventRunID: String?
    private let interactiveSelector = InteractiveTurnSelector()
    private var recordedTelemetryAttempts: [UUID: Set<Int>] = [:]
    private var pendingGatewayTerminals: Set<UUID> = []
    private var taskRunPins = TaskRunPins()

    public struct Activity: Sendable {
        public let servedCount: Int
        public let lastAt: Date?
        public let lastAlias: String?
    }
    public func activity() -> Activity {
        Activity(servedCount: servedCount, lastAt: lastActivityAt, lastAlias: lastActivityAlias)
    }
    private func recordActivity(_ alias: String, at now: Date = Date()) {
        servedCount += 1
        lastActivityAt = now
        lastActivityAlias = alias
    }

    private func log(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        FileHandle.standardError.write("[proxy] \(message())\n".data(using: .utf8)!)
    }

    public init(
        store: AccountStore,
        refresher: TokenRefresher = TokenRefresher(),
        config: Config = Config(),
        settingsProvider: @escaping @Sendable () async -> Settings,
        routingEnabledProvider: @escaping @Sendable () async -> Bool = { true },
        automaticQuotaReset: @escaping @Sendable (String) async -> ResetAttemptResult = { _ in .automaticDisabled },
        freshAlternative: @escaping @Sendable (_ currentAlias: String, _ allowedAliases: [String]?) async -> Account? = { _, _ in nil },
        sink: ProxyEventSink = NullEventSink(),
        verbose: Bool = false,
        telemetry: UsageTelemetryStore? = nil,
        diagnosticsLog: DiagnosticsLog = .shared,
        bridgedUsageStore: BridgedUsageStore = .shared,
        routingLog: RoutingDecisionLog? = nil,
        standaloneCredentialRenewal: @escaping @Sendable (Account, Bool) async -> StandaloneCredentialRenewalResult = { _, _ in .notOwned },
        gatewaySupervisor: GatewaySupervisor? = nil,
        gatewaySettings: GatewaySettingsStore = GatewaySettingsStore(),
        gatewaySelected: Bool = false,
        gatewayWarmupAccount: (@Sendable (String) async -> Account?)? = nil,
        quotaHubBridge: QuotaHubBridge? = nil
    ) {
        self.routingEnabledProvider = routingEnabledProvider
        self.store = store
        _ = refresher
        self.config = config
        self.settingsProvider = settingsProvider
        self.exhaustionHandler = ExhaustionPolicyHandler(reset: automaticQuotaReset)
        self.freshAlternative = freshAlternative
        self.standaloneCredentialRenewal = standaloneCredentialRenewal
        self.sink = sink
        self.telemetry = telemetry
        self.diagnosticsLog = diagnosticsLog
        self.bridgedUsageStore = bridgedUsageStore
        self.routingLog = routingLog ?? RoutingDecisionLog(diagnosticsLog: diagnosticsLog)
        self.verbose = verbose
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        var cfg = HTTPClient.Configuration()
        cfg.timeout = .init(connect: .seconds(15))
        cfg.httpVersion = .http1Only
        // Parallel Codex and T3 streams can occupy the default eight HTTP/1 slots.
        cfg.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 32
        self.httpClient = HTTPClient(eventLoopGroupProvider: .shared(group), configuration: cfg)
        cfg.redirectConfiguration = .disallow
        self.bridgedHTTPClient = HTTPClient(eventLoopGroupProvider: .shared(group), configuration: cfg)
        cfg.connectionPool.retryConnectionEstablishment = false
        let supervisedRoute: (@Sendable () async -> GatewayProxyRoute)?
        if gatewaySelected {
            supervisedRoute = { @Sendable in
                guard let gatewaySupervisor else { return .unavailable }
                do {
                    guard let settings = try gatewaySettings.load(), settings.engine == .gateway else { return .unavailable }
                    guard settings.embeddedGatewayEnabled else { return .unavailable }
                    return .gateway(try await gatewaySupervisor.proxyTarget(port: settings.port))
                } catch {
                    return .unavailable
                }
            }
        } else {
            supervisedRoute = nil
        }
        let gatewayRoute = config.gatewayRoute ?? supervisedRoute
        self.gatewayRoute = gatewayRoute
        self.gatewayHTTPClient = gatewayRoute.map { _ in
            HTTPClient(eventLoopGroupProvider: .shared(group), configuration: cfg)
        }
        self.gatewayWarmupAccount = gatewayWarmupAccount
        self.quotaHubBridge = quotaHubBridge
    }

    public func port() -> Int? { boundPort }

    /// Pins the scheduler-admitted account for the full run lifecycle. Only explicit
    /// failover, account invalidation/removal, or unpinning may change this selection.
    public func pinTaskStart(runID: String, alias: String) {
        taskRunPins.pin(runID: runID, alias: alias)
    }

    public func unpinTaskStart(runID: String) {
        taskRunPins.unpin(runID: runID)
    }

    func taskPinCount() -> Int { taskRunPins.count }
    func taskPinnedAlias(runID: String) -> String? { taskRunPins.alias(for: runID) }

    func reserveInteractiveAccount(key: String, settings: Settings, requestModel: String = "other") async -> Account? {
        let store = self.store
        // An agent CLI process can update rotationStrategy while the live app
        // remains running. Apply the freshly loaded setting before any actor
        // selection so the next request observes it.
        await store.setStrategy(settings.rotationStrategy)
        if await store.stickyAlias() != nil,
           let held = await store.reserveCurrent(avoidingLeased: false) {
            await interactiveSelector.bind(key, alias: held.alias, preserving: key)
            return held
        }
        if await store.currentDrainingHoldAlias() != nil,
           let held = await store.reserveCurrent(avoidingLeased: false) {
            await interactiveSelector.bind(key, alias: held.alias, preserving: key)
            return held
        }
        guard let selection = await interactiveSelector.selectAliasWithReservation(
            for: key,
            selection: {
                if requestModel == "gpt-5.6-luna",
                   let opportunity = await store.reserveLunaOpportunity() {
                    return opportunity.alias
                }
                if settings.rotationStrategy == .roundRobin {
                    _ = await store.advanceRoundRobin()
                }
                return await store.reserveCurrent(
                    avoidingLeased: settings.rotationStrategy == .roundRobin
                )?.alias
            }
        ) else { return nil }

        if selection.leaseReservedBySelection,
           let reserved = await store.account(selection.alias) {
            return reserved
        }
        if selection.leaseReservedBySelection {
            _ = await store.consumeRoutingReservation(selection.alias)
            await store.releaseRoutingLease(selection.alias)
        }
        if let pinned = await store.reserveEligible(selection.alias) {
            return pinned
        }
        if requestModel == "gpt-5.6-luna",
           let opportunity = await store.reserveLunaOpportunity() {
            await interactiveSelector.bind(key, alias: opportunity.alias, preserving: key)
            return opportunity
        }
        guard let fallback = await store.reserveCurrent(
            avoidingLeased: settings.rotationStrategy == .roundRobin
        ) else { return nil }
        await interactiveSelector.bind(key, alias: fallback.alias, preserving: key)
        return fallback
    }

    /// Selection-only helper retained for policy tests and diagnostics. Live proxy
    /// requests use `reserveInteractiveAccount` so selection and leasing stay atomic.
    func selectInteractiveAccount(key: String, settings: Settings) async -> Account? {
        let store = self.store
        await store.setStrategy(settings.rotationStrategy)
        let alias = await interactiveSelector.selectAlias(for: key) {
            if settings.rotationStrategy == .roundRobin {
                _ = await store.advanceRoundRobin()
            }
            return await selectProxyAccount(store: store, mode: .normal)?.alias
        }
        guard let alias else { return nil }
        return await selectProxyAccount(
            store: store,
            mode: .normal,
            preferredInteractiveAlias: alias
        )
    }

    func interactivePinnedAlias(for key: String) async -> String? {
        await interactiveSelector.pinnedAlias(for: key)
    }

    func bindResponseTurnState(
        headers: HTTPHeaders,
        mode: ProxyRequestMode,
        method: HTTPMethod,
        path: String,
        alias: String,
        requestKey: String?
    ) async {
        guard mode == .normal, method == .POST, path.hasSuffix("/responses"),
              let state = normalizedTurnValue(headers.first(name: "x-codex-turn-state")) else { return }
        await interactiveSelector.bind(state, alias: alias, preserving: requestKey ?? state)
    }

    func selectTaskAccount(mode: ProxyRequestMode, settings: Settings) async -> Account? {
        let preferred = mode.taskRunID.flatMap { taskRunPins.alias(for: $0) }
        return await selectProxyAccount(
            store: store,
            mode: mode,
            primaryThreshold: settings.primaryThresholdPercent,
            secondaryThreshold: settings.secondaryThresholdPercent,
            hardPinnedTaskAlias: preferred
        )
    }

    public func proxyURL() -> URL? {
        guard let p = boundPort else { return nil }
        return URL(string: "http://\(config.host):\(p)")
    }

    public func start() async throws {
        guard stopTask == nil else { throw LifecycleError.alreadyStopped }
        guard !serving else { return }
        if let startTask {
            await lifecycleStartCallerTestHook?()
            try await startTask.value
            return
        }
        let task = Task { try await self.performStart() }
        startTask = task
        await lifecycleStartCallerTestHook?()
        do {
            try await task.value
            startTask = nil
        } catch {
            startTask = nil
            if stopTask == nil { await stop() }
            throw error
        }
    }

    private func performStart() async throws {
        let channel: NIOAsyncChannel<NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>, Never>
        // The pipelining handler pauses reads until the response ends. Keep reads enabled
        // on all connections so a client FIN cancels pending gateway and Alpha upstream
        // requests promptly on older macOS. NIOAsyncChannel provides inbound backpressure
        // and handleConnection reads and serves requests serially.
        do {
            channel = try await ServerBootstrap(group: group)
                .serverChannelOption(.backlog, value: 256)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .bind(host: config.host, port: config.port) { childChannel in
                    childChannel.eventLoop.makeCompletedFuture {
                        try childChannel.pipeline.syncOperations.configureHTTPServerPipeline(
                            withPipeliningAssistance: false
                        )
                        return try NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>(
                            wrappingChannelSynchronously: childChannel
                        )
                    }
                }
        } catch {
            if stopTask != nil {
                throw LifecycleError.alreadyStopped
            }
            throw error
        }
        await lifecycleAfterBindTestHook?()
        guard stopTask == nil else {
            try? await channel.channel.close()
            throw LifecycleError.alreadyStopped
        }
        boundPort = channel.channel.localAddress?.port
        serverChannel = channel.channel
        serving = true

        serverTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await channel.executeThenClose { inbound in
                    for try await connection in inbound {
                        await self.startTrackedConnection(connection)
                    }
                }
            } catch {}
        }
    }

    public func stop() async {
        if let stopTask {
            await stopTask.value
            return
        }
        let task = Task { await self.performStop() }
        stopTask = task
        await task.value
    }

    private func performStop() async {
        await lifecycleStopCommittedTestHook?()
        serving = false
        await quotaHubBridge?.shutdown()
        try? await serverChannel?.close()
        _ = await serverTask?.value
        let channels = Array(connectionChannels.values)
        for channel in channels { try? await channel.close() }
        let tasks = Array(connectionTasks.values)
        for task in tasks { task.cancel() }
        if !httpClientShutdown {
            httpClientShutdown = true
            try? await gatewayHTTPClient?.shutdown()
            try? await bridgedHTTPClient.shutdown()
            try? await httpClient.shutdown()
        }
        for task in tasks { await task.value }
        connectionTasks.removeAll()
        connectionChannels.removeAll()
        let waiters = connectionTrackingWaiters
        connectionTrackingWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
        serverChannel = nil
        serverTask = nil
        boundPort = nil
        if !eventLoopGroupShutdown {
            eventLoopGroupShutdown = true
            try? await group.shutdownGracefully()
        }
    }

    func shutdownTrackingSnapshot() -> ShutdownTrackingSnapshot {
        ShutdownTrackingSnapshot(
            tasks: connectionTasks.count,
            channels: connectionChannels.count,
            waiters: connectionTrackingWaiters.count
        )
    }

    func setLifecycleTestHooks(
        afterBind: (@Sendable () async -> Void)?,
        stopCommitted: (@Sendable () async -> Void)?,
        startCaller: (@Sendable () async -> Void)? = nil
    ) {
        lifecycleAfterBindTestHook = afterBind
        lifecycleStopCommittedTestHook = stopCommitted
        lifecycleStartCallerTestHook = startCaller
    }

    func setAuthRecoveryReadTestHook(_ hook: (@Sendable () async -> Void)?) {
        authRecoveryReadTestHook = hook
    }

    func setGatewayCancellationClosedTestHook(_ hook: (@Sendable () -> Void)?) {
        gatewayCancellationClosedTestHook = hook
    }

    private func startTrackedConnection(_ connection: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) {
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.waitUntilConnectionIsTracked(id)
            try? await self.handleConnection(connection)
            await self.finishTrackedConnection(id)
        }
        connectionTasks[id] = task
        connectionChannels[id] = connection.channel
        connectionTrackingWaiters.removeValue(forKey: id)?.resume()
    }

    private func waitUntilConnectionIsTracked(_ id: UUID) async {
        guard connectionTasks[id] == nil else { return }
        await withCheckedContinuation { connectionTrackingWaiters[id] = $0 }
    }

    private func finishTrackedConnection(_ id: UUID) {
        connectionTasks.removeValue(forKey: id)
        connectionChannels.removeValue(forKey: id)
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) async throws {
        let connectionCancellation = GatewayRelayCancellation()
        let onClose = gatewayCancellationClosedTestHook
        connection.channel.closeFuture.whenComplete { _ in
            connectionCancellation.close()
            onClose?()
        }
        try await connection.executeThenClose { inbound, outbound in
            var iterator = inbound.makeAsyncIterator()
            while let first = try await iterator.next() {
                guard case .head(let head) = first else { continue }
                let rawPath = splitPathQuery(head.uri).0
                let isManagement = QuotaHubBridge.isManagementPath(rawPath)
                let includeManagementBody = head.method != .HEAD && head.method != .CONNECT
                if proxyRequestBodyExceedsAggregationLimit(head) {
                    let limit = proxyRequestBodyAggregationLimit(method: head.method, path: head.uri)
                        ?? Self.maxCandidateRequestBodyBytes
                    let declaredBytes = head.headers.first(name: "Content-Length")
                        .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    let detail = declaredBytes.map { "declared Content-Length \($0) bytes" }
                        ?? "declared Content-Length exceeds the limit (exact size unavailable)"
                    try await self.writeBodyLimitError(
                        outbound,
                        limit: limit,
                        isManagement: isManagement,
                        includeBody: includeManagementBody,
                        detail: detail
                    )
                    return
                }

                let aggregationLimit = proxyRequestBodyAggregationLimit(
                    method: head.method,
                    path: head.uri
                ) ?? Int.max
                var body = ProxyRequestBodyAccumulator(limit: aggregationLimit)
                readBody: while let part = try await iterator.next() {
                    switch part {
                    case .body(let chunk):
                        guard body.append(chunk) else {
                            try await self.writeBodyLimitError(
                                outbound,
                                limit: aggregationLimit,
                                isManagement: isManagement,
                                includeBody: includeManagementBody,
                                detail: "received body exceeds \(aggregationLimit) bytes during aggregation"
                            )
                            return
                        }
                    case .end: break readBody
                    case .head: break readBody
                    }
                }
                let bodyData = body.bytes
                try await self.serveRequest(head: head, body: bodyData, outbound: outbound,
                                            connectionCancellation: connectionCancellation)
                if isManagement && !head.isKeepAlive {
                    return
                }
            }
        }
    }

    private func writeBodyLimitError(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        limit: Int = ProxyServer.maxCandidateRequestBodyBytes,
        isManagement: Bool = false,
        includeBody: Bool = true,
        detail: String
    ) async throws {
        // Record before writing so a disconnected client cannot hide the rejection.
        // DiagnosticRecord.count clamps at 1,000,000, so it cannot hold these byte counts.
        diagnosticsLog.record(
            component: .proxy, operation: .request, outcome: .failed,
            level: .warning, code: .invalidInput, status: 413
        )
        if isManagement {
            try await writeQuotaHubResponse(
                outbound,
                response: QuotaHubBridge.unavailableResponse(status: .payloadTooLarge, error: "payload_too_large"),
                includeBody: includeBody,
                closeConnection: true
            )
            return
        }
        try await writeError(
            outbound, status: .payloadTooLarge,
            message: "request body exceeds the proxy limit: limit \(limit / (1024 * 1024)) MiB (\(limit) bytes); \(detail)"
        )
    }

    private func upstreamFor(path: String) -> URL {
        if path == "/v1" || path.hasPrefix("/v1/") { return config.apiUpstream }
        return config.upstream
    }

    private func targetURL(for path: String, query: String?) -> URL {
        let base = upstreamFor(path: path).absoluteString.trimmingTrailingSlash()
        var s = base + path
        if let query, !query.isEmpty { s += "?" + query }
        return URL(string: s) ?? upstreamFor(path: path)
    }

    private func serveRequest(
        head: HTTPRequestHead,
        body: Data,
        outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        connectionCancellation: GatewayRelayCancellation
    ) async throws {
        let (rawPath, query) = splitPathQuery(head.uri)
        if QuotaHubBridge.isManagementPath(rawPath) {
            let loopbackOnly = config.host == "127.0.0.1" || config.host == "::1" || config.host == "localhost"
            let response: QuotaHubResponse
            if let quotaHubBridge {
                response = await quotaHubBridge.handle(
                    method: head.method,
                    path: rawPath,
                    query: query,
                    headers: head.headers,
                    body: body,
                    loopbackOnly: loopbackOnly,
                    expectedPort: boundPort
                )
            } else {
                response = QuotaHubBridge.unavailableResponse(status: .notFound, error: "not_found")
            }
            try await writeQuotaHubResponse(
                outbound,
                response: response,
                includeBody: head.method != .HEAD && head.method != .CONNECT,
                closeConnection: !head.isKeepAlive
            )
            return
        }
        if isWebSocketPrewarmRequest(headers: head.headers, method: head.method, path: rawPath) {
            try await writeError(
                outbound,
                status: .upgradeRequired,
                message: "WebSocket transport is unsupported; use HTTP fallback"
            )
            return
        }

        let settings = await settingsProvider()
        let isBridgedCandidatePath = head.method == .POST
            && (rawPath.hasSuffix("/chat/completions") || rawPath.hasSuffix("/responses"))
        var decodedCandidateRequestBody: Data?
        var bridgedCatalogSnapshot: DispatcherCatalogCache.BridgedCatalogSnapshot?
        let alphaResolution: AlphaBridge.BridgedModelResolution
        if isBridgedCandidatePath {
            let maxDecompressedBytes = proxyRequestBodyAggregationLimit(method: head.method, path: head.uri)
                ?? AlphaBridge.maxBodyBytes
            switch AlphaBridge.decodeRequestBody(
                body,
                contentEncodings: head.headers["Content-Encoding"],
                maxDecompressedBytes: maxDecompressedBytes,
                decompressZstd: config.zstdDecompress
            ) {
            case .decoded(let decoded):
                decodedCandidateRequestBody = decoded
                let snapshot = await config.dispatcherCatalog.mergedBridgedCatalog(
                    settings: settings,
                    httpClient: self.bridgedHTTPClient
                )
                bridgedCatalogSnapshot = snapshot
                alphaResolution = AlphaBridge.resolveEntry(
                    inDecodedBody: decoded,
                    catalog: snapshot.models,
                    maxBridgedBodyBytes: config.bridgedMaxBodyBytes
                )
            case .invalidEncoding(let message):
                diagnosticsLog.record(
                    component: .alpha,
                    operation: .request,
                    outcome: .failed,
                    level: .warning,
                    code: .invalidInput,
                    status: 400
                )
                try await AlphaBridge.writeHTTPError(
                    outbound,
                    status: .badRequest,
                    code: "invalid_request",
                    message: message
                )
                return
            case .payloadTooLarge(let limit):
                try await writeBodyLimitError(
                    outbound,
                    limit: limit,
                    isManagement: false,
                    includeBody: true,
                    detail: "decompressed request body exceeds \(limit) bytes"
                )
                return
            case .skippedUnavailableCodec:
                let snapshot = await config.dispatcherCatalog.mergedBridgedCatalog(
                    settings: settings,
                    httpClient: self.bridgedHTTPClient
                )
                if snapshot.models.contains(where: \.enabled) {
                    diagnosticsLog.record(
                        component: .alpha,
                        operation: .request,
                        outcome: .failed,
                        level: .warning,
                        code: .invalidInput,
                        status: 415
                    )
                    try await AlphaBridge.writeHTTPError(
                        outbound,
                        status: .unsupportedMediaType,
                        code: "unsupported_content_encoding",
                        message: "Unable to decode zstd request body while bridged models are active"
                    )
                    return
                }
                alphaResolution = .none
            }
        } else {
            alphaResolution = .none
        }
        if case let .ambiguous(modelID) = alphaResolution {
            try await AlphaBridge.writeHTTPError(
                outbound,
                status: .badRequest,
                code: "invalid_request",
                message: "Ambiguous bridged model configuration for \(modelID)"
            )
            return
        }
        if case let .payloadTooLarge(_, limit) = alphaResolution {
            try await writeBodyLimitError(
                outbound,
                limit: limit,
                isManagement: false,
                includeBody: true,
                detail: "bridged request body exceeds \(limit) bytes"
            )
            return
        }

        let loopbackOnly = config.host == "127.0.0.1" || config.host == "::1" || config.host == "localhost"
        let mode = proxyRequestMode(headers: head.headers, method: head.method, path: rawPath, loopbackOnly: loopbackOnly)

        // Explicit upstream routing: bridged entries declared with the responses
        // passthrough wire relay decoded Responses requests directly to their
        // native Responses endpoint (`/responses` on `/v1` bases or legacy
        // `codex/responses` on bare root bases) after clamping/validating
        // per-model reasoning effort. Codex models never match this branch
        // (they are ordinary catalog entries, not bridged entries).
        if head.method == .POST,
           rawPath.hasSuffix("/responses"),
           case let .matched(dispatcherEntry) = alphaResolution,
           dispatcherEntry.upstream == .responsesPassthrough {
            log("POST \(rawPath) -> dispatcher relay model=\(dispatcherEntry.modelID)")
            let decodedBody = decodedCandidateRequestBody ?? body
            guard case let .ready(preparedBody) = AlphaPassthrough.preparedResponsesBody(
                from: decodedBody,
                capabilities: dispatcherEntry.capabilities
            ) else {
                diagnosticsLog.record(
                    component: .alpha,
                    operation: .request,
                    outcome: .failed,
                    level: .warning,
                    code: .invalidInput,
                    status: 400
                )
                try await AlphaBridge.writeHTTPError(
                    outbound,
                    status: .badRequest,
                    code: "invalid_request",
                    message: "Uninterpretable Responses request"
                )
                return
            }
            let pathSuffix = BridgedModel.validatedBaseURL(dispatcherEntry.baseURL)
                .map(AlphaPassthrough.responsesPathSuffix(for:)) ?? "responses"
            let extraHeaders = (bridgedCatalogSnapshot?.isDispatcherOrigin(dispatcherEntry) == true)
                ? DispatcherUpstream.identityHeaders() : [:]
            let client = self.bridgedHTTPClient
            let eventSink = self.sink
            let diagnostics = self.diagnosticsLog
            let usageStore = self.bridgedUsageStore
            try await connectionCancellation.run {
                try await AlphaPassthrough.handle(
                    entry: dispatcherEntry,
                    body: preparedBody,
                    httpClient: client,
                    outbound: outbound,
                    pathSuffix: pathSuffix,
                    extraHeaders: extraHeaders,
                    sink: eventSink,
                    diagnosticsLog: diagnostics,
                    bridgedUsageStore: usageStore,
                    cancellation: connectionCancellation
                )
            }
            return
        }

        // Hardened Chat Completions passthrough for bridged models (opencode & friends):
        // retries pre-stream gateway failures, then streams verbatim. No account state.
        // Responses-only entries fail closed on /chat/completions instead of sending
        // Chat payloads to a Responses endpoint; dual-API entries advertising
        // `chat-completions` remain reachable on /chat/completions.
        if head.method == .POST, rawPath.hasSuffix("/chat/completions"),
           case let .matched(passthroughEntry) = alphaResolution {
            if passthroughEntry.upstream == .responsesPassthrough,
               passthroughEntry.capabilities?.supportsChatCompletions != true {
                diagnosticsLog.record(
                    component: .alpha,
                    operation: .request,
                    outcome: .failed,
                    level: .warning,
                    code: .invalidInput,
                    status: 400
                )
                try await AlphaBridge.writeHTTPError(
                    outbound,
                    status: .badRequest,
                    code: "unsupported_endpoint",
                    message: "Model \(passthroughEntry.modelID) uses the Responses API; send requests to /responses instead of /chat/completions"
                )
                return
            }
            log("POST \(rawPath) -> alpha passthrough model=\(passthroughEntry.modelID)")
            let decodedBody = decodedCandidateRequestBody ?? body
            let extraHeaders = (bridgedCatalogSnapshot?.isDispatcherOrigin(passthroughEntry) == true)
                ? DispatcherUpstream.identityHeaders() : [:]
            let client = self.bridgedHTTPClient
            let eventSink = self.sink
            let diagnostics = self.diagnosticsLog
            let usageStore = self.bridgedUsageStore
            try await connectionCancellation.run {
                try await AlphaPassthrough.handle(
                    entry: passthroughEntry,
                    body: decodedBody,
                    httpClient: client,
                    outbound: outbound,
                    extraHeaders: extraHeaders,
                    sink: eventSink,
                    diagnosticsLog: diagnostics,
                    bridgedUsageStore: usageStore,
                    cancellation: connectionCancellation
                )
            }
            return
        }

        // Free-model bridge: routed models translate Responses<->Chat against their own
        // gateway and never touch account selection, tokens, or rotation.
        // Dispatcher-origin chat-completions entries translate the caller's Responses
        // request into the zen chat-completions wire using only the caller's tools and
        // instructions, streaming back as Responses.
        if head.method == .POST, rawPath.hasSuffix("/responses"),
           case let .matched(bridgedEntry) = alphaResolution {
            log("POST \(rawPath) -> alpha bridge model=\(bridgedEntry.modelID)")
            let eventSink = self.sink
            let client = self.bridgedHTTPClient
            let diagnostics = self.diagnosticsLog
            let usageStore = self.bridgedUsageStore
            let decodedBody = decodedCandidateRequestBody ?? body
            let extraHeaders = (bridgedCatalogSnapshot?.isDispatcherOrigin(bridgedEntry) == true)
                ? DispatcherUpstream.identityHeaders() : [:]
            try await connectionCancellation.run {
                try await AlphaBridge.handle(
                    entry: bridgedEntry,
                    body: decodedBody,
                    httpClient: client,
                    outbound: outbound,
                    sink: eventSink,
                    diagnosticsLog: diagnostics,
                    bridgedUsageStore: usageStore,
                    extraHeaders: extraHeaders
                )
            }
            return
        }

        // Interactive traffic is only served while Codex routing is enabled: with routing
        // off, nothing legitimate points at this port, and silently serving a stale client
        // would spend accounts the user never intended to touch. App-initiated task and
        // warm-up requests carry their headers and are unaffected.
        if refusesInteractiveTraffic(mode: mode, routingEnabled: await routingEnabledProvider()) {
            try await writeError(outbound, status: .serviceUnavailable, message: "CodexSwap routing is disabled; enable \"Route Codex through CodexSwap\" in Settings")
            return
        }

        let gateway = await gatewayRoute?() ?? .legacy
        if case .legacy = gateway {
            // Legacy account selection below.
        } else {
            guard loopbackOnly, GatewayProxyRoute.accepts(method: head.method, path: rawPath) else {
                try await writeError(outbound, status: .notFound, message: "Unsupported Codex gateway route")
                return
            }
            let rootRequestID = UUID()
            await routingLog.write(RoutingDecisionLogRecord(
                event: .requestStarted,
                rootRequestID: rootRequestID,
                attempt: 0,
                reason: .requestStart
            ))
            guard case .gateway(let target) = gateway, let gatewayHTTPClient else {
                await recordRoutingTerminal(
                    rootRequestID: rootRequestID,
                    attemptCount: 0,
                    status: Int(HTTPResponseStatus.badGateway.code),
                    account: nil,
                    outcome: .failure
                )
                try await writeError(outbound, status: .badGateway, message: "CodexSwap embedded gateway is unavailable")
                return
            }
            pendingGatewayTerminals.insert(rootRequestID)
            defer { pendingGatewayTerminals.remove(rootRequestID) }
            do {
                try await connectionCancellation.run {
                    let request: HTTPClientRequest
                    if case .warmup(let alias) = mode {
                        guard rawPath == "/backend-api/codex/responses",
                              head.headers.first(name: "Authorization") == "Bearer local-loopback-only",
                              let account = await self.gatewayWarmupAccount?(alias),
                              account.routingEnabled, !account.accessToken.isEmpty,
                              !account.isAccessTokenExpired(now: Date()) else {
                            await self.recordGatewayRoutingTerminalIfNeeded(
                                rootRequestID: rootRequestID,
                                attemptCount: 0,
                                status: Int(HTTPResponseStatus.serviceUnavailable.code),
                                outcome: .failure
                            )
                            try await self.writeError(outbound, status: .serviceUnavailable,
                                                      message: "Gateway warm-up account is unavailable")
                            return
                        }
                        let url = await self.targetURL(for: rawPath, query: query)
                        request = GatewayProxyRelay.warmupRequest(head: head, body: body, account: account, url: url)
                    } else {
                        request = GatewayProxyRelay.request(head: head, body: body, target: target)
                    }
                    let response: HTTPClientResponse
                    do {
                        response = try await gatewayHTTPClient.execute(request, timeout: .seconds(600))
                    } catch {
                        if Task.isCancelled || error is CancellationError {
                            await self.recordGatewayRoutingTerminalIfNeeded(
                                rootRequestID: rootRequestID,
                                attemptCount: 1,
                                status: nil,
                                outcome: .cancelled
                            )
                            try Task.checkCancellation()
                            throw error
                        }
                        await self.recordGatewayRoutingTerminalIfNeeded(
                            rootRequestID: rootRequestID,
                            attemptCount: 1,
                            status: Int(HTTPResponseStatus.badGateway.code),
                            outcome: .failure
                        )
                        try await self.writeError(outbound, status: .badGateway,
                                                  message: "CodexSwap could not reach the selected gateway route")
                        return
                    }
                    let status = Int(response.status.code)
                    let succeeded = response.status.code >= 200 && response.status.code < 300
                    let shouldPublishServedActivity = status >= 200 && status < 500 && status != 401 && status != 429
                    do {
                        var deliveredMergedCatalog = false
                        if head.method == .GET, rawPath == "/backend-api/codex/models", response.status == .ok,
                           GatewayProxyRelay.isUncompressed(response.headers) {
                            let catalog = try await self.collect(response.body, cap: Self.codexModelsCatalogByteCap)
                            let originalData = Data(buffer: catalog)
                            let models = await self.config.dispatcherCatalog.routableDispatcherModels(
                                settings: settings,
                                httpClient: self.bridgedHTTPClient
                            )
                            let knownDispatcherSlugs = await self.config.dispatcherCatalog.cachedKnownDispatcherSlugs()
                            let cleanCatalog = DispatcherUpstream.strippingClonedDispatcherEntries(
                                from: originalData,
                                knownDispatcherSlugs: knownDispatcherSlugs
                            ) ?? originalData
                            let finalData: Data
                            if !models.isEmpty,
                               let merged = DispatcherUpstream.mergingDispatcherSlugs(
                                   upstreamCatalogBody: cleanCatalog,
                                   dispatcherModels: models
                               ) {
                                finalData = merged
                            } else {
                                finalData = cleanCatalog
                            }
                            var headersToDeliver = response.headers
                            let bodyToDeliver: ByteBuffer
                            if finalData != originalData {
                                headersToDeliver.remove(name: "Content-Encoding")
                                bodyToDeliver = ByteBuffer(data: finalData)
                            } else {
                                bodyToDeliver = catalog
                            }
                            await self.publishServedActivity(Self.gatewayActivityAlias, mode: mode)
                            try await self.deliverBuffered(
                                outbound,
                                status: response.status,
                                headers: headersToDeliver,
                                body: bodyToDeliver
                            )
                            deliveredMergedCatalog = true
                        }
                        if !deliveredMergedCatalog {
                            if shouldPublishServedActivity {
                                await self.publishServedActivity(Self.gatewayActivityAlias, mode: mode)
                            }
                            let writeResult = try await GatewayProxyRelay.write(
                                response, to: outbound, cancellation: connectionCancellation
                            )
                            if writeResult == .completedBeforeClientDisconnect {
                                await self.recordGatewayRoutingTerminalIfNeeded(
                                    rootRequestID: rootRequestID,
                                    attemptCount: 1,
                                    status: status,
                                    outcome: .success
                                )
                                throw CancellationError()
                            }
                        }
                    } catch {
                        await self.recordGatewayRoutingTerminalIfNeeded(
                            rootRequestID: rootRequestID,
                            attemptCount: 1,
                            status: status,
                            outcome: (Task.isCancelled || error is CancellationError) ? .cancelled : .failure
                        )
                        throw error
                    }
                    await self.recordGatewayRoutingTerminalIfNeeded(
                        rootRequestID: rootRequestID,
                        attemptCount: 1,
                        status: status,
                        outcome: succeeded ? .success : .failure
                    )
                }
            } catch {
                await recordGatewayRoutingTerminalIfNeeded(
                    rootRequestID: rootRequestID,
                    attemptCount: 0,
                    status: nil,
                    outcome: (Task.isCancelled || error is CancellationError) ? .cancelled : .failure
                )
                throw error
            }
            return
        }

        let decodedCandidateBody = decodedCandidateRequestBody
            ?? AlphaBridge.decodedRequestBody(
                body,
                contentEncoding: head.headers.first(name: "Content-Encoding"),
                maxDecompressedBytes: ProxyServer.maxCandidateRequestBodyBytes
            )
            ?? body
        let requestModel = telemetryModel(from: decodedCandidateBody)
        let rootRequestID = UUID()
        let requestCategory = telemetryCategory(for: mode)
        await routingLog.write(RoutingDecisionLogRecord(
            event: .requestStarted,
            rootRequestID: rootRequestID,
            attempt: 0,
            reason: .requestStart
        ))
        let interactiveKey = mode == .normal && head.method == .POST && rawPath.hasSuffix("/responses")
            ? interactiveTurnKey(headers: head.headers, body: decodedCandidateBody)
            : nil
        let preferredTaskAlias = mode.taskRunID.flatMap { taskRunPins.alias(for: $0) }

        let reservedAccount: Account?
        if let interactiveKey {
            reservedAccount = await reserveInteractiveAccount(key: interactiveKey, settings: settings, requestModel: requestModel)
        } else {
            reservedAccount = await reserveProxyAccount(
                store: store,
                mode: mode,
                requestModel: requestModel,
                primaryThreshold: settings.primaryThresholdPercent,
                secondaryThreshold: settings.secondaryThresholdPercent,
                hardPinnedTaskAlias: preferredTaskAlias
            )
        }
        guard var account = reservedAccount else {
            log("\(head.method.rawValue) \(rawPath) -> no eligible account")
            await routingLog.write(RoutingDecisionLogRecord(
                event: .noTargetStop,
                rootRequestID: rootRequestID,
                attemptCount: 0,
                routingDecision: .stop,
                reason: .noEligibleTarget
            ))
            await recordRoutingTerminal(
                rootRequestID: rootRequestID,
                attemptCount: 0,
                status: Int(HTTPResponseStatus.serviceUnavailable.code),
                account: nil,
                outcome: .failure
            )
            // Tell clients when the roster can serve again instead of leaving them
            // to guess. No account identity, alias, or token ever reaches the header.
            let retryAfter = noEligibleAccountRetryAfterSeconds(
                accounts: await store.activeAccounts(),
                mode: mode
            )
            try await writeError(
                outbound,
                status: .serviceUnavailable,
                message: "CodexSwap has no eligible account",
                extraHeaders: retryAfter.map { [("Retry-After", String($0))] } ?? []
            )
            return
        }
        await recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
        log("\(head.method.rawValue) \(rawPath) -> account=\(account.alias)")

        var tokenRefreshed = false
        var bindSelectionOnSuccess = false
        var exhaustionHandled = false
        var finalReplay = false
        var transientRateLimitRetries = 0
        var attempts = 0
        // Bound root work by the finite active roster: a numeric Retry-After
        // 429 can consume one initial dispatch plus three retries per account,
        // while the per-root tracker prevents revisiting an account. Newly
        // validated candidates are added to that roster by the tracker and
        // receive the same four-attempt budget. Keep the historical minimum
        // for small rosters so stale 401/429 state remains bounded even when
        // no alternative exists.
        let activeRoutingCandidates = await store.activeAccounts().filter { candidate in
            guard candidate.routingEnabled else { return false }
            if case .task(let allowed, _) = mode { return allowed.contains(candidate.alias) }
            return true
        }
        var rootCandidateAliases = Set(activeRoutingCandidates.map(\.alias))
        rootCandidateAliases.insert(account.alias)
        let attemptedAccounts = ProxyAttemptedAccounts(
            initialAlias: account.alias,
            candidateAliases: rootCandidateAliases
        )
        while true {
            let maxAttempts = await attemptedAccounts.maxAttempts()
            guard attempts < maxAttempts else { break }
            attempts += 1
            let target = targetURL(for: rawPath, query: query)
            let result: ProxyAttemptResult
            do {
                result = try await performAttempt(
                    head: head,
                    body: body,
                    outbound: outbound,
                    path: rawPath,
                    target: target,
                    account: account,
                    mode: mode,
                    settings: settings,
                    interactiveKey: interactiveKey,
                    tokenRefreshed: tokenRefreshed,
                    bindSelectionOnSuccess: bindSelectionOnSuccess,
                    exhaustionHandled: exhaustionHandled,
                    finalReplay: finalReplay,
                    rootRequestID: rootRequestID,
                    attemptIndex: attempts,
                    requestCategory: requestCategory,
                    requestModel: requestModel,
                    transientRateLimitRetries: transientRateLimitRetries,
                    attemptedAccounts: attemptedAccounts
                )
            } catch {
                let terminalStatus: Int?
                var terminalOutcome = UsageTelemetryRootOutcome.failure
                if let relayFailure = error as? ProxyStreamRelayFailure {
                    terminalStatus = nil
                    terminalOutcome = relayFailure.rootOutcome
                    let diagnostic = relayFailure.diagnostic
                    diagnosticsLog.record(
                        component: .proxy,
                        operation: .request,
                        outcome: diagnostic.outcome,
                        level: diagnostic.outcome == .failed ? .warning : .info,
                        code: diagnostic.code,
                        correlationID: rootRequestID,
                        status: nil,
                        count: attempts
                    )
                } else {
                    terminalStatus = Int(HTTPResponseStatus.badGateway.code)
                }
                Task { await self.telemetry?.recordRootTerminal(.init(
                    rootRequestID: rootRequestID,
                    finishedAt: Date(),
                    category: requestCategory,
                    outcome: terminalOutcome,
                    attemptCount: attempts
                )) }
                await recordRoutingTerminal(
                    rootRequestID: rootRequestID,
                    attemptCount: attempts,
                    status: terminalStatus,
                    account: account,
                    outcome: .failure
                )
                throw error
            }
            switch result {
            case .completed(let outcome, let status):
                Task { await self.telemetry?.recordRootTerminal(.init(
                    rootRequestID: rootRequestID,
                    finishedAt: Date(),
                    category: requestCategory,
                    outcome: outcome,
                    attemptCount: attempts
                )) }
                await recordRoutingTerminal(
                    rootRequestID: rootRequestID,
                    attemptCount: attempts,
                    status: status,
                    account: account,
                    outcome: outcome
                )
                return
            case let .retry(next, refreshed, handled, replay):
                _ = await attemptedAccounts.claim(next.alias)
                account = next
                tokenRefreshed = refreshed
                bindSelectionOnSuccess = false
                exhaustionHandled = handled
                finalReplay = replay
            case let .retryOnSuccessfulSelection(next, refreshed, handled, replay):
                _ = await attemptedAccounts.claim(next.alias)
                account = next
                tokenRefreshed = refreshed
                bindSelectionOnSuccess = true
                exhaustionHandled = handled
                finalReplay = replay
            case let .retryTransient(next, retries):
                let preserveSelection = bindSelectionOnSuccess && next.alias == account.alias
                _ = await attemptedAccounts.claim(next.alias)
                account = next
                tokenRefreshed = false
                bindSelectionOnSuccess = preserveSelection
                finalReplay = false
                transientRateLimitRetries = retries
            }
        }
        Task { await self.telemetry?.recordRootTerminal(.init(
            rootRequestID: rootRequestID,
            finishedAt: Date(),
            category: requestCategory,
            outcome: .failure,
            attemptCount: attempts
        )) }
        await recordRoutingTerminal(
            rootRequestID: rootRequestID,
            attemptCount: attempts,
            status: Int(HTTPResponseStatus.badGateway.code),
            account: account,
            outcome: .failure
        )
        try await writeError(outbound, status: .badGateway, message: "CodexSwap gave up after repeated upstream retries")
    }

    private func performAttempt(
        head: HTTPRequestHead,
        body: Data,
        outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        path: String,
        target: URL,
        account initialAccount: Account,
        mode: ProxyRequestMode,
        settings: Settings,
        interactiveKey: String?,
        tokenRefreshed initialTokenRefreshed: Bool,
        bindSelectionOnSuccess initialBindSelectionOnSuccess: Bool,
        exhaustionHandled initialExhaustionHandled: Bool,
        finalReplay initialFinalReplay: Bool,
        rootRequestID: UUID,
        attemptIndex: Int,
        requestCategory: UsageTelemetryRequestCategory,
        requestModel: String,
        transientRateLimitRetries initialTransientRateLimitRetries: Int,
        attemptedAccounts: ProxyAttemptedAccounts
    ) async throws -> ProxyAttemptResult {
        // Capture the sendable collaborators before handing the attempt to the
        // nonisolated lease wrapper. Actor methods below are called explicitly
        // through `self` so the lease spans the complete upstream lifecycle
        // without weakening Swift's concurrency checks.
        let store = self.store
        let burn = self.burn
        let sink = self.sink
        let routingLog = self.routingLog
        let exhaustionHandler = self.exhaustionHandler
        let freshAlternative = self.freshAlternative
        let resolveAlternative: @Sendable (_ currentAlias: String, _ allowedAliases: [String]?) async -> Account? = { currentAlias, allowedAliases in
            let candidates: [String]
            if let allowedAliases {
                let allowed = Set(allowedAliases)
                candidates = await store.activeAccounts()
                    .filter { $0.routingEnabled && allowed.contains($0.alias) }
                    .map(\.alias)
            } else {
                candidates = await store.activeAccounts()
                    .filter(\.routingEnabled)
                    .map(\.alias)
            }
            let untried = await attemptedAccounts.untried(candidates.filter { $0 != currentAlias })
            guard !untried.isEmpty,
                  let alternative = await freshAlternative(currentAlias, untried) else {
                return nil
            }
            guard untried.contains(alternative.alias),
                  await attemptedAccounts.claim(alternative.alias) else {
                return nil
            }
            return alternative
        }
        return try await withRoutingLease(
            store: store,
            alias: initialAccount.alias
        ) { () async throws -> ProxyAttemptResult in
            var account = initialAccount
            var tokenRefreshed = initialTokenRefreshed
            let bindSelectionOnSuccess = initialBindSelectionOnSuccess
            var exhaustionHandled = initialExhaustionHandled
            var finalReplay = initialFinalReplay
            let transientRateLimitRetries = initialTransientRateLimitRetries
            let attemptStartedAt = Date()

            // Read the selected external source before judging its token.
            if let hydrated = await store.hydrateFromManagedHome(account.alias) { account = hydrated }
            if accessTokenExpired(account.accessToken) {
                switch await self.standaloneCredentialRenewal(account, false) {
                case .renewed(let renewed):
                    account = renewed
                    tokenRefreshed = true
                    await self.recordAuthDecision(.authRecovery, reason: .ownerRecovered, account: renewed,
                                                  rootRequestID: rootRequestID, attemptIndex: attemptIndex)
                case .invalidated:
                    _ = await store.markNeedsLoginOnlyIfCurrent(account)
                case .notOwned, .unavailable:
                    break
                }
            }
            if accessTokenExpired(account.accessToken) {
                await self.recordAuthDecision(.authFailure, reason: .expiredAccessToken, account: account,
                                              rootRequestID: rootRequestID, attemptIndex: attemptIndex)
                return try await self.renewalRequired(
                    account: account,
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    mode: mode,
                    outbound: outbound,
                    resolveAlternative: resolveAlternative,
                    exhaustionHandled: exhaustionHandled,
                    finalReplay: finalReplay
                )
            }

            let resp: HTTPClientResponse
            do {
                // Stamp every real upstream dispatch, including retries and
                // account fallbacks. Selection, polling, and warm-up setup do
                // not count as routed use for drain attribution.
                if !mode.isWarmup {
                    await store.markServed(account.alias, date: Date())
                }
                await self.upstreamRateLimitBackoff.waitIfNeeded()
                resp = try await self.forward(head: head, body: body, account: account, target: target)
            } catch {
                let cancelled = error is CancellationError
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    account: account,
                    model: requestModel,
                    category: requestCategory,
                    outcome: cancelled ? .cancelled : .transportError,
                    status: nil,
                    errorClass: cancelled ? .cancelled : .network
                )
                try await writeError(outbound, status: .badGateway, message: "upstream request failed: \(error)")
                return .completed(outcome: .failure, status: Int(HTTPResponseStatus.badGateway.code))
            }

            // Non-2xx attempts are recorded terminally upon relay completion,
            // stream cancellation, or retry decision to guarantee exactly-one observation.

            // A quota reset decision permits exactly one replay. Its response is
            // final; alternative-account replays remain eligible for the bounded
            // failover path below.
            if finalReplay {
                if resp.status == .unauthorized {
                    let errBody = try await collect(resp.body, cap: 64 * 1024)
                    await self.authRecoveryReadTestHook?()
                    await self.recordAuthDecision(.authFailure, reason: .upstreamUnauthorized, account: account,
                                                  rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                    if let reason = sessionInvalidationReason(errBody) {
                        await self.recordAuthDecision(.authFailure, reason: reason, account: account,
                                                      rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                        await burn.clear(alias: account.alias)
                        let quarantine = await store.markNeedsLoginOnlyIfCurrent(account)
                        if case .quarantined = quarantine {
                            await sink.handle(ProxyEvent.taskScoped(
                                kind: .needsLogin,
                                from: account.alias,
                                to: nil,
                                limit: nil,
                                resetAt: nil,
                                mode: mode
                            ))
                        }
                    }
                    await self.recordTelemetryAttempt(
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        startedAt: attemptStartedAt,
                        finishedAt: Date(),
                        account: account,
                        model: requestModel,
                        category: requestCategory,
                        outcome: .httpError,
                        status: 401,
                        errorClass: .authentication
                    )
                    try await writeError(
                        outbound,
                        status: .serviceUnavailable,
                        message: "This account needs reauthentication through its owning app: use CodexBar for managed accounts or Add Standalone in CodexSwap for standalone accounts, then select Rescan Accounts."
                    )
                    return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
                }
                if head.method == .GET, path == "/backend-api/codex/models",
                   resp.status.code >= 200, resp.status.code < 300 {
                    await self.publishServedActivity(account.alias, mode: mode)
                    if bindSelectionOnSuccess {
                        await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
                    }
                    return try await self.deliverCodexModelsCatalog(
                        outbound,
                        response: resp,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory
                    )
                }
                await self.publishServedActivity(account.alias, mode: mode)
                if bindSelectionOnSuccess, resp.status.code >= 200, resp.status.code < 300 {
                    await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
                }
                try await self.streamResponse(
                    outbound,
                    response: resp,
                    account: account,
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    attemptStartedAt: attemptStartedAt,
                    requestModel: requestModel,
                    requestCategory: requestCategory
                )
                return .completed(
                    outcome: resp.status.code >= 200 && resp.status.code < 300 ? .success : .failure,
                    status: Int(resp.status.code)
                )
            }

            if resp.status == .unauthorized, !tokenRefreshed {
                let errBody = try await collect(resp.body, cap: 64 * 1024)
                await self.recordAuthDecision(.authFailure, reason: .upstreamUnauthorized, account: account,
                                              rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                if let recovered = await self.recoverManagedAccount(account, store: store) {
                    await self.recordAuthDecision(.authRecovery, reason: .ownerRecovered, account: recovered,
                                                  rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                    return .retry(
                        account: recovered,
                        tokenRefreshed: false,
                        exhaustionHandled: exhaustionHandled,
                        finalReplay: finalReplay
                    )
                }
                var standaloneRefreshInvalidated = false
                switch await self.standaloneCredentialRenewal(account, true) {
                case .renewed(let renewed):
                    await self.recordAuthDecision(.authRecovery, reason: .ownerRecovered, account: renewed,
                                                  rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                    return .retry(
                        account: renewed,
                        tokenRefreshed: true,
                        exhaustionHandled: exhaustionHandled,
                        finalReplay: finalReplay
                    )
                case .invalidated:
                    standaloneRefreshInvalidated = true
                case .notOwned, .unavailable:
                    break
                }
                await self.authRecoveryReadTestHook?()
                if isSessionInvalidated(errBody) || standaloneRefreshInvalidated {
                    if let reason = sessionInvalidationReason(errBody) {
                        await self.recordAuthDecision(.authFailure, reason: reason, account: account,
                                                      rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 401)
                    }
                    await burn.clear(alias: account.alias)
                    if mode.isTask {
                        await self.recordTelemetryAttempt(
                            rootRequestID: rootRequestID,
                            attemptIndex: attemptIndex,
                            startedAt: attemptStartedAt,
                            finishedAt: Date(),
                            account: account,
                            model: requestModel,
                            category: requestCategory,
                            outcome: .httpError,
                            status: 401,
                            errorClass: .authentication
                        )
                        if let next = try await self.taskFailover(from: account, mode: mode, outbound: outbound, status: resp.status, headers: resp.headers, errBody: errBody) {
                            return .retry(
                                account: next,
                                tokenRefreshed: false,
                                exhaustionHandled: exhaustionHandled,
                                finalReplay: finalReplay
                            )
                        }
                        return .completed(
                            outcome: .failure,
                            status: resp.status == .unauthorized ? Int(HTTPResponseStatus.serviceUnavailable.code) : Int(resp.status.code)
                        )
                    }
                    if mode.isWarmup {
                        await self.recordTelemetryAttempt(
                            rootRequestID: rootRequestID,
                            attemptIndex: attemptIndex,
                            startedAt: attemptStartedAt,
                            finishedAt: Date(),
                            account: account,
                            model: requestModel,
                            category: requestCategory,
                            outcome: .httpError,
                            status: 401,
                            errorClass: .authentication
                        )
                        let quarantine = await store.markNeedsLoginOnlyIfCurrent(account)
                        if case .stale(let current, _) = quarantine,
                           let current,
                           isRetryableFreshCredential(account, current) {
                            return .retry(
                                account: current,
                                tokenRefreshed: false,
                                exhaustionHandled: exhaustionHandled,
                                finalReplay: finalReplay
                            )
                        }
                        if case .quarantined = quarantine {
                            await sink.handle(ProxyEvent(kind: .needsLogin, from: account.alias, to: nil, limit: nil, resetAt: nil))
                        }
                        try await writeError(
                            outbound,
                            status: .serviceUnavailable,
                            message: "This account needs reauthentication through its owning app: use CodexBar for managed accounts or Add Standalone in CodexSwap for standalone accounts, then select Rescan Accounts."
                        )
                        return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
                    }
                    await self.recordTelemetryAttempt(
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        startedAt: attemptStartedAt,
                        finishedAt: Date(),
                        account: account,
                        model: requestModel,
                        category: requestCategory,
                        outcome: .httpError,
                        status: 401,
                        errorClass: .authentication
                    )
                    if let next = try await self.failover(from: account, reason: .needsLogin, outbound: outbound, errBody: errBody) {
                        account = next
                        await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
                        tokenRefreshed = false
                        return .retry(
                            account: account,
                            tokenRefreshed: tokenRefreshed,
                            exhaustionHandled: exhaustionHandled,
                            finalReplay: finalReplay
                        )
                    }
                    return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
                }
                return try await self.renewalRequired(
                    account: account,
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    mode: mode,
                    outbound: outbound,
                    resolveAlternative: resolveAlternative,
                    exhaustionHandled: exhaustionHandled,
                    finalReplay: finalReplay
                )
            }

            if resp.status == .unauthorized {
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    account: account,
                    model: requestModel,
                    category: requestCategory,
                    outcome: .httpError,
                    status: 401,
                    errorClass: .authentication
                )
                _ = try await collect(resp.body, cap: 64 * 1024)
                let quarantine = await store.markNeedsLoginOnlyIfCurrent(account)
                if case .quarantined = quarantine {
                    await sink.handle(ProxyEvent.taskScoped(
                        kind: .needsLogin,
                        from: account.alias,
                        to: nil,
                        limit: nil,
                        resetAt: nil,
                        mode: mode
                    ))
                }
                try await writeError(
                    outbound,
                    status: .serviceUnavailable,
                    message: "This account needs reauthentication through its owning app: use CodexBar for managed accounts or Add Standalone in CodexSwap for standalone accounts, then select Rescan Accounts."
                )
                return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
            }

            // 429 usage limit -> rotate
            if resp.status == .tooManyRequests {
                let classified = try await collectClassificationPrefix(resp.body, cap: 64 * 1024)
                let retryAfter = retryAfterDelay(headers: resp.headers)
                let hasUsageLimit = bodyHasUsageLimit(classified.prefix)
                // A generic provider 429 is transient only while its bounded
                // Retry-After retries remain. Once those retries are exhausted,
                // apply the same single exhaustion decision used by the semantic
                // usage-limit marker. A 429 without Retry-After remains an
                // immediate passthrough (the provider did not give us evidence
                // that rotating this account is safe).
                let genericRateLimitExhausted = !hasUsageLimit
                    && retryAfter != nil
                    && transientRateLimitRetries >= 3
                if hasUsageLimit || genericRateLimitExhausted {
                    await routingLog.write(RoutingDecisionLogRecord(
                        event: hasUsageLimit ? .semanticLimit : .genericExhausted,
                        rootRequestID: rootRequestID,
                        attempt: attemptIndex,
                        status: Int(resp.status.code),
                        rateLimitKind: hasUsageLimit ? .semantic : .generic,
                        retryAfterPresent: retryAfter != nil,
                        retryAfterSeconds: retryAfter,
                        reason: hasUsageLimit ? .semanticLimit : .generic429Exhausted,
                        accountTelemetryID: account.telemetryID
                    ))
                    let (limit, resetAt) = limitInfo(headers: resp.headers, body: classified.prefix)
                    if mode.isWarmup {
                        try await self.streamClassifiedResponse(
                        outbound,
                        status: resp.status,
                        headers: resp.headers,
                        classified: classified,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory
                    )
                        return .completed(outcome: .failure, status: Int(resp.status.code))
                    }

                    // A fallback account can be exhausted independently of the
                    // root account. Continue failover with the next untried
                    // candidate, while preserving the final replay guard for a
                    // successful quota reset.
                    if exhaustionHandled {
                        guard !finalReplay else {
                            try await self.streamClassifiedResponse(
                        outbound,
                        status: resp.status,
                        headers: resp.headers,
                        classified: classified,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory,
                        hasUsageLimit: hasUsageLimit
                    )
                            return .completed(outcome: .failure, status: Int(resp.status.code))
                        }
                        await store.markLimited(account.alias, limit: limit, resetAt: resetAt, fallbackCooldown: TimeInterval(settings.defaultCooldownSeconds))
                        if requestModel == "gpt-5.6-luna" {
                            await store.recordLunaRejection(
                                account.alias,
                                until: resetAt ?? Date().addingTimeInterval(TimeInterval(settings.defaultCooldownSeconds))
                            )
                        }
                        let currentAlias = account.alias
                        let allowedAliases: [String]?
                        if case .task(let allowed, _) = mode { allowedAliases = allowed }
                        else { allowedAliases = nil }
                        guard let alternative = await resolveAlternative(currentAlias, allowedAliases) else {
                            await routingLog.write(RoutingDecisionLogRecord(
                                event: .noTargetStop,
                                rootRequestID: rootRequestID,
                                attempt: attemptIndex,
                                status: Int(resp.status.code),
                                rateLimitKind: hasUsageLimit ? .semantic : .generic,
                                retryAfterPresent: retryAfter != nil,
                                retryAfterSeconds: retryAfter,
                                routingDecision: .stop,
                                reason: .noAlternative,
                                accountTelemetryID: account.telemetryID
                            ))
                            try await self.streamClassifiedResponse(
                        outbound,
                        status: resp.status,
                        headers: resp.headers,
                        classified: classified,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory,
                        hasUsageLimit: hasUsageLimit
                    )
                            return .completed(outcome: .failure, status: Int(resp.status.code))
                        }
                        await routingLog.write(RoutingDecisionLogRecord(
                            event: .switchReplay,
                            rootRequestID: rootRequestID,
                            attempt: attemptIndex,
                            status: Int(resp.status.code),
                            rateLimitKind: hasUsageLimit ? .semantic : .generic,
                            retryAfterPresent: retryAfter != nil,
                            retryAfterSeconds: retryAfter,
                            routingDecision: .switchToAlternative,
                            reason: .switchReplay,
                            accountTelemetryID: account.telemetryID,
                            targetAccountTelemetryID: alternative.telemetryID
                        ))
                        await self.recordTelemetryAttempt(
                            rootRequestID: rootRequestID,
                            attemptIndex: attemptIndex,
                            startedAt: attemptStartedAt,
                            finishedAt: Date(),
                            account: account,
                            model: requestModel,
                            category: requestCategory,
                            outcome: .httpError,
                            status: Int(resp.status.code),
                            errorClass: hasUsageLimit ? .quotaExhausted : .rateLimit
                        )
                        await sink.handle(ProxyEvent.taskScoped(kind: .rotated, from: account.alias, to: alternative.alias, limit: limit, resetAt: resetAt, mode: mode))
                        account = alternative
                        await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
                        tokenRefreshed = false
                        finalReplay = false
                        return .retryTransient(
                            account: account,
                            retries: 0
                        )
                    }

                    exhaustionHandled = true
                    await store.markLimited(account.alias, limit: limit, resetAt: resetAt, fallbackCooldown: TimeInterval(settings.defaultCooldownSeconds))
                    if requestModel == "gpt-5.6-luna" {
                        await store.recordLunaRejection(
                            account.alias,
                            until: resetAt ?? Date().addingTimeInterval(TimeInterval(settings.defaultCooldownSeconds))
                        )
                    }
                    let currentAlias = account.alias
                    let allowedAliases: [String]?
                    if case .task(let allowed, _) = mode { allowedAliases = allowed }
                    else { allowedAliases = nil }
                    let outcome = await exhaustionHandler.decide(
                        settings: settings,
                        mode: mode,
                        currentAlias: currentAlias,
                        resolveAlternative: { [resolveAlternative] in
                            await resolveAlternative(currentAlias, allowedAliases)
                        }
                    )
                    switch outcome.decision {
                    case .retryCurrent:
                        await self.recordTelemetryAttempt(
                            rootRequestID: rootRequestID,
                            attemptIndex: attemptIndex,
                            startedAt: attemptStartedAt,
                            finishedAt: Date(),
                            account: account,
                            model: requestModel,
                            category: requestCategory,
                            outcome: .httpError,
                            status: Int(resp.status.code),
                            errorClass: hasUsageLimit ? .quotaExhausted : .rateLimit
                        )
                        tokenRefreshed = false
                        finalReplay = true
                        return .retry(
                            account: account,
                            tokenRefreshed: tokenRefreshed,
                            exhaustionHandled: exhaustionHandled,
                            finalReplay: finalReplay
                        )
                    case .switchTo:
                        guard let alternative = outcome.alternative else {
                            await routingLog.write(RoutingDecisionLogRecord(
                                event: .noTargetStop,
                                rootRequestID: rootRequestID,
                                attempt: attemptIndex,
                                status: Int(resp.status.code),
                                rateLimitKind: hasUsageLimit ? .semantic : .generic,
                                retryAfterPresent: retryAfter != nil,
                                retryAfterSeconds: retryAfter,
                                routingDecision: .stop,
                                reason: .noAlternative,
                                accountTelemetryID: account.telemetryID
                            ))
                            try await self.streamClassifiedResponse(
                        outbound,
                        status: resp.status,
                        headers: resp.headers,
                        classified: classified,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory,
                        hasUsageLimit: hasUsageLimit
                    )
                            return .completed(outcome: .failure, status: Int(resp.status.code))
                        }
                        await routingLog.write(RoutingDecisionLogRecord(
                            event: .switchReplay,
                            rootRequestID: rootRequestID,
                            attempt: attemptIndex,
                            status: Int(resp.status.code),
                            rateLimitKind: hasUsageLimit ? .semantic : .generic,
                            retryAfterPresent: retryAfter != nil,
                            retryAfterSeconds: retryAfter,
                            routingDecision: .switchToAlternative,
                            reason: .switchReplay,
                            accountTelemetryID: account.telemetryID,
                            targetAccountTelemetryID: alternative.telemetryID
                        ))
                        await self.recordTelemetryAttempt(
                            rootRequestID: rootRequestID,
                            attemptIndex: attemptIndex,
                            startedAt: attemptStartedAt,
                            finishedAt: Date(),
                            account: account,
                            model: requestModel,
                            category: requestCategory,
                            outcome: .httpError,
                            status: Int(resp.status.code),
                            errorClass: hasUsageLimit ? .quotaExhausted : .rateLimit
                        )
                        await sink.handle(ProxyEvent.taskScoped(kind: .rotated, from: account.alias, to: alternative.alias, limit: limit, resetAt: resetAt, mode: mode))
                        account = alternative
                        await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
                        tokenRefreshed = false
                        finalReplay = false
                        return .retryTransient(
                            account: account,
                            retries: 0
                        )
                    case .stopAndNotify:
                        await routingLog.write(RoutingDecisionLogRecord(
                            event: .noTargetStop,
                            rootRequestID: rootRequestID,
                            attempt: attemptIndex,
                            status: Int(resp.status.code),
                            rateLimitKind: hasUsageLimit ? .semantic : .generic,
                            retryAfterPresent: retryAfter != nil,
                            retryAfterSeconds: retryAfter,
                            routingDecision: .stop,
                            reason: .policyStop,
                            accountTelemetryID: account.telemetryID
                        ))
                        await sink.handle(ProxyEvent.taskScoped(kind: .exhausted, from: account.alias, to: nil, limit: limit, resetAt: resetAt, mode: mode))
                        try await self.streamClassifiedResponse(
                        outbound,
                        status: resp.status,
                        headers: resp.headers,
                        classified: classified,
                        account: account,
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        attemptStartedAt: attemptStartedAt,
                        requestModel: requestModel,
                        requestCategory: requestCategory,
                        hasUsageLimit: hasUsageLimit
                    )
                        return .completed(outcome: .failure, status: Int(resp.status.code))
                    }
                }
                // Cloudflare may return a transient edge 429 without Codex's
                // `usage_limit_reached` marker. Honor its Retry-After and retry
                // inside the proxy so every Codex client does not immediately
                // replay the same request in lockstep.
                if let retryAfter, transientRateLimitRetries < 3 {
                    await routingLog.write(RoutingDecisionLogRecord(
                        event: .genericRetryCurrent,
                        rootRequestID: rootRequestID,
                        attempt: attemptIndex,
                        status: Int(resp.status.code),
                        rateLimitKind: .generic,
                        retryAfterPresent: true,
                        retryAfterSeconds: retryAfter,
                        routingDecision: .retryCurrent,
                        reason: .genericRetryAfter,
                        accountTelemetryID: account.telemetryID
                    ))
                    await self.recordTelemetryAttempt(
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        startedAt: attemptStartedAt,
                        finishedAt: Date(),
                        account: account,
                        model: requestModel,
                        category: requestCategory,
                        outcome: .httpError,
                        status: Int(resp.status.code),
                        errorClass: .rateLimit
                    )
                    await self.upstreamRateLimitBackoff.note(retryAfter: retryAfter)
                    return .retryTransient(account: account, retries: transientRateLimitRetries + 1)
                }
                try await self.streamClassifiedResponse(
                    outbound,
                    status: resp.status,
                    headers: resp.headers,
                    classified: classified,
                    account: account,
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    attemptStartedAt: attemptStartedAt,
                    requestModel: requestModel,
                    requestCategory: requestCategory
                )
                return .completed(outcome: .failure, status: Int(resp.status.code))
            }

            // A 401 reaching here was suppressed by the burn guard; clearing would defeat it.
            if resp.status != .unauthorized {
                await burn.clear(alias: account.alias)
            }
            await self.publishServedActivity(account.alias, mode: mode)
            if bindSelectionOnSuccess, resp.status.code >= 200, resp.status.code < 300 {
                await self.recordSelection(account.alias, mode: mode, interactiveKey: interactiveKey)
            }
            await self.log("\(head.method.rawValue) \(path) account=\(account.alias) -> \(resp.status.code)")
            await self.bindResponseTurnState(
                headers: resp.headers,
                mode: mode,
                method: head.method,
                path: path,
                alias: account.alias,
                requestKey: interactiveKey
            )
            if head.method == .GET, path == "/backend-api/codex/models",
               resp.status.code >= 200, resp.status.code < 300 {
                return try await self.deliverCodexModelsCatalog(
                    outbound,
                    response: resp,
                    account: account,
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    attemptStartedAt: attemptStartedAt,
                    requestModel: requestModel,
                    requestCategory: requestCategory
                )
            }
            try await self.streamResponse(
                outbound,
                response: resp,
                account: account,
                rootRequestID: rootRequestID,
                attemptIndex: attemptIndex,
                attemptStartedAt: attemptStartedAt,
                requestModel: requestModel,
                requestCategory: requestCategory
            )
            return .completed(
                outcome: resp.status.code >= 200 && resp.status.code < 300 ? .success : .failure,
                status: Int(resp.status.code)
            )
        }
    }

    private func publishServedActivity(_ alias: String, mode: ProxyRequestMode) async {
        guard !mode.isWarmup else { return }
        let now = Date()
        let monotonicNow = ContinuousClock.now
        let previousActivityAlias = lastActivityAlias
        recordActivity(alias, at: now)
        let intervalSeconds = config.servedEventCoalesceInterval.isFinite ? max(0, config.servedEventCoalesceInterval) : 30
        let coalesceInterval = Duration.seconds(intervalSeconds)
        let coalesceExpired = lastServedEventAt.map {
            $0.duration(to: monotonicNow) >= coalesceInterval
        } ?? true
        guard previousActivityAlias != alias || lastServedEventRunID != mode.taskRunID || coalesceExpired else { return }
        lastServedEventAt = monotonicNow
        lastServedEventRunID = mode.taskRunID
        await sink.handle(ProxyEvent(kind: .served, from: alias, to: nil, limit: nil, resetAt: nil, runID: mode.taskRunID))
    }

    private func renewalRequired(
        account: Account,
        rootRequestID: UUID,
        attemptIndex: Int,
        mode: ProxyRequestMode,
        outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        resolveAlternative: @escaping @Sendable (_ currentAlias: String, _ allowedAliases: [String]?) async -> Account?,
        exhaustionHandled: Bool,
        finalReplay: Bool
    ) async throws -> ProxyAttemptResult {
        await recordAuthDecision(.authFailure, reason: .renewalRequired, account: account,
                                 rootRequestID: rootRequestID, attemptIndex: attemptIndex, status: 503)
        guard !mode.isWarmup else {
            try await writeError(
                outbound,
                status: .serviceUnavailable,
                message: "CodexSwap account requires renewal by its credential owner"
            )
            return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
        }
        let allowedAliases: [String]?
        if case .task(let allowed, _) = mode { allowedAliases = allowed }
        else { allowedAliases = nil }
        if let alternative = await resolveAlternative(account.alias, allowedAliases) {
            return .retryOnSuccessfulSelection(
                account: alternative,
                tokenRefreshed: false,
                exhaustionHandled: exhaustionHandled,
                finalReplay: finalReplay
            )
        }
        try await writeError(
            outbound,
            status: .serviceUnavailable,
            message: "CodexSwap account requires renewal by its credential owner"
        )
        return .completed(outcome: .failure, status: Int(HTTPResponseStatus.serviceUnavailable.code))
    }

    private func recordAuthDecision(
        _ event: RoutingDecisionLogEvent,
        reason: RoutingDecisionLogReason,
        account: Account,
        rootRequestID: UUID,
        attemptIndex: Int,
        status: Int? = nil
    ) async {
        await routingLog.write(RoutingDecisionLogRecord(
            event: event, rootRequestID: rootRequestID, attempt: attemptIndex,
            status: status, reason: reason, accountTelemetryID: account.telemetryID
        ))
    }

    private func recordTelemetryAttempt(
        rootRequestID: UUID,
        attemptIndex: Int,
        startedAt: Date,
        finishedAt: Date,
        firstChunkAt: Date? = nil,
        account: Account,
        model: String,
        category: UsageTelemetryRequestCategory,
        outcome: UsageTelemetryAttemptOutcome,
        status: Int?,
        errorClass: UsageTelemetryErrorClass?,
        inputTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        cacheWriteInputTokens: Int? = nil,
        outputTokens: Int? = nil,
        sample: ProxyUsageSample? = nil
    ) async {
        let diagnosticOutcome: DiagnosticOutcome = outcome == .cancelled ? .cancelled : outcome == .success ? .succeeded : .failed
        let diagnosticCode: DiagnosticCode
        switch errorClass {
        case .authentication: diagnosticCode = .unauthorized
        case .rateLimit, .quotaExhausted: diagnosticCode = .rateLimited
        case .timeout: diagnosticCode = .timeout
        case .network: diagnosticCode = .network
        case .upstream5xx: diagnosticCode = .unavailable
        case .malformedResponse: diagnosticCode = .invalidInput
        case .cancelled: diagnosticCode = .none
        case .other: diagnosticCode = .unknown
        case nil:
            diagnosticCode = status == 401 || status == 403 ? .unauthorized : status == 429 ? .rateLimited : outcome == .transportError ? .network : .none
        }
        if var set = self.recordedTelemetryAttempts[rootRequestID] {
            if set.contains(attemptIndex) { return }
            set.insert(attemptIndex)
            self.recordedTelemetryAttempts[rootRequestID] = set
        } else {
            self.recordedTelemetryAttempts[rootRequestID] = [attemptIndex]
        }

        DiagnosticsLog.shared.record(component: .proxy, operation: .request, outcome: diagnosticOutcome, level: diagnosticOutcome == .failed ? .warning : .info, code: diagnosticCode, correlationID: rootRequestID, status: status, durationMilliseconds: Int(max(0, finishedAt.timeIntervalSince(startedAt)) * 1_000), count: attemptIndex)
        guard let telemetry else { return }

        let resolvedInput = inputTokens ?? sample?.inputTokens
        let resolvedCached = cachedInputTokens ?? (sample?.cachedInputPresence == .present ? sample?.cachedInputTokens : nil)
        let resolvedCacheWrite = cacheWriteInputTokens ?? (sample?.cacheWriteInputPresence == .present ? sample?.cacheWriteInputTokens : nil)
        let resolvedOutput = outputTokens ?? sample?.outputTokens
        let resolvedModel = sample?.model ?? model

        let estimatedCost: Double?
        let costCompleteness: CostAvailability?
        if let inp = resolvedInput, let out = resolvedOutput {
            if let price = UsageAnalytics.knownPrice(for: resolvedModel) {
                estimatedCost = UsageAnalytics.estimatedCost(
                    inputTokens: inp,
                    cachedInputTokens: resolvedCached,
                    cacheWriteInputTokens: resolvedCacheWrite,
                    outputTokens: out,
                    price: price
                )
                if resolvedCached != nil && resolvedCacheWrite != nil {
                    costCompleteness = .complete
                } else {
                    costCompleteness = .partial
                }
            } else {
                estimatedCost = nil
                costCompleteness = .unavailable
            }
        } else {
            estimatedCost = nil
            costCompleteness = nil
        }

        let event = UsageTelemetryAttemptEvent(
            rootRequestID: rootRequestID,
            attemptIndex: max(0, attemptIndex - 1),
            startedAt: startedAt,
            finishedAt: finishedAt,
            firstChunkAt: firstChunkAt,
            accountTelemetryID: account.telemetryID,
            provider: .openAI,
            model: resolvedModel,
            category: category,
            outcome: outcome,
            httpStatusCode: status,
            errorClass: errorClass,
            inputTokens: resolvedInput,
            cachedInputTokens: resolvedCached,
            cacheWriteInputTokens: resolvedCacheWrite,
            outputTokens: resolvedOutput,
            estimatedCostUSD: estimatedCost,
            costCompleteness: costCompleteness
        )
        Task { await telemetry.recordAttempt(event) }
    }

    private func recordGatewayRoutingTerminalIfNeeded(
        rootRequestID: UUID,
        attemptCount: Int,
        status: Int?,
        outcome: UsageTelemetryRootOutcome
    ) async {
        guard pendingGatewayTerminals.remove(rootRequestID) != nil else { return }
        await recordRoutingTerminal(
            rootRequestID: rootRequestID,
            attemptCount: attemptCount,
            status: status,
            account: nil,
            outcome: outcome
        )
    }

    private func recordRoutingTerminal(
        rootRequestID: UUID,
        attemptCount: Int,
        status: Int?,
        account: Account?,
        outcome: UsageTelemetryRootOutcome
    ) async {
        self.recordedTelemetryAttempts.removeValue(forKey: rootRequestID)
        await routingLog.write(RoutingDecisionLogRecord(
            event: .requestTerminal,
            rootRequestID: rootRequestID,
            attemptCount: attemptCount,
            status: status,
            routingDecision: outcome == .success ? .success : .failure,
            reason: outcome == .success ? .terminalSuccess : .terminalFailure,
            accountTelemetryID: account?.telemetryID
        ))
    }

    private func telemetryErrorClass(for status: HTTPResponseStatus) -> UsageTelemetryErrorClass? {
        switch status.code {
        case 401, 403: return .authentication
        case 408: return .timeout
        case 429: return .rateLimit
        case 500...599: return .upstream5xx
        default: return status.code >= 400 ? .other : nil
        }
    }

    private func eligibleAlternative(mode: ProxyRequestMode, excluding alias: String, settings: Settings) async -> Account? {
        let allowed: [String]
        if case .task(let taskAliases, _) = mode {
            allowed = taskAliases
        } else {
            allowed = await store.all().map(\.alias)
        }
        return await store.reserveBestEligible(
            among: allowed,
            excluding: alias,
            primaryThreshold: settings.primaryThresholdPercent,
            secondaryThreshold: settings.secondaryThresholdPercent,
            avoidingLeased: mode.isTask ? true : (settings.rotationStrategy == .roundRobin)
        )
    }

    private func selectNextTaskAccount(mode: ProxyRequestMode, excluding alias: String) async -> Account? {
        let settings = await settingsProvider()
        let allowed: [String]
        if case .task(let aliases, _) = mode { allowed = aliases }
        else { allowed = await store.all().map(\.alias) }
        guard let next = await store.reserveBestEligible(
            among: allowed,
            excluding: alias,
            primaryThreshold: settings.primaryThresholdPercent,
            secondaryThreshold: settings.secondaryThresholdPercent,
            avoidingLeased: true
        ) else { return nil }
        await recordSelection(next.alias, mode: mode, interactiveKey: nil)
        return next
    }

    func recordSelection(_ alias: String, mode: ProxyRequestMode, interactiveKey: String?) async {
        if let interactiveKey {
            await interactiveSelector.bind(interactiveKey, alias: alias, preserving: interactiveKey)
        }
        guard let runID = mode.taskRunID else { return }
        taskRunPins.update(runID: runID, alias: alias)
        await sink.handle(ProxyEvent(
            kind: .served,
            from: alias,
            to: nil,
            limit: nil,
            resetAt: nil,
            runID: runID
        ))
    }

    private func taskFailover(from account: Account, mode: ProxyRequestMode, outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>, status: HTTPResponseStatus, headers: HTTPHeaders, errBody: ByteBuffer) async throws -> Account? {
        let quarantine = await store.markNeedsLoginOnlyIfCurrent(account)
        if case .stale(let current, _) = quarantine,
           let current,
           isRetryableFreshCredential(account, current) {
            return current
        }
        let next: Account?
        switch quarantine {
        case .quarantined, .stale:
            next = await selectNextTaskAccount(mode: mode, excluding: account.alias)
        case .notFound, .persistenceFailed:
            next = nil
        }
        if case .quarantined = quarantine {
            await sink.handle(ProxyEvent.taskScoped(
                kind: .needsLogin,
                from: account.alias,
                to: next?.alias,
                limit: nil,
                resetAt: nil,
                mode: mode
            ))
        }
        guard let next else {
            if status == .unauthorized {
                try await writeError(
                    outbound,
                    status: .serviceUnavailable,
                    message: "This account needs reauthentication through its owning app: use CodexBar for managed accounts or Add Standalone in CodexSwap for standalone accounts, then select Rescan Accounts."
                )
            } else {
                try await deliverBuffered(outbound, status: status, headers: headers, body: errBody)
            }
            return nil
        }
        return next
    }

    private enum FailoverReason { case needsLogin }

    private func failover(from account: Account, reason: FailoverReason, outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>, errBody: ByteBuffer) async throws -> Account? {
        let quarantine = await store.markNeedsLoginIfCurrent(account)
        if case .stale(let current, _) = quarantine,
           let current,
           isRetryableFreshCredential(account, current) {
            return current
        }
        let next: Account?
        if case .quarantined(let quarantinedNext) = quarantine {
            next = quarantinedNext
            await sink.handle(ProxyEvent(kind: .needsLogin, from: account.alias, to: next?.alias, limit: nil, resetAt: nil))
        } else if case .stale(_, let staleNext) = quarantine {
            next = staleNext
        } else {
            next = nil
        }
        guard let next else {
            try await writeError(
                outbound,
                status: .serviceUnavailable,
                message: "This account needs reauthentication through its owning app: use CodexBar for managed accounts or Add Standalone in CodexSwap for standalone accounts, then select Rescan Accounts."
            )
            return nil
        }
        return next
    }

    private func recoverManagedAccount(
        _ account: Account,
        store: AccountStore
    ) async -> Account? {
        guard let hydrated = await store.hydrateFromManagedHome(account.alias),
              hydrated.accessToken != account.accessToken,
              !accessTokenExpired(hydrated.accessToken) else {
            return nil
        }
        return hydrated
    }

    private static let codexModelsCatalogByteCap = 32 * 1024 * 1024

    private func deliverCodexModelsCatalog(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        response resp: HTTPClientResponse,
        account: Account,
        rootRequestID: UUID,
        attemptIndex: Int,
        attemptStartedAt: Date,
        requestModel: String,
        requestCategory: UsageTelemetryRequestCategory
    ) async throws -> ProxyAttemptResult {
        let upstreamCatalog = try await collect(resp.body, cap: Self.codexModelsCatalogByteCap)
        let originalData = Data(buffer: upstreamCatalog)
        let settings = await settingsProvider()
        let dispatcherModels = await config.dispatcherCatalog.routableDispatcherModels(
            settings: settings,
            httpClient: self.bridgedHTTPClient
        )
        let knownDispatcherSlugs = await config.dispatcherCatalog.cachedKnownDispatcherSlugs()
        let cleanCatalog = DispatcherUpstream.strippingClonedDispatcherEntries(
            from: originalData,
            knownDispatcherSlugs: knownDispatcherSlugs
        ) ?? originalData
        let finalData: Data
        if !dispatcherModels.isEmpty,
           let merged = DispatcherUpstream.mergingDispatcherSlugs(
               upstreamCatalogBody: cleanCatalog,
               dispatcherModels: dispatcherModels
           ) {
            finalData = merged
        } else {
            finalData = cleanCatalog
        }
        let bodyToDeliver: ByteBuffer
        var headersToDeliver = resp.headers
        if finalData != originalData {
            headersToDeliver.remove(name: "Content-Encoding")
            bodyToDeliver = ByteBuffer(data: finalData)
        } else {
            bodyToDeliver = upstreamCatalog
        }
        await self.recordTelemetryAttempt(
            rootRequestID: rootRequestID,
            attemptIndex: attemptIndex,
            startedAt: attemptStartedAt,
            finishedAt: Date(),
            account: account,
            model: requestModel,
            category: requestCategory,
            outcome: .success,
            status: Int(resp.status.code),
            errorClass: nil
        )
        try await deliverBuffered(outbound, status: resp.status, headers: headersToDeliver, body: bodyToDeliver)
        return .completed(outcome: .success, status: Int(resp.status.code))
    }

    private func forward(head: HTTPRequestHead, body: Data, account: Account, target: URL) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(url: target.absoluteString)
        request.method = head.method
        let forceIdentityEncoding = head.method == .GET
            && splitPathQuery(head.uri).0 == "/backend-api/codex/models"
        request.headers = proxyUpstreamHeaders(
            head.headers,
            account: account,
            forceIdentityEncoding: forceIdentityEncoding
        )
        if !body.isEmpty { request.body = .bytes(ByteBuffer(bytes: body)) }
        return try await httpClient.execute(request, timeout: .seconds(600))
    }

    // MARK: - Response writing

    private func streamResponse(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        response: HTTPClientResponse,
        account: Account,
        rootRequestID: UUID,
        attemptIndex: Int,
        attemptStartedAt: Date,
        requestModel: String,
        requestCategory: UsageTelemetryRequestCategory
    ) async throws {
        var headers = filteredResponseHeaders(response.headers)
        if headers.first(name: "Content-Length") == nil {
            headers.add(name: "Transfer-Encoding", value: "chunked")
        }
        let respHead = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        do {
            try await outbound.write(.head(respHead))
        } catch {
            await self.recordTelemetryAttempt(
                rootRequestID: rootRequestID,
                attemptIndex: attemptIndex,
                startedAt: attemptStartedAt,
                finishedAt: Date(),
                firstChunkAt: nil,
                account: account,
                model: requestModel,
                category: requestCategory,
                outcome: Task.isCancelled ? .cancelled : .transportError,
                status: Int(response.status.code),
                errorClass: Task.isCancelled ? .cancelled : .network
            )
            throw ProxyStreamRelayFailure.downstreamHead(cancelled: Task.isCancelled)
        }
        var scanner = SSEUsageScanner()
        var iterator = response.body.makeAsyncIterator()
        var firstChunkAt: Date?
        var lastSample: ProxyUsageSample?
        while true {
            let chunk: ByteBuffer?
            do {
                chunk = try await iterator.next()
            } catch {
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    firstChunkAt: firstChunkAt,
                    account: account,
                    model: lastSample?.model ?? requestModel,
                    category: requestCategory,
                    outcome: Task.isCancelled ? .cancelled : .transportError,
                    status: Int(response.status.code),
                    errorClass: Task.isCancelled ? .cancelled : .network,
                    sample: lastSample
                )
                throw ProxyStreamRelayFailure.upstreamBody(cancelled: Task.isCancelled)
            }
            guard let chunk else { break }
            if firstChunkAt == nil { firstChunkAt = Date() }
            do {
                try await outbound.write(.body(.byteBuffer(chunk)))
            } catch {
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    firstChunkAt: firstChunkAt,
                    account: account,
                    model: lastSample?.model ?? requestModel,
                    category: requestCategory,
                    outcome: Task.isCancelled ? .cancelled : .transportError,
                    status: Int(response.status.code),
                    errorClass: Task.isCancelled ? .cancelled : .network,
                    sample: lastSample
                )
                throw ProxyStreamRelayFailure.downstreamBody(cancelled: Task.isCancelled)
            }
            scanner.feed(chunk)
            if let sample = scanner.consume() {
                lastSample = sample
                await sink.handle(ProxyEvent(
                    kind: .usage,
                    from: account.alias,
                    to: nil,
                    limit: nil,
                    resetAt: nil,
                    usage: sample
                ))
            }
        }
        // Streams may end without a trailing newline; flush any tail line.
        if let sample = scanner.finish() {
            lastSample = sample
            await sink.handle(ProxyEvent(
                kind: .usage,
                from: account.alias,
                to: nil,
                limit: nil,
                resetAt: nil,
                usage: sample
            ))
        }
        do {
            try await outbound.write(.end(nil))
        } catch {
            await self.recordTelemetryAttempt(
                rootRequestID: rootRequestID,
                attemptIndex: attemptIndex,
                startedAt: attemptStartedAt,
                finishedAt: Date(),
                firstChunkAt: firstChunkAt,
                account: account,
                model: lastSample?.model ?? requestModel,
                category: requestCategory,
                outcome: Task.isCancelled ? .cancelled : .transportError,
                status: Int(response.status.code),
                errorClass: Task.isCancelled ? .cancelled : .network,
                sample: lastSample
            )
            throw ProxyStreamRelayFailure.downstreamEnd(cancelled: Task.isCancelled)
        }

        await self.recordTelemetryAttempt(
            rootRequestID: rootRequestID,
            attemptIndex: attemptIndex,
            startedAt: attemptStartedAt,
            finishedAt: Date(),
            firstChunkAt: firstChunkAt,
            account: account,
            model: lastSample?.model ?? requestModel,
            category: requestCategory,
            outcome: response.status.code >= 200 && response.status.code < 300 ? .success : .httpError,
            status: Int(response.status.code),
            errorClass: self.telemetryErrorClass(for: response.status),
            sample: lastSample
        )
    }

    private func deliverBuffered(_ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>, status: HTTPResponseStatus, headers upstreamHeaders: HTTPHeaders, body: ByteBuffer) async throws {
        var headers = filteredResponseHeaders(upstreamHeaders)
        headers.remove(name: "Content-Length")
        headers.add(name: "Content-Length", value: String(body.readableBytes))
        let respHead = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        try await outbound.write(.head(respHead))
        try await outbound.write(.body(.byteBuffer(body)))
        try await outbound.write(.end(nil))
    }

    private func writeQuotaHubResponse(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        response: QuotaHubResponse,
        includeBody: Bool = true,
        closeConnection: Bool = false
    ) async throws {
        var buf = ByteBuffer()
        buf.writeBytes(response.body)
        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            headers.add(name: name, value: value)
        }
        headers.replaceOrAdd(name: "Content-Length", value: String(buf.readableBytes))
        if closeConnection {
            headers.replaceOrAdd(name: "Connection", value: "close")
        }
        let respHead = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        try await outbound.write(.head(respHead))
        if includeBody && buf.readableBytes > 0 {
            try await outbound.write(.body(.byteBuffer(buf)))
        }
        try await outbound.write(.end(nil))
    }

    private func writeError(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        status: HTTPResponseStatus,
        message: String,
        extraHeaders: [(String, String)] = []
    ) async throws {
        var buf = ByteBuffer()
        buf.writeString(message)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        headers.add(name: "Content-Length", value: String(buf.readableBytes))
        for (name, value) in extraHeaders {
            headers.add(name: name, value: value)
        }
        let respHead = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        try await outbound.write(.head(respHead))
        try await outbound.write(.body(.byteBuffer(buf)))
        try await outbound.write(.end(nil))
    }

    nonisolated private func filteredResponseHeaders(_ headers: HTTPHeaders) -> HTTPHeaders {
        var out = HTTPHeaders()
        let drop: Set<String> = ["transfer-encoding", "connection", "keep-alive", "proxy-connection", "upgrade"]
        for (name, value) in headers where !drop.contains(name.lowercased()) {
            out.add(name: name, value: value)
        }
        return out
    }

    private func collect(_ body: HTTPClientResponse.Body, cap: Int) async throws -> ByteBuffer {
        var buf = ByteBuffer()
        for try await chunk in body {
            buf.writeImmutableBuffer(chunk)
            if buf.readableBytes >= cap { break }
        }
        return buf
    }

    private struct ClassifiedResponseBody {
        let prefix: ByteBuffer
        let boundaryRemainder: ByteBuffer?
        let isExhausted: Bool
        var iterator: HTTPClientResponse.Body.AsyncIterator
    }

    private func collectClassificationPrefix(
        _ body: HTTPClientResponse.Body,
        cap: Int
    ) async throws -> sending ClassifiedResponseBody {
        var prefix = ByteBuffer()
        var iterator = body.makeAsyncIterator()
        var isExhausted = false
        while prefix.readableBytes < cap {
            guard var chunk = try await iterator.next() else {
                isExhausted = true
                break
            }
            let remaining = cap - prefix.readableBytes
            if chunk.readableBytes <= remaining {
                prefix.writeImmutableBuffer(chunk)
            } else {
                if let prefixSlice = chunk.readSlice(length: remaining) {
                    prefix.writeImmutableBuffer(prefixSlice)
                }
                return ClassifiedResponseBody(prefix: prefix, boundaryRemainder: chunk, isExhausted: false, iterator: iterator)
            }
        }
        return ClassifiedResponseBody(prefix: prefix, boundaryRemainder: nil, isExhausted: isExhausted, iterator: iterator)
    }

    private func streamClassifiedResponse(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        status: HTTPResponseStatus,
        headers upstreamHeaders: HTTPHeaders,
        classified: sending ClassifiedResponseBody,
        account: Account,
        rootRequestID: UUID,
        attemptIndex: Int,
        attemptStartedAt: Date,
        requestModel: String,
        requestCategory: UsageTelemetryRequestCategory,
        hasUsageLimit: Bool = false
    ) async throws {
        var headers = filteredResponseHeaders(upstreamHeaders)
        if headers.first(name: "Content-Length") == nil {
            headers.add(name: "Transfer-Encoding", value: "chunked")
        }
        do {
            try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers)))
        } catch {
            await self.recordTelemetryAttempt(
                rootRequestID: rootRequestID,
                attemptIndex: attemptIndex,
                startedAt: attemptStartedAt,
                finishedAt: Date(),
                account: account,
                model: requestModel,
                category: requestCategory,
                outcome: Task.isCancelled ? .cancelled : .transportError,
                status: Int(status.code),
                errorClass: Task.isCancelled ? .cancelled : .network
            )
            throw ProxyStreamRelayFailure.downstreamHead(cancelled: Task.isCancelled)
        }
        var firstChunkAt: Date?
        var scanner = SSEUsageScanner()
        if classified.prefix.readableBytes > 0 {
            if firstChunkAt == nil { firstChunkAt = Date() }
            scanner.feed(classified.prefix)
            do {
                try await outbound.write(.body(.byteBuffer(classified.prefix)))
            } catch {
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    firstChunkAt: firstChunkAt,
                    account: account,
                    model: requestModel,
                    category: requestCategory,
                    outcome: Task.isCancelled ? .cancelled : .transportError,
                    status: Int(status.code),
                    errorClass: Task.isCancelled ? .cancelled : .network
                )
                throw ProxyStreamRelayFailure.downstreamBody(cancelled: Task.isCancelled)
            }
        }
        if let remainder = classified.boundaryRemainder, remainder.readableBytes > 0 {
            if firstChunkAt == nil { firstChunkAt = Date() }
            scanner.feed(remainder)
            do {
                try await outbound.write(.body(.byteBuffer(remainder)))
            } catch {
                await self.recordTelemetryAttempt(
                    rootRequestID: rootRequestID,
                    attemptIndex: attemptIndex,
                    startedAt: attemptStartedAt,
                    finishedAt: Date(),
                    firstChunkAt: firstChunkAt,
                    account: account,
                    model: requestModel,
                    category: requestCategory,
                    outcome: Task.isCancelled ? .cancelled : .transportError,
                    status: Int(status.code),
                    errorClass: Task.isCancelled ? .cancelled : .network
                )
                throw ProxyStreamRelayFailure.downstreamBody(cancelled: Task.isCancelled)
            }
        }
        if !classified.isExhausted {
            var iterator = classified.iterator
            while true {
                let chunk: ByteBuffer?
                do {
                    chunk = try await iterator.next()
                } catch {
                    await self.recordTelemetryAttempt(
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        startedAt: attemptStartedAt,
                        finishedAt: Date(),
                        firstChunkAt: firstChunkAt,
                        account: account,
                        model: requestModel,
                        category: requestCategory,
                        outcome: Task.isCancelled ? .cancelled : .transportError,
                        status: Int(status.code),
                        errorClass: Task.isCancelled ? .cancelled : .network
                    )
                    throw ProxyStreamRelayFailure.upstreamBody(cancelled: Task.isCancelled)
                }
                guard let chunk else { break }
                if firstChunkAt == nil { firstChunkAt = Date() }
                scanner.feed(chunk)
                do {
                    try await outbound.write(.body(.byteBuffer(chunk)))
                } catch {
                    await self.recordTelemetryAttempt(
                        rootRequestID: rootRequestID,
                        attemptIndex: attemptIndex,
                        startedAt: attemptStartedAt,
                        finishedAt: Date(),
                        firstChunkAt: firstChunkAt,
                        account: account,
                        model: requestModel,
                        category: requestCategory,
                        outcome: Task.isCancelled ? .cancelled : .transportError,
                        status: Int(status.code),
                        errorClass: Task.isCancelled ? .cancelled : .network
                    )
                    throw ProxyStreamRelayFailure.downstreamBody(cancelled: Task.isCancelled)
                }
            }
        }
        let sample = scanner.finish()
        do {
            try await outbound.write(.end(nil))
        } catch {
            await self.recordTelemetryAttempt(
                rootRequestID: rootRequestID,
                attemptIndex: attemptIndex,
                startedAt: attemptStartedAt,
                finishedAt: Date(),
                firstChunkAt: firstChunkAt,
                account: account,
                model: sample?.model ?? requestModel,
                category: requestCategory,
                outcome: Task.isCancelled ? .cancelled : .transportError,
                status: Int(status.code),
                errorClass: Task.isCancelled ? .cancelled : .network,
                sample: sample
            )
            throw ProxyStreamRelayFailure.downstreamEnd(cancelled: Task.isCancelled)
        }
        await self.recordTelemetryAttempt(
            rootRequestID: rootRequestID,
            attemptIndex: attemptIndex,
            startedAt: attemptStartedAt,
            finishedAt: Date(),
            firstChunkAt: firstChunkAt,
            account: account,
            model: sample?.model ?? requestModel,
            category: requestCategory,
            outcome: status.code >= 200 && status.code < 300 ? .success : .httpError,
            status: Int(status.code),
            errorClass: (hasUsageLimit && status == .tooManyRequests) ? .quotaExhausted : self.telemetryErrorClass(for: status),
            sample: sample
        )
    }
}

// MARK: - Detection helpers

/// Incremental observer for streamed SSE bodies. Forwards nothing; it only watches
/// complete lines for `response.completed` payloads and extracts token usage once.
/// Memory stays bounded: partial lines beyond the cap are discarded until the next newline.
struct SSEUsageScanner {
    static let maxLineBytes = 1024 * 1024

    private var pending = [UInt8]()
    private var rawBody = [UInt8]()
    private var oversizedLine = false
    private var didExtractUsage = false
    /// Set when a completed response's usage has been parsed; consume via `consume()`.
    private var extracted: ProxyUsageSample?

    /// Returns and clears the extracted sample, if any.
    mutating func consume() -> ProxyUsageSample? {
        guard let sample = extracted else { return nil }
        extracted = nil
        return sample
    }

    /// Processes any unterminated tail line when the stream ends without a newline,
    /// or parses the accumulated buffered JSON payload if not already extracted.
    mutating func finish() -> ProxyUsageSample? {
        guard !didExtractUsage else { return consume() }
        if !oversizedLine, !pending.isEmpty {
            processLine(pending)
            pending.removeAll(keepingCapacity: true)
        }
        oversizedLine = false
        if extracted == nil, !rawBody.isEmpty {
            if let object = try? JSONSerialization.jsonObject(with: Data(rawBody), options: [.fragmentsAllowed]) as? [String: Any] {
                _ = extractUsage(from: object)
            }
        }
        return consume()
    }

    mutating func feed(_ chunk: ByteBuffer) {
        guard !didExtractUsage else { return }
        let bytes = chunk.getBytes(at: chunk.readerIndex, length: chunk.readableBytes) ?? []
        if rawBody.count < Self.maxLineBytes {
            let available = Self.maxLineBytes - rawBody.count
            rawBody.append(contentsOf: bytes.prefix(available))
        }
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if !oversizedLine { processLine(pending) }
                pending.removeAll(keepingCapacity: true)
                oversizedLine = false
                if extracted != nil { return }
            } else {
                if pending.count < Self.maxLineBytes {
                    pending.append(byte)
                } else {
                    oversizedLine = true
                }
            }
        }
    }

    private mutating func extractUsage(from object: [String: Any]) -> Bool {
        let responseObj = (object["response"] as? [String: Any]) ?? object
        let model = (responseObj["model"] as? String) ?? (object["model"] as? String)
        guard let model, !model.isEmpty else { return false }

        let usage = (responseObj["usage"] as? [String: Any]) ?? (object["usage"] as? [String: Any])
        guard let usage else { return false }

        func intField(_ name: String, in source: [String: Any]) -> Int? {
            UsageSafety.nonNegativeInteger(source[name])
        }

        guard let input = intField("input_tokens", in: usage) ?? intField("prompt_tokens", in: usage),
              let output = intField("output_tokens", in: usage) ?? intField("completion_tokens", in: usage) else {
            return false
        }

        let inputDetails = (usage["input_tokens_details"] as? [String: Any])
            ?? (usage["prompt_tokens_details"] as? [String: Any])

        let cached = intField("cached_tokens", in: inputDetails ?? [:])
            ?? intField("cached_input_tokens", in: usage)
            ?? intField("cache_read_tokens", in: usage)

        let requestedCacheWrite = intField("cache_write_tokens", in: inputDetails ?? [:])
            ?? intField("cache_write_input_tokens", in: usage)
            ?? intField("cache_write_tokens", in: usage)
            ?? intField("cache_creation_input_tokens", in: usage)
            ?? intField("cache_creation_tokens", in: usage)

        let totalInput = max(0, input)
        let cachedSubset = min(cached ?? 0, totalInput)
        let cacheWriteSubset = min(requestedCacheWrite ?? 0, totalInput - cachedSubset)

        extracted = ProxyUsageSample(
            model: model,
            inputTokens: totalInput,
            cachedInputTokens: cachedSubset,
            cacheWriteInputTokens: cacheWriteSubset,
            outputTokens: output,
            cachedInputPresence: cached == nil ? .absent : .present,
            cacheWriteInputPresence: requestedCacheWrite == nil ? .absent : .present
        )
        didExtractUsage = true
        return true
    }

    private mutating func processLine(_ raw: [UInt8]) {
        var line = raw
        if line.count > 5, line[0] == UInt8(ascii: "d"), line[1] == UInt8(ascii: "a"),
           line[2] == UInt8(ascii: "t"), line[3] == UInt8(ascii: "a") {
            var start = 4
            if start < line.count, line[start] == UInt8(ascii: ":") { start += 1 }
            while start < line.count, line[start] == UInt8(ascii: " ") || line[start] == UInt8(ascii: "\t") { start += 1 }
            line = Array(line[start...])
        }
        guard line.contains(UInt8(ascii: "{")) else { return }
        guard let object = try? JSONSerialization.jsonObject(
            with: Data(line),
            options: [.fragmentsAllowed]
        ) as? [String: Any] else { return }
        _ = extractUsage(from: object)
    }
}

func splitPathQuery(_ uri: String) -> (String, String?) {
    if let idx = uri.firstIndex(of: "?") {
        return (String(uri[uri.startIndex..<idx]), String(uri[uri.index(after: idx)...]))
    }
    return (uri, nil)
}

func bodyHasUsageLimit(_ buffer: ByteBuffer) -> Bool {
    guard let root = try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView)) as? [String: Any] else {
        return false
    }
    let error = root["error"] as? [String: Any] ?? root
    return [error["code"], error["type"]].contains { ($0 as? String) == "usage_limit_reached" }
}

func retryAfterDelay(headers: HTTPHeaders) -> TimeInterval? {
    guard let raw = headers.first(name: "retry-after")?.trimmingCharacters(in: .whitespacesAndNewlines),
          let seconds = TimeInterval(raw),
          seconds.isFinite,
          seconds >= 0 else { return nil }
    return min(seconds, 30)
}

func isSessionInvalidated(_ buffer: ByteBuffer) -> Bool {
    sessionInvalidationReason(buffer) != nil
}

private func sessionInvalidationReason(_ buffer: ByteBuffer) -> RoutingDecisionLogReason? {
    guard let obj = try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView)) as? [String: Any],
          let err = obj["error"] as? [String: Any], let code = err["code"] as? String else { return nil }
    switch code {
    case "token_invalidated": return .tokenInvalidated
    case "token_revoked": return .tokenRevoked
    default: return nil
    }
}

func limitInfo(headers: HTTPHeaders, body: ByteBuffer) -> (String, Date?) {
    let limit = headers.first(name: "x-codex-active-limit").flatMap { $0.isEmpty ? nil : $0 } ?? "codex"
    guard let obj = try? JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any],
          let err = obj["error"] as? [String: Any] else { return (limit, nil) }
    let resets = UsageSafety.nonNegativeInteger(err["resets_at"]) ?? 0
    return (limit, resets > 0 ? Date(timeIntervalSince1970: TimeInterval(resets)) : nil)
}
