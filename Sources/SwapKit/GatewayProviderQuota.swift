import CryptoKit
import Darwin
import Foundation

public enum GatewayProviderQuotaScope: String, Codable, Equatable, Sendable {
    case accountWide
    case modelScoped
}

public struct GatewayProviderQuotaBucket: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let usedPercent: Int
    public let windowSeconds: Int?
    public let resetAt: Date?
    public let scope: GatewayProviderQuotaScope

    public init(
        id: String,
        label: String,
        usedPercent: Int,
        windowSeconds: Int? = nil,
        resetAt: Date? = nil,
        scope: GatewayProviderQuotaScope
    ) {
        self.id = id
        self.label = label
        self.usedPercent = usedPercent
        self.windowSeconds = windowSeconds
        self.resetAt = resetAt
        self.scope = scope
    }
}

public enum GatewayProviderQuotaState: String, Codable, Equatable, Sendable {
    case measured
    case needsLogin
    case rateLimited
    case unavailable
}

public struct GatewayProviderQuotaSnapshot: Codable, Equatable, Sendable {
    public let memberKey: String
    public let providerID: String
    public let state: GatewayProviderQuotaState
    public let buckets: [GatewayProviderQuotaBucket]
    public let fetchedAt: Date
    public let cooldownUntil: Date?

    public init(
        memberKey: String,
        providerID: String,
        state: GatewayProviderQuotaState,
        buckets: [GatewayProviderQuotaBucket] = [],
        fetchedAt: Date,
        cooldownUntil: Date? = nil
    ) {
        self.memberKey = memberKey
        self.providerID = providerID
        self.state = state
        self.buckets = buckets
        self.fetchedAt = fetchedAt
        self.cooldownUntil = cooldownUntil
    }

    public var needsLogin: Bool { state == .needsLogin }

    public var usageWindows: [UsageWindow] {
        buckets.map {
            UsageWindow(
                label: $0.label,
                usedPercent: $0.usedPercent,
                windowSeconds: $0.windowSeconds ?? 0,
                resetAt: $0.resetAt
            )
        }
    }

    public func isFresh(now: Date = Date(), maxAge: TimeInterval = 900) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age >= -60 && age < maxAge
    }
}

public actor GatewayProviderQuotaService {
    public static let supportedProviderIDs: Set<String> = ["claude", "antigravity"]
    public static let defaultTTL: TimeInterval = 120
    public static let staleDisplayWindow: TimeInterval = 900

    public static func normalizeProviderID(_ raw: String) -> String {
        let provider = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return provider == "anthropic" ? "claude" : provider
    }

    public static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = GatewayQuotaHTTP.timeout
        configuration.timeoutIntervalForResource = GatewayQuotaHTTP.timeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: GatewayQuotaRedirectDelegate(), delegateQueue: nil)
    }

    private struct TokenIdentity: Hashable {
        let name: String
        let providerID: String
        let tokenDigest: SHA256.Digest
    }

    private struct Credential: Decodable {
        let accessToken: String
        let projectID: String?
        let type: String?

        private enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case projectID = "project_id"
            case type
        }
    }

    private struct CacheEntry {
        let identity: TokenIdentity?
        let snapshot: GatewayProviderQuotaSnapshot
        let lastMeasured: GatewayProviderQuotaSnapshot?
        let lastAttemptAt: Date
    }

    private struct Flight {
        let id: UUID
        let identity: TokenIdentity
        let task: Task<Void, Never>
    }

    private let dataDirectory: URL
    private let session: URLSession
    private let ttl: TimeInterval
    private let maxConcurrentFetches: Int
    private let diagnostics: DiagnosticsLog
    private let now: @Sendable () -> Date
    private var cache: [String: CacheEntry] = [:]
    private var retainedHolds: [String: (identity: TokenIdentity, snapshot: GatewayProviderQuotaSnapshot)] = [:]
    private var flights: [String: Flight] = [:]
    private var discoveredProjects: [TokenIdentity: String] = [:]
    private var activeFetches = 0
    private var waitingFetches: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    var queuedFetchCount: Int { waitingFetches.count }

    public init(
        dataDirectory: URL = AppPaths.supportDir().appendingPathComponent("Gateway", isDirectory: true),
        session: URLSession = GatewayProviderQuotaService.makeDefaultSession(),
        ttl: TimeInterval = GatewayProviderQuotaService.defaultTTL,
        maxConcurrentFetches: Int = 2,
        diagnostics: DiagnosticsLog = .shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.dataDirectory = dataDirectory
        self.session = session
        self.ttl = ttl
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        self.diagnostics = diagnostics
        self.now = now
    }

    public func cachedSnapshots() -> [String: GatewayProviderQuotaSnapshot] {
        cache.mapValues(\.snapshot)
    }

    public func cachedSnapshot(forMemberKey memberKey: String) -> GatewayProviderQuotaSnapshot? {
        cache[memberKey]?.snapshot
    }

    /// Refreshes the supported members of the supplied roster and evicts members that disappeared.
    @discardableResult
    public func refresh(accounts: [GatewayAccount], force: Bool = false) async -> [String: GatewayProviderQuotaSnapshot] {
        guard !Task.isCancelled else { return cachedSnapshots() }
        let supportedAccounts = accounts.filter { Self.supportedProviderIDs.contains(Self.normalizeProviderID($0.provider)) }
        prune(keepingMemberKeys: Set(supportedAccounts.map(\.stableGroupKey)))

        var seen: Set<String> = []
        var tasks: [Task<Void, Never>] = []
        for account in supportedAccounts where seen.insert(account.stableGroupKey).inserted {
            guard !Task.isCancelled else { break }
            let providerID = Self.normalizeProviderID(account.provider)
            let key = account.stableGroupKey
            guard let name = account.credentialName.flatMap({ GatewayAccountManagement.safeCredentialName($0) }),
                  let (_, identity) = readCredential(named: name, providerID: providerID) else {
                let current = now()
                if let prior = cache[key], let priorIdentity = prior.identity,
                   prior.snapshot.needsLogin || prior.snapshot.cooldownUntil.map({ $0 > current }) == true {
                    retainedHolds[key] = (identity: priorIdentity, snapshot: prior.snapshot)
                }
                cache.removeValue(forKey: key)
                cancelFlight(for: key)
                cache[key] = CacheEntry(
                    identity: nil,
                    snapshot: .init(memberKey: key, providerID: providerID, state: .unavailable, fetchedAt: current),
                    lastMeasured: nil,
                    lastAttemptAt: current
                )
                continue
            }
            if let flight = flights[key] {
                if flight.identity == identity {
                    tasks.append(flight.task)
                    continue
                }
                cancelFlight(for: key)
            }
            let current = now()
            if cache[key]?.identity != identity, let held = retainedHolds[key] {
                if held.identity == identity {
                    let stillCooling = held.snapshot.cooldownUntil.map { $0 > current } == true
                    if stillCooling || held.snapshot.needsLogin {
                        cache[key] = CacheEntry(
                            identity: identity,
                            snapshot: held.snapshot,
                            lastMeasured: nil,
                            lastAttemptAt: held.snapshot.fetchedAt
                        )
                    } else {
                        retainedHolds.removeValue(forKey: key)
                    }
                } else {
                    retainedHolds.removeValue(forKey: key)
                }
            }
            if let entry = cache[key], entry.identity == identity {
                let snapshot = entry.snapshot
                let attemptAge = current.timeIntervalSince(entry.lastAttemptAt)
                let withinAttemptTTL = attemptAge >= -60 && attemptAge < ttl
                if snapshot.cooldownUntil.map({ $0 > current }) == true ||
                    (!force && (snapshot.needsLogin ||
                        ((snapshot.state == .measured || snapshot.state == .unavailable) && withinAttemptTTL))) {
                    continue
                }
            } else {
                removeMember(key)
            }

            guard !Task.isCancelled else { break }
            let id = UUID()
            let task = Task { await self.runFlight(for: key, identity: identity, id: id) }
            flights[key] = Flight(id: id, identity: identity, task: task)
            tasks.append(task)
        }
        pruneProjects()
        for task in tasks { await task.value }
        return cachedSnapshots()
    }

    public func invalidate(memberKey: String) {
        removeMember(memberKey)
        pruneProjects()
    }

    public func prune(keepingMemberKeys activeKeys: Set<String>) {
        let removed = Set(cache.keys).union(flights.keys).union(retainedHolds.keys).subtracting(activeKeys)
        for key in removed { removeMember(key) }
        pruneProjects()
    }

    /// Cancels active and queued requests while retaining cached snapshots.
    public func cancelAll() {
        for flight in flights.values { flight.task.cancel() }
        flights.removeAll()
        let waiting = waitingFetches
        waitingFetches.removeAll()
        for waiter in waiting { waiter.continuation.resume(returning: false) }
        pruneProjects()
    }

    private func removeMember(_ key: String) {
        cache.removeValue(forKey: key)
        retainedHolds.removeValue(forKey: key)
        cancelFlight(for: key)
    }

    private func cancelFlight(for key: String) {
        guard let flight = flights.removeValue(forKey: key) else { return }
        flight.task.cancel()
        if let index = waitingFetches.firstIndex(where: { $0.id == flight.id }) {
            waitingFetches.remove(at: index).continuation.resume(returning: false)
        }
    }

    private func pruneProjects() {
        let active = Set(cache.values.compactMap(\.identity))
            .union(flights.values.map(\.identity))
        discoveredProjects = discoveredProjects.filter { active.contains($0.key) }
    }

    private func acquireFetchSlot(id: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return true
        }
        // The actor owns every flight cancellation and removes the matching waiter.
        return await withCheckedContinuation { waitingFetches.append((id, $0)) }
    }

    private func releaseFetchSlot() {
        if waitingFetches.isEmpty {
            activeFetches -= 1
        } else {
            waitingFetches.removeFirst().continuation.resume(returning: true)
        }
    }

    private func discardInFlightPreservingHold(_ key: String) {
        let current = now()
        if let prior = cache[key], let priorIdentity = prior.identity,
           prior.snapshot.needsLogin || prior.snapshot.cooldownUntil.map({ $0 > current }) == true {
            retainedHolds[key] = (identity: priorIdentity, snapshot: prior.snapshot)
        }
        cache.removeValue(forKey: key)
        cancelFlight(for: key)
    }

    private func runFlight(for key: String, identity: TokenIdentity, id: UUID) async {
        guard await acquireFetchSlot(id: id) else { return }
        defer { releaseFetchSlot() }
        guard flights[key]?.id == id, !Task.isCancelled else { return }
        guard let (credential, currentIdentity) = readCredential(named: identity.name, providerID: identity.providerID) else {
            discardInFlightPreservingHold(key)
            pruneProjects()
            return
        }
        guard currentIdentity == identity else {
            removeMember(key)
            pruneProjects()
            return
        }

        let result: GatewayQuotaFetchResult
        var discoveredProject: String?
        let http = GatewayQuotaHTTP(session: session, now: now)
        if identity.providerID == "claude" {
            result = await ClaudeOAuthUsageFetcher(http: http).fetch(accessToken: credential.accessToken)
        } else {
            let projectID = credential.projectID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (quota, discovered) = await AntigravityQuotaFetcher(http: http).fetch(
                accessToken: credential.accessToken,
                projectID: projectID.flatMap { $0.isEmpty ? nil : $0 } ?? discoveredProjects[identity]
            )
            result = quota
            discoveredProject = discovered
        }

        guard flights[key]?.id == id, !Task.isCancelled else { return }
        guard let (_, postIdentity) = readCredential(named: identity.name, providerID: identity.providerID) else {
            discardInFlightPreservingHold(key)
            pruneProjects()
            return
        }
        guard postIdentity == identity else {
            removeMember(key)
            pruneProjects()
            return
        }
        if let discoveredProject { discoveredProjects[identity] = discoveredProject }
        store(result, for: key, identity: identity)
        flights.removeValue(forKey: key)
    }

    private func store(_ result: GatewayQuotaFetchResult, for key: String, identity: TokenIdentity) {
        let current = now()
        let previous = cache[key]
        var lastMeasured: GatewayProviderQuotaSnapshot?
        if previous?.identity == identity,
           let measured = previous?.lastMeasured,
           measured.isFresh(now: current, maxAge: Self.staleDisplayWindow) {
            lastMeasured = measured
        }
        let snapshot: GatewayProviderQuotaSnapshot
        let code: DiagnosticCode
        switch result {
        case .measured(let buckets):
            snapshot = .init(memberKey: key, providerID: identity.providerID, state: .measured, buckets: buckets, fetchedAt: current)
            lastMeasured = snapshot
            code = .none
        case .needsLogin:
            snapshot = .init(memberKey: key, providerID: identity.providerID, state: .needsLogin, fetchedAt: current)
            lastMeasured = nil
            code = .unauthorized
        case .rateLimited(let until):
            snapshot = .init(
                memberKey: key, providerID: identity.providerID, state: .rateLimited,
                buckets: lastMeasured?.buckets ?? [], fetchedAt: lastMeasured?.fetchedAt ?? current,
                cooldownUntil: until
            )
            code = .rateLimited
        case .transientFailure:
            snapshot = lastMeasured ?? .init(memberKey: key, providerID: identity.providerID, state: .unavailable, fetchedAt: current)
            code = lastMeasured == nil ? .network : .staleSnapshot
        case .unavailable:
            snapshot = .init(memberKey: key, providerID: identity.providerID, state: .unavailable, fetchedAt: current)
            lastMeasured = nil
            code = .unavailable
        }
        cache[key] = CacheEntry(identity: identity, snapshot: snapshot, lastMeasured: lastMeasured, lastAttemptAt: current)
        if snapshot.needsLogin || snapshot.cooldownUntil.map({ $0 > current }) == true {
            retainedHolds[key] = (identity: identity, snapshot: snapshot)
        } else {
            retainedHolds.removeValue(forKey: key)
        }
        diagnostics.record(
            component: .quota, operation: .usageFetch,
            outcome: code == .none ? .succeeded : .failed, code: code
        )
    }

    private func readCredential(named name: String, providerID: String) -> (Credential, TokenIdentity)? {
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let gatewayFD = open(dataDirectory.path, directoryFlags)
        guard gatewayFD >= 0 else { return nil }
        defer { close(gatewayFD) }
        let authFD = openat(gatewayFD, "auth", directoryFlags)
        guard authFD >= 0 else { return nil }
        defer { close(authFD) }
        var authInfo = stat()
        guard fstat(authFD, &authInfo) == 0, authInfo.st_uid == geteuid(), authInfo.st_mode & 0o077 == 0 else {
            return nil
        }

        let fd = openat(authFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var after = stat()
        let limit = 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size,
              fstat(fd, &after) == 0, after.st_mode == info.st_mode, after.st_uid == info.st_uid,
              after.st_size == info.st_size, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              let credential = try? JSONDecoder().decode(Credential.self, from: data),
              !credential.accessToken.isEmpty, credential.accessToken.utf8.allSatisfy({ (33...126).contains($0) }),
              credential.type.map({ Self.normalizeProviderID($0) == providerID }) != false else { return nil }
        return (credential, TokenIdentity(
            name: name, providerID: providerID, tokenDigest: SHA256.hash(data: Data(credential.accessToken.utf8))
        ))
    }
}

enum GatewayQuotaFetchResult: Sendable {
    case measured([GatewayProviderQuotaBucket])
    case needsLogin
    case rateLimited(Date)
    case transientFailure
    case unavailable
}

enum GatewayQuotaHTTPResponse: Sendable {
    case body(Data)
    case forbidden
    case failure(GatewayQuotaFetchResult)
}

struct GatewayQuotaHTTP: Sendable {
    static let timeout: TimeInterval = 12
    static let bodyLimit = 512 * 1024

    let session: URLSession
    let now: @Sendable () -> Date

    func request(url: URL, accessToken: String, body: Data? = nil, headers: [String: String] = [:]) async -> GatewayQuotaHTTPResponse {
        guard !Task.isCancelled else { return .failure(.unavailable) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let redirectDelegate = GatewayQuotaRedirectDelegate()
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirectDelegate)
            defer { bytes.task.cancel() }
            guard !redirectDelegate.rejectedRedirect, let http = response as? HTTPURLResponse, http.url == url else {
                return .failure(.unavailable)
            }
            switch http.statusCode {
            case 200: break
            case 401: return .failure(.needsLogin)
            case 403: return .forbidden
            case 429: return .failure(.rateLimited(Self.cooldown(http, now: now())))
            case 500...599: return .failure(.transientFailure)
            default: return .failure(.unavailable)
            }
            guard http.expectedContentLength <= Self.bodyLimit else { return .failure(.unavailable) }
            var data = Data()
            if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
            for try await byte in bytes {
                guard data.count < Self.bodyLimit else { return .failure(.unavailable) }
                data.append(byte)
            }
            return .body(data)
        } catch {
            if redirectDelegate.rejectedRedirect || (error as? URLError)?.code == .httpTooManyRedirects {
                return .failure(.unavailable)
            }
            return .failure(.transientFailure)
        }
    }

    private static func cooldown(_ response: HTTPURLResponse, now: Date) -> Date {
        let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines)
        var delay: TimeInterval = 300
        if let header {
            if let seconds = Int(header), seconds >= 0 {
                delay = TimeInterval(seconds)
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                if let date = formatter.date(from: header), date >= now { delay = date.timeIntervalSince(now) }
            }
        }
        return now.addingTimeInterval(max(15, delay))
    }

    static func parseISODate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

final class GatewayQuotaRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var rejected = false

    var rejectedRedirect: Bool { lock.withLock { rejected } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.withLock { rejected = true }
        completionHandler(nil)
    }
}
