import Foundation
import NIO
import NIOHTTP1
import XCTest
@testable import SwapKit

@MainActor
final class GatewayRankingAndIdentityTests: XCTestCase {
    private nonisolated static let managementKey = "synthetic-gateway-management-fixture"
    private nonisolated static let credentialsPath = "/v8/management/credentials"

    // MARK: - CLIProxyAPIClient & GatewayAccount Identity / Plan Decoding

    func testDecodesIDTokenAccountIDAndPlanTypeWithStringFallbackAndSanitization() async throws {
        let overlongAccountID = String(repeating: "a", count: 129)
        let overlongPlanType = String(repeating: "p", count: 33)
        let body = """
        {"files":[
          {"id":"codex-team","type":"codex","email":"user@example.com","account_id":"acct-top-ignored","plan_type":"plus",
           "id_token":{"chatgpt_account_id":"acct-team-1","plan_type":"team"},"priority":0,"disabled":false},
          {"id":"codex-string-jwt","type":"codex","email":"user@example.com","account_id":"acct-plus-2","plan_type":"plus",
           "id_token":"eyJhbGciOiJub25lIn0.synthetic.jwt","priority":3,"disabled":false},
          {"id":"codex-leaked-secret","type":"codex","email":"secret@example.com",
           "account_id":"prefix-\(Self.managementKey)-suffix","plan_type":"\(Self.managementKey)"},
          {"id":"codex-invalid-fields","type":"codex","email":"bad@example.com",
           "id_token":{"chatgpt_account_id":"\(overlongAccountID)","plan_type":"\(overlongPlanType)"}},
          {"id":"codex-controls","type":"codex","email":"ctrl@example.com",
           "account_id":"acct-bad\\nline","plan_type":"team\\u001b"},
          {"id":"codex-empty-idtoken-fallback","type":"codex","email":"k12@example.com",
           "account_id":"acct-k12-5","plan_type":"k12",
           "id_token":{"chatgpt_account_id":"","plan_type":"   "}}
        ]}
        """
        try await withStub([Self.credentialsPath: body]) { endpoint in
            let client = try CLIProxyAPIClient(
                configuration: GatewayConfiguration(endpoint: endpoint),
                managementKey: Self.managementKey
            )
            let snapshot = await client.snapshot()
            XCTAssertEqual(snapshot.status, .reachable)
            XCTAssertEqual(snapshot.accounts.count, 6)

            let team = snapshot.accounts[0]
            XCTAssertEqual(team.accountID, "acct-team-1")
            XCTAssertEqual(team.planType, "team")
            XCTAssertEqual(team.workspacePlanLabel, "Team")

            let stringJWT = snapshot.accounts[1]
            XCTAssertEqual(stringJWT.accountID, "acct-plus-2")
            XCTAssertEqual(stringJWT.planType, "plus")
            XCTAssertEqual(stringJWT.workspacePlanLabel, "Plus")

            let leaked = snapshot.accounts[2]
            XCTAssertNil(leaked.accountID)
            XCTAssertNil(leaked.planType)
            XCTAssertNil(leaked.workspacePlanLabel)

            let overlong = snapshot.accounts[3]
            XCTAssertNil(overlong.accountID)
            XCTAssertNil(overlong.planType)

            let controls = snapshot.accounts[4]
            XCTAssertNil(controls.accountID)
            XCTAssertNil(controls.planType)

            let fallback = snapshot.accounts[5]
            XCTAssertEqual(fallback.accountID, "acct-k12-5")
            XCTAssertEqual(fallback.planType, "k12")
            XCTAssertEqual(fallback.workspacePlanLabel, "K12")

            XCTAssertFalse(String(reflecting: snapshot).contains(Self.managementKey))
        }
    }

    func testFormatPlanLabelAndCustomMirrorCoverKnownAndCustomPlans() {
        XCTAssertEqual(GatewayAccount.formatPlanLabel("team"), "Team")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("PLUS"), "Plus")
        XCTAssertEqual(GatewayAccount.formatPlanLabel(" pro "), "Pro")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("k12"), "K12")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("free"), "Free")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("edu"), "Edu")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("enterprise"), "Enterprise")
        XCTAssertEqual(GatewayAccount.formatPlanLabel("  business  "), "Business")
        XCTAssertNil(GatewayAccount.formatPlanLabel(nil))
        XCTAssertNil(GatewayAccount.formatPlanLabel(""))
        XCTAssertNil(GatewayAccount.formatPlanLabel("   \n\t  "))

        let account = GatewayAccount(
            id: "gw-team-1",
            provider: "codex",
            email: "user@example.com",
            accountID: "acct-team-1",
            planType: "team"
        )
        XCTAssertEqual(account.workspacePlanLabel, "Team")
        let mirrorLabels = Set(account.customMirror.children.compactMap(\.label))
        XCTAssertFalse(mirrorLabels.contains("accountID"))
        XCTAssertTrue(mirrorLabels.contains("hasAccountID"))
        XCTAssertTrue(mirrorLabels.contains("planType"))
        XCTAssertFalse(String(reflecting: account).contains("acct-team-1"))
    }

    // MARK: - SettingsPresentation.matchGatewayAccount

    func testSettingsPresentationPopulatesIdentityAndMatchesGatewayAccounts() throws {
        let plusLocal = Account(
            alias: "user-plus",
            email: "user@example.com",
            accountID: "acct-plus-1",
            planType: "plus",
            priority: 2
        )
        let teamLocal = Account(
            alias: "user-team",
            email: "user@example.com",
            accountID: "acct-team-1",
            planType: "team",
            priority: 1
        )
        let snapshot = EngineSnapshot(
            accounts: [plusLocal, teamLocal],
            activeAlias: "user-plus",
            proxyURL: nil,
            strategy: .priority
        )
        let presentation = SettingsPresentation(snapshot: snapshot)
        XCTAssertEqual(presentation.accounts.map(\.accountID), ["acct-plus-1", "acct-team-1"])
        XCTAssertEqual(presentation.accounts.map(\.planType), ["plus", "team"])

        let gwPlus = GatewayAccount(
            id: "gw-plus", provider: "codex", email: "USER@example.com",
            accountID: "acct-plus-1", planType: "plus"
        )
        let gwTeam = GatewayAccount(
            id: "gw-team", provider: "codex", email: "user@example.com",
            accountID: "acct-team-1", planType: "team"
        )
        let gwClaude = GatewayAccount(
            id: "gw-claude", provider: "claude", email: "user@example.com",
            accountID: "acct-team-1", planType: "team"
        )

        // 1. Same email, distinct Plus vs Team workspaces.
        XCTAssertEqual(
            SettingsPresentation.matchGatewayAccount(for: presentation.accounts[0], in: [gwClaude, gwPlus, gwTeam])?.id,
            "gw-plus"
        )
        XCTAssertEqual(
            SettingsPresentation.matchGatewayAccount(for: presentation.accounts[1], in: [gwClaude, gwPlus, gwTeam])?.id,
            "gw-team"
        )

        // 2. Two users sharing the exact same Team workspace accountID.
        let aliceRow = makeRow(alias: "alice", email: "alice@example.com", accountID: "acct-team-shared", planType: "team")
        let bobRow = makeRow(alias: "bob", email: "bob@example.com", accountID: "acct-team-shared", planType: "team")
        let gwAlice = GatewayAccount(
            id: "gw-alice", provider: "codex", email: "alice@example.com",
            accountID: "acct-team-shared", planType: "team"
        )
        let gwBob = GatewayAccount(
            id: "gw-bob", provider: "codex", email: "bob@example.com",
            accountID: "acct-team-shared", planType: "team"
        )
        XCTAssertEqual(SettingsPresentation.matchGatewayAccount(for: aliceRow, in: [gwAlice, gwBob])?.id, "gw-alice")
        XCTAssertEqual(SettingsPresentation.matchGatewayAccount(for: bobRow, in: [gwAlice, gwBob])?.id, "gw-bob")

        // 3. Verified email + accountID match succeeds even when gateway omits planType.
        let gwVerifiedNoPlan = GatewayAccount(
            id: "gw-verified-noplan", provider: "codex", email: "user@example.com",
            accountID: "acct-team-1", planType: nil
        )
        XCTAssertEqual(
            SettingsPresentation.matchGatewayAccount(for: presentation.accounts[1], in: [gwVerifiedNoPlan])?.id,
            "gw-verified-noplan"
        )

        // 4. Incomplete identity on EITHER row or gateway candidate refuses to bind a writable
        //    chip (uniqueness among loaded credentials is never proof of workspace or member identity).
        let gwPlusNoID = GatewayAccount(id: "gw-plus-noid", provider: "codex", email: "user@example.com", planType: "PLUS")
        let gwTeamNoID = GatewayAccount(id: "gw-team-noid", provider: "codex", email: "user@example.com", planType: "TEAM")
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: presentation.accounts[1], in: [gwPlusNoID, gwTeamNoID])
        )
        let gwIDOnly = GatewayAccount(id: "gw-id-only", provider: "codex", email: nil, accountID: "acct-team-1")
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: presentation.accounts[1], in: [gwIDOnly])
        )
        let soloRowWithID = makeRow(alias: "solo", email: "solo@example.com", accountID: "acct-solo", planType: "plus")
        let gwEmailOnly = GatewayAccount(id: "gw-email-only", provider: "codex", email: "SOLO@example.com")
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: soloRowWithID, in: [gwEmailOnly]))

        // 5. Single-candidate incomplete Team rows stay read-only (`nil`) when row omits accountID
        //    or omits email (could belong to another Team workspace or another Team member).
        let teamRowMissingID = makeRow(alias: "team-no-id", email: "user@example.com", accountID: "", planType: "team")
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: teamRowMissingID, in: [gwTeam]),
            "Team row without workspace accountID must stay read-only even with a single Team candidate"
        )
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: teamRowMissingID, in: [gwTeamNoID])
        )
        let teamRowMissingEmail = makeRow(alias: "team-no-email", email: "", accountID: "acct-team-shared", planType: "team")
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: teamRowMissingEmail, in: [gwAlice]),
            "Team row without email must stay read-only even with a single candidate sharing accountID"
        )
        let legacyEmailOnlyRow = makeRow(alias: "solo-legacy", email: "solo@example.com", accountID: "", planType: nil)
        XCTAssertNil(
            SettingsPresentation.matchGatewayAccount(for: legacyEmailOnlyRow, in: [gwEmailOnly]),
            "Rows without both verified email and workspace accountID must not bind writable chips"
        )

        // 6. Ambiguous duplicate matches return nil rather than guessing.
        let gwDupA = GatewayAccount(id: "gw-dup-a", provider: "codex", email: "dup@example.com", accountID: "acct-dup")
        let gwDupB = GatewayAccount(id: "gw-dup-b", provider: "codex", email: "dup@example.com", accountID: "acct-dup")
        let dupRow = makeRow(alias: "dup", email: "dup@example.com", accountID: "acct-dup", planType: nil)
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: dupRow, in: [gwDupA, gwDupB]))

        // Non-codex only -> nil.
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: presentation.accounts[1], in: [gwClaude]))
    }

    func testMatchGatewayAccountRejectsContradictingFieldsOnPartialSnapshots() {
        let teamRow = makeRow(
            alias: "user-team",
            email: "user@example.com",
            accountID: "acct-team-1",
            planType: "team"
        )
        // Partial snapshot has only the user's Plus workspace (contradicts both accountID and planType).
        let gwPlusOnly = GatewayAccount(
            id: "gw-plus-only",
            provider: "codex",
            email: "user@example.com",
            accountID: "acct-plus-1",
            planType: "plus"
        )
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: teamRow, in: [gwPlusOnly]))

        // Partial snapshot omits accountID but contradicts planType (Plus vs Team).
        let gwPlusNoID = GatewayAccount(
            id: "gw-plus-noid",
            provider: "codex",
            email: "user@example.com",
            accountID: nil,
            planType: "plus"
        )
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: teamRow, in: [gwPlusNoID]))

        // Shared Team account_id across two members: partial snapshot only has Bob (contradicts email).
        let aliceRow = makeRow(
            alias: "alice",
            email: "alice@example.com",
            accountID: "acct-team-shared",
            planType: "team"
        )
        let gwBobOnly = GatewayAccount(
            id: "gw-bob-only",
            provider: "codex",
            email: "bob@example.com",
            accountID: "acct-team-shared",
            planType: "team"
        )
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: aliceRow, in: [gwBobOnly]))

        // Two Team workspaces for the same email: partial snapshot only has workspace #2 (contradicts accountID).
        let gwOtherTeamWorkspace = GatewayAccount(
            id: "gw-team-2",
            provider: "codex",
            email: "user@example.com",
            accountID: "acct-team-2",
            planType: "team"
        )
        XCTAssertNil(SettingsPresentation.matchGatewayAccount(for: teamRow, in: [gwOtherTeamWorkspace]))
    }

    // MARK: - Legacy AccountStore & AppEngine Ranking with Paused Accounts

    func testLegacyAccountStoreAndAppEngineApplyRankingWithPausedAccountsAndExpectedEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "paused-high", email: "p1@example.com", priority: 10, routingEnabled: false))
        await store.upsert(Account(alias: "plus", email: "plus@example.com", priority: 5, routingEnabled: true))
        await store.upsert(Account(alias: "team", email: "team@example.com", priority: 1, routingEnabled: true))
        await store.upsert(Account(alias: "paused-alpha", email: "p2@example.com", priority: 2, routingEnabled: false))
        await store.upsert(Account(alias: "paused-Beta", email: "p3@example.com", priority: 2, routingEnabled: false))
        var archived = Account(alias: "archived-one", email: "arch@example.com", priority: 99, routingEnabled: false)
        archived.archivedAt = Date()
        await store.upsert(archived)

        // Menu bar sends only routingEnabled aliases -> reorders enabled accounts and preserves
        // paused accounts below in priority DESC, then case-insensitive alias order.
        await store.applyRanking(["team", "plus"])
        var all = await store.all().filter { !$0.isArchived }.sorted { $0.priority > $1.priority }
        XCTAssertEqual(all.map(\.alias), ["team", "plus", "paused-high", "paused-alpha", "paused-Beta"])
        XCTAssertEqual(all.map(\.priority), [5, 4, 3, 2, 1])

        // Invalid partial / duplicate / unknown lists are rejected without mutating priorities.
        await store.applyRanking(["plus"])
        await store.applyRanking(["team", "team"])
        await store.applyRanking(["team", "plus", "paused-high"])
        await store.applyRanking(["team", "plus", "unknown"])
        all = await store.all().filter { !$0.isArchived }.sorted { $0.priority > $1.priority }
        XCTAssertEqual(all.map(\.alias), ["team", "plus", "paused-high", "paused-alpha", "paused-Beta"])
        XCTAssertEqual(all.map(\.priority), [5, 4, 3, 2, 1])

        // AppEngine in Legacy mode rejects mismatched expectedEngine without mutating,
        // and cleanly delegates when expectedEngine matches `.legacy`.
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            supportDir: root
        )
        let mismatchError = await engine.applyRanking(["plus", "team"], expectedEngine: .gateway)
        XCTAssertNil(mismatchError)
        all = await store.all().filter { !$0.isArchived }.sorted { $0.priority > $1.priority }
        XCTAssertEqual(all.map(\.alias), ["team", "plus", "paused-high", "paused-alpha", "paused-Beta"])

        let legacyError = await engine.applyRanking(["plus", "team"], expectedEngine: .legacy)
        XCTAssertNil(legacyError)
        all = await store.all().filter { !$0.isArchived }.sorted { $0.priority > $1.priority }
        XCTAssertEqual(all.map(\.alias), ["plus", "team", "paused-high", "paused-alpha", "paused-Beta"])
        XCTAssertEqual(all.map(\.priority), [5, 4, 3, 2, 1])
    }

    // MARK: - GatewayCodexAccounts Dense Ranking & Reordering

    func testApplyRankingElevatesTeamAccountFromZeroToRankOneWithDensePrioritiesAndClearsAffinity() async throws {
        let (root, auth, store) = try fixture()
        let plus = try await addCodexAccount(alias: "plus", fileName: "plus.json", priority: 3, planType: "plus", auth: auth, store: store)
        let team = try await addCodexAccount(alias: "team", fileName: "team.json", priority: 0, planType: "team", auth: auth, store: store)
        let backup = try await addCodexAccount(alias: "backup", fileName: "backup.json", priority: 0, planType: "plus", auth: auth, store: store)
        let claude = GatewayAccount(
            id: "gw-claude", provider: "claude", email: "claude@example.com", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "claude.json", authIndex: "idx-claude"
        )
        let mock = RankingManagementMock(authDirectory: auth, accounts: [plus, team, backup, claude])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        try await source.applyRanking(["team", "plus", "backup"])

        let ordered = await source.all()
        XCTAssertEqual(ordered.map(\.alias), ["team", "plus", "backup"])
        XCTAssertEqual(ordered.map(\.priority), [3, 2, 1])

        let cleared = await mock.clearAffinityNames
        XCTAssertEqual(Set(cleared), Set(["team.json", "plus.json", "backup.json"]))
        XCTAssertFalse(cleared.contains("claude.json"))

        // Re-applying the exact same dense ranking is a no-op with zero management mutations.
        await mock.resetLogs()
        try await source.applyRanking(["team", "plus", "backup"])
        let secondCalls = await mock.setPriorityCalls
        let secondAffinity = await mock.clearAffinityNames
        XCTAssertTrue(secondCalls.isEmpty)
        XCTAssertTrue(secondAffinity.isEmpty)
    }

    func testApplyRankingAcceptsRoutingEnabledSubsetAndPreservesDisabledOrder() async throws {
        let (root, auth, store) = try fixture()
        let pausedA = try await addCodexAccount(alias: "paused-a", fileName: "paused-a.json", priority: 9, disabled: true, auth: auth, store: store)
        let plus = try await addCodexAccount(alias: "plus", fileName: "plus.json", priority: 4, auth: auth, store: store)
        let team = try await addCodexAccount(alias: "team", fileName: "team.json", priority: 0, planType: "team", auth: auth, store: store)
        let pausedB = try await addCodexAccount(alias: "paused-b", fileName: "paused-b.json", priority: 2, disabled: true, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [pausedA, plus, team, pausedB])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Provide only the routing-enabled entries; disabled entries follow in their existing relative order.
        try await source.applyRanking(["team", "plus"])

        let ordered = await source.all()
        XCTAssertEqual(ordered.map(\.alias), ["team", "plus", "paused-a", "paused-b"])
        XCTAssertEqual(ordered.map(\.priority), [4, 3, 2, 1])
    }

    func testApplyRankingRejectsEmptyDuplicateUnknownAndIncompleteAliasLists() async throws {
        let (root, auth, store) = try fixture()
        let plus = try await addCodexAccount(alias: "plus", fileName: "plus.json", priority: 2, auth: auth, store: store)
        let team = try await addCodexAccount(alias: "team", fileName: "team.json", priority: 0, planType: "team", auth: auth, store: store)
        let pausedA = try await addCodexAccount(alias: "paused-a", fileName: "paused-a.json", priority: 0, disabled: true, auth: auth, store: store)
        let pausedB = try await addCodexAccount(alias: "paused-b", fileName: "paused-b.json", priority: 0, disabled: true, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [plus, team, pausedA, pausedB])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let invalidInputs: [[String]] = [
            [],
            ["plus", "plus"],
            ["plus", "team", "unknown"],
            ["plus"], // omits routing-enabled "team"
            ["plus", "team", "paused-a"], // omits one of the two disabled entries
        ]
        for input in invalidInputs {
            do {
                try await source.applyRanking(input)
                XCTFail("Expected accountConflict for \(input)")
            } catch let error as GatewayError {
                XCTAssertEqual(error, .accountConflict)
            }
        }
        let calls = await mock.setPriorityCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testApplyRankingPreservesPinWhenTopUnchangedAndClearsPinWhenTopMoves() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        let pinResult = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinResult, .pinned(alias: "alpha", priority: 1))
        await mock.resetLogs()

        // Keep pinned alpha at #1 while swapping gamma above beta.
        try await source.applyRanking(["alpha", "gamma", "beta"])

        let afterKeep = await source.all()
        XCTAssertEqual(afterKeep.map(\.alias), ["alpha", "gamma", "beta"])
        XCTAssertEqual(afterKeep.map(\.priority), [4, 2, 1])
        let pinnedStill = await source.pinnedAlias()
        XCTAssertEqual(pinnedStill, "alpha")
        let keptRecord = try JSONDecoder().decode(GatewayPinRecord.self, from: Data(contentsOf: pinURL))
        XCTAssertEqual(keptRecord, GatewayPinRecord(credentialName: "alpha.json", previousPriority: 3, pinnedPriority: 4))

        // Move gamma to #1 -> clears pin and assigns dense 3, 2, 1.
        await mock.resetLogs()
        try await source.applyRanking(["gamma", "alpha", "beta"])

        let afterMove = await source.all()
        XCTAssertEqual(afterMove.map(\.alias), ["gamma", "alpha", "beta"])
        XCTAssertEqual(afterMove.map(\.priority), [3, 2, 1])
        let pinnedAfterMove = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterMove)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
    }

    func testApplyRankingRollsBackMutatedPrioritiesAndPreservesPinOnMidBatchError() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let team = try await addCodexAccount(alias: "team", fileName: "team.json", priority: 0, planType: "team", auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, team])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        let pinned = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinned, .pinned(alias: "alpha", priority: 2))
        let originalPinData = try Data(contentsOf: pinURL)
        await mock.resetLogs()

        // Drag team to #1 and swap beta/alpha: targets are team=3, beta=2, alpha=1.
        // Fail on the final write (alpha -> 1) so team and beta must roll back.
        await mock.setPriorityHook { name, priority in
            if name == "alpha.json" && priority == 1 {
                throw GatewayError.unavailable
            }
        }

        do {
            try await source.applyRanking(["team", "beta", "alpha"])
            XCTFail("Expected unavailable error on mid-batch failure")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }

        // team (0->3) and beta (1->2) must be rolled back to 0 and 1; alpha stays 2; pin stays intact.
        let restored = await source.all()
        XCTAssertEqual(restored.map(\.alias), ["alpha", "beta", "team"])
        XCTAssertEqual(restored.map(\.priority), [2, 1, 0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        XCTAssertEqual(try Data(contentsOf: pinURL), originalPinData)
        let pinnedStill = await source.pinnedAlias()
        XCTAssertEqual(pinnedStill, "alpha")
    }

    func testReorderAccountClampsIndicesSkipsNoOpAndMovesTeamAccount() async throws {
        let (root, auth, store) = try fixture()
        let plus = try await addCodexAccount(alias: "plus", fileName: "plus.json", priority: 5, planType: "plus", auth: auth, store: store)
        let team = try await addCodexAccount(alias: "team", fileName: "team.json", priority: 0, planType: "team", auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [plus, team])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // No-op when already at index 0 -> zero management calls.
        try await source.reorderAccount("plus", toIndex: 0)
        let noopCalls = await mock.setPriorityCalls
        XCTAssertTrue(noopCalls.isEmpty)

        // Clamp negative target index to 0 -> elevates team to #1 with dense 2, 1.
        try await source.reorderAccount("team", toIndex: -10)
        var ordered = await source.all()
        XCTAssertEqual(ordered.map(\.alias), ["team", "plus"])
        XCTAssertEqual(ordered.map(\.priority), [2, 1])

        // Clamp large target index to last -> moves team back to #2.
        try await source.reorderAccount("team", toIndex: 99)
        ordered = await source.all()
        XCTAssertEqual(ordered.map(\.alias), ["plus", "team"])
        XCTAssertEqual(ordered.map(\.priority), [2, 1])

        // Unknown alias throws accountNotFound.
        do {
            try await source.reorderAccount("missing", toIndex: 0)
            XCTFail("Expected accountNotFound")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .accountNotFound)
        }
    }

    func testReconcileAssignsNonZeroPriorityToFreshNonDuplicateTeamAccountBestEffort() async throws {
        let (root, auth, store) = try fixture()
        let plus = try await addCodexAccount(alias: "plus", fileName: "plus.json", priority: 5, planType: "plus", auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [plus])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // 1. Fresh non-duplicate Team account when existing enabled account has priority 5 -> assigned 4 (minPositive - 1).
        let beforeTeam1 = await source.credentialFileNames()
        let team1File = "team-1.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(team1File),
            accountID: "acct-team-1",
            userID: "user-team-1",
            email: "team1@example.com",
            planType: "team",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-team-1", provider: "codex", email: "team1@example.com", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: team1File, authIndex: "idx-team-1",
            accountID: "acct-team-1", planType: "team"
        ))

        let removed1 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeTeam1)
        XCTAssertEqual(removed1, 0)
        let team1After = await source.account("team1")
        XCTAssertEqual(team1After?.priority, 4)

        // 2. When minPositive is 1, fresh non-duplicate Team account still gets priority 1 (not 0).
        try updateCredentialPriority(auth.appendingPathComponent(team1File), priority: 1)
        await mock.setAccountPriority(name: team1File, priority: 1)
        let beforeTeam2 = await source.credentialFileNames()
        let team2File = "team-2.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(team2File),
            accountID: "acct-team-2",
            userID: "user-team-2",
            email: "team2@example.com",
            planType: "team",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-team-2", provider: "codex", email: "team2@example.com", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: team2File, authIndex: "idx-team-2",
            accountID: "acct-team-2", planType: "team"
        ))

        let removed2 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeTeam2)
        XCTAssertEqual(removed2, 0)
        let team2After = await source.account("team2")
        XCTAssertEqual(team2After?.priority, 1)

        // 3. Optional default-priority failure is strictly best-effort and never fails sign-in reconciliation.
        let beforeTeam3 = await source.credentialFileNames()
        let team3File = "team-3.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(team3File),
            accountID: "acct-team-3",
            userID: "user-team-3",
            email: "team3@example.com",
            planType: "team",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-team-3", provider: "codex", email: "team3@example.com", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: team3File, authIndex: "idx-team-3",
            accountID: "acct-team-3", planType: "team"
        ))
        await mock.setPriorityHook { name, _ in
            if name == team3File { throw GatewayError.unavailable }
        }

        let removed3 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeTeam3)
        XCTAssertEqual(removed3, 0)
        let team3After = await source.account("team3")
        XCTAssertEqual(team3After?.priority, 0)
    }

    func testReorderAccountUsesCaseInsensitiveAliasTieBreakingAtZeroPriority() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let work = try await addCodexAccount(alias: "Work", fileName: "work.json", priority: 0, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, work])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let initial = await source.all()
        XCTAssertEqual(initial.map(\.alias), ["alpha", "Work"])

        try await source.reorderAccount("Work", toIndex: 0)
        let reordered = await source.all()
        XCTAssertEqual(reordered.map(\.alias), ["Work", "alpha"])
        XCTAssertEqual(reordered.map(\.priority), [2, 1])
    }

    func testReconcileFreshTeamDefaultPriorityOnEmptyAllZeroAndPinnedAtOne() async throws {
        // (a) Empty / fresh roster -> first Team sign-in gets priority 1.
        do {
            let (root, auth, store) = try fixture()
            let mock = RankingManagementMock(authDirectory: auth, accounts: [])
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
            let before = await source.credentialFileNames()
            XCTAssertTrue(before.isEmpty)

            let teamFile = "fresh-team.json"
            try writeCodexCredentialFile(
                auth.appendingPathComponent(teamFile),
                accountID: "acct-fresh-team",
                userID: "user-fresh-team",
                email: "freshteam@example.com",
                planType: "team",
                priority: 0
            )
            await mock.addAccount(GatewayAccount(
                id: "gw-fresh-team", provider: "codex", email: "freshteam@example.com", disabled: false,
                success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
                priority: 0, credentialName: teamFile, authIndex: "idx-fresh-team",
                accountID: "acct-fresh-team", planType: "team"
            ))

            let removed = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: before)
            XCTAssertEqual(removed, 0)
            let after = await source.account("freshteam")
            XCTAssertEqual(after?.priority, 1)
        }

        // (b) All-zero roster with no pin -> new Team sign-in gets priority 1.
        do {
            let (root, auth, store) = try fixture()
            let existing = try await addCodexAccount(alias: "existing", fileName: "existing.json", priority: 0, planType: "plus", auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [existing])
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
            let before = await source.credentialFileNames()

            let teamFile = "new-team.json"
            try writeCodexCredentialFile(
                auth.appendingPathComponent(teamFile),
                accountID: "acct-new-team",
                userID: "user-new-team",
                email: "newteam@example.com",
                planType: "team",
                priority: 0
            )
            await mock.addAccount(GatewayAccount(
                id: "gw-new-team", provider: "codex", email: "newteam@example.com", disabled: false,
                success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
                priority: 0, credentialName: teamFile, authIndex: "idx-new-team",
                accountID: "acct-new-team", planType: "team"
            ))

            let removed = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: before)
            XCTAssertEqual(removed, 0)
            let after = await source.account("newteam")
            XCTAssertEqual(after?.priority, 1)
        }

        // (c) Active verified pin at pinnedPriority == 1 -> fresh Team sign-in does NOT tie or invalidate gateway-pin.json.
        do {
            let (root, auth, store) = try fixture()
            let pinnedAcct = try await addCodexAccount(alias: "pinned", fileName: "pinned.json", priority: 0, planType: "plus", auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [pinnedAcct])
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
            let pinURL = root.appendingPathComponent("gateway-pin.json")

            let pinResult = try await source.togglePin(alias: "pinned")
            XCTAssertEqual(pinResult, .pinned(alias: "pinned", priority: 1))
            let before = await source.credentialFileNames()

            let teamFile = "pinned-team.json"
            try writeCodexCredentialFile(
                auth.appendingPathComponent(teamFile),
                accountID: "acct-pinned-team",
                userID: "user-pinned-team",
                email: "teamtwo@example.com",
                planType: "team",
                priority: 0
            )
            await mock.addAccount(GatewayAccount(
                id: "gw-pinned-team", provider: "codex", email: "teamtwo@example.com", disabled: false,
                success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
                priority: 0, credentialName: teamFile, authIndex: "idx-pinned-team",
                accountID: "acct-pinned-team", planType: "team"
            ))

            let removed = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: before)
            XCTAssertEqual(removed, 0)
            let teamAfter = await source.account("teamtwo")
            XCTAssertEqual(teamAfter?.priority, 0, "must not tie an active pin at priority 1")
            let pinnedAlias = await source.pinnedAlias()
            XCTAssertEqual(pinnedAlias, "pinned")
            XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        }
    }

    func testApplyRankingDetectsConcurrentRosterAdditionDuringManagementFetch() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
        await mock.setSessionHook { [auth] in
            // Concurrently add a third credential on disk while managementProvider() runs.
            let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"acct-gamma","sub":"user-gamma"}"#.utf8)
            let token = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
            let payload: [String: Any] = [
                "type": "codex",
                "email": "gamma@example.com",
                "account_id": "acct-gamma",
                "access_token": token,
                "refresh_token": "synthetic-unused",
                "priority": 0,
                "disabled": false,
            ]
            let bytes = try JSONSerialization.data(withJSONObject: payload)
            let url = auth.appendingPathComponent("gamma.json")
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        do {
            try await source.applyRanking(["beta", "alpha"])
            XCTFail("Expected accountConflict when roster changed during managementProvider()")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .accountConflict)
        }
        let calls = await mock.setPriorityCalls
        XCTAssertTrue(calls.isEmpty, "no priority writes may execute after membership TOCTOU mismatch")
    }

    func testApplyRankingWritesWhenDiskAndLivePrioritiesDisagree() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
        // Live snapshot says alpha has priority 0 while disk still has 2.
        await mock.setAccountPriority(name: "alpha.json", priority: 0)
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        try await source.applyRanking(["alpha", "beta"])
        let calls = await mock.setPriorityCalls
        XCTAssertEqual(calls, [.init(name: "alpha.json", priority: 2)])
    }

    func testApplyRankingRollsBackUncertainFailingWriteAndReportsIncompleteRollback() async throws {
        // (1) Uncertain remote failure: server persists target priority BEFORE throwing -> rollback restores failing item too!
        do {
            let (root, auth, store) = try fixture()
            let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
            let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

            await mock.setPostPersistHook { name, priority in
                if name == "alpha.json" && priority == 1 {
                    throw GatewayError.unavailable
                }
            }

            do {
                try await source.applyRanking(["beta", "alpha"])
                XCTFail("Expected unavailable error")
            } catch let error as GatewayError {
                XCTAssertEqual(error, .unavailable)
            }

            let restored = await source.all()
            XCTAssertEqual(restored.map(\.alias), ["alpha", "beta"])
            XCTAssertEqual(restored.map(\.priority), [2, 1])
            let calls = await mock.setPriorityCalls
            // beta -> 2, alpha -> 1 (threw after persisting), rollback alpha -> 2, rollback beta -> 1
            XCTAssertEqual(calls, [
                .init(name: "beta.json", priority: 2),
                .init(name: "alpha.json", priority: 1),
                .init(name: "alpha.json", priority: 2),
                .init(name: "beta.json", priority: 1),
            ])
        }

        // (2) Failed compensating rollback must throw rankingRollbackIncomplete reporting unrecovered aliases.
        do {
            let (root, auth, store) = try fixture()
            let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
            let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

            await mock.setPriorityHook { name, priority in
                // Fail alpha -> 1 and also fail every rollback write afterwards.
                if name == "alpha.json" || (name == "beta.json" && priority == 1) {
                    throw GatewayError.unavailable
                }
            }

            do {
                try await source.applyRanking(["beta", "alpha"])
                XCTFail("Expected rankingRollbackIncomplete error")
            } catch let error as GatewayCodexAccountsError {
                guard case let .rankingRollbackIncomplete(_, unrecoveredAliases) = error else {
                    return XCTFail("Unexpected error case: \(error)")
                }
                XCTAssertEqual(Set(unrecoveredAliases), Set(["alpha", "beta"]))
                let description = error.errorDescription ?? ""
                XCTAssertTrue(description.contains("alpha"))
                XCTAssertTrue(description.contains("beta"))
            }
        }
    }

    func testApplyRankingWritePinRecordFailureRollsBackPriorities() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        _ = try await source.togglePin(alias: "alpha")
        await mock.resetLogs()

        let pinURL = root.appendingPathComponent("gateway-pin.json")
        // Replace gateway-pin.json with a directory after the priority writes complete so
        // writePinRecord's atomic rename fails with EISDIR and triggers priority rollback.
        await mock.setPostPersistHook { name, _ in
            if name == "beta.json" {
                try? FileManager.default.removeItem(at: pinURL)
                try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
            }
        }
        defer { try? FileManager.default.removeItem(at: pinURL) }

        do {
            // Keeps alpha pinned at #1, which raises alpha from 1 -> 4 and writes updated pin record.
            try await source.applyRanking(["alpha", "gamma", "beta"])
            XCTFail("Expected settingsUnavailable when gateway-pin.json cannot be written")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }

        // All mutated priorities must be rolled back to pre-call state (alpha=1, beta=0, gamma=0).
        let restored = await source.all()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: restored.map { ($0.alias, $0.priority) }), [
            "alpha": 1,
            "beta": 0,
            "gamma": 0,
        ])
    }

    func testApplyRankingClearsSessionAffinityAcrossAllCodexPeersIncludingUnmutated() async throws {
        let (root, auth, store) = try fixture()
        let first = try await addCodexAccount(alias: "first", fileName: "first.json", priority: 3, auth: auth, store: store)
        let second = try await addCodexAccount(alias: "second", fileName: "second.json", priority: 2, auth: auth, store: store)
        let third = try await addCodexAccount(alias: "third", fileName: "third.json", priority: 1, auth: auth, store: store)
        let claude = GatewayAccount(
            id: "gw-claude", provider: "claude", email: "claude@example.com", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "claude.json", authIndex: "idx-claude"
        )
        let mock = RankingManagementMock(authDirectory: auth, accounts: [first, second, third, claude])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Swap only first & second; third stays at priority 1 (unmutated) yet must still have affinity cleared.
        try await source.applyRanking(["second", "first", "third"])

        let setCalls = await mock.setPriorityCalls
        XCTAssertEqual(Set(setCalls.map(\.name)), Set(["second.json", "first.json"]))
        let cleared = await mock.clearAffinityNames
        XCTAssertEqual(Set(cleared), Set(["first.json", "second.json", "third.json"]))
        XCTAssertFalse(cleared.contains("claude.json"))
    }

    func testApplyRankingRejectsEnabledPausedSwapDuringManagementProvider() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 3, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 2, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 1, disabled: true, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        await mock.setSessionHook { [auth] in
            // Flip beta -> paused and gamma -> enabled while managementProvider() is suspended.
            for (name, disabled) in [("beta.json", true), ("gamma.json", false)] {
                let url = auth.appendingPathComponent(name)
                if var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] {
                    json["disabled"] = disabled
                    let bytes = try JSONSerialization.data(withJSONObject: json)
                    try bytes.write(to: url, options: .atomic)
                }
            }
        }
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        do {
            try await source.applyRanking(["beta", "alpha"])
            XCTFail("Expected accountConflict when routing-enabled subset changed during managementProvider()")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .accountConflict)
        }
        let calls = await mock.setPriorityCalls
        XCTAssertTrue(calls.isEmpty, "no priority writes may execute after enabled/paused subset swap")
    }

    func testApplyRankingWithPreExistingDiskLiveDriftAndMidBatchErrorReportsIncompleteRollback() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let driftMock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        // Simulate pre-existing disk/live drift on alpha: disk=2, live=0.
        await driftMock.setAccountPriority(name: "alpha.json", priority: 0)
        // First write (alpha -> 3) succeeds; second write (beta -> 2) fails, triggering rollback.
        await driftMock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 2 {
                throw GatewayError.unavailable
            }
        }
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: driftMock.provider)

        do {
            try await source.applyRanking(["alpha", "beta", "gamma"])
            XCTFail("Expected rankingRollbackIncomplete because pre-existing (2, 0) drift on alpha cannot be split-restored")
        } catch let error as GatewayCodexAccountsError {
            guard case let .rankingRollbackIncomplete(_, unrecoveredAliases) = error else {
                return XCTFail("Unexpected error case: \(error)")
            }
            XCTAssertTrue(unrecoveredAliases.contains("alpha"))
        }
        let calls = await driftMock.setPriorityCalls
        XCTAssertTrue(calls.contains(.init(name: "alpha.json", priority: 3)))
        XCTAssertTrue(calls.contains(.init(name: "alpha.json", priority: 0)))
    }

    func testApplyRankingWritePinRecordAndRollbackDoubleFaultReportsIncompleteRollback() async throws {
        final class LockedFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        _ = try await source.togglePin(alias: "alpha")
        await mock.resetLogs()

        let pinURL = root.appendingPathComponent("gateway-pin.json")
        let failRollbacks = LockedFlag()
        await mock.setPostPersistHook { name, _ in
            if name == "beta.json" {
                try? FileManager.default.removeItem(at: pinURL)
                try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
                failRollbacks.set(true)
            }
        }
        await mock.setPriorityHook { _, _ in
            if failRollbacks.get() {
                throw GatewayError.unavailable
            }
        }
        defer { try? FileManager.default.removeItem(at: pinURL) }

        do {
            try await source.applyRanking(["alpha", "gamma", "beta"])
            XCTFail("Expected rankingRollbackIncomplete when both writePinRecord and compensating rollback fail")
        } catch let error as GatewayCodexAccountsError {
            guard case let .rankingRollbackIncomplete(_, unrecoveredAliases) = error else {
                return XCTFail("Unexpected error case: \(error)")
            }
            XCTAssertEqual(Set(unrecoveredAliases), Set(["alpha", "beta", "gamma"]))
        }
    }

    func testAppEngineGatewayModeApplyRankingForwardsIncompleteRollbackDescription() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
        await mock.setPriorityHook { name, priority in
            if name == "alpha.json" || (name == "beta.json" && priority == 1) {
                throw GatewayError.unavailable
            }
        }
        let gatewaySource = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            configManager: CodexConfigManager(codexHome: root, supportDir: root),
            supportDir: root,
            gatewayAccounts: gatewaySource
        )

        let errorMessage = await engine.applyRanking(["beta", "alpha"], expectedEngine: .gateway)
        let message = try XCTUnwrap(errorMessage)
        XCTAssertTrue(message.contains("could not be rolled back"), "Got: \(message)")
        XCTAssertTrue(message.contains("alpha") && message.contains("beta"), "Got: \(message)")
    }

    func testVerifyAuthoritativeRoutingStateEnforcesLiveReachabilityParityAndPendingRecovery() async throws {
        // 1. Reachable gateway with unrecovered rollback priority keeps automatic verification false
        //    until expected priorities are restored OR explicit adoption verifies disk == live parity.
        do {
            let (root, auth, store) = try fixture()
            let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
            let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
            await mock.setPriorityHook { name, priority in
                if name == "alpha.json" || (name == "beta.json" && priority == 1) {
                    throw GatewayError.unavailable
                }
            }
            let gatewaySource = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
            let engine = AppEngine(
                store: store,
                settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
                configManager: CodexConfigManager(codexHome: root, supportDir: root),
                supportDir: root,
                gatewayAccounts: gatewaySource
            )

            let errorMessage = await engine.applyRanking(["beta", "alpha"], expectedEngine: .gateway)
            XCTAssertNotNil(errorMessage)

            // Gateway is reachable and disk == live both say beta=2, alpha=2, yet beta was NOT restored to 1!
            let autoVerifyWhileUnrecovered = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertFalse(autoVerifyWhileUnrecovered, "Reachable gateway with unrecovered priority must NOT auto-clear recovery gate")

            // Introduce disk-vs-live drift on beta -> EVEN explicitAdoption: true must refuse!
            await mock.setAccountPriority(name: "beta.json", priority: 1)
            let explicitVerifyWithDrift = await engine.verifyAuthoritativeRoutingState(explicitAdoption: true)
            XCTAssertFalse(explicitVerifyWithDrift, "Disk/live priority mismatch must block even explicit adoption")

            // Unreachable gateway probe -> BOTH automatic and explicit adoption refuse!
            await mock.setSessionHook { throw GatewayError.unavailable }
            let autoWhileOffline = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            let explicitWhileOffline = await engine.verifyAuthoritativeRoutingState(explicitAdoption: true)
            XCTAssertFalse(autoWhileOffline)
            XCTAssertFalse(explicitWhileOffline)

            // Restore live reachability AND restore disk beta.json back to expected priority 1 -> automatic verification succeeds!
            await mock.setSessionHook(nil)
            try updateCredentialPriority(auth.appendingPathComponent("beta.json"), priority: 1)
            let autoVerifyAfterRepair = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertTrue(autoVerifyAfterRepair, "Verified restoration matching expected priorities must clear recovery gate")
        }

        // 2. Pre-existing drift incomplete rollback requires explicit adoption (even when disk == live matches)
        //    and unlocks only once explicit adoption confirms live reachability and disk == live parity.
        do {
            let (root, auth, store) = try fixture()
            let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
            let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
            let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
            let driftMock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
            await driftMock.setAccountPriority(name: "alpha.json", priority: 0)
            await driftMock.setPriorityHook { name, priority in
                if name == "beta.json" && priority == 2 {
                    throw GatewayError.unavailable
                }
            }
            let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: driftMock.provider)
            do {
                try await source.applyRanking(["alpha", "beta", "gamma"])
                XCTFail("Expected rankingRollbackIncomplete")
            } catch is GatewayCodexAccountsError {}

            // After rollback wrote alpha=0 to both disk and live, disk == live agrees, yet
            // automatic verification must stay false because pre-existing split could not be restored.
            let autoVerify = await source.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertFalse(autoVerify, "Pre-existing drift rollback must require explicit user adoption")

            // Explicit Refresh Usage adoption verifies reachability + disk == live parity and unlocks!
            let explicitVerify = await source.verifyAuthoritativeRoutingState(explicitAdoption: true)
            XCTAssertTrue(explicitVerify, "Explicit adoption on consistent reachable state must unlock")
        }

        // 3. First-pin apply-then-error (both disk & live reflect promoted priority, no pin record)
        //    and unpin apply-then-error MUST stay fenced until repaired or explicitly adopted,
        //    and unreadable/empty disk directory MUST fail closed even for explicit adoption.
        do {
            let (root, auth, store) = try fixture()
            let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 1, auth: auth, store: store)
            let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 2, auth: auth, store: store)
            let mock = RankingManagementMock(authDirectory: auth, accounts: [alpha, beta])
            let gatewaySource = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
            let engine = AppEngine(
                store: store,
                settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
                configManager: CodexConfigManager(codexHome: root, supportDir: root),
                supportDir: root,
                gatewayAccounts: gatewaySource
            )

            // First pin persists alpha=3 on both disk & live, throws, AND fails compensating rollback back to 1.
            await mock.setPostPersistHook { name, priority in
                if name == "alpha.json" && priority == 3 {
                    throw GatewayError.unavailable
                }
            }
            await mock.setPriorityHook { name, priority in
                if name == "alpha.json" && priority == 1 {
                    throw GatewayError.unavailable
                }
            }
            let pinError = await engine.toggleStickyAccount("alpha", expectedEngine: .gateway)
            XCTAssertNotNil(pinError)

            // Clear fault hooks; disk == live both say alpha=3, yet read-only verification MUST stay false!
            await mock.setPostPersistHook(nil)
            await mock.setPriorityHook(nil)
            let readOnlyAfterFirstPinFault = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertFalse(readOnlyAfterFirstPinFault, "First-pin apply-then-error must NOT auto-clear when priority stays promoted")

            // Read-only canExplicitlyAdopt check returns true without consuming pendingRecovery.
            let canAdopt = await engine.canExplicitlyAdoptGatewayRoutingState()
            XCTAssertTrue(canAdopt)
            let stillFencedAfterCheck = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertFalse(stillFencedAfterCheck, "canExplicitlyAdopt must remain read-only")

            // Simulate empty/unreadable disk directory while live gateway has accounts -> fail closed!
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: auth.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: auth.path) }
            let emptyDiskReadOnly = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            let emptyDiskCanAdopt = await engine.canExplicitlyAdoptGatewayRoutingState()
            let emptyDiskExplicit = await engine.verifyAuthoritativeRoutingState(explicitAdoption: true)
            XCTAssertFalse(emptyDiskReadOnly)
            XCTAssertFalse(emptyDiskCanAdopt)
            XCTAssertFalse(emptyDiskExplicit)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: auth.path)

            // Repair alpha back to expected prior priority 1 -> automatic verification unlocks!
            try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 1)
            await mock.setAccountPriority(name: "alpha.json", priority: 1)
            let unlockedAfterRepair = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertTrue(unlockedAfterRepair)

            // Now pin alpha cleanly, then fault unpin with apply-then-error + failed rollback.
            let cleanPinErr = await engine.toggleStickyAccount("alpha", expectedEngine: .gateway)
            XCTAssertNil(cleanPinErr)
            await mock.setPostPersistHook { name, priority in
                if name == "alpha.json" && priority == 1 {
                    throw GatewayError.unavailable
                }
            }
            await mock.setPriorityHook { name, priority in
                if name == "alpha.json" && priority == 3 {
                    throw GatewayError.unavailable
                }
            }
            let unpinErr = await engine.toggleStickyAccount("alpha", expectedEngine: .gateway)
            XCTAssertNotNil(unpinErr)
            await mock.setPostPersistHook(nil)
            await mock.setPriorityHook(nil)
            let readOnlyAfterUnpinFault = await engine.verifyAuthoritativeRoutingState(explicitAdoption: false)
            XCTAssertFalse(readOnlyAfterUnpinFault, "Unpin apply-then-error must stay fenced until repaired")
            let canAdoptAfterUnpin = await engine.canExplicitlyAdoptGatewayRoutingState()
            XCTAssertTrue(canAdoptAfterUnpin)
            let adoptedAfterUnpin = await engine.verifyAuthoritativeRoutingState(explicitAdoption: true)
            XCTAssertTrue(adoptedAfterUnpin, "Deliberate explicit adoption clears stale pin record once disk==live holds")
            let pinAfterAdoption = await gatewaySource.pinnedAlias()
            XCTAssertNil(pinAfterAdoption)
        }
    }

    // MARK: - Helpers

    private func makeRow(
        alias: String,
        email: String,
        accountID: String,
        planType: String?
    ) -> AccountSettingsRow {
        AccountSettingsRow(
            alias: alias,
            email: email,
            accountID: accountID,
            planType: planType,
            priority: 1,
            rank: 1,
            rankCount: 1,
            ownership: .standalone,
            canRemoveStandalone: false,
            isActive: false,
            isSticky: false,
            needsLogin: false,
            routingEnabled: true,
            isDraining: false,
            usageSummary: "",
            usageWindows: [],
            usageLimitSettings: .disabled,
            usageLimitReachedWindows: [],
            resetCreditStatus: .unavailable
        )
    }

    private func fixture() throws -> (URL, URL, AccountStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = root.appendingPathComponent("Gateway/auth", isDirectory: true)
        try FileManager.default.createDirectory(
            at: auth,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let settings = GatewaySettingsStore(url: root.appendingPathComponent("gateway-settings.json"))
        try settings.save(.init(embeddedGatewayEnabled: true, engine: .gateway))
        return (root, auth, AccountStore(url: root.appendingPathComponent("accounts.json")))
    }

    private func addCodexAccount(
        alias: String,
        fileName: String,
        priority: Int,
        disabled: Bool = false,
        planType: String? = "plus",
        auth: URL,
        store: AccountStore
    ) async throws -> GatewayAccount {
        let accountID = "acct-\(alias)"
        let userID = "user-\(alias)"
        let email = "\(alias)@example.com"
        await store.upsert(Account(
            alias: alias,
            email: email,
            accountID: accountID,
            userID: userID,
            credentialAccountID: accountID,
            planType: planType,
            accessToken: "legacy-\(alias)"
        ))
        try writeCodexCredentialFile(
            auth.appendingPathComponent(fileName),
            accountID: accountID,
            userID: userID,
            email: email,
            planType: planType,
            priority: priority,
            disabled: disabled
        )
        return GatewayAccount(
            id: "gw-\(alias)",
            provider: "codex",
            email: email,
            disabled: disabled,
            success: 0,
            failed: 0,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            priority: priority,
            weight: nil,
            status: nil,
            statusMessage: nil,
            credentialName: fileName,
            authIndex: "idx-\(alias)",
            accountID: accountID,
            planType: planType
        )
    }

    private func writeCodexCredentialFile(
        _ url: URL,
        accountID: String,
        userID: String,
        email: String,
        planType: String?,
        priority: Int,
        disabled: Bool = false
    ) throws {
        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"\#(accountID)","sub":"\#(userID)"}"#.utf8)
        let token = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        var payload: [String: Any] = [
            "type": "codex",
            "email": email,
            "account_id": accountID,
            "access_token": token,
            "refresh_token": "synthetic-unused",
            "priority": priority,
            "disabled": disabled,
        ]
        if let planType { payload["plan_type"] = planType }
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func updateCredentialPriority(_ url: URL, priority: Int) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["priority"] = priority
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func withStub(
        _ responses: [String: String],
        run: (String) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { child in
                child.pipeline.configureHTTPServerPipeline().flatMap {
                    child.pipeline.addHandler(RankingStubHandler(responses: responses, key: Self.managementKey))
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

private final class RankingStubHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let responses: [String: String]
    private let key: String
    private var request: HTTPRequestHead?

    init(responses: [String: String], key: String) {
        self.responses = responses
        self.key = key
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let request):
            self.request = request
        case .body:
            break
        case .end:
            guard let request else { return }
            let authorized = request.headers.first(name: "Authorization") == "Bearer \(key)"
            let body: String
            let status: HTTPResponseStatus
            if request.method == .GET && authorized, let match = responses[request.uri] {
                status = .ok
                body = match
            } else {
                status = .notFound
                body = ""
            }
            let headers = HTTPHeaders([
                ("Content-Type", "application/json"),
                ("Content-Length", String(body.utf8.count)),
                ("X-CPA-VERSION", "8.1.14"),
                ("Connection", "close"),
            ])
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: body)))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            self.request = nil
        }
    }
}

private actor RankingManagementMock {
    struct PriorityCall: Equatable, Sendable {
        let name: String
        let priority: Int
    }

    private let authDirectory: URL
    private var accounts: [GatewayAccount]
    private var priorityHook: (@Sendable (String, Int) async throws -> Void)?
    private var postPersistHook: (@Sendable (String, Int) async throws -> Void)?
    private var sessionHook: (@Sendable () async throws -> Void)?
    private(set) var setPriorityCalls: [PriorityCall] = []
    private(set) var clearAffinityNames: [String] = []

    init(authDirectory: URL, accounts: [GatewayAccount]) {
        self.authDirectory = authDirectory
        self.accounts = accounts
    }

    nonisolated var provider: GatewayCodexAccounts.ManagementProvider {
        { try await self.session() }
    }

    func setPriorityHook(_ hook: (@Sendable (String, Int) async throws -> Void)?) {
        priorityHook = hook
    }

    func setPostPersistHook(_ hook: (@Sendable (String, Int) async throws -> Void)?) {
        postPersistHook = hook
    }

    func setSessionHook(_ hook: (@Sendable () async throws -> Void)?) {
        sessionHook = hook
    }

    func addAccount(_ account: GatewayAccount) {
        accounts.append(account)
    }

    func setAccountPriority(name: String, priority: Int) {
        updateAccount(name: name, priority: priority)
    }

    func resetLogs() {
        setPriorityCalls.removeAll()
        clearAffinityNames.removeAll()
    }

    private func session() async throws -> (GatewaySnapshot, GatewayAccountManagement) {
        if let sessionHook {
            try await sessionHook()
        }
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: accounts)
        let management = GatewayAccountManagement(request: { method, path, query, body in
            try await self.handle(method: method, path: path, query: query, body: body)
        })
        return (snapshot, management)
    }

    private func handle(method: String, path: String, query: [URLQueryItem], body: Data?) async throws -> Data {
        switch (method, path) {
        case ("PATCH", "credentials/fields"):
            struct Request: Decodable { let name: String; let priority: Int }
            guard let body, let request = try? JSONDecoder().decode(Request.self, from: body) else {
                throw GatewayError.invalidResponse
            }
            setPriorityCalls.append(PriorityCall(name: request.name, priority: request.priority))
            if let hook = priorityHook {
                try await hook(request.name, request.priority)
            }
            try persistPriority(name: request.name, priority: request.priority)
            updateAccount(name: request.name, priority: request.priority)
            if let postPersistHook {
                try await postPersistHook(request.name, request.priority)
            }
            return Data(#"{"status":"ok"}"#.utf8)

        case ("DELETE", "routing/session-affinity"):
            if let name = query.first(where: { $0.name == "name" })?.value {
                clearAffinityNames.append(name)
            }
            return Data(#"{"status":"ok","removed":1}"#.utf8)

        default:
            throw GatewayError.unsupported
        }
    }

    private func persistPriority(name: String, priority: Int) throws {
        let url = authDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw GatewayError.accountNotFound
        }
        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw GatewayError.invalidResponse
        }
        json["priority"] = priority
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func updateAccount(name: String, priority: Int) {
        guard let index = accounts.firstIndex(where: { $0.credentialName == name }) else { return }
        let existing = accounts[index]
        accounts[index] = GatewayAccount(
            id: existing.id,
            provider: existing.provider,
            email: existing.email,
            disabled: existing.disabled,
            success: existing.success,
            failed: existing.failed,
            recentRequests: existing.recentRequests,
            quota: existing.quota,
            modelQuotas: existing.modelQuotas,
            priority: priority,
            weight: existing.weight,
            status: existing.status,
            statusMessage: existing.statusMessage,
            credentialName: existing.credentialName,
            authIndex: existing.authIndex,
            accountID: existing.accountID,
            planType: existing.planType
        )
    }
}
