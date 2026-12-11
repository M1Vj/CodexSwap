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

func refusesInteractiveTraffic(mode: ProxyRequestMode, routingEnabled: Bool) -> Bool {
    !mode.isWarmup && !routingEnabled
}

/// Upper bound for the advisory `Retry-After` value. The longest quota window a
/// Codex plan reports is one week, so anything beyond it is clock skew or a
/// corrupt reset timestamp rather than a real wait.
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

    private let settingsProvider: @Sendable () async -> Settings
    private let routingEnabledProvider: @Sendable () async -> Bool
    private let sink: ProxyEventSink
    private let diagnosticsLog: DiagnosticsLog
    private let bridgedUsageStore: BridgedUsageStore
    private let routingLog: RoutingDecisionLog
    private let config: Config
    private let group: MultiThreadedEventLoopGroup
    private let bridgedHTTPClient: HTTPClient
    private let gatewayWarmupAccount: (@Sendable (String) async -> Account?)?
    private let quotaHubBridge: QuotaHubBridge?
    private let gatewayHTTPClient: HTTPClient
    private let gatewayRoute: @Sendable () async -> GatewayProxyRoute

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
    private var gatewayCancellationClosedTestHook: (@Sendable () -> Void)?
    static let gatewayActivityAlias = "gateway"

    private let verbose: Bool
    private var servedCount = 0
    private var lastActivityAt: Date?
    private var lastActivityAlias: String?
    private var lastServedEventAt: ContinuousClock.Instant?
    private var lastServedEventRunID: String?
    private var pendingGatewayTerminals: Set<UUID> = []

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
        config: Config = Config(),
        settingsProvider: @escaping @Sendable () async -> Settings,
        routingEnabledProvider: @escaping @Sendable () async -> Bool = { true },
        sink: ProxyEventSink = NullEventSink(),
        verbose: Bool = false,
        diagnosticsLog: DiagnosticsLog = .shared,
        bridgedUsageStore: BridgedUsageStore = .shared,
        routingLog: RoutingDecisionLog? = nil,
        gatewaySupervisor: GatewaySupervisor? = nil,
        gatewaySettings: GatewaySettingsStore = GatewaySettingsStore(),
        gatewayWarmupAccount: (@Sendable (String) async -> Account?)? = nil,
        quotaHubBridge: QuotaHubBridge? = nil
    ) {
        self.routingEnabledProvider = routingEnabledProvider
        self.config = config
        self.settingsProvider = settingsProvider
        self.sink = sink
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
        cfg.redirectConfiguration = .disallow
        self.bridgedHTTPClient = HTTPClient(eventLoopGroupProvider: .shared(group), configuration: cfg)
        cfg.connectionPool.retryConnectionEstablishment = false
        self.gatewayRoute = config.gatewayRoute ?? { @Sendable in
            guard let gatewaySupervisor else { return .unavailable }
            do {
                let settings = try gatewaySettings.loadOrDefault(avoidingProxyPort: config.port)
                guard settings.embeddedGatewayEnabled else { return .unavailable }
                return .gateway(try await gatewaySupervisor.proxyTarget(port: settings.port))
            } catch {
                return .unavailable
            }
        }
        self.gatewayHTTPClient = HTTPClient(eventLoopGroupProvider: .shared(group), configuration: cfg)
        self.gatewayWarmupAccount = gatewayWarmupAccount
        self.quotaHubBridge = quotaHubBridge
    }

    public func port() -> Int? { boundPort }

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
            try? await gatewayHTTPClient.shutdown()
            try? await bridgedHTTPClient.shutdown()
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

        let isNativeGatewayRoute = loopbackOnly && GatewayProxyRoute.accepts(method: head.method, path: rawPath)
        if isNativeGatewayRoute, head.headers.contains(name: ProxyRequestMode.taskHeader) {
            let rootRequestID = await recordRoutingStart()
            await recordRoutingTerminal(
                rootRequestID: rootRequestID,
                attemptCount: 0,
                status: Int(HTTPResponseStatus.serviceUnavailable.code),
                account: nil,
                outcome: .failure
            )
            try await writeError(outbound, status: .serviceUnavailable,
                                 message: "Account-scoped task routing is unsupported in embedded gateway mode")
            return
        }
        if refusesInteractiveTraffic(mode: mode, routingEnabled: await routingEnabledProvider()) {
            try await writeError(outbound, status: .serviceUnavailable, message: "CodexSwap routing is disabled; enable \"Route Codex through CodexSwap\" in Settings")
            return
        }
        guard isNativeGatewayRoute else {
            try await writeError(outbound, status: .notFound, message: "Unsupported Codex gateway route")
            return
        }
        let rootRequestID = await recordRoutingStart()
        guard case .gateway(let target) = await gatewayRoute() else {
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
        let gatewayHTTPClient = self.gatewayHTTPClient
        pendingGatewayTerminals.insert(rootRequestID)
        defer { pendingGatewayTerminals.remove(rootRequestID) }
        do {
            try await connectionCancellation.run {
                let request: HTTPClientRequest
                if case .warmup(let alias) = mode {
                    guard let account = await self.eligibleGatewayWarmupAccount(alias: alias, head: head, path: rawPath) else {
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
                    let url = self.warmupURL(path: rawPath, query: query)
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
    }

    private nonisolated func eligibleGatewayWarmupAccount(alias: String, head: HTTPRequestHead, path: String) async -> Account? {
        guard path == "/backend-api/codex/responses",
              head.headers.first(name: "Authorization") == "Bearer local-loopback-only",
              let account = await gatewayWarmupAccount?(alias),
              !account.accessToken.isEmpty,
              !account.isAccessTokenExpired(now: Date()) else { return nil }

        let currentSettings = await settingsProvider()
        return AppEngine.quotaWarmupEligible(account, settings: currentSettings) ? account : nil
    }

    private nonisolated func warmupURL(path: String, query: String?) -> URL {
        let base = config.upstream.absoluteString.trimmingTrailingSlash()
        let suffix = query.flatMap { $0.isEmpty ? nil : "?" + $0 } ?? ""
        return URL(string: base + path + suffix) ?? config.upstream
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

    private func recordRoutingStart() async -> UUID {
        let rootRequestID = UUID()
        await routingLog.write(RoutingDecisionLogRecord(
            event: .requestStarted,
            rootRequestID: rootRequestID,
            attempt: 0,
            reason: .requestStart
        ))
        return rootRequestID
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

    private static let codexModelsCatalogByteCap = 32 * 1024 * 1024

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

}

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
