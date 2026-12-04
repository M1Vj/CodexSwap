import Foundation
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
    private var responses: [String]

    init(_ responses: [String]) { self.responses = responses }

    nonisolated var management: GatewayAccountManagement {
        GatewayAccountManagement { method, path, query, body in
            try await self.respond(Call(method: method, path: path, query: Dictionary(uniqueKeysWithValues:
                query.compactMap { item in item.value.map { (item.name, $0) } }), body: body))
        }
    }

    private func respond(_ call: Call) throws -> Data {
        calls.append(call)
        guard !responses.isEmpty else { throw GatewayError.invalidResponse }
        return Data(responses.removeFirst().utf8)
    }
}
