import CryptoKit
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import SwapKit

@MainActor
final class GatewayAccountManagementTests: XCTestCase {
    func testGivenBuiltInProviderWhenStartingOAuthThenPostsProviderAndPresentsCorrectFlow() async throws {
        let browser = Set(["codex", "claude", "antigravity", "devin"])
        XCTAssertEqual(Set(GatewayOAuthProvider.builtIn.map(\.id)),
                       browser.union(["kimi", "kimi-ai", "xai", "copilot", "meta"]))
        for provider in GatewayOAuthProvider.builtIn {
            let isBrowser = browser.contains(provider.id)
            let result = isBrowser
                ? #"{"status":"ok","state":"test-state","url":"https://oauth.example.test/signin"}"#
                : #"{"status":"ok","state":"test-state","url":"https://oauth.example.test/device","flow":"device","user_code":"ABC-DEF","expires_in":60}"#
            let wire = Wire([result])
            let session = try await wire.management.startOAuth(provider)
            XCTAssertEqual(session.presentation, isBrowser ? .browser : .device(code: "ABC-DEF"))
            XCTAssertEqual(session.url.host(), "oauth.example.test")
            let requests = await wire.calls
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "oauth/auth-url")
            XCTAssertEqual(request.query, [:])
            let json = try dictionary(request.body)
            XCTAssertEqual(Set(json.keys), ["provider", "is_webui"])
            XCTAssertEqual(json["provider"] as? String, provider.id)
            XCTAssertEqual(json["is_webui"] as? Bool, false)
        }
    }

    func testGivenInstalledPluginsWhenDiscoveringProvidersThenOnlyEnabledOAuthRegistrationsAreShown() {
        let body = Data(#"{"plugins":[{"effective_enabled":true,"supports_oauth":true,"oauth_provider":"first","oauth_providers":["second","codex","synthetic-key"]},{"effective_enabled":false,"supports_oauth":true,"oauth_provider":"disabled"},{"effective_enabled":true,"supports_oauth":false,"oauth_provider":"non-auth"}]}"#.utf8)
        XCTAssertEqual(GatewayOAuthProvider.installed(in: body, excluding: "synthetic-key").map(\.id), ["first", "second"])
    }

    func testGivenPendingSessionWhenStatusBecomesOKThenPollingCompletes() async throws {
        let wire = Wire([#"{"status":"wait"}"#, #"{"status":"ok"}"#])
        try await wire.management.waitForOAuth(session(), deadline: .now + .seconds(1), interval: .milliseconds(5))
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.method), ["GET", "GET"])
        XCTAssertEqual(calls.map(\.path), ["oauth/status", "oauth/status"])
        XCTAssertEqual(calls.map(\.query), [["state": "test-state"], ["state": "test-state"]])
    }

    func testGivenFailedSessionWhenPollingThenErrorIsSanitizedAndSessionIsCancelled() async {
        let secret = "synthetic-refresh-secret"
        let wire = Wire([#"{"status":"error","error":"\#(secret)"}"#, #"{"status":"ok","cancelled":true}"#])
        do {
            try await wire.management.waitForOAuth(session())
            XCTFail("Expected sign-in failure")
        } catch {
            XCTAssertEqual(error as? GatewayError, .oauthFailed)
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.path), ["oauth/status", "oauth/session"])
        XCTAssertEqual(calls.last?.method, "DELETE")
        XCTAssertEqual(calls.last?.query, ["state": "test-state"])
    }

    func testGivenPendingSessionWhenDeadlinePassesThenPollingTimesOutAndCancels() async {
        let wire = Wire([#"{"status":"wait"}"#, #"{"status":"ok","cancelled":true}"#])
        do {
            try await wire.management.waitForOAuth(session(), deadline: .now + .milliseconds(60), interval: .seconds(2))
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? GatewayError, .oauthTimedOut)
        }
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.method), ["GET", "DELETE"])
        XCTAssertEqual(calls.last?.query, ["state": "test-state"])
    }

    func testGivenPendingSessionWhenTaskIsCancelledThenPollingSendsDelete() async throws {
        let wire = Wire([#"{"status":"wait"}"#, #"{"status":"ok","cancelled":true}"#])
        let login = session()
        let task = Task { try await wire.management.waitForOAuth(login) }
        let deadline = ContinuousClock.now + .seconds(1)
        while await wire.calls.isEmpty && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.method), ["GET", "DELETE"])
        XCTAssertEqual(calls.last?.path, "oauth/session")
        XCTAssertEqual(calls.last?.query, ["state": "test-state"])
    }

    func testGivenFileBackedAccountWhenManagingThenEachRequestUsesItsSingleFileSelector() async throws {
        let wire = Wire([
            #"{"status":"ok","disabled":true}"#, #"{"status":"ok","disabled":false}"#,
            #"{"ok":true,"auth":{"access_token":"synthetic-should-not-be-projected"}}"#, #"{"status":"ok"}"#,
        ])
        let account = GatewayAccount(id: "fixture", provider: "codex", email: nil, disabled: nil, success: nil,
                                     failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
                                     credentialName: "codex-account+test.json", authIndex: "fixture-index")
        try await wire.management.setDisabled(true, for: account)
        try await wire.management.setDisabled(false, for: account)
        try await wire.management.refresh(account)
        try await wire.management.remove(account)
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.method), ["PATCH", "PATCH", "POST", "DELETE"])
        XCTAssertEqual(calls.map(\.path), ["credentials/status", "credentials/status", "credentials/refresh", "credentials"])
        for (index, call) in calls.prefix(3).enumerated() {
            let json = try dictionary(call.body)
            XCTAssertEqual(json["name"] as? String, "codex-account+test.json")
            XCTAssertEqual(json["auth_index"] as? String, "fixture-index")
            XCTAssertEqual(json["disabled"] as? Bool, index == 2 ? nil : index == 0)
            XCTAssertNil(json["all"])
        }
        XCTAssertEqual(calls.last?.query, ["name": "codex-account+test.json"])
        XCTAssertNil(calls.last?.body)
    }

    func testGivenFileBackedAccountWhenSettingWeightThenValidatesRangeAndPatchesFields() async throws {
        let wire = Wire([#"{"status":"ok"}"#, #"{"status":"ok"}"#, #"{"status":"ok"}"#])
        let account = GatewayAccount(id: "fixture", provider: "codex", email: nil, disabled: nil, success: nil,
                                     failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
                                     credentialName: "codex-account+test.json", authIndex: "fixture-index")
        for invalid in [0, -1, 1_000_001] {
            do {
                try await wire.management.setWeight(invalid, for: account)
                XCTFail("Expected invalidResponse for weight \(invalid)")
            } catch {
                XCTAssertEqual(error as? GatewayError, .invalidResponse)
            }
        }
        let callsAfterInvalid = await wire.calls
        XCTAssertTrue(callsAfterInvalid.isEmpty)

        let unmanaged = GatewayAccount(id: "unmanaged", provider: "codex")
        do {
            try await wire.management.setWeight(10, for: unmanaged)
            XCTFail("Expected accountNotFound for unmanaged account")
        } catch {
            XCTAssertEqual(error as? GatewayError, .accountNotFound)
        }

        for weight in [1, 50, 1_000_000] {
            try await wire.management.setWeight(weight, for: account)
        }
        let calls = await wire.calls
        XCTAssertEqual(calls.map(\.method), ["PATCH", "PATCH", "PATCH"])
        XCTAssertEqual(calls.map(\.path), ["credentials/fields", "credentials/fields", "credentials/fields"])
        for (call, expectedWeight) in zip(calls, [1, 50, 1_000_000]) {
            let json = try dictionary(call.body)
            XCTAssertEqual(Set(json.keys), ["name", "weight"])
            XCTAssertEqual(json["name"] as? String, "codex-account+test.json")
            XCTAssertEqual(json["weight"] as? Int, expectedWeight)
        }
    }

    func testGivenManagementErrorsWhenMappingThen401404And409UseFixedCopy() {
        for (status, expected) in [(401, GatewayError.managementKeyRejected), (404, .accountNotFound), (409, .accountConflict)] {
            XCTAssertThrowsError(try CLIProxyAPIClient.checkStatus(status, accountOperation: true)) {
                XCTAssertEqual($0 as? GatewayError, expected)
            }
        }
    }

    func testGivenAccountWhenVerifyingThenParsesSuccessAndSanitizesFailureResponses() async throws {
        let secret = "synthetic-management-key-secret"
        let account = GatewayAccount(
            id: "fixture", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex-account.json", authIndex: "idx-123"
        )
        XCTAssertTrue(account.hasAuthIndex)
        XCTAssertFalse(GatewayAccount(id: "no-idx", provider: "codex").hasAuthIndex)

        let overlongStage = String(repeating: "s", count: 81)
        let wire = Wire(
            statusResponses: [
                (200, #"{"status":"ok","verified":true,"recovery_stage":"inference_verified","renewal_state":"healthy","credential":{"quota_blocked":false}}"#),
                (200, #"{"status":"ok","verified":false,"recovery_stage":"\#(overlongStage)","renewal_state":"bad\nvalue"}"#),
                (429, #"{"status":"error","verified":false,"error":"raw upstream secret \#(secret)","recovery_stage":"quota_blocked","renewal_state":"\#(secret)","quota_blocked":true}"#),
                (502, #"{"status":"error","verified":false,"error":"upstream 502 raw trace","recovery_stage":"transient_error","renewal_state":"awaiting_first_renewal","quota_blocked":false}"#),
                (401, #"{"error":"invalid management signature or challenge"}"#),
                (404, #"{"error":"auth file not found"}"#),
                (200, #"{"status":"ok"}"#),
            ],
            redactedSecret: secret
        )

        let okResult = try await wire.management.verify(account)
        XCTAssertEqual(okResult, GatewayCredentialVerificationResult(
            verified: true, recoveryStage: "inference_verified", renewalState: "healthy", quotaBlocked: false
        ))

        let sanitizedFieldsResult = try await wire.management.verify(account)
        XCTAssertEqual(sanitizedFieldsResult, GatewayCredentialVerificationResult(
            verified: false, recoveryStage: nil, renewalState: nil, quotaBlocked: nil
        ))

        let quotaResult = try await wire.management.verify(account)
        XCTAssertEqual(quotaResult, GatewayCredentialVerificationResult(
            verified: false, recoveryStage: "quota_blocked", renewalState: nil, quotaBlocked: true
        ))
        XCTAssertFalse(String(reflecting: quotaResult).contains(secret))

        let badGatewayResult = try await wire.management.verify(account)
        XCTAssertEqual(badGatewayResult, GatewayCredentialVerificationResult(
            verified: false, recoveryStage: "transient_error", renewalState: "awaiting_first_renewal", quotaBlocked: false
        ))
        XCTAssertFalse(String(reflecting: badGatewayResult).contains("raw trace"))

        do {
            _ = try await wire.management.verify(account)
            XCTFail("Expected managementKeyRejected on 401 auth failure")
        } catch {
            XCTAssertEqual(error as? GatewayError, .managementKeyRejected)
        }

        do {
            _ = try await wire.management.verify(account)
            XCTFail("Expected accountNotFound on 404")
        } catch {
            XCTAssertEqual(error as? GatewayError, .accountNotFound)
        }

        do {
            _ = try await wire.management.verify(account)
            XCTFail("Expected invalidResponse when verified field is missing")
        } catch {
            XCTAssertEqual(error as? GatewayError, .invalidResponse)
        }

        let unmanaged = GatewayAccount(id: "unmanaged", provider: "codex")
        do {
            _ = try await wire.management.verify(unmanaged)
            XCTFail("Expected accountNotFound for unmanaged account")
        } catch {
            XCTAssertEqual(error as? GatewayError, .accountNotFound)
        }

        let calls = await wire.calls
        XCTAssertEqual(calls.count, 7)
        XCTAssertTrue(calls.allSatisfy { $0.method == "POST" && $0.path == "credentials/verify" })
        let firstBody = try dictionary(calls.first?.body)
        XCTAssertEqual(firstBody["name"] as? String, "codex-account.json")
        XCTAssertEqual(firstBody["auth_index"] as? String, "idx-123")
    }

    func testResetCooldownValidatesAuthIndexPostsSelectorAndChecksStatus() async throws {
        let missingIndex = GatewayAccount(
            id: "no-idx", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex.json", authIndex: nil
        )
        let emptyIndex = GatewayAccount(
            id: "empty-idx", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex.json", authIndex: ""
        )
        let valid = GatewayAccount(
            id: "valid", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex.json", authIndex: "auth-idx-9"
        )
        XCTAssertFalse(missingIndex.hasAuthIndex)
        XCTAssertFalse(emptyIndex.hasAuthIndex)
        XCTAssertTrue(valid.hasAuthIndex)

        let wire = Wire([#"{"status":"ok","auth_index":"auth-idx-9"}"#, #"{"status":"error"}"#, "not-json"])
        for invalid in [missingIndex, emptyIndex] {
            do {
                try await wire.management.resetCooldown(for: invalid)
                XCTFail("Expected accountNotFound")
            } catch {
                XCTAssertEqual(error as? GatewayError, .accountNotFound)
            }
        }
        let callsBeforeValid = await wire.calls
        XCTAssertTrue(callsBeforeValid.isEmpty)

        try await wire.management.resetCooldown(for: valid)
        for _ in 0..<2 {
            do {
                try await wire.management.resetCooldown(for: valid)
                XCTFail("Expected invalidResponse")
            } catch {
                XCTAssertEqual(error as? GatewayError, .invalidResponse)
            }
        }

        let calls = await wire.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.first?.method, "POST")
        XCTAssertEqual(calls.first?.path, "routing/cooldown/reset")
        let body = try dictionary(calls.first?.body)
        XCTAssertEqual(body["auth_index"] as? String, "auth-idx-9")
    }

    func testClearSessionAffinitySendsQueryItemsAndParsesRemovedCount() async throws {
        let withIndex = GatewayAccount(
            id: "a", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex+a.json", authIndex: "idx-a"
        )
        let withoutIndex = GatewayAccount(
            id: "b", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "codex-b.json", authIndex: nil
        )
        let authIndexOnly = GatewayAccount(
            id: "b2", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: nil, authIndex: "idx-only"
        )
        let unmanaged = GatewayAccount(id: "c", provider: "codex")
        let emptyAuthIndexOnly = GatewayAccount(
            id: "d", provider: "codex", email: nil, disabled: nil, success: nil,
            failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: nil, authIndex: ""
        )

        let wire = Wire([
            #"{"status":"ok","removed":4}"#,
            #"{"status":"ok"}"#,
            #"{"status":"ok","removed":2}"#,
            #"{"status":"ok","removed":-3}"#,
            #"{"status":"error"}"#,
            "{bad",
        ])

        let removedWithIndex = try await wire.management.clearSessionAffinity(for: withIndex)
        XCTAssertEqual(removedWithIndex, 4)
        let removedDefault = try await wire.management.clearSessionAffinity(for: withoutIndex)
        XCTAssertEqual(removedDefault, 0)
        let removedAuthIndexOnly = try await wire.management.clearSessionAffinity(for: authIndexOnly)
        XCTAssertEqual(removedAuthIndexOnly, 2)
        let removedClamped = try await wire.management.clearSessionAffinity(for: withIndex)
        XCTAssertEqual(removedClamped, 0)

        for missing in [unmanaged, emptyAuthIndexOnly] {
            do {
                _ = try await wire.management.clearSessionAffinity(for: missing)
                XCTFail("Expected accountNotFound")
            } catch {
                XCTAssertEqual(error as? GatewayError, .accountNotFound)
            }
        }

        for _ in 0..<2 {
            do {
                _ = try await wire.management.clearSessionAffinity(for: withIndex)
                XCTFail("Expected invalidResponse")
            } catch {
                XCTAssertEqual(error as? GatewayError, .invalidResponse)
            }
        }

        let calls = await wire.calls
        XCTAssertEqual(calls.count, 6)
        XCTAssertTrue(calls.allSatisfy { $0.method == "DELETE" && $0.path == "routing/session-affinity" && $0.body == nil })
        XCTAssertEqual(calls[0].query, ["name": "codex+a.json", "auth_index": "idx-a"])
        XCTAssertEqual(calls[1].query, ["name": "codex-b.json"])
        XCTAssertEqual(calls[2].query, ["auth_index": "idx-only"])
    }

    func testRefreshModelDefinitionsPostsAndValidatesOKFlag() async throws {
        let wire = Wire([#"{"ok":true,"status":"ok"}"#, #"{"ok":false,"error":"upstream failed"}"#, "bad-json"])
        try await wire.management.refreshModelDefinitions()

        do {
            try await wire.management.refreshModelDefinitions()
            XCTFail("Expected unavailable when ok is false")
        } catch {
            XCTAssertEqual(error as? GatewayError, .unavailable)
        }

        do {
            try await wire.management.refreshModelDefinitions()
            XCTFail("Expected invalidResponse on malformed JSON")
        } catch {
            XCTAssertEqual(error as? GatewayError, .invalidResponse)
        }

        let calls = await wire.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(calls.allSatisfy { $0.method == "POST" && $0.path == "models/refresh" && $0.query.isEmpty && $0.body == nil })
    }

    func testLoopbackCLIProxyAPIClientAccountManagementHandlesErrorBodiesPlusEncodingAndSecretRedaction() async throws {
        let managementKey = "synthetic-mgmt-key-987654321"
        let instanceSecret = String(repeating: "cd", count: 32)
        let stub = ManagementLoopbackStub(
            managementKey: managementKey,
            instanceSecret: instanceSecret,
            responses: [
                .init(
                    status: .tooManyRequests,
                    body: #"{"status":"error","verified":false,"recovery_stage":"quota_blocked","renewal_state":"\#(managementKey)","quota_blocked":true}"#
                ),
                .init(
                    status: .ok,
                    body: #"{"status":"ok","removed":3}"#
                ),
                .init(
                    status: .ok,
                    body: #"{"status":"ok"}"#
                ),
                .init(
                    status: .ok,
                    body: #"{"ok":true,"status":"ok"}"#
                ),
            ]
        )
        addTeardownBlock { await stub.stop() }
        let port = try await stub.start()

        let client = try CLIProxyAPIClient(
            configuration: GatewayConfiguration(endpoint: "http://127.0.0.1:\(port)"),
            managementKey: managementKey,
            embeddedInstanceSecret: instanceSecret
        )
        let management = try client.accountManagement()
        let account = GatewayAccount(
            id: "plus-account",
            provider: "codex",
            email: "dev+tag@example.test",
            disabled: false,
            success: nil,
            failed: nil,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "codex+plus@example.json",
            authIndex: "idx+plus"
        )

        // 1. verify parses non-200 error body (acceptingErrorBodies: true) and scrubs managementKey via redactedSecret.
        let verifyResult = try await management.verify(account)
        XCTAssertEqual(
            verifyResult,
            GatewayCredentialVerificationResult(
                verified: false,
                recoveryStage: "quota_blocked",
                renewalState: nil,
                quotaBlocked: true
            )
        )
        XCTAssertFalse(String(reflecting: verifyResult).contains(managementKey))

        // 2. clearSessionAffinity percent-encodes '+' as '%2B' in query string and signs the encoded target.
        let removed = try await management.clearSessionAffinity(for: account)
        XCTAssertEqual(removed, 3)

        // 3. resetCooldown and refreshModelDefinitions complete end-to-end with valid challenge signatures.
        try await management.resetCooldown(for: account)
        try await management.refreshModelDefinitions()

        let recorded = await stub.managementRequests
        XCTAssertEqual(recorded.count, 4)
        XCTAssertTrue(recorded.allSatisfy(\.signatureValid))
        XCTAssertEqual(recorded[0].method, .POST)
        XCTAssertEqual(recorded[0].uri, "/v8/management/credentials/verify")

        XCTAssertEqual(recorded[1].method, .DELETE)
        XCTAssertTrue(recorded[1].uri.hasPrefix("/v8/management/routing/session-affinity?"), recorded[1].uri)
        XCTAssertTrue(recorded[1].uri.contains("name=codex%2Bplus"), recorded[1].uri)
        XCTAssertTrue(recorded[1].uri.contains("auth_index=idx%2Bplus"), recorded[1].uri)
        XCTAssertFalse(recorded[1].uri.contains("+"), "bare '+' must be percent-encoded as %2B: \(recorded[1].uri)")

        XCTAssertEqual(recorded[2].method, .POST)
        XCTAssertEqual(recorded[2].uri, "/v8/management/routing/cooldown/reset")
        XCTAssertEqual(recorded[3].method, .POST)
        XCTAssertEqual(recorded[3].uri, "/v8/management/models/refresh")
    }

    private func session() -> GatewayOAuthSession {
        .init(url: URL(string: "https://oauth.example.test/")!, presentation: .browser, state: "test-state",
              expiresAt: .now + .seconds(30))
    }

    private func dictionary(_ body: Data?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
    }
}

private actor Wire {
    struct Call: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let body: Data?
    }

    private(set) var calls: [Call] = []
    private var responses: [(Int, String)]
    private let redactedSecret: String

    init(_ responses: [String], redactedSecret: String = "") {
        self.responses = responses.map { (200, $0) }
        self.redactedSecret = redactedSecret
    }

    init(statusResponses: [(Int, String)], redactedSecret: String = "") {
        self.responses = statusResponses
        self.redactedSecret = redactedSecret
    }

    nonisolated var management: GatewayAccountManagement {
        GatewayAccountManagement(
            request: { method, path, query, body in
                let (status, data) = try await self.respond(Call(method: method, path: path, query: Dictionary(uniqueKeysWithValues:
                    query.compactMap { item in item.value.map { (item.name, $0) } }), body: body))
                try CLIProxyAPIClient.checkStatus(status, accountOperation: true)
                return data
            },
            responseRequest: { method, path, query, body in
                try await self.respond(Call(method: method, path: path, query: Dictionary(uniqueKeysWithValues:
                    query.compactMap { item in item.value.map { (item.name, $0) } }), body: body))
            },
            redactedSecret: redactedSecret
        )
    }

    private func respond(_ call: Call) throws -> (Int, Data) {
        calls.append(call)
        guard !responses.isEmpty else { throw GatewayError.invalidResponse }
        let (status, body) = responses.removeFirst()
        return (status, Data(body.utf8))
    }
}

private actor ManagementLoopbackStub {
    struct StubResponse: Sendable {
        let status: HTTPResponseStatus
        let body: String
    }

    struct RecordedRequest: Sendable {
        let method: HTTPMethod
        let uri: String
        let body: Data
        let signatureValid: Bool
    }

    private let managementKey: String
    private let instanceSecret: String
    private var responses: [StubResponse]
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var listener: Channel?
    private var connections: [Channel] = []
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false
    private var lastChallenge: String?
    private(set) var managementRequests: [RecordedRequest] = []

    init(managementKey: String, instanceSecret: String, responses: [StubResponse]) {
        self.managementKey = managementKey
        self.instanceSecret = instanceSecret
        self.responses = responses
    }

    func start() async throws -> Int {
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: true)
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

    func stop() async {
        guard !stopped else { return }
        stopped = true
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
                await self.handle(head, body: body, to: outbound)
            }
        }
    }

    private func handle(
        _ head: HTTPRequestHead,
        body: Data,
        to outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>
    ) async {
        do {
            if head.uri.hasPrefix("/healthz") {
                let components = URLComponents(string: "http://127.0.0.1\(head.uri)")
                let nonce = components?.queryItems?.first(where: { $0.name == "nonce" })?.value ?? ""
                let secretBytes = GatewaySecret.decodeHex(instanceSecret) ?? []
                let proof = HMAC<SHA256>.authenticationCode(
                    for: Data(nonce.utf8),
                    using: SymmetricKey(data: secretBytes)
                ).map { String(format: "%02x", $0) }.joined()
                let challenge = (try? GatewaySecret.generate()) ?? String(repeating: "ef", count: 32)
                lastChallenge = challenge
                let headers = HTTPHeaders([
                    ("Content-Type", "application/json"),
                    ("Content-Length", "2"),
                    ("X-CodexSwap-Gateway-Proof", proof),
                    ("X-CodexSwap-Challenge", challenge),
                    ("Connection", "close"),
                ])
                try await outbound.write(.head(.init(version: .http1_1, status: .ok, headers: headers)))
                try await outbound.write(.body(.byteBuffer(ByteBuffer(string: "{}"))))
                try await outbound.write(.end(nil))
                return
            }

            let challenge = head.headers.first(name: "X-CodexSwap-Challenge") ?? ""
            let signature = head.headers.first(name: "X-CodexSwap-Signature") ?? ""
            let expected = CLIProxyAPIClient.managementSignature(
                key: managementKey,
                challenge: challenge,
                method: head.method.rawValue,
                target: head.uri,
                body: body
            )
            let valid = !challenge.isEmpty && challenge == lastChallenge && signature == expected
            lastChallenge = nil
            managementRequests.append(RecordedRequest(
                method: head.method,
                uri: head.uri,
                body: body,
                signatureValid: valid
            ))

            let next = responses.isEmpty
                ? StubResponse(status: .internalServerError, body: #"{"error":"unexpected"}"#)
                : responses.removeFirst()
            let responseStatus: HTTPResponseStatus = valid ? next.status : .unauthorized
            let responseBody = valid ? next.body : #"{"error":"bad signature"}"#
            let headers = HTTPHeaders([
                ("Content-Type", "application/json"),
                ("Content-Length", String(responseBody.utf8.count)),
                ("Connection", "close"),
            ])
            try await outbound.write(.head(.init(version: .http1_1, status: responseStatus, headers: headers)))
            try await outbound.write(.body(.byteBuffer(ByteBuffer(string: responseBody))))
            try await outbound.write(.end(nil))
        } catch {}
    }
}
