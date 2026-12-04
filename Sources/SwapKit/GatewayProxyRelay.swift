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

enum GatewayProxyRelay {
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
        if !body.isEmpty || head.headers.contains(name: "Content-Length") {
            request.body = .bytes(ByteBuffer(data: body))
        }
        return request
    }

    static func write(_ response: HTTPClientResponse,
                      to outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>) async throws {
        let headers = endToEndHeaders(response.headers)
        try await outbound.write(.head(.init(version: .http1_1, status: response.status, headers: headers)))
        for try await chunk in response.body {
            try await outbound.write(.body(.byteBuffer(chunk)))
        }
        try await outbound.write(.end(nil))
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
