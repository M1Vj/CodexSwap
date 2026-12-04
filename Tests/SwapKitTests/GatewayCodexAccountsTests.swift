import Foundation
import XCTest
@testable import SwapKit

@MainActor
final class GatewayCodexAccountsTests: XCTestCase {
    func testQuotaAndResetReadOnlyTheCurrentGatewayCredential() async throws {
        let (root, auth, store) = try fixture()
        let legacyAccount = Account(alias: "fixture", accountID: "synthetic-account", accessToken: "legacy-access")
        await store.upsert(legacyAccount)
        let legacyFile = root.appendingPathComponent("accounts.json")
        let legacyBefore = try Data(contentsOf: legacyFile)
        let credential = auth.appendingPathComponent("synthetic.json")
        let first = try writeCredential(credential, revision: "initial")
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let probe = GatewayQuotaProbe()
        let observed = await source.refreshUsage(using: probe)
        XCTAssertEqual(observed.map(\.alias), ["fixture"])
        XCTAssertEqual(observed.first?.usage.map(\.windowSeconds), [18_000, 604_800])
        let firstCalls = await probe.usageTokens
        XCTAssertTrue(firstCalls == [first])
        XCTAssertTrue(observed.first?.refreshToken.isEmpty == true)

        let second = try writeCredential(credential, revision: "rotated")
        let rotatedBytes = try Data(contentsOf: credential)
        let coordinator = QuotaResetCoordinator(
            accountStore: store, settings: { .default }, resetService: probe, usageService: probe,
            pendingRecordURL: root.appendingPathComponent("pending-reset.json"), gatewayAccounts: source
        )
        let refreshed = await coordinator.refreshCredits()
        XCTAssertTrue(refreshed)
        let outcome = await coordinator.reset(alias: "fixture", trigger: .manual)
        XCTAssertEqual(outcome, .reset(windowsReset: 2))
        let resetCalls = await probe.resetTokens
        XCTAssertFalse(resetCalls.isEmpty)
        XCTAssertTrue(resetCalls.allSatisfy { $0 == second })
        XCTAssertEqual(try Data(contentsOf: legacyFile), legacyBefore)
        XCTAssertEqual(try Data(contentsOf: credential), rotatedBytes)

        try FileManager.default.removeItem(at: credential)
        let missing = await coordinator.reset(alias: "fixture", trigger: .manual)
        XCTAssertEqual(missing, .accountUnavailable)
        let finalCalls = await probe.resetTokens
        XCTAssertEqual(finalCalls.count, resetCalls.count)
    }

    func testAgentAccountListUsesGatewayRosterAndKeepsCredentialValuesPrivate() async throws {
        let (root, auth, store) = try fixture()
        await store.upsert(.init(alias: "legacy-only", accountID: "legacy-account", accessToken: "legacy-access"))
        let credential = auth.appendingPathComponent("synthetic.json")
        let token = try writeCredential(credential, revision: "private")
        try FileManager.default.createSymbolicLink(at: auth.appendingPathComponent("ignored.json"), withDestinationURL: credential)
        let publicFile = auth.appendingPathComponent("public.json")
        _ = try writeCredential(publicFile, revision: "public")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: publicFile.path)
        let cli = AgentCLI(
            store: store, settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            configManager: CodexConfigManager(codexHome: root, supportDir: root), supportDir: root,
            runtimeURLProvider: { nil }
        )
        let result = await cli.run(["agent", "accounts", "list", "--json"])
        XCTAssertEqual(result.exitCode, 0)
        guard case .object(let data) = result.envelope.data, case .array(let listed) = data["accounts"],
              case .object(let account) = listed.first else {
            return XCTFail("expected a gateway account in the existing agent envelope")
        }
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(account["credentialOwner"], .string("gateway"))
        XCTAssertEqual(account["active"], .bool(false))
        XCTAssertEqual(account["rank"], .integer(7))
        let encoded = String(decoding: result.encoded, as: UTF8.self)
        for privateValue in [token, "legacy-only", "synthetic-account", "synthetic@example.test", credential.lastPathComponent] {
            XCTAssertFalse(encoded.contains(privateValue))
        }
    }

    func testCaseInsensitiveTypeAndWorkspaceAccountIDArePreserved() async throws {
        let (root, auth, store) = try fixture()
        await store.upsert(Account(
            alias: "team-workspace",
            email: "workspace@example.test",
            accountID: "ws-selected-team",
            userID: "synthetic-user",
            credentialAccountID: "acct-personal",
            accessToken: "legacy-access"
        ))
        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"acct-personal","sub":"synthetic-user"}"#.utf8)
        let jwt = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        let workspaceCredential = auth.appendingPathComponent("workspace.json")
        let workspaceBytes = try JSONSerialization.data(withJSONObject: [
            "type": "Codex",
            "email": "workspace@example.test",
            "account_id": "ws-selected-team",
            "access_token": jwt,
            "refresh_token": "synthetic-unused",
        ])
        try workspaceBytes.write(to: workspaceCredential, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: workspaceCredential.path)

        let fallbackCredential = auth.appendingPathComponent("fallback.json")
        let fallbackClaim = Data(#"{"exp":4102444800,"chatgpt_account_id":"acct-fallback","sub":"user-fallback"}"#.utf8)
        let fallbackJWT = "synthetic.\(fallbackClaim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        let fallbackBytes = try JSONSerialization.data(withJSONObject: [
            "type": "CODEX",
            "email": "fallback@example.test",
            "account_id": "",
            "access_token": fallbackJWT,
            "refresh_token": "synthetic-unused",
        ])
        try fallbackBytes.write(to: fallbackCredential, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackCredential.path)

        let invalidHeaderCredential = auth.appendingPathComponent("invalid-header.json")
        let invalidBytes = try JSONSerialization.data(withJSONObject: [
            "type": "codex",
            "email": "invalid@example.test",
            "account_id": "ws-bad\r\nheader",
            "access_token": fallbackJWT,
            "refresh_token": "synthetic-unused",
        ])
        try invalidBytes.write(to: invalidHeaderCredential, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: invalidHeaderCredential.path)

        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let probe = GatewayQuotaProbe()
        let accounts = await source.refreshUsage(using: probe)
        XCTAssertEqual(accounts.count, 2)
        let workspace = try XCTUnwrap(accounts.first(where: { $0.alias == "team-workspace" }))
        XCTAssertEqual(workspace.accountID, "ws-selected-team")
        XCTAssertEqual(workspace.credentialAccountID, "acct-personal")
        let fallback = try XCTUnwrap(accounts.first(where: { $0.accountID == "acct-fallback" }))
        XCTAssertEqual(fallback.credentialAccountID, "acct-fallback")
        let requestedAccountIDs = await probe.usageAccountIDs
        XCTAssertTrue(requestedAccountIDs.contains("ws-selected-team"))
        XCTAssertTrue(requestedAccountIDs.contains("acct-fallback"))
    }

    private func fixture() throws -> (URL, URL, AccountStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = root.appendingPathComponent("Gateway/auth", isDirectory: true)
        try FileManager.default.createDirectory(at: auth, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let settings = GatewaySettingsStore(url: root.appendingPathComponent("gateway-settings.json"))
        try settings.save(.init(embeddedGatewayEnabled: true, engine: .gateway))
        return (root, auth, AccountStore(url: root.appendingPathComponent("accounts.json")))
    }

    private func writeCredential(_ url: URL, revision: String) throws -> String {
        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"synthetic-account","sub":"synthetic-user","revision":"\#(revision)"}"#.utf8)
        let token = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        let bytes = try JSONSerialization.data(withJSONObject: [
            "type": "codex", "email": "synthetic@example.test", "account_id": "synthetic-account",
            "access_token": token, "refresh_token": "synthetic-unused", "priority": 7,
        ])
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return token
    }
}

private actor GatewayQuotaProbe: UsageFetching, QuotaResetServing {
    private(set) var usageTokens: [String] = []
    private(set) var usageAccountIDs: [String] = []
    private(set) var resetTokens: [String] = []
    private var used = false

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        usageTokens.append(accessToken)
        usageAccountIDs.append(accountID)
        return [.init(label: "5h", usedPercent: 10, windowSeconds: 18_000, resetAt: nil),
                .init(label: "Weekly", usedPercent: 20, windowSeconds: 604_800, resetAt: nil)]
    }

    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        resetTokens.append(accessToken)
        let credits: [ResetCredit] = used ? [] : [
            .init(id: "synthetic-credit", resetType: "both", status: "available", grantedAt: .distantPast, expiresAt: nil)
        ]
        return .init(availableCount: credits.count, credits: credits, fetchedAt: Date())
    }

    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        resetTokens.append(accessToken)
        used = true
        return .init(outcome: .reset, windowsReset: 2)
    }
}
