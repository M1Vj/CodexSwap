import Foundation
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import SwapKit

@MainActor
final class GatewayProxyRelayTests: XCTestCase {
    func testRoutesPreserveRequestAndResponseBytesAndReplaceAuth() async throws {
        let gateway = try await stub()
        let proxy = try await proxy(gatewayPort: gateway.port)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let paths: [(String, String)] = [
            ("POST", "/backend-api/codex/responses?probe=a%2Fb"),
            ("POST", "/backend-api/codex/responses/compact"),
            ("POST", "/backend-api/codex/alpha/search"),
            ("GET", "/backend-api/codex/models"),
        ]
        let payload = Data(#"{"model":"synthetic-native","input":"original bytes"}"#.utf8)
        for (method, path) in paths {
            var request = URLRequest(url: URL(string: "\(proxy)\(path)")!, timeoutInterval: 4)
            request.httpMethod = method
            if method == "POST" { request.httpBody = payload }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer synthetic-native-auth", forHTTPHeaderField: "Authorization")
            request.setValue("synthetic-old-account", forHTTPHeaderField: "ChatGPT-Account-Id")
            request.setValue("synthetic-client-key", forHTTPHeaderField: "X-Api-Key")
            request.setValue("preserved", forHTTPHeaderField: "X-Response-Probe")
            let (data, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, method == "GET" ? 200 : 422)
            XCTAssertEqual(http.value(forHTTPHeaderField: "X-Gateway-Probe"), "preserved")
            XCTAssertEqual(data, method == "GET" ? GatewayStub.catalog : GatewayStub.payload)
        }
        let requests = await gateway.server.requests
        XCTAssertEqual(requests.count, paths.count)
        for (received, expected) in zip(requests, paths) {
            XCTAssertEqual(received.head.method.rawValue, expected.0)
            XCTAssertEqual(received.head.uri, expected.1)
            XCTAssertEqual(received.head.headers.first(name: "Host"), "127.0.0.1:\(gateway.port)")
            XCTAssertEqual(received.head.headers["Authorization"], ["Bearer synthetic-gateway-key"])
            XCTAssertNil(received.head.headers.first(name: "ChatGPT-Account-Id"))
            XCTAssertNil(received.head.headers.first(name: "X-Api-Key"))
            XCTAssertEqual(received.head.headers.first(name: "X-Response-Probe"), "preserved")
            XCTAssertEqual(received.body, expected.0 == "POST" ? payload : Data())
        }
    }

    func testSSEEmitsFirstEventWhileGatewayIsHoldingTheSecond() async throws {
        let gateway = try await stub()
        let proxy = try await proxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try await client.shutdown() }
        var request = HTTPClientRequest(url: "\(proxy)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "hold")
        let response = try await client.execute(request, timeout: .seconds(4))
        XCTAssertEqual(response.status, .ok)
        var chunks = response.body.makeAsyncIterator()
        var first = Data()
        while first.count < GatewayStub.firstEvent.utf8.count, let chunk = try await chunks.next() {
            first.append(Data(buffer: chunk))
        }
        XCTAssertEqual(String(decoding: first, as: UTF8.self), GatewayStub.firstEvent)
        await gateway.server.release()
        var remaining = Data()
        while let chunk = try await chunks.next() { remaining.append(Data(buffer: chunk)) }
        XCTAssertEqual(String(decoding: remaining, as: UTF8.self), GatewayStub.secondEvent)
    }

    func testDownstreamCancellationClosesGatewayConnectionBeforeResponseHeaders() async throws {
        let received = expectation(description: "gateway received the complete request")
        let closed = expectation(description: "gateway connection closed without response headers")
        let gateway = try await stub(cancellationProbe: .init(received: received, closed: closed))
        let proxy = try await proxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try await client.shutdown() }
        let response = Task {
            var request = HTTPClientRequest(url: "\(proxy)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "X-Test-Stream", value: "cancel")
            return try await client.execute(request, timeout: .seconds(30))
        }
        defer { response.cancel() }
        guard await XCTWaiter.fulfillment(of: [received], timeout: 20) == .completed else {
            return XCTFail("gateway did not receive the request")
        }
        response.cancel()
        guard await XCTWaiter.fulfillment(of: [closed], timeout: 20) == .completed else {
            return XCTFail("gateway connection stayed open after downstream cancellation")
        }
        do {
            _ = try await response.value
            XCTFail("cancelled client received a response")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected client error: \(error)")
        }
    }

    func testGatewayDownReturnsAnExplicitErrorWithoutLegacyFallback() async throws {
        let gateway = try await stub()
        let proxy = try await proxy(gatewayPort: gateway.port)
        await gateway.server.stop()
        let request = URLRequest(url: URL(string: "\(proxy)/backend-api/codex/models")!, timeoutInterval: 4)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("gateway"))
    }

    func testAlphaPassthroughAndResponsesWebSocketFallbackNeverReachGateway() async throws {
        let gateway = try await stub()
        let alpha = try await stub()
        var settings = Settings.default
        settings.bridgedModels = [.init(modelID: "synthetic-free", baseURL: "http://127.0.0.1:\(alpha.port)",
                                       upstream: .responsesPassthrough)]
        let proxy = try await proxy(gatewayPort: gateway.port, settings: settings)
        let url = URL(string: "\(proxy)/backend-api/codex/responses")!
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue("Upgrade", forHTTPHeaderField: "Connection")
        request.setValue("websocket", forHTTPHeaderField: "Upgrade")
        let (_, websocket) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((websocket as? HTTPURLResponse)?.statusCode, 426)
        request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"synthetic-free","input":"alpha"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let alphaRequests = await alpha.server.requests
        XCTAssertEqual(alphaRequests.count, 1)
        XCTAssertEqual(alphaRequests.first?.head.uri, "/codex/responses")
        XCTAssertEqual(alphaRequests.first?.body, request.httpBody)
        let gatewayRequests = await gateway.server.requests
        XCTAssertTrue(gatewayRequests.isEmpty)
    }

    func testWarmupUsesTheSelectedCredentialAndNeverReachesGatewayRotation() async throws {
        let gateway = try await stub()
        let codex = try await stub()
        let account = Account(alias: "synthetic-warmup", accountID: "synthetic-account", accessToken: "synthetic-pinned")
        let proxy = try await proxy(gatewayPort: gateway.port, codexPort: codex.port, warmupAccount: account)
        var request = URLRequest(url: URL(string: "\(proxy)/backend-api/codex/responses")!, timeoutInterval: 4)
        request.httpMethod = "POST"
        let payload = Data(#"{"model":"synthetic-native","input":"warm up"}"#.utf8)
        request.httpBody = payload
        request.setValue("Bearer local-loopback-only", forHTTPHeaderField: "Authorization")
        request.setValue("synthetic-warmup", forHTTPHeaderField: ProxyRequestMode.warmupHeader)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 422)
        let requests = await codex.server.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.head.headers.first(name: "Authorization"), "Bearer synthetic-pinned")
        XCTAssertEqual(requests.first?.head.headers.first(name: "ChatGPT-Account-Id"), "synthetic-account")
        XCTAssertNil(requests.first?.head.headers.first(name: ProxyRequestMode.warmupHeader))
        XCTAssertEqual(requests.first?.body, payload)
        let gatewayRequests = await gateway.server.requests
        XCTAssertTrue(gatewayRequests.isEmpty)
    }

    private func proxy(gatewayPort: Int, settings: Settings = .default, codexPort: Int? = nil,
                       warmupAccount: Account? = nil) async throws -> String {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
        var config = ProxyServer.Config()
        if let codexPort { config.upstream = URL(string: "http://127.0.0.1:\(codexPort)")! }
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "synthetic-gateway-key")) }
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "invalid"),
            codexSlugs: CodexCatalogSlugCache(loader: { ["synthetic-native"] })
        )
        let proxy = ProxyServer(store: AccountStore(url: scratch.appendingPathComponent("accounts.json")),
                                config: config, settingsProvider: { settings },
                                gatewayWarmupAccount: { alias in
                                    warmupAccount?.alias == alias ? warmupAccount : nil
                                })
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let port = await proxy.port()
        let address = try XCTUnwrap(port)
        XCTAssertFalse([58432, 8317, URL(string: DispatcherUpstream.defaultBaseURL)!.port!].contains(address))
        return "http://127.0.0.1:\(address)"
    }

    private func stub(cancellationProbe: GatewayStub.CancellationProbe? = nil)
        async throws -> (server: GatewayStub, port: Int) {
        let server = GatewayStub(cancellationProbe: cancellationProbe)
        addTeardownBlock { await server.stop() }
        let port = try await server.start()
        XCTAssertFalse([58432, 8317, URL(string: DispatcherUpstream.defaultBaseURL)!.port!].contains(port))
        return (server, port)
    }
}

private actor GatewayStub {
    struct Request: Sendable {
        let head: HTTPRequestHead
        let body: Data
    }

    struct CancellationProbe: Sendable {
        let received: XCTestExpectation
        let closed: XCTestExpectation
    }

    static let catalog = Data(#"{"models":[{"slug":"synthetic-native"}]}"#.utf8)
    static let payload = Data(#"{"detail":"synthetic error preserved"}"#.utf8)
    static let firstEvent = "data: first\n\n"
    static let secondEvent = "data: second\n\n"

    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let hold = AsyncStream<Void>.makeStream()
    private let cancellationProbe: CancellationProbe?
    private var listener: Channel?
    private var connections: [Channel] = []
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false
    private(set) var requests: [Request] = []

    init(cancellationProbe: CancellationProbe?) {
        self.cancellationProbe = cancellationProbe
    }

    func start() async throws -> Int {
        // Keep reading for the peer's FIN while the cancellation probe withholds its response.
        let withPipeliningAssistance = cancellationProbe == nil
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                    withPipeliningAssistance: withPipeliningAssistance
                )
                return try NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>(wrappingChannelSynchronously: channel)
            }
        }
        self.listener = listener.channel
        tasks.append(Task {
            try? await listener.executeThenClose { inbound in
                for try await connection in inbound { await self.accept(connection) }
            }
        })
        return listener.channel.localAddress!.port!
    }

    func release() { hold.continuation.finish() }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        release()
        try? await listener?.close()
        for connection in connections { try? await connection.close() }
        for task in tasks { await task.value }
        try? await group.shutdownGracefully()
    }

    private func accept(_ connection: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) async {
        guard !stopped else { try? await connection.channel.close(); return }
        connections.append(connection.channel)
        tasks.append(Task { try? await serve(connection) })
    }

    private func serve(_ connection: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) async throws {
        try await connection.executeThenClose { inbound, outbound in
            var iterator = inbound.makeAsyncIterator()
            while let first = try await iterator.next() {
                guard case .head(let head) = first else { continue }
                var body = Data()
                readBody: while let part = try await iterator.next() {
                    switch part {
                    case .body(let chunk): body.append(Data(buffer: chunk))
                    case .end, .head: break readBody
                    }
                }
                await self.respond(head, body: body, on: connection.channel, to: outbound)
            }
        }
    }

    private func respond(_ head: HTTPRequestHead, body: Data, on channel: Channel,
                         to outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>) async {
        requests.append(.init(head: head, body: body))
        do {
            switch head.headers.first(name: "X-Test-Stream") {
            case "cancel":
                cancellationProbe?.received.fulfill()
                try await channel.closeFuture.get()
                cancellationProbe?.closed.fulfill()
                return
            case "hold":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: Self.firstEvent))))
                for await _ in hold.stream {}
                try await outbound.write(.body(.byteBuffer(.init(string: Self.secondEvent))))
            default:
                let alpha = head.uri == "/codex/responses"
                let data = head.method == .GET ? Self.catalog : Self.payload
                let headers: HTTPHeaders = ["Content-Type": "application/json", "Content-Length": String(data.count),
                                            "X-Gateway-Probe": "preserved"]
                try await outbound.write(.head(.init(version: .http1_1,
                    status: head.method == .GET || alpha ? .ok : .unprocessableEntity, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(data: data))))
            }
            try await outbound.write(.end(nil))
        } catch {}
    }
}
