import CryptoKit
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
            XCTAssertNil(account.priority)
            XCTAssertNil(account.weight)
            XCTAssertNil(account.status)
            XCTAssertNil(account.statusMessage)
            XCTAssertTrue(account.modelQuotas.isEmpty)
        }
    }

    func testDecodesPriorityWeightStatusAndSanitizesStatusMessage() async throws {
        let overlongMessage = String(repeating: "m", count: 220)
        let overlongStatus = String(repeating: "s", count: 49)
        let splitKey = Self.key.prefix(10) + "\n" + Self.key.dropFirst(10)
        let body = """
        {"files":[
          {"id":"valid-1","type":"codex","email":"valid@example.test","priority":0,"weight":1,"status":"active","status_message":""},
          {"id":"valid-2","type":"claude","priority":7,"weight":1000000,"status":"error","status_message":"quota exceeded\\r\\nretry in 5m\\n"},
          {"id":"overlong-msg","type":"codex","priority":2,"weight":42,"status":"disabled","status_message":"\(overlongMessage)"},
          {"id":"invalid-bounds","type":"antigravity","priority":-1,"weight":0,"status":"\(overlongStatus)","status_message":"contains \(Self.key) secret"},
          {"id":"invalid-controls","type":"codex","weight":1000001,"status":"active\\n","status_message":"escape\\u001bcode"},
          {"id":"split-secret","type":"codex","status":"\(Self.key)","status_message":"\(splitKey)"}
        ]}
        """
        try await withStub([Self.credentials: .ok(body)]) { endpoint in
            let snapshot = try await Self.client(endpoint).snapshot()
            XCTAssertEqual(snapshot.status, .reachable)
            XCTAssertEqual(snapshot.accounts.count, 6)

            XCTAssertEqual(snapshot.accounts[0].priority, 0)
            XCTAssertEqual(snapshot.accounts[0].weight, 1)
            XCTAssertEqual(snapshot.accounts[0].status, "active")
            XCTAssertNil(snapshot.accounts[0].statusMessage)

            XCTAssertEqual(snapshot.accounts[1].priority, 7)
            XCTAssertEqual(snapshot.accounts[1].weight, 1_000_000)
            XCTAssertEqual(snapshot.accounts[1].status, "error")
            XCTAssertEqual(snapshot.accounts[1].statusMessage, "quota exceeded retry in 5m")

            XCTAssertEqual(snapshot.accounts[2].priority, 2)
            XCTAssertEqual(snapshot.accounts[2].weight, 42)
            XCTAssertEqual(snapshot.accounts[2].status, "disabled")
            let capped = try XCTUnwrap(snapshot.accounts[2].statusMessage)
            XCTAssertLessThanOrEqual(capped.utf8.count, 160)
            XCTAssertEqual(capped.utf8.count, 160)

            XCTAssertNil(snapshot.accounts[3].priority)
            XCTAssertNil(snapshot.accounts[3].weight)
            XCTAssertNil(snapshot.accounts[3].status)
            XCTAssertNil(snapshot.accounts[3].statusMessage)

            XCTAssertNil(snapshot.accounts[4].weight)
            XCTAssertNil(snapshot.accounts[4].status)
            XCTAssertNil(snapshot.accounts[4].statusMessage)

            XCTAssertNil(snapshot.accounts[5].status)
            XCTAssertNil(snapshot.accounts[5].statusMessage)
            XCTAssertFalse(String(reflecting: snapshot).contains(Self.key))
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

    func testEmbeddedMonitoringRejectsMissingAndWrongProofBeforeSendingManagementRequest() async throws {
        for proof in [nil, String(repeating: "0", count: 64)] {
            let requests = ProbeRequests()
            let secret = String(repeating: "ab", count: 32)
            try await withStub([:], respond: { request, body in
                requests.record(request, body: body)
                return StubResponse(status: .ok, body: #"{"files":[]}"#, proof: proof,
                                    challenge: String(repeating: "cd", count: 32))
            }) { endpoint in
                let client = try CLIProxyAPIClient(configuration: .init(endpoint: endpoint), managementKey: Self.key,
                                                   embeddedInstanceSecret: secret)
                let snapshot = await client.snapshot(includeLatestRelease: true)
                XCTAssertEqual(snapshot.status, .unreachable)
                XCTAssertEqual(requests.paths, ["/healthz"])
                XCTAssertEqual(requests.authorizationPresent, [false])
                XCTAssertEqual(requests.managementKeyPresent, [false])
                XCTAssertTrue(requests.signatures.isEmpty)
                XCTAssertFalse(String(reflecting: snapshot).contains(Self.key))
                XCTAssertFalse(String(reflecting: client).contains(secret))
            }
        }
    }

    func testEmbeddedMonitoringRejectsMissingAndMalformedChallengeAfterValidProof() async throws {
        for challenge in [nil, "invalid"] {
            let requests = ProbeRequests()
            let secret = String(repeating: "ab", count: 32)
            let key = SymmetricKey(data: [UInt8](repeating: 0xab, count: 32))
            try await withStub([:], respond: { request, body in
                requests.record(request, body: body)
                guard let nonce = requests.nonces.last else { return nil }
                let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
                return StubResponse(status: .ok, body: "{}", proof: mac.map { String(format: "%02x", $0) }.joined(),
                                    challenge: challenge)
            }) { endpoint in
                let client = try CLIProxyAPIClient(configuration: .init(endpoint: endpoint), managementKey: Self.key,
                                                   embeddedInstanceSecret: secret)
                let snapshot = await client.snapshot()
                XCTAssertEqual(snapshot.status, .unreachable)
                XCTAssertEqual(requests.paths, ["/healthz"])
            }
        }
    }

    func testEmbeddedMonitoringRequiresFreshProofBeforeEveryManagementRequest() async throws {
        for replay in [false, true] {
            let requests = ProbeRequests()
            let secret = String(repeating: "ab", count: 32)
            let key = SymmetricKey(data: [UInt8](repeating: 0xab, count: 32))
            let challenges = [String(repeating: "cd", count: 32), String(repeating: "ef", count: 32)]
            try await withStub([
                Self.credentials: .ok(#"{"files":[]}"#),
                Self.latest: .ok(#"{"latest-version":"v8.1.8"}"#),
            ], requireAuthorization: false, respond: { request, body in
                requests.record(request, body: body)
                guard let nonce = requests.nonces.last,
                      URLComponents(string: request.uri)?.path == "/healthz",
                      let challenge = challenges.dropFirst(requests.nonces.count - 1).first else { return nil }
                let mac = HMAC<SHA256>.authenticationCode(
                    for: Data((replay ? requests.nonces.first ?? nonce : nonce).utf8), using: key
                )
                return StubResponse(status: .ok, body: "{}", proof: mac.map { String(format: "%02x", $0) }.joined(),
                                    challenge: challenge)
            }) { endpoint in
                let client = try CLIProxyAPIClient(configuration: .init(endpoint: endpoint), managementKey: Self.key,
                                                   embeddedInstanceSecret: secret)
                let snapshot = await client.snapshot(includeLatestRelease: true)
                XCTAssertEqual(snapshot.status, .reachable)
                XCTAssertEqual(snapshot.latestVersion, replay ? nil : "v8.1.8")
                XCTAssertEqual(requests.paths, ["/healthz", Self.credentials, "/healthz"] + (replay ? [] : [Self.latest]))
                XCTAssertFalse(requests.authorizationPresent.contains(true))
                XCTAssertFalse(requests.managementKeyPresent.contains(true))
                let targets = [Self.credentials] + (replay ? [] : [Self.latest])
                XCTAssertEqual(requests.challenges, Array(challenges.prefix(targets.count)))
                XCTAssertEqual(requests.signatures, zip(challenges, targets).map { challenge, target in
                    CLIProxyAPIClient.managementSignature(key: Self.key, challenge: challenge,
                                                          method: "GET", target: target, body: Data())
                })
                XCTAssertEqual(Set(requests.nonces).count, 2)
                XCTAssertTrue(requests.nonces.allSatisfy { GatewaySecret.decodeHex($0) != nil })
            }
        }
    }

    func testGivenEmbeddedAccountActionsWhenSentThenEveryRequestSignsTheReceivedBytes() async throws {
        let requests = ProbeRequests()
        let secret = String(repeating: "ab", count: 32)
        let proofKey = SymmetricKey(data: [UInt8](repeating: 0xab, count: 32))
        let prefix = "/v8/management/"
        let routes = [
            ("GET", "credentials", #"{"files":[{"type":"codex","name":"synthetic+account.json","source":"file"}]}"#),
            ("GET", "plugins", #"{"plugins":[{"effective_enabled":true,"supports_oauth":true,"oauth_provider":"fixture"}]}"#),
            ("POST", "oauth/auth-url", #"{"status":"ok","url":"https://provider.example.test/","state":"fixture"}"#),
            ("GET", "oauth/status?state=fixture", #"{"status":"wait"}"#),
            ("DELETE", "oauth/session?state=fixture", #"{"status":"ok","cancelled":true}"#),
            ("PATCH", "credentials/status", #"{"status":"ok","disabled":true}"#),
            ("POST", "credentials/refresh", #"{"ok":true}"#),
            ("DELETE", "credentials?name=synthetic%2Baccount.json", #"{"status":"ok"}"#),
        ]
        try await withStub([:], requireAuthorization: false, respond: { request, body in
            requests.record(request, body: body)
            if let url = URLComponents(string: request.uri), url.path == "/healthz",
               let nonce = url.queryItems?.first(where: { $0.name == "nonce" })?.value {
                let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: proofKey)
                return StubResponse(status: .ok, body: "{}", proof: mac.map { String(format: "%02x", $0) }.joined(),
                                    challenge: nonce)
            }
            return routes.first { $0.0 == request.method.rawValue && prefix + $0.1 == request.uri }.map { .ok($0.2) }
        }) { endpoint in
            let client = try CLIProxyAPIClient(configuration: .init(endpoint: endpoint), managementKey: Self.key,
                                               embeddedInstanceSecret: secret)
            let snapshot = await client.snapshot(includePlugins: true)
            XCTAssertEqual(snapshot.status, .reachable)
            XCTAssertEqual(snapshot.pluginOAuthProviders.map(\.id), ["fixture"])
            let account = try XCTUnwrap(snapshot.accounts.only)
            let provider = try XCTUnwrap(GatewayOAuthProvider.builtIn.first { $0.id == "codex" })
            let management = try client.accountManagement()
            let session = try await management.startOAuth(provider)
            let status = try await management.status(session)
            XCTAssertEqual(status, "wait")
            let cancelled = try await management.cancelOAuth(session)
            XCTAssertTrue(cancelled)
            try await management.setDisabled(true, for: account)
            try await management.refresh(account)
            try await management.remove(account)
        }

        let received = requests.managementRequests
        XCTAssertEqual(received.map(\.method), routes.map { $0.0 })
        XCTAssertEqual(received.map(\.target), routes.map { prefix + $0.1 })
        XCTAssertEqual(requests.paths, routes.flatMap { ["/healthz", prefix + String($0.1.prefix { $0 != "?" })] })
        XCTAssertFalse(requests.authorizationPresent.contains(true))
        XCTAssertFalse(requests.managementKeyPresent.contains(true))
        XCTAssertEqual(Set(requests.nonces).count, routes.count)
        XCTAssertEqual(requests.challenges, requests.nonces)
        XCTAssertEqual(requests.signatures, zip(requests.challenges, received).map { challenge, request in
            CLIProxyAPIClient.managementSignature(key: Self.key, challenge: challenge, method: request.method,
                                                  target: request.target, body: request.body)
        })
        let patch = try XCTUnwrap(received.first { $0.method == "PATCH" })
        XCTAssertEqual(try Self.json(patch.body)["disabled"] as? Bool, true)
        let deletes = received.filter { $0.method == "DELETE" }
        XCTAssertEqual(deletes.map(\.body), [Data(), Data()])
    }

    func testManagementSignatureMatchesGoVector() {
        let signature = CLIProxyAPIClient.managementSignature(
            key: String(repeating: "ab", count: 32), challenge: String(repeating: "cd", count: 32),
            method: "PATCH", target: "/v8/management/credentials/status?name=a%2Fb&flag=1",
            body: Data(#"{"disabled":true}"#.utf8)
        )
        XCTAssertEqual(signature, "9ca6f33616556f3f786e85f1d206e994f52127b1f2766eb33aede2ed0fe01105")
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
        _ responses: [String: StubResponse], requireAuthorization: Bool = true,
        respond: (@Sendable (HTTPRequestHead, Data) -> StubResponse?)? = nil, run: (String) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { child in
                child.pipeline.configureHTTPServerPipeline().flatMap {
                    child.pipeline.addHandler(StubHandler(responses: responses, key: requireAuthorization ? Self.key : nil,
                                                          respond: respond))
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
    var proof: String?
    var challenge: String?

    static func ok(_ body: String) -> Self { Self(status: .ok, body: body) }
}

// Each stub handler and its pending request belong to one channel's event loop.
private final class StubHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let responses: [String: StubResponse]
    private let key: String?
    private let respond: (@Sendable (HTTPRequestHead, Data) -> StubResponse?)?
    private var request: HTTPRequestHead?
    private var body = Data()

    init(responses: [String: StubResponse], key: String?, respond: (@Sendable (HTTPRequestHead, Data) -> StubResponse?)?) {
        self.responses = responses
        self.key = key
        self.respond = respond
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let request):
            self.request = request
            body = Data()
        case .body(let buffer):
            body.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let request else { return }
            sendResponse(to: request, body: body, context: context)
            self.request = nil
        }
    }

    private func sendResponse(to request: HTTPRequestHead, body: Data, context: ChannelHandlerContext) {
        let response: StubResponse
        let authorized = key.map { request.headers.first(name: "Authorization") == "Bearer \($0)" } ?? true
        if let custom = respond?(request, body) {
            response = custom
        } else if request.method != .GET || !authorized {
            response = StubResponse(status: .badRequest, body: "")
        } else {
            response = responses[request.uri] ?? StubResponse(status: .notFound, body: "")
        }
        var headers = HTTPHeaders([
            ("Content-Type", "application/json"), ("Content-Length", String(response.body.utf8.count)),
            ("X-CPA-VERSION", "8.0.4"), ("Connection", "close"),
        ])
        if let location = response.location { headers.add(name: "Location", value: location) }
        if let proof = response.proof { headers.add(name: "X-CodexSwap-Gateway-Proof", value: proof) }
        if let challenge = response.challenge { headers.add(name: "X-CodexSwap-Challenge", value: challenge) }
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: response.body)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

private final class ProbeRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(path: String, nonce: String?, head: HTTPRequestHead, body: Data)] = []

    var paths: [String] { lock.withLock { requests.map { $0.path } } }
    var nonces: [String] { lock.withLock { requests.compactMap { $0.nonce } } }
    var authorizationPresent: [Bool] { lock.withLock { requests.map { $0.head.headers.contains(name: "Authorization") } } }
    var managementKeyPresent: [Bool] { lock.withLock { requests.map { $0.head.headers.contains(name: "X-Management-Key") } } }
    var challenges: [String] { lock.withLock { requests.compactMap { $0.head.headers.first(name: "X-CodexSwap-Challenge") } } }
    var signatures: [String] { lock.withLock { requests.compactMap { $0.head.headers.first(name: "X-CodexSwap-Signature") } } }
    var managementRequests: [(method: String, target: String, body: Data)] {
        lock.withLock { requests.filter { $0.path != "/healthz" }.map { ($0.head.method.rawValue, $0.head.uri, $0.body) } }
    }

    func record(_ request: HTTPRequestHead, body: Data) {
        guard let url = URLComponents(string: request.uri) else { return }
        let nonce = url.queryItems?.first(where: { $0.name == "nonce" })?.value
        lock.withLock { requests.append((url.path, nonce, request, body)) }
    }
}
