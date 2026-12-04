import AppKit
@testable import SwapKit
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
            (.unreachable, "⚠ Providers · Unreachable"),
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

    func testLegacyNotConfiguredStaysQuietButEmbeddedNotConfiguredWarns() {
        XCTAssertFalse(GatewayMenuPresentation.needsAttention(status: .notConfigured, phase: nil, engine: .legacy))
        XCTAssertTrue(GatewayMenuPresentation.needsAttention(status: .notConfigured, phase: nil, engine: .gateway))
        XCTAssertFalse(GatewayMenuPresentation.needsAttention(status: .reachable, phase: .running, engine: .gateway))
        XCTAssertFalse(GatewayMenuPresentation.needsAttention(status: .unreachable, phase: .starting, engine: .gateway))
        XCTAssertTrue(GatewayMenuPresentation.needsAttention(status: .notConfigured, phase: .crashed, engine: .legacy))
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .notConfigured), engine: .gateway).title,
                       "⚠ Providers · Not configured")
    }

    func testCrashedAndStartingPhasesDescribeTheGatewayInsteadOfTheStaleStatus() {
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .notConfigured), phase: .crashed).title,
                       "⚠ Providers · Gateway crashed")
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .unreachable), phase: .starting).title,
                       "Providers · Starting…")
    }

    func testRecoveryActionMatchesEachFailureMode() {
        let cases: [(GatewayStatus, GatewayRuntime.Phase?, ProvidersRecoveryAction?)] = [
            (.reachable, .running, nil),
            (.unreachable, .running, .restartGateway),
            (.notConfigured, .crashed, .restartGateway),
            (.managementKeyMissing, .running, .openGatewaySettings),
            (.managementKeyRejected, .running, .openGatewaySettings),
            (.managementAccessDenied, .running, .openGatewaySettings),
            (.invalidConfiguration, .running, .openGatewaySettings),
            (.notConfigured, nil, .openGatewaySettings),
            (.unsupported, .running, .diagnostics),
            (.invalidResponse, .running, .diagnostics),
            (.keychainUnavailable, .running, .diagnostics),
            (.unreachable, .starting, nil),
        ]
        for (status, phase, expected) in cases {
            XCTAssertEqual(GatewayMenuPresentation.recoveryAction(status: status, phase: phase, engine: .gateway), expected,
                           "\(status) \(String(describing: phase))")
        }
        XCTAssertNil(GatewayMenuPresentation.recoveryAction(status: .notConfigured, phase: nil, engine: .legacy))
        XCTAssertEqual(GatewayMenuPresentation.recoveryAction(status: .unreachable, phase: .running, engine: .gateway,
                                                              settingsLocked: true), .openGatewaySettings)
        XCTAssertEqual(ProvidersRecoveryAction.restartGateway.title, "Restart Gateway")
        XCTAssertEqual(ProvidersRecoveryAction.openGatewaySettings.title, "Open Gateway Settings…")
        XCTAssertEqual(ProvidersRecoveryAction.diagnostics.title, "Diagnostics…")
    }

    func testRecoveryItemIsAppendedOnlyWithAHandlerAndInvokesTheMatchedAction() throws {
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .unreachable), phase: .running, engine: .gateway)
        let quiet = NSMenu()
        presentation.append(to: quiet)
        XCTAssertEqual(quiet.items.count, 1)

        var received: [ProvidersRecoveryAction] = []
        let menu = NSMenu()
        presentation.append(to: menu) { received.append($0) }
        XCTAssertEqual(menu.items.map(\.title), ["⚠ Providers · Unreachable", "Restart Gateway"])
        let item = try XCTUnwrap(menu.items.last)
        let target = try XCTUnwrap(item.target as? ClosureMenuTarget)
        XCTAssertTrue((item.representedObject as? ClosureMenuTarget) === target)
        target.invoke(item)
        XCTAssertEqual(received, [.restartGateway])
    }

    func testAccountHealthUsesTheWorstOfFailureRateAndRecentQuota() {
        let now = Date(timeIntervalSince1970: 40_000)
        let recent = { (percent: Double) in GatewayQuota(observedAt: now.addingTimeInterval(-60), usedPercentByWindow: ["primary": percent]) }
        XCTAssertNil(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex"), now: now))
        XCTAssertNil(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", disabled: true, success: 1, failed: 9), now: now))
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 99, failed: 1), now: now), .healthy)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 8, failed: 2), now: now), .strained)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 1, failed: 1), now: now), .critical)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(
            .init(id: "a", provider: "codex", success: 10, failed: 0, quota: recent(95)), now: now), .critical)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(
            .init(id: "a", provider: "codex", quota: recent(60)), now: now), .strained)
    }

    func testRequestCountCopyIsReadableForTooltipsAndVoiceOver() {
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex")),
                       "Request counts unavailable")
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex", success: 0, failed: 0)),
                       "No requests yet")
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex", success: 3, failed: 1)),
                       "3 succeeded, 1 failed (25% failed)")
        XCTAssertEqual(GatewayMenuPresentation.compactCounts(.init(id: "a", provider: "codex", success: 3)), "3 ok · — failed")
    }

    func testAccountHealthGlyphHelpAndRoundedAccessibilityLabel() {
        let now = Date(timeIntervalSince1970: 50_000)
        XCTAssertNil(GatewayMenuPresentation.healthSymbolName(for: nil))
        XCTAssertNil(GatewayMenuPresentation.healthSymbolName(for: .healthy))
        XCTAssertEqual(GatewayMenuPresentation.healthSymbolName(for: .strained), "exclamationmark.triangle.fill")
        XCTAssertEqual(GatewayMenuPresentation.healthSymbolName(for: .critical), "xmark.octagon.fill")

        let quota = GatewayQuota(observedAt: now.addingTimeInterval(-120), usedPercentByWindow: ["primary": 37.5])
        let strained = GatewayAccount(id: "s", provider: "codex", email: "user@example.test",
                                      disabled: false, success: 8, failed: 2, quota: quota)
        let help = GatewayMenuPresentation.accountHelp(strained, now: now)
        XCTAssertTrue(help.contains("Health: strained"), help)
        XCTAssertTrue(help.contains("8 succeeded, 2 failed (20% failed)"), help)
        XCTAssertTrue(help.contains("38% observed usage"), help)
        XCTAssertTrue(help.contains("Updated 2m ago"), help)

        let accessibility = GatewayMenuPresentation.accountAccessibilityLabel(provider: "Codex", account: strained, now: now)
        XCTAssertTrue(accessibility.contains("health strained"), accessibility)
        XCTAssertTrue(accessibility.contains("38 percent observed usage"), accessibility)
        XCTAssertFalse(accessibility.contains("37 percent"), accessibility)

        let disabled = GatewayAccount(id: "d", provider: "codex", email: "off@example.test", disabled: true)
        XCTAssertFalse(GatewayMenuPresentation.accountHelp(disabled, now: now).contains("Health:"))
    }

    func testSettingsLockedStateDisablesRestartRecoveryAndPreservesLockFlag() {
        let locked = GatewayMenuPresentation(
            GatewaySnapshot(status: .unreachable), phase: .running, engine: .gateway, settingsLocked: true
        )
        XCTAssertTrue(locked.settingsLocked)
        XCTAssertEqual(locked.recoveryAction, .openGatewaySettings)
    }

    func testSettingsLockedDisablesBuiltAddAccountAndManagementSubmenuItems() throws {
        let account = GatewayAccount(
            id: "managed-1",
            provider: "codex",
            email: "managed@example.test",
            disabled: false,
            success: 4,
            failed: 0,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "codex-managed.json",
            authIndex: "fixture-index"
        )
        XCTAssertTrue(account.canManage)
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.8", accounts: [account])
        let runtime = GatewayRuntime(.running, connection: snapshot)

        let lockedModel = GatewayViewModel(runtime: runtime, cutoverSettingsLocked: true)
        let lockedPresentation = GatewayMenuPresentation(snapshot, phase: .running, engine: .gateway, settingsLocked: true)
        let lockedMenu = NSMenu()
        lockedPresentation.append(to: lockedMenu, model: lockedModel)

        let lockedAddAccount = try XCTUnwrap(lockedMenu.items.first(where: { $0.title == "Add Account" }))
        XCTAssertFalse(lockedAddAccount.isEnabled)
        XCTAssertNil(lockedAddAccount.submenu)
        XCTAssertNotNil(lockedAddAccount.toolTip)

        let lockedManage = try XCTUnwrap(lockedMenu.items.first(where: { $0.title == "managed@example.test" }))
        let lockedSubmenu = try XCTUnwrap(lockedManage.submenu)
        XCTAssertFalse(lockedSubmenu.autoenablesItems)
        let lockedActions = lockedSubmenu.items.filter { $0.action != nil }
        XCTAssertEqual(lockedActions.map(\.title), ["Disable", "Refresh Credentials", "Remove Account…"])
        for actionItem in lockedActions {
            XCTAssertFalse(actionItem.isEnabled, "\(actionItem.title) must be disabled when locked")
            XCTAssertNotNil(actionItem.toolTip, "\(actionItem.title) should explain why it is locked")
        }

        let unlockedModel = GatewayViewModel(runtime: runtime, cutoverSettingsLocked: false)
        let unlockedPresentation = GatewayMenuPresentation(snapshot, phase: .running, engine: .gateway, settingsLocked: false)
        let unlockedMenu = NSMenu()
        unlockedPresentation.append(to: unlockedMenu, model: unlockedModel)

        let unlockedAddAccount = try XCTUnwrap(unlockedMenu.items.first(where: { $0.title == "Add Account" }))
        XCTAssertTrue(unlockedAddAccount.isEnabled)
        XCTAssertNotNil(unlockedAddAccount.submenu)

        let unlockedManage = try XCTUnwrap(unlockedMenu.items.first(where: { $0.title == "managed@example.test" }))
        let unlockedActions = try XCTUnwrap(unlockedManage.submenu).items.filter { $0.action != nil }
        XCTAssertEqual(unlockedActions.map(\.title), ["Disable", "Refresh Credentials", "Remove Account…"])
        for actionItem in unlockedActions {
            XCTAssertTrue(actionItem.isEnabled, "\(actionItem.title) should be enabled when unlocked")
        }
    }

    func testEmbeddedModeRosterCaptionAndCutoverLockedDisabledRow() {
        XCTAssertEqual(
            GatewayMenuPresentation.embeddedRosterCaption,
            "Embedded engine — double-click an account to pin."
        )
        let lockedRow = MenuAccountRow(
            rank: 1,
            alias: "fixture",
            isActive: false,
            isSticky: false,
            isEnabled: false,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            allowsSingleClick: false,
            disabledReason: CutoverPresentation.switchingLockReason
        )
        XCTAssertTrue(lockedRow.accessibilitySummary.contains(CutoverPresentation.switchingLockReason))
        XCTAssertFalse(lockedRow.accessibilitySummary.contains("Unavailable"))
        XCTAssertFalse(lockedRow.accessibilitySummary.contains("double-click to pin"))

        let bare = MenuAccountRow(
            rank: 1, alias: "fixture", isActive: false, isSticky: false, isEnabled: false, needsLogin: false,
            isDraining: false, cooldownUntil: nil, windows: [], costEstimate: nil
        )
        XCTAssertTrue(bare.accessibilitySummary.contains("Unavailable"))
    }

    func testRosterPolicyCoversLegacyGatewayCutoverAndGatewayHealthStates() {
        let reachable = GatewaySnapshot(status: .reachable, version: "8.1.14")
        let unreachable = GatewaySnapshot(status: .unreachable)
        let notConfigured = GatewaySnapshot(status: .notConfigured)

        // Legacy unlocked & cutover active.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .legacy,
                cutoverActive: false,
                cutoverSettingsLocked: true,
                cutoverLockReason: "Ignored in legacy",
                gatewaySnapshot: unreachable,
                gatewayPhase: .crashed
            ),
            EmbeddedMenuRosterPolicy(isEnabled: true, caption: "", disabledReason: nil)
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .legacy,
                cutoverActive: true,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(isEnabled: false, caption: "", disabledReason: CutoverPresentation.switchingLockReason)
        )

        // Gateway reachable unlocked.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: false,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: true,
                caption: GatewayMenuPresentation.embeddedRosterCaption,
                disabledReason: nil
            )
        )

        // Gateway cutover active / settings locked.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: true,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: CutoverPresentation.switchingLockReason,
                disabledReason: CutoverPresentation.switchingLockReason
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: false,
                cutoverSettingsLocked: true,
                cutoverLockReason: "Finish or roll back the interrupted engine switch.",
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Finish or roll back the interrupted engine switch.",
                disabledReason: "Finish or roll back the interrupted engine switch."
            )
        )

        // Gateway unreachable, starting, and crashed.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: false,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: unreachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded engine — Unreachable",
                disabledReason: "Embedded gateway: Unreachable"
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: false,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: unreachable,
                gatewayPhase: .starting
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded engine — Starting…",
                disabledReason: "Embedded gateway: Starting…"
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                engine: .gateway,
                cutoverActive: false,
                cutoverSettingsLocked: false,
                cutoverLockReason: nil,
                gatewaySnapshot: notConfigured,
                gatewayPhase: .crashed
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded engine — Gateway crashed",
                disabledReason: "Embedded gateway: Gateway crashed"
            )
        )
    }

    func testRoutingDetailsTitlesForEmbeddedMode() {
        XCTAssertEqual(
            GatewayMenuPresentation.routingDetailsTitles(pinnedAlias: nil),
            ["Routing: Embedded gateway", "Pinned account: none"]
        )
        XCTAssertEqual(
            GatewayMenuPresentation.routingDetailsTitles(pinnedAlias: "alpha"),
            ["Routing: Embedded gateway", "Pinned account: alpha · highest priority until released or unavailable"]
        )
    }

    func testMenuPinToggleGateEnforcesEngineLocksReachabilityAndInFlightExclusivity() {
        var gate = MenuPinToggleGate()

        // Legacy mode ignores gateway-only locks, respects cutoverActive and inFlight.
        XCTAssertTrue(gate.canBegin(
            engine: .legacy,
            cutoverActive: false,
            cutoverSettingsLocked: true,
            gatewayReachable: false,
            accountOperationInFlight: true
        ))
        XCTAssertFalse(gate.canBegin(
            engine: .legacy,
            cutoverActive: true,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))

        // Gateway mode enforces every gate condition.
        XCTAssertFalse(gate.canBegin(
            engine: .gateway,
            cutoverActive: true,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: true,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: false,
            accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: true
        ))
        XCTAssertTrue(gate.tryBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))
        XCTAssertTrue(gate.inFlight)
        XCTAssertFalse(gate.tryBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            engine: .legacy,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))

        gate.finish()
        XCTAssertFalse(gate.inFlight)
        XCTAssertTrue(gate.canBegin(
            engine: .gateway,
            cutoverActive: false,
            cutoverSettingsLocked: false,
            gatewayReachable: true,
            accountOperationInFlight: false
        ))
    }
}
