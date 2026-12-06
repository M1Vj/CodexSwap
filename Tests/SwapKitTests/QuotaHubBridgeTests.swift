import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
@testable import SwapKit
import XCTest

final class QuotaHubBridgeTests: XCTestCase {
    private let validKey = String(repeating: "ab", count: 32)
    private let rotatedKey = String(repeating: "cd", count: 32)

    private func makeHeaders(
        host: String? = "127.0.0.1:58432",
        authorization: String? = nil,
        origin: String? = nil
    ) -> HTTPHeaders {
        var headers = HTTPHeaders()
        if let host { headers.add(name: "Host", value: host) }
        if let authorization { headers.add(name: "Authorization", value: authorization) }
        if let origin { headers.add(name: "Origin", value: origin) }
        return headers
    }

    private func makeJWT(
        email: String? = nil,
        accountID: String? = nil,
        planType: String? = nil,
        exp: TimeInterval = 4_102_444_800
    ) -> String {
        var claims: [String: Any] = ["exp": Int(exp)]
        if let email { claims["email"] = email }
        var auth: [String: Any] = [:]
        if let accountID { auth["chatgpt_account_id"] = accountID }
        if let planType { auth["chatgpt_plan_type"] = planType }
        if !auth.isEmpty { claims["https://api.openai.com/auth"] = auth }
        let header = Data(#"{"alg":"none","typ":"JWT"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let payload = (try! JSONSerialization.data(withJSONObject: claims)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(header).\(payload).sig"
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func withStartedProxyServer(
        store: AccountStore,
        config: ProxyServer.Config,
        routingEnabledProvider: @escaping @Sendable () async -> Bool = { true },
        quotaHubBridge: QuotaHubBridge? = nil,
        body: (ProxyServer, Int) async throws -> Void
    ) async throws {
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { .default },
            routingEnabledProvider: routingEnabledProvider,
            quotaHubBridge: quotaHubBridge
        )
        try await server.start()
        do {
            let boundPort = await server.port()
            let port = try XCTUnwrap(boundPort)
            try await body(server, port)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    // MARK: - Security, Raw Header & Malformed Query Gates

    func testSecurityGatesRejectNonLoopbackOriginInvalidRawHostAndMalformedOrDuplicateAuth() async throws {
        let keys = InMemoryQuotaHubKeyStore(key: validKey)
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: keys,
            listAccounts: { [] },
            refreshUsage: { _ in .failed }
        ))

        let nonLoopback = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: false,
            expectedPort: 58_432
        )
        XCTAssertEqual(nonLoopback.status, .forbidden)
        XCTAssertTrue(nonLoopback.headers.contains { $0.0 == "Cache-Control" && $0.1 == "no-store" })
        XCTAssertTrue(nonLoopback.headers.contains { $0.0 == "X-Content-Type-Options" && $0.1 == "nosniff" })

        let withOrigin = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)", origin: "http://evil.example"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(withOrigin.status, .forbidden)

        for badHost in [
            nil,
            "evil.example:58432",
            "127.0.0.1:9999",
            "127.0.0.1",
            "127.0.0.1:abc",
            "127.0.0.1.evil.test:58432",
            ",127.0.0.1:58432,",
            "\u{00A0}127.0.0.1:58432",
        ] {
            let res = await bridge.handle(
                method: .GET,
                path: "/v0/management/auth-files",
                query: nil,
                headers: makeHeaders(host: badHost, authorization: "Bearer \(validKey)"),
                body: Data(),
                loopbackOnly: true,
                expectedPort: 58_432
            )
            XCTAssertEqual(res.status, .forbidden, "Expected 403 for Host=\(String(describing: badHost))")
        }

        // Duplicate Host where first is empty must be rejected (canonicalForm would have dropped empty).
        var dupEmptyHost = HTTPHeaders()
        dupEmptyHost.add(name: "Host", value: "")
        dupEmptyHost.add(name: "Host", value: "127.0.0.1:58432")
        dupEmptyHost.add(name: "Authorization", value: "Bearer \(validKey)")
        let dupHostRes = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: dupEmptyHost,
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(dupHostRes.status, .forbidden)

        for goodHost in ["127.0.0.1:58432", "localhost:58432", "[::1]:58432"] {
            let res = await bridge.handle(
                method: .GET,
                path: "/v0/management/auth-files",
                query: nil,
                headers: makeHeaders(host: goodHost, authorization: "Bearer \(validKey)"),
                body: Data(),
                loopbackOnly: true,
                expectedPort: 58_432
            )
            XCTAssertEqual(res.status, .ok, "Expected 200 for Host=\(goodHost)")
        }

        // Duplicate empty Authorization, comma-padded Authorization, and non-ASCII whitespace must fail 401.
        var dupEmptyAuth = makeHeaders()
        dupEmptyAuth.add(name: "Authorization", value: "")
        dupEmptyAuth.add(name: "Authorization", value: "Bearer \(validKey)")
        let badAuthVariants: [HTTPHeaders] = [
            makeHeaders(),
            makeHeaders(authorization: "Bearer \(rotatedKey)"),
            makeHeaders(authorization: ",Bearer \(validKey),"),
            makeHeaders(authorization: "\u{00A0}Bearer \(validKey)"),
            dupEmptyAuth,
        ]
        for variant in badAuthVariants {
            let res = await bridge.handle(
                method: .GET,
                path: "/v0/management/auth-files",
                query: nil,
                headers: variant,
                body: Data(),
                loopbackOnly: true,
                expectedPort: 58_432
            )
            XCTAssertEqual(res.status, .unauthorized)
            XCTAssertTrue(res.headers.contains { $0.0 == "WWW-Authenticate" })
        }

        let oversized = await bridge.handle(
            method: .POST,
            path: "/v0/management/api-call",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(repeating: 0x61, count: QuotaHubBridge.maxRequestBodyBytes + 1),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(oversized.status, .payloadTooLarge)

        let unknownPath = await bridge.handle(
            method: .GET,
            path: "/v0/management/config",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(unknownPath.status, .notFound)

        let wrongMethod = await bridge.handle(
            method: .POST,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(wrongMethod.status, .methodNotAllowed)
        XCTAssertTrue(wrongMethod.headers.contains { $0.0 == "Allow" && $0.1 == "GET" })
    }

    func testMalformedQueryStringsNeverCrashAndReturnCleanErrors() async throws {
        let id = UUID()
        let account = Account(alias: "acct", email: "acct@example.test", accessToken: "tok", telemetryID: id)
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in .failed },
            loadModels: { ["gpt-6.2-sol"] }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")

        for malformed in ["name=%ZZ", "name=%", "name=\(id.uuidString)#frag", "%ZZ=1&name=\(id.uuidString)", "name="] {
            let res = await bridge.handle(
                method: .GET,
                path: "/v0/management/auth-files/models",
                query: malformed,
                headers: headers,
                body: Data(),
                loopbackOnly: true,
                expectedPort: 58_432
            )
            XCTAssertEqual(res.status, .badRequest, "Expected clean 400 for query=\(malformed)")
        }

        // Valid multi-parameter query with percent-encoded value still resolves cleanly.
        let encoded = try XCTUnwrap(id.uuidString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let validRes = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files/models",
            query: "foo=bar&name=\(encoded)",
            headers: headers,
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(validRes.status, .ok)
    }

    func testUnconfiguredKeyFailsClosedAndEnsureKeyIsIdempotentAcrossProvisioningAndRotation() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_750_000_000))
        let keys = InMemoryQuotaHubKeyStore(key: nil)
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: keys,
            listAccounts: { [] },
            refreshUsage: { _ in .failed },
            clock: { clock.now },
            keyCacheTTL: 5,
            keyRefreshCooldown: 2
        ))

        let unconfigured = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(unconfigured.status, .serviceUnavailable)
        XCTAssertEqual(keys.writes, 0, "Unauthenticated/unconfigured probe must never auto-create a Keychain key")

        let generated1 = try keys.ensureQuotaHubKey()
        let generated2 = try keys.ensureQuotaHubKey()
        XCTAssertEqual(generated1, generated2)
        XCTAssertEqual(keys.writes, 1)
        XCTAssertNotNil(GatewaySecret.decodeHex(generated1))

        let provisioned = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(generated1)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(provisioned.status, .ok)

        // Within keyRefreshCooldown (2s), a wrong token must NOT re-read Keychain.
        let readsBeforeBurst = keys.reads
        clock.advance(by: 1)
        let throttledWrong = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(rotatedKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(throttledWrong.status, .unauthorized)
        XCTAssertEqual(keys.reads, readsBeforeBurst)

        // After keyCacheTTL (5s), rotated key replaces old key.
        keys.setKey(rotatedKey)
        clock.advance(by: 6)
        let oldRejected = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(generated1)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(oldRejected.status, .unauthorized)

        let rotatedAccepted = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(rotatedKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(rotatedAccepted.status, .ok)

        keys.setShouldThrow(true)
        clock.advance(by: 6)
        let unavailable = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(rotatedKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(unavailable.status, .serviceUnavailable)
    }

    // MARK: - Auth Files & Models

    func testAuthFilesListsSameEmailWorkspacesExcludesArchivedAndNeverLeaksTokens() async throws {
        let plusID = UUID()
        let teamID = UUID()
        let pausedID = UUID()
        let archivedID = UUID()
        let secretToken = makeJWT(email: "person@example.test", accountID: "ws-team", planType: "team")

        let accounts = [
            Account(
                alias: "person-plus",
                email: "person@example.test",
                accountID: "ws-plus",
                planType: "plus",
                accessToken: "secret-plus-token",
                routingEnabled: true,
                telemetryID: plusID
            ),
            Account(
                alias: "person-team",
                email: "person@example.test",
                accountID: "ws-team",
                planType: nil,
                accessToken: secretToken,
                routingEnabled: true,
                telemetryID: teamID
            ),
            Account(
                alias: "paused",
                email: "",
                accountID: "",
                planType: nil,
                accessToken: "secret-paused-token",
                routingEnabled: false,
                telemetryID: pausedID
            ),
            Account(
                alias: "archived",
                email: "archived@example.test",
                accountID: "ws-archived",
                planType: "plus",
                accessToken: "secret-archived-token",
                routingEnabled: false,
                archivedAt: Date(),
                telemetryID: archivedID
            ),
        ]

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { accounts },
            refreshUsage: { _ in .failed }
        ))

        let res = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(res.status, .ok)
        let rawString = try XCTUnwrap(String(data: res.body, encoding: .utf8))
        XCTAssertFalse(rawString.contains("secret-plus-token"))
        XCTAssertFalse(rawString.contains(secretToken))
        XCTAssertFalse(rawString.contains("archived@example.test"))

        let json = try decodeJSON(res.body)
        let files = try XCTUnwrap(json["files"] as? [[String: Any]])
        XCTAssertEqual(files.count, 3)

        let plus = try XCTUnwrap(files.first { ($0["id"] as? String) == plusID.uuidString })
        XCTAssertEqual(plus["auth_index"] as? String, plusID.uuidString)
        XCTAssertEqual(plus["provider"] as? String, "codex")
        XCTAssertEqual(plus["email"] as? String, "person@example.test")
        XCTAssertEqual(plus["disabled"] as? Bool, false)
        let plusToken = try XCTUnwrap(plus["id_token"] as? [String: Any])
        XCTAssertEqual(plusToken["chatgpt_account_id"] as? String, "ws-plus")
        XCTAssertEqual(plusToken["chatgpt_plan_type"] as? String, "plus")
        XCTAssertEqual(plusToken["plan_type"] as? String, "plus")

        let team = try XCTUnwrap(files.first { ($0["id"] as? String) == teamID.uuidString })
        let teamToken = try XCTUnwrap(team["id_token"] as? [String: Any])
        XCTAssertEqual(teamToken["chatgpt_account_id"] as? String, "ws-team")
        XCTAssertEqual(teamToken["plan_type"] as? String, "team")

        let paused = try XCTUnwrap(files.first { ($0["id"] as? String) == pausedID.uuidString })
        XCTAssertEqual(paused["disabled"] as? Bool, true)
        XCTAssertNil(paused["email"])
        XCTAssertNil(paused["id_token"])
    }

    func testAuthFileModelsReturnsSortedModelsAndNeverReturnsEmptyList() async throws {
        let id = UUID()
        let account = Account(alias: "acct", email: "user@example.test", accessToken: "tok", telemetryID: id)
        let modelsBox = LockedBox<[String]>(["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.2-sol", "  "])

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in .failed },
            loadModels: { modelsBox.get() }
        ))

        let okRes = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files/models",
            query: "name=\(id.uuidString)",
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(okRes.status, .ok)
        let okJSON = try decodeJSON(okRes.body)
        let models = try XCTUnwrap(okJSON["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["id"] as? String }, ["gpt-6.1-sol", "gpt-6.2-sol"])

        modelsBox.set([])
        let emptyRes = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files/models",
            query: "name=\(id.uuidString)",
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(emptyRes.status, .notFound, "Empty model catalog must return 404, never {models: []}")

        let missingQuery = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files/models",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(missingQuery.status, .badRequest)

        let unknownAccount = await bridge.handle(
            method: .GET,
            path: "/v0/management/auth-files/models",
            query: "name=\(UUID().uuidString)",
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: Data(),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(unknownAccount.status, .notFound)
    }

    // MARK: - api-call Allowlist, Usage, Coalescing, Cancellation, Token Rotation & Shutdown

    func testAPICallStrictlyEnforcesExactMethodURLAllowlistAndRejectsDisabledAccounts() async throws {
        let activeID = UUID()
        let disabledID = UUID()
        let accounts = [
            Account(alias: "active", email: "a@example.test", accessToken: "tok-a", routingEnabled: true, telemetryID: activeID),
            Account(alias: "disabled", email: "b@example.test", accessToken: "tok-b", routingEnabled: false, telemetryID: disabledID),
        ]
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { accounts },
            refreshUsage: { _ in .failed }
        ))

        let forbiddenCalls: [(String, String)] = [
            ("GET", "https://evil.example/backend-api/wham/usage"),
            ("GET", "https://chatgpt.com/backend-api/wham/usage?foo=bar"),
            ("POST", "https://chatgpt.com/backend-api/wham/usage"),
            ("POST", "https://chatgpt.com/backend-api/codex/responses"),
            ("GET", "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"),
            ("DELETE", "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"),
        ]

        for (method, url) in forbiddenCalls {
            let payload: [String: Any] = [
                "auth_index": activeID.uuidString,
                "method": method,
                "url": url,
                "header": ["Authorization": "Bearer $TOKEN$", "X-Injected": "1"],
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            let res = await bridge.handle(
                method: .POST,
                path: "/v0/management/api-call",
                query: nil,
                headers: makeHeaders(authorization: "Bearer \(validKey)"),
                body: body,
                loopbackOnly: true,
                expectedPort: 58_432
            )
            XCTAssertEqual(res.status, .forbidden, "Expected 403 for \(method) \(url)")
        }

        let disabledPayload: [String: Any] = [
            "auth_index": disabledID.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamUsageURL,
        ]
        let disabledRes = await bridge.handle(
            method: .POST,
            path: "/v0/management/api-call",
            query: nil,
            headers: makeHeaders(authorization: "Bearer \(validKey)"),
            body: try JSONSerialization.data(withJSONObject: disabledPayload),
            loopbackOnly: true,
            expectedPort: 58_432
        )
        XCTAssertEqual(disabledRes.status, .forbidden)
    }

    func testUsageCallCoalescesWakesCancelledWaiterWithoutAbortingSiblingAndCachesByTTL() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_750_000_000))
        let id = UUID()
        let reset5h = Date(timeIntervalSince1970: 1_750_010_000)
        let resetWeekly = Date(timeIntervalSince1970: 1_750_500_000)
        let account = Account(
            alias: "alpha",
            email: "alpha@example.test",
            accountID: "ws-alpha",
            planType: "plus",
            accessToken: "token-v1",
            usage: [],
            telemetryID: id
        )

        let refreshCalls = LockedBox<Int>(0)
        let started = AsyncGate()
        let release = AsyncGate()
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { acc in
                refreshCalls.mutate { $0 += 1 }
                await started.open()
                await release.wait()
                var updated = acc
                updated.usage = [
                    UsageWindow(label: "5h", usedPercent: 42, windowSeconds: 18_000, resetAt: reset5h),
                    UsageWindow(label: "Weekly", usedPercent: 77, windowSeconds: 604_800, resetAt: resetWeekly),
                ]
                return .ok(updated)
            },
            clock: { clock.now },
            usageCacheTTL: 30
        ))

        let reqBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamUsageURL,
            "header": ["Authorization": "Bearer $TOKEN$"],
        ] as [String: Any])
        let headers = makeHeaders(authorization: "Bearer \(validKey)")

        let cancelledCaller = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await started.wait()

        let siblingCaller = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        }

        // Give sibling a turn to join, then cancel Caller 1: it must wake promptly while upstream stays blocked.
        await Task.yield()
        cancelledCaller.cancel()
        let cancelledResponse = await cancelledCaller.value
        XCTAssertEqual(cancelledResponse.status, .serviceUnavailable)

        await release.open()
        let siblingResponse = await siblingCaller.value
        XCTAssertEqual(refreshCalls.get(), 1, "Concurrent usage fetches for one account must coalesce")
        XCTAssertEqual(siblingResponse.status, .ok)

        let env = try decodeJSON(siblingResponse.body)
        XCTAssertEqual(env["status_code"] as? Int, 200)
        let innerBody = try XCTUnwrap((env["body"] as? String)?.data(using: .utf8))
        let usage = try decodeJSON(innerBody)
        XCTAssertEqual(usage["plan_type"] as? String, "plus")
        let rateLimit = try XCTUnwrap(usage["rate_limit"] as? [String: Any])
        let primary = try XCTUnwrap(rateLimit["primary_window"] as? [String: Any])
        let secondary = try XCTUnwrap(rateLimit["secondary_window"] as? [String: Any])
        XCTAssertEqual(primary["used_percent"] as? Int, 42)
        XCTAssertEqual(primary["reset_at"] as? Int, 1_750_010_000)
        XCTAssertEqual(primary["limit_window_seconds"] as? Int, 18_000)
        XCTAssertEqual(secondary["used_percent"] as? Int, 77)
        XCTAssertEqual(secondary["reset_at"] as? Int, 1_750_500_000)
        XCTAssertEqual(secondary["limit_window_seconds"] as? Int, 604_800)

        // Cached within TTL
        clock.advance(by: 15)
        let cached = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(cached.status, .ok)
        XCTAssertEqual(refreshCalls.get(), 1)

        // Refreshes after TTL
        clock.advance(by: 20)
        let refreshed = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(refreshed.status, .ok)
        XCTAssertEqual(refreshCalls.get(), 2)
    }

    func testTokenRotationMidFlightCannotClobberFreshTokenCache() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_750_000_000))
        let id = UUID()
        let currentToken = LockedBox<String>("token-v1")
        let v1Started = AsyncGate()
        let v1Release = AsyncGate()
        let v1Finished = AsyncGate()

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: {
                [Account(alias: "rot", email: "rot@example.test", accessToken: currentToken.get(), telemetryID: id)]
            },
            refreshUsage: { acc in
                if acc.accessToken == "token-v1" {
                    await v1Started.open()
                    await v1Release.wait()
                    var stale = acc
                    stale.usage = [UsageWindow(label: "5h", usedPercent: 99, windowSeconds: 18_000, resetAt: nil)]
                    await v1Finished.open()
                    return .ok(stale)
                }
                var fresh = acc
                fresh.usage = [UsageWindow(label: "5h", usedPercent: 11, windowSeconds: 18_000, resetAt: nil)]
                return .ok(fresh)
            },
            clock: { clock.now },
            usageCacheTTL: 60
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")
        let reqBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamUsageURL,
        ])

        let reqV1 = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await v1Started.wait()

        // Rotate token while v1 is in flight and serve v2 first.
        currentToken.set("token-v2")
        let resV2 = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(resV2.status, .ok)

        // Now let v1 finish after v2 cached its reading.
        await v1Release.open()
        await v1Finished.wait()
        _ = await reqV1.value

        // Subsequent cached read for token-v2 must still see 11%, never overwritten by v1's 99%.
        let afterRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        let env = try decodeJSON(afterRes.body)
        let inner = try decodeJSON(try XCTUnwrap((env["body"] as? String)?.data(using: .utf8)))
        let primary = try XCTUnwrap((inner["rate_limit"] as? [String: Any])?["primary_window"] as? [String: Any])
        XCTAssertEqual(primary["used_percent"] as? Int, 11)
    }

    func testShutdownDuringSuspensionPreventsOrphanedUpstreamCalls() async throws {
        let id = UUID()
        let account = Account(alias: "shut", email: "shut@example.test", accessToken: "tok", telemetryID: id)
        let listEntered = AsyncGate()
        let listRelease = AsyncGate()
        let refreshCalls = LockedBox<Int>(0)

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: {
                await listEntered.open()
                await listRelease.wait()
                return [account]
            },
            refreshUsage: { _ in
                refreshCalls.mutate { $0 += 1 }
                return .ok(account)
            }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")
        let reqBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamUsageURL,
        ])

        let suspendedReq = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: reqBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await listEntered.wait()
        await bridge.shutdown()
        await listRelease.open()

        let response = await suspendedReq.value
        XCTAssertEqual(response.status, .serviceUnavailable)
        XCTAssertEqual(refreshCalls.get(), 0, "shutdown() during suspension must block spawning new upstream fetches")

        let afterShutdown = await bridge.handle(method: .GET, path: "/v0/management/auth-files", query: nil, headers: headers, body: Data(), loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(afterShutdown.status, .serviceUnavailable)
    }

    func testUsageWeeklyOnlyUnauthorizedAndFailedEnvelopes() async throws {
        let weeklyID = UUID()
        let unauthID = UUID()
        let failedID = UUID()
        let accounts = [
            Account(
                alias: "weekly-only",
                email: "weekly@example.test",
                planType: "team",
                accessToken: "tok-weekly",
                usage: [UsageWindow(label: "Weekly", usedPercent: 120, windowSeconds: 604_800, resetAt: Date(timeIntervalSince1970: 1_750_500_000))],
                telemetryID: weeklyID
            ),
            Account(alias: "needs-login", email: "login@example.test", accessToken: "tok-bad", needsLogin: true, telemetryID: unauthID),
            Account(alias: "failed-probe", email: "fail@example.test", accessToken: "tok-fail", telemetryID: failedID),
        ]
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { accounts },
            refreshUsage: { acc in
                if acc.telemetryID == weeklyID { return .ok(acc) }
                if acc.telemetryID == unauthID { return .unauthorized }
                return .failed
            }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")

        func callUsage(_ id: UUID) async throws -> [String: Any] {
            let body = try JSONSerialization.data(withJSONObject: [
                "auth_index": id.uuidString,
                "method": "GET",
                "url": QuotaHubBridge.whamUsageURL,
            ])
            let res = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: body, loopbackOnly: true, expectedPort: 58_432)
            XCTAssertEqual(res.status, .ok)
            return try decodeJSON(res.body)
        }

        let weeklyEnv = try await callUsage(weeklyID)
        XCTAssertEqual(weeklyEnv["status_code"] as? Int, 200)
        let weeklyInner = try decodeJSON(try XCTUnwrap((weeklyEnv["body"] as? String)?.data(using: .utf8)))
        let rateLimit = try XCTUnwrap(weeklyInner["rate_limit"] as? [String: Any])
        XCTAssertNil(rateLimit["primary_window"])
        let secondary = try XCTUnwrap(rateLimit["secondary_window"] as? [String: Any])
        XCTAssertEqual(secondary["used_percent"] as? Int, 100, "used_percent must clamp to 100")
        XCTAssertEqual(secondary["limit_window_seconds"] as? Int, 604_800)

        let unauthEnv = try await callUsage(unauthID)
        XCTAssertEqual(unauthEnv["status_code"] as? Int, 401)

        let failedEnv = try await callUsage(failedID)
        XCTAssertEqual(failedEnv["status_code"] as? Int, 502)
    }

    // MARK: - Credits, Hydration/401 Retry, Consume Races & Reset Quota

    func testCreditsCoordinatorStrictBoundaryConsumeInvalidationAndMutationSplit() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = MutableClock(baseTime)
        let id = UUID()
        let account = Account(
            alias: "alpha",
            email: "alpha@example.test",
            accountID: "ws-alpha",
            accessToken: "token-a",
            telemetryID: id
        )

        let expiry = Date(timeIntervalSince1970: 1_750_100_000)
        let coordinatorBox = LockedBox<ResetCreditSnapshot?>(ResetCreditSnapshot(
            availableCount: 1,
            credits: [
                ResetCredit(id: "cred-1", resetType: "codex_rate_limits", status: "available", grantedAt: baseTime, expiresAt: expiry),
                ResetCredit(id: "cred-no-exp", resetType: "codex_rate_limits", status: "available", grantedAt: baseTime, expiresAt: nil),
            ],
            fetchedAt: baseTime
        ))
        let resetStub = StubQuotaResetService(
            creditsResponse: ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: baseTime),
            consumeResponse: ResetConsumeResult(outcome: .reset, windowsReset: 2)
        )
        let cooldownResetIDs = LockedBox<[UUID]>([])
        let coordinatorInvalidated = LockedBox<[String]>([])
        let mutations = LockedBox<[(String, QuotaHubStateMutation)]>([])
        let consumeMutationArrived = AsyncGate()
        let cooldownMutationArrived = AsyncGate()

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in .failed },
            cachedCredits: { _ in coordinatorBox.get() },
            invalidateCoordinatorCredits: { alias in coordinatorInvalidated.mutate { $0.append(alias) } },
            resetService: resetStub,
            resetCooldown: { acc in cooldownResetIDs.mutate { $0.append(acc.telemetryID) } },
            onStateMutated: { alias, mutation in
                mutations.mutate { $0.append((alias, mutation)) }
                if mutation == .creditConsumed { await consumeMutationArrived.open() }
                if mutation == .cooldownReset { await cooldownMutationArrived.open() }
            },
            clock: { clock.now }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")

        // 1. Credits served from fresh coordinator snapshot, filtering nil expiresAt
        let creditsBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamCreditsURL,
        ])
        let creditsRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(creditsRes.status, .ok)
        XCTAssertEqual(resetStub.creditsCallCount(), 0)
        let creditsEnv = try decodeJSON(creditsRes.body)
        let creditsInner = try decodeJSON(try XCTUnwrap((creditsEnv["body"] as? String)?.data(using: .utf8)))
        let items = try XCTUnwrap(creditsInner["credits"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0]["id"] as? String, "cred-1")

        // 2. Consume rejects invalid UUID
        let badConsumeBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "POST",
            "url": QuotaHubBridge.whamConsumeURL,
            "data": #"{"redeem_request_id":"not-a-uuid","credit_id":"cred-1"}"#,
        ])
        let badConsume = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: badConsumeBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(badConsume.status, .badRequest)

        // 3. Valid consume calls resetService, synchronously invalidates coordinator credits,
        // and rejects a coordinator snapshot with `fetchedAt == lastInvalidatedAt` (strict `>`).
        let consumeBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "POST",
            "url": QuotaHubBridge.whamConsumeURL,
            "data": #"{"redeem_request_id":"\#(UUID().uuidString)","credit_id":"cred-1"}"#,
        ])
        let consumeRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: consumeBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(consumeRes.status, .ok)
        XCTAssertEqual(coordinatorInvalidated.get(), ["alpha"])

        // Same-tick coordinator snapshot (fetchedAt == baseTime == lastInvalidatedAt) must be bypassed!
        let postConsumeCredits = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(postConsumeCredits.status, .ok)
        XCTAssertEqual(resetStub.creditsCallCount(), 1)

        await consumeMutationArrived.wait()
        XCTAssertTrue(mutations.get().contains { $0.0 == "alpha" && $0.1 == .creditConsumed })

        // 4. POST /v0/management/reset-quota clears cooldown and emits .cooldownReset (NOT .creditConsumed)
        let resetQuotaBody = try JSONSerialization.data(withJSONObject: ["auth_index": id.uuidString])
        let resetQuotaRes = await bridge.handle(method: .POST, path: "/v0/management/reset-quota", query: nil, headers: headers, body: resetQuotaBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(resetQuotaRes.status, .ok)
        XCTAssertEqual(cooldownResetIDs.get(), [id])

        await cooldownMutationArrived.wait()
        XCTAssertEqual(mutations.get().filter { $0.1 == .creditConsumed }.count, 1)
        XCTAssertEqual(mutations.get().filter { $0.1 == .cooldownReset }.count, 1)
    }

    func testCreditsAndConsumeHydrateAndRetryOnceOnUnauthorizedAndInvalidateOnAmbiguousConsumeFailure() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = MutableClock(baseTime)
        let id = UUID()
        let staleAccount = Account(alias: "hydra", email: "hydra@example.test", accountID: "ws-h", accessToken: "stale-tok", telemetryID: id)
        let prepareCalls = LockedBox<[Bool]>([])
        let coordinatorInvalidations = LockedBox<Int>(0)

        let service = AuthRetryingQuotaResetService(
            expectedToken: "fresh-tok",
            expiry: baseTime.addingTimeInterval(3_600)
        )
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [staleAccount] },
            refreshUsage: { _ in .failed },
            prepareCredential: { acc, force in
                prepareCalls.mutate { $0.append(force) }
                var updated = acc
                updated.accessToken = force ? "fresh-tok" : "expired-tok"
                return .ready(updated)
            },
            invalidateCoordinatorCredits: { _ in coordinatorInvalidations.mutate { $0 += 1 } },
            resetService: service,
            clock: { clock.now }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")

        // Credits: initial token hits 401 -> prepareCredential(force: true) -> retry succeeds 200!
        let creditsBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamCreditsURL,
        ])
        let creditsRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        let creditsEnv = try decodeJSON(creditsRes.body)
        XCTAssertEqual(creditsEnv["status_code"] as? Int, 200)
        XCTAssertEqual(prepareCalls.get(), [false, true])

        // Consume: initial 401 -> prepareCredential(force: true) -> retry succeeds 200!
        let consumeBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "POST",
            "url": QuotaHubBridge.whamConsumeURL,
            "data": #"{"redeem_request_id":"\#(UUID().uuidString)","credit_id":"cred-fresh"}"#,
        ])
        let consumeRetryRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: consumeBody, loopbackOnly: true, expectedPort: 58_432)
        let consumeRetryEnv = try decodeJSON(consumeRetryRes.body)
        XCTAssertEqual(consumeRetryEnv["status_code"] as? Int, 200)
        let consumeRetryInner = try decodeJSON(try XCTUnwrap((consumeRetryEnv["body"] as? String)?.data(using: .utf8)))
        XCTAssertEqual(consumeRetryInner["code"] as? String, "reset")
        XCTAssertEqual(prepareCalls.get(), [false, true, false, true])
        XCTAssertEqual(coordinatorInvalidations.get(), 1)

        // Consume: ambiguous transport failure returns 502 AND still invalidates caches + coordinator credits!
        service.failConsumeWithNetworkError = true
        let consumeFailRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: consumeBody, loopbackOnly: true, expectedPort: 58_432)
        let consumeFailEnv = try decodeJSON(consumeFailRes.body)
        XCTAssertEqual(consumeFailEnv["status_code"] as? Int, 502)
        XCTAssertEqual(coordinatorInvalidations.get(), 2, "Ambiguous consume failure must invalidate coordinator credits")
    }

    func testPruneStaleAccountCachesCancelsEpochZeroCreditsWithoutPoisoningCacheWith502() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let id = UUID()
        let account = Account(alias: "transient", email: "tr@example.test", accountID: "ws-tr", accessToken: "tok-tr", telemetryID: id)
        let liveAccounts = LockedBox<[Account]>([account])
        let started = AsyncGate()
        let release = AsyncGate()
        let finished = AsyncGate()
        let expiry = baseTime.addingTimeInterval(3_600)
        let okSnapshot = ResetCreditSnapshot(
            availableCount: 1,
            credits: [ResetCredit(id: "cred-ok", resetType: "codex_rate_limits", status: "available", grantedAt: baseTime, expiresAt: expiry)],
            fetchedAt: baseTime
        )
        let service = CancellableCreditsService(
            started: started,
            release: release,
            finished: finished,
            subsequent: okSnapshot
        )

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { liveAccounts.get() },
            refreshUsage: { _ in .failed },
            resetService: service,
            clock: { baseTime }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")
        let creditsBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamCreditsURL,
        ])

        let inFlight = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await started.wait()

        // Account transiently disappears during auth-files -> pruneStaleAccountCaches cancels epoch-0 task.
        liveAccounts.set([])
        let pruneRes = await bridge.handle(method: .GET, path: "/v0/management/auth-files", query: nil, headers: headers, body: Data(), loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(pruneRes.status, .ok)

        await release.open()
        await finished.wait()
        let prunedReply = await inFlight.value
        XCTAssertEqual(prunedReply.status, .serviceUnavailable)

        // Account returns: must NOT hit a poisoned cached 502 from the cancelled pruned fetch!
        liveAccounts.set([account])
        let recoveredRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(recoveredRes.status, .ok)
        let recoveredEnv = try decodeJSON(recoveredRes.body)
        XCTAssertEqual(recoveredEnv["status_code"] as? Int, 200, "Cancelled pruned fetch must not poison creditsCache with 502")
    }

    func testStaleInFlightCreditsAndCoordinatorReentrancyCannotServePreConsumeCredits() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let id = UUID()
        let account = Account(alias: "race", email: "race@example.test", accountID: "ws-race", accessToken: "tok-race", telemetryID: id)
        let staleStarted = AsyncGate()
        let staleRelease = AsyncGate()
        let staleFinished = AsyncGate()
        let expiry = baseTime.addingTimeInterval(3_600)
        let staleSnapshot = ResetCreditSnapshot(
            availableCount: 1,
            credits: [ResetCredit(id: "stale-cred", resetType: "codex_rate_limits", status: "available", grantedAt: baseTime, expiresAt: expiry)],
            fetchedAt: baseTime
        )
        let freshEmpty = ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: baseTime.addingTimeInterval(1))
        let resetStub = GatedQuotaResetService(
            firstCredits: staleSnapshot,
            firstStarted: staleStarted,
            firstGate: staleRelease,
            firstFinished: staleFinished,
            subsequentCredits: freshEmpty
        )

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in .failed },
            resetService: resetStub,
            clock: { baseTime }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")
        let creditsBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamCreditsURL,
        ])
        let consumeBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "POST",
            "url": QuotaHubBridge.whamConsumeURL,
            "data": #"{"redeem_request_id":"\#(UUID().uuidString)","credit_id":"stale-cred"}"#,
        ])

        let staleCreditsTask = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await staleStarted.wait()

        let consumeRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: consumeBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(consumeRes.status, .ok)

        await staleRelease.open()
        await staleFinished.wait()
        _ = await staleCreditsTask.value

        let afterConsumeRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        let afterEnv = try decodeJSON(afterConsumeRes.body)
        let afterInner = try decodeJSON(try XCTUnwrap((afterEnv["body"] as? String)?.data(using: .utf8)))
        let afterCredits = try XCTUnwrap(afterInner["credits"] as? [[String: Any]])
        XCTAssertEqual(afterCredits.count, 0, "Stale pre-consume in-flight fetch must not repopulate cache")
    }

    func testCoordinatorReentrancyDuringCachedCreditsWaitRejectsPreConsumeSnapshot() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let id = UUID()
        let account = Account(alias: "reent", email: "reent@example.test", accountID: "ws-r", accessToken: "tok-r", telemetryID: id)
        let coordEntered = AsyncGate()
        let coordRelease = AsyncGate()
        let expiry = baseTime.addingTimeInterval(3_600)
        let staleSnapshot = ResetCreditSnapshot(
            availableCount: 1,
            credits: [ResetCredit(id: "pre-consume", resetType: "codex_rate_limits", status: "available", grantedAt: baseTime, expiresAt: expiry)],
            fetchedAt: baseTime
        )
        let resetStub = StubQuotaResetService(
            creditsResponse: ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: baseTime),
            consumeResponse: ResetConsumeResult(outcome: .reset, windowsReset: 1)
        )

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in .failed },
            cachedCredits: { _ in
                await coordEntered.open()
                await coordRelease.wait()
                return staleSnapshot
            },
            resetService: resetStub,
            clock: { baseTime }
        ))
        let headers = makeHeaders(authorization: "Bearer \(validKey)")
        let creditsBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "GET",
            "url": QuotaHubBridge.whamCreditsURL,
        ])
        let consumeBody = try JSONSerialization.data(withJSONObject: [
            "auth_index": id.uuidString,
            "method": "POST",
            "url": QuotaHubBridge.whamConsumeURL,
            "data": #"{"redeem_request_id":"\#(UUID().uuidString)","credit_id":"pre-consume"}"#,
        ])

        let creditsTask = Task {
            await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: creditsBody, loopbackOnly: true, expectedPort: 58_432)
        }
        await coordEntered.wait()

        // Consume completes while creditsTask is suspended inside `cachedCredits`.
        let consumeRes = await bridge.handle(method: .POST, path: "/v0/management/api-call", query: nil, headers: headers, body: consumeBody, loopbackOnly: true, expectedPort: 58_432)
        XCTAssertEqual(consumeRes.status, .ok)

        await coordRelease.open()
        let creditsRes = await creditsTask.value
        let env = try decodeJSON(creditsRes.body)
        let inner = try decodeJSON(try XCTUnwrap((env["body"] as? String)?.data(using: .utf8)))
        let credits = try XCTUnwrap(inner["credits"] as? [[String: Any]])
        XCTAssertEqual(credits.count, 0, "Pre-consume coordinator snapshot must not be served after consume intervened")
        XCTAssertEqual(resetStub.creditsCallCount(), 1)
    }

    // MARK: - Store, Coordinator, GatewayCodexAccounts & AppEngine Integration

    func testAccountStoreClearCooldownAndCoordinatorInvalidateCachedCredits() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AccountStore(url: dir.appendingPathComponent("accounts.json"))
        let id = UUID()
        let future = Date().addingTimeInterval(3_600)
        await store.upsert(Account(alias: "cooling", accessToken: "tok", disabledUntil: ["5h": future], telemetryID: id))

        let cleared = await store.clearCooldown(telemetryID: id)
        XCTAssertTrue(cleared)
        let updated = await store.account("cooling")
        XCTAssertTrue(updated?.disabledUntil.isEmpty == true)
        let unknownCleared = await store.clearCooldown(telemetryID: UUID())
        XCTAssertFalse(unknownCleared)

        // Verify QuotaResetCoordinator.invalidateCachedCredits blocks an in-flight pre-consume refreshCredits.
        let started = AsyncGate()
        let release = AsyncGate()
        let expiry = Date().addingTimeInterval(3_600)
        let stale = ResetCreditSnapshot(
            availableCount: 1,
            credits: [ResetCredit(id: "c1", resetType: "codex_rate_limits", status: "available", grantedAt: Date(), expiresAt: expiry)],
            fetchedAt: Date()
        )
        let stub = GatedQuotaResetService(
            firstCredits: stale,
            firstStarted: started,
            firstGate: release,
            firstFinished: AsyncGate(),
            subsequentCredits: ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: Date())
        )
        let coordinator = QuotaResetCoordinator(
            accountStore: store,
            settings: { .default },
            resetService: stub,
            usageService: StubUsageFetcher(result: .success([])),
            pendingRecordURL: dir.appendingPathComponent("pending.json")
        )

        let refreshTask = Task {
            await coordinator.refreshCredits(aliases: ["cooling"])
        }
        await started.wait()
        await coordinator.invalidateCachedCredits(alias: "cooling")
        await release.open()
        _ = await refreshTask.value

        let cached = await coordinator.cachedCreditSnapshots()
        XCTAssertNil(cached["cooling"], "Pre-invalidation refreshCredits must not repopulate coordinator snapshot")
    }

    func testGatewayCodexAccountsFetchLiveUsageDoesNotMaskErrorsAndResetCooldownSendsAuthIndex() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let authDir = dir.appendingPathComponent("Gateway/auth", isDirectory: true)
        try FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        try GatewaySettingsStore(url: dir.appendingPathComponent("gateway-settings.json"))
            .save(.init(embeddedGatewayEnabled: true, engine: .gateway))

        let token = makeJWT(email: "gw@example.test", accountID: "ws-gw", planType: "plus")
        let credURL = authDir.appendingPathComponent("codex-gw.json")
        let credJSON = #"{"type":"codex","email":"gw@example.test","account_id":"ws-gw","access_token":"\#(token)","refresh_token":"synthetic-unused"}"#
        try Data(credJSON.utf8).write(to: credURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credURL.path)

        let store = AccountStore(url: dir.appendingPathComponent("accounts.json"))
        let recordedResetAuthIndex = LockedBox<String?>(nil)
        let management = GatewayAccountManagement(request: { method, path, _, body in
            if method == "POST", path == "routing/cooldown/reset",
               let body,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                recordedResetAuthIndex.set(obj["auth_index"] as? String)
            }
            return Data(#"{"status":"ok"}"#.utf8)
        })
        let snapshot = GatewaySnapshot(
            status: .reachable,
            accounts: [
                GatewayAccount(
                    id: "codex-gw.json",
                    provider: "codex",
                    email: "gw@example.test",
                    disabled: false,
                    success: nil,
                    failed: nil,
                    recentRequests: [],
                    quota: nil,
                    modelQuotas: [:],
                    priority: 0,
                    weight: 1,
                    status: "active",
                    statusMessage: nil,
                    credentialName: "codex-gw.json",
                    authIndex: "idx-gw-1"
                ),
            ]
        )

        let gatewayAccounts = GatewayCodexAccounts(supportDirectory: dir, legacyStore: store) {
            (snapshot, management)
        }
        let listed: [Account] = await gatewayAccounts.all()
        let account = try XCTUnwrap(listed.first)

        // 1. Live fetch succeeds and populates windows.
        let okUsage = StubUsageFetcher(result: .success([
            UsageWindow(label: "5h", usedPercent: 25, windowSeconds: 18_000, resetAt: nil),
        ]))
        let liveOK = await gatewayAccounts.fetchLiveUsage(telemetryID: account.telemetryID, using: okUsage)
        guard case .ok(let fetchedAccount) = liveOK else {
            return XCTFail("Expected .ok, got \(liveOK)")
        }
        XCTAssertEqual(fetchedAccount.usage.first?.usedPercent, 25)

        // 2. Subsequent upstream 500 must return .failed (NEVER fall back to stale cached 25%!).
        let failingUsage = StubUsageFetcher(result: .failure(UsageClient.UsageError.http(500)))
        let liveFailed = await gatewayAccounts.fetchLiveUsage(telemetryID: account.telemetryID, using: failingUsage)
        XCTAssertEqual(liveFailed, QuotaHubUsageFetchResult.failed)

        // 3. resetCooldown(telemetryID:) calls management.resetCooldown with matching auth_index.
        let resetOK = try await gatewayAccounts.resetCooldown(telemetryID: account.telemetryID)
        XCTAssertTrue(resetOK)
        XCTAssertEqual(recordedResetAuthIndex.get(), "idx-gw-1")

        // 4. prepareCredentialForQuotaHub returns already-rotated healthy disk token without redundant management.refresh.
        let rotatedToken = makeJWT(email: "gw@example.test", accountID: "ws-gw", planType: "plus", exp: 4_102_555_555)
        let rotatedJSON = #"{"type":"codex","email":"gw@example.test","account_id":"ws-gw","access_token":"\#(rotatedToken)","refresh_token":"synthetic-unused"}"#
        try Data(rotatedJSON.utf8).write(to: credURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credURL.path)

        let prepared = await gatewayAccounts.prepareCredentialForQuotaHub(
            telemetryID: account.telemetryID,
            forceRefresh: true,
            failedAccessToken: token
        )
        guard case .ready(let readyAccount) = prepared else {
            return XCTFail("Expected .ready with already-rotated token, got \(prepared)")
        }
        XCTAssertEqual(readyAccount.accessToken, rotatedToken)

        // 5. Mid-flight token rotation during fetchLiveUsage must NOT attach needsLogin:false to a stale rotated token.
        let staleAfterRotation = makeJWT(email: "gw@example.test", accountID: "ws-gw", planType: "plus", exp: 1_000)
        let rotatingUsage = RotatingUsageFetcher {
            let staleJSON = #"{"type":"codex","email":"gw@example.test","account_id":"ws-gw","access_token":"\#(staleAfterRotation)","refresh_token":"synthetic-unused"}"#
            try? Data(staleJSON.utf8).write(to: credURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credURL.path)
            return [UsageWindow(label: "5h", usedPercent: 12, windowSeconds: 18_000, resetAt: nil)]
        }
        let unreachableGateway = GatewayCodexAccounts(supportDirectory: dir, legacyStore: store) {
            throw GatewayError.unavailable
        }
        let liveRotated = await unreachableGateway.fetchLiveUsage(telemetryID: account.telemetryID, using: rotatingUsage)
        XCTAssertEqual(
            liveRotated,
            QuotaHubUsageFetchResult.failed,
            "Mid-flight rotation to a stale token with unreachable gateway must return .failed (502), never cache .ok under stale token"
        )
    }

    func testAppEngineLoadQuotaHubModelsFiltersBridgedInvalidatesCacheAndRejectsSymlinks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let gatewayDir = dir.appendingPathComponent("Gateway", isDirectory: true)
        try FileManager.default.createDirectory(at: gatewayDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let settingsURL = dir.appendingPathComponent("settings.json")
        let settingsStore = SettingsStore(url: settingsURL)
        _ = await settingsStore.update { s in
            s.bridgedModels = [
                BridgedModel(
                    modelID: "bridged-free",
                    displayName: "Bridged Free",
                    baseURL: "http://127.0.0.1:18080/v1",
                    apiKey: "",
                    enabled: true
                ),
            ]
        }

        let engine = AppEngine(
            store: AccountStore(url: dir.appendingPathComponent("accounts.json")),
            settingsStore: settingsStore,
            supportDir: dir
        )

        let modelsFile = gatewayDir.appendingPathComponent("models.json")
        let catalog1 = #"{"models":[{"slug":"gpt-6.2-sol"},{"slug":"bridged-free"},{"slug":"gpt-6.1-sol"}]}"#
        try Data(catalog1.utf8).write(to: modelsFile)
        let loaded1 = await engine.loadQuotaHubModels()
        XCTAssertEqual(loaded1, ["gpt-6.1-sol", "gpt-6.2-sol"])

        // Atomic replace changes inode/size -> cache invalidates cleanly.
        let catalog2 = #"{"models":[{"slug":"gpt-6.2-astra"},{"slug":"bridged-free"}]}"#
        let tmp = gatewayDir.appendingPathComponent("models.tmp")
        try Data(catalog2.utf8).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(modelsFile, withItemAt: tmp)
        let loaded2 = await engine.loadQuotaHubModels()
        XCTAssertEqual(loaded2, ["gpt-6.2-astra"])

        // Symlinked models.json must be rejected fail-closed.
        let outside = dir.appendingPathComponent("outside.json")
        try Data(catalog1.utf8).write(to: outside)
        try FileManager.default.removeItem(at: modelsFile)
        try FileManager.default.createSymbolicLink(at: modelsFile, withDestinationURL: outside)
        let symlinkFileResult = await engine.loadQuotaHubModels()
        XCTAssertEqual(symlinkFileResult, [], "Symlinked models.json must be rejected")

        // Symlinked Gateway directory must be rejected fail-closed.
        let realGateway = dir.appendingPathComponent("RealGateway", isDirectory: true)
        try FileManager.default.createDirectory(at: realGateway, withIntermediateDirectories: true)
        try Data(catalog1.utf8).write(to: realGateway.appendingPathComponent("models.json"))
        try FileManager.default.removeItem(at: gatewayDir)
        try FileManager.default.createSymbolicLink(at: gatewayDir, withDestinationURL: realGateway)
        let symlinkDirResult = await engine.loadQuotaHubModels()
        XCTAssertEqual(symlinkDirResult, [], "Symlinked Gateway directory must be rejected")
    }

    func testAppEngineLegacyRefreshUsageMapsUnavailableRenewalToFailedNotUnauthorized() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AccountStore(url: dir.appendingPathComponent("accounts.json"))
        let id = UUID()
        let expiredToken = makeJWT(email: "legacy@example.test", accountID: "ws-leg", planType: "plus", exp: 1_000)
        await store.upsert(Account(
            alias: "legacy-acct",
            email: "legacy@example.test",
            accountID: "ws-leg",
            planType: "plus",
            accessToken: expiredToken,
            telemetryID: id
        ))

        let renewal = CredentialRenewalCoordinator(
            store: store,
            standaloneRenew: { _, _, _, _ in .unavailable },
            ownerRefresh: { _ in false }
        )
        await renewal.closeAdmission() // forces `.unavailable`

        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: dir.appendingPathComponent("settings.json")),
            usage: StubUsageFetcher(result: .success([])),
            taskRunning: NoopTaskRunner(),
            supportDir: dir,
            credentialRenewalCoordinator: renewal
        )

        let usageResult = await engine.refreshUsageForQuotaHub(telemetryID: id)
        XCTAssertEqual(usageResult, QuotaHubUsageFetchResult.failed, "Transient .unavailable renewal must map to .failed (502), not .unauthorized (401)")

        let credResult = await engine.prepareCredentialForQuotaHub(telemetryID: id, forceRefresh: false)
        XCTAssertEqual(credResult, QuotaHubCredentialResult.failed)
    }

    // MARK: - Live ProxyServer Transport Framing, Keep-Alive, HEAD, Chunked 413 & Shutdown

    func testProxyServerManagementTransportKeepAliveHeadChunked413RoutingDisabledAndStop() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AccountStore(url: dir.appendingPathComponent("accounts.json"))
        let accountID = UUID()
        let account = Account(
            alias: "live-acct",
            email: "live@example.test",
            accountID: "ws-live",
            planType: "plus",
            accessToken: "tok-live",
            usage: [UsageWindow(label: "5h", usedPercent: 18, windowSeconds: 18_000, resetAt: Date(timeIntervalSince1970: 1_750_020_000))],
            telemetryID: accountID
        )
        await store.upsert(account)

        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { await store.activeAccounts() },
            refreshUsage: { acc in .ok(acc) },
            loadModels: { ["gpt-6.2-sol"] }
        ))

        var cfg = ProxyServer.Config()
        cfg.host = "127.0.0.1"
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:1")!
        cfg.apiUpstream = URL(string: "http://127.0.0.1:1")!
        // Simulate Gateway mode (`withPipeliningAssistance = false`) with routing disabled.
        cfg.gatewayRoute = { .unavailable }

        try await withStartedProxyServer(
            store: store,
            config: cfg,
            routingEnabledProvider: { false },
            quotaHubBridge: bridge
        ) { _, port in
            // 1. Unauthenticated returns 401 and never forwards upstream
            var unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v0/management/auth-files")!)
            unauthReq.httpMethod = "GET"
            let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
            XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

            // 2. HEAD /v0/management/auth-files returns 405 cleanly without NIO responseBodyNotAllowed crash
            var headReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v0/management/auth-files")!)
            headReq.httpMethod = "HEAD"
            headReq.setValue("Bearer \(validKey)", forHTTPHeaderField: "Authorization")
            let (headData, headResp) = try await URLSession.shared.data(for: headReq)
            let httpHead = try XCTUnwrap(headResp as? HTTPURLResponse)
            XCTAssertEqual(httpHead.statusCode, 405)
            XCTAssertTrue(headData.isEmpty)

            // 3. `/v0/management/responses` and `/v0/management/chat/completions` stay intercepted (404), never reaching AlphaBridge/Gateway
            for trapPath in ["/v0/management/responses", "/v0/management/chat/completions"] {
                var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(trapPath)")!)
                req.httpMethod = "POST"
                req.setValue("Bearer \(validKey)", forHTTPHeaderField: "Authorization")
                req.httpBody = Data(#"{"model":"gpt-6.2-sol"}"#.utf8)
                let (_, resp) = try await URLSession.shared.data(for: req)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 404, "Management path \(trapPath) must never fall through")
            }

            // 4. Raw TCP keep-alive: two sequential HTTP/1.1 requests on ONE socket, second with Connection: close
            let keepAliveTranscript = try await sendRawTCP(
                port: port,
                payload:
                    "GET /v0/management/auth-files HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:\(port)\r\n" +
                    "Authorization: Bearer \(validKey)\r\n" +
                    "Connection: keep-alive\r\n\r\n" +
                    "GET /v0/management/auth-files/models?name=\(accountID.uuidString) HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:\(port)\r\n" +
                    "Authorization: Bearer \(validKey)\r\n" +
                    "Connection: close\r\n\r\n"
            )
            XCTAssertEqual(keepAliveTranscript.components(separatedBy: "HTTP/1.1 200 OK").count - 1, 2)
            XCTAssertTrue(keepAliveTranscript.contains("gpt-6.2-sol"))
            XCTAssertTrue(keepAliveTranscript.lowercased().contains("connection: close"))

            // 5. Raw TCP Transfer-Encoding: chunked > 64 KiB returns 413 JSON with Connection: close + no-store
            let bigChunk = String(repeating: "a", count: QuotaHubBridge.maxRequestBodyBytes + 64)
            let chunkHex = String(bigChunk.utf8.count, radix: 16)
            let chunkedTranscript = try await sendRawTCP(
                port: port,
                payload:
                    "POST /v0/management/api-call HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:\(port)\r\n" +
                    "Authorization: Bearer \(validKey)\r\n" +
                    "Transfer-Encoding: chunked\r\n\r\n" +
                    "\(chunkHex)\r\n\(bigChunk)\r\n0\r\n\r\n"
            )
            XCTAssertTrue(chunkedTranscript.hasPrefix("HTTP/1.1 413 Payload Too Large"))
            XCTAssertTrue(chunkedTranscript.lowercased().contains("cache-control: no-store"))
            XCTAssertTrue(chunkedTranscript.lowercased().contains("connection: close"))
            XCTAssertTrue(chunkedTranscript.contains("payload_too_large"))
        }
    }

    func testProxyServerStopCancelsBlockedQuotaHubFetchPromptlyAndNilBridgeReturns404() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AccountStore(url: dir.appendingPathComponent("accounts.json"))
        let id = UUID()
        let account = Account(alias: "slow", email: "slow@example.test", accessToken: "tok", telemetryID: id)
        await store.upsert(account)

        let fetchEntered = AsyncGate()
        let neverFinish = AsyncGate()
        let bridge = QuotaHubBridge(dependencies: .init(
            keyStore: InMemoryQuotaHubKeyStore(key: validKey),
            listAccounts: { [account] },
            refreshUsage: { _ in
                await fetchEntered.open()
                await neverFinish.wait()
                return .failed
            }
        ))

        var cfg = ProxyServer.Config()
        cfg.host = "127.0.0.1"
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:1")!
        cfg.apiUpstream = URL(string: "http://127.0.0.1:1")!

        let server = ProxyServer(store: store, config: cfg, settingsProvider: { .default }, quotaHubBridge: bridge)
        try await server.start()
        let inFlightClient: Task<(Data, URLResponse)?, Never>
        do {
            let boundPort = await server.port()
            let port = try XCTUnwrap(boundPort)

            let reqBody = try JSONSerialization.data(withJSONObject: [
                "auth_index": id.uuidString,
                "method": "GET",
                "url": QuotaHubBridge.whamUsageURL,
            ])
            let authKey = validKey
            inFlightClient = Task {
                var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v0/management/api-call")!)
                req.httpMethod = "POST"
                req.setValue("Bearer \(authKey)", forHTTPHeaderField: "Authorization")
                req.httpBody = reqBody
                return try? await URLSession.shared.data(for: req)
            }
            await fetchEntered.wait()
        } catch {
            await server.stop()
            await neverFinish.open()
            throw error
        }

        // server.stop() must wake the blocked bridge fetch immediately without hanging.
        await server.stop()
        await neverFinish.open()
        _ = await inFlightClient.value

        // Nil bridge returns 404 locally without touching unreachable upstream.
        try await withStartedProxyServer(store: store, config: cfg, quotaHubBridge: nil) { _, nilPort in
            let (_, resp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(nilPort)/v0/management/auth-files")!)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 404)
        }
    }

    private func sendRawTCP(port: Int, payload: String) async throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        final class Collector: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            private let lock = NSLock()
            private var data = Data()
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    lock.withLock { self.data.append(contentsOf: bytes) }
                }
            }
            func result() -> String {
                lock.withLock { String(decoding: data, as: UTF8.self) }
            }
        }
        let collector = Collector()
        do {
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(collector) }
                .connect(host: "127.0.0.1", port: port)
                .get()
            var buf = channel.allocator.buffer(capacity: payload.utf8.count)
            buf.writeString(payload)
            try await channel.writeAndFlush(buf).get()
            try await channel.closeFuture.get()
            try await group.shutdownGracefully()
            return collector.result()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

// MARK: - Test Doubles

private final class InMemoryQuotaHubKeyStore: QuotaHubKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedKey: String?
    private var shouldThrow = false
    private var writeCount = 0
    private var readCount = 0

    init(key: String?) {
        self.storedKey = key
    }

    var writes: Int { lock.withLock { writeCount } }
    var reads: Int { lock.withLock { readCount } }

    func setKey(_ key: String?) {
        lock.withLock { storedKey = key }
    }

    func setShouldThrow(_ value: Bool) {
        lock.withLock { shouldThrow = value }
    }

    func readQuotaHubKey() throws -> String? {
        try lock.withLock {
            readCount += 1
            if shouldThrow { throw GatewayError.keychainUnavailable }
            return storedKey
        }
    }

    func saveQuotaHubKey(_ key: String) throws -> String {
        try lock.withLock {
            if shouldThrow { throw GatewayError.keychainUnavailable }
            if let existing = storedKey { return existing }
            storedKey = key
            writeCount += 1
            return key
        }
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) { self.current = date }

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&value) } }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class StubUsageFetcher: UsageFetching, @unchecked Sendable {
    private let result: Result<[UsageWindow], Error>
    init(result: Result<[UsageWindow], Error>) { self.result = result }
    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        try result.get()
    }
}

private final class RotatingUsageFetcher: UsageFetching, @unchecked Sendable {
    private let onFetch: @Sendable () -> [UsageWindow]
    init(onFetch: @escaping @Sendable () -> [UsageWindow]) { self.onFetch = onFetch }
    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        onFetch()
    }
}

private final class CancellableCreditsService: QuotaResetServing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let started: AsyncGate
    private let release: AsyncGate
    private let finished: AsyncGate
    private let subsequent: ResetCreditSnapshot

    init(started: AsyncGate, release: AsyncGate, finished: AsyncGate, subsequent: ResetCreditSnapshot) {
        self.started = started
        self.release = release
        self.finished = finished
        self.subsequent = subsequent
    }

    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        let index = lock.withLock { () -> Int in
            calls += 1
            return calls
        }
        if index == 1 {
            await started.open()
            await release.wait()
            defer { Task { await finished.open() } }
            try Task.checkCancellation()
            return subsequent
        }
        return subsequent
    }

    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        ResetConsumeResult(outcome: .reset, windowsReset: 1)
    }
}

private final class StubQuotaResetService: QuotaResetServing, @unchecked Sendable {
    private let lock = NSLock()
    private var creditsCalls = 0
    private let creditsResponse: ResetCreditSnapshot
    private let consumeResponse: ResetConsumeResult

    init(creditsResponse: ResetCreditSnapshot, consumeResponse: ResetConsumeResult) {
        self.creditsResponse = creditsResponse
        self.consumeResponse = consumeResponse
    }

    func creditsCallCount() -> Int { lock.withLock { creditsCalls } }

    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        lock.withLock { creditsCalls += 1 }
        return creditsResponse
    }

    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        consumeResponse
    }
}

private final class AuthRetryingQuotaResetService: QuotaResetServing, @unchecked Sendable {
    private let lock = NSLock()
    private let expectedToken: String
    private let expiry: Date
    private var _failConsumeWithNetworkError = false

    var failConsumeWithNetworkError: Bool {
        get { lock.withLock { _failConsumeWithNetworkError } }
        set { lock.withLock { _failConsumeWithNetworkError = newValue } }
    }

    init(expectedToken: String, expiry: Date) {
        self.expectedToken = expectedToken
        self.expiry = expiry
    }

    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        guard accessToken == expectedToken else { throw QuotaResetClientError.unauthorized }
        return ResetCreditSnapshot(
            availableCount: 1,
            credits: [ResetCredit(id: "cred-fresh", resetType: "codex_rate_limits", status: "available", grantedAt: Date(), expiresAt: expiry)],
            fetchedAt: Date()
        )
    }

    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        if failConsumeWithNetworkError {
            throw QuotaResetClientError.transport(.network)
        }
        guard accessToken == expectedToken else { throw QuotaResetClientError.unauthorized }
        return ResetConsumeResult(outcome: .reset, windowsReset: 1)
    }
}

private final class GatedQuotaResetService: QuotaResetServing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let firstCredits: ResetCreditSnapshot
    private let firstStarted: AsyncGate
    private let firstGate: AsyncGate
    private let firstFinished: AsyncGate
    private let subsequentCredits: ResetCreditSnapshot

    init(
        firstCredits: ResetCreditSnapshot,
        firstStarted: AsyncGate,
        firstGate: AsyncGate,
        firstFinished: AsyncGate,
        subsequentCredits: ResetCreditSnapshot
    ) {
        self.firstCredits = firstCredits
        self.firstStarted = firstStarted
        self.firstGate = firstGate
        self.firstFinished = firstFinished
        self.subsequentCredits = subsequentCredits
    }

    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        let index = lock.withLock { () -> Int in
            calls += 1
            return calls
        }
        if index == 1 {
            await firstStarted.open()
            await firstGate.wait()
            await firstFinished.open()
            return firstCredits
        }
        return subsequentCredits
    }

    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        ResetConsumeResult(outcome: .reset, windowsReset: 1)
    }
}

private actor NoopTaskRunner: TaskRunning {
    func runningIDs() async -> Set<UUID> { [] }
    func taskID(forRunID runID: String) async -> UUID? { nil }
    func start(
        task: AutomationTask,
        allowedAliases: [String],
        runID: UUID,
        runNumber: Int?,
        proxyURL: URL,
        supportDir: URL,
        onExit: @escaping @Sendable (UUID, TaskRunner.RunExit) async -> Void
    ) async throws {}
    func stop(taskID: UUID) async {}
    func noteQuotaExhausted(taskID: UUID) async {}
}
