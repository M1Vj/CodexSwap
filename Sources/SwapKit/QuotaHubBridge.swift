import CryptoKit
import Foundation
import NIOHTTP1

public enum QuotaHubUsageFetchResult: Sendable, Equatable {
    case ok(Account)
    case unauthorized
    case notFound
    case failed
}

public enum QuotaHubCredentialResult: Sendable, Equatable {
    case ready(Account)
    case unauthorized
    case notFound
    case failed
}

public enum QuotaHubStateMutation: Sendable, Equatable {
    case creditConsumed
    case cooldownReset
}

public struct QuotaHubResponse: Sendable, Equatable {
    public let status: HTTPResponseStatus
    public let headers: [(String, String)]
    public let body: Data

    public init(status: HTTPResponseStatus, headers: [(String, String)], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: QuotaHubResponse, rhs: QuotaHubResponse) -> Bool {
        lhs.status == rhs.status
            && lhs.body == rhs.body
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}

/// Hardened, loopback-only CLIProxyAPI-compatible quota hub bridge (`/v0/management/*`)
/// for T3 Code (`usageLimitSources` with `kind: "cliproxy"`).
///
/// Security invariants:
/// - Loopback-only listener and strict raw loopback `Host` validation (DNS-rebinding defense).
/// - Rejects any request carrying an `Origin` header (browser CSRF defense).
/// - Fails closed with `503` when no dedicated Keychain hub key is configured; verifies
///   raw `Authorization: Bearer <key>` in constant time with bounded key cache TTL.
/// - `POST /v0/management/api-call` ignores caller-supplied headers completely and allows
///   ONLY three exact ChatGPT Codex WHAM `(method, url)` pairs (zero arbitrary proxying/SSRF).
public actor QuotaHubBridge {
    public static let maxRequestBodyBytes = 64 * 1024
    static let managementPathPrefix = "/v0/management"

    static let whamUsageURL = "https://chatgpt.com/backend-api/wham/usage"
    static let whamCreditsURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
    static let whamConsumeURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"

    public struct Dependencies: Sendable {
        public var keyStore: any QuotaHubKeyStore
        public var listAccounts: @Sendable () async -> [Account]
        public var refreshUsage: @Sendable (Account) async -> QuotaHubUsageFetchResult
        public var prepareCredential: @Sendable (Account, _ forceRefresh: Bool) async -> QuotaHubCredentialResult
        public var loadModels: @Sendable () async -> [String]
        public var cachedCredits: @Sendable (_ alias: String) async -> ResetCreditSnapshot?
        public var invalidateCoordinatorCredits: @Sendable (_ alias: String) async -> Void
        public var resetService: any QuotaResetServing
        public var resetCooldown: @Sendable (Account) async throws -> Void
        public var onStateMutated: @Sendable (_ alias: String, _ mutation: QuotaHubStateMutation) async -> Void
        public var clock: @Sendable () -> Date
        public var usageCacheTTL: TimeInterval
        public var creditsCacheTTL: TimeInterval
        public var creditsErrorCacheTTL: TimeInterval
        public var keyCacheTTL: TimeInterval
        public var keyRefreshCooldown: TimeInterval

        public init(
            keyStore: any QuotaHubKeyStore = GatewayKeychain(),
            listAccounts: @escaping @Sendable () async -> [Account],
            refreshUsage: @escaping @Sendable (Account) async -> QuotaHubUsageFetchResult,
            prepareCredential: @escaping @Sendable (Account, Bool) async -> QuotaHubCredentialResult = { account, _ in .ready(account) },
            loadModels: @escaping @Sendable () async -> [String] = { [] },
            cachedCredits: @escaping @Sendable (_ alias: String) async -> ResetCreditSnapshot? = { _ in nil },
            invalidateCoordinatorCredits: @escaping @Sendable (_ alias: String) async -> Void = { _ in },
            resetService: any QuotaResetServing = QuotaResetClient(),
            resetCooldown: @escaping @Sendable (Account) async throws -> Void = { _ in },
            onStateMutated: @escaping @Sendable (_ alias: String, _ mutation: QuotaHubStateMutation) async -> Void = { _, _ in },
            clock: @escaping @Sendable () -> Date = Date.init,
            usageCacheTTL: TimeInterval = 30,
            creditsCacheTTL: TimeInterval = 120,
            creditsErrorCacheTTL: TimeInterval = 30,
            keyCacheTTL: TimeInterval = 5,
            keyRefreshCooldown: TimeInterval = 2
        ) {
            self.keyStore = keyStore
            self.listAccounts = listAccounts
            self.refreshUsage = refreshUsage
            self.prepareCredential = prepareCredential
            self.loadModels = loadModels
            self.cachedCredits = cachedCredits
            self.invalidateCoordinatorCredits = invalidateCoordinatorCredits
            self.resetService = resetService
            self.resetCooldown = resetCooldown
            self.onStateMutated = onStateMutated
            self.clock = clock
            self.usageCacheTTL = max(0, usageCacheTTL)
            self.creditsCacheTTL = max(0, creditsCacheTTL)
            self.creditsErrorCacheTTL = max(0, creditsErrorCacheTTL)
            self.keyCacheTTL = max(0, keyCacheTTL)
            self.keyRefreshCooldown = max(0, keyRefreshCooldown)
        }
    }

    private enum KeyLookupResult {
        case authorized
        case unauthorized
        case unconfigured
        case unavailable
    }

    private struct CachedUsageEntry {
        let tokenFingerprint: String
        let fetchedAt: Date
        let envelope: APICallEnvelope
    }

    private enum CachedCreditsOutcome: Sendable {
        case ok(APICallEnvelope)
        case error(APICallEnvelope)

        var envelope: APICallEnvelope {
            switch self {
            case .ok(let envelope), .error(let envelope): envelope
            }
        }

        var isSuccess: Bool {
            if case .ok = self { return true }
            return false
        }
    }

    private struct CachedCreditsEntry {
        let tokenFingerprint: String
        let fetchedAt: Date
        let outcome: CachedCreditsOutcome
    }

    private struct InFlightEntry<Value: Sendable> {
        let id: UUID
        let tokenFingerprint: String
        let epoch: UInt64
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Value?, Never>] = [:]
    }

    private struct APICallEnvelope: Encodable, Sendable, Equatable {
        let status_code: Int
        let body: String
    }

    private let deps: Dependencies
    private var cachedKey: String?
    private var lastKeyRefreshAt: Date?
    private var usageCache: [UUID: CachedUsageEntry] = [:]
    private var creditsCache: [UUID: CachedCreditsEntry] = [:]
    private var inFlightUsage: [UUID: InFlightEntry<APICallEnvelope>] = [:]
    private var inFlightCredits: [UUID: InFlightEntry<CachedCreditsOutcome>] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var cacheEpoch: [UUID: UInt64] = [:]
    private var lastInvalidatedAt: [UUID: Date] = [:]
    private var pruneGeneration: UInt64 = 0
    private var isShutDown = false

    public init(dependencies: Dependencies) {
        self.deps = dependencies
    }

    public static func isManagementPath(_ path: String) -> Bool {
        path == managementPathPrefix || path.hasPrefix("\(managementPathPrefix)/")
    }

    public static func unavailableResponse(status: HTTPResponseStatus, error: String) -> QuotaHubResponse {
        jsonError(status, code: error)
    }

    public func shutdown() {
        isShutDown = true
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()

        let usageEntries = Array(inFlightUsage.values)
        inFlightUsage.removeAll()
        for entry in usageEntries {
            entry.task.cancel()
            for waiter in entry.waiters.values { waiter.resume(returning: nil) }
        }

        let creditEntries = Array(inFlightCredits.values)
        inFlightCredits.removeAll()
        for entry in creditEntries {
            entry.task.cancel()
            for waiter in entry.waiters.values { waiter.resume(returning: nil) }
        }
    }

    public func handle(
        method: HTTPMethod,
        path: String,
        query: String?,
        headers: HTTPHeaders,
        body: Data,
        loopbackOnly: Bool,
        expectedPort: Int? = nil
    ) async -> QuotaHubResponse {
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        guard loopbackOnly else {
            return Self.jsonError(.forbidden, code: "loopback_only")
        }
        guard !headers.contains(name: "Origin") else {
            return Self.jsonError(.forbidden, code: "cross_origin_forbidden")
        }
        guard Self.isValidLoopbackHostHeader(headers, expectedPort: expectedPort) else {
            return Self.jsonError(.forbidden, code: "invalid_host")
        }
        guard body.count <= Self.maxRequestBodyBytes else {
            return Self.jsonError(.payloadTooLarge, code: "payload_too_large")
        }

        switch authenticate(headers: headers) {
        case .authorized:
            break
        case .unconfigured:
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unconfigured")
        case .unavailable:
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        case .unauthorized:
            return Self.jsonError(
                .unauthorized,
                code: "unauthorized",
                extraHeaders: [("WWW-Authenticate", #"Bearer realm="CodexSwap Quota Hub""#)]
            )
        }

        switch path {
        case "/v0/management/auth-files":
            guard method == .GET else {
                return Self.jsonError(.methodNotAllowed, code: "method_not_allowed", extraHeaders: [("Allow", "GET")])
            }
            return await handleAuthFiles()

        case "/v0/management/auth-files/models":
            guard method == .GET else {
                return Self.jsonError(.methodNotAllowed, code: "method_not_allowed", extraHeaders: [("Allow", "GET")])
            }
            return await handleAuthFileModels(query: query)

        case "/v0/management/api-call":
            guard method == .POST else {
                return Self.jsonError(.methodNotAllowed, code: "method_not_allowed", extraHeaders: [("Allow", "POST")])
            }
            return await handleAPICall(body: body)

        case "/v0/management/reset-quota":
            guard method == .POST else {
                return Self.jsonError(.methodNotAllowed, code: "method_not_allowed", extraHeaders: [("Allow", "POST")])
            }
            return await handleResetQuota(body: body)

        default:
            return Self.jsonError(.notFound, code: "not_found")
        }
    }

    // MARK: - Authentication & Host Validation

    private func authenticate(headers: HTTPHeaders) -> KeyLookupResult {
        // Use raw headers (never `canonicalForm:`, which splits on commas and drops empty entries).
        let authHeaders = headers["Authorization"]
        let presentedToken: String?
        if authHeaders.count == 1, let parsed = Self.parseBearerToken(authHeaders[0]) {
            presentedToken = parsed
        } else {
            presentedToken = nil
        }

        let now = deps.clock()
        if let cachedKey, let last = lastKeyRefreshAt {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0, elapsed < deps.keyCacheTTL {
                if let presentedToken, Self.constantTimeEquals(presentedToken, cachedKey) {
                    return .authorized
                }
                if elapsed < deps.keyRefreshCooldown {
                    return .unauthorized
                }
            }
        }

        lastKeyRefreshAt = now
        let freshKey: String?
        do {
            freshKey = try deps.keyStore.readQuotaHubKey()
        } catch {
            cachedKey = nil
            return .unavailable
        }
        guard let freshKey, GatewaySecret.decodeHex(freshKey) != nil else {
            cachedKey = nil
            return .unconfigured
        }
        cachedKey = freshKey
        guard let presentedToken, Self.constantTimeEquals(presentedToken, freshKey) else {
            return .unauthorized
        }
        return .authorized
    }

    private static func trimASCIIOWS(_ value: String) -> String? {
        guard value.utf8.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 <= 0x7E) }) else {
            return nil
        }
        var start = value.startIndex
        var end = value.endIndex
        while start < end && (value[start] == " " || value[start] == "\t") {
            start = value.index(after: start)
        }
        while end > start {
            let prev = value.index(before: end)
            if value[prev] == " " || value[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(value[start..<end])
    }

    static func parseBearerToken(_ header: String) -> String? {
        guard let trimmed = trimASCIIOWS(header),
              !trimmed.contains(","),
              trimmed.count > 7 else { return nil }
        let prefix = trimmed.prefix(7)
        guard prefix.caseInsensitiveCompare("Bearer ") == .orderedSame else { return nil }
        guard let token = trimASCIIOWS(String(trimmed.dropFirst(7))),
              !token.isEmpty,
              token.utf8.count <= 256,
              token.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E && $0 != 0x2C }) else {
            return nil
        }
        return token
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let count = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<count {
            let ab = i < a.count ? a[i] : 0
            let bb = i < b.count ? b[i] : 0
            diff |= ab ^ bb
        }
        return diff == 0 && !a.isEmpty
    }

    static func isValidLoopbackHostHeader(_ headers: HTTPHeaders, expectedPort: Int?) -> Bool {
        // Use raw headers (never `canonicalForm:`, which splits on commas and drops empty entries).
        let hostHeaders = headers["Host"]
        guard hostHeaders.count == 1,
              let trimmed = trimASCIIOWS(hostHeaders[0]),
              !trimmed.isEmpty,
              !trimmed.contains(",") else {
            return false
        }
        let raw = trimmed.lowercased()

        let host: String
        let portString: String?
        if raw.hasPrefix("[") {
            guard let closeBracket = raw.firstIndex(of: "]") else { return false }
            host = String(raw[...closeBracket])
            let remainder = raw[raw.index(after: closeBracket)...]
            if remainder.isEmpty {
                portString = nil
            } else if remainder.hasPrefix(":") {
                portString = String(remainder.dropFirst())
            } else {
                return false
            }
        } else if let colon = raw.firstIndex(of: ":") {
            guard raw.lastIndex(of: ":") == colon else { return false }
            host = String(raw[..<colon])
            portString = String(raw[raw.index(after: colon)...])
        } else {
            host = raw
            portString = nil
        }

        guard host == "127.0.0.1" || host == "localhost" || host == "[::1]" else {
            return false
        }

        if let portString {
            guard !portString.isEmpty,
                  portString.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portString),
                  (1...65_535).contains(port) else {
                return false
            }
            if let expectedPort, expectedPort > 0 {
                return port == expectedPort
            }
            return true
        }

        if let expectedPort, expectedPort > 0 {
            return expectedPort == 80
        }
        return true
    }

    // MARK: - Route 1: GET /v0/management/auth-files

    private func handleAuthFiles() async -> QuotaHubResponse {
        let accounts = await activeAccounts()
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        pruneStaleAccountCaches(liveIDs: Set(accounts.map(\.telemetryID)))

        struct IDTokenPayload: Encodable {
            let chatgpt_account_id: String?
            let chatgpt_plan_type: String?
            let plan_type: String?
        }

        struct AuthFilePayload: Encodable {
            let id: String
            let auth_index: String
            let provider: String
            let email: String?
            let disabled: Bool
            let id_token: IDTokenPayload?
        }

        struct AuthFilesResponse: Encodable {
            let files: [AuthFilePayload]
        }

        var seenIDs = Set<UUID>()
        let files: [AuthFilePayload] = accounts.compactMap { account in
            guard seenIDs.insert(account.telemetryID).inserted else { return nil }
            let id = account.telemetryID.uuidString
            let email = Self.nonEmptyTrimmed(account.email)
            let jwtIdentity = JWT.identity(fromAccessToken: account.accessToken)
            let workspaceID = Self.nonEmptyTrimmed(account.accountID)
                ?? Self.nonEmptyTrimmed(account.credentialAccountID)
                ?? Self.nonEmptyTrimmed(jwtIdentity.accountID)
            let planType = Self.nonEmptyTrimmed(account.planType)
                ?? Self.nonEmptyTrimmed(jwtIdentity.planType)
            let idToken: IDTokenPayload? = (workspaceID != nil || planType != nil)
                ? IDTokenPayload(
                    chatgpt_account_id: workspaceID,
                    chatgpt_plan_type: planType,
                    plan_type: planType
                )
                : nil
            return AuthFilePayload(
                id: id,
                auth_index: id,
                provider: "codex",
                email: email,
                disabled: !account.routingEnabled,
                id_token: idToken
            )
        }

        return Self.jsonOK(AuthFilesResponse(files: files))
    }

    // MARK: - Route 2: GET /v0/management/auth-files/models

    private func handleAuthFileModels(query: String?) async -> QuotaHubResponse {
        guard let name = Self.queryValue(named: "name", in: query), !name.isEmpty else {
            return Self.jsonError(.badRequest, code: "missing_account_name")
        }
        guard let targetID = UUID(uuidString: name) else {
            return Self.jsonError(.notFound, code: "account_not_found")
        }
        let accounts = await activeAccounts()
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        guard accounts.contains(where: { $0.telemetryID == targetID }) else {
            return Self.jsonError(.notFound, code: "account_not_found")
        }

        let models = Array(Set(await deps.loadModels().compactMap(Self.nonEmptyTrimmed))).sorted()
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        // Never return an empty models array: T3 Code treats `models: []` as matching zero
        // routes, whereas a 404 lets T3 omit `models` and route all Codex driver models.
        guard !models.isEmpty else {
            return Self.jsonError(.notFound, code: "models_unavailable")
        }

        struct ModelEntry: Encodable { let id: String }
        struct ModelsResponse: Encodable { let models: [ModelEntry] }
        return Self.jsonOK(ModelsResponse(models: models.map(ModelEntry.init(id:))))
    }

    // MARK: - Route 3: POST /v0/management/api-call

    private func handleAPICall(body: Data) async -> QuotaHubResponse {
        struct APICallRequest: Decodable {
            let auth_index: String
            let method: String
            let url: String
            let data: String?
            // `header` is intentionally not decoded or forwarded to prevent SSRF/header injection.
        }

        guard let request = try? JSONDecoder().decode(APICallRequest.self, from: body) else {
            return Self.jsonError(.badRequest, code: "invalid_request")
        }

        let normalizedMethod = request.method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let allowedOperation: AllowedOperation
        switch (normalizedMethod, request.url) {
        case ("GET", Self.whamUsageURL):
            allowedOperation = .usage
        case ("GET", Self.whamCreditsURL):
            allowedOperation = .credits
        case ("POST", Self.whamConsumeURL):
            allowedOperation = .consume
        default:
            return Self.jsonError(.forbidden, code: "upstream_not_allowed")
        }

        guard let targetID = UUID(uuidString: request.auth_index) else {
            return Self.jsonError(.notFound, code: "account_not_found")
        }
        let accounts = await activeAccounts()
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        guard let account = accounts.first(where: { $0.telemetryID == targetID }) else {
            return Self.jsonError(.notFound, code: "account_not_found")
        }
        guard account.routingEnabled else {
            return Self.jsonError(.forbidden, code: "account_disabled")
        }

        switch allowedOperation {
        case .usage:
            guard let envelope = await fetchUsageEnvelope(for: account) else {
                return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
            }
            return Self.jsonOK(envelope)

        case .credits:
            guard let envelope = await fetchCreditsEnvelope(for: account) else {
                return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
            }
            return Self.jsonOK(envelope)

        case .consume:
            return await handleConsume(account: account, dataString: request.data)
        }
    }

    private enum AllowedOperation {
        case usage
        case credits
        case consume
    }

    // MARK: - Single-Flight Usage Fetch

    private func fetchUsageEnvelope(for account: Account) async -> APICallEnvelope? {
        guard !isShutDown, !Task.isCancelled else { return nil }
        let id = account.telemetryID
        let tokenFingerprint = Self.tokenFingerprint(account.accessToken)
        let now = deps.clock()

        if let cached = usageCache[id],
           cached.tokenFingerprint == tokenFingerprint,
           now.timeIntervalSince(cached.fetchedAt) >= 0,
           now.timeIntervalSince(cached.fetchedAt) <= deps.usageCacheTTL {
            return cached.envelope
        }

        if let existing = inFlightUsage[id] {
            if existing.tokenFingerprint == tokenFingerprint {
                return await waitForUsageEntry(accountID: id, entryID: existing.id)
            }
            // Token rotated mid-flight: advance epoch so the superseded task cannot clobber
            // the fresh token's cache, and cancel the stale task while tracking it until exit.
            cacheEpoch[id, default: 0] &+= 1
            let superseded = inFlightUsage.removeValue(forKey: id)
            superseded?.task.cancel()
            if let waiters = superseded?.waiters.values {
                for waiter in waiters { waiter.resume(returning: nil) }
            }
        }

        let entryID = UUID()
        let epoch = cacheEpoch[id] ?? 0
        let refresh = deps.refreshUsage
        let task = Task<Void, Never> {
            let result: QuotaHubUsageFetchResult = Task.isCancelled ? .failed : await refresh(account)
            self.finishUsageFetch(
                accountID: id,
                entryID: entryID,
                tokenFingerprint: tokenFingerprint,
                epoch: epoch,
                result: result
            )
        }
        activeTasks[entryID] = task
        inFlightUsage[id] = InFlightEntry(
            id: entryID,
            tokenFingerprint: tokenFingerprint,
            epoch: epoch,
            task: task
        )
        return await waitForUsageEntry(accountID: id, entryID: entryID)
    }

    private func waitForUsageEntry(accountID: UUID, entryID: UUID) async -> APICallEnvelope? {
        guard !isShutDown, !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isShutDown || Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                guard var entry = inFlightUsage[accountID], entry.id == entryID else {
                    continuation.resume(returning: nil)
                    return
                }
                entry.waiters[waiterID] = continuation
                inFlightUsage[accountID] = entry
            }
        } onCancel: {
            Task { await self.cancelUsageWaiter(accountID: accountID, entryID: entryID, waiterID: waiterID) }
        }
    }

    private func cancelUsageWaiter(accountID: UUID, entryID: UUID, waiterID: UUID) {
        guard var entry = inFlightUsage[accountID], entry.id == entryID else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            inFlightUsage[accountID] = entry
            continuation.resume(returning: nil)
        }
    }

    private func finishUsageFetch(
        accountID: UUID,
        entryID: UUID,
        tokenFingerprint: String,
        epoch: UInt64,
        result: QuotaHubUsageFetchResult
    ) {
        activeTasks.removeValue(forKey: entryID)
        let entry: InFlightEntry<APICallEnvelope>?
        if inFlightUsage[accountID]?.id == entryID {
            entry = inFlightUsage.removeValue(forKey: accountID)
        } else {
            entry = nil
        }

        let envelope: APICallEnvelope
        let cacheFingerprint: String
        let shouldCache: Bool
        switch result {
        case .ok(let refreshedAccount):
            if refreshedAccount.needsLogin {
                envelope = APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)
                cacheFingerprint = Self.tokenFingerprint(refreshedAccount.accessToken)
                shouldCache = false
            } else if let body = Self.encodeCodexUsageJSON(for: refreshedAccount) {
                envelope = APICallEnvelope(status_code: 200, body: body)
                cacheFingerprint = Self.tokenFingerprint(refreshedAccount.accessToken)
                shouldCache = true
            } else {
                envelope = APICallEnvelope(status_code: 502, body: #"{"error":"usage_unavailable"}"#)
                cacheFingerprint = tokenFingerprint
                shouldCache = false
            }
        case .unauthorized:
            envelope = APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)
            cacheFingerprint = tokenFingerprint
            shouldCache = false
        case .notFound:
            envelope = APICallEnvelope(status_code: 404, body: #"{"error":"account_not_found"}"#)
            cacheFingerprint = tokenFingerprint
            shouldCache = false
        case .failed:
            envelope = APICallEnvelope(status_code: 502, body: #"{"error":"usage_unavailable"}"#)
            cacheFingerprint = tokenFingerprint
            shouldCache = false
        }

        let currentEpoch = cacheEpoch[accountID] ?? 0
        if !isShutDown, entry != nil, shouldCache, currentEpoch == epoch {
            usageCache[accountID] = CachedUsageEntry(
                tokenFingerprint: cacheFingerprint,
                fetchedAt: deps.clock(),
                envelope: envelope
            )
        }

        if let waiters = entry?.waiters.values {
            let reply: APICallEnvelope? = isShutDown ? nil : envelope
            for waiter in waiters { waiter.resume(returning: reply) }
        }
    }

    // MARK: - Single-Flight Credits Fetch

    private func fetchCreditsEnvelope(for account: Account) async -> APICallEnvelope? {
        guard !isShutDown, !Task.isCancelled else { return nil }
        let id = account.telemetryID
        let initialToken = account.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialFingerprint = Self.tokenFingerprint(initialToken)
        let now = deps.clock()

        if !initialToken.isEmpty,
           !account.needsLogin,
           let cached = creditsCache[id],
           cached.tokenFingerprint == initialFingerprint {
            let ttl = cached.outcome.isSuccess ? deps.creditsCacheTTL : deps.creditsErrorCacheTTL
            if now.timeIntervalSince(cached.fetchedAt) >= 0,
               now.timeIntervalSince(cached.fetchedAt) <= ttl {
                return cached.outcome.envelope
            }
        }

        let epochBeforeCoordinator = cacheEpoch[id] ?? 0
        let pruneGenBeforeCoordinator = pruneGeneration
        if let coordinatorSnapshot = await deps.cachedCredits(account.alias) {
            guard !isShutDown, !Task.isCancelled else { return nil }
            let nowAfter = deps.clock()
            let currentInvalidatedAt = lastInvalidatedAt[id] ?? .distantPast
            if pruneGeneration == pruneGenBeforeCoordinator,
               (cacheEpoch[id] ?? 0) == epochBeforeCoordinator,
               coordinatorSnapshot.fetchedAt > currentInvalidatedAt,
               nowAfter.timeIntervalSince(coordinatorSnapshot.fetchedAt) >= 0,
               nowAfter.timeIntervalSince(coordinatorSnapshot.fetchedAt) <= deps.creditsCacheTTL,
               !initialToken.isEmpty,
               !account.needsLogin {
                let body = Self.encodeCreditsJSON(from: coordinatorSnapshot)
                let envelope = APICallEnvelope(status_code: 200, body: body)
                creditsCache[id] = CachedCreditsEntry(
                    tokenFingerprint: initialFingerprint,
                    fetchedAt: coordinatorSnapshot.fetchedAt,
                    outcome: .ok(envelope)
                )
                return envelope
            }
        }

        guard !isShutDown, !Task.isCancelled else { return nil }

        // Re-check local credits cache in case a sibling fetch completed while `cachedCredits` was suspended.
        let nowRecheck = deps.clock()
        if !initialToken.isEmpty,
           !account.needsLogin,
           let cached = creditsCache[id],
           cached.tokenFingerprint == initialFingerprint {
            let ttl = cached.outcome.isSuccess ? deps.creditsCacheTTL : deps.creditsErrorCacheTTL
            if nowRecheck.timeIntervalSince(cached.fetchedAt) >= 0,
               nowRecheck.timeIntervalSince(cached.fetchedAt) <= ttl {
                return cached.outcome.envelope
            }
        }

        if let existing = inFlightCredits[id] {
            if existing.tokenFingerprint == initialFingerprint {
                return await waitForCreditsEntry(accountID: id, entryID: existing.id)?.envelope
            }
            cacheEpoch[id, default: 0] &+= 1
            let superseded = inFlightCredits.removeValue(forKey: id)
            superseded?.task.cancel()
            if let waiters = superseded?.waiters.values {
                for waiter in waiters { waiter.resume(returning: nil) }
            }
        }

        let entryID = UUID()
        let epoch = cacheEpoch[id] ?? 0
        let prepareCredential = deps.prepareCredential
        let resetService = deps.resetService
        let task = Task<Void, Never> {
            let (outcome, finalFingerprint, wasCancelled): (CachedCreditsOutcome, String, Bool)
            if Task.isCancelled {
                (outcome, finalFingerprint, wasCancelled) = (
                    .error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)),
                    initialFingerprint,
                    true
                )
            } else {
                (outcome, finalFingerprint, wasCancelled) = await Self.executeCreditsFetch(
                    account: account,
                    initialFingerprint: initialFingerprint,
                    prepareCredential: prepareCredential,
                    resetService: resetService
                )
            }
            self.finishCreditsFetch(
                accountID: id,
                entryID: entryID,
                tokenFingerprint: finalFingerprint,
                epoch: epoch,
                outcome: outcome,
                wasCancelled: wasCancelled
            )
        }
        activeTasks[entryID] = task
        inFlightCredits[id] = InFlightEntry(
            id: entryID,
            tokenFingerprint: initialFingerprint,
            epoch: epoch,
            task: task
        )
        return await waitForCreditsEntry(accountID: id, entryID: entryID)?.envelope
    }

    private static func executeCreditsFetch(
        account: Account,
        initialFingerprint: String,
        prepareCredential: @Sendable (Account, Bool) async -> QuotaHubCredentialResult,
        resetService: any QuotaResetServing
    ) async -> (CachedCreditsOutcome, String, Bool) {
        if Task.isCancelled {
            return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), initialFingerprint, true)
        }
        let prepared: Account
        switch await prepareCredential(account, false) {
        case .ready(let ready):
            prepared = ready
        case .unauthorized:
            return (.error(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)), initialFingerprint, Task.isCancelled)
        case .notFound:
            return (.error(APICallEnvelope(status_code: 404, body: #"{"error":"account_not_found"}"#)), initialFingerprint, Task.isCancelled)
        case .failed:
            return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), initialFingerprint, Task.isCancelled)
        }

        let token = prepared.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !prepared.needsLogin else {
            return (.error(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)), initialFingerprint, false)
        }
        let fp = tokenFingerprint(token)

        do {
            let snapshot = try await resetService.credits(accessToken: token, accountID: prepared.accountID)
            let body = encodeCreditsJSON(from: snapshot)
            return (.ok(APICallEnvelope(status_code: 200, body: body)), fp, false)
        } catch is CancellationError {
            return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), fp, true)
        } catch QuotaResetClientError.unauthorized {
            if Task.isCancelled {
                return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), fp, true)
            }
            switch await prepareCredential(prepared, true) {
            case .ready(let refreshed):
                let refreshedToken = refreshed.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !refreshedToken.isEmpty, !refreshed.needsLogin else {
                    return (.error(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)), fp, false)
                }
                let refreshedFP = tokenFingerprint(refreshedToken)
                do {
                    let snapshot = try await resetService.credits(accessToken: refreshedToken, accountID: refreshed.accountID)
                    let body = encodeCreditsJSON(from: snapshot)
                    return (.ok(APICallEnvelope(status_code: 200, body: body)), refreshedFP, false)
                } catch is CancellationError {
                    return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), refreshedFP, true)
                } catch QuotaResetClientError.unauthorized {
                    return (.error(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)), refreshedFP, false)
                } catch QuotaResetClientError.httpStatus(let code) {
                    return (.error(APICallEnvelope(status_code: code, body: #"{"error":"upstream_error"}"#)), refreshedFP, false)
                } catch {
                    return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), refreshedFP, Task.isCancelled)
                }
            case .unauthorized:
                return (.error(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#)), fp, Task.isCancelled)
            case .notFound:
                return (.error(APICallEnvelope(status_code: 404, body: #"{"error":"account_not_found"}"#)), fp, Task.isCancelled)
            case .failed:
                return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), fp, Task.isCancelled)
            }
        } catch QuotaResetClientError.httpStatus(let code) {
            return (.error(APICallEnvelope(status_code: code, body: #"{"error":"upstream_error"}"#)), fp, false)
        } catch {
            return (.error(APICallEnvelope(status_code: 502, body: #"{"error":"credits_unavailable"}"#)), fp, Task.isCancelled)
        }
    }

    private func waitForCreditsEntry(accountID: UUID, entryID: UUID) async -> CachedCreditsOutcome? {
        guard !isShutDown, !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isShutDown || Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                guard var entry = inFlightCredits[accountID], entry.id == entryID else {
                    continuation.resume(returning: nil)
                    return
                }
                entry.waiters[waiterID] = continuation
                inFlightCredits[accountID] = entry
            }
        } onCancel: {
            Task { await self.cancelCreditsWaiter(accountID: accountID, entryID: entryID, waiterID: waiterID) }
        }
    }

    private func cancelCreditsWaiter(accountID: UUID, entryID: UUID, waiterID: UUID) {
        guard var entry = inFlightCredits[accountID], entry.id == entryID else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            inFlightCredits[accountID] = entry
            continuation.resume(returning: nil)
        }
    }

    private func finishCreditsFetch(
        accountID: UUID,
        entryID: UUID,
        tokenFingerprint: String,
        epoch: UInt64,
        outcome: CachedCreditsOutcome,
        wasCancelled: Bool
    ) {
        activeTasks.removeValue(forKey: entryID)
        let entry: InFlightEntry<CachedCreditsOutcome>?
        if inFlightCredits[accountID]?.id == entryID {
            entry = inFlightCredits.removeValue(forKey: accountID)
        } else {
            entry = nil
        }

        if !isShutDown, !wasCancelled, entry != nil, (cacheEpoch[accountID] ?? 0) == epoch {
            creditsCache[accountID] = CachedCreditsEntry(
                tokenFingerprint: tokenFingerprint,
                fetchedAt: deps.clock(),
                outcome: outcome
            )
        }

        if let waiters = entry?.waiters.values {
            let reply: CachedCreditsOutcome? = (isShutDown || wasCancelled) ? nil : outcome
            for waiter in waiters { waiter.resume(returning: reply) }
        }
    }

    // MARK: - Consume Reset Credit

    private func handleConsume(account: Account, dataString: String?) async -> QuotaHubResponse {
        struct ConsumeBody: Decodable {
            let redeem_request_id: String
            let credit_id: String
        }

        guard let dataString,
              let rawData = dataString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(ConsumeBody.self, from: rawData) else {
            return Self.jsonError(.badRequest, code: "invalid_request")
        }

        let creditID = payload.credit_id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !creditID.isEmpty,
              creditID.utf8.count <= 256,
              creditID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }),
              let redemptionID = UUID(uuidString: payload.redeem_request_id.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return Self.jsonError(.badRequest, code: "invalid_request")
        }

        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }

        let prepared: Account
        switch await deps.prepareCredential(account, false) {
        case .ready(let ready):
            prepared = ready
        case .unauthorized:
            return Self.jsonOK(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#))
        case .notFound:
            return Self.jsonOK(APICallEnvelope(status_code: 404, body: #"{"error":"account_not_found"}"#))
        case .failed:
            return Self.jsonOK(APICallEnvelope(status_code: 502, body: #"{"error":"consume_failed"}"#))
        }

        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }

        let token = prepared.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !prepared.needsLogin else {
            return Self.jsonOK(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#))
        }

        let consumeOutcome: Result<ResetConsumeResult, Error>
        do {
            consumeOutcome = .success(try await deps.resetService.consume(
                accessToken: token,
                accountID: prepared.accountID,
                creditID: creditID,
                redemptionID: redemptionID
            ))
        } catch QuotaResetClientError.unauthorized {
            guard !isShutDown else {
                invalidateAccountCaches(for: account.telemetryID)
                return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
            }
            switch await deps.prepareCredential(prepared, true) {
            case .ready(let refreshed):
                let refreshedToken = refreshed.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !isShutDown else {
                    invalidateAccountCaches(for: account.telemetryID)
                    return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
                }
                guard !refreshedToken.isEmpty, !refreshed.needsLogin else {
                    consumeOutcome = .failure(QuotaResetClientError.unauthorized)
                    break
                }
                do {
                    consumeOutcome = .success(try await deps.resetService.consume(
                        accessToken: refreshedToken,
                        accountID: refreshed.accountID,
                        creditID: creditID,
                        redemptionID: redemptionID
                    ))
                } catch {
                    consumeOutcome = .failure(error)
                }
            case .unauthorized:
                consumeOutcome = .failure(QuotaResetClientError.unauthorized)
            case .notFound:
                invalidateAccountCaches(for: account.telemetryID)
                await deps.invalidateCoordinatorCredits(account.alias)
                return Self.jsonOK(APICallEnvelope(status_code: 404, body: #"{"error":"account_not_found"}"#))
            case .failed:
                consumeOutcome = .failure(QuotaResetClientError.transport(.network))
            }
        } catch {
            consumeOutcome = .failure(error)
        }

        // Invalidate caches on BOTH success and failure (an ambiguous timeout may still have redeemed upstream).
        invalidateAccountCaches(for: account.telemetryID)
        await deps.invalidateCoordinatorCredits(account.alias)

        switch consumeOutcome {
        case .success(let result):
            if !isShutDown && (result.outcome == .reset || result.outcome == .alreadyRedeemed) {
                trackSideEffect(alias: account.alias, mutation: .creditConsumed)
            }
            struct ConsumeResponseBody: Encodable {
                let code: String
                let windows_reset: Int
            }
            let encodedBody = Self.encodeJSONString(ConsumeResponseBody(
                code: result.outcome.rawValue,
                windows_reset: result.windowsReset
            )) ?? #"{"code":"\#(result.outcome.rawValue)"}"#
            return Self.jsonOK(APICallEnvelope(status_code: 200, body: encodedBody))

        case .failure(QuotaResetClientError.unauthorized):
            return Self.jsonOK(APICallEnvelope(status_code: 401, body: #"{"error":"unauthorized"}"#))
        case .failure(QuotaResetClientError.httpStatus(let code)):
            return Self.jsonOK(APICallEnvelope(status_code: code, body: #"{"error":"upstream_error"}"#))
        case .failure:
            return Self.jsonOK(APICallEnvelope(status_code: 502, body: #"{"error":"consume_failed"}"#))
        }
    }

    // MARK: - Route 4: POST /v0/management/reset-quota

    private func handleResetQuota(body: Data) async -> QuotaHubResponse {
        struct ResetQuotaRequest: Decodable {
            let auth_index: String
        }

        guard let request = try? JSONDecoder().decode(ResetQuotaRequest.self, from: body),
              let targetID = UUID(uuidString: request.auth_index) else {
            return Self.jsonError(.badRequest, code: "invalid_request")
        }

        let accounts = await activeAccounts()
        guard !isShutDown else {
            return Self.jsonError(.serviceUnavailable, code: "quota_hub_unavailable")
        }
        guard let account = accounts.first(where: { $0.telemetryID == targetID }) else {
            return Self.jsonError(.notFound, code: "account_not_found")
        }

        do {
            try await deps.resetCooldown(account)
        } catch GatewayError.accountNotFound {
            return Self.jsonError(.notFound, code: "account_not_found")
        } catch {
            return Self.jsonError(.badGateway, code: "reset_quota_failed")
        }

        invalidateAccountCaches(for: account.telemetryID)
        if !isShutDown {
            trackSideEffect(alias: account.alias, mutation: .cooldownReset)
        }

        struct StatusOK: Encodable { let status: String }
        return Self.jsonOK(StatusOK(status: "ok"))
    }

    // MARK: - Payload Encoding & Helpers

    private func trackSideEffect(alias: String, mutation: QuotaHubStateMutation) {
        guard !isShutDown else { return }
        let taskID = UUID()
        let onStateMutated = deps.onStateMutated
        let task = Task<Void, Never> {
            guard !Task.isCancelled else {
                self.finishSideEffect(taskID)
                return
            }
            await onStateMutated(alias, mutation)
            self.finishSideEffect(taskID)
        }
        activeTasks[taskID] = task
    }

    private func finishSideEffect(_ taskID: UUID) {
        activeTasks.removeValue(forKey: taskID)
    }

    private func activeAccounts() async -> [Account] {
        await deps.listAccounts().filter { !$0.isArchived }
    }

    private func invalidateAccountCaches(for id: UUID) {
        cacheEpoch[id, default: 0] &+= 1
        lastInvalidatedAt[id] = deps.clock()
        usageCache.removeValue(forKey: id)
        creditsCache.removeValue(forKey: id)
        if let usageEntry = inFlightUsage.removeValue(forKey: id) {
            usageEntry.task.cancel()
            for waiter in usageEntry.waiters.values { waiter.resume(returning: nil) }
        }
        if let creditsEntry = inFlightCredits.removeValue(forKey: id) {
            creditsEntry.task.cancel()
            for waiter in creditsEntry.waiters.values { waiter.resume(returning: nil) }
        }
    }

    private func pruneStaleAccountCaches(liveIDs: Set<UUID>) {
        pruneGeneration &+= 1
        let staleUsageIDs = inFlightUsage.keys.filter { !liveIDs.contains($0) }
        for id in staleUsageIDs {
            if let entry = inFlightUsage.removeValue(forKey: id) {
                entry.task.cancel()
                for waiter in entry.waiters.values { waiter.resume(returning: nil) }
            }
        }
        let staleCreditsIDs = inFlightCredits.keys.filter { !liveIDs.contains($0) }
        for id in staleCreditsIDs {
            if let entry = inFlightCredits.removeValue(forKey: id) {
                entry.task.cancel()
                for waiter in entry.waiters.values { waiter.resume(returning: nil) }
            }
        }
        usageCache = usageCache.filter { liveIDs.contains($0.key) }
        creditsCache = creditsCache.filter { liveIDs.contains($0.key) }
        cacheEpoch = cacheEpoch.filter { liveIDs.contains($0.key) }
        lastInvalidatedAt = lastInvalidatedAt.filter { liveIDs.contains($0.key) }
    }

    static func encodeCodexUsageJSON(for account: Account) -> String? {
        guard !account.usage.isEmpty else { return nil }

        struct CodexWindowPayload: Encodable {
            let used_percent: Int
            let reset_at: Int?
            let limit_window_seconds: Int?
        }

        struct RateLimitPayload: Encodable {
            let primary_window: CodexWindowPayload?
            let secondary_window: CodexWindowPayload?
        }

        struct CodexUsagePayload: Encodable {
            let plan_type: String?
            let rate_limit: RateLimitPayload
        }

        func makeWindow(_ window: UsageWindow?) -> CodexWindowPayload? {
            guard let window else { return nil }
            let clamped = min(max(window.usedPercent, 0), 100)
            let resetEpoch: Int?
            if let resetAt = window.resetAt {
                let raw = resetAt.timeIntervalSince1970
                resetEpoch = raw.isFinite && raw > 0 ? Int(raw.rounded()) : nil
            } else {
                resetEpoch = nil
            }
            let seconds = window.windowSeconds > 0 ? window.windowSeconds : nil
            return CodexWindowPayload(used_percent: clamped, reset_at: resetEpoch, limit_window_seconds: seconds)
        }

        let fiveHour = account.usage.first(where: \.isFiveHourUsageWindow)
        let weekly = account.usage.first(where: \.isWeeklyUsageWindow)
        let primaryWindow: UsageWindow?
        let secondaryWindow: UsageWindow?

        if fiveHour != nil || weekly != nil {
            primaryWindow = fiveHour ?? account.usage.first(where: { !$0.isWeeklyUsageWindow })
            secondaryWindow = weekly ?? account.usage.first(where: { $0 != primaryWindow })
        } else {
            primaryWindow = account.usage.first
            secondaryWindow = account.usage.dropFirst().first
        }

        guard primaryWindow != nil || secondaryWindow != nil else { return nil }

        let planType = nonEmptyTrimmed(account.planType)
            ?? nonEmptyTrimmed(JWT.identity(fromAccessToken: account.accessToken).planType)

        return encodeJSONString(CodexUsagePayload(
            plan_type: planType,
            rate_limit: RateLimitPayload(
                primary_window: makeWindow(primaryWindow),
                secondary_window: makeWindow(secondaryWindow)
            )
        ))
    }

    static func encodeCreditsJSON(from snapshot: ResetCreditSnapshot) -> String {
        struct CreditItemPayload: Encodable {
            let id: String
            let status: String
            let reset_type: String
            let expires_at: String
        }

        struct CreditListPayload: Encodable {
            let credits: [CreditItemPayload]
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        // T3 Code's CreditList schema requires `expires_at: String`; omit credits with nil expiry.
        let items: [CreditItemPayload] = snapshot.credits.compactMap { credit in
            guard let expiresAt = credit.expiresAt else { return nil }
            return CreditItemPayload(
                id: credit.id,
                status: credit.status,
                reset_type: credit.resetType,
                expires_at: formatter.string(from: expiresAt)
            )
        }
        return encodeJSONString(CreditListPayload(credits: items)) ?? #"{"credits":[]}"#
    }

    private static func tokenFingerprint(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Safe query parameter parser that never invokes `URLComponents.percentEncodedQuery`
    /// (which traps with `SIGTRAP` on malformed percent-escapes or `#` in untrusted input).
    static func queryValue(named name: String, in query: String?) -> String? {
        guard let query, !query.isEmpty, !query.contains("#") else { return nil }
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard !part.isEmpty else { continue }
            let rawKey: Substring
            let rawValue: Substring
            if let eq = part.firstIndex(of: "=") {
                rawKey = part[..<eq]
                rawValue = part[part.index(after: eq)...]
            } else {
                rawKey = part
                rawValue = ""
            }
            guard let decodedKey = String(rawKey).removingPercentEncoding else { return nil }
            guard decodedKey == name else { continue }
            guard let decodedValue = String(rawValue).removingPercentEncoding else { return nil }
            return decodedValue
        }
        return nil
    }

    private static func encodeJSONString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jsonOK<T: Encodable>(_ value: T) -> QuotaHubResponse {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        return QuotaHubResponse(
            status: .ok,
            headers: baseSecurityHeaders(),
            body: data
        )
    }

    private static func jsonError(
        _ status: HTTPResponseStatus,
        code: String,
        extraHeaders: [(String, String)] = []
    ) -> QuotaHubResponse {
        struct ErrorBody: Encodable { let error: String }
        let data = (try? JSONEncoder().encode(ErrorBody(error: code))) ?? Data(#"{"error":"internal_error"}"#.utf8)
        return QuotaHubResponse(
            status: status,
            headers: baseSecurityHeaders() + extraHeaders,
            body: data
        )
    }

    private static func baseSecurityHeaders() -> [(String, String)] {
        [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff"),
        ]
    }
}
