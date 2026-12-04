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
    private var providerError: Error?
    private var providerHook: (@Sendable () async throws -> Void)?
    private var failClearAffinity = false
    private var rejectWhenTaskCancelled = false
    private var priorityHook: (@Sendable (String, Int) async throws -> Void)?
    private var activePriorityCalls = 0
    private(set) var maxConcurrentPriorityCalls = 0
    private(set) var setPriorityCalls: [PriorityCall] = []
    private(set) var priorityCallWasCancelled: [Bool] = []
    private(set) var clearAffinityNames: [String] = []
    private(set) var clearAffinityCalls: [ClearAffinityCall] = []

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

    func resetLogs() {
        setPriorityCalls.removeAll()
        priorityCallWasCancelled.removeAll()
        clearAffinityNames.removeAll()
        clearAffinityCalls.removeAll()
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
            if failClearAffinity {
                throw GatewayError.unavailable
            }
            return Data(#"{"status":"ok","removed":1}"#.utf8)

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
