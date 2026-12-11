import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
import NIOHTTP1
@testable import SwapKit

final class ProxyShutdownRegressionTests: XCTestCase {
    func testCandidateRequestBodyLimitRejectsDeclaredLengthBeforeAggregation() {
        let head = HTTPRequestHead(
            version: .http1_1,
            method: .POST,
            uri: "/backend-api/codex/responses",
            headers: [
                "Content-Length": String(ProxyServer.maxCandidateRequestBodyBytes + 1),
            ]
        )

        XCTAssertTrue(proxyRequestBodyExceedsAggregationLimit(head))
        XCTAssertEqual(
            proxyRequestBodyAggregationLimit(method: .POST, path: "/backend-api/codex/responses"),
            ProxyServer.maxCandidateRequestBodyBytes
        )
        XCTAssertNil(proxyRequestBodyAggregationLimit(method: .GET, path: "/backend-api/codex/responses"))
        XCTAssertNil(proxyRequestBodyAggregationLimit(method: .POST, path: "/v1/models"))
    }

    func testProxyHandlerReturns413ForOversizedDeclaredCandidateBodyBeforeUpstream() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let upstream = HangingHeaderUpstream()
        defer { Task { await upstream.stop() } }
        var config = ProxyServer.Config()
        config.port = 0
        let upstreamURL = try await upstream.start()
        let gatewayPort = try XCTUnwrap(upstreamURL.port)
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "fixture-gateway-key")) }
        let server = makeServer(root: root, config: config)
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "127.0.0.1")
        headers.add(name: "Content-Length", value: String(ProxyServer.maxCandidateRequestBodyBytes + 1))
        let head = HTTPRequestHead(
            version: .http1_1,
            method: .POST,
            uri: "/backend-api/codex/responses",
            headers: headers
        )

        let response = try await sendRawProxyRequest(port: port, head: head, chunks: [])
        XCTAssertEqual(response.status, .payloadTooLarge)
        XCTAssertEqual(response.body, "request body exceeds the proxy limit: limit 100 MiB (104857600 bytes); declared Content-Length 104857601 bytes")
        assertSizeRejectionDiagnostic(root: root)
        let upstreamConnections = await upstream.acceptedConnectionCount()
        XCTAssertEqual(upstreamConnections, 0)
        await server.stop()
    }

    func testProxyHandlerReturns413WhenChunkedCandidateBodyCrossesCap() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let upstream = HangingHeaderUpstream()
        defer { Task { await upstream.stop() } }
        var config = ProxyServer.Config()
        config.port = 0
        let upstreamURL = try await upstream.start()
        let gatewayPort = try XCTUnwrap(upstreamURL.port)
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "fixture-gateway-key")) }
        let server = makeServer(root: root, config: config)
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "127.0.0.1")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        let head = HTTPRequestHead(
            version: .http1_1,
            method: .POST,
            uri: "/v1/chat/completions",
            headers: headers
        )

        let response = try await sendRawProxyRequest(
            port: port,
            head: head,
            chunks: [
                ByteBuffer(repeating: 0x61, count: ProxyServer.maxCandidateRequestBodyBytes),
                ByteBuffer(string: "x"),
            ]
        )
        XCTAssertEqual(response.status, .payloadTooLarge)
        XCTAssertEqual(response.body, "request body exceeds the proxy limit: limit 100 MiB (104857600 bytes); received body exceeds 104857600 bytes during aggregation")
        assertSizeRejectionDiagnostic(root: root)
        let upstreamConnections = await upstream.acceptedConnectionCount()
        XCTAssertEqual(upstreamConnections, 0)
        await server.stop()
    }

    func testCandidateRequestBodyLimitAllowsExactDeclaredAndReceivedSize() {
        let limit = ProxyServer.maxCandidateRequestBodyBytes
        let head = HTTPRequestHead(
            version: .http1_1, method: .POST, uri: "/backend-api/codex/responses",
            headers: ["Content-Length": String(limit)]
        )
        XCTAssertFalse(proxyRequestBodyExceedsAggregationLimit(head))
        var accumulator = ProxyRequestBodyAccumulator(limit: limit)
        XCTAssertTrue(accumulator.append(ByteBuffer(repeating: 0x61, count: limit)))
        XCTAssertEqual(accumulator.bytes.count, limit)
        XCTAssertTrue(accumulator.append(ByteBuffer()))
        XCTAssertFalse(accumulator.append(ByteBuffer(string: "x")))
        XCTAssertEqual(accumulator.bytes.count, limit)
    }

    func testProxyHandlerAllowsExactLimitBodyThroughToNormalRoutingGate() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = makeServer(root: root, routingEnabled: false)
        try await server.start()
        defer { Task { await server.stop() } }
        let boundPort = await server.port()
        let limit = ProxyServer.maxCandidateRequestBodyBytes
        let head = HTTPRequestHead(
            version: .http1_1, method: .POST, uri: "/backend-api/codex/responses",
            headers: ["Host": "127.0.0.1", "Content-Length": String(limit)]
        )
        let response = try await sendRawProxyRequest(
            port: XCTUnwrap(boundPort), head: head,
            chunks: [ByteBuffer(repeating: 0x20, count: limit)]
        )
        XCTAssertEqual(response.status, .serviceUnavailable)
        XCTAssertTrue(response.body.contains("CodexSwap routing is disabled"))
        let diagnostics = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        XCTAssertTrue(diagnostics.snapshot().records.isEmpty)
        await server.stop()
    }

    func testProxyHandlerReportsOverflowingDeclaredLengthWithoutEchoingHeader() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = makeServer(root: root)
        try await server.start()
        defer { Task { await server.stop() } }
        let boundPort = await server.port()
        let head = HTTPRequestHead(
            version: .http1_1, method: .POST, uri: "/backend-api/codex/responses",
            headers: ["Host": "127.0.0.1", "Content-Length": "9223372036854775808"]
        )
        let response = try await sendRawProxyRequest(port: XCTUnwrap(boundPort), head: head, chunks: [])
        XCTAssertEqual(response.status, .payloadTooLarge)
        XCTAssertEqual(response.body, "request body exceeds the proxy limit: limit 100 MiB (104857600 bytes); declared Content-Length exceeds the limit (exact size unavailable)")
        assertSizeRejectionDiagnostic(root: root)
        await server.stop()
    }

    private func assertSizeRejectionDiagnostic(root: URL, file: StaticString = #filePath, line: UInt = #line) {
        let diagnostics = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let records = diagnostics.snapshot().records
        XCTAssertEqual(records.count, 1, file: file, line: line)
        guard let record = records.first else { return }
        XCTAssertEqual(record.component, .proxy, file: file, line: line)
        XCTAssertEqual(record.operation, .request, file: file, line: line)
        XCTAssertEqual(record.outcome, .failed, file: file, line: line)
        XCTAssertEqual(record.code, .invalidInput, file: file, line: line)
        XCTAssertEqual(record.status, 413, file: file, line: line)
        // The existing count field clamps at 1,000,000; it cannot represent body bytes.
        XCTAssertNil(record.count, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("routing.jsonl").path), file: file, line: line)
    }

    func testCandidateRequestBodyLimitRejectsChunkCrossingWithoutAppendingPastCap() {
        var accumulator = ProxyRequestBodyAccumulator(limit: 8)

        XCTAssertTrue(accumulator.append(ByteBuffer(string: "12345")))
        XCTAssertFalse(accumulator.append(ByteBuffer(string: "6789")))
        XCTAssertEqual(accumulator.bytes, Data("12345".utf8))
    }

    func testAlphaResolutionRetainsItsExistingEightMiBCap() {
        let catalog = [
            BridgedModel(
                modelID: "x-preview-f-free",
                displayName: "Alpha",
                baseURL: "http://127.0.0.1:1"
            ),
        ]
        let oversized = Data(repeating: 0x20, count: AlphaBridge.maxBodyBytes + 1)

        XCTAssertEqual(AlphaBridge.maxBodyBytes, 8 * 1024 * 1024)
        XCTAssertEqual(AlphaBridge.resolveEntry(in: oversized, catalog: catalog), .none)
    }

    func testCountingBarrierWaitTimesOutInsteadOfHanging() async {
        let barrier = CountingLifecycleBarrier(target: 1)

        do {
            try await barrier.waitUntilTarget(timeout: .milliseconds(20))
            XCTFail("wait unexpectedly completed")
        } catch is LifecycleBarrierTimeout {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testLifecycleBarrierWaitTimesOutInsteadOfHanging() async {
        let barrier = LifecycleBarrier()

        do {
            try await barrier.waitUntilArrived(timeout: .milliseconds(20))
            XCTFail("wait unexpectedly completed")
        } catch is LifecycleBarrierTimeout {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testConcurrentStartsCoalesceOneBindAndPublishOneServer() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = makeServer(root: root)
        let callers = CountingLifecycleBarrier(target: 2)
        let binds = CountingLifecycleBarrier(target: 1, initiallyBlocked: true)
        await server.setLifecycleTestHooks(
            afterBind: { await binds.arriveAndWaitIfBlocked() },
            stopCommitted: nil,
            startCaller: { await callers.arriveAndWaitIfBlocked() }
        )

        let first = Task { try await server.start() }
        do {
            try await binds.waitUntilTarget()
        } catch {
            await callers.release()
            await binds.release()
            first.cancel()
            _ = try? await first.value
            await server.stop()
            throw error
        }
        let second = Task { try await server.start() }
        do {
            try await callers.waitUntilTarget()
        } catch {
            await callers.release()
            await binds.release()
            first.cancel()
            second.cancel()
            _ = try? await first.value
            _ = try? await second.value
            await server.stop()
            throw error
        }
        await binds.release()

        do {
            try await first.value
            try await second.value
        } catch {
            first.cancel()
            second.cancel()
            _ = try? await first.value
            _ = try? await second.value
            await server.stop()
            throw error
        }
        let bindCount = await binds.count()
        let runningPort = await server.port()
        XCTAssertEqual(bindCount, 1)
        XCTAssertNotNil(runningPort)

        await server.stop()
        let stoppedPort = await server.port()
        XCTAssertNil(stoppedPort)
        let snapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(snapshot, .init(tasks: 0, channels: 0, waiters: 0))
    }

    func testRequestObservationDeadlineThrowsInsteadOfContinuing() async {
        let upstream = HangingHeaderUpstream()
        var timedOut = false
        do {
            try await upstream.waitForRequest(attempts: 0)
        } catch HangingHeaderUpstream.RequestObservationError.timedOut {
            timedOut = true
        } catch {
            XCTFail("unexpected request observation error: \(error)")
        }
        await upstream.stop()
        XCTAssertTrue(timedOut, "an exhausted request observation deadline must throw")
    }

    func testStopCancelsRequestWaitingForUpstreamHeadersAndIsIdempotent() async throws {
        let upstream = HangingHeaderUpstream()
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-shutdown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var config = ProxyServer.Config()
        config.upstream = upstreamURL
        let gatewayPort = try XCTUnwrap(upstreamURL.port)
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "fixture-gateway-key")) }
        let server = ProxyServer(config: config, settingsProvider: { .default })
        do {
            try await server.start()
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }

        let boundPort = await server.port()
        guard let port = boundPort else {
            await server.stop()
            await upstream.stop()
            return XCTFail("proxy did not publish a port")
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"input":"hang"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let requestTask = Task { try? await URLSession.shared.data(for: request) }

        do {
            try await upstream.waitForRequest()
        } catch {
            requestTask.cancel()
            _ = await requestTask.value
            await server.stop()
            await upstream.stop()
            throw error
        }

        let stopped = expectation(description: "proxy stop completes")
        let stopTask = Task {
            await server.stop()
            stopped.fulfill()
        }
        await fulfillment(of: [stopped], timeout: 1.0)
        _ = await stopTask.value
        requestTask.cancel()
        _ = await requestTask.value

        let snapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(snapshot.tasks, 0)
        XCTAssertEqual(snapshot.channels, 0)
        XCTAssertEqual(snapshot.waiters, 0)

        await server.stop()
        let secondSnapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(secondSnapshot, snapshot)
        await upstream.stop()
    }

    func testConcurrentStopCallersShareShutdownAndLeaveNoPublishedState() async throws {
        let started = try await makeStartedServer()
        defer { try? FileManager.default.removeItem(at: started.root) }
        let server = started.server

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { await server.stop() }
            }
        }

        let port = await server.port()
        XCTAssertNil(port)
        let snapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(snapshot, .init(tasks: 0, channels: 0, waiters: 0))
    }

    func testStartAfterStopThrowsAlreadyStopped() async throws {
        let started = try await makeStartedServer()
        defer { try? FileManager.default.removeItem(at: started.root) }
        let server = started.server
        await server.stop()

        do {
            try await server.start()
            XCTFail("start after stop unexpectedly succeeded")
        } catch ProxyServer.LifecycleError.alreadyStopped {}

        let port = await server.port()
        XCTAssertNil(port)
    }

    func testStartAfterStopCommitsButBeforeServingClearsThrowsAlreadyStopped() async throws {
        let started = try await makeStartedServer()
        defer { try? FileManager.default.removeItem(at: started.root) }
        let server = started.server
        let stopCommitted = LifecycleBarrier()
        await server.setLifecycleTestHooks(
            afterBind: nil,
            stopCommitted: { await stopCommitted.arriveAndWait() }
        )

        let stopTask = Task { await server.stop() }
        do {
            try await stopCommitted.waitUntilArrived()
        } catch {
            await stopCommitted.release()
            stopTask.cancel()
            await stopTask.value
            await server.stop()
            throw error
        }

        do {
            try await server.start()
            XCTFail("start during committed stop unexpectedly succeeded")
        } catch ProxyServer.LifecycleError.alreadyStopped {
        } catch {
            await stopCommitted.release()
            stopTask.cancel()
            await stopTask.value
            await server.stop()
            throw error
        }

        await stopCommitted.release()
        await stopTask.value
    }

    func testStartDuringCommittedStopClosesPostBindChannelAndThrowsAlreadyStopped() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = makeServer(root: root)
        let afterBind = LifecycleBarrier()
        let stopCommitted = LifecycleBarrier()
        await server.setLifecycleTestHooks(
            afterBind: { await afterBind.arriveAndWait() },
            stopCommitted: { await stopCommitted.arriveAndWait() }
        )

        let startTask = Task { () -> Error? in
            do {
                try await server.start()
                return nil
            } catch {
                return error
            }
        }
        do {
            try await afterBind.waitUntilArrived()
        } catch {
            await afterBind.release()
            await stopCommitted.release()
            startTask.cancel()
            _ = await startTask.value
            await server.stop()
            throw error
        }
        let stopTask = Task { await server.stop() }
        do {
            try await stopCommitted.waitUntilArrived()
        } catch {
            await afterBind.release()
            await stopCommitted.release()
            startTask.cancel()
            stopTask.cancel()
            _ = await startTask.value
            await stopTask.value
            await server.stop()
            throw error
        }
        await afterBind.release()

        let startError = await startTask.value
        await stopCommitted.release()
        await stopTask.value
        guard case ProxyServer.LifecycleError.alreadyStopped? = startError else {
            return XCTFail("expected alreadyStopped, got \(String(describing: startError))")
        }
        let port = await server.port()
        XCTAssertNil(port)
        let snapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(snapshot, .init(tasks: 0, channels: 0, waiters: 0))
    }

    func testBindFailureThenRepeatedStopLeavesNoPublishedState() async throws {
        let occupied = HangingHeaderUpstream()
        _ = try await occupied.start()
        let boundPort = await occupied.port()
        guard let occupiedPort = boundPort else {
            await occupied.stop()
            return XCTFail("occupied server did not publish a port")
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var config = ProxyServer.Config()
        config.port = occupiedPort
        let server = makeServer(root: root, config: config)

        do {
            try await server.start()
            XCTFail("bind unexpectedly succeeded")
        } catch {}
        await server.stop()
        await server.stop()

        let port = await server.port()
        XCTAssertNil(port)
        let snapshot = await server.shutdownTrackingSnapshot()
        XCTAssertEqual(snapshot, .init(tasks: 0, channels: 0, waiters: 0))
        await occupied.stop()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeServer(root: URL, config: ProxyServer.Config = .init(), routingEnabled: Bool = true) -> ProxyServer {
        return ProxyServer(
            config: config, settingsProvider: { .default },
            routingEnabledProvider: { routingEnabled },
            diagnosticsLog: DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl")),
            routingLog: RoutingDecisionLog(url: root.appendingPathComponent("routing.jsonl"))
        )
    }

    private func makeStartedServer() async throws -> (root: URL, server: ProxyServer) {
        let root = try makeRoot()
        let server = makeServer(root: root)
        do {
            try await server.start()
            return (root, server)
        } catch {
            await server.stop()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}

private struct LifecycleBarrierTimeout: Error {}

private actor CountingLifecycleBarrier {
    private let target: Int
    private var arrivals = 0
    private var blocked: Bool
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int, initiallyBlocked: Bool = false) {
        self.target = target
        blocked = initiallyBlocked
    }

    func arriveAndWaitIfBlocked() async {
        arrivals += 1
        guard blocked else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilTarget(timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while arrivals < target {
            guard clock.now < deadline else {
                release()
                throw LifecycleBarrierTimeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        blocked = false
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func count() -> Int { arrivals }
}

private actor LifecycleBarrier {
    private var arrived = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arrive() {
        arrived = true
    }

    func arriveAndWait() async {
        arrive()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilArrived(timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !arrived {
            guard clock.now < deadline else {
                release()
                throw LifecycleBarrierTimeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor HangingHeaderUpstream {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    private var servingTask: Task<Void, Never>?
    private var connectionTasks: [Task<Void, Never>] = []
    private var requestSeen = false

    func start() async throws -> URL {
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 8)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.configureHTTPServerPipeline()
                    return try NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>(
                        wrappingChannelSynchronously: child
                    )
                }
            }
        self.channel = channel.channel
        servingTask = Task { [weak self] in
            guard let self else { return }
            try? await channel.executeThenClose { inbound in
                for try await connection in inbound {
                    let task = Task { [weak self] in
                        guard let self else { return }
                        try? await self.hold(connection)
                    }
                    await self.track(task)
                }
            }
        }
        return URL(string: "http://127.0.0.1:\(channel.channel.localAddress!.port!)")!
    }

    func port() -> Int? { channel?.localAddress?.port }

    func acceptedConnectionCount() -> Int { connectionTasks.count }

    func stop() async {
        let serving = servingTask
        serving?.cancel()
        try? await channel?.close()
        _ = await serving?.value
        let connections = connectionTasks
        connections.forEach { $0.cancel() }
        for task in connections { await task.value }
        channel = nil
        servingTask = nil
        connectionTasks.removeAll()
        try? await group.shutdownGracefully()
    }

    enum RequestObservationError: Error { case timedOut }

    func waitForRequest(attempts: Int = 100) async throws {
        for _ in 0..<attempts {
            if requestSeen { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RequestObservationError.timedOut
    }

    private func track(_ task: Task<Void, Never>) {
        connectionTasks.append(task)
    }

    private func hold(_ connection: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) async throws {
        try await connection.executeThenClose { inbound, _ in
            for try await part in inbound {
                if case .end = part {
                    requestSeen = true
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(60))
                    }
                    return
                }
            }
        }
    }
}

private func sendRawProxyRequest(
    port: Int,
    head: HTTPRequestHead,
    chunks: [ByteBuffer]
) async throws -> (status: HTTPResponseStatus, body: String) {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                }
            }
            .connect(host: "127.0.0.1", port: port)
            .get()
        let asyncChannel = try await channel.eventLoop.submit {
            try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(
                wrappingChannelSynchronously: channel
            )
        }.get()
        let status = try await asyncChannel.executeThenClose { inbound, outbound in
            try await outbound.write(.head(head))
            for chunk in chunks {
                try await outbound.write(.body(.byteBuffer(chunk)))
            }
            try await outbound.write(.end(nil))

            var responseStatus: HTTPResponseStatus?
            var responseBody = ByteBuffer()
            for try await part in inbound {
                switch part {
                case .head(let responseHead): responseStatus = responseHead.status
                case .end: return (try XCTUnwrap(responseStatus), String(decoding: responseBody.readableBytesView, as: UTF8.self))
                case .body(var chunk): responseBody.writeBuffer(&chunk)
                }
            }
            return (try XCTUnwrap(responseStatus), String(decoding: responseBody.readableBytesView, as: UTF8.self))
        }
        try await group.shutdownGracefully()
        return status
    } catch {
        try? await group.shutdownGracefully()
        throw error
    }
}
