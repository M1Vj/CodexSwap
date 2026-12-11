import Foundation
import XCTest
@testable import SwapKit

final class GatewayProviderQuotaTests: XCTestCase {
    func testClaudeMeasuresWindowsAndDeduplicatesLimits() async throws {
        let fixture = try Fixture(replies: [.json("""
        {
          "five_hour":{"utilization":24.5,"resets_at":"2026-12-11T10:00:00.500Z"},
          "seven_day":{"utilization":101,"resets_at":"2026-12-18T00:00:00Z"},
          "seven_day_sonnet":{"utilization":47},
          "seven_day_opus":{"utilization":-2},
          "seven_day_oauth_apps":{"utilization":4},
          "limits":[{"id":"five_hour","utilization":1},{"id":"seven_day","utilization":1},
                    {"id":"seven_day_sonnet","utilization":0},null,
                    {"id":"extra","label":"Extra","utilization":22},
                    {"id":"extra","label":"Duplicate","utilization":88}]
        }
        """)])
        let account = try fixture.account(provider: " Anthropic ")
        let result = await fixture.refresh(account)
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.providerID, "claude")
        XCTAssertEqual(snapshot.state, .measured)
        XCTAssertEqual(snapshot.buckets.map(\.label), ["5h", "Weekly", "Sonnet", "Opus", "Apps", "Extra"])
        XCTAssertEqual(snapshot.buckets.map(\.usedPercent), [25, 100, 47, 0, 4, 22])
        XCTAssertEqual(snapshot.buckets.map(\.scope), [.accountWide, .accountWide, .modelScoped, .modelScoped, .modelScoped, .modelScoped])
        let fiveHourReset = ISO8601DateFormatter().date(from: "2026-12-11T10:00:00Z")?.addingTimeInterval(0.5)
        XCTAssertEqual(snapshot.buckets[0].resetAt, fiveHourReset)
        XCTAssertEqual(snapshot.buckets[1].resetAt, ISO8601DateFormatter().date(from: "2026-12-18T00:00:00Z"))
        XCTAssertEqual(snapshot.usageWindows.map(\.windowSeconds), [18_000, 604_800, 604_800, 604_800, 604_800, 0])
        let request = try XCTUnwrap(fixture.script.requests.first)
        XCTAssertEqual(request.host, "api.anthropic.com")
        XCTAssertEqual(request.path, "/api/oauth/usage")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.beta, "oauth-2025-04-20")
        XCTAssertTrue(request.hasBearer && request.acceptsJSON)
    }

    func testClaudeHolds401UntilRotationAndForceClearsTheNewHold() async throws {
        let fixture = try Fixture(replies: [.status(401), .status(401), .json(Self.measuredClaude)])
        let account = try fixture.account()
        let first = await fixture.refresh(account)
        XCTAssertEqual(first?.state, .needsLogin)
        XCTAssertEqual(first?.buckets, [])
        try fixture.writeCredential(for: account, lastRefresh: "metadata-only-update")
        let held = await fixture.refresh(account)
        XCTAssertEqual(held, first)
        XCTAssertEqual(fixture.script.requests.count, 1)

        try fixture.writeCredential(for: account, token: "fixture-rotated")
        let rotated = await fixture.refresh(account)
        XCTAssertEqual(rotated?.state, .needsLogin)
        XCTAssertEqual(fixture.script.requests.count, 2)
        let forced = await fixture.refresh(account, force: true)
        XCTAssertEqual(forced?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 3)
    }

    func testClaude429SecondsAndHTTPDateCoverForcedRefreshAndRotation() async throws {
        let date = Date(timeIntervalSince1970: 1_797_004_800)
        let deadline = date.addingTimeInterval(10_000)
        for forceAtDeadline in [false, true] {
            let fixture = try Fixture(
                replies: [
                    .json(Self.measuredClaude),
                    .status(429, headers: ["Retry-After": "2"]),
                    .status(429, headers: ["Retry-After": Self.httpDate(deadline)]),
                    .json(Self.measuredClaude),
                ],
                date: date
            )
            let account = try fixture.account()
            let measured = await fixture.refresh(account)
            fixture.clock.advance(4)
            let limited = await fixture.refresh(account, force: true)
            XCTAssertEqual(limited?.state, .rateLimited)
            XCTAssertEqual(limited?.buckets, measured?.buckets)
            XCTAssertEqual(limited?.fetchedAt, measured?.fetchedAt)
            XCTAssertEqual(limited?.cooldownUntil, date.addingTimeInterval(19))
            let forcedDuringShortCooldown = await fixture.refresh(account, force: true)
            XCTAssertEqual(forcedDuringShortCooldown, limited)
            XCTAssertEqual(fixture.script.requests.count, 2)

            fixture.clock.advance(15)
            let limitedByDate = await fixture.refresh(account, force: true)
            XCTAssertEqual(limitedByDate?.cooldownUntil, deadline)
            XCTAssertEqual(limitedByDate?.buckets, measured?.buckets)

            fixture.clock.advance(9_980)
            for force in [false, true] {
                let held = await fixture.refresh(account, force: force)
                XCTAssertEqual(held, limitedByDate)
            }
            XCTAssertEqual(fixture.script.requests.count, 3)

            fixture.clock.advance(1)
            let afterDeadline = await fixture.refresh(account, force: forceAtDeadline)
            XCTAssertEqual(afterDeadline?.state, .measured)
            XCTAssertEqual(fixture.script.requests.count, 4)
        }
    }

    func testClaudeCredentialMetadataRewriteRetains429AndRotationClearsIt() async throws {
        let fixture = try Fixture(
            replies: [
                .status(429, headers: ["Retry-After": "10000"]),
                .json(Self.measuredClaude),
            ]
        )
        let account = try fixture.account()
        let limited = await fixture.refresh(account)
        XCTAssertEqual(limited?.state, .rateLimited)
        XCTAssertEqual(limited?.cooldownUntil, fixture.clock.now().addingTimeInterval(10_000))
        try fixture.writeCredential(for: account, lastRefresh: "metadata-only-update")
        for force in [false, true] {
            let held = await fixture.refresh(account, force: force)
            XCTAssertEqual(held, limited)
        }
        XCTAssertEqual(fixture.script.requests.count, 1)

        try fixture.writeCredential(for: account, token: "fixture-rotated")
        let rotated = await fixture.refresh(account)
        XCTAssertEqual(rotated?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 2)
    }

    func testClaudeRetryAfterUsesDefaultForInvalidAndPastDeadlines() async throws {
        let date = Date(timeIntervalSince1970: 1_797_004_800)
        for header in ["-1", "invalid", Self.httpDate(date.addingTimeInterval(-1))] {
            let fixture = try Fixture(replies: [.status(429, headers: ["Retry-After": header])], date: date)
            let account = try fixture.account()
            let result = await fixture.refresh(account)
            XCTAssertEqual(result?.cooldownUntil, date.addingTimeInterval(300))
        }
    }

    func testClaudeRejectsRedirectWithoutContactingDestination() async throws {
        let fixture = try Fixture(replies: [
            .redirect(URL(string: "https://redirect.invalid/quota")!), .json(Self.measuredClaude),
        ])
        let account = try fixture.account()
        let snapshot = await fixture.refresh(account)
        XCTAssertEqual(snapshot?.state, .unavailable)
        XCTAssertEqual(fixture.script.requests.map(\.host), ["api.anthropic.com"])
    }

    func testClaudeRejectsOversizedBodyWithoutContentLength() async throws {
        var body = Data(Self.measuredClaude.utf8)
        body.append(Data(repeating: 0x20, count: 512 * 1024 + 1 - body.count))
        let fixture = try Fixture(replies: [.init(body: body)])
        let account = try fixture.account()
        let snapshot = await fixture.refresh(account)
        XCTAssertEqual(snapshot?.state, .unavailable)
    }

    func testAntigravityDecodesEachSummaryEnvelopeAndZeroRemaining() async throws {
        let summary = """
        {"groups":[
            {"name":"Gemini variants","buckets":[
                {"modelId":"gemini-3-flash","remaining":0.8},
                {"displayName":"Gemini 3 Pro","remaining":{"remainingFraction":0.4,"resetTime":"2026-12-12T00:00:00Z"}}]},
            {"displayName":" Claude 4 ","buckets":[{"remainingFraction":0.0}]},
            {"buckets":[{"displayName":" Custom Model ","remainingFraction":0.9},
                        {"displayName":"Invalid","remainingFraction":-0.1},
                        {"displayName":"Boolean","remainingFraction":true},
                        {"displayName":"Missing"}]}]}
        """
        for body in [summary, #"{"response":\#(summary)}"#, #"{"summary":\#(summary)}"#] {
            let fixture = try Fixture(replies: [.json(body)])
            let account = try fixture.account(provider: "antigravity", project: "fixture-project")
            let snapshot = await fixture.refresh(account)
            XCTAssertEqual(snapshot?.buckets.map(\.label), ["Claude", "Gemini Pro", "Gemini Flash", "Custom Model"])
            XCTAssertEqual(snapshot?.buckets.map(\.usedPercent), [100, 60, 20, 10])
            let reset = ISO8601DateFormatter().date(from: "2026-12-12T00:00:00Z")
            XCTAssertEqual(snapshot?.buckets.first(where: { $0.label == "Gemini Pro" })?.resetAt, reset)
            XCTAssertTrue(snapshot?.buckets.allSatisfy { $0.scope == .modelScoped } == true)
            let requests = fixture.script.requests
            XCTAssertEqual(requests.map(\.operation), ["retrieveUserQuotaSummary"])
            XCTAssertEqual(requests.first?.host, "daily-cloudcode-pa.googleapis.com")
            XCTAssertEqual(requests.first?.project, "fixture-project")
            XCTAssertEqual(requests.first?.method, "POST")
            XCTAssertTrue(requests.first?.userAgent?.hasPrefix("antigravity/hub/2.38.0 darwin/") == true)
            XCTAssertTrue(requests.first?.hasBearer == true && requests.first?.acceptsJSON == true)
        }
    }

    func testAntigravitySummaryPreservesIndependentWindowsAndDeduplicatesByID() async throws {
        let fixture = try Fixture(replies: [.json("""
        {"groups":[
            {"name":"Claude","buckets":[
                {"bucketId":"3p-weekly","window":"weekly","remainingFraction":0.8,"resetTime":"2026-12-18T00:00:00Z"},
                {"bucketId":"3p-5h","window":"5h","remainingFraction":0.3,"resetTime":"2026-12-11T10:00:00Z"},
                {"id":"3p-5h","window":"5h","remainingFraction":0.5,"resetTime":"2026-12-11T09:00:00Z"}]},
            {"name":"Gemini Pro","buckets":[{"windowSeconds":86400,"remainingFraction":0.9}]},
            {"name":"Gemini Flash","buckets":[{"remainingFraction":1.0}]}]}
        """)])
        let account = try fixture.account(provider: "antigravity", project: "fixture-project")
        let snapshot = await fixture.refresh(account)
        let buckets = try XCTUnwrap(snapshot?.buckets)
        XCTAssertEqual(buckets.map(\.id), ["3p-5h", "3p-weekly", "gemini_pro:86400", "gemini_flash"])
        XCTAssertEqual(buckets.map(\.label), ["Claude 5h", "Claude Weekly", "Gemini Pro Daily", "Gemini Flash"])
        XCTAssertEqual(buckets.map(\.usedPercent), [70, 20, 10, 0])
        XCTAssertEqual(buckets.map(\.windowSeconds), [18_000, 604_800, 86_400, nil])
        let formatter = ISO8601DateFormatter()
        XCTAssertEqual(buckets.map(\.resetAt), [
            formatter.date(from: "2026-12-11T09:00:00Z"), formatter.date(from: "2026-12-18T00:00:00Z"), nil, nil,
        ])
        XCTAssertEqual(fixture.script.requests.map(\.operation), ["retrieveUserQuotaSummary"])
    }

    func testAntigravityTierTwoChoosesLowestRemainingAndEarliestTiedReset() async throws {
        let fixture = try Fixture(replies: [.json(#"{"groups":[]}"#), .json("""
        {"models":{
          "claude-sonnet":{"quotaInfo":{"remainingFraction":0.7}},
          "claude-opus":{"quotaInfo":{"remainingFraction":0.25,"resetTime":"2026-12-13T00:00:00Z"}},
          "claude-haiku":{"quotaInfo":{"remainingFraction":0.25,"resetTime":"2026-12-12T00:00:00Z"}},
          "gemini-pro-3":{"quotaInfo":{"remainingFraction":0.3}},
          "gemini-flash-3":{"quotaInfo":{"remainingFraction":1.0}},
          "internal-model":{"quotaInfo":{"remainingFraction":0.0}},
          "gemini-unknown":{}
        }}
        """)])
        let account = try fixture.account(provider: "antigravity", project: "fixture-project")
        let snapshot = await fixture.refresh(account)
        XCTAssertEqual(snapshot?.state, .measured)
        XCTAssertEqual(snapshot?.buckets.map(\.label), ["Claude", "Gemini Pro", "Gemini Flash"])
        XCTAssertEqual(snapshot?.buckets.map(\.usedPercent), [75, 70, 0])
        XCTAssertEqual(snapshot?.buckets.first?.resetAt, ISO8601DateFormatter().date(from: "2026-12-12T00:00:00Z"))
        XCTAssertEqual(fixture.script.requests.map(\.operation), ["retrieveUserQuotaSummary", "fetchAvailableModels"])
    }

    func testAntigravityTierThreeVerifiesForbiddenAndAllFullModels() async throws {
        for tierTwo in [Reply.status(403), .json(Self.fullModels)] {
            let fixture = try Fixture(replies: [
                .status(404), tierTwo,
                .json(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0.2},{"modelId":"claude-opus","remainingFraction":0.0}]}"#),
            ])
            let account = try fixture.account(provider: "antigravity", project: "fixture-project")
            let snapshot = await fixture.refresh(account)
            XCTAssertEqual(snapshot?.state, .measured)
            XCTAssertEqual(snapshot?.buckets.map(\.label), ["Claude", "Gemini Pro"])
            XCTAssertEqual(snapshot?.buckets.map(\.usedPercent), [100, 80])
            XCTAssertEqual(fixture.script.requests.map(\.operation), ["retrieveUserQuotaSummary", "fetchAvailableModels", "retrieveUserQuota"])
        }
    }

    func testAntigravityTierTwoAcceptsNearFullReadingWithoutVerification() async throws {
        let fixture = try Fixture(replies: [
            .status(404),
            .json(#"{"models":{"claude-opus":{"quotaInfo":{"remainingFraction":0.996}}}}"#),
            .status(500),
        ])
        let account = try fixture.account(provider: "antigravity", project: "fixture-project")
        let snapshot = await fixture.refresh(account)
        XCTAssertEqual(snapshot?.state, .measured)
        XCTAssertEqual(snapshot?.buckets.map(\.usedPercent), [0])
        XCTAssertEqual(fixture.script.requests.map(\.operation), ["retrieveUserQuotaSummary", "fetchAvailableModels"])
    }

    func testAntigravityTierThreeFailureLeavesUnverifiedModelsUnavailable() async throws {
        for tierTwo in [Reply.status(403), .json(Self.fullModels)] {
            let fixture = try Fixture(replies: [.status(404), tierTwo, .status(500)])
            let account = try fixture.account(provider: "antigravity", project: "fixture-project")
            let snapshot = await fixture.refresh(account)
            XCTAssertEqual(snapshot?.state, .unavailable)
            XCTAssertEqual(snapshot?.buckets, [])
            XCTAssertEqual(fixture.script.requests.map(\.operation), ["retrieveUserQuotaSummary", "fetchAvailableModels", "retrieveUserQuota"])
        }
    }

    func testAntigravityTierThreeOutagePreservesRecentMeasurement() async throws {
        let fixture = try Fixture(replies: [
            .json(Self.measuredSummary), .status(404), .json(Self.fullModels), .status(500),
        ])
        let account = try fixture.account(provider: "antigravity", project: "fixture-project")
        let measured = await fixture.refresh(account)
        XCTAssertEqual(measured?.state, .measured)
        fixture.clock.advance(120)
        let duringOutage = await fixture.refresh(account)
        XCTAssertEqual(duringOutage, measured)
        XCTAssertEqual(fixture.script.requests.map(\.operation), [
            "retrieveUserQuotaSummary", "retrieveUserQuotaSummary", "fetchAvailableModels", "retrieveUserQuota",
        ])
    }

    func testAntigravityDiscoversAndCachesProjectForEachSupportedShape() async throws {
        let discoveryPayloads = [
            #"{"cloudaicompanionProject":"fixture-project"}"#,
            #"{"cloudaicompanionProject":{"id":"fixture-project"}}"#,
            #"{"cloudaicompanionProject":{"projectId":"fixture-project"}}"#,
        ]
        for (index, payload) in discoveryPayloads.enumerated() {
            let fixture = try Fixture(replies: [
                .json(payload), .json(Self.measuredSummary), .json(Self.measuredSummary),
                .json(payload), .json(Self.measuredSummary),
            ])
            let account = try fixture.account(provider: "antigravity", project: index == 0 ? " " : nil)
            let credential = try Data(contentsOf: fixture.credentialURL(for: account))
            let first = await fixture.refresh(account)
            XCTAssertTrue(try Data(contentsOf: fixture.credentialURL(for: account)) == credential)
            try fixture.writeCredential(for: account, lastRefresh: "metadata-only-update")
            let second = await fixture.refresh(account, force: true)
            XCTAssertEqual(first?.state, .measured)
            XCTAssertEqual(second?.state, .measured)
            XCTAssertEqual(fixture.script.requests.map(\.operation), ["loadCodeAssist", "retrieveUserQuotaSummary", "retrieveUserQuotaSummary"])
            XCTAssertTrue(fixture.script.requests.first?.validDiscoveryMetadata == true)
            XCTAssertEqual(fixture.script.requests.dropFirst().map(\.project), ["fixture-project", "fixture-project"])

            try fixture.writeCredential(for: account, token: "fixture-rotated")
            let rotated = await fixture.refresh(account, force: true)
            XCTAssertEqual(rotated?.state, .measured)
            XCTAssertEqual(fixture.script.requests.suffix(2).map(\.operation), ["loadCodeAssist", "retrieveUserQuotaSummary"])
        }
    }

    func testAntigravityAuthorizationAndRateLimitsStopAtEveryTier() async throws {
        let stages: [([Reply], [String], String?)] = [
            ([], ["loadCodeAssist"], nil),
            ([], ["retrieveUserQuotaSummary"], "fixture-project"),
            ([.status(404)], ["retrieveUserQuotaSummary", "fetchAvailableModels"], "fixture-project"),
            ([.status(404), .status(403)], ["retrieveUserQuotaSummary", "fetchAvailableModels", "retrieveUserQuota"], "fixture-project"),
        ]
        for (prefix, expected, project) in stages {
            for (status, state) in [(401, GatewayProviderQuotaState.needsLogin), (429, .rateLimited)] {
                let fixture = try Fixture(replies: prefix + [.status(status)])
                let account = try fixture.account(provider: "antigravity", project: project)
                let snapshot = await fixture.refresh(account)
                XCTAssertEqual(snapshot?.state, state)
                XCTAssertEqual(fixture.script.requests.map(\.operation), expected)
                if status == 429 {
                    XCTAssertEqual(snapshot?.cooldownUntil, fixture.clock.now().addingTimeInterval(300))
                }
            }
        }
    }

    func testRejectsSymlinkedAuthDirectory() async throws {
        let fixture = try Fixture(replies: [])
        let account = try fixture.account()
        let moved = fixture.root.appendingPathComponent("relocated-auth", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.auth, to: moved)
        try FileManager.default.createSymbolicLink(at: fixture.auth, withDestinationURL: moved)
        let snapshot = await fixture.refresh(account)
        XCTAssertEqual(snapshot?.state, .unavailable)
        XCTAssertTrue(fixture.script.requests.isEmpty)
    }

    func testRejectsSymlinkUnsafePermissionsAndInvalidToken() async throws {
        let fixture = try Fixture(replies: [])
        let account = try fixture.account()
        let target = fixture.auth.appendingPathComponent("target.json")
        let file = fixture.credentialURL(for: account)
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let symlink = await fixture.refresh(account)
        XCTAssertEqual(symlink?.state, .unavailable)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: target, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let publicFile = await fixture.refresh(account)
        XCTAssertEqual(publicFile?.state, .unavailable)

        try fixture.writeCredential(for: account, token: "fixture\r\nX-Unwanted: yes")
        let unsafeToken = await fixture.refresh(account)
        XCTAssertEqual(unsafeToken?.state, .unavailable)
        XCTAssertTrue(fixture.script.requests.isEmpty)
    }

    func testIgnoresUnsupportedAndRefusesMissingOrUnsafeCredentialNames() async throws {
        let fixture = try Fixture(replies: [])
        let unsupported = try fixture.account(provider: "codex")
        let missing = GatewayAccount(id: "missing", provider: "claude")
        let unsafe = Fixture.gatewayAccount(name: "../outside.json", provider: "claude")
        let results = await fixture.service.refresh(accounts: [unsupported, missing, unsafe])
        XCTAssertNil(results[unsupported.stableGroupKey])
        XCTAssertEqual(results[missing.stableGroupKey]?.state, .unavailable)
        XCTAssertEqual(results[unsafe.stableGroupKey]?.state, .unavailable)
        XCTAssertTrue(fixture.script.requests.isEmpty)
    }

    func testDiscardsResultWhenCredentialRotatesDuringFetch() async throws {
        let gate = Gate()
        let fixture = try Fixture(replies: [.json(Self.measuredClaude, gate: gate), .json(Self.measuredClaude)])
        let account = try fixture.account()
        let refresh = Task { await fixture.refresh(account) }
        defer { gate.release() }
        await fulfillment(of: [gate.started], timeout: 2)
        try fixture.writeCredential(for: account, token: "fixture-rotated")
        gate.release()
        let discarded = await refresh.value
        XCTAssertNil(discarded)
        let replacement = await fixture.refresh(account)
        XCTAssertEqual(replacement?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 2)
    }

    func testDiscardsInFlightResultWhenAccountDisappears() async throws {
        let gate = Gate()
        let fixture = try Fixture(replies: [.json(Self.measuredClaude, gate: gate)])
        let account = try fixture.account()
        let refresh = Task { await fixture.refresh(account) }
        defer { gate.release() }
        await fulfillment(of: [gate.started], timeout: 2)
        let afterRemoval = await fixture.service.refresh(accounts: [])
        gate.release()
        let discarded = await refresh.value
        XCTAssertTrue(afterRemoval.isEmpty)
        XCTAssertNil(discarded)
    }

    func testCoalescesForcedRefreshesForTheSameMember() async throws {
        let firstGate = Gate()
        let laterGate = Gate()
        let fixture = try Fixture(replies: [
            .json(Self.measuredClaude, gate: firstGate), .json(Self.measuredClaude, gate: laterGate),
        ])
        let account = try fixture.account()
        let other = try fixture.account(name: "other.json")
        let first = Task { await fixture.refresh(account, force: true) }
        defer { firstGate.release(); laterGate.release() }
        await fulfillment(of: [firstGate.started], timeout: 2)
        let later = Task { await fixture.service.refresh(accounts: [account, other], force: true) }
        await fulfillment(of: [laterGate.started], timeout: 2)
        firstGate.release()
        laterGate.release()
        let initial = await first.value
        let coalesced = await later.value
        XCTAssertEqual(initial?.state, .measured)
        XCTAssertEqual(initial, coalesced[account.stableGroupKey])
        XCTAssertEqual(coalesced[other.stableGroupKey]?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 2)
    }

    func testBoundsConcurrentFetchesAcrossMembers() async throws {
        let first = Gate()
        let second = Gate()
        let fixture = try Fixture(replies: [
            .json(Self.measuredClaude, gate: first), .json(Self.measuredClaude, gate: second), .json(Self.measuredClaude),
        ])
        let accounts = try ["one.json", "two.json", "three.json"].map { try fixture.account(name: $0) }
        let batch = Task { await fixture.service.refresh(accounts: accounts) }
        defer { first.release(); second.release() }
        await fulfillment(of: [first.started, second.started], timeout: 2)
        XCTAssertEqual(fixture.script.requests.count, 2)
        first.release()
        second.release()
        let snapshots = await batch.value
        XCTAssertEqual(snapshots.count, 3)
        XCTAssertTrue(snapshots.values.allSatisfy { $0.state == .measured })
    }

    func testPruneCancelsQueuedMemberWhileActiveMembersFinish() async throws {
        let first = Gate()
        let second = Gate()
        let fixture = try Fixture(replies: [
            .json(Self.measuredClaude, gate: first), .json(Self.measuredClaude, gate: second),
        ])
        let accounts = try ["one.json", "two.json", "three.json"].map { try fixture.account(name: $0) }
        let activeAccounts = Array(accounts.prefix(2))
        let activeKeys = Set(activeAccounts.map(\.stableGroupKey))
        let active = Task { await fixture.service.refresh(accounts: activeAccounts) }
        defer { first.release(); second.release() }
        await fulfillment(of: [first.started, second.started], timeout: 2)

        let batch = Task { await fixture.service.refresh(accounts: accounts) }
        let queued = await Self.waitForQueuedFetch(fixture.service)
        XCTAssertTrue(queued)
        await fixture.service.prune(keepingMemberKeys: activeKeys)
        let waitersAfterPrune = await fixture.service.queuedFetchCount
        XCTAssertEqual(waitersAfterPrune, 0)
        XCTAssertEqual(fixture.script.requests.count, 2)

        first.release()
        second.release()
        let activeSnapshots = await active.value
        let snapshots = await batch.value
        XCTAssertEqual(Set(snapshots.keys), activeKeys)
        XCTAssertEqual(snapshots, activeSnapshots)
        XCTAssertTrue(snapshots.values.allSatisfy { $0.state == .measured })
        XCTAssertEqual(fixture.script.requests.count, 2)
    }

    func testCancelAllFinishesActiveAndQueuedFlightsWithoutReplies() async throws {
        let first = Gate()
        let second = Gate()
        let fixture = try Fixture(replies: [
            .json(Self.measuredClaude, gate: first), .json(Self.measuredClaude, gate: second), .json(Self.measuredClaude),
        ])
        let accounts = try ["one.json", "two.json", "three.json"].map { try fixture.account(name: $0) }
        let finished = expectation(description: "cancelled refresh finished with requests still held")
        let batch = Task {
            defer { finished.fulfill() }
            return await fixture.service.refresh(accounts: accounts)
        }
        defer { first.release(); second.release() }
        await fulfillment(of: [first.started, second.started], timeout: 2)
        let queued = await Self.waitForQueuedFetch(fixture.service)
        XCTAssertTrue(queued)

        await fixture.service.cancelAll()
        let waitersAfterCancel = await fixture.service.queuedFetchCount
        XCTAssertEqual(waitersAfterCancel, 0)
        await fulfillment(of: [finished], timeout: 2)
        first.release()
        second.release()
        let cancelled = await batch.value
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertEqual(fixture.script.requests.count, 2)

        let recovered = await fixture.refresh(accounts[2])
        XCTAssertEqual(recovered?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 3)
    }

    func testTTLAndTransientFailurePreserveMeasurementUntilStaleWindowExpires() async throws {
        let fixture = try Fixture(replies: [.json(Self.measuredClaude), .status(500), .status(503), .json(Self.measuredClaude)])
        let account = try fixture.account()
        let measured = await fixture.refresh(account)
        fixture.clock.advance(119)
        let stillFresh = await fixture.refresh(account)
        XCTAssertEqual(stillFresh, measured)
        XCTAssertEqual(fixture.script.requests.count, 1)
        fixture.clock.advance(1)
        let transient = await fixture.refresh(account)
        XCTAssertEqual(transient, measured)
        XCTAssertEqual(fixture.script.requests.count, 2)
        // Background poll within TTL after transient failure does not hammer upstream.
        fixture.clock.advance(30)
        let throttledTransient = await fixture.refresh(account)
        XCTAssertEqual(throttledTransient, measured)
        XCTAssertEqual(fixture.script.requests.count, 2)
        fixture.clock.advance(750)
        let expired = await fixture.refresh(account)
        XCTAssertEqual(expired?.state, .unavailable)
        XCTAssertEqual(expired?.buckets, [])
        XCTAssertEqual(fixture.script.requests.count, 3)
        // Background poll within TTL after unavailable is throttled, while forced refresh retries immediately.
        fixture.clock.advance(30)
        let throttledUnavailable = await fixture.refresh(account)
        XCTAssertEqual(throttledUnavailable?.state, .unavailable)
        XCTAssertEqual(fixture.script.requests.count, 3)
        let forcedRecovery = await fixture.refresh(account, force: true)
        XCTAssertEqual(forcedRecovery?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 4)
    }

    func testGeneralCollapseOverridesPersistAndReconcileOnlyExplicitKeys() throws {
        let fixture = try Fixture(replies: [])
        let url = fixture.root.appendingPathComponent("collapse.json")
        var store = MenuAccountCollapseStore(url: url)
        XCTAssertTrue(store.isCollapsed(key: "recovered", autoCollapse: true))
        XCTAssertFalse(store.toggle(key: "recovered", autoCollapse: true))
        store.setCollapsed(false, for: "unknown", autoCollapse: true)
        store.setCollapsed(false, for: "removed-expanded", autoCollapse: true)
        store.setCollapsed(true, for: "removed-collapsed", autoCollapse: false)
        store.setCollapsed(true, for: "manual", autoCollapse: false)

        var reloaded = MenuAccountCollapseStore(url: url)
        XCTAssertFalse(reloaded.isCollapsed(key: "recovered", autoCollapse: true))
        XCTAssertTrue(reloaded.isCollapsed(key: "manual", autoCollapse: false))
        reloaded.reconcile(confirmedRecoveryKeys: ["recovered", "manual"], removedKeys: ["removed-expanded", "removed-collapsed"])
        store.reload()
        XCTAssertEqual(store.explicitlyExpanded, ["unknown"])
        XCTAssertEqual(store.explicitlyCollapsed, ["manual"])
        XCTAssertTrue(store.isCollapsed(key: "recovered", autoCollapse: true))
        XCTAssertFalse(store.isCollapsed(key: "unknown", autoCollapse: true))
    }

    func testConcurrentCollapseTogglesShareOneFileAcrossBothAPIs() async throws {
        let fixture = try Fixture(replies: [])
        let url = fixture.root.appendingPathComponent("collapse.json")
        let togglesPerStore = 24
        let collapsedCount = await withTaskGroup(of: Int.self) { group in
            group.addTask {
                var store = MenuAccountCollapseStore(url: url)
                return (0..<togglesPerStore).filter { _ in store.toggle(key: "shared", autoCollapse: true) }.count
            }
            group.addTask {
                var store = MenuAccountCollapseStore(url: url)
                return (0..<togglesPerStore).filter { _ in store.toggle(alias: "shared", needsLogin: true, windows: []) }.count
            }
            var count = 0
            for await collapsed in group { count += collapsed }
            return count
        }
        XCTAssertEqual(collapsedCount, togglesPerStore)
        let reloaded = MenuAccountCollapseStore(url: url)
        XCTAssertTrue(reloaded.isCollapsed(key: "shared", autoCollapse: true))
        XCTAssertTrue(reloaded.explicitlyExpanded.isEmpty)
        XCTAssertTrue(reloaded.explicitlyCollapsed.isEmpty)
    }

    func testQuotaDiagnosticsExcludeCredentialAndAccountIdentifiers() async throws {
        let fixture = try Fixture(replies: [.json(Self.measuredClaude), .status(401)])
        let token = "fixture-private-bearer-sentinel"
        let email = "quota-sentinel@example.invalid"
        let accountID = "fixture-private-account-id-sentinel"
        let account = GatewayAccount(
            id: "fixture-private-roster-id-sentinel", provider: "claude", email: email,
            disabled: false, success: nil, failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "fixture-private-credential-sentinel.json", authIndex: nil,
            accountID: accountID
        )
        try fixture.writeCredential(for: account, token: token)
        let measured = await fixture.refresh(account)
        XCTAssertEqual(measured?.state, .measured)
        let unauthorized = await fixture.refresh(account, force: true)
        XCTAssertEqual(unauthorized?.state, .needsLogin)

        let records = fixture.diagnostics.snapshot(component: .quota).records
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.contains { $0.operation == .usageFetch && $0.code == .none })
        XCTAssertTrue(records.contains { $0.operation == .usageFetch && $0.code == .unauthorized })
        let contents = try String(contentsOf: fixture.diagnosticsURL, encoding: .utf8)
        let credentialURL = fixture.credentialURL(for: account)
        for sentinel in [token, email, account.id, accountID, credentialURL.path, credentialURL.lastPathComponent] {
            XCTAssertFalse(contents.contains(sentinel))
        }
    }

    func testPreCancelledRefreshStartsNoFlightsAndDoesNotPruneCache() async throws {
        let fixture = try Fixture(replies: [.json(Self.measuredClaude), .json(Self.measuredClaude)])
        let account = try fixture.account()
        let initial = await fixture.refresh(account)
        XCTAssertEqual(initial?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 1)

        let cancelledTask = Task { () -> [String: GatewayProviderQuotaSnapshot] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.service.refresh(accounts: [], force: true)
        }
        let result = await cancelledTask.value
        XCTAssertEqual(result[account.stableGroupKey]?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 1)
    }

    func testTemporaryCredentialReadFailurePreserves401And429HoldsForSameToken() async throws {
        let fixture = try Fixture(replies: [
            .status(429, headers: ["Retry-After": "120"]),
            .status(401),
            .json(Self.measuredClaude),
        ])
        let account = try fixture.account()
        let url = fixture.credentialURL(for: account)

        // 1. Trigger 429 cooldown.
        let limited = await fixture.refresh(account)
        XCTAssertEqual(limited?.state, .rateLimited)
        XCTAssertEqual(fixture.script.requests.count, 1)

        // 2. Simulate an interrupted/unreadable rewrite (corrupt JSON), then restore the SAME token.
        try Data("{partial".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let unreadable = await fixture.refresh(account)
        XCTAssertEqual(unreadable?.state, .unavailable)
        try fixture.writeCredential(for: account, token: "fixture-token")
        let restoredCooldown = await fixture.refresh(account, force: true)
        XCTAssertEqual(restoredCooldown?.state, .rateLimited)
        XCTAssertEqual(fixture.script.requests.count, 1)

        // 3. After cooldown expires, trigger 401 hold and repeat the interrupted-rewrite sequence.
        fixture.clock.advance(120)
        let needsLogin = await fixture.refresh(account)
        XCTAssertEqual(needsLogin?.state, .needsLogin)
        XCTAssertEqual(fixture.script.requests.count, 2)

        try Data("{partial".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        _ = await fixture.refresh(account)
        try fixture.writeCredential(for: account, token: "fixture-token")
        let restoredLogin = await fixture.refresh(account)
        XCTAssertEqual(restoredLogin?.state, .needsLogin)
        XCTAssertEqual(fixture.script.requests.count, 2)

        // 4. Real token rotation clears the retained hold and measures fresh quota.
        try fixture.writeCredential(for: account, token: "fixture-rotated-token")
        let recovered = await fixture.refresh(account)
        XCTAssertEqual(recovered?.state, .measured)
        XCTAssertEqual(fixture.script.requests.count, 3)
    }

    func testUnreadableCredentialDuringForcedRetryPreserves401Hold() async throws {
        let gate = Gate()
        let fixture = try Fixture(replies: [.status(401), .json(Self.measuredClaude, gate: gate)])
        let account = try fixture.account()
        let url = fixture.credentialURL(for: account)

        let first = await fixture.refresh(account)
        XCTAssertEqual(first?.state, .needsLogin)
        XCTAssertEqual(fixture.script.requests.count, 1)

        // Start a forced retry of the held 401; make the credential unreadable while the flight is in-flight.
        let forced = Task { await fixture.refresh(account, force: true) }
        defer { gate.release() }
        await fulfillment(of: [gate.started], timeout: 2)
        try Data("{partial".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        gate.release()
        let discarded = await forced.value
        XCTAssertNil(discarded)

        // Restoring the SAME token must restore the 401 hold without issuing another automatic request.
        try fixture.writeCredential(for: account, token: "fixture-token")
        let afterRestore = await fixture.refresh(account)
        XCTAssertEqual(afterRestore?.state, .needsLogin)
        XCTAssertEqual(fixture.script.requests.count, 2)
    }

    func testWindowSecondsForLabelHandlesOverflowAndNegativeDurationsSafely() {
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "5h"), 18_000)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "Weekly"), 604_800)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "3d"), 259_200)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "999999999999999999d"), 0)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "999999999999999999h"), 0)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "999999999999999999m"), 0)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "-5h"), 0)
        XCTAssertEqual(UsageWindow.windowSeconds(forLabel: "0d"), 0)
    }

    private static let measuredClaude = #"{"five_hour":{"utilization":36}}"#
    private static let measuredSummary = #"{"groups":[{"name":"Claude","buckets":[{"remainingFraction":0.5}]}]}"#
    private static let fullModels = #"{"models":{"claude-opus":{"quotaInfo":{"remainingFraction":1.0}}}}"#

    private static func waitForQueuedFetch(_ service: GatewayProviderQuotaService) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while clock.now < deadline {
            if await service.queuedFetchCount == 1 { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }
}

private final class Fixture: Sendable {
    let root: URL
    let auth: URL
    let script: Script
    let clock: QuotaTestClock
    let session: URLSession
    let diagnosticsURL: URL
    let diagnostics: DiagnosticsLog
    let service: GatewayProviderQuotaService

    init(
        replies: [Reply],
        date: Date = Date(timeIntervalSince1970: 1_797_004_800)
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = root.appendingPathComponent("auth", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: auth, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        self.root = root
        self.auth = auth
        let script = Script(replies)
        self.script = script
        let clock = QuotaTestClock(date)
        self.clock = clock
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuotaURLProtocol.self]
        configuration.timeoutIntervalForResource = 3
        QuotaURLProtocol.register(script)
        let session = URLSession(configuration: configuration)
        self.session = session
        let diagnosticsURL = root.appendingPathComponent("quota-diagnostics.jsonl")
        let diagnostics = DiagnosticsLog(url: diagnosticsURL)
        self.diagnosticsURL = diagnosticsURL
        self.diagnostics = diagnostics
        self.service = GatewayProviderQuotaService(
            dataDirectory: root, session: session, diagnostics: diagnostics, now: { clock.now() }
        )
    }

    deinit {
        session.invalidateAndCancel()
        QuotaURLProtocol.unregister(script)
        try? FileManager.default.removeItem(at: root)
    }

    static func gatewayAccount(name: String, provider: String) -> GatewayAccount {
        GatewayAccount(
            id: "fixture", provider: provider, email: nil, disabled: false, success: nil, failed: nil,
            recentRequests: [], quota: nil, modelQuotas: [:], credentialName: name, authIndex: nil
        )
    }

    func account(name: String = "credential.json", provider: String = "claude", project: String? = nil) throws -> GatewayAccount {
        let account = Self.gatewayAccount(name: name, provider: provider)
        try writeCredential(for: account, project: project)
        return account
    }

    func credentialURL(for account: GatewayAccount) -> URL {
        auth.appendingPathComponent(account.stableGroupKey)
    }

    func writeCredential(
        for account: GatewayAccount, token: String = "fixture-token", project: String? = nil, lastRefresh: String? = nil
    ) throws {
        var contents = ["access_token": token, "type": GatewayProviderQuotaService.normalizeProviderID(account.provider)]
        contents["project_id"] = project
        contents["last_refresh"] = lastRefresh
        let url = credentialURL(for: account)
        try JSONEncoder().encode(contents).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func refresh(_ account: GatewayAccount, force: Bool = false) async -> GatewayProviderQuotaSnapshot? {
        await service.refresh(accounts: [account], force: force)[account.stableGroupKey]
    }
}

private final class QuotaTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

private final class Gate: @unchecked Sendable {
    let started = XCTestExpectation(description: "stub received the request")
    private let lock = NSLock()
    private var released = false
    private var sendReply: (() -> Void)?

    func hold(_ reply: @escaping () -> Void) {
        let shouldSend = lock.withLock {
            if released { return true }
            sendReply = reply
            return false
        }
        started.fulfill()
        if shouldSend { reply() }
    }

    func release() {
        let reply = lock.withLock {
            released = true
            let reply = sendReply
            sendReply = nil
            return reply
        }
        reply?()
    }
}

private struct Reply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var redirect: URL?
    var gate: Gate?

    static func json(_ body: String, gate: Gate? = nil) -> Self { .init(body: Data(body.utf8), gate: gate) }
    static func status(_ code: Int, headers: [String: String] = [:]) -> Self { .init(status: code, headers: headers) }
    static func redirect(_ url: URL) -> Self {
        .init(status: 302, headers: ["Location": url.absoluteString], redirect: url)
    }
}

private final class Script: @unchecked Sendable {
    struct Request {
        let host: String
        let path: String
        let method: String?
        let beta: String?
        let userAgent: String?
        let hasBearer: Bool
        let acceptsJSON: Bool
        let project: String?
        let validDiscoveryMetadata: Bool

        var operation: String { String(path.split(separator: ":").last ?? "") }

        init(_ request: URLRequest) {
            host = request.url?.host ?? ""
            path = request.url?.path ?? ""
            method = request.httpMethod
            beta = request.value(forHTTPHeaderField: "anthropic-beta")
            userAgent = request.value(forHTTPHeaderField: "User-Agent")
            hasBearer = request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer fixture-") == true
            acceptsJSON = request.value(forHTTPHeaderField: "Accept") == "application/json" &&
                request.value(forHTTPHeaderField: "Content-Type") == "application/json"
            let body = try? JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: Any]
            project = body?["project"] as? String
            validDiscoveryMetadata = (body?["metadata"] as? [String: String]) == [
                "ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI",
            ]
        }

        private static func requestBody(_ request: URLRequest) -> Data {
            if let data = request.httpBody { return data }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            return data
        }
    }

    private let lock = NSLock()
    private let replies: [Reply]
    private var recorded: [Request] = []

    init(_ replies: [Reply]) { self.replies = replies }
    var requests: [Request] { lock.withLock { recorded } }

    func reply(to request: URLRequest) -> Reply? {
        let request = Request(request)
        return lock.withLock {
            let index = recorded.count
            recorded.append(request)
            return replies.indices.contains(index) ? replies[index] : nil
        }
    }
}

private final class QuotaURLProtocol: URLProtocol, @unchecked Sendable {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var script: Script?
    }

    private static let registry = Registry()
    private let stateLock = NSLock()
    private var stopped = false

    static func register(_ script: Script) { registry.lock.withLock { registry.script = script } }

    static func unregister(_ script: Script) {
        registry.lock.withLock {
            if registry.script === script { registry.script = nil }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let script = Self.registry.lock.withLock { Self.registry.script }
        guard let url = request.url, let reply = script?.reply(to: request),
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if let gate = reply.gate {
            gate.hold { [weak self] in self?.send(reply, response: response) }
        } else {
            send(reply, response: response)
        }
    }

    private func send(_ reply: Reply, response: HTTPURLResponse) {
        guard !stateLock.withLock({ stopped }), let client else { return }
        if let url = reply.redirect {
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client.urlProtocol(self, didLoad: reply.body) }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stateLock.withLock { stopped = true } }
}
