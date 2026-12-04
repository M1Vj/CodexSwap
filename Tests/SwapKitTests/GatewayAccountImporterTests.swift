import Foundation
import XCTest
@testable import SwapKit

@MainActor
final class GatewayAccountImporterTests: XCTestCase {
    private let secret = "synthetic-import-secret@example.test"

    func testGivenCodexSwapStoreWhenPlanningThenUsesReadOnlyStoreSchemaAndRedactsSecrets() async throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("accounts.json")
        let gateway = directory.appendingPathComponent("Gateway")
        let store = AccountStore(url: file, ambientNativeAccountProvider: { nil })
        _ = await store.upsert(Account(alias: "fixture", email: "codex@example.test", accountID: "acct-synthetic",
                                       accessToken: secret, refreshToken: "fixture-refresh", idToken: "fixture-id"))
        _ = await store.upsert(Account(alias: "missing", email: "login@example.test", needsLogin: true))
        let before = try Data(contentsOf: file)
        let importer = GatewayAccountImporter(accountStoreFile: file, gatewayDataDirectory: gateway)
        let plan = try importer.plan(.codexswap)
        XCTAssertEqual(plan.report.schemaVersion, 1)
        XCTAssertTrue(plan.report.dryRun)
        XCTAssertEqual(Set(plan.report.accounts.compactMap(\.email)), ["codex@example.test", "login@example.test"])
        XCTAssertEqual(plan.report.accounts.first(where: { $0.email == "codex@example.test" })?.disposition, .ready)
        XCTAssertEqual(plan.report.accounts.first(where: { $0.email == "login@example.test" })?.reason, "requiresLogin")
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gateway.path))
        XCTAssertFalse(String(reflecting: plan).contains(secret))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plan.report), as: UTF8.self).contains(secret))
    }

    func testGivenExternalAuthDirWhenPlanningThenReportsMalformedUnknownDuplicatesAndConflicts() throws {
        let setup = try externalFixture()
        try put(credential("duplicate@example.test"), "02-duplicate.json", in: setup.source)
        try put(credential("DUPLICATE@example.test"), "03-duplicate.json", in: setup.source)
        try put(Data(#"{"type":"not-a-provider","access_token":"fixture"}"#.utf8), "04-unknown.json", in: setup.source)
        try put(Data("{".utf8), "05-malformed.json", in: setup.source)
        try put(credential(secret), "06-redacted.json", in: setup.source)
        let destination = setup.gateway.appendingPathComponent("auth")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try put(credential("stored@example.test"), "01-valid.json", in: destination)
        let plan = try setup.importer.plan(.external(setup.source))
        XCTAssertEqual(plan.report.accounts.map(\.disposition), [.conflict, .conflict, .conflict, .skipped, .skipped, .ready])
        XCTAssertEqual(plan.report.accounts.compactMap(\.reason),
                       ["destinationFilenameExists", "duplicateEmail", "duplicateEmail", "unknownProvider", "malformedCredential"])
        XCTAssertNil(plan.report.accounts.last?.email)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plan.report), as: UTF8.self).contains(secret))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["01-valid.json"])
    }

    func testGivenPlanWhenCutoverIsAbsentOrMismatchedThenApplyRefusesBeforeWriting() throws {
        let setup = try externalFixture()
        let plan = try setup.importer.plan(.external(setup.source))
        XCTAssertThrowsError(try setup.importer.apply(plan)) { XCTAssertEqual($0 as? GatewayImportError, .cutoverRequired) }
        let bad = GatewayAccountImporter.CutoverContext(stoppedSource: .codexswap, stoppedGatewayDataDirectory: setup.gateway)
        XCTAssertThrowsError(try setup.importer.apply(plan, cutover: bad)) {
            XCTAssertEqual($0 as? GatewayImportError, .cutoverRequired)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.gateway.path))
    }

    func testGivenCutoverWhenApplyingThenPublishesExactBytesAt0600AndRepeatIsIdempotent() throws {
        let setup = try externalFixture()
        let source = GatewayAccountImporter.Source.external(setup.source)
        let plan = try setup.importer.plan(source)
        let cutover = GatewayAccountImporter.CutoverContext(stoppedSource: source, stoppedGatewayDataDirectory: setup.gateway)
        XCTAssertEqual(try setup.importer.apply(plan, cutover: cutover), 1)
        let directory = setup.gateway.appendingPathComponent("auth")
        let file = directory.appendingPathComponent("01-valid.json")
        let original = setup.source.appendingPathComponent("01-valid.json")
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: original))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try setup.importer.apply(plan, cutover: cutover), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["01-valid.json"])
        XCTAssertEqual(try setup.importer.plan(source).report.accounts.first?.disposition, .alreadyPresent)
    }

    func testGivenCredentialRotationWhenApplyingPriorPlanThenRejectsWithoutWriting() throws {
        let setup = try externalFixture()
        let source = GatewayAccountImporter.Source.external(setup.source)
        let plan = try setup.importer.plan(source)
        try put(credential("updated@example.test"), "01-valid.json", in: setup.source)
        let cutover = GatewayAccountImporter.CutoverContext(stoppedSource: source, stoppedGatewayDataDirectory: setup.gateway)
        XCTAssertThrowsError(try setup.importer.apply(plan, cutover: cutover)) {
            XCTAssertEqual($0 as? GatewayImportError, .planChanged)
            XCTAssertFalse($0.localizedDescription.contains(secret))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.gateway.path))
    }

    func testGivenGatewayImportArgumentsWhenDryRunIsExplicitThenCLIEmitsSchemaV1WithoutWrites() async throws {
        let setup = try externalFixture()
        let args = ["agent", "gateway", "import", "--dry-run", "--source", "external:" + setup.source.path, "--json"]
        let output = await GatewayAgentCLI.runIfRequested(args, supportDirectory: setup.gateway.deletingLastPathComponent())
        let result = try XCTUnwrap(output)
        XCTAssertEqual(result.exitCode, 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.encoded) as? [String: Any])
        let data = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 1)
        XCTAssertEqual(data["schemaVersion"] as? Int, 1)
        XCTAssertEqual(data["dryRun"] as? Bool, true)
        XCTAssertEqual(data["source"] as? String, "external")
        XCTAssertFalse(String(decoding: result.encoded, as: UTF8.self).contains(secret))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.gateway.path))
        XCTAssertThrowsError(try AgentCLIParser.parse(args.filter { $0 != "--dry-run" }))
        XCTAssertThrowsError(try AgentCLIParser.parse(args + ["--confirm"]))
        XCTAssertEqual(try AgentCLIParser.parse(["agent", "gateway", "import", "--dry-run", "--source", "codexswap", "--json"]).operation,
                       .gatewayImport(.codexswap))
    }

    func testGivenCodexSwapStoreEncodedWithCodexEncoderAndDatesWhenPlanningThenSucceeds() throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("accounts.json")
        let gateway = directory.appendingPathComponent("Gateway")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var account = Account(
            alias: "dated",
            email: "dated@example.test",
            accountID: "acct-dated",
            accessToken: secret,
            refreshToken: "fixture-refresh",
            idToken: "fixture-id",
            disabledUntil: ["5h": now.addingTimeInterval(1_200)],
            lastUsedAt: now.addingTimeInterval(-60),
            usage: [UsageWindow(label: "5h", usedPercent: 30, windowSeconds: 18_000, resetAt: now.addingTimeInterval(3_600))],
            routingPausedAt: now.addingTimeInterval(-300)
        )
        account.usageStats = UsageStats(totalRequests: 5, inputTokens: 120, outputTokens: 80, updatedAt: now)
        account.usageHistory = [WindowSample(capturedAt: now, label: "5h", usedPercent: 30, resetAt: now.addingTimeInterval(3_600))]
        account.lastServedByUs = now.addingTimeInterval(-120)
        let bytes = try JSONEncoder.codex.encode(StoreData(accounts: [account]))
        try bytes.write(to: file, options: .atomic)

        let importer = GatewayAccountImporter(accountStoreFile: file, gatewayDataDirectory: gateway)
        let plan = try importer.plan(.codexswap)
        XCTAssertEqual(plan.report.accounts.count, 1)
        XCTAssertEqual(plan.report.accounts.first?.disposition, .ready)
        XCTAssertEqual(plan.report.accounts.first?.email, "dated@example.test")
    }

    func testGivenCodexBarWorkspaceAccountWhenPlanningAndApplyingThenPreservesWorkspaceAccountID() throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("accounts.json")
        let gateway = directory.appendingPathComponent("Gateway")
        let managedHome = directory.appendingPathComponent("managed-home", isDirectory: true)
        try FileManager.default.createDirectory(at: managedHome, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"acct-personal","sub":"user-1"}"#.utf8)
        let jwt = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        let authURL = managedHome.appendingPathComponent("auth.json")
        let authFile = CodexAuthFile(
            tokens: CodexTokens(idToken: "fixture-id", accessToken: jwt, refreshToken: "fixture-refresh", accountId: "acct-personal"),
            lastRefresh: "2026-12-01T00:00:00Z"
        )
        try JSONEncoder().encode(authFile).write(to: authURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)

        let workspaceAccount = Account(
            alias: "team-ws",
            email: "workspace@example.test",
            accountID: "ws-selected-team",
            credentialAccountID: "acct-personal",
            accessToken: jwt,
            refreshToken: "fixture-refresh",
            idToken: "fixture-id",
            managedHomePath: managedHome.path
        )
        let unsafeWorkspaceAccount = Account(
            alias: "unsafe-ws",
            email: "unsafe@example.test",
            accountID: "ws-bad\r\nheader",
            credentialAccountID: "acct-unsafe",
            accessToken: "fixture-unsafe-access",
            refreshToken: "fixture-unsafe-refresh",
            idToken: "fixture-unsafe-id"
        )
        let storeBytes = try JSONEncoder.codex.encode(StoreData(accounts: [workspaceAccount, unsafeWorkspaceAccount]))
        try storeBytes.write(to: file, options: .atomic)

        let importer = GatewayAccountImporter(accountStoreFile: file, gatewayDataDirectory: gateway)
        let plan = try importer.plan(.codexswap)
        XCTAssertEqual(plan.report.accounts.map(\.disposition), [.ready, .skipped])
        XCTAssertEqual(plan.report.accounts.last?.reason, "invalidOAuthCredentials")
        XCTAssertEqual(plan.cutoverEntries.count, 1)
        XCTAssertEqual(plan.cutoverEntries.first?.codexID, "acct-personal")

        let cutover = GatewayAccountImporter.CutoverContext(stoppedSource: .codexswap, stoppedGatewayDataDirectory: gateway)
        XCTAssertEqual(try importer.apply(plan, cutover: cutover), 1)
        let entryName = try XCTUnwrap(plan.cutoverEntries.first?.name)
        let written = try Data(contentsOf: gateway.appendingPathComponent("auth").appendingPathComponent(entryName))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
        XCTAssertEqual(record["type"] as? String, "codex")
        XCTAssertEqual(record["account_id"] as? String, "ws-selected-team")
        XCTAssertEqual(record["access_token"] as? String, jwt)
        XCTAssertEqual(record["refresh_token"] as? String, "fixture-refresh")
    }

    func testGivenExternalAuthDirWithDuplicateCodexIDWhenPlanningThenMarksBothConflictDuplicateAccount() throws {
        let directory = try fixtureDirectory()
        let source = directory.appendingPathComponent("external")
        let gateway = directory.appendingPathComponent("Gateway")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        let claim = Data(#"{"exp":4102444800,"chatgpt_account_id":"acct-shared-dup","sub":"user-dup"}"#.utf8)
        let jwt = "synthetic.\(claim.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
        try put(
            Data(#"{"type":"codex","email":"first@example.test","access_token":"\#(jwt)","refresh_token":"refresh-1"}"#.utf8),
            "01-first.json",
            in: source
        )
        try put(
            Data(#"{"type":"codex","email":"second@example.test","account_id":"acct-shared-dup","access_token":"opaque-token-2","refresh_token":"refresh-2"}"#.utf8),
            "02-second.json",
            in: source
        )
        try put(
            Data(#"{"type":"codex","email":"unique@example.test","account_id":"acct-unique","access_token":"opaque-token-3","refresh_token":"refresh-3"}"#.utf8),
            "03-unique.json",
            in: source
        )

        let importer = GatewayAccountImporter(gatewayDataDirectory: gateway)
        let plan = try importer.plan(.external(source))
        XCTAssertEqual(plan.report.accounts.map(\.disposition), [.conflict, .conflict, .ready])
        XCTAssertEqual(plan.report.accounts.prefix(2).map(\.reason), ["duplicateAccount", "duplicateAccount"])
        XCTAssertEqual(plan.cutoverEntries.count, 1)
        XCTAssertEqual(plan.cutoverEntries.first?.codexID, "acct-unique")
    }

    func testGivenCodexSwapStoreWithDuplicateCodexIDAcrossWorkspacesWhenPlanningThenMarksBothConflictDuplicateAccount() throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("accounts.json")
        let gateway = directory.appendingPathComponent("Gateway")
        let first = Account(
            alias: "ws-one",
            email: "one@example.test",
            accountID: "ws-distinct-1",
            credentialAccountID: "acct-shared-cred",
            accessToken: "fixture-access-1",
            refreshToken: "fixture-refresh-1",
            idToken: "fixture-id-1"
        )
        let second = Account(
            alias: "ws-two",
            email: "two@example.test",
            accountID: "ws-distinct-2",
            credentialAccountID: "acct-shared-cred",
            accessToken: "fixture-access-2",
            refreshToken: "fixture-refresh-2",
            idToken: "fixture-id-2"
        )
        let storeBytes = try JSONEncoder.codex.encode(StoreData(accounts: [first, second]))
        try storeBytes.write(to: file, options: .atomic)

        let importer = GatewayAccountImporter(accountStoreFile: file, gatewayDataDirectory: gateway)
        let plan = try importer.plan(.codexswap)
        XCTAssertEqual(plan.report.accounts.map(\.disposition), [.conflict, .conflict])
        XCTAssertEqual(plan.report.accounts.map(\.reason), ["duplicateAccount", "duplicateAccount"])
        XCTAssertTrue(plan.cutoverEntries.isEmpty)
    }

    func testGivenLegacyGeminiFileWhenPlanningThenSkipsWithUnsupportedGatewayProviderWhileAllowingSupportedAndPluginProviders() throws {
        let directory = try fixtureDirectory()
        let source = directory.appendingPathComponent("external")
        let gateway = directory.appendingPathComponent("Gateway")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        try put(
            Data(#"{"type":"gemini","email":"legacy@example.test","access_token":"\#(secret)","refresh_token":"fixture-refresh"}"#.utf8),
            "01-legacy-gemini.json",
            in: source
        )
        try put(
            Data(#"{"type":"  GEMINI  ","email":"\#(secret)","access_token":"\#(secret)"}"#.utf8),
            "02-legacy-gemini-redacted.json",
            in: source
        )
        try put(
            Data(#"{"type":"gemini-cli","email":"cli@example.test","access_token":"fixture-token"}"#.utf8),
            "03-gemini-cli.json",
            in: source
        )
        try put(
            Data(#"{"type":"vertex","email":"vertex@example.test","private_key":"fixture-key"}"#.utf8),
            "04-vertex.json",
            in: source
        )
        try put(
            Data(#"{"type":"antigravity","email":"anti@example.test","access_token":"fixture-token"}"#.utf8),
            "05-antigravity.json",
            in: source
        )
        try put(credential("codex@example.test"), "06-codex.json", in: source)
        try put(
            Data(#"{"type":"custom-plugin","email":"plugin@example.test","access_token":"fixture-token"}"#.utf8),
            "07-custom-plugin.json",
            in: source
        )

        let defaultImporter = GatewayAccountImporter(gatewayDataDirectory: gateway)
        let defaultPlan = try defaultImporter.plan(.external(source))
        XCTAssertEqual(
            defaultPlan.report.accounts.map(\.disposition),
            [.skipped, .skipped, .ready, .ready, .ready, .ready, .skipped]
        )
        XCTAssertEqual(defaultPlan.report.accounts[0].provider, "gemini")
        XCTAssertEqual(defaultPlan.report.accounts[0].email, "legacy@example.test")
        XCTAssertEqual(defaultPlan.report.accounts[0].reason, "unsupportedGatewayProvider")
        XCTAssertEqual(defaultPlan.report.accounts[1].provider, "gemini")
        XCTAssertNil(defaultPlan.report.accounts[1].email)
        XCTAssertEqual(defaultPlan.report.accounts[1].reason, "unsupportedGatewayProvider")
        XCTAssertEqual(
            defaultPlan.report.accounts[2...5].map(\.provider),
            ["gemini-cli", "vertex", "antigravity", "codex"]
        )
        XCTAssertEqual(defaultPlan.report.accounts[6].reason, "unknownProvider")
        XCTAssertEqual(
            defaultPlan.cutoverEntries.map(\.name),
            ["03-gemini-cli.json", "04-vertex.json", "05-antigravity.json", "06-codex.json"]
        )
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(defaultPlan.report), as: UTF8.self).contains(secret))

        let pluginImporter = GatewayAccountImporter(
            gatewayDataDirectory: gateway,
            pluginProviders: [
                GatewayOAuthProvider(id: "gemini", name: "Gemini"),
                GatewayOAuthProvider(id: "custom-plugin", name: "Custom Plugin"),
            ]
        )
        let pluginPlan = try pluginImporter.plan(.external(source))
        XCTAssertEqual(
            pluginPlan.report.accounts.map(\.disposition),
            [.skipped, .skipped, .ready, .ready, .ready, .ready, .ready]
        )
        XCTAssertEqual(pluginPlan.report.accounts[0].provider, "gemini")
        XCTAssertEqual(pluginPlan.report.accounts[0].email, "legacy@example.test")
        XCTAssertEqual(pluginPlan.report.accounts[0].reason, "unsupportedGatewayProvider")
        XCTAssertEqual(pluginPlan.report.accounts[1].provider, "gemini")
        XCTAssertNil(pluginPlan.report.accounts[1].email)
        XCTAssertEqual(pluginPlan.report.accounts[1].reason, "unsupportedGatewayProvider")
        XCTAssertEqual(pluginPlan.report.accounts[6].provider, "custom-plugin")
        XCTAssertEqual(pluginPlan.report.accounts[6].email, "plugin@example.test")
        XCTAssertNil(pluginPlan.report.accounts[6].reason)
        XCTAssertEqual(
            pluginPlan.cutoverEntries.map(\.name),
            ["03-gemini-cli.json", "04-vertex.json", "05-antigravity.json", "06-codex.json", "07-custom-plugin.json"]
        )
    }

    private func externalFixture() throws -> (source: URL, gateway: URL, importer: GatewayAccountImporter) {
        let directory = try fixtureDirectory()
        let source = directory.appendingPathComponent("external")
        let gateway = directory.appendingPathComponent("Gateway")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try put(credential("valid@example.test"), "01-valid.json", in: source)
        return (source, gateway, .init(gatewayDataDirectory: gateway))
    }

    private func fixtureDirectory() throws -> URL {
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func credential(_ email: String) -> Data {
        Data(#"{"type":"codex","email":"\#(email)","access_token":"\#(secret)","refresh_token":"fixture-refresh"}"#.utf8)
    }

    private func put(_ bytes: Data, _ name: String, in directory: URL) throws {
        try bytes.write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
