import Foundation
import NIO
import NIOHTTP1
import XCTest
@testable import SwapKit

final class GatewayTests: XCTestCase {
    private static let key = "synthetic-gateway-management-fixture"
    private static let credentials = "/v8/management/credentials"
    private static let latest = "/v8/management/server/latest-version"

    func testDecodesProviderCredentialsAndPassiveQuotaObservations() async throws {
        let body = """
        {"observed_at":"2026-11-30T00:00:00Z","files":[
          {"id":"codex-fixture","type":"codex","email":"codex@example.test","disabled":false,"success":17,"failed":2,
           "recent_requests":[{"time":"2026-11-30T00:00:00Z","success":3,"failed":1}],
           "quota":{"observed_at":"2026-11-30T00:00:00.123456789Z","signals":{
             "x-codex-primary-used-percent":"37.5","x-codex-secondary-used-percent":"14","future_signal":"ignored"}},
           "model_quotas":{"gpt-fixture":{"observed_at":"2026-11-30T00:00:00Z","signals":{"x-codex-primary-used-percent":"21"}}},
           "account":"synthetic-upstream-key-must-not-be-projected","future_object":{"a":true}},
          {"provider":"claude","email":"claude@example.test","disabled":true,"success":1,
           "quota":{"signals":{"anthropic-ratelimit-unified-5h-utilization":"0.40"}}},
          {"provider":"antigravity","email":"anti@example.test","disabled":false}
        ]}
        """
        try await withStub([Self.credentials: .ok(body), Self.latest: .ok(#"{"latest-version":"v8.1.8"}"#)]) { endpoint in
            let snapshot = try await Self.client(endpoint).snapshot(includeLatestRelease: true)
            XCTAssertEqual(snapshot.status, .reachable)
            XCTAssertEqual(snapshot.version, "8.0.4")
            XCTAssertEqual(snapshot.latestVersion, "v8.1.8")
            XCTAssertEqual(snapshot.accounts.map(\.provider), ["codex", "claude", "antigravity"])
            let codex = try XCTUnwrap(snapshot.accounts.first)
            XCTAssertEqual(codex.email, "codex@example.test")
            XCTAssertEqual(codex.disabled, false)
            XCTAssertEqual(codex.success, 17)
            XCTAssertEqual(codex.failed, 2)
            XCTAssertEqual(codex.recentRequests.first?.success, 3)
            XCTAssertEqual(codex.quota?.usedPercentByWindow, ["primary": 37.5, "secondary": 14])
            XCTAssertNotNil(codex.quota?.observedAt)
            XCTAssertEqual(codex.modelQuotas["gpt-fixture"]?.usedPercentByWindow["primary"], 21)
            XCTAssertEqual(snapshot.accounts.dropFirst().first?.quota?.usedPercentByWindow["5h"], 40)
            XCTAssertNil(snapshot.accounts.last?.quota)
            XCTAssertFalse(String(reflecting: snapshot).contains("synthetic-upstream-key"))
        }
    }

    func testMissingAndMalformedOptionalFieldsRemainUnknown() async throws {
        let body = #"{"files":[null,1,{"type":"antigravity","failed":-1,"disabled":"unknown","quota":false}]}"#
        try await withStub([Self.credentials: .ok(body)]) { endpoint in
            let snapshot = try await Self.client(endpoint).snapshot()
            let account = try XCTUnwrap(snapshot.accounts.only)
            XCTAssertEqual(account.provider, "antigravity")
            XCTAssertNil(account.email)
            XCTAssertNil(account.disabled)
            XCTAssertNil(account.failed)
            XCTAssertNil(account.quota)
            XCTAssertTrue(account.modelQuotas.isEmpty)
        }
    }

    func testUnauthorizedBodyAndErrorStringsKeepManagementKeyPrivate() async throws {
        try await withStub([Self.credentials: StubResponse(status: .unauthorized, body: Self.key)]) { endpoint in
            let client = try Self.client(endpoint)
            let snapshot = await client.snapshot()
            XCTAssertEqual(snapshot.status, .managementKeyRejected)
            XCTAssertEqual(snapshot.status.message, "Management key rejected")
            let command = try AgentCLIParser.parse(["agent", "gateway", "status", "--json"])
            let output = GatewayAgentCLI.result(for: command, snapshot: snapshot)
            let text = [
                String(reflecting: client), String(reflecting: snapshot),
                String(decoding: output.encoded, as: UTF8.self),
            ] + [GatewayError.managementKeyRejected, .invalidManagementKey, .unavailable].map(\.localizedDescription)
            XCTAssertFalse(text.joined().contains(Self.key))
        }
    }

    func testRefusedConnectionIsUnreachable() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bound = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(bound.localAddress?.port)
        try await bound.close()
        try await group.shutdownGracefully()
        let snapshot = try await Self.client("http://127.0.0.1:\(port)").snapshot()
        XCTAssertEqual(snapshot.status, .unreachable)
    }

    func testOptionalLatestRelease404KeepsCredentialSnapshotReachable() async throws {
        try await withStub([Self.credentials: .ok(#"{"files":[]}"#)]) { endpoint in
            let snapshot = try await Self.client(endpoint).snapshot(includeLatestRelease: true)
            XCTAssertEqual(snapshot, GatewaySnapshot(status: .reachable, version: "8.0.4"))
        }
    }

    func testRedirectDoesNotSendManagementKeyToAnotherOrigin() async throws {
        // Accept requests even if Foundation strips the header on redirect.
        try await withStub([Self.credentials: .ok(#"{"files":[]}"#)], requireAuthorization: false) { destination in
            let redirect = StubResponse(status: .temporaryRedirect, body: "", location: destination + Self.credentials)
            try await self.withStub([Self.credentials: redirect]) { endpoint in
                let snapshot = try await Self.client(endpoint).snapshot()
                XCTAssertEqual(snapshot.status, .unreachable)
            }
        }
    }

    func testRemoteEndpointRequiresExplicitHTTPSAndRejectsEmbeddedSecrets() throws {
        XCTAssertThrowsError(try GatewayConfiguration(endpoint: "http://gateway.example.test", allowsRemote: true).validatedEndpoint())
        XCTAssertThrowsError(try GatewayConfiguration(endpoint: "https://gateway.example.test").validatedEndpoint())
        XCTAssertThrowsError(try GatewayConfiguration(endpoint: "https://owner:key@gateway.example.test", allowsRemote: true).validatedEndpoint())
        XCTAssertThrowsError(try GatewayConfiguration(endpoint: "http://127.0.0.1:8317/?key=example").validatedEndpoint())
        XCTAssertEqual(try GatewayConfiguration(endpoint: "https://GATEWAY.example.test:443/", allowsRemote: true)
            .validatedEndpoint().absoluteString, "https://gateway.example.test")
        XCTAssertEqual(try GatewayConfiguration(endpoint: "http://[::1]:8317").validatedEndpoint().absoluteString, "http://[::1]:8317")
        XCTAssertEqual(try GatewayConfiguration().validatedEndpoint().absoluteString, GatewayConfiguration.defaultEndpoint)
    }

    func testPollBacksOffAcrossFailuresAndRestoresIntervalOnRecovery() {
        var schedule = GatewayPollSchedule(interval: 30)
        XCTAssertEqual(schedule.nextDelay(after: .reachable), .seconds(30))
        XCTAssertEqual(schedule.nextDelay(after: .unreachable), .seconds(60))
        XCTAssertEqual(schedule.nextDelay(after: .unreachable), .seconds(120))
        XCTAssertEqual(schedule.nextDelay(after: .unreachable), .seconds(240))
        XCTAssertEqual(schedule.nextDelay(after: .unreachable), .seconds(300))
        XCTAssertEqual(schedule.nextDelay(after: .managementKeyRejected), .seconds(300))
        XCTAssertEqual(schedule.nextDelay(after: .reachable), .seconds(30))
        XCTAssertEqual(schedule.nextDelay(after: .unreachable), .seconds(60))
    }

    func testGatewayAgentJSONV1UsesExplicitNullsAndOmitsPrivateFields() throws {
        let status = try AgentCLIParser.parse(["agent", "gateway", "status", "--json"])
        let accounts = try AgentCLIParser.parse(["agent", "gateway", "accounts", "--json"])
        let missing = GatewayAgentCLI.result(for: status, snapshot: GatewaySnapshot(status: .notConfigured))
        let statusJSON = try Self.json(missing.encoded)
        XCTAssertEqual(Set(statusJSON.keys), ["schemaVersion", "command", "ok", "data", "warnings", "error"])
        XCTAssertEqual(statusJSON["schemaVersion"] as? Int, 1)
        XCTAssertEqual(statusJSON["command"] as? String, "agent gateway status")
        XCTAssertEqual(missing.envelope.data, .object([
            "state": .string("notConfigured"), "version": .null, "latestVersion": .null, "accountCount": .null,
        ]))
        let account = GatewayAccount(id: "opaque", provider: "codex", email: "private@example.test", disabled: false)
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.0.4", accounts: [account])
        let report = GatewayAgentCLI.result(for: accounts, snapshot: snapshot)
        let reportJSON = try Self.json(report.encoded)
        let data = try XCTUnwrap(reportJSON["data"] as? [String: Any])
        let row = try XCTUnwrap((data["accounts"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(row.keys), ["id", "provider", "disabled", "success", "failed", "recentRequests", "quota", "modelQuotas"])
        XCTAssertEqual(Set(data.keys), ["state", "version", "accounts"])
        XCTAssertEqual(reportJSON["command"] as? String, "agent gateway accounts")
        XCTAssertFalse(String(decoding: report.encoded, as: UTF8.self).contains("private@example.test"))
        let unreachable = GatewayAgentCLI.result(for: accounts, snapshot: GatewaySnapshot(status: .unreachable))
        XCTAssertEqual(unreachable.envelope.data, .object(["state": .string("unreachable"), "version": .null, "accounts": .null]))
    }

    func testIsolatedInstalledCLIProxyAPI() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment["GATEWAY_FIXTURE_ENDPOINT"],
              let key = environment["GATEWAY_FIXTURE_KEY"] else {
            throw XCTSkip("Start the isolated v8 fixture to run this integration check.")
        }
        let configuration = GatewayConfiguration(endpoint: endpoint)
        let url = try configuration.validatedEndpoint()
        guard url.host == "127.0.0.1", let port = url.port, port >= 1024, ![8317, 58432].contains(port) else {
            XCTFail("Refusing to use a shared gateway endpoint.")
            return
        }
        let snapshot = try await CLIProxyAPIClient(configuration: configuration, managementKey: key).snapshot()
        XCTAssertEqual(snapshot.status, .reachable)
        XCTAssertEqual(snapshot.version, "8.0.4")
        XCTAssertEqual(snapshot.accounts.count, 0)
    }

    private static func client(_ endpoint: String) throws -> CLIProxyAPIClient {
        try CLIProxyAPIClient(configuration: GatewayConfiguration(endpoint: endpoint), managementKey: key)
    }

    private static func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func withStub(
        _ responses: [String: StubResponse], requireAuthorization: Bool = true, run: (String) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { child in
                child.pipeline.configureHTTPServerPipeline().flatMap {
                    child.pipeline.addHandler(StubHandler(responses: responses, key: requireAuthorization ? Self.key : nil))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        do {
            let port = try XCTUnwrap(listener.localAddress?.port)
            try await run("http://127.0.0.1:\(port)")
        } catch {
            try? await listener.close()
            try? await group.shutdownGracefully()
            throw error
        }
        try await listener.close()
        try await group.shutdownGracefully()
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private struct StubResponse: Sendable {
    let status: HTTPResponseStatus
    let body: String
    var location: String?

    static func ok(_ body: String) -> Self { Self(status: .ok, body: body) }
}

private final class StubHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let responses: [String: StubResponse]
    private let key: String?

    init(responses: [String: StubResponse], key: String?) {
        self.responses = responses
        self.key = key
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let request) = unwrapInboundIn(data) else { return }
        let response: StubResponse
        let authorized = key.map { request.headers.first(name: "Authorization") == "Bearer \($0)" } ?? true
        if request.method != .GET || !authorized {
            response = StubResponse(status: .badRequest, body: "")
        } else {
            response = responses[request.uri] ?? StubResponse(status: .notFound, body: "")
        }
        var headers = HTTPHeaders([
            ("Content-Type", "application/json"), ("Content-Length", String(response.body.utf8.count)),
            ("X-CPA-VERSION", "8.0.4"), ("Connection", "close"),
        ])
        if let location = response.location { headers.add(name: "Location", value: location) }
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: response.body)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
