import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1

struct GatewayProxyTarget: Sendable, CustomReflectable {
    let port: Int
    fileprivate let clientAPIKey: String

    init(port: Int, clientAPIKey: String) {
        self.port = port
        self.clientAPIKey = clientAPIKey
    }

    var customMirror: Mirror { Mirror(self, children: ["port": port]) }
}

enum GatewayProxyRoute: Sendable {
    case legacy
    case gateway(GatewayProxyTarget)
    case unavailable

    static func accepts(method: HTTPMethod, path: String) -> Bool {
        switch (method, path) {
        case (.POST, "/backend-api/codex/responses"),
             (.POST, "/backend-api/codex/responses/compact"),
             (.POST, "/backend-api/codex/alpha/search"),
             (.GET, "/backend-api/codex/models"),
             (.POST, "/v1/responses"),
             (.POST, "/v1/responses/compact"),
             (.POST, "/v1/alpha/search"),
             (.POST, "/v1/chat/completions"),
             (.GET, "/v1/models"):
            true
        default:
            false
        }
    }
}

// A single channel-close callback covers all sequential requests on a keep-alive
// connection, including a disconnect before the gateway sends its next SSE event.
final class GatewayRelayCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var active: Task<Void, Error>?

    var isClosed: Bool {
        lock.withLock { closed }
    }

    func close() {
        lock.withLock {
            closed = true
            active?.cancel()
        }
    }

    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let task: Task<Void, Error>? = lock.withLock {
            guard !closed else { return nil }
            let task = Task {
                try Task.checkCancellation()
                try await operation()
            }
            active = task
            return task
        }
        guard let task else { throw CancellationError() }
        defer { lock.withLock { active = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

enum GatewayRelayWriteResult: Equatable, Sendable {
    case completed
    case completedBeforeClientDisconnect
}

struct GatewaySSECompletionTracker: Sendable {
    static let maxEventLineBytes = 128
    static let maxDataLineBytes = 65_536

    private static let maxEventDataBytes = maxDataLineBytes - dataPrefix.count
    private static let eventPrefix: [UInt8] = Array("event:".utf8)
    private static let dataPrefix: [UInt8] = Array("data:".utf8)
    private static let doneMarker: [UInt8] = Array("[DONE]".utf8)

    private enum LineMode {
        case prefix
        case event
        case data
        case ignore
    }

    private(set) var hasCompletedEvent = false
    private(set) var sawFailedEvent = false

    private var lineMode: LineMode = .prefix
    private var lineBuffer: [UInt8] = []
    private var lineOverflowed = false

    private var currentEventName: String?
    private var hasDataLine = false
    private var eventDataBuffer: [UInt8] = []
    private var eventDataOverflowed = false

    mutating func feed(_ buffer: ByteBuffer) {
        guard !hasCompletedEvent else { return }
        let view = buffer.readableBytesView
        var index = view.startIndex
        while index < view.endIndex {
            if case .ignore = lineMode {
                guard let newlineIndex = view[index...].firstIndex(of: 0x0A) else {
                    return
                }
                finishLine()
                if hasCompletedEvent { return }
                index = view.index(after: newlineIndex)
                continue
            }
            let byte = view[index]
            index = view.index(after: index)
            if byte == 0x0A {
                finishLine()
                if hasCompletedEvent { return }
            } else {
                consumeNonNewlineByte(byte)
            }
        }
    }

    private mutating func consumeNonNewlineByte(_ byte: UInt8) {
        switch lineMode {
        case .prefix:
            lineBuffer.append(byte)
            if lineBuffer.count == Self.dataPrefix.count, lineBuffer == Self.dataPrefix {
                hasDataLine = true
                lineMode = .data
                lineBuffer.removeAll(keepingCapacity: true)
            } else if lineBuffer.count == Self.eventPrefix.count {
                if lineBuffer == Self.eventPrefix {
                    lineMode = .event
                    lineBuffer.removeAll(keepingCapacity: true)
                } else {
                    lineMode = .ignore
                    lineBuffer.removeAll(keepingCapacity: false)
                }
            }

        case .event:
            let limit = Self.maxEventLineBytes - Self.eventPrefix.count
            // Reserve 1 extra byte for a possible trailing '\r' before '\n'.
            if lineBuffer.count < limit + 1 {
                lineBuffer.append(byte)
            } else {
                lineOverflowed = true
                currentEventName = nil
                lineMode = .ignore
                lineBuffer.removeAll(keepingCapacity: false)
            }

        case .data:
            // Reserve 1 extra byte for a possible trailing '\r' before '\n'.
            if lineBuffer.count < Self.maxEventDataBytes + 1 {
                lineBuffer.append(byte)
            } else {
                lineOverflowed = true
                eventDataOverflowed = true
                eventDataBuffer.removeAll(keepingCapacity: false)
                lineMode = .ignore
                lineBuffer.removeAll(keepingCapacity: false)
            }

        case .ignore:
            break
        }
    }

    private mutating func finishLine() {
        defer {
            lineMode = .prefix
            lineBuffer.removeAll(keepingCapacity: false)
            lineOverflowed = false
        }

        switch lineMode {
        case .prefix:
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            if lineBuffer.isEmpty {
                finishEventBlock()
            }

        case .event:
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            let limit = Self.maxEventLineBytes - Self.eventPrefix.count
            guard !lineOverflowed, lineBuffer.count <= limit else {
                currentEventName = nil
                return
            }
            var slice = lineBuffer[...]
            // WHATWG SSE strips a single optional leading U+0020 space after the colon.
            if slice.first == 0x20 {
                slice = slice.dropFirst()
            }
            var name = String(decoding: slice, as: UTF8.self)
            while let last = name.unicodeScalars.last, CharacterSet.whitespaces.contains(last) {
                name.unicodeScalars.removeLast()
            }
            currentEventName = name.isEmpty ? nil : name

        case .data:
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            guard !lineOverflowed, lineBuffer.count <= Self.maxEventDataBytes else {
                eventDataOverflowed = true
                eventDataBuffer.removeAll(keepingCapacity: false)
                return
            }
            guard !eventDataOverflowed else { return }
            var slice = lineBuffer[...]
            // WHATWG SSE strips a single optional leading U+0020 space after the colon.
            if slice.first == 0x20 {
                slice = slice.dropFirst()
            }
            let separatorBytes = eventDataBuffer.isEmpty ? 0 : 1
            guard eventDataBuffer.count + separatorBytes + slice.count <= Self.maxEventDataBytes else {
                eventDataOverflowed = true
                eventDataBuffer.removeAll(keepingCapacity: false)
                return
            }
            if separatorBytes == 1 {
                eventDataBuffer.append(0x0A)
            }
            eventDataBuffer.append(contentsOf: slice)

        case .ignore:
            break
        }
    }

    private mutating func finishEventBlock() {
        defer {
            currentEventName = nil
            hasDataLine = false
            eventDataBuffer.removeAll(keepingCapacity: false)
            eventDataOverflowed = false
        }
        let isDefaultEvent = currentEventName == nil || currentEventName == "message"
        var sawDoneMarker = false
        var sawCompletedJSON = false
        var sawFailedJSON = false
        if !eventDataOverflowed, !eventDataBuffer.isEmpty {
            let trimmed = trimASCIIWhitespace(eventDataBuffer[...])
            if trimmed.elementsEqual(Self.doneMarker) {
                sawDoneMarker = true
            } else if trimmed.first == 0x7B, trimmed.last == 0x7D,
                      let object = try? JSONSerialization.jsonObject(with: Data(trimmed)) as? [String: Any] {
                let type = object["type"] as? String
                let hasErrorValue = object["error"].map { !($0 is NSNull) } ?? false
                if type == "response.failed" || type == "error" || hasErrorValue {
                    sawFailedJSON = true
                } else if isDefaultEvent, let type, Self.isTerminalResponseType(type) {
                    sawCompletedJSON = true
                }
            }
        }
        if currentEventName == "response.failed" || currentEventName == "error" || sawFailedJSON {
            sawFailedEvent = true
            return
        }
        guard !sawFailedEvent else { return }
        let completedNamedEvent = currentEventName.map(Self.isTerminalResponseType) == true
            && hasDataLine
        if completedNamedEvent || (isDefaultEvent && (sawDoneMarker || sawCompletedJSON)) {
            hasCompletedEvent = true
        }
    }

    private static func isTerminalResponseType(_ name: String) -> Bool {
        name == "response.completed" || name == "response.incomplete" || name == "response.done"
    }

    private func trimASCIIWhitespace(_ slice: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var result = slice
        while let first = result.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            result = result.dropFirst()
        }
        while let last = result.last, last == 0x20 || last == 0x09 || last == 0x0A || last == 0x0D {
            result = result.dropLast()
        }
        return result
    }
}

enum GatewayProxyRelay {
    static func isEventStream(_ headers: HTTPHeaders) -> Bool {
        guard let contentType = headers.first(name: "Content-Type") else { return false }
        let mediaType = contentType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return mediaType == "text/event-stream"
    }

    static func isUncompressed(_ headers: HTTPHeaders) -> Bool {
        let rawValues = headers["Content-Encoding"]
        guard !rawValues.isEmpty else { return true }
        guard rawValues.count == 1 else { return false }
        let encodings = rawValues[0]
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return encodings.count == 1 && encodings[0] == "identity"
    }

    static func request(head: HTTPRequestHead, body: Data, target: GatewayProxyTarget) -> HTTPClientRequest {
        let host = "127.0.0.1:\(target.port)"
        var request = HTTPClientRequest(url: "http://\(host)\(head.uri)")
        request.method = head.method
        request.headers = endToEndHeaders(head.headers)
        for name in [
            "Host", "Authorization", "Proxy-Authorization", "Cookie", "Content-Length",
            "ChatGPT-Account-Id", "X-API-Key", "X-Goog-API-Key", "X-Management-Key",
            "X-CodexSwap-Challenge", "X-CodexSwap-Signature", "Forwarded",
            "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto",
            ProxyRequestMode.warmupHeader, ProxyRequestMode.taskHeader, ProxyRequestMode.taskRunHeader,
        ] {
            request.headers.remove(name: name)
        }
        request.headers.add(name: "Host", value: host)
        request.headers.add(name: "Authorization", value: "Bearer \(target.clientAPIKey)")
        // Keep the loopback relay hop uncompressed so SSE framing stays plain UTF-8 for tracking.
        request.headers.replaceOrAdd(name: "Accept-Encoding", value: "identity")
        if !body.isEmpty || head.headers.contains(name: "Content-Length") {
            request.body = .bytes(ByteBuffer(data: body))
        }
        return request
    }

    @discardableResult
    static func write(
        _ response: HTTPClientResponse,
        to outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        cancellation: GatewayRelayCancellation? = nil
    ) async throws -> GatewayRelayWriteResult {
        let headers = endToEndHeaders(response.headers)
        try await outbound.write(.head(.init(version: .http1_1, status: response.status, headers: headers)))

        let shouldTrackSSE = response.status.code >= 200 && response.status.code < 300
            && isEventStream(response.headers)
            && isUncompressed(response.headers)
        var sseTracker = shouldTrackSSE ? GatewaySSECompletionTracker() : nil
        var terminalEventDelivered = false

        var iterator = response.body.makeAsyncIterator()
        while true {
            let chunk: ByteBuffer?
            do {
                try Task.checkCancellation()
                chunk = try await iterator.next()
            } catch {
                if terminalEventDelivered, cancellation?.isClosed == true {
                    return .completedBeforeClientDisconnect
                }
                throw error
            }
            guard let chunk else { break }
            do {
                try await outbound.write(.body(.byteBuffer(chunk)))
            } catch {
                if terminalEventDelivered {
                    return .completedBeforeClientDisconnect
                }
                throw error
            }
            if sseTracker != nil {
                sseTracker?.feed(chunk)
                if sseTracker?.hasCompletedEvent == true {
                    terminalEventDelivered = true
                }
            }
        }
        do {
            try await outbound.write(.end(nil))
        } catch {
            if terminalEventDelivered {
                return .completedBeforeClientDisconnect
            }
            throw error
        }
        return .completed
    }

    static func warmupRequest(head: HTTPRequestHead, body: Data, account: Account, url: URL) -> HTTPClientRequest {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = head.method
        let allowed = ["accept", "accept-encoding", "content-type", "content-encoding", "user-agent", "openai-beta"]
        for (name, value) in endToEndHeaders(head.headers) where allowed.contains(name.lowercased()) {
            request.headers.add(name: name, value: value)
        }
        request.headers = proxyUpstreamHeaders(request.headers, account: account)
        request.body = .bytes(ByteBuffer(data: body))
        return request
    }

    private static func endToEndHeaders(_ incoming: HTTPHeaders) -> HTTPHeaders {
        var headers = incoming
        for name in incoming[canonicalForm: "Connection"] {
            headers.remove(name: String(name))
        }
        for name in ["Connection", "Proxy-Connection", "Keep-Alive", "Transfer-Encoding",
                     "Upgrade", "TE", "Trailer", "Proxy-Authenticate", "Proxy-Authorization"] {
            headers.remove(name: name)
        }
        return headers
    }
}
