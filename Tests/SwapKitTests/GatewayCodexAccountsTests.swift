import Darwin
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

    func testTogglePinElevatesPriorityPersistsPrivatePinRecordAndClearsOnlyOtherCodexAffinity() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 3, auth: auth, store: store)
        let paused = try await addCodexAccount(alias: "paused", fileName: "paused.json", priority: 9, disabled: true, auth: auth, store: store)
        let claude = GatewayAccount(
            id: "claude-1", provider: "claude", email: "claude@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "claude.json", authIndex: "idx-claude"
        )
        let antigravity = GatewayAccount(
            id: "ag-1", provider: "antigravity", email: "ag@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "antigravity.json", authIndex: "idx-ag"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta, paused, claude, antigravity])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let result = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(result, .pinned(alias: "alpha", priority: 4))
        let pinned = await source.pinnedAlias()
        XCTAssertEqual(pinned, "alpha")

        let pinURL = root.appendingPathComponent("gateway-pin.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: auth.appendingPathComponent("gateway-pin.json").path))
        let attributes = try FileManager.default.attributesOfItem(atPath: pinURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions, 0o600)
        let decoded = try JSONDecoder().decode(GatewayPinRecord.self, from: Data(contentsOf: pinURL))
        XCTAssertEqual(decoded, GatewayPinRecord(credentialName: "alpha.json", previousPriority: 0, pinnedPriority: 4))

        let clearedNames = await mock.clearAffinityNames
        XCTAssertEqual(Set(clearedNames), Set(["beta.json", "paused.json"]))

        // Affinity failures remain strictly best-effort and must not fail pinning.
        await mock.setFailClearAffinity(true)
        let switched = try await source.togglePin(alias: "beta")
        XCTAssertEqual(switched, .pinned(alias: "beta", priority: 3))
        let switchedPinned = await source.pinnedAlias()
        XCTAssertEqual(switchedPinned, "beta")
    }

    func testTogglePinUnpinsRestoringZeroAndNonZeroPreviousPriorities() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        let pinnedZero = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinnedZero, .pinned(alias: "alpha", priority: 1))
        await mock.resetLogs()

        let unpinnedZero = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(unpinnedZero, .unpinned(alias: "alpha", restoredPriority: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let pinnedAfterZero = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterZero)
        let alphaAccountAfterZero = await source.account("alpha")
        XCTAssertEqual(alphaAccountAfterZero?.priority, 0)
        let clearedAfterZero = await mock.clearAffinityNames
        XCTAssertEqual(clearedAfterZero, ["alpha.json"])

        // Non-zero previous priority (4) when another account is higher (6), plus best-effort affinity failure.
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 4)
        try updateCredentialPriority(auth.appendingPathComponent("beta.json"), priority: 6)
        await mock.setAccountPriority(name: "alpha.json", priority: 4)
        await mock.setAccountPriority(name: "beta.json", priority: 6)

        let pinnedFour = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinnedFour, .pinned(alias: "alpha", priority: 7))
        await mock.setFailClearAffinity(true)
        let unpinnedFour = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(unpinnedFour, .unpinned(alias: "alpha", restoredPriority: 4))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let alphaAccountAfterFour = await source.account("alpha")
        XCTAssertEqual(alphaAccountAfterFour?.priority, 4)
        let pinnedAfterFour = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterFour)
    }

    func testSwitchingPinRestoresPreviousAccountWithoutRatchetingPriority() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let pinA = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinA, .pinned(alias: "alpha", priority: 1))
        await mock.resetLogs()

        let pinB = try await source.togglePin(alias: "beta")
        XCTAssertEqual(pinB, .pinned(alias: "beta", priority: 1))
        let alphaAfter = await source.account("alpha")
        let betaAfter = await source.account("beta")
        XCTAssertEqual(alphaAfter?.priority, 0)
        XCTAssertEqual(betaAfter?.priority, 1)
        let currentPinned = await source.pinnedAlias()
        XCTAssertEqual(currentPinned, "beta")

        let decoded = try JSONDecoder().decode(
            GatewayPinRecord.self,
            from: Data(contentsOf: root.appendingPathComponent("gateway-pin.json"))
        )
        XCTAssertEqual(decoded, GatewayPinRecord(credentialName: "beta.json", previousPriority: 0, pinnedPriority: 1))
        let cleared = await mock.clearAffinityNames
        XCTAssertEqual(Set(cleared), Set(["alpha.json", "gamma.json"]))
    }

    func testSwitchingPinPreservesManuallyEditedPriorityOnPreviouslyPinnedAccount() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        _ = try await source.togglePin(alias: "alpha")
        // External Settings edit bumps alpha from 1 -> 5.
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 5)
        await mock.setAccountPriority(name: "alpha.json", priority: 5)
        await mock.resetLogs()

        let pinB = try await source.togglePin(alias: "beta")
        XCTAssertEqual(pinB, .pinned(alias: "beta", priority: 6))
        let alphaAfter = await source.account("alpha")
        let betaAfter = await source.account("beta")
        XCTAssertEqual(alphaAfter?.priority, 5)
        XCTAssertEqual(betaAfter?.priority, 6)
        let priorityCalls = await mock.setPriorityCalls
        XCTAssertEqual(priorityCalls.map(\.name), ["beta.json"])
        let currentPinned = await source.pinnedAlias()
        XCTAssertEqual(currentPinned, "beta")
    }

    func testPinnedAliasInvalidatesAndPrunesStalePinRecordAcrossExternalChanges() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        // 1. Pinned account priority lowered externally.
        _ = try await source.togglePin(alias: "alpha")
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 0)
        await mock.setAccountPriority(name: "alpha.json", priority: 0)
        var pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        // Raising priority back manually later must not resurrect the pruned pin.
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 1)
        await mock.setAccountPriority(name: "alpha.json", priority: 1)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)

        // Reset alpha to 0 and test 2. Another enabled account raised to >= pinnedPriority.
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: 0)
        await mock.setAccountPriority(name: "alpha.json", priority: 0)
        _ = try await source.togglePin(alias: "alpha")
        try updateCredentialPriority(auth.appendingPathComponent("beta.json"), priority: 1)
        await mock.setAccountPriority(name: "beta.json", priority: 1)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))

        // 3. Pinned account disabled externally.
        try updateCredentialPriority(auth.appendingPathComponent("beta.json"), priority: 0)
        await mock.setAccountPriority(name: "beta.json", priority: 0)
        _ = try await source.togglePin(alias: "alpha")
        try updateCredentialDisabled(auth.appendingPathComponent("alpha.json"), disabled: true)
        await mock.setAccountDisabled(name: "alpha.json", disabled: true)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))

        // 4. Pinned account deleted externally while another account exists.
        try updateCredentialDisabled(auth.appendingPathComponent("alpha.json"), disabled: false)
        await mock.setAccountDisabled(name: "alpha.json", disabled: false)
        _ = try await source.togglePin(alias: "alpha")
        try FileManager.default.removeItem(at: auth.appendingPathComponent("alpha.json"))
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))

        // 5. Direct setPriority / setDisabled(true) on pinned account deletes gateway-pin.json.
        _ = try await source.togglePin(alias: "beta")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        try await source.setPriority(3, alias: "beta")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        _ = try await source.togglePin(alias: "beta")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        try await source.setDisabled(true, alias: "beta")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
    }

    func testTransientEmptyRosterPreservesPinRecordUntilRosterReturns() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let settingsStore = GatewaySettingsStore(url: root.appendingPathComponent("gateway-settings.json"))
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        _ = try await source.togglePin(alias: "alpha")
        var pinned = await source.pinnedAlias()
        XCTAssertEqual(pinned, "alpha")

        // Gateway temporarily disabled -> empty roster must NOT prune gateway-pin.json.
        try settingsStore.save(.init(embeddedGatewayEnabled: false, engine: .gateway))
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        try settingsStore.save(.init(embeddedGatewayEnabled: true, engine: .gateway))
        pinned = await source.pinnedAlias()
        XCTAssertEqual(pinned, "alpha")

        // Missing auth directory -> empty roster must NOT prune gateway-pin.json.
        let movedAuth = root.appendingPathComponent("Gateway/auth-backup", isDirectory: true)
        try FileManager.default.moveItem(at: auth, to: movedAuth)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        try FileManager.default.moveItem(at: movedAuth, to: auth)
        pinned = await source.pinnedAlias()
        XCTAssertEqual(pinned, "alpha")
    }

    func testSwitchRollbackPreservesOldPinOnElevationFailureAndClearsRecordIfRollbackAlsoFails() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        _ = try await source.togglePin(alias: "alpha")

        // Fail elevating beta -> alpha must roll back to 1 and remain pinned.
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                throw GatewayError.unavailable
            }
        }
        do {
            _ = try await source.togglePin(alias: "beta")
            XCTFail("expected togglePin to throw")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        let alphaAfterRollback = await source.account("alpha")
        let betaAfterRollback = await source.account("beta")
        XCTAssertEqual(alphaAfterRollback?.priority, 1)
        XCTAssertEqual(betaAfterRollback?.priority, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        let pinnedAfterRollback = await source.pinnedAlias()
        XCTAssertEqual(pinnedAfterRollback, "alpha")

        // Fail both elevating beta AND rolling back alpha -> pin record must be deleted.
        await mock.setPriorityHook { name, priority in
            if (name == "beta.json" && priority == 1) || (name == "alpha.json" && priority == 1) {
                throw GatewayError.unavailable
            }
        }
        do {
            _ = try await source.togglePin(alias: "beta")
            XCTFail("expected togglePin to throw")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let pinnedAfterDoubleFailure = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterDoubleFailure)

        // Write failure (directory blocking gateway-pin.json) rolls back target priority and throws settingsUnavailable.
        await mock.setPriorityHook(nil)
        try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
        do {
            _ = try await source.togglePin(alias: "beta")
            XCTFail("expected settingsUnavailable")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }
        let betaAfterWriteFailure = await source.account("beta")
        XCTAssertEqual(betaAfterWriteFailure?.priority, 0)
    }

    func testTogglePinRejectsPriorityOverflowWithoutMutatingAnyCredential() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(
            alias: "beta",
            fileName: "beta.json",
            priority: GatewayCodexAccounts.maxPinPriority,
            auth: auth,
            store: store
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        do {
            _ = try await source.togglePin(alias: "alpha")
            XCTFail("expected accountConflict")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .accountConflict)
        }
        let calls = await mock.setPriorityCalls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("gateway-pin.json").path))
    }

    func testSymlinkAndPermissivePinRecordsAreRejectedFailClosed() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 1, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")
        let validBytes = try JSONEncoder().encode(
            GatewayPinRecord(credentialName: "alpha.json", previousPriority: 0, pinnedPriority: 1)
        )

        // Overly-permissive mode (0o644) -> fail closed.
        try validBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pinURL.path)
        var pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)

        // Symlink to a valid 0o600 record -> fail closed.
        try FileManager.default.removeItem(at: pinURL)
        let targetURL = root.appendingPathComponent("pin-target.json")
        try validBytes.write(to: targetURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        try FileManager.default.createSymbolicLink(at: pinURL, withDestinationURL: targetURL)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)

        // Invalid credentialName and non-positive pinnedPriority -> fail closed.
        try FileManager.default.removeItem(at: pinURL)
        let badNameBytes = try JSONEncoder().encode(
            GatewayPinRecord(credentialName: "../alpha.json", previousPriority: 0, pinnedPriority: 1)
        )
        try badNameBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)

        let badPriorityBytes = try JSONEncoder().encode(
            GatewayPinRecord(credentialName: "alpha.json", previousPriority: 0, pinnedPriority: 0)
        )
        try badPriorityBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)
        pinned = await source.pinnedAlias()
        XCTAssertNil(pinned)
    }

    func testConcurrentTogglePinCallsSerializeWithoutInterleavingOrMidFlightPruning() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        _ = try await source.togglePin(alias: "alpha")
        let gate = AsyncPauseGate()
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                await gate.pauseOnce()
            }
        }

        let first = Task { try await source.togglePin(alias: "beta") }
        await gate.waitUntilPaused()

        // Mid-flight: alpha has been restored to 0 while beta is still 0.
        // pinnedAlias() must NOT delete gateway-pin.json while mutationInFlight is true.
        let midFlightPinned = await source.pinnedAlias()
        XCTAssertNil(midFlightPinned)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        let second = Task { try await source.togglePin(alias: "alpha") }
        // Give the second task scheduling turns; it must wait behind the mutation gate.
        for _ in 0..<5 { await Task.yield() }
        let callsWhilePaused = await mock.setPriorityCalls
        XCTAssertEqual(callsWhilePaused.filter { $0.name == "alpha.json" }.count, 2) // initial pin (1) + restore (0)

        await gate.resume()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertEqual(firstResult, .pinned(alias: "beta", priority: 1))
        XCTAssertEqual(secondResult, .pinned(alias: "alpha", priority: 1))
        let maxConcurrency = await mock.maxConcurrentPriorityCalls
        XCTAssertEqual(maxConcurrency, 1)
        let finalPinned = await source.pinnedAlias()
        XCTAssertEqual(finalPinned, "alpha")
    }

    func testAppEngineGatewaySnapshotAndToggleStickyAccountIntegration() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            configManager: CodexConfigManager(codexHome: root, supportDir: root),
            supportDir: root,
            gatewayAccounts: source
        )

        let initial = await engine.snapshot()
        XCTAssertEqual(initial.routingEngine, .gateway)
        XCTAssertNil(initial.activeAlias)
        XCTAssertNil(initial.stickyAlias)

        let pinError = await engine.toggleStickyAccount("alpha")
        XCTAssertNil(pinError)
        let pinnedSnapshot = await engine.snapshot()
        XCTAssertEqual(pinnedSnapshot.stickyAlias, "alpha")
        XCTAssertNil(pinnedSnapshot.activeAlias)

        let unpinError = await engine.toggleStickyAccount("alpha")
        XCTAssertNil(unpinError)
        let unpinnedSnapshot = await engine.snapshot()
        XCTAssertNil(unpinnedSnapshot.stickyAlias)

        await mock.setProviderError(GatewayError.unavailable)
        let unavailableError = await engine.toggleStickyAccount("alpha")
        XCTAssertEqual(unavailableError, GatewayError.unavailable.localizedDescription)
    }

    func testQueuedWaiterCancellationThrowsPromptlyWithoutCorruptingMutationLock() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let gamma = try await addCodexAccount(alias: "gamma", fileName: "gamma.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta, gamma])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let gate = AsyncPauseGate()
        await mock.setPriorityHook { name, _ in
            if name == "alpha.json" {
                await gate.pauseOnce()
            }
        }

        let first = Task { try await source.togglePin(alias: "alpha") }
        await gate.waitUntilPaused()

        let cancelledWaiter = Task { try await source.togglePin(alias: "beta") }
        let thirdWaiter = Task { try await source.togglePin(alias: "gamma") }
        for _ in 0..<6 { await Task.yield() }

        cancelledWaiter.cancel()
        do {
            _ = try await cancelledWaiter.value
            XCTFail("Expected CancellationError for cancelled queued waiter")
        } catch is CancellationError {
            // Expected.
        }

        await gate.resume()
        let firstResult = try await first.value
        let thirdResult = try await thirdWaiter.value
        XCTAssertEqual(firstResult, .pinned(alias: "alpha", priority: 1))
        XCTAssertEqual(thirdResult, .pinned(alias: "gamma", priority: 1))
        let calls = await mock.setPriorityCalls
        XCTAssertFalse(calls.contains(where: { $0.name == "beta.json" }))
        let finalPinned = await source.pinnedAlias()
        XCTAssertEqual(finalPinned, "gamma")
    }

    func testTaskCancellationMidSwitchStillRunsDetachedRollbackAndDetachedAffinityClear() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Part 1: Cancellation right after managementProvider() aborts before any remote mutation.
        let providerGate = AsyncPauseGate()
        await mock.setProviderHook {
            await providerGate.pauseOnce()
        }
        let cancelledBeforeMutate = Task { try await source.togglePin(alias: "alpha") }
        await providerGate.waitUntilPaused()
        cancelledBeforeMutate.cancel()
        await providerGate.resume()
        do {
            _ = try await cancelledBeforeMutate.value
            XCTFail("Expected CancellationError after managementProvider")
        } catch is CancellationError {
            // Expected.
        }
        await mock.setProviderHook(nil)
        let callsAfterPreCancel = await mock.setPriorityCalls
        XCTAssertTrue(callsAfterPreCancel.isEmpty)

        // Pin alpha first.
        _ = try await source.togglePin(alias: "alpha")
        await mock.resetLogs()

        // Part 2: Task cancelled mid-switch while elevating beta -> mock checks cancellation on every call.
        // The elevation fails with CancellationError, and the rollback of alpha MUST run uncancelled (detached)!
        let elevationGate = AsyncPauseGate()
        await mock.setRejectWhenTaskCancelled(true)
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                await elevationGate.pauseOnce()
                try Task.checkCancellation()
            }
        }
        let cancelledSwitch = Task { try await source.togglePin(alias: "beta") }
        await elevationGate.waitUntilPaused()
        cancelledSwitch.cancel()
        await elevationGate.resume()
        do {
            _ = try await cancelledSwitch.value
            XCTFail("Expected CancellationError during elevation")
        } catch is CancellationError {
            // Expected.
        }
        let alphaAfterCancel = await source.account("alpha")
        let betaAfterCancel = await source.account("beta")
        XCTAssertEqual(alphaAfterCancel?.priority, 1)
        XCTAssertEqual(betaAfterCancel?.priority, 0)
        let pinnedAfterCancel = await source.pinnedAlias()
        XCTAssertEqual(pinnedAfterCancel, "alpha")
        let part2PriorityCancelled = await mock.priorityCallWasCancelled
        XCTAssertEqual(part2PriorityCancelled.last, false)

        // Part 3: Task cancelled after target elevation commits -> post-commit clearSessionAffinity still runs detached!
        await mock.resetLogs()
        await mock.setRejectWhenTaskCancelled(false)
        let commitGate = AsyncPauseGate()
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                await commitGate.pauseOnce()
                // Return normally without throwing so commit proceeds while outer task is cancelled.
            }
        }
        let cancelledAfterCommit = Task { try await source.togglePin(alias: "beta") }
        await commitGate.waitUntilPaused()
        cancelledAfterCommit.cancel()
        await commitGate.resume()
        let commitResult = try await cancelledAfterCommit.value
        XCTAssertEqual(commitResult, .pinned(alias: "beta", priority: 1))
        let affinityCalls = await mock.clearAffinityCalls
        XCTAssertEqual(affinityCalls.map(\.name), ["alpha.json"])
        XCTAssertEqual(affinityCalls.map(\.wasTaskCancelled), [false])
    }

    func testDiskVsLiveSnapshotPriorityDivergenceAndCLIProxyStringPriorityDecoding() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 1, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 2, auth: auth, store: store)
        // Add a third credential with CLIProxyAPI string priority ("  5  ") and a fourth with malformed priority.
        _ = try await addCodexAccount(alias: "stringPrio", fileName: "string-prio.json", priority: 0, auth: auth, store: store)
        try writeRawPriorityField(auth.appendingPathComponent("string-prio.json"), value: "  5  ")
        _ = try await addCodexAccount(alias: "floatPrio", fileName: "float-prio.json", priority: 0, auth: auth, store: store)
        try writeRawPriorityField(auth.appendingPathComponent("float-prio.json"), value: 4.0)
        _ = try await addCodexAccount(alias: "badPrio", fileName: "bad-prio.json", priority: 0, auth: auth, store: store)
        try writeRawPriorityField(auth.appendingPathComponent("bad-prio.json"), value: "not-a-number")

        let sourceForDecode = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let decodedAccounts = await sourceForDecode.all()
        XCTAssertEqual(decodedAccounts.first(where: { $0.alias == "stringPrio" })?.priority, 5)
        XCTAssertEqual(decodedAccounts.first(where: { $0.alias == "floatPrio" })?.priority, 4)
        XCTAssertEqual(decodedAccounts.first(where: { $0.alias == "badPrio" })?.priority, 0)

        // Remove extra files for clean live-vs-disk reconciliation scenarios.
        try FileManager.default.removeItem(at: auth.appendingPathComponent("string-prio.json"))
        try FileManager.default.removeItem(at: auth.appendingPathComponent("float-prio.json"))
        try FileManager.default.removeItem(at: auth.appendingPathComponent("bad-prio.json"))

        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Scenario A: Live target priority (6) is higher than disk (1) and peer (2) -> must NOT demote target to 3.
        await mock.setAccountPriority(name: "alpha.json", priority: 6)
        let pinA = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinA, .pinned(alias: "alpha", priority: 6))
        let recordA = try JSONDecoder().decode(
            GatewayPinRecord.self,
            from: Data(contentsOf: root.appendingPathComponent("gateway-pin.json"))
        )
        XCTAssertEqual(recordA, GatewayPinRecord(credentialName: "alpha.json", previousPriority: 6, pinnedPriority: 6))

        // Scenario B: Live old pin edited higher (9) than disk/record (6) -> switching to beta must NOT clobber alpha.
        await mock.setAccountPriority(name: "alpha.json", priority: 9)
        await mock.resetLogs()
        let pinB = try await source.togglePin(alias: "beta")
        XCTAssertEqual(pinB, .pinned(alias: "beta", priority: 10))
        let switchCalls = await mock.setPriorityCalls
        XCTAssertEqual(switchCalls.map(\.name), ["beta.json"])

        // Scenario C: Live peer (alpha) raised to 12 while disk still has 6 -> togglePin(beta) re-pins beta above 12
        // instead of wrongly unpinning beta!
        await mock.setAccountPriority(name: "alpha.json", priority: 12)
        await mock.resetLogs()
        let repinB = try await source.togglePin(alias: "beta")
        XCTAssertEqual(repinB, .pinned(alias: "beta", priority: 13))

        // Scenario D: Overflow guard allows keeping targetPriority when strictly > maxOtherPriority >= maxPinPriority.
        try updateCredentialPriority(auth.appendingPathComponent("alpha.json"), priority: GatewayCodexAccounts.maxPinPriority)
        try updateCredentialPriority(auth.appendingPathComponent("beta.json"), priority: GatewayCodexAccounts.maxPinPriority + 5)
        await mock.setAccountPriority(name: "alpha.json", priority: GatewayCodexAccounts.maxPinPriority)
        await mock.setAccountPriority(name: "beta.json", priority: GatewayCodexAccounts.maxPinPriority + 5)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("gateway-pin.json"))
        let keepHigh = try await source.togglePin(alias: "beta")
        XCTAssertEqual(keepHigh, .pinned(alias: "beta", priority: GatewayCodexAccounts.maxPinPriority + 5))
    }

    func testPeerSetPriorityAndReEnableInvalidateAndPruneBrokenPinRecord() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let pausedHigh = try await addCodexAccount(alias: "pausedHigh", fileName: "paused.json", priority: 5, disabled: true, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta, pausedHigh])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        // Pin alpha (priority 1). Lower peer setPriority (0) preserves pin.
        _ = try await source.togglePin(alias: "alpha")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        try await source.setPriority(0, alias: "beta")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        // Raising peer beta to >= pinnedPriority (1) immediately prunes gateway-pin.json.
        try await source.setPriority(1, alias: "beta")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let pinnedAfterPeerRaise = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterPeerRaise)

        // Reset beta to 0, pin alpha (priority 1), then re-enable pausedHigh (priority 5 >= 1) -> immediately prunes!
        try await source.setPriority(0, alias: "beta")
        _ = try await source.togglePin(alias: "alpha")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        try await source.setDisabled(false, alias: "pausedHigh")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let pinnedAfterPeerEnable = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterPeerEnable)
    }

    func testWritePinRecordRollbackOnSwitchAndUnpinFailurePreservesPinRecord() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        // 1. Unpin setPriority failure preserves gateway-pin.json.
        _ = try await source.togglePin(alias: "alpha")
        await mock.setPriorityHook { name, priority in
            if name == "alpha.json" && priority == 0 {
                throw GatewayError.unavailable
            }
        }
        do {
            _ = try await source.togglePin(alias: "alpha")
            XCTFail("expected unpin failure")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))
        let stillPinned = await source.pinnedAlias()
        XCTAssertEqual(stillPinned, "alpha")

        // 2. writePinRecord failure during A -> B switch when targetRolledBack == true restores A to pinnedPriority.
        // Block renameat with a directory at pinURL AFTER readPinRecord runs (inside priorityHook for beta).
        let pinBackup = root.appendingPathComponent("pin-backup.json")
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                try FileManager.default.moveItem(at: pinURL, to: pinBackup)
                try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
            }
        }
        do {
            _ = try await source.togglePin(alias: "beta")
            XCTFail("expected settingsUnavailable")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }
        // Restore pin file backup to inspect post-rollback priorities: both beta=0 and alpha=1!
        try FileManager.default.removeItem(at: pinURL)
        try FileManager.default.moveItem(at: pinBackup, to: pinURL)
        let alphaRestored = await source.account("alpha")
        let betaRolledBack = await source.account("beta")
        XCTAssertEqual(alphaRestored?.priority, 1)
        XCTAssertEqual(betaRolledBack?.priority, 0)

        // 3. writePinRecord failure during A -> B switch when targetRolledBack == false:
        // does NOT restore A and deletes pin record (once unblocked or attempted).
        await mock.setPriorityHook { name, priority in
            if name == "beta.json" && priority == 1 {
                // Replace pinURL with a directory to force writePinRecord failure.
                try FileManager.default.removeItem(at: pinURL)
                try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
            } else if name == "beta.json" && priority == 0 {
                // Fail target rollback too! Remove directory blocker so deletePinRecord can unlink if present.
                try? FileManager.default.removeItem(at: pinURL)
                throw GatewayError.unavailable
            }
        }
        await mock.resetLogs()
        do {
            _ = try await source.togglePin(alias: "beta")
            XCTFail("expected settingsUnavailable")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }
        let callsOnFailedTargetRollback = await mock.setPriorityCalls
        // Alpha was restored to 0, beta was elevated to 1, beta rollback to 0 threw; alpha MUST NOT be re-elevated to 1.
        XCTAssertEqual(callsOnFailedTargetRollback.filter { $0.name == "alpha.json" }.map(\.priority), [0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
    }

    func testUnpinWhenPinnedPriorityEqualsPreviousPriorityClearsPin() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 5, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let pinned = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(pinned, .pinned(alias: "alpha", priority: 5))
        let activePin = await source.pinnedAlias()
        XCTAssertEqual(activePin, "alpha")

        let unpinned = try await source.togglePin(alias: "alpha")
        XCTAssertEqual(unpinned, .unpinned(alias: "alpha", restoredPriority: 5))
        let clearedPin = await source.pinnedAlias()
        XCTAssertNil(clearedPin)
        let alphaAfter = await source.account("alpha")
        XCTAssertEqual(alphaAfter?.priority, 5)
    }

    func testClearSessionAffinitySendsAuthIndexAndCoversDisabledAndNonFileCodexPeersOnly() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 1, auth: auth, store: store)
        let paused = try await addCodexAccount(alias: "paused", fileName: "paused.json", priority: 9, disabled: true, auth: auth, store: store)
        let nonFileCodex = GatewayAccount(
            id: "codex-mem", provider: "codex", email: "mem@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: nil, authIndex: "idx-non-file"
        )
        let claude = GatewayAccount(
            id: "claude-1", provider: "claude", email: "claude@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "claude.json", authIndex: "idx-claude"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta, paused, nonFileCodex, claude])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        _ = try await source.togglePin(alias: "alpha")
        let pinAffinityCalls = await mock.clearAffinityCalls
        XCTAssertEqual(pinAffinityCalls.count, 3)
        XCTAssertTrue(pinAffinityCalls.contains(where: { $0.name == "beta.json" && $0.authIndex == "idx-beta" }))
        XCTAssertTrue(pinAffinityCalls.contains(where: { $0.name == "paused.json" && $0.authIndex == "idx-paused" }))
        XCTAssertTrue(pinAffinityCalls.contains(where: { $0.name == nil && $0.authIndex == "idx-non-file" }))
        XCTAssertFalse(pinAffinityCalls.contains(where: { $0.name == "claude.json" || $0.authIndex == "idx-claude" }))

        await mock.resetLogs()
        _ = try await source.togglePin(alias: "alpha")
        let unpinAffinityCalls = await mock.clearAffinityCalls
        XCTAssertEqual(unpinAffinityCalls.count, 1)
        XCTAssertEqual(unpinAffinityCalls.first?.name, "alpha.json")
        XCTAssertEqual(unpinAffinityCalls.first?.authIndex, "idx-alpha")
    }

    func testSymlinkedSupportDirectoryHardLinkAndInvalidPriorityBoundsAreRejected() async throws {
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 2, auth: auth, store: store)
        let beta = try await addCodexAccount(alias: "beta", fileName: "beta.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha, beta])

        // 1. previousPriority > pinnedPriority rejected on read.
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let pinURL = root.appendingPathComponent("gateway-pin.json")
        let invertedBytes = try JSONEncoder().encode(
            GatewayPinRecord(credentialName: "alpha.json", previousPriority: 5, pinnedPriority: 2)
        )
        try invertedBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)
        let invertedPinned = await source.pinnedAlias()
        XCTAssertNil(invertedPinned)

        // 2. Hard-linked gateway-pin.json (st_nlink > 1) rejected on read.
        let validBytes = try JSONEncoder().encode(
            GatewayPinRecord(credentialName: "alpha.json", previousPriority: 0, pinnedPriority: 2)
        )
        try validBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)
        let hardLinkURL = root.appendingPathComponent("pin-hardlink.json")
        XCTAssertEqual(link(pinURL.path, hardLinkURL.path), 0)
        let hardLinkedPinned = await source.pinnedAlias()
        XCTAssertNil(hardLinkedPinned)
        try FileManager.default.removeItem(at: hardLinkURL)

        // 3. Symlinked supportDirectory rejected on read, write, and delete!
        let symlinkRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: symlinkRoot) }

        let symlinkSource = GatewayCodexAccounts(supportDirectory: symlinkRoot, legacyStore: store, managementProvider: mock.provider)
        // Ensure valid record exists in real root.
        try validBytes.write(to: pinURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)

        // Read via symlinked supportDirectory must fail closed.
        let readViaSymlink = await symlinkSource.pinnedAlias()
        XCTAssertNil(readViaSymlink)
        // Must NOT delete pin file inside real root!
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        // Delete via symlinked supportDirectory (triggered by setPriority/setDisabled) must NOT unlink target!
        try await symlinkSource.setPriority(3, alias: "alpha")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinURL.path))

        // Write via symlinked supportDirectory must fail with .settingsUnavailable and roll back target!
        try FileManager.default.removeItem(at: pinURL)
        do {
            _ = try await symlinkSource.togglePin(alias: "beta")
            XCTFail("Expected settingsUnavailable when supportDirectory is a symlink")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path))
        let betaAfterSymlinkFail = await source.account("beta")
        XCTAssertEqual(betaAfterSymlinkFail?.priority, 0)
    }

    func testAppEngineRedactsUnexpectedErrorsEnforcesExpectedEngineAndSurfacesRoutingErrors() async throws {
        struct LeakyError: LocalizedError {
            var errorDescription: String? { "token=secret-abc path=/Users/private/alpha.json email=leak@example.test" }
        }
        let (root, auth, store) = try fixture()
        let alpha = try await addCodexAccount(alias: "alpha", fileName: "alpha.json", priority: 0, auth: auth, store: store)
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [alpha])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            configManager: CodexConfigManager(codexHome: root, supportDir: root),
            supportDir: root,
            gatewayAccounts: source
        )

        let eventBox = EventRecorder()
        await engine.setEventHandler { event in
            if case .snapshotChanged = event {
                Task { await eventBox.recordSnapshotChanged() }
            }
        }

        // 1. Unexpected non-GatewayError is redacted and emits .snapshotChanged.
        await mock.setProviderError(LeakyError())
        let redacted = await engine.toggleStickyAccount("alpha", expectedEngine: .gateway)
        XCTAssertEqual(redacted, "The gateway request failed.")
        XCTAssertFalse(redacted?.contains("secret-abc") ?? true)
        XCTAssertFalse(redacted?.contains("alpha.json") ?? true)
        XCTAssertFalse(redacted?.contains("leak@example.test") ?? true)

        // 2. setAccountRouting surfaces sanitized error on gateway failure.
        let routingError = await engine.setAccountRouting("alpha", enabled: false, expectedEngine: .gateway)
        XCTAssertEqual(routingError, "The gateway request failed.")

        // 3. Mismatched expectedEngine returns nil quietly without calling management.
        await mock.setProviderError(nil)
        await mock.resetLogs()
        let mismatchedPin = await engine.toggleStickyAccount("alpha", expectedEngine: .legacy)
        XCTAssertNil(mismatchedPin)
        let mismatchedRouting = await engine.setAccountRouting("alpha", enabled: false, expectedEngine: .legacy)
        XCTAssertNil(mismatchedRouting)
        let callsAfterMismatch = await mock.setPriorityCalls
        XCTAssertTrue(callsAfterMismatch.isEmpty)

        // Wait briefly for event handler task to flush.
        for _ in 0..<10 { await Task.yield() }
        let snapshotChangedCount = await eventBox.snapshotChangedCount
        XCTAssertGreaterThanOrEqual(snapshotChangedCount, 2)
    }

    func testGatewaySupervisorManagementSessionRejectsWhenStoppedOrUnreachable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let binary = dir.appendingPathComponent("fake-gateway")
        try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

        let probeState = SupervisorProbeFlag()
        let keys = InMemoryGatewayKeys()
        let fakeHash = "$2a$10$" + String(repeating: "a", count: 53)
        let supervisor = GatewaySupervisor(
            dataDirectory: dir,
            binary: binary,
            keys: keys,
            hash: { _, _, _ in fakeHash },
            probe: { _ in
                let reachable = await probeState.isReachable
                return GatewaySnapshot(status: reachable ? .reachable : .unreachable, version: reachable ? "8.1.14" : nil)
            },
            initialBackoff: .milliseconds(100),
            probeDelayOverride: .seconds(30),
            unhealthyProbeThreshold: 3,
            diagnosticsLog: DiagnosticsLog(url: dir.appendingPathComponent("diag.jsonl"))
        )
        addTeardownBlock { await supervisor.stop() }

        // 1. Stopped supervisor rejects with .unavailable.
        do {
            _ = try await supervisor.managementSession()
            XCTFail("Expected unavailable when supervisor is stopped")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }

        // 2. Start supervisor until running, verify reachable session works, then flip probe to unreachable -> rejects!
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: 58_991))
        let deadline = ContinuousClock.now + .seconds(4)
        while await supervisor.runtime.phase != .running && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let phase = await supervisor.runtime.phase
        XCTAssertEqual(phase, .running)

        let (liveSnapshot, _) = try await supervisor.managementSession()
        XCTAssertEqual(liveSnapshot.status, .reachable)

        await probeState.setReachable(false)
        do {
            _ = try await supervisor.managementSession()
            XCTFail("Expected unavailable when probe reports unreachable")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        await supervisor.stop()
    }

    func testEmailBasedAliasesPlanDisambiguationSanitizerSafetyAndFallback() async throws {
        let (root, auth, store) = try fixture()
        try writeCodexCredentialFile(
            auth.appendingPathComponent("a-alice.json"),
            accountID: "acct-alice",
            userID: "user-alice",
            email: "alice@example.test",
            planType: "plus",
            priority: 1
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("b-multi-1.json"),
            accountID: "acct-alex-plus-1",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 5
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("c-multi-team.json"),
            accountID: "acct-alex-team",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "team",
            priority: 4
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("d-multi-plus-2.json"),
            accountID: "acct-alex-plus-2",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 3
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("e-multi-plus-3.json"),
            accountID: "acct-alex-plus-3",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 2
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("f-quoted.json"),
            accountID: "acct-quoted",
            userID: "user-quoted",
            email: "\"quoted.user\"@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("g-no-email.json"),
            accountID: "acct-no-email",
            userID: "user-no-email",
            email: "",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("h-bad-email.json"),
            accountID: "acct-bad-email",
            userID: "user-bad-email",
            email: "not-an-email",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("i-long-1.json"),
            accountID: "acct-long-1",
            userID: "user-long",
            email: "\(String(repeating: "x", count: 72))@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("j-long-2.json"),
            accountID: "acct-long-2",
            userID: "user-long",
            email: "\(String(repeating: "x", count: 72))@example.test",
            planType: "team",
            priority: 0
        )

        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let accounts = await source.all()
        let byAccountID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.accountID, $0) })

        XCTAssertEqual(byAccountID["acct-alice"]?.alias, "alice")
        XCTAssertEqual(byAccountID["acct-alex-plus-1"]?.alias, "alex.dev")
        XCTAssertEqual(byAccountID["acct-alex-team"]?.alias, "alex.dev - team")
        XCTAssertEqual(byAccountID["acct-alex-plus-2"]?.alias, "alex.dev - plus")
        let thirdPlusAlias = try XCTUnwrap(byAccountID["acct-alex-plus-3"]?.alias)
        XCTAssertTrue(
            thirdPlusAlias.hasPrefix("alex.dev - plus - "),
            "expected short-ID collision suffix, got \(thirdPlusAlias)"
        )
        XCTAssertEqual(thirdPlusAlias.count, "alex.dev - plus - ".count + 4)

        XCTAssertEqual(byAccountID["acct-quoted"]?.alias, "quoted.user")

        let noEmailAlias = try XCTUnwrap(byAccountID["acct-no-email"]?.alias)
        XCTAssertTrue(noEmailAlias.hasPrefix("Gateway "))
        XCTAssertEqual(noEmailAlias.count, "Gateway ".count + 16)

        let badEmailAlias = try XCTUnwrap(byAccountID["acct-bad-email"]?.alias)
        XCTAssertTrue(badEmailAlias.hasPrefix("Gateway "))
        XCTAssertEqual(badEmailAlias.count, "Gateway ".count + 16)

        let longTeamAlias = try XCTUnwrap(byAccountID["acct-long-2"]?.alias)
        XCTAssertLessThanOrEqual(longTeamAlias.unicodeScalars.count, 64)
        XCTAssertTrue(longTeamAlias.hasSuffix(" - team"))

        let privateValues = Set(accounts.flatMap { [$0.email, $0.accountID, $0.accessToken] })
        for account in accounts {
            XCTAssertEqual(
                AgentSanitizer.safeAlias(account.alias, privateValues: privateValues),
                account.alias,
                "gateway alias \(account.alias) must remain compatible with AgentSanitizer.safeAlias"
            )
        }
    }

    func testPriorityAndHealthOrderPreventAlphabeticalAliasTheft() async throws {
        let (root, auth, store) = try fixture()
        await store.upsert(Account(
            alias: "alex.dev",
            email: "alex.dev@example.test",
            accountID: "acct-shared-plus",
            userID: "user-alex",
            credentialAccountID: "acct-shared-plus",
            accessToken: "legacy-access"
        ))

        // Lower-priority OAuth file sorts alphabetically BEFORE the pinned 32-hex imported file ("-" < "5").
        let oauthFile = "codex-11223344-alex.dev@example.test-plus.json"
        let importedFile = "codex-11223344556677889900aabbccddeeff.json"
        XCTAssertLessThan(oauthFile, importedFile)

        try writeCodexCredentialFile(
            auth.appendingPathComponent(oauthFile),
            accountID: "acct-shared-plus",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-05T10:00:00Z"
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent(importedFile),
            accountID: "acct-shared-plus",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 10,
            lastRefresh: "2026-12-01T10:00:00Z"
        )

        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let accounts = await source.all()
        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts[0].priority, 10)
        XCTAssertEqual(accounts[0].alias, "alex.dev")
        XCTAssertEqual(accounts[1].priority, 0)
        XCTAssertEqual(accounts[1].alias, "alex.dev - plus")

        // Equal priority tie-breakers: enabled beats disabled (even with higher priority),
        // healthy beats stale, newer last_refresh beats older last_refresh.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("0-disabled-high.json"),
            accountID: "acct-tie",
            userID: "user-tie",
            email: "tie@example.test",
            planType: "plus",
            priority: 99,
            disabled: true,
            lastRefresh: "2026-12-06T12:00:00Z",
            revision: "disabled-high"
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("a-stale-older.json"),
            accountID: "acct-tie",
            userID: "user-tie",
            email: "tie@example.test",
            planType: "plus",
            priority: 0,
            exp: 1,
            lastRefresh: "2026-12-05T12:00:00Z",
            revision: "stale"
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("b-healthy-older.json"),
            accountID: "acct-tie",
            userID: "user-tie",
            email: "tie@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-04T12:00:00Z",
            revision: "older"
        )
        let newerToken = try writeCodexCredentialFile(
            auth.appendingPathComponent("c-healthy-newer.json"),
            accountID: "acct-tie",
            userID: "user-tie",
            email: "tie@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-05T11:30:00.500Z",
            revision: "newer"
        )

        let tieAccounts = (await source.all()).filter { $0.accountID == "acct-tie" }
        let winner = try XCTUnwrap(tieAccounts.first(where: { $0.alias == "tie" }))
        XCTAssertTrue(winner.routingEnabled)
        XCTAssertFalse(winner.needsLogin)
        XCTAssertEqual(winner.accessToken, newerToken)
        let staleEntry = try XCTUnwrap(tieAccounts.first(where: { $0.needsLogin }))
        XCTAssertNotEqual(staleEntry.alias, "tie")
        let disabledEntry = try XCTUnwrap(tieAccounts.first(where: { !$0.routingEnabled }))
        XCTAssertNotEqual(disabledEntry.alias, "tie")
    }

    func testReconcileDuplicateCredentialsMigratesPinPriorityClearsAffinityAndPreservesDistinctWorkspaces() async throws {
        let (root, auth, store) = try fixture()
        await store.upsert(Account(
            alias: "alex.dev",
            email: "alex.dev@example.test",
            accountID: "acct-plus",
            userID: "user-alex",
            credentialAccountID: "acct-plus",
            accessToken: "legacy-access"
        ))

        let importedFile = "codex-11223344556677889900aabbccddeeff.json"
        let oauthFile = "codex-11223344-alex.dev@example.test-plus.json"
        let teamFile = "codex-99aa11bb-alex.dev@example.test-team.json"

        try writeCodexCredentialFile(
            auth.appendingPathComponent(importedFile),
            accountID: "acct-plus",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 10
        )
        let importedGateway = GatewayAccount(
            id: "gw-imported", provider: "codex", email: "alex.dev@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 10, credentialName: importedFile, authIndex: "idx-imported"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [importedGateway])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Pin the imported file at priority 10.
        let pinResult = try await source.togglePin(alias: "alex.dev")
        XCTAssertEqual(pinResult, .pinned(alias: "alex.dev", priority: 10))
        await mock.resetLogs()

        // Snapshot filenames before OAuth re-login.
        let beforeReLogin = await source.credentialFileNames()
        XCTAssertEqual(beforeReLogin, [importedFile])

        // OAuth saves the new duplicate file for the exact same workspace & user.
        try writeCodexCredentialFile(
            auth.appendingPathComponent(oauthFile),
            accountID: "acct-plus",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-oauth", provider: "codex", email: "alex.dev@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: oauthFile, authIndex: "idx-oauth"
        ))

        let removed = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeReLogin)
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: auth.appendingPathComponent(importedFile).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(oauthFile).path))

        let removedNames = await mock.removedNames
        XCTAssertEqual(removedNames, [importedFile])
        let clearedAffinity = await mock.clearAffinityNames
        XCTAssertEqual(clearedAffinity, [importedFile])
        let priorityCalls = await mock.setPriorityCalls
        XCTAssertEqual(priorityCalls, [.init(name: oauthFile, priority: 10)])

        let pinRecord = try JSONDecoder().decode(
            GatewayPinRecord.self,
            from: Data(contentsOf: root.appendingPathComponent("gateway-pin.json"))
        )
        XCTAssertEqual(pinRecord, GatewayPinRecord(credentialName: oauthFile, previousPriority: 10, pinnedPriority: 10))
        let pinnedAfter = await source.pinnedAlias()
        XCTAssertEqual(pinnedAfter, "alex.dev")
        let remainingAfterReLogin = await source.all()
        XCTAssertEqual(remainingAfterReLogin.count, 1)
        XCTAssertEqual(remainingAfterReLogin.first?.alias, "alex.dev")
        XCTAssertEqual(remainingAfterReLogin.first?.priority, 10)

        // Now add a DIFFERENT workspace (team) under the SAME email -> must NOT delete either account!
        await mock.resetLogs()
        let beforeTeamSignIn = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent(teamFile),
            accountID: "acct-team",
            userID: "user-alex",
            email: "alex.dev@example.test",
            planType: "team",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-team", provider: "codex", email: "alex.dev@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: teamFile, authIndex: "idx-team"
        ))

        let teamRemoved = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeTeamSignIn)
        XCTAssertEqual(teamRemoved, 0)
        let removedAfterTeam = await mock.removedNames
        XCTAssertTrue(removedAfterTeam.isEmpty)
        let accountsAfterTeam = await source.all()
        XCTAssertEqual(Set(accountsAfterTeam.map(\.alias)), ["alex.dev", "alex.dev - team"])
    }

    func testReconcileDuplicateCredentialsNeverDeletesStaleFileWhenPriorityPinOrRemoveFails() async throws {
        let (root, auth, store) = try fixture()
        let staleFile = "codex-stale.json"
        let freshFile = "codex-fresh.json"

        try writeCodexCredentialFile(
            auth.appendingPathComponent(staleFile),
            accountID: "acct-same",
            userID: "user-same",
            email: "owner@example.test",
            planType: "plus",
            priority: 8
        )
        let staleGateway = GatewayAccount(
            id: "gw-stale", provider: "codex", email: "owner@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 8, credentialName: staleFile, authIndex: "idx-stale"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [staleGateway])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        _ = try await source.togglePin(alias: "owner")
        let previousNames = await source.credentialFileNames()

        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshFile),
            accountID: "acct-same",
            userID: "user-same",
            email: "owner@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-fresh", provider: "codex", email: "owner@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshFile, authIndex: "idx-fresh"
        ))

        let pinURL = root.appendingPathComponent("gateway-pin.json")

        // 1. Priority migration failure -> stale file stays, pin stays on staleFile.
        await mock.setPriorityHook { name, priority in
            if name == freshFile && priority == 8 { throw GatewayError.unavailable }
        }
        do {
            _ = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: previousNames)
            XCTFail("expected setPriority failure")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleFile).path))
        let pinAfterPriorityFail = try JSONDecoder().decode(GatewayPinRecord.self, from: Data(contentsOf: pinURL))
        XCTAssertEqual(pinAfterPriorityFail.credentialName, staleFile)

        // 2. Pin write failure -> fresh priority rolled back to 0, stale file stays!
        let pinBackup = root.appendingPathComponent("pin-backup.json")
        await mock.setPriorityHook { name, priority in
            if name == freshFile && priority == 8 {
                try FileManager.default.moveItem(at: pinURL, to: pinBackup)
                try FileManager.default.createDirectory(at: pinURL, withIntermediateDirectories: false)
            }
        }
        do {
            _ = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: previousNames)
            XCTFail("expected settingsUnavailable on pin write")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .settingsUnavailable)
        }
        try FileManager.default.removeItem(at: pinURL)
        try FileManager.default.moveItem(at: pinBackup, to: pinURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleFile).path))
        let freshAfterPinFail = (await source.all()).first(where: { $0.priority == 0 })
        XCTAssertNotNil(freshAfterPinFail)

        // 3. Remove failure -> pin restored to staleFile AND fresh priority rolled back to 0!
        await mock.setPriorityHook(nil)
        await mock.setRemoveHook { _ in throw GatewayError.unavailable }
        do {
            _ = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: previousNames)
            XCTFail("expected remove failure")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleFile).path))
        let pinAfterRemoveFail = try JSONDecoder().decode(GatewayPinRecord.self, from: Data(contentsOf: pinURL))
        XCTAssertEqual(pinAfterRemoveFail.credentialName, staleFile)
        let prioritiesAfterRemoveFail = (await source.all()).map(\.priority).sorted()
        XCTAssertEqual(prioritiesAfterRemoveFail, [0, 8])
    }

    func testRefreshUsageHandles401GatewayRefreshRevokedDedupeUnreachableRetryAndTransientCachePreservation() async throws {
        let (root, auth, store) = try fixture()
        let fileURL = auth.appendingPathComponent("alice.json")
        let token1 = try writeCodexCredentialFile(
            fileURL,
            accountID: "acct-alice",
            userID: "user-alice",
            email: "alice@example.test",
            planType: "plus",
            priority: 1,
            revision: "rev-1"
        )
        let gatewayAccount = GatewayAccount(
            id: "gw-alice", provider: "codex", email: "alice@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 1, credentialName: "alice.json", authIndex: "idx-alice"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [gatewayAccount])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let usage = ConfigurableUsageProbe()

        // 1. Initial successful usage fetch populates cache.
        let initialWindows = [
            UsageWindow(label: "5h", usedPercent: 12, windowSeconds: 18_000, resetAt: nil),
            UsageWindow(label: "Weekly", usedPercent: 34, windowSeconds: 604_800, resetAt: nil),
        ]
        await usage.setHandler { _, _ in initialWindows }
        let firstPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(firstPass.first?.usage, initialWindows)
        XCTAssertEqual(firstPass.first?.needsLogin, false)

        // 2. Transient HTTP 500 error preserves cached windows and keeps needsLogin == false.
        await usage.setHandler { _, _ in throw UsageClient.UsageError.http(500) }
        let transientPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(transientPass.first?.usage, initialWindows)
        XCTAssertEqual(transientPass.first?.needsLogin, false)
        let cachedAfterTransient = await source.account("alice")
        XCTAssertEqual(cachedAfterTransient?.usage, initialWindows)
        XCTAssertEqual(cachedAfterTransient?.needsLogin, false)

        // 3. HTTP 401 triggers gateway POST credentials/refresh -> token rotates on disk -> retry succeeds!
        let recoveredWindows = [
            UsageWindow(label: "5h", usedPercent: 18, windowSeconds: 18_000, resetAt: nil),
            UsageWindow(label: "Weekly", usedPercent: 40, windowSeconds: 604_800, resetAt: nil),
        ]
        let token2 = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "rev-2")
        await mock.setRefreshHook { [fileURL] _ in
            try Self.rewriteToken(fileURL, token: token2)
        }
        await usage.setHandler { token, _ in
            if token == token1 { throw UsageClient.UsageError.unauthorized }
            return recoveredWindows
        }
        let recoveredPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(recoveredPass.first?.usage, recoveredWindows)
        XCTAssertEqual(recoveredPass.first?.needsLogin, false)
        XCTAssertEqual(recoveredPass.first?.accessToken, token2)
        let refreshCallsAfterRecovery = await mock.refreshCalls
        XCTAssertEqual(refreshCallsAfterRecovery, ["alice.json"])

        // 4. HTTP 401 when gateway is temporarily unreachable -> needsLogin == true, windows cleared,
        //    and does NOT suppress retry once gateway recovers!
        await mock.resetLogs()
        await usage.resetCalls()
        await mock.setProviderError(GatewayError.unavailable)
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let unreachablePass = await source.refreshUsage(using: usage)
        XCTAssertEqual(unreachablePass.first?.needsLogin, true)
        XCTAssertEqual(unreachablePass.first?.usage, [])

        // Gateway recovers -> next refreshUsage retries management.refresh and recovers quota bars!
        let token3 = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "rev-3")
        await mock.setProviderError(nil)
        await mock.setRefreshHook { [fileURL] _ in
            try Self.rewriteToken(fileURL, token: token3)
        }
        await usage.setHandler { token, _ in
            if token == token3 { return recoveredWindows }
            throw UsageClient.UsageError.unauthorized
        }
        let afterRecoveryPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(afterRecoveryPass.first?.needsLogin, false)
        XCTAssertEqual(afterRecoveryPass.first?.usage, recoveredWindows)
        let refreshCallsAfterGatewayBack = await mock.refreshCalls
        XCTAssertEqual(refreshCallsAfterGatewayBack, ["alice.json"])

        // 5. HTTP 401 when refresh fails (revoked) -> needsLogin == true, clears windows,
        //    and skips redundant refresh/usage fetches on subsequent ticks until access_token changes!
        await mock.resetLogs()
        await usage.resetCalls()
        await mock.setRefreshHook { _ in throw GatewayError.unavailable }
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let revokedPass1 = await source.refreshUsage(using: usage)
        XCTAssertEqual(revokedPass1.first?.needsLogin, true)
        XCTAssertEqual(revokedPass1.first?.usage, [])
        let refreshCountPass1 = await mock.refreshCalls.count
        let usageCountPass1 = await usage.callCount
        XCTAssertEqual(refreshCountPass1, 1)
        XCTAssertEqual(usageCountPass1, 1)

        // Second tick with same revoked token: zero additional usage or refresh calls!
        let revokedPass2 = await source.refreshUsage(using: usage)
        XCTAssertEqual(revokedPass2.first?.needsLogin, true)
        XCTAssertEqual(revokedPass2.first?.usage, [])
        let refreshCountPass2 = await mock.refreshCalls.count
        let usageCountPass2 = await usage.callCount
        XCTAssertEqual(refreshCountPass2, 1)
        XCTAssertEqual(usageCountPass2, 1)

        // Replacing access_token on disk auto-clears needsLogin immediately and allows fresh fetch!
        let token4 = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "rev-4")
        try Self.rewriteToken(fileURL, token: token4)
        let accountAfterDiskRotation = await source.account("alice")
        XCTAssertEqual(accountAfterDiskRotation?.needsLogin, false)
        await usage.setHandler { _, _ in initialWindows }
        let postRotationPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(postRotationPass.first?.needsLogin, false)
        XCTAssertEqual(postRotationPass.first?.usage, initialWindows)

        // 6. HTTP 401 -> refresh rotates to token5 -> retry throws transient 503 -> preserves cached windows and clears needsLogin!
        await mock.resetLogs()
        await usage.resetCalls()
        let token5 = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "rev-5")
        await mock.setRefreshHook { [fileURL] _ in
            try Self.rewriteToken(fileURL, token: token5)
        }
        await usage.setHandler { token, _ in
            if token == token4 { throw UsageClient.UsageError.unauthorized }
            throw UsageClient.UsageError.http(503)
        }
        let retryTransientPass = await source.refreshUsage(using: usage)
        XCTAssertEqual(retryTransientPass.first?.needsLogin, false)
        XCTAssertEqual(retryTransientPass.first?.usage, initialWindows)
        XCTAssertEqual(retryTransientPass.first?.accessToken, token5)

        // 7. HTTP 401 -> refresh rotates to token6 -> retry STILL returns 401 -> marks needsLogin and suppresses repeat refreshes!
        await mock.resetLogs()
        await usage.resetCalls()
        let token6 = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "rev-6")
        await mock.setRefreshHook { [fileURL] _ in
            try Self.rewriteToken(fileURL, token: token6)
        }
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let double401Pass1 = await source.refreshUsage(using: usage)
        XCTAssertEqual(double401Pass1.first?.needsLogin, true)
        XCTAssertEqual(double401Pass1.first?.usage, [])
        let double401RefreshCount1 = await mock.refreshCalls.count
        let double401UsageCount1 = await usage.callCount
        XCTAssertEqual(double401RefreshCount1, 1)
        XCTAssertEqual(double401UsageCount1, 2)

        let double401Pass2 = await source.refreshUsage(using: usage)
        XCTAssertEqual(double401Pass2.first?.needsLogin, true)
        XCTAssertEqual(double401Pass2.first?.usage, [])
        let double401RefreshCount2 = await mock.refreshCalls.count
        let double401UsageCount2 = await usage.callCount
        XCTAssertEqual(double401RefreshCount2, 1)
        XCTAssertEqual(double401UsageCount2, 2)
    }

    func testAppEngineReconcileGatewayCodexSignInDeduplicatesAndRefreshesUsage() async throws {
        let (root, auth, store) = try fixture()
        let oldFile = "codex-old.json"
        let newFile = "codex-new.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(oldFile),
            accountID: "acct-bj",
            userID: "user-bj",
            email: "bj@example.test",
            planType: "plus",
            priority: 6
        )
        let oldGateway = GatewayAccount(
            id: "gw-old", provider: "codex", email: "bj@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 6, credentialName: oldFile, authIndex: "idx-old"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [oldGateway])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let probe = GatewayQuotaProbe()
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            usage: probe,
            configManager: CodexConfigManager(codexHome: root, supportDir: root),
            supportDir: root,
            gatewayAccounts: source
        )

        let beforeNames = await engine.gatewayCodexCredentialNames()
        XCTAssertEqual(beforeNames, [oldFile])

        try writeCodexCredentialFile(
            auth.appendingPathComponent(newFile),
            accountID: "acct-bj",
            userID: "user-bj",
            email: "bj@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-new", provider: "codex", email: "bj@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: newFile, authIndex: "idx-new"
        ))

        await engine.reconcileGatewayCodexSignIn(previousCredentialNames: beforeNames)
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.accounts.count, 1)
        XCTAssertEqual(snap.accounts.first?.alias, "bj")
        XCTAssertEqual(snap.accounts.first?.priority, 6)
        XCTAssertEqual(snap.accounts.first?.usage.map(\.windowSeconds), [18_000, 604_800])
    }

    func testAliasSanitizerRulesCrossServiceCompatibilityLegacyPrecedenceAndFollowerOrdering() async throws {
        let (root, auth, store) = try fixture()
        // Legacy account with surrounding whitespace -> trimmed cleanly & cannot be stolen by unmatched workspace.
        await store.upsert(Account(
            alias: "  work-main  ",
            email: "work-main@example.test",
            accountID: "acct-z-legacy",
            userID: "user-legacy",
            credentialAccountID: "acct-z-legacy",
            accessToken: "legacy-work"
        ))
        // Legacy account whose alias looks like a generic reference -> rejected, falls back safely.
        await store.upsert(Account(
            alias: "Account 2",
            email: "reflegacy@example.test",
            accountID: "acct-ref-legacy",
            userID: "user-ref-legacy",
            credentialAccountID: "acct-ref-legacy",
            accessToken: "legacy-ref"
        ))

        // Unmatched workspace has smaller accountID & higher priority, same base name -> must NOT steal legacy alias!
        try writeCodexCredentialFile(
            auth.appendingPathComponent("a-unmatched.json"),
            accountID: "acct-a-unmatched",
            userID: "user-unmatched",
            email: "work-main@example.test",
            planType: "team",
            priority: 99
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("z-legacy.json"),
            accountID: "acct-z-legacy",
            userID: "user-legacy",
            email: "work-main@example.test",
            planType: "plus",
            priority: 0
        )
        // Plus sign preserved.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("plus-tag.json"),
            accountID: "acct-plus-tag",
            userID: "user-plus-tag",
            email: "dev+codex@example.test",
            planType: "plus",
            priority: 0
        )
        // Case-insensitive collision: UPPER vs lower.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("case-upper.json"),
            accountID: "acct-case-1",
            userID: "user-case-1",
            email: "ALICE@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("case-lower.json"),
            accountID: "acct-case-2",
            userID: "user-case-2",
            email: "alice@example.test",
            planType: "team",
            priority: 0
        )
        // Forbidden keywords in email & plan_type, looksLikeReference, and accountID prefix fallback.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("kw-email.json"),
            accountID: "acct-kw-email",
            userID: "user-kw-email",
            email: "my-email@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("kw-token.json"),
            accountID: "acct-kw-token",
            userID: "user-kw-token",
            email: "my-token@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("kw-bearer.json"),
            accountID: "acct-kw-bearer",
            userID: "user-kw-bearer",
            email: "bearer-user@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("looks-ref.json"),
            accountID: "acct-looks-ref",
            userID: "user-looks-ref",
            email: "account 1@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("ref-legacy.json"),
            accountID: "acct-ref-legacy",
            userID: "user-ref-legacy",
            email: "reflegacy@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("acct-prefix.json"),
            accountID: "synthetic-account",
            userID: "user-synth",
            email: "synthetic@example.test",
            planType: "plus",
            priority: 0
        )
        // Forbidden plan keyword is stripped on collision, falling back to shortID suffix.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("bad-plan-1.json"),
            accountID: "acct-badplan-1",
            userID: "user-badplan-1",
            email: "plancheck@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("bad-plan-2.json"),
            accountID: "acct-badplan-2",
            userID: "user-badplan-2",
            email: "plancheck@example.test",
            planType: "token",
            priority: 0
        )
        // Duplicate follower on workspace 1 must NOT steal distinct workspace 2's plan label ("dupe - plus").
        try writeCodexCredentialFile(
            auth.appendingPathComponent("dupe-ws1-primary.json"),
            accountID: "acct-dupe-1",
            userID: "user-dupe",
            email: "dupe@example.test",
            planType: "plus",
            priority: 5
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("dupe-ws1-follower.json"),
            accountID: "acct-dupe-1",
            userID: "user-dupe",
            email: "dupe@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("dupe-ws2.json"),
            accountID: "acct-dupe-2",
            userID: "user-dupe",
            email: "dupe@example.test",
            planType: "plus",
            priority: 0
        )

        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let accounts = await source.all()
        let byAccountID = Dictionary(grouping: accounts, by: \.accountID)

        XCTAssertEqual(byAccountID["acct-z-legacy"]?.first?.alias, "work-main")
        XCTAssertEqual(byAccountID["acct-a-unmatched"]?.first?.alias, "work-main - team")
        XCTAssertEqual(byAccountID["acct-plus-tag"]?.first?.alias, "dev+codex")
        XCTAssertEqual(byAccountID["acct-case-1"]?.first?.alias, "ALICE")
        XCTAssertEqual(byAccountID["acct-case-2"]?.first?.alias, "alice - team")

        for fallbackID in ["acct-kw-email", "acct-kw-token", "acct-kw-bearer", "acct-looks-ref", "synthetic-account"] {
            let alias = try XCTUnwrap(byAccountID[fallbackID]?.first?.alias, "missing \(fallbackID)")
            XCTAssertTrue(alias.hasPrefix("Gateway "), "expected Gateway fallback for \(fallbackID), got \(alias)")
        }
        // Rejected legacy alias "Account 2" falls back to sanitized email alias "reflegacy".
        XCTAssertEqual(byAccountID["acct-ref-legacy"]?.first?.alias, "reflegacy")

        let badPlan2Alias = try XCTUnwrap(byAccountID["acct-badplan-2"]?.first?.alias)
        XCTAssertFalse(badPlan2Alias.lowercased().contains("token"))
        XCTAssertTrue(badPlan2Alias.hasPrefix("plancheck - "))

        let ws1Accounts = try XCTUnwrap(byAccountID["acct-dupe-1"])
        XCTAssertEqual(ws1Accounts.first(where: { $0.priority == 5 })?.alias, "dupe")
        let ws1FollowerAlias = try XCTUnwrap(ws1Accounts.first(where: { $0.priority == 0 })?.alias)
        XCTAssertTrue(ws1FollowerAlias.hasPrefix("dupe - plus - "), "follower should get shortID suffix, got \(ws1FollowerAlias)")
        XCTAssertEqual(byAccountID["acct-dupe-2"]?.first?.alias, "dupe - plus")

        // Verify 100% compatibility with AgentSanitizer, QuotaReportService, and HeadlessWarmup!
        let privateValues = Set(accounts.flatMap { [$0.email, $0.accountID, $0.accessToken] })
        for account in accounts {
            XCTAssertEqual(
                AgentSanitizer.safeAlias(account.alias, privateValues: privateValues),
                account.alias,
                "AgentSanitizer rejected \(account.alias)"
            )
        }

        let probe = GatewayQuotaProbe()
        let reportService = QuotaReportService(usageService: probe, resetService: probe)
        let quotaReport = try await reportService.fetch(accounts: accounts, activeAlias: nil)
        XCTAssertEqual(quotaReport.accounts.count, accounts.count)
        XCTAssertEqual(Set(quotaReport.accounts.map(\.alias)), Set(accounts.map(\.alias)))

        let warmupService = QuotaWarmupService(
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup-ledger.json"))
        )
        let warmupReport = await HeadlessWarmup.run(
            proxyURL: nil,
            store: store,
            settings: .default,
            warmupService: warmupService,
            gatewayAccounts: source
        )
        XCTAssertEqual(warmupReport.accounts.map(\.alias), accounts.map(\.alias))
    }

    func testAssignUniqueAliasTerminatesAndHandlesAdversarialSensitiveIDsAndArchivedLegacy() async throws {
        let (root, auth, store) = try fixture()
        var archivedLegacy = Account(
            alias: "archived-primary",
            email: "archived-user@example.test",
            accountID: "acct-archived-ws",
            userID: "user-archived",
            credentialAccountID: "acct-archived-ws",
            accessToken: "legacy-archived"
        )
        archivedLegacy.archivedAt = Date()
        await store.upsert(archivedLegacy)

        // Archived legacy alias must be ignored so email alias is used instead.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("archived.json"),
            accountID: "acct-archived-ws",
            userID: "user-archived",
            email: "archived-user@example.test",
            planType: "plus",
            priority: 0
        )
        // credentialOwnerID (jwtAccountID) 8-char prefix containment rejects email local part.
        try writeCodexCredentialFile(
            auth.appendingPathComponent("owner-prefix.json"),
            accountID: "acct-outer-normal",
            jwtAccountID: "secretow999999",
            userID: "user-owner-prefix",
            email: "mysecretow@example.test",
            planType: "plus",
            priority: 0
        )
        // Account ID equal to "gateway" forces safe alternate opaque prefix ("Codex <shortID>").
        try writeCodexCredentialFile(
            auth.appendingPathComponent("gateway-id.json"),
            accountID: "gateway",
            userID: "user-gateway-id",
            email: "",
            planType: nil,
            priority: 0
        )
        let sourceGateway = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let gatewayAccounts = await sourceGateway.all()
        let byID = Dictionary(uniqueKeysWithValues: gatewayAccounts.map { ($0.accountID, $0) })
        XCTAssertEqual(byID["acct-archived-ws"]?.alias, "archived-user")
        let ownerPrefixAlias = try XCTUnwrap(byID["acct-outer-normal"]?.alias)
        XCTAssertFalse(ownerPrefixAlias.lowercased().contains("secretow"))
        let gatewayIDAlias = try XCTUnwrap(byID["gateway"]?.alias)
        XCTAssertTrue(gatewayIDAlias.hasPrefix("Codex "), "expected alternate safe prefix for account_id=gateway, got \(gatewayIDAlias)")
        let safePrivateValues = Set(gatewayAccounts.flatMap { [$0.email, $0.accountID, $0.credentialAccountID ?? "", $0.accessToken] }.filter { !$0.isEmpty })
        for account in gatewayAccounts {
            XCTAssertEqual(
                AgentSanitizer.safeAlias(account.alias, privateValues: safePrivateValues),
                account.alias,
                "AgentSanitizer rejected \(account.alias)"
            )
        }

        // Degenerate 1-char sensitive ID ("a" and "-") must NEVER infinite-loop even with collisions.
        let (rootAdv, authAdv, storeAdv) = try fixture()
        try writeCodexCredentialFile(
            authAdv.appendingPathComponent("adv-1.json"),
            accountID: "a",
            userID: "u1",
            email: "",
            planType: nil,
            priority: 0
        )
        try writeCodexCredentialFile(
            authAdv.appendingPathComponent("adv-2.json"),
            accountID: "-",
            userID: "u2",
            email: "a-b@example.test",
            planType: nil,
            priority: 0
        )
        let sourceAdv = GatewayCodexAccounts(supportDirectory: rootAdv, legacyStore: storeAdv)
        let advAccounts = await sourceAdv.all()
        XCTAssertEqual(advAccounts.count, 2)
        XCTAssertEqual(Set(advAccounts.map { $0.alias.lowercased() }).count, 2)
    }

    func testTogglePinOnDuplicateFollowerReturnsUpdatedAlias() async throws {
        let (root, auth, store) = try fixture()
        let fileA = "dup-a.json"
        let fileB = "dup-b.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(fileA),
            accountID: "acct-dup-pin",
            userID: "user-dup-pin",
            email: "dupuser@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-02T10:00:00Z",
            revision: "a"
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent(fileB),
            accountID: "acct-dup-pin",
            userID: "user-dup-pin",
            email: "dupuser@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-01T10:00:00Z",
            revision: "b"
        )
        let gwA = GatewayAccount(
            id: "gw-dup-a", provider: "codex", email: "dupuser@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, weight: nil, status: nil, statusMessage: nil,
            credentialName: fileA, authIndex: "idx-dup-a"
        )
        let gwB = GatewayAccount(
            id: "gw-dup-b", provider: "codex", email: "dupuser@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, weight: nil, status: nil, statusMessage: nil,
            credentialName: fileB, authIndex: "idx-dup-b"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [gwA, gwB])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let before = await source.all()
        let followerAlias = try XCTUnwrap(before.first(where: { $0.alias != "dupuser" })?.alias)
        XCTAssertTrue(followerAlias.hasPrefix("dupuser - plus"))

        // Pinning the duplicate follower promotes it to leader ("dupuser") and returns the updated alias!
        let pinned = try await source.togglePin(alias: followerAlias)
        XCTAssertEqual(pinned, .pinned(alias: "dupuser", priority: 1))
        let pinnedName = await source.pinnedAlias()
        XCTAssertEqual(pinnedName, "dupuser")

        // Unpinning demotes it back to follower and returns the updated follower alias!
        let unpinned = try await source.togglePin(alias: "dupuser")
        XCTAssertEqual(unpinned, .unpinned(alias: followerAlias, restoredPriority: 0))
    }

    func testConcurrentStaleJWTRefreshCoalescesWithoutPrematureNeedsLogin() async throws {
        let (root, auth, store) = try fixture()
        let fileURL = auth.appendingPathComponent("stale.json")
        let expiredToken = try writeCodexCredentialFile(
            fileURL,
            accountID: "acct-stale-coalesce",
            userID: "user-stale-coalesce",
            email: "stale@example.test",
            planType: "plus",
            priority: 0,
            exp: 100,
            revision: "expired-v1"
        )
        let gw = GatewayAccount(
            id: "gw-stale", provider: "codex", email: "stale@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, weight: nil, status: nil, statusMessage: nil,
            credentialName: "stale.json", authIndex: "idx-stale"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [gw])
        let usage = ConfigurableUsageProbe()
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // Seed cached windows on the account before concurrent stale-JWT refreshes begin.
        let cachedWindows = [UsageWindow(label: "5h", usedPercent: 11, windowSeconds: 18_000, resetAt: nil)]
        let freshWindows = [UsageWindow(label: "5h", usedPercent: 22, windowSeconds: 18_000, resetAt: nil)]
        let initialAccountRaw = await source.account("stale")
        let initialAccount = try XCTUnwrap(initialAccountRaw)
        await source.observe(initialAccount, windows: cachedWindows)

        let rotatedToken = makeSyntheticToken(
            accountID: "acct-stale-coalesce",
            userID: "user-stale-coalesce",
            exp: 4_102_444_800,
            revision: "fresh-v2"
        )
        let refreshGate = AsyncPauseGate()
        await mock.setRefreshHook { [fileURL] _ in
            await refreshGate.pauseOnce()
            try Self.rewriteToken(fileURL, token: rotatedToken)
        }
        await usage.setHandler { token, _ in
            if token == rotatedToken { return freshWindows }
            XCTAssertNotEqual(token, expiredToken, "expired JWT should refresh before usage.fetch")
            throw UsageClient.UsageError.unauthorized
        }

        let taskA = Task { await source.refreshUsage(using: usage, aliases: ["stale"]) }
        await refreshGate.waitUntilPaused()

        // Overlapping Task B arrives while Task A is suspended inside management.refresh.
        // It MUST coalesce behind beginRefresh(for:) instead of returning premature needsLogin=true or wiping windows.
        let taskB = Task { await source.refreshUsage(using: usage, aliases: ["stale"]) }
        try await Task.sleep(for: .milliseconds(25))
        let midFlightAccount = await source.account("stale")
        XCTAssertEqual(midFlightAccount?.usage, cachedWindows, "concurrent stale-JWT refresh must not prematurely wipe cached windows")

        await refreshGate.resume()
        let resA = await taskA.value
        let resB = await taskB.value
        XCTAssertEqual(resA.first?.needsLogin, false)
        XCTAssertEqual(resB.first?.needsLogin, false)
        XCTAssertEqual(resA.first?.usage, freshWindows)
        XCTAssertEqual(resB.first?.usage, freshWindows)
        let refreshCount = await mock.refreshCalls.count
        let maxConcurrent = await mock.maxConcurrentRefreshCalls
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(maxConcurrent, 1)
    }

    func testAliasesRemainStableAcrossTogglePinSetDisabledRefreshUsageAndLastRefreshUpdates() async throws {
        let (root, auth, store) = try fixture()
        let ws1File = "ws-one.json"
        let ws2File = "ws-two.json"
        let ws1URL = auth.appendingPathComponent(ws1File)
        let ws2URL = auth.appendingPathComponent(ws2File)

        try writeCodexCredentialFile(
            ws1URL,
            accountID: "acct-shared-1",
            userID: "user-shared",
            email: "shared@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-01T10:00:00Z",
            revision: "ws1-v1"
        )
        try writeCodexCredentialFile(
            ws2URL,
            accountID: "acct-shared-2",
            userID: "user-shared",
            email: "shared@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-01T09:00:00Z",
            revision: "ws2-v1"
        )
        let gw1 = GatewayAccount(
            id: "gw-1", provider: "codex", email: "shared@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: ws1File, authIndex: "idx-1"
        )
        let gw2 = GatewayAccount(
            id: "gw-2", provider: "codex", email: "shared@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: ws2File, authIndex: "idx-2"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [gw1, gw2])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        let initial = await source.all()
        let alias1 = try XCTUnwrap(initial.first(where: { $0.accountID == "acct-shared-1" })?.alias)
        let alias2 = try XCTUnwrap(initial.first(where: { $0.accountID == "acct-shared-2" })?.alias)
        XCTAssertEqual(alias1, "shared")
        XCTAssertEqual(alias2, "shared - plus")

        // 1. Pin workspace 2 -> aliases must NOT swap!
        let pinResult = try await source.togglePin(alias: alias2)
        XCTAssertEqual(pinResult, .pinned(alias: alias2, priority: 1))
        let afterPin = await source.all()
        XCTAssertEqual(afterPin.first(where: { $0.accountID == "acct-shared-1" })?.alias, alias1)
        XCTAssertEqual(afterPin.first(where: { $0.accountID == "acct-shared-2" })?.alias, alias2)

        // 2. Unpin workspace 2 -> aliases must NOT swap!
        let unpinResult = try await source.togglePin(alias: alias2)
        XCTAssertEqual(unpinResult, .unpinned(alias: alias2, restoredPriority: 0))
        let afterUnpin = await source.all()
        XCTAssertEqual(afterUnpin.first(where: { $0.accountID == "acct-shared-1" })?.alias, alias1)
        XCTAssertEqual(afterUnpin.first(where: { $0.accountID == "acct-shared-2" })?.alias, alias2)

        // 3. Disable workspace 1 -> aliases must NOT swap!
        try await source.setDisabled(true, alias: alias1)
        let afterDisable = await source.all()
        XCTAssertEqual(afterDisable.first(where: { $0.accountID == "acct-shared-1" })?.alias, alias1)
        XCTAssertEqual(afterDisable.first(where: { $0.accountID == "acct-shared-2" })?.alias, alias2)
        try await source.setDisabled(false, alias: alias1)

        // 4. Update last_refresh on workspace 2 to be much newer -> aliases must NOT swap!
        try writeCodexCredentialFile(
            ws2URL,
            accountID: "acct-shared-2",
            userID: "user-shared",
            email: "shared@example.test",
            planType: "plus",
            priority: 0,
            lastRefresh: "2026-12-06T12:00:00Z",
            revision: "ws2-v2"
        )
        let afterLastRefresh = await source.all()
        XCTAssertEqual(afterLastRefresh.first(where: { $0.accountID == "acct-shared-1" })?.alias, alias1)
        XCTAssertEqual(afterLastRefresh.first(where: { $0.accountID == "acct-shared-2" })?.alias, alias2)

        // 5. Mark workspace 1 needsLogin via refreshUsage -> aliases must NOT swap!
        let usage = ConfigurableUsageProbe()
        await mock.setRefreshHook { _ in throw GatewayError.unavailable }
        await usage.setHandler { _, accountID in
            if accountID == "acct-shared-1" { throw UsageClient.UsageError.unauthorized }
            return [UsageWindow(label: "5h", usedPercent: 10, windowSeconds: 18_000, resetAt: nil)]
        }
        _ = await source.refreshUsage(using: usage)
        let afterNeedsLogin = await source.all()
        let ws1After = try XCTUnwrap(afterNeedsLogin.first(where: { $0.accountID == "acct-shared-1" }))
        let ws2After = try XCTUnwrap(afterNeedsLogin.first(where: { $0.accountID == "acct-shared-2" }))
        XCTAssertTrue(ws1After.needsLogin)
        XCTAssertEqual(ws1After.alias, alias1)
        XCTAssertEqual(ws2After.alias, alias2)
    }

    func testReconcileDuplicateCredentialsPinPreviousPriorityPeerAffinityAndEdgeCases() async throws {
        let (root, auth, store) = try fixture()
        let staleFile = "codex-stale.json"
        let freshFile = "codex-fresh.json"
        let gammaFile = "codex-gamma.json"

        try writeCodexCredentialFile(
            auth.appendingPathComponent(staleFile),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent(gammaFile),
            accountID: "acct-gamma",
            userID: "user-gamma",
            email: "gamma@example.test",
            planType: "plus",
            priority: 9
        )
        let staleGW = GatewayAccount(
            id: "gw-stale", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: staleFile, authIndex: "idx-stale"
        )
        let gammaGW = GatewayAccount(
            id: "gw-gamma", provider: "codex", email: "gamma@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 9, credentialName: gammaFile, authIndex: "idx-gamma"
        )
        let nonFileCodex = GatewayAccount(
            id: "gw-mem", provider: "codex", email: "mem@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: nil, authIndex: "idx-mem"
        )
        let claude = GatewayAccount(
            id: "gw-claude", provider: "claude", email: "claude@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 100, credentialName: "claude.json", authIndex: "idx-claude"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [staleGW, gammaGW, nonFileCodex, claude])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)

        // 1. Pin stale (previousPriority: 0, pinnedPriority: 10), then reconcile with fresh; best-effort affinity failure succeeds!
        let pinned = try await source.togglePin(alias: "main")
        XCTAssertEqual(pinned, .pinned(alias: "main", priority: 10))
        let beforeNames = await source.credentialFileNames()
        await mock.resetLogs()
        await mock.setFailClearAffinity(true)

        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshFile),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-fresh", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshFile, authIndex: "idx-fresh"
        ))

        let removed1 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeNames)
        XCTAssertEqual(removed1, 1)
        let pinRecord1 = try JSONDecoder().decode(
            GatewayPinRecord.self,
            from: Data(contentsOf: root.appendingPathComponent("gateway-pin.json"))
        )
        XCTAssertEqual(pinRecord1, GatewayPinRecord(credentialName: freshFile, previousPriority: 0, pinnedPriority: 10))

        // Peer affinity cleared on stale, gamma, and non-file Codex peer, NEVER on claude or fresh!
        let affinityCalls = await mock.clearAffinityCalls
        XCTAssertTrue(affinityCalls.contains(where: { $0.name == staleFile }))
        XCTAssertTrue(affinityCalls.contains(where: { $0.name == gammaFile && $0.authIndex == "idx-gamma" }))
        XCTAssertTrue(affinityCalls.contains(where: { $0.name == nil && $0.authIndex == "idx-mem" }))
        XCTAssertFalse(affinityCalls.contains(where: { $0.name == "claude.json" }))
        XCTAssertFalse(affinityCalls.contains(where: { $0.name == freshFile }))

        // Unpinning fresh restores previousPriority == 0!
        await mock.setFailClearAffinity(false)
        let unpinned = try await source.togglePin(alias: "main")
        XCTAssertEqual(unpinned, .unpinned(alias: "main", restoredPriority: 0))
        let mainAfterUnpin = await source.account("main")
        XCTAssertEqual(mainAfterUnpin?.priority, 0)

        // 2. Pin gamma at 10; re-login unpinned main (priority 8) alongside pinned gamma -> fresh gets 8, gamma stays pinned!
        try updateCredentialPriority(auth.appendingPathComponent(freshFile), priority: 8)
        await mock.setAccountPriority(name: freshFile, priority: 8)
        let pinnedGamma = try await source.togglePin(alias: "gamma")
        XCTAssertEqual(pinnedGamma, .pinned(alias: "gamma", priority: 9))
        let beforeSecondLogin = await source.credentialFileNames()
        let freshFile2 = "codex-fresh-2.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshFile2),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-fresh-2", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshFile2, authIndex: "idx-fresh-2"
        ))
        let removed2 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeSecondLogin)
        XCTAssertEqual(removed2, 1)
        let mainAfter2 = await source.account("main")
        XCTAssertEqual(mainAfter2?.priority, 8)
        let pinnedStillGamma = await source.pinnedAlias()
        XCTAssertEqual(pinnedStillGamma, "gamma")

        // 3. Two stale duplicates (one with higher LIVE snapshot priority 9 than disk 2) -> both removed, fresh inherits 9!
        let staleDupB = "codex-dup-b.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(staleDupB),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 2
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-dup-b", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 9, credentialName: staleDupB, authIndex: "idx-dup-b"
        ))
        let beforeTwoStale = await source.credentialFileNames()
        let freshFile3 = "codex-fresh-3.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshFile3),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-fresh-3", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshFile3, authIndex: "idx-fresh-3"
        ))
        let removed3 = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeTwoStale)
        XCTAssertEqual(removed3, 2)
        let mainAfter3 = await source.account("main")
        XCTAssertEqual(mainAfter3?.priority, 9)

        // 4. In-place filename overwrite (no new filename) -> no-op (0 removed).
        let beforeOverwrite = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshFile3),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 9,
            revision: "overwritten"
        )
        let removedOverwrite = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeOverwrite)
        XCTAssertEqual(removedOverwrite, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(freshFile3).path))

        // 5. Stale/disabled/unmanageable fresh does NOT delete existing credential.
        let beforeBadFresh = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent("codex-fresh-stale.json"),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0,
            exp: 1
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("codex-fresh-disabled.json"),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0,
            disabled: true
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("codex-fresh-unmanaged.json"),
            accountID: "acct-main",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        // Unmanaged: present in snapshot without credentialName/canManage (or absent from snapshot).
        let removedBadFresh = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeBadFresh)
        XCTAssertEqual(removedBadFresh, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(freshFile3).path))
        try FileManager.default.removeItem(at: auth.appendingPathComponent("codex-fresh-stale.json"))
        try FileManager.default.removeItem(at: auth.appendingPathComponent("codex-fresh-disabled.json"))
        try FileManager.default.removeItem(at: auth.appendingPathComponent("codex-fresh-unmanaged.json"))

        // 6. Distinct credentialAccountID AND different userID in same org -> BOTH preserved!
        let beforeDistinct = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent("codex-diff-owner.json"),
            accountID: "acct-main",
            jwtAccountID: "acct-owner-other",
            userID: "user-main",
            email: "main@example.test",
            planType: "plus",
            priority: 0
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent("codex-diff-user.json"),
            accountID: "acct-main",
            userID: "user-colleague",
            email: "colleague@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-diff-owner", provider: "codex", email: "main@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: "codex-diff-owner.json", authIndex: "idx-diff-owner"
        ))
        await mock.addAccount(GatewayAccount(
            id: "gw-diff-user", provider: "codex", email: "colleague@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: "codex-diff-user.json", authIndex: "idx-diff-user"
        ))
        let removedDistinct = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeDistinct)
        XCTAssertEqual(removedDistinct, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(freshFile3).path))

        // 7. Disabled high-priority stale duplicate -> stale removed, fresh keeps priority 0!
        let disabledStale = "codex-disabled-high.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(disabledStale),
            accountID: "acct-dis",
            userID: "user-dis",
            email: "dis@example.test",
            planType: "plus",
            priority: 99,
            disabled: true
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-dis-stale", provider: "codex", email: "dis@example.test", disabled: true,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 99, credentialName: disabledStale, authIndex: "idx-dis-stale"
        ))
        let beforeDisabledFresh = await source.credentialFileNames()
        let disabledFresh = "codex-disabled-fresh.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(disabledFresh),
            accountID: "acct-dis",
            userID: "user-dis",
            email: "dis@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-dis-fresh", provider: "codex", email: "dis@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: disabledFresh, authIndex: "idx-dis-fresh"
        ))
        let removedDisabled = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeDisabledFresh)
        XCTAssertEqual(removedDisabled, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: auth.appendingPathComponent(disabledStale).path))
        let disFreshAccount = await source.account("dis")
        XCTAssertEqual(disFreshAccount?.priority, 0)
    }

    func testReconcileDuplicateCredentialsInvalidatedPinDoubleFailureVanishedFreshAndCancellation() async throws {
        let (root, auth, store) = try fixture()
        let pinURL = root.appendingPathComponent("gateway-pin.json")

        // 1. Invalidated stale pin (peer raised above pinnedPriority) -> NOT resurrected, and gateway-pin.json pruned!
        let staleInv = "codex-inv-stale.json"
        let freshInv = "codex-inv-fresh.json"
        let peerHigher = "codex-peer-higher.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(staleInv),
            accountID: "acct-inv",
            userID: "user-inv",
            email: "inv@example.test",
            planType: "plus",
            priority: 5
        )
        try writeCodexCredentialFile(
            auth.appendingPathComponent(peerHigher),
            accountID: "acct-peer",
            userID: "user-peer",
            email: "peer@example.test",
            planType: "plus",
            priority: 2
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [
            GatewayAccount(
                id: "gw-inv-stale", provider: "codex", email: "inv@example.test", disabled: false,
                success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
                priority: 5, credentialName: staleInv, authIndex: "idx-inv-stale"
            ),
            GatewayAccount(
                id: "gw-peer", provider: "codex", email: "peer@example.test", disabled: false,
                success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
                priority: 2, credentialName: peerHigher, authIndex: "idx-peer"
            ),
        ])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        _ = try await source.togglePin(alias: "inv")
        // Externally raise peer above staleInv -> pin is now invalid on disk & live!
        try updateCredentialPriority(auth.appendingPathComponent(peerHigher), priority: 12)
        await mock.setAccountPriority(name: peerHigher, priority: 12)

        let beforeInv = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshInv),
            accountID: "acct-inv",
            userID: "user-inv",
            email: "inv@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-inv-fresh", provider: "codex", email: "inv@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshInv, authIndex: "idx-inv-fresh"
        ))
        let removedInv = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeInv)
        XCTAssertEqual(removedInv, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinURL.path), "invalidated stale pin must be pruned, not resurrected")
        let pinnedAfterInv = await source.pinnedAlias()
        XCTAssertNil(pinnedAfterInv)

        // 2. Double-failure rollback (remove fails AND fresh priority rollback fails) -> gateway-pin.json DELETED!
        let staleDF = "codex-df-stale.json"
        let freshDF = "codex-df-fresh.json"
        try writeCodexCredentialFile(
            auth.appendingPathComponent(staleDF),
            accountID: "acct-df",
            userID: "user-df",
            email: "df@example.test",
            planType: "plus",
            priority: 20
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-df-stale", provider: "codex", email: "df@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 20, credentialName: staleDF, authIndex: "idx-df-stale"
        ))
        _ = try await source.togglePin(alias: "df")
        let beforeDF = await source.credentialFileNames()
        try writeCodexCredentialFile(
            auth.appendingPathComponent(freshDF),
            accountID: "acct-df",
            userID: "user-df",
            email: "df@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.addAccount(GatewayAccount(
            id: "gw-df-fresh", provider: "codex", email: "df@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: freshDF, authIndex: "idx-df-fresh"
        ))
        await mock.setRemoveHook { _ in throw GatewayError.unavailable }
        await mock.setPriorityHook { name, priority in
            if name == freshDF && priority == 0 {
                throw GatewayError.unavailable
            }
        }
        do {
            _ = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeDF)
            XCTFail("expected remove failure")
        } catch let error as GatewayError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleDF).path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: pinURL.path),
            "double-failure rollback must delete gateway-pin.json instead of restoring a dual-elevated pin"
        )

        // 3. Fresh vanishes right before management.remove -> aborts safely, stale is NOT deleted!
        await mock.setRemoveHook(nil)
        await mock.setPriorityHook(nil)
        await mock.resetLogs()
        try updateCredentialPriority(auth.appendingPathComponent(freshDF), priority: 0)
        await mock.setAccountPriority(name: freshDF, priority: 0)
        _ = try await source.togglePin(alias: "df")
        await mock.resetLogs()
        let freshDFURL = auth.appendingPathComponent(freshDF)
        await mock.setClearAffinityHook { _ in
            try? FileManager.default.removeItem(at: freshDFURL)
        }
        let removedVanished = try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeDF)
        XCTAssertEqual(removedVanished, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleDF).path))
        let removedNamesAfterVanish = await mock.removedNames
        XCTAssertTrue(removedNamesAfterVanish.isEmpty)

        // 4. Task cancellation mid-migration during remove -> detached rollback restores fresh priority & pin!
        await mock.setClearAffinityHook(nil)
        try writeCodexCredentialFile(
            freshDFURL,
            accountID: "acct-df",
            userID: "user-df",
            email: "df@example.test",
            planType: "plus",
            priority: 0
        )
        await mock.setAccountPriority(name: freshDF, priority: 0)
        _ = try await source.togglePin(alias: "df")
        await mock.resetLogs()

        let removeGate = AsyncPauseGate()
        await mock.setRejectWhenTaskCancelled(true)
        await mock.setRemoveHook { _ in
            await removeGate.pauseOnce()
            try Task.checkCancellation()
        }
        let cancelledMigration = Task {
            try await source.reconcileDuplicateCredentialsAfterSignIn(previousCredentialNames: beforeDF)
        }
        await removeGate.waitUntilPaused()
        cancelledMigration.cancel()
        await removeGate.resume()
        do {
            _ = try await cancelledMigration.value
            XCTFail("expected CancellationError during remove")
        } catch is CancellationError {
            // Expected.
        }
        let priorityCancelFlags = await mock.priorityCallWasCancelled
        XCTAssertEqual(priorityCancelFlags.last, false, "rollback setPriority must run detached (uncancelled)")
        let restoredPin = try JSONDecoder().decode(GatewayPinRecord.self, from: Data(contentsOf: pinURL))
        XCTAssertEqual(restoredPin.credentialName, staleDF)
        XCTAssertTrue(FileManager.default.fileExists(atPath: auth.appendingPathComponent(staleDF).path))
    }

    func testRefreshUsageStaleJWTNoRotationUnindexedTargetedConcurrentDeletionCancelAndObserve() async throws {
        let (root, auth, store) = try fixture()
        let aliceURL = auth.appendingPathComponent("alice.json")
        let bobURL = auth.appendingPathComponent("bob.json")

        // 1. Stale JWT triggers gateway refresh on FIRST poll without hitting usage.fetch on the expired token!
        _ = try writeCodexCredentialFile(
            aliceURL,
            accountID: "acct-alice",
            userID: "user-alice",
            email: "alice@example.test",
            planType: "plus",
            priority: 1,
            exp: 1,
            revision: "stale-1"
        )
        _ = try writeCodexCredentialFile(
            bobURL,
            accountID: "acct-bob",
            userID: "user-bob",
            email: "bob@example.test",
            planType: "plus",
            priority: 0,
            revision: "bob-1"
        )
        let aliceGW = GatewayAccount(
            id: "gw-alice", provider: "codex", email: "alice@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 1, credentialName: "alice.json", authIndex: "idx-alice"
        )
        let bobGW = GatewayAccount(
            id: "gw-bob", provider: "codex", email: "bob@example.test", disabled: false,
            success: 0, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: 0, credentialName: "bob.json", authIndex: "idx-bob"
        )
        let mock = GatewayPinManagementMock(authDirectory: auth, accounts: [aliceGW, bobGW])
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store, managementProvider: mock.provider)
        let usage = ConfigurableUsageProbe()
        let freshWindows = [UsageWindow(label: "5h", usedPercent: 15, windowSeconds: 18_000, resetAt: nil)]
        let bobWindows = [UsageWindow(label: "5h", usedPercent: 45, windowSeconds: 18_000, resetAt: nil)]

        let freshAliceToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "fresh-1")
        await mock.setRefreshHook { [aliceURL] _ in
            try Self.rewriteToken(aliceURL, token: freshAliceToken)
        }
        await usage.setHandler { token, accountID in
            if accountID == "acct-bob" { return bobWindows }
            XCTAssertEqual(token, freshAliceToken, "must not call usage.fetch with expired JWT before refresh")
            return freshWindows
        }
        let firstPass = await source.refreshUsage(using: usage)
        let alice1 = try XCTUnwrap(firstPass.first(where: { $0.alias == "alice" }))
        let bob1 = try XCTUnwrap(firstPass.first(where: { $0.alias == "bob" }))
        XCTAssertEqual(alice1.needsLogin, false)
        XCTAssertEqual(alice1.usage, freshWindows)
        XCTAssertEqual(bob1.usage, bobWindows)
        let staleRefreshCalls = await mock.refreshCalls
        XCTAssertEqual(staleRefreshCalls, ["alice.json"])

        // 2. Targeted refreshUsage(using:aliases:) preserves bob's cached windows untouched!
        await usage.resetCalls()
        await usage.setHandler { _, accountID in
            XCTAssertEqual(accountID, "acct-alice")
            return [UsageWindow(label: "5h", usedPercent: 22, windowSeconds: 18_000, resetAt: nil)]
        }
        let targeted = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(targeted.map(\.alias), ["alice"])
        let bobPreserved = await source.account("bob")
        XCTAssertEqual(bobPreserved?.usage, bobWindows)

        // 3. management.refresh succeeding WITHOUT rotating disk token -> needsLogin = true & suppresses repeat ticks!
        await mock.resetLogs()
        await usage.resetCalls()
        await mock.setRefreshHook(nil)
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let noRotate1 = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(noRotate1.first?.needsLogin, true)
        XCTAssertEqual(noRotate1.first?.usage, [])
        let noRotate2 = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(noRotate2.first?.needsLogin, true)
        let noRotateRefreshCount = await mock.refreshCalls.count
        XCTAssertEqual(noRotateRefreshCount, 1)

        // 4. observe(_:windows:) clears unauthorizedTokens and refreshAttemptedTokens independently when token matches,
        //    and does NOT clear either when token mismatches!
        let aliceNeedsLoginRaw = await source.account("alice")
        let aliceNeedsLogin = try XCTUnwrap(aliceNeedsLoginRaw)
        var mismatched = aliceNeedsLogin
        mismatched.accessToken = "other-token"
        await source.observe(mismatched, windows: freshWindows)
        let aliceAfterMismatch = await source.account("alice")
        XCTAssertEqual(aliceAfterMismatch?.needsLogin, true, "mismatched observe token must not clear unauthorizedTokens")
        await mock.resetLogs()
        let stillSuppressedAfterMismatch = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(stillSuppressedAfterMismatch.first?.needsLogin, true)
        let refreshCountAfterMismatch = await mock.refreshCalls.count
        XCTAssertEqual(refreshCountAfterMismatch, 0, "mismatched observe token must not clear refreshAttemptedTokens")

        let aliceBeforeGoodObserveRaw = await source.account("alice")
        let aliceBeforeGoodObserve = try XCTUnwrap(aliceBeforeGoodObserveRaw)
        await source.observe(aliceBeforeGoodObserve, windows: freshWindows)
        let aliceCleared = await source.account("alice")
        XCTAssertEqual(aliceCleared?.needsLogin, false)
        XCTAssertEqual(aliceCleared?.usage, freshWindows)
        // Prove refreshAttemptedTokens was actually cleared too: a subsequent 401 on the SAME token invokes refresh!
        await mock.resetLogs()
        let retryAfterObserve = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(retryAfterObserve.first?.needsLogin, true)
        let refreshCountAfterObserve = await mock.refreshCalls.count
        XCTAssertEqual(refreshCountAfterObserve, 1, "matching observe token must clear refreshAttemptedTokens independently")

        // 5. Unindexed-in-snapshot (reachable, missing from snapshot.accounts, still on disk) does NOT suppress retry!
        let unindexedToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "unindexed-1")
        try Self.rewriteToken(aliceURL, token: unindexedToken)
        await mock.removeAccountFromSnapshot(name: "alice.json")
        await mock.resetLogs()
        await usage.resetCalls()
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let unindexedPass = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(unindexedPass.first?.needsLogin, true)
        let refreshWhileUnindexed = await mock.refreshCalls.count
        XCTAssertEqual(refreshWhileUnindexed, 0)

        // Once indexed in snapshot, next poll retries management.refresh and recovers!
        let indexedToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "indexed-2")
        await mock.addAccount(aliceGW)
        await mock.setRefreshHook { [aliceURL] _ in
            try Self.rewriteToken(aliceURL, token: indexedToken)
        }
        await usage.setHandler { token, _ in
            if token == indexedToken { return freshWindows }
            throw UsageClient.UsageError.unauthorized
        }
        let recoveredFromUnindexed = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(recoveredFromUnindexed.first?.needsLogin, false)
        XCTAssertEqual(recoveredFromUnindexed.first?.usage, freshWindows)
        let refreshAfterIndexed = await mock.refreshCalls.count
        XCTAssertEqual(refreshAfterIndexed, 1)

        // 6. snapshot.status != .reachable does NOT suppress retry once reachable again!
        await mock.resetLogs()
        await mock.setSnapshotStatus(.unreachable)
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let unreachableStatusPass = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(unreachableStatusPass.first?.needsLogin, true)
        await mock.setSnapshotStatus(.reachable)
        let afterReachableToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "reachable-3")
        await mock.setRefreshHook { [aliceURL] _ in
            try Self.rewriteToken(aliceURL, token: afterReachableToken)
        }
        await usage.setHandler { token, _ in
            if token == afterReachableToken { return freshWindows }
            throw UsageClient.UsageError.unauthorized
        }
        let recoveredFromStatus = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(recoveredFromStatus.first?.needsLogin, false)
        XCTAssertEqual(recoveredFromStatus.first?.usage, freshWindows)

        // 7. Concurrent overlapping 401 refreshes coalesce to ONE management.refresh call!
        await mock.resetLogs()
        await usage.resetCalls()
        let coalescedToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "coalesced-4")
        let refreshGate = AsyncPauseGate()
        await mock.setRefreshHook { [aliceURL] _ in
            await refreshGate.pauseOnce()
            try Self.rewriteToken(aliceURL, token: coalescedToken)
        }
        await usage.setHandler { token, _ in
            if token == coalescedToken { return freshWindows }
            throw UsageClient.UsageError.unauthorized
        }
        let taskA = Task { await source.refreshUsage(using: usage, aliases: ["alice"]) }
        await refreshGate.waitUntilPaused()
        let taskB = Task { await source.refreshUsage(using: usage, aliases: ["alice"]) }
        let deadline = Date().addingTimeInterval(2)
        while await usage.callCount < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let observedUsageCallsBeforeResume = await usage.callCount
        XCTAssertGreaterThanOrEqual(observedUsageCallsBeforeResume, 2)
        await refreshGate.resume()
        let resA = await taskA.value
        let resB = await taskB.value
        XCTAssertEqual(resA.first?.usage, freshWindows)
        XCTAssertEqual(resB.first?.usage, freshWindows)
        XCTAssertEqual(resA.first?.needsLogin, false)
        XCTAssertEqual(resB.first?.needsLogin, false)
        let coalescedRefreshCount = await mock.refreshCalls.count
        let maxConcurrentRefreshes = await mock.maxConcurrentRefreshCalls
        XCTAssertEqual(coalescedRefreshCount, 1)
        XCTAssertEqual(maxConcurrentRefreshes, 1)

        // 8. Stale 401 finishing AFTER disk rotated to newer token & populated fresh windows does NOT wipe windows!
        await mock.resetLogs()
        let staleFetchGate = AsyncPauseGate()
        let newerToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "newer-5")
        let newerWindows = [UsageWindow(label: "5h", usedPercent: 5, windowSeconds: 18_000, resetAt: nil)]
        await mock.setRefreshHook { _ in throw GatewayError.unavailable }
        await usage.setHandler { token, _ in
            if token == coalescedToken {
                await staleFetchGate.pauseOnce()
                throw UsageClient.UsageError.unauthorized
            }
            return newerWindows
        }
        let slowStaleTask = Task { await source.refreshUsage(using: usage, aliases: ["alice"]) }
        await staleFetchGate.waitUntilPaused()
        // Rotate disk to newerToken and populate fresh windows while slowStaleTask is suspended!
        try Self.rewriteToken(aliceURL, token: newerToken)
        let fastFreshResult = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(fastFreshResult.first?.usage, newerWindows)
        await staleFetchGate.resume()
        _ = await slowStaleTask.value
        let aliceAfterRace = await source.account("alice")
        XCTAssertEqual(aliceAfterRace?.usage, newerWindows)
        XCTAssertEqual(aliceAfterRace?.needsLogin, false)
        let refreshesDuringRace = await mock.refreshCalls.count
        XCTAssertEqual(refreshesDuringRace, 0, "stale 401 after disk rotation must skip management.refresh")

        // 9. Cancellation during management.refresh clears refreshAttemptedTokens so next poll retries cleanly!
        await mock.resetLogs()
        let cancelRefreshGate = AsyncPauseGate()
        await mock.setRejectWhenTaskCancelled(true)
        await mock.setRefreshHook { _ in
            await cancelRefreshGate.pauseOnce()
            try Task.checkCancellation()
        }
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let cancelledRefresh = Task { await source.refreshUsage(using: usage, aliases: ["alice"]) }
        await cancelRefreshGate.waitUntilPaused()
        cancelledRefresh.cancel()
        await cancelRefreshGate.resume()
        _ = await cancelledRefresh.value

        let postCancelToken = makeSyntheticToken(accountID: "acct-alice", userID: "user-alice", revision: "post-cancel-6")
        await mock.setRejectWhenTaskCancelled(false)
        await mock.setRefreshHook { [aliceURL] _ in
            try Self.rewriteToken(aliceURL, token: postCancelToken)
        }
        await usage.setHandler { token, _ in
            if token == postCancelToken { return newerWindows }
            throw UsageClient.UsageError.unauthorized
        }
        let recoveredAfterCancel = await source.refreshUsage(using: usage, aliases: ["alice"])
        XCTAssertEqual(recoveredAfterCancel.first?.needsLogin, false)
        XCTAssertEqual(recoveredAfterCancel.first?.usage, newerWindows)

        // 10. Deleted credential mid-refresh is pruned (not returned, not re-inserted).
        let deleteGate = AsyncPauseGate()
        await mock.setRefreshHook { [aliceURL] _ in
            await deleteGate.pauseOnce()
            try? FileManager.default.removeItem(at: aliceURL)
        }
        await usage.setHandler { _, _ in throw UsageClient.UsageError.unauthorized }
        let deleteTask = Task { await source.refreshUsage(using: usage, aliases: ["alice"]) }
        await deleteGate.waitUntilPaused()
        await deleteGate.resume()
        let deletedResult = await deleteTask.value
        XCTAssertTrue(deletedResult.isEmpty, "deleted credential mid-refresh must be pruned and not returned")
        let remainingAfterDelete = await source.all()
        XCTAssertEqual(remainingAfterDelete.map(\.alias), ["bob"])

        // 11. AppEngine.refreshUsage(aliases:) and reconcileGatewayCodexSignIn respect cancellation and skip snapshotChanged.
        let engine = AppEngine(
            store: store,
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            usage: usage,
            configManager: CodexConfigManager(codexHome: root, supportDir: root),
            supportDir: root,
            gatewayAccounts: source
        )
        let eventBox = EventRecorder()
        await engine.setEventHandler { event in
            if case .snapshotChanged = event {
                Task { await eventBox.recordSnapshotChanged() }
            }
        }
        let cancelledEngineUsage = Task {
            try? await Task.sleep(for: .milliseconds(1))
            await engine.refreshUsage(aliases: ["bob"])
        }
        cancelledEngineUsage.cancel()
        await cancelledEngineUsage.value
        let cancelledEngineReconcile = Task {
            try? await Task.sleep(for: .milliseconds(1))
            await engine.reconcileGatewayCodexSignIn(previousCredentialNames: [])
        }
        cancelledEngineReconcile.cancel()
        await cancelledEngineReconcile.value
        for _ in 0..<6 { await Task.yield() }
        let emittedWhileCancelled = await eventBox.snapshotChangedCount
        XCTAssertEqual(emittedWhileCancelled, 0)

        // Mid-flight post-await cancellation in AppEngine.refreshUsage(aliases:) and reconcileGatewayCodexSignIn skips snapshotChanged.
        let midFlightUsageGate = AsyncPauseGate()
        await usage.setHandler { _, _ in
            await midFlightUsageGate.pauseOnce()
            return newerWindows
        }
        let midFlightUsageTask = Task { await engine.refreshUsage(aliases: ["bob"]) }
        await midFlightUsageGate.waitUntilPaused()
        midFlightUsageTask.cancel()
        await midFlightUsageGate.resume()
        await midFlightUsageTask.value

        let midFlightReconcileGate = AsyncPauseGate()
        try writeCodexCredentialFile(
            auth.appendingPathComponent("bob-fresh-cancel.json"),
            accountID: "acct-bob",
            userID: "user-bob",
            email: "bob@example.test",
            planType: "plus",
            priority: 0,
            revision: "bob-cancel-v2"
        )
        await mock.setProviderHook {
            await midFlightReconcileGate.pauseOnce()
        }
        let midFlightReconcileTask = Task {
            await engine.reconcileGatewayCodexSignIn(previousCredentialNames: ["bob.json"])
        }
        await midFlightReconcileGate.waitUntilPaused()
        midFlightReconcileTask.cancel()
        await midFlightReconcileGate.resume()
        await midFlightReconcileTask.value
        await mock.setProviderHook(nil)
        for _ in 0..<6 { await Task.yield() }
        let emittedAfterMidFlightCancel = await eventBox.snapshotChangedCount
        XCTAssertEqual(emittedAfterMidFlightCancel, 0)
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

    private func addCodexAccount(
        alias: String,
        fileName: String,
        priority: Int,
        disabled: Bool = false,
        auth: URL,
        store: AccountStore
    ) async throws -> GatewayAccount {
        let accountID = "acct-\(alias)"
        let userID = "user-\(alias)"
        let email = "\(alias)@example.test"
        await store.upsert(Account(
            alias: alias,
            email: email,
            accountID: accountID,
            userID: userID,
            credentialAccountID: accountID,
            accessToken: "legacy-\(alias)"
        ))
        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"\#(accountID)","sub":"\#(userID)"}"#.utf8)
        let token = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        let payload: [String: Any] = [
            "type": "codex",
            "email": email,
            "account_id": accountID,
            "access_token": token,
            "refresh_token": "synthetic-unused",
            "priority": priority,
            "disabled": disabled,
        ]
        let fileURL = auth.appendingPathComponent(fileName)
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try bytes.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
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
            authIndex: "idx-\(alias)"
        )
    }

    private func updateCredentialPriority(_ url: URL, priority: Int) throws {
        try writeRawPriorityField(url, value: priority)
    }

    private func writeRawPriorityField(_ url: URL, value: Any) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["priority"] = value
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func updateCredentialDisabled(_ url: URL, disabled: Bool) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["disabled"] = disabled
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    @discardableResult
    private func writeCodexCredentialFile(
        _ url: URL,
        accountID: String,
        jwtAccountID: String? = nil,
        userID: String,
        email: String,
        planType: String?,
        priority: Int,
        disabled: Bool = false,
        exp: Int = 4_102_444_800,
        lastRefresh: String? = nil,
        revision: String = "v1"
    ) throws -> String {
        let token = makeSyntheticToken(accountID: jwtAccountID ?? accountID, userID: userID, exp: exp, revision: revision)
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
        if let lastRefresh { payload["last_refresh"] = lastRefresh }
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return token
    }

    private func makeSyntheticToken(
        accountID: String,
        userID: String,
        exp: Int = 4_102_444_800,
        revision: String = "v1"
    ) -> String {
        let claim = Data(#"{"exp":\#(exp),"chatgpt_account_id":"\#(accountID)","sub":"\#(userID)","revision":"\#(revision)"}"#.utf8)
        return "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
    }

    private nonisolated static func rewriteToken(_ url: URL, token: String) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["access_token"] = token
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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

private actor AsyncPauseGate {
    private var hasPaused = false
    private var paused = false
    private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    func pauseOnce() async {
        guard !hasPaused else { return }
        hasPaused = true
        paused = true
        let waiters = pausedWaiters
        pausedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
        }
    }

    func waitUntilPaused() async {
        guard !paused else { return }
        await withCheckedContinuation { continuation in
            pausedWaiters.append(continuation)
        }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}

private actor GatewayPinManagementMock {
    struct PriorityCall: Equatable, Sendable {
        let name: String
        let priority: Int
    }

    struct ClearAffinityCall: Equatable, Sendable {
        let name: String?
        let authIndex: String?
        let wasTaskCancelled: Bool
    }

    private let authDirectory: URL
    private var accounts: [GatewayAccount]
    private var snapshotStatus: GatewayStatus = .reachable
    private var providerError: Error?
    private var providerHook: (@Sendable () async throws -> Void)?
    private var failClearAffinity = false
    private var rejectWhenTaskCancelled = false
    private var priorityHook: (@Sendable (String, Int) async throws -> Void)?
    private var clearAffinityHook: (@Sendable (String?) async throws -> Void)?
    private var removeHook: (@Sendable (String) async throws -> Void)?
    private var refreshHook: (@Sendable (String) async throws -> Void)?
    private var activePriorityCalls = 0
    private(set) var maxConcurrentPriorityCalls = 0
    private var activeRefreshCalls = 0
    private(set) var maxConcurrentRefreshCalls = 0
    private(set) var setPriorityCalls: [PriorityCall] = []
    private(set) var priorityCallWasCancelled: [Bool] = []
    private(set) var clearAffinityNames: [String] = []
    private(set) var clearAffinityCalls: [ClearAffinityCall] = []
    private(set) var removedNames: [String] = []
    private(set) var refreshCalls: [String] = []

    init(authDirectory: URL, accounts: [GatewayAccount]) {
        self.authDirectory = authDirectory
        self.accounts = accounts
    }

    nonisolated var provider: GatewayCodexAccounts.ManagementProvider {
        { try await self.session() }
    }

    func setProviderError(_ error: Error?) {
        providerError = error
    }

    func setProviderHook(_ hook: (@Sendable () async throws -> Void)?) {
        providerHook = hook
    }

    func setFailClearAffinity(_ fail: Bool) {
        failClearAffinity = fail
    }

    func setRejectWhenTaskCancelled(_ reject: Bool) {
        rejectWhenTaskCancelled = reject
    }

    func setPriorityHook(_ hook: (@Sendable (String, Int) async throws -> Void)?) {
        priorityHook = hook
    }

    func setClearAffinityHook(_ hook: (@Sendable (String?) async throws -> Void)?) {
        clearAffinityHook = hook
    }

    func setRemoveHook(_ hook: (@Sendable (String) async throws -> Void)?) {
        removeHook = hook
    }

    func setRefreshHook(_ hook: (@Sendable (String) async throws -> Void)?) {
        refreshHook = hook
    }

    func setSnapshotStatus(_ status: GatewayStatus) {
        snapshotStatus = status
    }

    func addAccount(_ account: GatewayAccount) {
        accounts.append(account)
    }

    func removeAccountFromSnapshot(name: String) {
        accounts.removeAll { $0.credentialName == name }
    }

    func resetLogs() {
        setPriorityCalls.removeAll()
        priorityCallWasCancelled.removeAll()
        clearAffinityNames.removeAll()
        clearAffinityCalls.removeAll()
        removedNames.removeAll()
        refreshCalls.removeAll()
        maxConcurrentRefreshCalls = 0
    }

    func setAccountPriority(name: String, priority: Int) {
        updateAccount(name: name, priority: priority, disabled: nil)
    }

    func setAccountDisabled(name: String, disabled: Bool) {
        updateAccount(name: name, priority: nil, disabled: disabled)
    }

    private func session() async throws -> (GatewaySnapshot, GatewayAccountManagement) {
        if let providerHook { try await providerHook() }
        if let providerError { throw providerError }
        let snapshot = GatewaySnapshot(status: snapshotStatus, version: "8.1.14", accounts: accounts)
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
            activePriorityCalls += 1
            maxConcurrentPriorityCalls = max(maxConcurrentPriorityCalls, activePriorityCalls)
            defer { activePriorityCalls -= 1 }
            setPriorityCalls.append(PriorityCall(name: request.name, priority: request.priority))
            priorityCallWasCancelled.append(Task.isCancelled)
            if let hook = priorityHook {
                try await hook(request.name, request.priority)
            }
            if rejectWhenTaskCancelled {
                try Task.checkCancellation()
            }
            try persistField(name: request.name, key: "priority", value: request.priority)
            updateAccount(name: request.name, priority: request.priority, disabled: nil)
            return Data(#"{"status":"ok"}"#.utf8)

        case ("PATCH", "credentials/status"):
            struct Request: Decodable { let name: String; let disabled: Bool }
            guard let body, let request = try? JSONDecoder().decode(Request.self, from: body) else {
                throw GatewayError.invalidResponse
            }
            if rejectWhenTaskCancelled {
                try Task.checkCancellation()
            }
            try persistField(name: request.name, key: "disabled", value: request.disabled)
            updateAccount(name: request.name, priority: nil, disabled: request.disabled)
            return Data(#"{"status":"ok","disabled":\#(request.disabled ? "true" : "false")}"#.utf8)

        case ("DELETE", "routing/session-affinity"):
            let name = query.first(where: { $0.name == "name" })?.value
            let authIndex = query.first(where: { $0.name == "auth_index" })?.value
            if let name {
                clearAffinityNames.append(name)
            }
            clearAffinityCalls.append(ClearAffinityCall(
                name: name,
                authIndex: authIndex,
                wasTaskCancelled: Task.isCancelled
            ))
            if rejectWhenTaskCancelled {
                try Task.checkCancellation()
            }
            if let hook = clearAffinityHook {
                try await hook(name)
            }
            if failClearAffinity {
                throw GatewayError.unavailable
            }
            return Data(#"{"status":"ok","removed":1}"#.utf8)

        case ("DELETE", "credentials"):
            guard let name = query.first(where: { $0.name == "name" })?.value else {
                throw GatewayError.invalidResponse
            }
            if rejectWhenTaskCancelled {
                try Task.checkCancellation()
            }
            if let hook = removeHook {
                try await hook(name)
            }
            let url = authDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
            accounts.removeAll { $0.credentialName == name }
            removedNames.append(name)
            return Data(#"{"status":"ok"}"#.utf8)

        case ("POST", "credentials/refresh"):
            struct Request: Decodable { let name: String; let auth_index: String? }
            guard let body, let request = try? JSONDecoder().decode(Request.self, from: body) else {
                throw GatewayError.invalidResponse
            }
            if rejectWhenTaskCancelled {
                try Task.checkCancellation()
            }
            activeRefreshCalls += 1
            maxConcurrentRefreshCalls = max(maxConcurrentRefreshCalls, activeRefreshCalls)
            defer { activeRefreshCalls -= 1 }
            refreshCalls.append(request.name)
            if let hook = refreshHook {
                try await hook(request.name)
            }
            return Data(#"{"ok":true}"#.utf8)

        default:
            throw GatewayError.unsupported
        }
    }

    private func persistField(name: String, key: String, value: Any) throws {
        let url = authDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw GatewayError.accountNotFound
        }
        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw GatewayError.invalidResponse
        }
        json[key] = value
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func updateAccount(name: String, priority: Int?, disabled: Bool?) {
        guard let index = accounts.firstIndex(where: { $0.credentialName == name }) else { return }
        let existing = accounts[index]
        accounts[index] = GatewayAccount(
            id: existing.id,
            provider: existing.provider,
            email: existing.email,
            disabled: disabled ?? existing.disabled,
            success: existing.success,
            failed: existing.failed,
            recentRequests: existing.recentRequests,
            quota: existing.quota,
            modelQuotas: existing.modelQuotas,
            priority: priority ?? existing.priority,
            weight: existing.weight,
            status: existing.status,
            statusMessage: existing.statusMessage,
            credentialName: existing.credentialName,
            authIndex: existing.authIndex
        )
    }
}

private actor ConfigurableUsageProbe: UsageFetching {
    private var handler: (@Sendable (String, String) async throws -> [UsageWindow])?
    private(set) var callCount = 0

    func setHandler(_ handler: @escaping @Sendable (String, String) async throws -> [UsageWindow]) {
        self.handler = handler
    }

    func resetCalls() {
        callCount = 0
    }

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        callCount += 1
        guard let handler else { return [] }
        return try await handler(accessToken, accountID)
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

private actor EventRecorder {
    private(set) var snapshotChangedCount = 0

    func recordSnapshotChanged() {
        snapshotChangedCount += 1
    }
}

private actor SupervisorProbeFlag {
    private(set) var isReachable = true

    func setReachable(_ value: Bool) {
        isReachable = value
    }
}

private final class InMemoryGatewayKeys: EmbeddedGatewayKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var embeddedKey: String?
    private var clientKey: String?

    func readEmbedded() throws -> String? {
        lock.withLock { embeddedKey }
    }

    func saveEmbedded(_ key: String) throws {
        lock.withLock { embeddedKey = key }
    }

    func readEmbeddedClient() throws -> String? {
        lock.withLock { clientKey }
    }

    func saveEmbeddedClient(_ key: String) throws -> String {
        lock.withLock {
            if let clientKey { return clientKey }
            clientKey = key
            return key
        }
    }
}
