import AppKit
import SwapKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class GatewayMenuPresentationTests: XCTestCase {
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
