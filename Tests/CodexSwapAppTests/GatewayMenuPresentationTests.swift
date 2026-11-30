import AppKit
import SwapKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class GatewayMenuPresentationTests: XCTestCase {
    func testGivenRemoveActionWhenConfirmationIsDeclinedThenNoMutationRuns() async {
        let account = GatewayAccount(id: "fixture", provider: "codex", email: "sample@example.test")
        let command = GatewayMenuAccountCommand(action: .remove, account: account)
        var confirmation: String?
        var calls = 0
        await command.run(confirmRemoval: { confirmation = $0; return false }) { _, _ in calls += 1 }
        XCTAssertEqual(confirmation, "Codex · sample@example.test")
        XCTAssertEqual(calls, 0)

        await command.run(confirmRemoval: { _ in true }) { action, target in
            XCTAssertEqual(action, .remove)
            XCTAssertEqual(target, account)
            calls += 1
        }
        XCTAssertEqual(calls, 1)
    }

    func testGivenAccountStatusWhenBuildingControlsThenEnableOrDisableMatchesState() {
        XCTAssertEqual(GatewayMenuAccountAction.available(for: .init(id: "a", provider: "codex", disabled: false)),
                       [.setDisabled(true), .refresh, .remove])
        XCTAssertEqual(GatewayMenuAccountAction.available(for: .init(id: "b", provider: "codex", disabled: true)),
                       [.setDisabled(false), .refresh, .remove])
    }

    func testUnconfiguredAndUnreachableEachShowASingleQuietLine() {
        for (status, title) in [
            (GatewayStatus.notConfigured, "Providers · Not configured"),
            (.unreachable, "Providers · Unreachable"),
        ] {
            let presentation = GatewayMenuPresentation(GatewaySnapshot(status: status))
            let menu = NSMenu()
            presentation.append(to: menu)
            XCTAssertEqual(menu.items.count, 1)
            XCTAssertEqual(menu.items.first?.title, title)
            XCTAssertEqual(menu.items.first?.isEnabled, false)
            XCTAssertNil(menu.items.first?.submenu)
        }
    }

    func testReachableVersionAndProviderGroupsAreInlineForSixAccounts() {
        let accounts = (0..<6).map {
            GatewayAccount(id: String($0), provider: $0.isMultiple(of: 2) ? "codex" : "claude")
        }
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .reachable, version: "8.0.4", accounts: accounts))
        XCTAssertEqual(presentation.title, "Providers · Reachable · 8.0.4")
        XCTAssertEqual(presentation.groups.map(\.provider), ["claude", "codex"])
        XCTAssertFalse(presentation.collapsed)
        let menu = NSMenu()
        presentation.append(to: menu)
        XCTAssertEqual(menu.items.count, 9)
        XCTAssertNil(menu.items.first?.submenu)
    }

    func testSevenAccountsCollapseIntoTheProvidersSubmenu() {
        let accounts = (0..<7).map { GatewayAccount(id: String($0), provider: "antigravity") }
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .reachable, accounts: accounts))
        let menu = NSMenu()
        presentation.append(to: menu)
        XCTAssertTrue(presentation.collapsed)
        XCTAssertEqual(menu.items.count, 1)
        XCTAssertEqual(menu.items.first?.submenu?.items.count, 8)
    }

    func testQuotaMeterRequiresRecentTimestampAndShowsObservedFreshness() {
        let now = Date(timeIntervalSince1970: 30_000)
        let fresh = GatewayQuota(observedAt: now.addingTimeInterval(-180), usedPercentByWindow: ["primary": 37.5])
        let stale = GatewayQuota(observedAt: now.addingTimeInterval(-901), usedPercentByWindow: ["primary": 90])
        let account = GatewayAccount(id: "sample", provider: "codex", quota: stale, modelQuotas: ["sample": fresh])
        let old = GatewayAccount(id: "old", provider: "codex", quota: stale)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(account, now: now).percent, 37.5)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(account, now: now).freshness, "Updated 3m ago")
        XCTAssertNil(GatewayMenuPresentation.quotaSummary(old, now: now).percent)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(old, now: now).freshness, "No recent quota data")
    }
}
