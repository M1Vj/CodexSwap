import Foundation
import NIOCore
import NIOHTTP1
import AsyncHTTPClient

// MARK: - Hardened Chat Completions passthrough
//
// Clients that already speak OpenAI's Chat Completions wire (opencode, scripts,
// other agents) can reach bridged models directly through the local proxy. The
// free gateways behind these models intermittently drop streams before the first
// byte, so this lane retries pre-stream failures with backoff and then streams
// bytes verbatim. Like the Responses bridge, it never touches account state.

enum AlphaPassthrough {
    static let maxAttempts = 3

    enum PreparedResponsesBody: Equatable {
        case ready(Data)
        case invalid
    }

    /// Selects the Responses endpoint path relative to `base`: versioned API
    /// bases ending in `/v1` (e.g. `https://opencode.ai/zen/v1`) serve
    /// `/responses`, while bare root bases preserve the legacy `codex/responses` path.
    static func responsesPathSuffix(for base: URL) -> String {
        let trimmedPath = base.path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        if trimmedPath == "v1" || trimmedPath.hasSuffix("/v1") {
            return "responses"
        }
        return "codex/responses"
    }

    /// Validates and clamps/omits `reasoning.effort` on a decoded Responses JSON
    /// payload against the bridged model's discovered capabilities. Preserves
    /// original bytes verbatim whenever no rewrite is needed.
    static func preparedResponsesBody(
        from body: Data,
        capabilities: BridgedModelCapabilities?
    ) -> PreparedResponsesBody {
        guard var root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .invalid
        }
        var reasoningDict: [String: Any]?
        let rawEffort: String?
        if let rawReasoning = root["reasoning"], !(rawReasoning is NSNull) {
            guard let reasoning = rawReasoning as? [String: Any] else {
                return .invalid
            }
            reasoningDict = reasoning
            if let rawValue = reasoning["effort"], !(rawValue is NSNull) {
                guard let effort = rawValue as? String else {
                    return .invalid
                }
                rawEffort = effort
            } else {
                rawEffort = nil
            }
        } else {
            rawEffort = nil
        }

        guard let capabilities, capabilities.supportedReasoningEfforts != nil else {
            if let rawEffort,
               AlphaBridge.resolveReasoningEffort(rawEffort, capabilities: nil) == .invalid {
                return .invalid
            }
            return .ready(body)
        }

        switch AlphaBridge.resolveReasoningEffort(rawEffort, capabilities: capabilities) {
        case .invalid:
            return .invalid
        case .omit:
            guard var reasoning = reasoningDict, reasoning["effort"] != nil else {
                return .ready(body)
            }
            reasoning.removeValue(forKey: "effort")
            if reasoning.isEmpty {
                root.removeValue(forKey: "reasoning")
            } else {
                root["reasoning"] = reasoning
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: root) else {
                return .invalid
            }
            return .ready(encoded)
        case .send(let resolvedEffort):
            if rawEffort == resolvedEffort {
                return .ready(body)
            }
            var reasoning = reasoningDict ?? [:]
            reasoning["effort"] = resolvedEffort
            root["reasoning"] = reasoning
            guard let encoded = try? JSONSerialization.data(withJSONObject: root) else {
                return .invalid
            }
            return .ready(encoded)
        }
    }

    static func handle(
        entry: BridgedModel,
        body: Data,
        httpClient: HTTPClient,
        outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        pathSuffix: String = "chat/completions",
        extraHeaders: [String: String] = [:],
        sink: ProxyEventSink? = nil,
        diagnosticsLog: DiagnosticsLog = .shared,
        bridgedUsageStore: BridgedUsageStore = .shared,
        cancellation: GatewayRelayCancellation? = nil
    ) async throws {
        let correlationID = UUID()
        let startedAt = Date()
        diagnosticsLog.record(
            component: .alpha,
            operation: .request,
            outcome: .started,
            correlationID: correlationID
        )
        var didRecordFinal = false
        func recordFinal(
            outcome: DiagnosticOutcome,
            level: DiagnosticLevel = .info,
            code: DiagnosticCode = .none,
            status: Int? = nil,
            count: Int? = nil
        ) {
            didRecordFinal = true
            diagnosticsLog.record(
                component: .alpha,
                operation: .request,
                outcome: outcome,
                level: level,
                code: code,
                correlationID: correlationID,
                status: status,
                durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: startedAt),
                count: count
            )
        }
        defer {
            if !didRecordFinal {
                let cancelled = Task.isCancelled || cancellation?.isClosed == true
                diagnosticsLog.record(
                    component: .alpha,
                    operation: .request,
                    outcome: cancelled ? .cancelled : .failed,
                    level: cancelled ? .info : .error,
                    code: cancelled ? .none : .unknown,
                    correlationID: correlationID,
                    durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: startedAt)
                )
            }
        }

        guard let base = BridgedModel.validatedBaseURL(entry.baseURL) else {
            recordFinal(outcome: .failed, level: .error, code: .invalidInput, status: 500)
            return try await writePlainError(outbound, status: .internalServerError, message: "Bridged model has an invalid base URL")
        }
        var request = HTTPClientRequest(url: base.appendingPathComponent(pathSuffix).absoluteString)
        request.method = .POST
        request.headers.add(name: "Content-Type", value: "application/json")
        // Request identity encoding so SSE completion and usage inspection stay plain UTF-8.
        request.headers.replaceOrAdd(name: "Accept-Encoding", value: "identity")
        if !entry.apiKey.isEmpty {
            request.headers.add(name: "Authorization", value: "Bearer \(entry.apiKey)")
        }
        for (name, value) in extraHeaders {
            request.headers.add(name: name, value: value)
        }
        request.body = .bytes(ByteBuffer(bytes: body))

        var response: HTTPClientResponse?
        var lastStatus = HTTPResponseStatus.badGateway
        var lastErrorDetail = ""
        var lastErrorCode: DiagnosticCode = .unknown
        var transportFailure = false
        var attemptsUsed = 0

        for attempt in 1...maxAttempts {
            if Task.isCancelled || cancellation?.isClosed == true {
                recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                throw CancellationError()
            }
            attemptsUsed = attempt
            let attemptStartedAt = Date()
            do {
                response = try await httpClient.execute(request, timeout: .seconds(600))
                transportFailure = false
            } catch {
                if AlphaBridge.isCancellation(error) || cancellation?.isClosed == true {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                    throw CancellationError()
                }
                lastErrorDetail = "\(error)"
                lastErrorCode = DiagnosticCode.classify(error)
                response = nil
                transportFailure = true
            }
            if let resp = response, resp.status == .ok {
                break
            }
            if let resp = response {
                lastStatus = resp.status
                lastErrorCode = Self.diagnosticsCode(for: Int(resp.status.code))
                // Drain small error bodies so the connection can be reused cleanly.
                var detail = ByteBuffer()
                do {
                    for try await chunk in resp.body {
                        try Task.checkCancellation()
                        detail.writeImmutableBuffer(chunk)
                        if detail.readableBytes > 16 * 1024 { break }
                    }
                } catch {
                    if AlphaBridge.isCancellation(error) || cancellation?.isClosed == true {
                        recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                        throw CancellationError()
                    }
                    throw error
                }
                lastErrorDetail = String(buffer: detail)
                response = nil
            }
            guard attempt < maxAttempts else { break }
            // Only transport failures and rate/server errors are worth retrying.
            let retryable = transportFailure || lastStatus.code == 429 || lastStatus.code >= 500
            guard retryable else { break }
            diagnosticsLog.record(
                component: .alpha,
                operation: .request,
                outcome: .retrying,
                level: .warning,
                code: lastErrorCode,
                correlationID: correlationID,
                status: transportFailure ? nil : Int(lastStatus.code),
                durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: attemptStartedAt),
                count: attempt
            )
            do {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            } catch {
                recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                throw CancellationError()
            }
        }

        guard let upstream = response, upstream.status == .ok else {
            recordFinal(
                outcome: .failed,
                level: .error,
                code: lastErrorCode,
                status: transportFailure ? 502 : Int(lastStatus.code),
                count: attemptsUsed
            )
            let message = lastErrorDetail.isEmpty ? "upstream returned \(lastStatus.code)" : lastErrorDetail
            return try await writePlainError(outbound, status: .badGateway, message: message)
        }

        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: upstream.headers.first(name: "Content-Type") ?? "application/json")
        headers.add(name: "Cache-Control", value: "no-cache")
        if let encoding = upstream.headers.first(name: "Content-Encoding"), !encoding.isEmpty {
            headers.add(name: "Content-Encoding", value: encoding)
        }
        do {
            try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)))
        } catch {
            if AlphaBridge.isCancellation(error) || cancellation?.isClosed == true {
                recordFinal(outcome: .cancelled, level: .info, code: .none, count: attemptsUsed)
                throw CancellationError()
            }
            recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
            throw error
        }

        let isEventStream = GatewayProxyRelay.isEventStream(upstream.headers)
        let isUncompressed = GatewayProxyRelay.isUncompressed(upstream.headers)
        let shouldTrackSSE = isEventStream && isUncompressed
        var sseTracker = shouldTrackSSE ? GatewaySSECompletionTracker() : nil
        var usageScanner = (sink != nil && isUncompressed) ? SSEUsageScanner() : nil
        var terminalEventDelivered = false

        var iterator = upstream.body.makeAsyncIterator()
        while true {
            let chunk: ByteBuffer?
            do {
                try Task.checkCancellation()
                chunk = try await iterator.next()
            } catch {
                let isCancelled = AlphaBridge.isCancellation(error) || cancellation?.isClosed == true
                if sseTracker?.sawFailedEvent == true {
                    if isCancelled {
                        recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attemptsUsed)
                        throw CancellationError()
                    }
                    let errorCode = Self.streamReadDiagnosticCode(for: error)
                    recordFinal(outcome: .failed, level: .error, code: errorCode, status: 502, count: attemptsUsed)
                    throw error
                }
                if terminalEventDelivered, isCancelled {
                    await recordUsageIfAvailable(&usageScanner, entry: entry, sink: sink, bridgedUsageStore: bridgedUsageStore)
                    recordFinal(outcome: .succeeded, status: 200, count: attemptsUsed)
                    throw CancellationError()
                }
                if isCancelled {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attemptsUsed)
                    throw CancellationError()
                }
                let errorCode = Self.streamReadDiagnosticCode(for: error)
                recordFinal(outcome: .failed, level: .error, code: errorCode, status: 502, count: attemptsUsed)
                throw error
            }
            guard let chunk else { break }
            do {
                try await outbound.write(.body(.byteBuffer(chunk)))
            } catch {
                let isCancelled = AlphaBridge.isCancellation(error) || cancellation?.isClosed == true
                if sseTracker?.sawFailedEvent == true {
                    if isCancelled {
                        recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attemptsUsed)
                        throw CancellationError()
                    }
                    recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
                    throw error
                }
                if terminalEventDelivered {
                    await recordUsageIfAvailable(&usageScanner, entry: entry, sink: sink, bridgedUsageStore: bridgedUsageStore)
                    recordFinal(outcome: .succeeded, status: 200, count: attemptsUsed)
                    throw CancellationError()
                }
                if isCancelled {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attemptsUsed)
                    throw CancellationError()
                }
                recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
                throw error
            }
            if sseTracker != nil {
                sseTracker?.feed(chunk)
                if sseTracker?.hasCompletedEvent == true && sseTracker?.sawFailedEvent != true {
                    terminalEventDelivered = true
                }
            }
            if usageScanner != nil {
                usageScanner?.feed(chunk)
            }
        }
        do {
            try await outbound.write(.end(nil))
        } catch {
            let isCancelled = AlphaBridge.isCancellation(error) || cancellation?.isClosed == true
            if sseTracker?.sawFailedEvent == true {
                if isCancelled {
                    recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attemptsUsed)
                    throw CancellationError()
                }
                recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
                throw error
            }
            if !terminalEventDelivered {
                if isCancelled {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attemptsUsed)
                    throw CancellationError()
                }
                recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
                throw error
            }
        }
        await recordUsageIfAvailable(&usageScanner, entry: entry, sink: sink, bridgedUsageStore: bridgedUsageStore)
        if shouldTrackSSE {
            if sseTracker?.sawFailedEvent == true {
                recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attemptsUsed)
            } else if !terminalEventDelivered {
                recordFinal(outcome: .failed, level: .error, code: .network, status: 502, count: attemptsUsed)
            } else {
                recordFinal(outcome: .succeeded, status: 200, count: attemptsUsed)
            }
        } else if isEventStream {
            // Upstream ignored Accept-Encoding: identity and sent compressed SSE whose
            // semantic completion could not be verified; do not falsely record .succeeded.
            recordFinal(outcome: .skipped, level: .warning, code: .unknown, status: 200, count: attemptsUsed)
        } else {
            recordFinal(outcome: .succeeded, status: 200, count: attemptsUsed)
        }
    }

    private static func recordUsageIfAvailable(
        _ scanner: inout SSEUsageScanner?,
        entry: BridgedModel,
        sink: ProxyEventSink?,
        bridgedUsageStore: BridgedUsageStore
    ) async {
        guard let sink, let extracted = scanner?.finish() else { return }
        let sample = ProxyUsageSample(
            model: entry.modelID,
            inputTokens: extracted.inputTokens,
            cachedInputTokens: extracted.cachedInputTokens,
            cacheWriteInputTokens: extracted.cacheWriteInputTokens,
            outputTokens: extracted.outputTokens,
            cachedInputPresence: extracted.cachedInputPresence,
            cacheWriteInputPresence: extracted.cacheWriteInputPresence
        )
        await sink.handle(ProxyEvent(kind: .usage, from: "alpha", to: nil, limit: nil, resetAt: nil, usage: sample))
        await bridgedUsageStore.record(
            modelID: entry.modelID,
            inputTokens: sample.inputTokens,
            cachedInputTokens: sample.cachedInputTokens,
            cacheWriteInputTokens: sample.cacheWriteInputTokens,
            outputTokens: sample.outputTokens,
            cachedInputPresence: sample.cachedInputPresence,
            cacheWriteInputPresence: sample.cacheWriteInputPresence
        )
    }

    private static func diagnosticsDurationMilliseconds(since start: Date, at end: Date = Date()) -> Int {
        let milliseconds = max(0, end.timeIntervalSince(start) * 1_000)
        return Int(min(milliseconds, Double(Int.max)))
    }

    private static func streamReadDiagnosticCode(for error: Error) -> DiagnosticCode {
        if let httpError = error as? HTTPClientError {
            if httpError == .readTimeout || httpError == .deadlineExceeded || httpError == .connectTimeout {
                return .timeout
            }
            return .network
        }
        let classified = DiagnosticCode.classify(error)
        return classified == .unknown ? .network : classified
    }

    private static func diagnosticsCode(for status: Int) -> DiagnosticCode {
        switch status {
        case 401, 403: return .unauthorized
        case 408, 504: return .timeout
        case 429: return .rateLimited
        case 400..<500: return .invalidInput
        case 500..<600: return .network
        default: return .unknown
        }
    }

    /// Matches a POST body against the enabled bridged catalog for this lane.
    static func resolveEntry(
        in rawBody: Data,
        contentEncoding: String? = nil,
        catalog: [BridgedModel]
    ) -> AlphaBridge.BridgedModelResolution {
        AlphaBridge.resolveEntry(
            in: rawBody,
            contentEncoding: contentEncoding,
            catalog: catalog
        )
    }

    static func writePlainError(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        status: HTTPResponseStatus,
        message: String
    ) async throws {
        let payload: [String: Any] = ["error": ["message": String(message.prefix(2000))]]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Content-Length", value: String(data.count))
        try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers)))
        try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: data))))
        try await outbound.write(.end(nil))
    }
}
