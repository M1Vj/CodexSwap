import Foundation
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import SwapKit

@MainActor
final class GatewayProxyRelayTests: XCTestCase {
    func testNativeGatewayRejectsAccountScopedTasksWithRoutingOnOrOff() async throws {
        let gateway = try await stub()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for routingEnabled in [true, false] {
            let harness = try await makeProxy(gatewayPort: gateway.port, routingEnabled: routingEnabled)
            let url = try XCTUnwrap(URL(string: "\(harness.origin)/backend-api/codex/responses"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"model":"synthetic-native","input":"task"}"#.utf8)
            request.setValue("synthetic-task-account", forHTTPHeaderField: ProxyRequestMode.taskHeader)

            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("Account-scoped task routing is unsupported"))
            try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
            let terminals = try readTerminalRecords(at: harness.routingLogURL)
            let terminal = try XCTUnwrap(terminals.first)
            XCTAssertEqual(terminals.count, 1)
            XCTAssertEqual(terminal.routingDecision, .failure)
            XCTAssertEqual(terminal.status, 503)
            XCTAssertEqual(terminal.attemptCount, 0)
            let upstreamRequests = await gateway.server.requests
            XCTAssertTrue(upstreamRequests.isEmpty)
        }
    }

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

    func testGatewayUnavailableLeavesQuotaHubAndDispatcherRoutesAvailable() async throws {
        let alpha = try await stub()
        let key = String(repeating: "ab", count: 32)
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: key),
            listAccounts: { [] },
            refreshUsage: { .ok($0) },
            loadModels: { [] }
        ))
        var settings = Settings.default
        settings.bridgedModels = [
            .init(modelID: "synthetic-free", baseURL: "http://127.0.0.1:\(alpha.port)",
                  upstream: .responsesPassthrough),
        ]
        let proxy = try await makeProxy(
            gatewayPort: alpha.port, settings: settings,
            gatewayRouteOverride: { .unavailable }, quotaHubBridge: bridge
        )
        let responses = URL(string: "\(proxy.origin)/backend-api/codex/responses")!
        var request = URLRequest(url: responses, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"model":"synthetic-native","input":"codex"}"#.utf8)
        let (codexBody, codexResponse) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((codexResponse as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(String(decoding: codexBody, as: UTF8.self).contains("embedded gateway is unavailable"))

        var quota = URLRequest(url: URL(string: "\(proxy.origin)/v0/management/auth-files")!, timeoutInterval: 4)
        quota.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (quotaBody, quotaResponse) = try await URLSession.shared.data(for: quota)
        XCTAssertEqual((quotaResponse as? HTTPURLResponse)?.statusCode, 200)
        let quotaJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: quotaBody) as? [String: Any])
        XCTAssertEqual((quotaJSON["files"] as? [Any])?.count, 0)

        request.httpBody = Data(#"{"model":"synthetic-free","input":"alpha"}"#.utf8)
        let (_, alphaResponse) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((alphaResponse as? HTTPURLResponse)?.statusCode, 200)
        let alphaRequests = await alpha.server.requests
        XCTAssertEqual(alphaRequests.count, 1)
        XCTAssertEqual(alphaRequests.first?.head.uri, "/codex/responses")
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

    func testGatewayRelayEmitsServedActivityRespectsCoalescingAndLogsRoutingDecisions() async throws {
        let gateway = try await stub()
        let alpha = try await stub()
        let codex = try await stub()
        var settings = Settings.default
        settings.bridgedModels = [.init(modelID: "synthetic-free", baseURL: "http://127.0.0.1:\(alpha.port)",
                                       upstream: .responsesPassthrough)]
        let warmupAccount = Account(alias: "synthetic-warmup", accountID: "synthetic-account", accessToken: "synthetic-pinned")
        let sink = GatewayServedSink()
        let harness = try await makeProxy(
            gatewayPort: gateway.port,
            settings: settings,
            codexPort: codex.port,
            warmupAccount: warmupAccount,
            sink: sink,
            servedEventCoalesceInterval: 0.5
        )
        await sink.attach(harness.server)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let catalogRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/models")!, timeoutInterval: 4)
        let (_, firstResponse) = try await session.data(for: catalogRequest)
        XCTAssertEqual((firstResponse as? HTTPURLResponse)?.statusCode, 200)
        let firstActivity = await harness.server.activity()
        XCTAssertEqual(firstActivity.servedCount, 1)
        XCTAssertEqual(firstActivity.lastAlias, ProxyServer.gatewayActivityAlias)
        XCTAssertNotNil(firstActivity.lastAt)
        let firstObservations = await sink.recorded()
        XCTAssertEqual(firstObservations, [
            GatewayServedSink.Observation(
                eventAlias: ProxyServer.gatewayActivityAlias,
                runID: nil,
                activityAlias: ProxyServer.gatewayActivityAlias,
                servedCount: 1,
                hasActivityTimestamp: true
            ),
        ])

        var secondRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
        secondRequest.httpMethod = "POST"
        secondRequest.httpBody = Data(#"{"model":"synthetic-native","input":"burst"}"#.utf8)
        secondRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, secondResponse) = try await session.data(for: secondRequest)
        XCTAssertEqual((secondResponse as? HTTPURLResponse)?.statusCode, 422)
        let secondActivity = await harness.server.activity()
        XCTAssertEqual(secondActivity.servedCount, 2)
        let coalescedObservations = await sink.recorded()
        XCTAssertEqual(coalescedObservations.count, 1, "rapid gateway requests should coalesce .served notifications")

        var warmupRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
        warmupRequest.httpMethod = "POST"
        warmupRequest.httpBody = Data(#"{"model":"synthetic-native","input":"warm up"}"#.utf8)
        warmupRequest.setValue("Bearer local-loopback-only", forHTTPHeaderField: "Authorization")
        warmupRequest.setValue("synthetic-warmup", forHTTPHeaderField: ProxyRequestMode.warmupHeader)
        let (_, warmupResponse) = try await session.data(for: warmupRequest)
        XCTAssertEqual((warmupResponse as? HTTPURLResponse)?.statusCode, 422)
        let afterWarmupActivity = await harness.server.activity()
        XCTAssertEqual(afterWarmupActivity.servedCount, 2)
        let afterWarmupObservations = await sink.recorded()
        XCTAssertEqual(afterWarmupObservations.count, 1)

        var alphaRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
        alphaRequest.httpMethod = "POST"
        alphaRequest.httpBody = Data(#"{"model":"synthetic-free","input":"alpha"}"#.utf8)
        alphaRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, alphaResponse) = try await session.data(for: alphaRequest)
        XCTAssertEqual((alphaResponse as? HTTPURLResponse)?.statusCode, 200)
        let afterAlphaActivity = await harness.server.activity()
        XCTAssertEqual(afterAlphaActivity.servedCount, 2)
        let afterAlphaObservations = await sink.recorded()
        XCTAssertEqual(afterAlphaObservations.count, 1)

        try await Task.sleep(for: .milliseconds(600))
        let (_, thirdResponse) = try await session.data(for: catalogRequest)
        XCTAssertEqual((thirdResponse as? HTTPURLResponse)?.statusCode, 200)
        let thirdActivity = await harness.server.activity()
        XCTAssertEqual(thirdActivity.servedCount, 3)
        let refreshedObservations = await sink.recorded()
        XCTAssertEqual(refreshedObservations.count, 2, "gateway .served should re-emit once the coalesce window expires")
        XCTAssertEqual(refreshedObservations.last?.servedCount, 3)

        await gateway.server.stop()
        let (_, failedResponse) = try await session.data(for: catalogRequest)
        XCTAssertEqual((failedResponse as? HTTPURLResponse)?.statusCode, 502)
        let afterFailureActivity = await harness.server.activity()
        XCTAssertEqual(afterFailureActivity.servedCount, 3)
        let afterFailureObservations = await sink.recorded()
        XCTAssertEqual(afterFailureObservations.count, 2)

        await harness.server.stop()
        let logText = try String(contentsOf: harness.routingLogURL, encoding: .utf8)
        let decoder = JSONDecoder()
        let records = try logText.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            try decoder.decode(RoutingDecisionLogRecord.self, from: Data(line.utf8))
        }
        let startedIDs = Set(records.filter { $0.event == .requestStarted }.map(\.rootRequestID))
        let terminals = records.filter { $0.event == .requestTerminal }
        XCTAssertEqual(startedIDs.count, 5)
        XCTAssertEqual(Set(terminals.map(\.rootRequestID)), startedIDs)
        XCTAssertEqual(terminals.filter { $0.routingDecision == .success && $0.status == 200 }.count, 2)
        XCTAssertEqual(terminals.filter { $0.routingDecision == .failure && $0.status == 422 }.count, 2)
        XCTAssertEqual(terminals.filter { $0.routingDecision == .failure && $0.status == 502 }.count, 1)
    }

    func testPreEntryGatewayCancellationLogsCancelledRoutingTerminal() async throws {
        let gateway = try await stub()
        let gatewayPort = gateway.port
        let routeEntered = expectation(description: "gateway route resolution entered")
        let channelClosed = expectation(description: "gateway cancellation closed after client disconnect")
        channelClosed.assertForOverFulfill = false
        let routeGate = GatewayRouteGate()
        let harness = try await makeProxy(
            gatewayPort: gatewayPort,
            gatewayRouteOverride: {
                routeEntered.fulfill()
                await routeGate.wait()
                return .gateway(.init(port: gatewayPort, clientAPIKey: "synthetic-gateway-key"))
            }
        )
        addTeardownBlock { await routeGate.release() }
        await harness.server.setGatewayCancellationClosedTestHook {
            channelClosed.fulfill()
        }

        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try await client.shutdown() }
        let responseTask = Task {
            var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(string: #"{"model":"synthetic-native","input":"cancel before entry"}"#))
            return try await client.execute(request, timeout: .seconds(30))
        }
        defer { responseTask.cancel() }

        guard await XCTWaiter.fulfillment(of: [routeEntered], timeout: 10) == .completed else {
            return XCTFail("proxy never entered gateway route resolution")
        }
        responseTask.cancel()
        do {
            _ = try await responseTask.value
            XCTFail("cancelled client received a response")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected client error: \(error)")
        }
        guard await XCTWaiter.fulfillment(of: [channelClosed], timeout: 10) == .completed else {
            return XCTFail("proxy did not observe client disconnect before gateway relay entry")
        }
        await harness.server.setGatewayCancellationClosedTestHook(nil)
        await routeGate.release()
        await harness.server.stop()

        let gatewayRequests = await gateway.server.requests
        XCTAssertTrue(gatewayRequests.isEmpty, "pre-entry cancellation must not dispatch to gateway")

        let logText = try String(contentsOf: harness.routingLogURL, encoding: .utf8)
        let decoder = JSONDecoder()
        let records = try logText.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            try decoder.decode(RoutingDecisionLogRecord.self, from: Data(line.utf8))
        }
        let started = records.filter { $0.event == .requestStarted }
        let terminals = records.filter { $0.event == .requestTerminal }
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(terminals.count, 1)
        let startedRecord = try XCTUnwrap(started.first)
        let terminalRecord = try XCTUnwrap(terminals.first)
        XCTAssertEqual(terminalRecord.rootRequestID, startedRecord.rootRequestID)
        XCTAssertEqual(terminalRecord.attemptCount, 0)
        XCTAssertNil(terminalRecord.status)
        XCTAssertEqual(terminalRecord.routingDecision, .failure)
        XCTAssertEqual(terminalRecord.reason, .terminalFailure)
    }

    func testGatewayAuthRateLimitAndServerErrorsDoNotEmitServedActivity() async throws {
        let gateway = try await stub()
        let sink = GatewayServedSink()
        let harness = try await makeProxy(
            gatewayPort: gateway.port,
            sink: sink,
            servedEventCoalesceInterval: 0
        )
        await sink.attach(harness.server)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        for statusCode in [401, 429, 500, 503] {
            var request = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"model":"synthetic-native","input":"error"}"#.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(String(statusCode), forHTTPHeaderField: "X-Test-Status")
            let (_, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, statusCode)
            let activity = await harness.server.activity()
            XCTAssertEqual(activity.servedCount, 0, "status \(statusCode) must not record served activity")
            XCTAssertNil(activity.lastAlias)
            XCTAssertNil(activity.lastAt)
            let observations = await sink.recorded()
            XCTAssertTrue(observations.isEmpty, "status \(statusCode) must not emit .served")
        }

        let catalogRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/models")!, timeoutInterval: 4)
        let (_, okResponse) = try await session.data(for: catalogRequest)
        XCTAssertEqual((okResponse as? HTTPURLResponse)?.statusCode, 200)
        let okActivity = await harness.server.activity()
        XCTAssertEqual(okActivity.servedCount, 1)
        let okObservations = await sink.recorded()
        XCTAssertEqual(okObservations.count, 1)

        var unprocessableRequest = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
        unprocessableRequest.httpMethod = "POST"
        unprocessableRequest.httpBody = Data(#"{"model":"synthetic-native","input":"unprocessable"}"#.utf8)
        unprocessableRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, unprocessableResponse) = try await session.data(for: unprocessableRequest)
        XCTAssertEqual((unprocessableResponse as? HTTPURLResponse)?.statusCode, 422)
        let after422Activity = await harness.server.activity()
        XCTAssertEqual(after422Activity.servedCount, 2)
        let after422Observations = await sink.recorded()
        XCTAssertEqual(after422Observations.count, 2)

        for statusCode in [401, 429, 500] {
            var request = URLRequest(url: URL(string: "\(harness.origin)/backend-api/codex/responses")!, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"model":"synthetic-native","input":"error-after-ok"}"#.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(String(statusCode), forHTTPHeaderField: "X-Test-Status")
            let (_, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, statusCode)
            let activity = await harness.server.activity()
            XCTAssertEqual(activity.servedCount, 2, "status \(statusCode) must not increment servedCount")
            let observations = await sink.recorded()
            XCTAssertEqual(observations.count, 2, "status \(statusCode) must not emit .served")
        }

        await harness.server.stop()
        let logText = try String(contentsOf: harness.routingLogURL, encoding: .utf8)
        let decoder = JSONDecoder()
        let records = try logText.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            try decoder.decode(RoutingDecisionLogRecord.self, from: Data(line.utf8))
        }
        let startedIDs = Set(records.filter { $0.event == .requestStarted }.map(\.rootRequestID))
        let terminals = records.filter { $0.event == .requestTerminal }
        XCTAssertEqual(startedIDs.count, 9)
        XCTAssertEqual(terminals.count, 9)
        XCTAssertEqual(Set(terminals.map(\.rootRequestID)), startedIDs)
    }

    func testSSECompletionTrackerHandlesSplitsOversizedPayloadsAndNegatives() {
        // 1. Named response.completed with >128KB data payload split across arbitrary chunks.
        var hugeTracker = GatewaySSECompletionTracker()
        let hugePayload = String(repeating: "x", count: 140_000)
        let chunks = [
            "event: response.",
            "completed\r",
            "\ndata: {\"type\":\"response.completed\",\"text\":\"",
            hugePayload,
            "\"}\r",
            "\n\r",
            "\n",
        ]
        for (index, part) in chunks.enumerated() {
            hugeTracker.feed(ByteBuffer(string: part))
            if index < chunks.count - 1 {
                XCTAssertFalse(hugeTracker.hasCompletedEvent, "must not complete before terminating blank line at chunk \(index)")
            }
        }
        XCTAssertTrue(hugeTracker.hasCompletedEvent)

        // 2. response.incomplete with data: line completes.
        var incompleteTracker = GatewaySSECompletionTracker()
        incompleteTracker.feed(ByteBuffer(string: "event: response.incomplete\ndata: {}\n\n"))
        XCTAssertTrue(incompleteTracker.hasCompletedEvent)

        // 3. Bare JSON without event: line completes when <= 65_536 bytes.
        var bareJSONTracker = GatewaySSECompletionTracker()
        bareJSONTracker.feed(ByteBuffer(string: "data: {\"type\":\"response.completed\",\"id\":\"resp_1\"}\n\n"))
        XCTAssertTrue(bareJSONTracker.hasCompletedEvent)

        // 4. Bare JSON > 65_536 bytes without event: line is safely ignored (bounded O(1) memory).
        var oversizedBareJSONTracker = GatewaySSECompletionTracker()
        let oversizedText = String(repeating: "y", count: 70_000)
        oversizedBareJSONTracker.feed(ByteBuffer(string: "data: {\"type\":\"response.completed\",\"blob\":\"\(oversizedText)\"}\n\n"))
        XCTAssertFalse(oversizedBareJSONTracker.hasCompletedEvent)

        // 5. output_text.delta containing literal "response.completed" does NOT false-trigger.
        var deltaWithEventTracker = GatewaySSECompletionTracker()
        deltaWithEventTracker.feed(ByteBuffer(string: "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"event: response.completed data: [DONE]\"}\n\n"))
        XCTAssertFalse(deltaWithEventTracker.hasCompletedEvent)

        var bareDeltaTracker = GatewaySSECompletionTracker()
        bareDeltaTracker.feed(ByteBuffer(string: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"type\\\":\\\"response.completed\\\"}\"}\n\n"))
        XCTAssertFalse(bareDeltaTracker.hasCompletedEvent)

        // 6. response.failed and error NEVER mark completed even with [DONE] or completed JSON.
        var failedTracker = GatewaySSECompletionTracker()
        failedTracker.feed(ByteBuffer(string: "event: response.failed\ndata: {\"type\":\"response.failed\"}\n\n"))
        XCTAssertFalse(failedTracker.hasCompletedEvent)

        var errorTracker = GatewaySSECompletionTracker()
        errorTracker.feed(ByteBuffer(string: "event: error\ndata: [DONE]\n\n"))
        XCTAssertFalse(errorTracker.hasCompletedEvent)

        // 7. event: response.completed without a data: line resets on blank line and does not complete.
        var noDataTracker = GatewaySSECompletionTracker()
        noDataTracker.feed(ByteBuffer(string: "event: response.completed\n\ndata: hello\n\n"))
        XCTAssertFalse(noDataTracker.hasCompletedEvent)

        // 8. Oversized event: line (> 128 bytes) is ignored safely.
        var oversizedEventTracker = GatewaySSECompletionTracker()
        oversizedEventTracker.feed(ByteBuffer(string: "event: " + String(repeating: "a", count: 130) + "\ndata: {}\n\n"))
        XCTAssertFalse(oversizedEventTracker.hasCompletedEvent)

        // 9. Oversized event: line clears any prior currentEventName in the same event block.
        var clearedPriorEventTracker = GatewaySSECompletionTracker()
        clearedPriorEventTracker.feed(ByteBuffer(
            string: "event: response.completed\nevent: " + String(repeating: "a", count: 130) + "\ndata: {}\n\n"
        ))
        XCTAssertFalse(clearedPriorEventTracker.hasCompletedEvent)

        // Exact limit + 1 non-CR byte (no overflow into .ignore, rejected in finishLine) also clears prior event name.
        let exactLimitPlusOne = GatewaySSECompletionTracker.maxEventLineBytes - "event:".utf8.count + 1
        var exactBoundaryTracker = GatewaySSECompletionTracker()
        exactBoundaryTracker.feed(ByteBuffer(
            string: "event: response.completed\nevent: " + String(repeating: "b", count: exactLimitPlusOne) + "\ndata: {}\n\n"
        ))
        XCTAssertFalse(exactBoundaryTracker.hasCompletedEvent)

        // 10. data: [DONE] only completes for default/message events, not arbitrary named events like ping.
        var pingDoneTracker = GatewaySSECompletionTracker()
        pingDoneTracker.feed(ByteBuffer(string: "event: ping\ndata: [DONE]\n\n"))
        XCTAssertFalse(pingDoneTracker.hasCompletedEvent)

        var doneBeforePingTracker = GatewaySSECompletionTracker()
        doneBeforePingTracker.feed(ByteBuffer(string: "data: [DONE]\nevent: ping\n\n"))
        XCTAssertFalse(doneBeforePingTracker.hasCompletedEvent)

        var messageDoneTracker = GatewaySSECompletionTracker()
        messageDoneTracker.feed(ByteBuffer(string: "event: message\ndata: [DONE]\n\n"))
        XCTAssertTrue(messageDoneTracker.hasCompletedEvent)

        // 11. response.done is recognized via both event: header and bare JSON "type".
        var namedResponseDoneTracker = GatewaySSECompletionTracker()
        namedResponseDoneTracker.feed(ByteBuffer(string: "event: response.done\ndata: {}\n\n"))
        XCTAssertTrue(namedResponseDoneTracker.hasCompletedEvent)

        var bareJSONResponseDoneTracker = GatewaySSECompletionTracker()
        bareJSONResponseDoneTracker.feed(ByteBuffer(string: "data: {\"type\":\"response.done\",\"id\":\"resp_done\"}\n\n"))
        XCTAssertTrue(bareJSONResponseDoneTracker.hasCompletedEvent)
    }

    func testGatewayRelayRequestForcesIdentityAcceptEncodingAndDetectsCompressedResponses() {
        var head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/backend-api/codex/responses")
        head.headers.add(name: "Accept-Encoding", value: "zstd, gzip")
        head.headers.add(name: "accept-encoding", value: "br")
        let target = GatewayProxyTarget(port: 58_433, clientAPIKey: "synthetic-key")

        let relayed = GatewayProxyRelay.request(head: head, body: Data("{}".utf8), target: target)
        XCTAssertEqual(relayed.headers["Accept-Encoding"], ["identity"])

        XCTAssertTrue(GatewayProxyRelay.isUncompressed(HTTPHeaders()))
        XCTAssertTrue(GatewayProxyRelay.isUncompressed(HTTPHeaders([("Content-Encoding", "identity")])))
        XCTAssertTrue(GatewayProxyRelay.isUncompressed(HTTPHeaders([("Content-Encoding", "  IDENTITY  ")])))
        XCTAssertFalse(GatewayProxyRelay.isUncompressed(HTTPHeaders([("Content-Encoding", "gzip")])))
        XCTAssertFalse(GatewayProxyRelay.isUncompressed(HTTPHeaders([("Content-Encoding", "zstd")])))
        XCTAssertFalse(GatewayProxyRelay.isUncompressed(HTTPHeaders([("Content-Encoding", "identity, gzip")])))
        XCTAssertFalse(GatewayProxyRelay.isUncompressed(HTTPHeaders([
            ("Content-Encoding", "identity"),
            ("Content-Encoding", "identity"),
        ])))
    }

    func testLoopbackRelayRewritesAcceptEncodingAndSkipsSSETrackingWhenCompressedNonSSEOrNon2xx() async throws {
        // 1. Proxy rewrites client Accept-Encoding: zstd, gzip to identity on the loopback hop.
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var probeRequest = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/models")
        probeRequest.method = .GET
        probeRequest.headers.add(name: "Accept-Encoding", value: "zstd, gzip")
        let probeResponse = try await client.execute(probeRequest, timeout: .seconds(5))
        XCTAssertEqual(probeResponse.status, .ok)
        _ = try await probeResponse.body.collect(upTo: 65_536)
        let received = await gateway.server.requests
        XCTAssertEqual(received.last?.head.headers["Accept-Encoding"], ["identity"])

        // 2. Compressed (Content-Encoding: gzip), non-SSE (application/json), and non-2xx (500 text/event-stream)
        // responses containing "event: response.completed" must NOT mark early client disconnect as terminalSuccess.
        for streamMode in ["compressed-sse-hold", "non-sse-completed-hold", "error-500-sse-hold"] {
            let modeGateway = try await stub()
            let modeHarness = try await makeProxy(gatewayPort: modeGateway.port)
            let modeClient = HTTPClient(eventLoopGroupProvider: .singleton)
            addTeardownBlock { try? await modeClient.shutdown() }

            var request = HTTPClientRequest(url: "\(modeHarness.origin)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "X-Test-Stream", value: streamMode)
            let response = try await modeClient.execute(request, timeout: .seconds(10))
            let expectedStatus: HTTPResponseStatus = streamMode == "error-500-sse-hold" ? .internalServerError : .ok
            XCTAssertEqual(response.status, expectedStatus, streamMode)

            var collected = ""
            for try await chunk in response.body {
                collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
                if collected.contains("event: response.completed") && collected.hasSuffix("\n\n") {
                    break
                }
            }
            XCTAssertTrue(collected.contains("event: response.completed"), streamMode)
            try await modeClient.shutdown()
            try await waitForTerminalRecords(at: modeHarness.routingLogURL, count: 1)
            await modeGateway.server.release()
            await modeHarness.server.stop()

            let terminals = try readTerminalRecords(at: modeHarness.routingLogURL)
            XCTAssertEqual(terminals.count, 1, streamMode)
            XCTAssertEqual(terminals.first?.routingDecision, .failure, streamMode)
            XCTAssertEqual(terminals.first?.reason, .terminalFailure, streamMode)
        }
    }

    func testSSEResponseCompletedWithTrailingChunkAndEarlyClientCloseLogsTerminalSuccess() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        let task = Task {
            var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "X-Test-Stream", value: "completed-trailing")
            let response = try await client.execute(request, timeout: .seconds(10))
            XCTAssertEqual(response.status, .ok)
            var collected = ""
            for try await chunk in response.body {
                collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
                if collected.contains("event: response.completed") && collected.hasSuffix("\n\n") {
                    return collected
                }
            }
            return collected
        }
        let body = try await task.value
        XCTAssertTrue(body.contains("event: response.completed"))
        // Immediately close client connection before gateway finishes trailing chunk.
        try await client.shutdown()
        // Wait until proxy finishes the connection and logs the terminal record.
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await gateway.server.release()
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        let terminal = try XCTUnwrap(terminals.first)
        XCTAssertEqual(terminal.status, 200)
        XCTAssertEqual(terminal.routingDecision, .success)
        XCTAssertEqual(terminal.reason, .terminalSuccess)

        let diagnostics = try readDiagnosticRecords(at: harness.diagnosticsLogURL)
        XCTAssertFalse(diagnostics.contains { $0.level == .error })
        XCTAssertTrue(diagnostics.contains { $0.outcome == .succeeded && $0.status == 200 && $0.level == .info })
    }

    func testSSEResponseCompletedSplitAcrossChunksWithHugePayloadAndEarlyCloseLogsTerminalSuccess() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "completed-huge-split")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var receivedBytes = 0
        var tail = ""
        for try await chunk in response.body {
            receivedBytes += chunk.readableBytes
            let text = String(decoding: chunk.readableBytesView, as: UTF8.self)
            tail = String((tail + text).suffix(64))
            if receivedBytes > 131_072 && tail.hasSuffix("\r\n\r\n") {
                break
            }
        }
        XCTAssertGreaterThan(receivedBytes, 131_072)
        try await client.shutdown()
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await gateway.server.release()
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .success)
        XCTAssertEqual(terminals.first?.reason, .terminalSuccess)
    }

    func testSSEChatCompletionsDoneMarkerWithEarlyClientCloseLogsTerminalSuccess() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/v1/chat/completions")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "chat-done-hold")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var collected = ""
        for try await chunk in response.body {
            collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
            if collected.contains("data: [DONE]\n\n") {
                break
            }
        }
        XCTAssertTrue(collected.contains("data: [DONE]\n\n"))
        try await client.shutdown()
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await gateway.server.release()
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .success)
        XCTAssertEqual(terminals.first?.reason, .terminalSuccess)
    }

    func testSSEMidStreamClientDisconnectBeforeCompletedCancelsUpstreamAndLogsTerminalFailure() async throws {
        let received = expectation(description: "gateway sent first event")
        let closed = expectation(description: "gateway upstream connection closed on downstream disconnect")
        let gateway = try await stub(cancellationProbe: .init(received: received, closed: closed))
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "mid-stream-cancel")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var collected = ""
        for try await chunk in response.body {
            collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
            if collected.contains("response.created") { break }
        }
        guard await XCTWaiter.fulfillment(of: [received], timeout: 5) == .completed else {
            return XCTFail("gateway never entered mid-stream wait")
        }
        try await client.shutdown()
        guard await XCTWaiter.fulfillment(of: [closed], timeout: 10) == .completed else {
            return XCTFail("upstream connection was not cancelled on mid-stream client disconnect")
        }
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .failure)
        XCTAssertEqual(terminals.first?.reason, .terminalFailure)
    }

    func testSSEResponseFailedWithEarlyClientCloseStillLogsTerminalFailure() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "failed-hold")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var collected = ""
        for try await chunk in response.body {
            collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
            if collected.contains("event: response.failed") && collected.hasSuffix("\n\n") { break }
        }
        try await client.shutdown()
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await gateway.server.release()
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .failure)
        XCTAssertEqual(terminals.first?.reason, .terminalFailure)
    }

    func testSSEOutputTextDeltaContainingResponseCompletedTextDoesNotFalseTrigger() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try? await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "delta-spoof-hold")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var collected = ""
        for try await chunk in response.body {
            collected.append(String(decoding: chunk.readableBytesView, as: UTF8.self))
            if collected.contains("response.completed") && collected.hasSuffix("\n\n") { break }
        }
        try await client.shutdown()
        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await gateway.server.release()
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .failure)
        XCTAssertEqual(terminals.first?.reason, .terminalFailure)
    }

    func testSSEUpstreamDropAfterResponseCompletedWhileClientStaysOpenStillLogsTerminalFailure() async throws {
        let gateway = try await stub()
        let harness = try await makeProxy(gatewayPort: gateway.port)
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        addTeardownBlock { try await client.shutdown() }

        var request = HTTPClientRequest(url: "\(harness.origin)/backend-api/codex/responses")
        request.method = .POST
        request.headers.add(name: "X-Test-Stream", value: "completed-then-upstream-drop")
        let response = try await client.execute(request, timeout: .seconds(10))
        XCTAssertEqual(response.status, .ok)

        var sawCompleted = false
        var streamErrored = false
        do {
            for try await chunk in response.body {
                let text = String(decoding: chunk.readableBytesView, as: UTF8.self)
                if text.contains("event: response.completed") {
                    sawCompleted = true
                }
            }
        } catch {
            streamErrored = true
        }
        XCTAssertTrue(sawCompleted)
        XCTAssertTrue(streamErrored, "client waiting for EOF must observe upstream drop")

        try await waitForTerminalRecords(at: harness.routingLogURL, count: 1)
        await harness.server.stop()

        let terminals = try readTerminalRecords(at: harness.routingLogURL)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.status, 200)
        XCTAssertEqual(terminals.first?.routingDecision, .failure)
        XCTAssertEqual(terminals.first?.reason, .terminalFailure)
    }

    private func waitForTerminalRecords(at url: URL, count: Int, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while .now < deadline {
            if let records = try? readTerminalRecords(at: url), records.count >= count {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(count) terminal routing record(s)")
    }

    private func readTerminalRecords(at url: URL) throws -> [RoutingDecisionLogRecord] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { try decoder.decode(RoutingDecisionLogRecord.self, from: Data($0.utf8)) }
            .filter { $0.event == .requestTerminal }
    }

    private func readDiagnosticRecords(at url: URL) throws -> [DiagnosticRecord] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { try decoder.decode(DiagnosticRecord.self, from: Data($0.utf8)) }
    }

    private func proxy(gatewayPort: Int, settings: Settings = .default, codexPort: Int? = nil,
                       warmupAccount: Account? = nil) async throws -> String {
        try await makeProxy(
            gatewayPort: gatewayPort,
            settings: settings,
            codexPort: codexPort,
            warmupAccount: warmupAccount
        ).origin
    }

    private func makeProxy(
        gatewayPort: Int,
        settings: Settings = .default,
        codexPort: Int? = nil,
        warmupAccount: Account? = nil,
        sink: ProxyEventSink = NullEventSink(),
        servedEventCoalesceInterval: TimeInterval = 30,
        gatewayRouteOverride: (@Sendable () async -> GatewayProxyRoute)? = nil,
        quotaHubBridge: QuotaHubBridge? = nil,
        routingEnabled: Bool = true
    ) async throws -> (origin: String, server: ProxyServer, routingLogURL: URL, diagnosticsLogURL: URL) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
        var config = ProxyServer.Config()
        if let codexPort { config.upstream = URL(string: "http://127.0.0.1:\(codexPort)")! }
        config.gatewayRoute = gatewayRouteOverride ?? { .gateway(.init(port: gatewayPort, clientAPIKey: "synthetic-gateway-key")) }
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "invalid"),
            codexSlugs: CodexCatalogSlugCache(loader: { ["synthetic-native"] })
        )
        config.servedEventCoalesceInterval = servedEventCoalesceInterval
        let diagnosticsLogURL = scratch.appendingPathComponent("diagnostics.jsonl")
        let diagnostics = DiagnosticsLog(url: diagnosticsLogURL)
        let routingLogURL = scratch.appendingPathComponent("routing.jsonl")
        let routingLog = RoutingDecisionLog(url: routingLogURL, diagnosticsLog: diagnostics)
        let proxy = ProxyServer(config: config, settingsProvider: { settings },
                                routingEnabledProvider: { routingEnabled },
                                sink: sink,
                                diagnosticsLog: diagnostics,
                                routingLog: routingLog,
                                gatewayWarmupAccount: { alias in
                                    warmupAccount?.alias == alias ? warmupAccount : nil
                                },
                                quotaHubBridge: quotaHubBridge)
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let port = await proxy.port()
        let address = try XCTUnwrap(port)
        XCTAssertFalse([58432, 8317, URL(string: DispatcherUpstream.defaultBaseURL)!.port!].contains(address))
        return ("http://127.0.0.1:\(address)", proxy, routingLogURL, diagnosticsLogURL)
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
            case "completed-trailing":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream; charset=utf-8", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.created\ndata: {\"type\":\"response.created\"}\n\n"))))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"))))
                for await _ in hold.stream {}
                try await outbound.write(.body(.byteBuffer(.init(string: "\n"))))
            case "completed-huge-split":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response."))))
                try await outbound.write(.body(.byteBuffer(.init(string: "completed\r\ndata: {\"type\":\"response.completed\",\"blob\":\""))))
                let chunk = String(repeating: "A", count: 32_768)
                for _ in 0..<5 {
                    try await outbound.write(.body(.byteBuffer(.init(string: chunk))))
                }
                try await outbound.write(.body(.byteBuffer(.init(string: "\"}\r"))))
                try await outbound.write(.body(.byteBuffer(.init(string: "\n\r\n"))))
                for await _ in hold.stream {}
                try await outbound.write(.body(.byteBuffer(.init(string: "\n"))))
            case "chat-done-hold":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"))))
                try await outbound.write(.body(.byteBuffer(.init(string: "data: [DONE]\n\n"))))
                for await _ in hold.stream {}
                try await outbound.write(.body(.byteBuffer(.init(string: "\n"))))
            case "mid-stream-cancel":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.created\ndata: {\"type\":\"response.created\"}\n\n"))))
                cancellationProbe?.received.fulfill()
                try await channel.closeFuture.get()
                cancellationProbe?.closed.fulfill()
                return
            case "failed-hold":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.failed\ndata: {\"type\":\"response.failed\"}\n\n"))))
                for await _ in hold.stream {}
            case "delta-spoof-hold":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"type\\\":\\\"response.completed\\\"}\"}\n\n"))))
                for await _ in hold.stream {}
            case "completed-then-upstream-drop":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n"))))
                try await Task.sleep(for: .milliseconds(50))
                try? await channel.close()
                return
            case "compressed-sse-hold":
                let headers: HTTPHeaders = [
                    "Content-Type": "text/event-stream",
                    "Content-Encoding": "gzip",
                    "Transfer-Encoding": "chunked",
                ]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n"))))
                for await _ in hold.stream {}
            case "non-sse-completed-hold":
                let headers: HTTPHeaders = ["Content-Type": "application/json", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n"))))
                for await _ in hold.stream {}
            case "error-500-sse-hold":
                let headers: HTTPHeaders = ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]
                try await outbound.write(.head(.init(version: .http1_1, status: .internalServerError, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(string: "event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n"))))
                for await _ in hold.stream {}
            default:
                let alpha = head.uri == "/codex/responses"
                let data = head.method == .GET ? Self.catalog : Self.payload
                let forcedStatus = head.headers.first(name: "X-Test-Status")
                    .flatMap(Int.init)
                    .map { HTTPResponseStatus(statusCode: $0) }
                let status = forcedStatus ?? (head.method == .GET || alpha ? .ok : .unprocessableEntity)
                let headers: HTTPHeaders = ["Content-Type": "application/json", "Content-Length": String(data.count),
                                            "X-Gateway-Probe": "preserved"]
                try await outbound.write(.head(.init(version: .http1_1, status: status, headers: headers)))
                try await outbound.write(.body(.byteBuffer(.init(data: data))))
            }
            try await outbound.write(.end(nil))
        } catch {}
    }
}

private actor GatewayServedSink: ProxyEventSink {
    struct Observation: Equatable, Sendable {
        let eventAlias: String?
        let runID: String?
        let activityAlias: String?
        let servedCount: Int
        let hasActivityTimestamp: Bool
    }

    private weak var server: ProxyServer?
    private var observations: [Observation] = []

    func attach(_ server: ProxyServer) {
        self.server = server
    }

    func handle(_ event: ProxyEvent) async {
        guard event.kind == .served else { return }
        let activity = await server?.activity()
        observations.append(Observation(
            eventAlias: event.from,
            runID: event.runID,
            activityAlias: activity?.lastAlias,
            servedCount: activity?.servedCount ?? -1,
            hasActivityTimestamp: activity?.lastAt != nil
        ))
    }

    func recorded() -> [Observation] { observations }
}

private actor GatewayRouteGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
