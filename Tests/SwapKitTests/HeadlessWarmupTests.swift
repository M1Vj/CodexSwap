import Foundation
import XCTest
@testable import SwapKit

final class HeadlessWarmupTests: XCTestCase {
    func testEmptyRosterSucceedsWhileOptOutAndUnreadableJournalAreUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let source = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let gatewaySettings = GatewaySettingsStore(url: root.appendingPathComponent("gateway-settings.json"))
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
            lockURL: root.appendingPathComponent("warmup.lock")
        )
        let proxyURL = URL(string: "http://127.0.0.1:58432")
        let empty = await HeadlessWarmup.run(proxyURL: proxyURL, warmupService: service, gatewayAccounts: source)
        XCTAssertEqual(empty.status, .ok)
        XCTAssertEqual(empty.counts.total, 0)

        try gatewaySettings.save(EmbeddedGatewaySettings(embeddedGatewayEnabled: false))
        let optedOut = await HeadlessWarmup.run(proxyURL: proxyURL, warmupService: service, gatewayAccounts: source)
        XCTAssertEqual(optedOut.status, .rosterUnavailable)
        XCTAssertEqual(optedOut.counts.total, 0)

        try gatewaySettings.save(EmbeddedGatewaySettings())
        let cutover = root.appendingPathComponent("Cutover", isDirectory: true)
        try FileManager.default.createDirectory(at: cutover, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let journal = cutover.appendingPathComponent("journal.json")
        try Data("{".utf8).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        let blocked = await HeadlessWarmup.run(proxyURL: proxyURL, warmupService: service, gatewayAccounts: source)
        XCTAssertEqual(blocked.status, .rosterUnavailable)
        XCTAssertEqual(blocked.counts.total, 0)
        let calls = await runner.calls()
        XCTAssertTrue(calls.isEmpty)
    }

    func testNoProxyReturnsSafeSchemaWithoutRunningWarmup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-warmup-no-proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(
            alias: "alpha@example.com",
            email: "alpha@example.com",
            accountID: "account-secret",
            accessToken: "access-secret"
        ))
        try writeGatewayTestCredential(in: root, name: "alpha", accountID: "account-secret",
                                       email: "alpha@example.com")
        let activeBefore = await store.setActive("alpha@example.com")?.alias
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        )

        let report = await HeadlessWarmup.run(
            proxyURL: nil,
            settings: .default,
            warmupService: service,
            now: Date(timeIntervalSince1970: 1_800_000_000),
            gatewayAccounts: GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        )
        let encoded = try HeadlessWarmupReportJSON.encode(report)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(report.status, .proxyUnavailable)
        XCTAssertEqual(report.counts.total, 1)
        XCTAssertEqual(report.counts.warmed, 0)
        XCTAssertEqual(report.counts.skipped, 1)
        XCTAssertEqual(report.accounts.first?.status, .skippedProxyUnavailable)
        let calls = await runner.calls()
        let activeAfter = await store.activeAlias()
        XCTAssertEqual(calls, [])
        XCTAssertEqual(activeAfter, activeBefore)
        XCTAssertEqual(Set(object.keys), ["accounts", "counts", "finishedAt", "schemaVersion", "startedAt", "status"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)

        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("alpha@example.com"))
        XCTAssertFalse(text.contains("access-secret"))
        XCTAssertFalse(text.contains("account-secret"))
    }

    func testInvalidProxyIsRejectedWithoutCredentialBearingWarmup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-warmup-invalid-proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        try writeGatewayTestCredential(in: root, name: "alpha", accountID: "alpha-id")
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        )

        let report = await HeadlessWarmup.run(
            proxyURL: URL(string: "https://example.test/proxy"),
            settings: .default,
            warmupService: service,
            gatewayAccounts: GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        )

        XCTAssertEqual(report.status, .proxyUnavailable)
        let calls = await runner.calls()
        XCTAssertEqual(calls, [])
        XCTAssertEqual(report.accounts.first?.status, .skippedProxyUnavailable)
    }

    func testTargetedWarmupOnlyFetchesAndRunsTheRequestedGatewayAccount() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-warmup-targeted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        try writeGatewayTestCredential(in: root, name: "target", accountID: "ws-opaque-001")
        try writeGatewayTestCredential(in: root, name: "other", accountID: "ws-opaque-002")
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
            lockURL: root.appendingPathComponent("warmup.lock")
        )

        let report = await HeadlessWarmup.run(
            proxyURL: URL(string: "http://127.0.0.1:58432"),
            settings: .default,
            warmupService: service,
            targetAliases: ["target"],
            now: now,
            gatewayAccounts: GatewayCodexAccounts(supportDirectory: root, legacyStore: store),
            usageService: GatewayWarmupUsage(windows: warmupUsage(now: now))
        )

        let calls = await runner.calls()
        XCTAssertEqual(calls, ["target"])
        XCTAssertEqual(report.counts.total, 1)
        XCTAssertEqual(report.accounts.first?.alias, "target")
        XCTAssertEqual(report.accounts.first?.status, .skipped)
        XCTAssertEqual(report.counts.warmed, 0)
        let proxyURLs = await runner.proxyURLs()
        XCTAssertEqual(proxyURLs, [URL(string: "http://127.0.0.1:58432")!])
    }

    func testTargetedWarmupPreservesSafeProxyUnavailableReport() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-warmup-targeted-no-proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        try writeGatewayTestCredential(in: root, name: "target", accountID: "ws-opaque-001")
        try writeGatewayTestCredential(in: root, name: "other", accountID: "ws-opaque-002")
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
            lockURL: root.appendingPathComponent("warmup.lock")
        )

        let report = await HeadlessWarmup.run(
            proxyURL: nil,
            settings: .default,
            warmupService: service,
            targetAliases: ["target"],
            gatewayAccounts: GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        )

        XCTAssertEqual(report.counts.total, 1)
        XCTAssertEqual(report.accounts.first?.status, .skippedProxyUnavailable)
        let calls = await runner.calls()
        XCTAssertEqual(calls, [])
    }

    func testDisabledRoutingWarmupRequiresOptInAndPreservesExclusions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        try writeGatewayTestCredential(in: root, name: "paused", accountID: "ws-opaque-001", disabled: true)
        let gateway = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let runner = RecordingWarmupRunner()
        let service = QuotaWarmupService(
            runner: runner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
            lockURL: root.appendingPathComponent("warmup.lock"),
            networkCheck: { true }
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        func run(_ settings: Settings) async -> HeadlessWarmupReport {
            await HeadlessWarmup.run(
                proxyURL: URL(string: "http://127.0.0.1:58432"),
                settings: settings,
                warmupService: service,
                now: now,
                gatewayAccounts: gateway,
                usageService: GatewayWarmupUsage(windows: warmupUsage(now: now))
            )
        }

        var settings = Settings.default
        let disabled = await run(settings)
        XCTAssertEqual(disabled.accounts.map(\.status), [.skippedRoutingDisabled])
        let callsWhileDisabled = await runner.calls()
        XCTAssertTrue(callsWhileDisabled.isEmpty)

        settings.warmDisabledRoutingAccounts = true
        let optedIn = await run(settings)
        let callsWithOptIn = await runner.calls()
        XCTAssertEqual(callsWithOptIn, ["paused"])
        XCTAssertEqual(optedIn.accounts.map(\.status), [.skipped], "The command ran but its reset cycle is still unverified")

        settings.warmupExcludedAccounts = ["ws-opaque-001"]
        let excluded = await run(settings)
        XCTAssertEqual(excluded.accounts.map(\.status), [.skippedExcluded])
        let callsWithExclusion = await runner.calls()
        XCTAssertEqual(callsWithExclusion, callsWithOptIn)
    }

}

private func warmupUsage(now: Date) -> [UsageWindow] {
    [UsageWindow(
        label: "5h",
        usedPercent: 0,
        windowSeconds: 18_000,
        resetAt: now.addingTimeInterval(18_000)
    )]
}

private actor RecordingWarmupRunner: WarmupCommandRunning {
    private var values: [String] = []
    private var urls: [URL] = []

    func run(alias: String, proxyURL: URL) async throws {
        values.append(alias)
        urls.append(proxyURL)
    }

    func calls() -> [String] { values }
    func proxyURLs() -> [URL] { urls }
}


struct GatewayWarmupUsage: UsageFetching {
    let windows: [UsageWindow]

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] { windows }
}

@discardableResult
func writeGatewayTestCredential(
    in root: URL,
    name: String,
    accountID: String,
    email: String? = nil,
    credentialOwner: String? = nil,
    priority: Int = 0,
    disabled: Bool = false
) throws -> URL {
    let auth = root.appendingPathComponent("Gateway/auth", isDirectory: true)
    try FileManager.default.createDirectory(at: auth, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let claims = try JSONSerialization.data(withJSONObject: [
        "exp": 4_102_444_800, "chatgpt_account_id": credentialOwner ?? accountID,
    ])
    let token = "synthetic.\(claims.base64EncodedString().replacingOccurrences(of: "=", with: "")).fixture"
    let payload: [String: Any] = [
        "type": "codex", "email": email ?? "\(name)@example.test", "account_id": accountID,
        "access_token": token, "refresh_token": "fixture-refresh", "priority": priority, "disabled": disabled,
    ]
    let file = auth.appendingPathComponent("\(name).json")
    try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return file
}
