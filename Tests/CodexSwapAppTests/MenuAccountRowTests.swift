import AppKit
import XCTest
@testable import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuAccountRowTests: XCTestCase {
    private func menuAccount(_ alias: String, archivedAt: Date? = nil, routingEnabled: Bool = true) -> Account {
        Account(
            alias: alias,
            accountID: alias,
            accessToken: "token-\(alias)",
            routingEnabled: routingEnabled,
            archivedAt: archivedAt
        )
    }

    private func withCollapseFile(_ body: (URL) throws -> Void) rethrows {
        let fileManager = FileManager.default
        let supportDir = fileManager.temporaryDirectory.appendingPathComponent(
            "codexswap-menu-collapse-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? fileManager.removeItem(at: supportDir) }
        try body(AppPaths.menuCollapseFile(supportDir: supportDir))
    }

    private func weeklyWindow(_ usedPercent: Int) -> UsageWindow {
        UsageWindow(label: "Weekly", usedPercent: usedPercent, windowSeconds: 604_800, resetAt: nil)
    }

    private func fiveHourWindow(_ usedPercent: Int) -> UsageWindow {
        UsageWindow(label: "5h", usedPercent: usedPercent, windowSeconds: 18_000, resetAt: nil)
    }

    func testCollapseStoreAutoCollapsesForExhaustedWeeklyQuotaOrSignIn() {
        withCollapseFile { fileURL in
            let store = MenuAccountCollapseStore(url: fileURL)

            XCTAssertTrue(store.isCollapsed(alias: "weekly-full", needsLogin: false, windows: [weeklyWindow(100)]))
            XCTAssertTrue(store.isCollapsed(alias: "weekly-over", needsLogin: false, windows: [weeklyWindow(105)]))
            XCTAssertTrue(store.isCollapsed(alias: "sign-in", needsLogin: true, windows: []))
            XCTAssertFalse(store.isCollapsed(alias: "healthy", needsLogin: false, windows: [fiveHourWindow(25), weeklyWindow(35)]))
            XCTAssertFalse(store.isCollapsed(alias: "five-hour-full", needsLogin: false, windows: [fiveHourWindow(100), weeklyWindow(99)]))
            XCTAssertFalse(store.isCollapsed(alias: "no-quota", needsLogin: false, windows: []))
        }
    }

    func testCollapseStorePersistsManualExpansionAndCollapse() {
        withCollapseFile { fileURL in
            let exhausted = [weeklyWindow(100)]
            let healthy = [weeklyWindow(42)]
            var store = MenuAccountCollapseStore(url: fileURL)

            XCTAssertFalse(store.toggle(alias: "exhausted", needsLogin: false, windows: exhausted))
            XCTAssertTrue(store.toggle(alias: "healthy", needsLogin: false, windows: healthy))

            store = MenuAccountCollapseStore(url: fileURL)
            XCTAssertEqual(store.explicitlyExpanded, ["exhausted"])
            XCTAssertEqual(store.explicitlyCollapsed, ["healthy"])
            XCTAssertFalse(store.isCollapsed(alias: "exhausted", needsLogin: false, windows: exhausted))
            XCTAssertTrue(store.isCollapsed(alias: "healthy", needsLogin: false, windows: healthy))

            XCTAssertTrue(store.toggle(alias: "exhausted", needsLogin: false, windows: exhausted))
            XCTAssertFalse(store.toggle(alias: "healthy", needsLogin: false, windows: healthy))
            let reloaded = MenuAccountCollapseStore(url: fileURL)
            XCTAssertTrue(reloaded.explicitlyExpanded.isEmpty)
            XCTAssertTrue(reloaded.explicitlyCollapsed.isEmpty)
        }
    }

    func testCollapseStoreWritesPrivateFileAndReloadsAfterSupportDirectoryDeletion() throws {
        try withCollapseFile { fileURL in
            var store = MenuAccountCollapseStore(url: fileURL)
            store.setCollapsed(true, for: "healthy", needsLogin: false, windows: [])
            store.setCollapsed(false, for: "needs-login", needsLogin: true, windows: [])

            let fileManager = FileManager.default
            XCTAssertEqual(fileURL.lastPathComponent, "menu-collapse-v1.json")
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let saved = MenuAccountCollapseStore(url: fileURL)
            XCTAssertEqual(saved.explicitlyCollapsed, ["healthy"])
            XCTAssertEqual(saved.explicitlyExpanded, ["needs-login"])

            try fileManager.removeItem(at: fileURL.deletingLastPathComponent())
            store.reload()

            XCTAssertTrue(store.explicitlyCollapsed.isEmpty)
            XCTAssertTrue(store.explicitlyExpanded.isEmpty)
            XCTAssertFalse(fileManager.fileExists(atPath: fileURL.path))
            XCTAssertFalse(fileManager.fileExists(atPath: fileURL.deletingLastPathComponent().path))
        }
    }

    func testCollapseStoreReloadsPreferencesRemovedByAnotherStore() {
        withCollapseFile { fileURL in
            var menuStore = MenuAccountCollapseStore(url: fileURL)
            menuStore.setCollapsed(true, for: "removed-collapsed", needsLogin: false, windows: [])
            menuStore.setCollapsed(false, for: "removed-expanded", needsLogin: true, windows: [])
            menuStore.setCollapsed(true, for: "retained", needsLogin: false, windows: [])

            var removalStore = MenuAccountCollapseStore(url: fileURL)
            removalStore.removePreference(for: "removed-collapsed")
            removalStore.removePreference(for: "removed-expanded")

            XCTAssertEqual(menuStore.explicitlyCollapsed, ["removed-collapsed", "retained"])
            XCTAssertEqual(menuStore.explicitlyExpanded, ["removed-expanded"])
            menuStore.reload()
            XCTAssertEqual(menuStore.explicitlyCollapsed, ["retained"])
            XCTAssertTrue(menuStore.explicitlyExpanded.isEmpty)
        }
    }

    func testCollapseStoreKeepsExplicitCollapseIntentWhenWeeklyQuotaReaches100Percent() {
        withCollapseFile { fileURL in
            let alias = "account"
            let exhausted = [weeklyWindow(100)]
            var store = MenuAccountCollapseStore(url: fileURL)
            XCTAssertFalse(store.isCollapsed(alias: alias, needsLogin: false, windows: [weeklyWindow(99)]))

            store.setCollapsed(true, for: alias, needsLogin: false, windows: exhausted)

            XCTAssertTrue(store.isCollapsed(alias: alias, needsLogin: false, windows: exhausted))
            XCTAssertTrue(store.explicitlyExpanded.isEmpty)
            XCTAssertTrue(store.explicitlyCollapsed.isEmpty)
            let reloaded = MenuAccountCollapseStore(url: fileURL)
            XCTAssertTrue(reloaded.isCollapsed(alias: alias, needsLogin: false, windows: exhausted))
            XCTAssertTrue(reloaded.explicitlyExpanded.isEmpty)
            XCTAssertTrue(reloaded.explicitlyCollapsed.isEmpty)
        }
    }

    func testCollapseStoreKeepsExplicitExpandIntentWhenWeeklyQuotaResetsToZero() {
        withCollapseFile { fileURL in
            let alias = "account"
            let reset = [weeklyWindow(0)]
            var store = MenuAccountCollapseStore(url: fileURL)
            store.setCollapsed(true, for: alias, needsLogin: false, windows: [weeklyWindow(99)])
            XCTAssertTrue(store.isCollapsed(alias: alias, needsLogin: false, windows: [weeklyWindow(100)]))
            XCTAssertEqual(MenuAccountCollapseStore(url: fileURL).explicitlyCollapsed, [alias])

            store.setCollapsed(false, for: alias, needsLogin: false, windows: reset)

            XCTAssertFalse(store.isCollapsed(alias: alias, needsLogin: false, windows: reset))
            let reloaded = MenuAccountCollapseStore(url: fileURL)
            XCTAssertFalse(reloaded.isCollapsed(alias: alias, needsLogin: false, windows: reset))
            XCTAssertTrue(reloaded.explicitlyCollapsed.isEmpty)
            XCTAssertTrue(reloaded.explicitlyExpanded.isEmpty)
        }
    }

    func testCollapseStoreReconcilePreservesManualExpansionUntilWeeklyRecoveryAfterRestart() {
        withCollapseFile { fileURL in
            let alias = "account"
            let exhausted = [weeklyWindow(100)]
            var store = MenuAccountCollapseStore(url: fileURL)
            store.setCollapsed(false, for: alias, needsLogin: false, windows: exhausted)
            store = MenuAccountCollapseStore(url: fileURL)

            store.reconcile(accounts: [Account(alias: alias, needsLogin: false, usage: [])])

            XCTAssertEqual(store.explicitlyExpanded, [alias])
            XCTAssertEqual(MenuAccountCollapseStore(url: fileURL).explicitlyExpanded, [alias])

            store.reconcile(accounts: [Account(alias: alias, needsLogin: false, usage: exhausted)])

            XCTAssertEqual(store.explicitlyExpanded, [alias])
            XCTAssertFalse(store.isCollapsed(alias: alias, needsLogin: false, windows: exhausted))

            let recovered = [weeklyWindow(99)]
            store.reconcile(accounts: [Account(alias: alias, needsLogin: false, usage: recovered)])

            XCTAssertTrue(store.explicitlyExpanded.isEmpty)
            let reloaded = MenuAccountCollapseStore(url: fileURL)
            XCTAssertTrue(reloaded.explicitlyExpanded.isEmpty)
            XCTAssertTrue(reloaded.isCollapsed(alias: alias, needsLogin: false, windows: exhausted))
        }
    }

    func testCollapseStoreReconcilePrunesOverridesAndRestoresAutoCollapseAfterRecovery() {
        withCollapseFile { fileURL in
            let exhausted = [weeklyWindow(100)]
            let healthy = [weeklyWindow(99)]
            let archiveDate = Date(timeIntervalSince1970: 1)
            var store = MenuAccountCollapseStore(url: fileURL)
            for alias in ["active-collapsed", "partial-absent-collapsed", "archived-collapsed"] {
                store.toggle(alias: alias, needsLogin: false, windows: healthy)
            }
            for alias in ["still-exhausted", "recovered-weekly", "partial-absent-expanded", "archived-expanded"] {
                store.toggle(alias: alias, needsLogin: false, windows: exhausted)
            }
            for alias in ["still-needs-login", "recovered-login"] {
                store.toggle(alias: alias, needsLogin: true, windows: healthy)
            }

            // Passive snapshot reconciliation prunes explicitly archived accounts and clears
            // confirmed recoveries, while preserving aliases absent from a partial roster.
            store.reconcile(accounts: [
                Account(alias: "active-collapsed", usage: healthy),
                Account(alias: "archived-collapsed", usage: healthy, archivedAt: archiveDate),
                Account(alias: "archived-expanded", usage: [], archivedAt: archiveDate),
                Account(alias: "still-exhausted", usage: exhausted),
                Account(alias: "still-needs-login", needsLogin: true, usage: healthy),
                Account(alias: "recovered-weekly", usage: healthy),
                Account(alias: "recovered-login", usage: healthy),
            ])

            let reloaded = MenuAccountCollapseStore(url: fileURL)
            XCTAssertEqual(store.explicitlyCollapsed, ["active-collapsed", "partial-absent-collapsed"])
            XCTAssertEqual(store.explicitlyExpanded, ["partial-absent-expanded", "still-exhausted", "still-needs-login"])
            XCTAssertEqual(reloaded.explicitlyCollapsed, store.explicitlyCollapsed)
            XCTAssertEqual(reloaded.explicitlyExpanded, store.explicitlyExpanded)
            XCTAssertFalse(reloaded.isCollapsed(alias: "recovered-weekly", needsLogin: false, windows: healthy))
            XCTAssertTrue(reloaded.isCollapsed(alias: "recovered-weekly", needsLogin: false, windows: exhausted))
            XCTAssertTrue(reloaded.isCollapsed(alias: "recovered-login", needsLogin: true, windows: healthy))
        }
    }

    func testCollapseStoreSerializedReadModifyWriteNeverResurrectsExternallyRemovedAlias() {
        withCollapseFile { fileURL in
            let healthy = [weeklyWindow(40)]
            var appStore = MenuAccountCollapseStore(url: fileURL)
            appStore.setCollapsed(true, for: "alpha", needsLogin: false, windows: healthy)

            // Another process (e.g. swapd CLI removal) removes alpha while appStore still has it cached.
            var cliStore = MenuAccountCollapseStore(url: fileURL)
            cliStore.removePreference(for: "alpha")

            // App toggles beta without a prior reload; serialized RMW must not resurrect alpha.
            appStore.setCollapsed(true, for: "beta", needsLogin: false, windows: healthy)

            let persisted = MenuAccountCollapseStore(url: fileURL)
            XCTAssertEqual(appStore.explicitlyCollapsed, ["beta"])
            XCTAssertEqual(persisted.explicitlyCollapsed, ["beta"])
            XCTAssertFalse(persisted.isCollapsed(alias: "alpha", needsLogin: false, windows: healthy))
            XCTAssertTrue(persisted.isCollapsed(alias: "beta", needsLogin: false, windows: healthy))
        }
    }

    func testCollapseStoreRefusesUnlockedWriteWhenLockPathCannotBeOpened() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexswap-collapse-lockfail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("menu-collapse-v1.json")
        let healthy = [weeklyWindow(40)]
        var store = MenuAccountCollapseStore(url: fileURL)
        store.setCollapsed(true, for: "alpha", needsLogin: false, windows: healthy)
        XCTAssertTrue(MenuAccountCollapseStore(url: fileURL).isCollapsed(alias: "alpha", needsLogin: false, windows: healthy))

        // Replace the lockfile with a directory so open(..., O_RDWR) fails with EISDIR.
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        try? FileManager.default.removeItem(at: lockURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)

        var blockedStore = MenuAccountCollapseStore(url: fileURL)
        blockedStore.setCollapsed(true, for: "beta", needsLogin: false, windows: healthy)

        let persisted = MenuAccountCollapseStore(url: fileURL)
        XCTAssertEqual(persisted.explicitlyCollapsed, ["alpha"])
        XCTAssertFalse(persisted.isCollapsed(alias: "beta", needsLogin: false, windows: healthy))
    }

    func testCompactWindowPairOrdersFiveHourBeforeWeeklyRegardlessOfInputOrder() {
        let fiveHour = fiveHourWindow(23)
        let weekly = weeklyWindow(71)
        let daily = UsageWindow(label: "Daily", usedPercent: 50, windowSeconds: 86_400, resetAt: nil)

        for windows in [[daily, fiveHour, weekly], [weekly, daily, fiveHour]] {
            let pair = MenuAccountPresentation.compactWindowPair(from: windows)
            XCTAssertEqual(pair.fiveHour, fiveHour)
            XCTAssertEqual(pair.weekly, weekly)
        }
    }

    func testCompactWindowPairLeavesMissingSlotsEmptyWithoutSubstitutingDailyQuota() {
        let daily = UsageWindow(label: "Daily", usedPercent: 50, windowSeconds: 86_400, resetAt: nil)
        let weekly = UsageWindow(label: "7d", usedPercent: 70, windowSeconds: 0, resetAt: nil)
        let monthly = UsageWindow(label: "Monthly", usedPercent: 41, windowSeconds: 2_592_000, resetAt: nil)

        let dailyAndWeekly = MenuAccountPresentation.compactWindowPair(from: [daily, weekly])
        XCTAssertNil(dailyAndWeekly.fiveHour)
        XCTAssertEqual(dailyAndWeekly.weekly, weekly)

        let weeklyOnly = MenuAccountPresentation.compactWindowPair(from: [weekly, monthly])
        XCTAssertNil(weeklyOnly.fiveHour)
        XCTAssertEqual(weeklyOnly.weekly, weekly)

        let dailyOnly = MenuAccountPresentation.compactWindowPair(from: [daily])
        XCTAssertNil(dailyOnly.fiveHour)
        XCTAssertNil(dailyOnly.weekly)

        let empty = MenuAccountPresentation.compactWindowPair(from: [])
        XCTAssertNil(empty.fiveHour)
        XCTAssertNil(empty.weekly)
    }

    func testCollapsedAccountRowFitsWithin32PointsAndKeepsFullUsageSummaries() {
        let expanded = MenuAccountRow(
            rank: 1, alias: "account", isActive: true, isSticky: false, isEnabled: true,
            needsLogin: false, isDraining: false, cooldownUntil: nil,
            windows: [fiveHourWindow(23), weeklyWindow(104)], costEstimate: nil,
            allowsClickToCollapse: true
        )
        let collapsed = expanded.updating(isCollapsed: true)
        let expandedView = MenuRowContainer(row: expanded, width: 360, isEnabled: true, onSelect: {})
        let collapsedView = MenuRowContainer(row: collapsed, width: 360, isEnabled: true, onSelect: {})

        XCTAssertLessThan(collapsedView.frame.height, expandedView.frame.height)
        XCTAssertLessThanOrEqual(collapsedView.frame.height, 32)
        XCTAssertTrue(expanded.tooltipSummary.contains("Click to collapse"))
        XCTAssertTrue(collapsed.tooltipSummary.contains("Click to expand"))
        XCTAssertTrue(collapsed.tooltipSummary.contains("5h 23% · Weekly 104%"))
        XCTAssertTrue(collapsed.accessibilitySummary.contains("Collapsed"))
        XCTAssertTrue(collapsed.accessibilitySummary.contains("5h 23% used"))
        XCTAssertTrue(collapsed.accessibilitySummary.contains("Weekly 104% used"))
        XCTAssertFalse(expanded.accessibilitySummary.contains("Collapsed"))
    }

    func testCollapsedAccountRowWithFullIdentityFitsWithin32PointsAt280PointsWide() {
        let row = MenuAccountRow(
            rank: 12, alias: "A deliberately long account alias that must truncate in the narrow menu",
            isActive: true, isSticky: false, isEnabled: true, needsLogin: false, isDraining: true,
            cooldownUntil: nil, windows: [fiveHourWindow(23), weeklyWindow(71)], costEstimate: nil,
            showDragHandle: true, planLabel: "Team", isCollapsed: true, allowsClickToCollapse: true
        )
        let container = MenuRowContainer(row: row, width: 280, isEnabled: true, onSelect: {})

        XCTAssertEqual(row.statusLabel, "Usage from others")
        XCTAssertEqual(container.frame.width, 280)
        XCTAssertLessThanOrEqual(container.frame.height, 32)
    }

    func testCappedLegacyRowReportsSingleClickDisabledOnlyWhenClickCannotCollapse() {
        var row = MenuAccountRow(
            rank: 1, alias: "capped-account", isActive: false, isSticky: false, isEnabled: true,
            needsLogin: false, isDraining: false, cooldownUntil: nil,
            windows: [fiveHourWindow(80), weeklyWindow(50)], costEstimate: nil,
            usageLimitSettings: .init(enabled: true, fiveHourPercent: 75, weeklyPercent: 90),
            allowsSingleClick: true, allowsClickToCollapse: true
        )

        XCTAssertFalse(row.allowsSingleClickSelection)
        XCTAssertFalse(row.accessibilitySummary.contains("single-click disabled"))
        XCTAssertFalse(row.statusHelp.contains("single-click disabled"))
        XCTAssertTrue(row.accessibilitySummary.contains("paused by usage cap"))
        XCTAssertTrue(row.statusHelp.contains("Paused by usage cap"))

        row.allowsClickToCollapse = false

        XCTAssertTrue(row.accessibilitySummary.contains("single-click disabled"))
        XCTAssertTrue(row.statusHelp.contains("single-click disabled"))
    }

    func testGatewayRowFitsAt280PointsWithTwoOrMoreWindowsAndCompactLoginState() {
        let fiveHour = fiveHourWindow(23)
        let weekly = weeklyWindow(91)
        let sonnet = UsageWindow(label: "Sonnet", usedPercent: 48, windowSeconds: 0, resetAt: nil)
        let expanded = MenuGatewayAccountRow(
            rank: 12, memberKey: "claude", displayIdentity: "deliberately-long-claude-account@example.test",
            providerName: "Claude", windows: [fiveHour, weekly], showDragHandle: true,
            compactPair: (fiveHour, weekly)
        )
        let twoWindows = MenuGatewayRowContainer(row: expanded, width: 280, rosterEnabled: true)
        var withScopedQuota = expanded
        withScopedQuota.windows.append(sonnet)
        let threeWindows = MenuGatewayRowContainer(row: withScopedQuota, width: 280, rosterEnabled: true)
        let collapsed = MenuGatewayRowContainer(
            row: withScopedQuota.updating(isCollapsed: true), width: 280, rosterEnabled: true
        )
        var login = collapsed.row
        login.windows = []
        login.compactPair = (nil, nil)
        login.needsLogin = true
        let signIn = MenuGatewayRowContainer(row: login, width: 280, rosterEnabled: true)
        for container in [twoWindows, threeWindows, collapsed, signIn] {
            container.layoutSubtreeIfNeeded()
            XCTAssertEqual(container.frame.width, 280)
            XCTAssertEqual(container.subviews.first?.frame.width, 280)
        }
        XCTAssertGreaterThan(threeWindows.frame.height, twoWindows.frame.height)
        XCTAssertGreaterThan(twoWindows.frame.height, collapsed.frame.height)
        XCTAssertLessThanOrEqual(collapsed.frame.height, MenuGatewayAccountRow.collapsedMinimumHeight)
        XCTAssertLessThanOrEqual(signIn.frame.height, 32)
        XCTAssertEqual(collapsed.row.compactPair?.primary, fiveHour)
        XCTAssertEqual(collapsed.row.compactPair?.secondary, weekly)
        XCTAssertTrue(signIn.row.accessibilitySummary.contains("Sign-in required"))
    }

    func testEnabledGatewayAccountFitsPinnedAt280PointsWithoutTrailingPill() {
        let fiveHour = fiveHourWindow(23)
        let weekly = weeklyWindow(91)
        var row = MenuGatewayAccountRow(
            rank: 12, memberKey: "claude", displayIdentity: "deliberately-long-claude-account@example.test",
            planLabel: "Team", providerName: "Claude", windows: [fiveHour, weekly], showDragHandle: true,
            isCollapsed: true, compactPair: (fiveHour, weekly), isActive: true, selectionLabel: "Currently in use"
        )
        XCTAssertFalse(row.showsTrailingBadge)
        XCTAssertFalse(row.showsClickableRoutingPill)
        XCTAssertTrue(row.allowsPinning)
        for summary in [row.tooltipSummary, row.accessibilitySummary] {
            XCTAssertTrue(summary.contains("Currently in use"))
            XCTAssertTrue(summary.localizedCaseInsensitiveContains("Double-click to pin"))
            XCTAssertFalse(summary.localizedCaseInsensitiveContains("Click On to pause"))
        }

        row.isSticky = true
        row.selectionLabel = "Pinned"
        let container = MenuGatewayRowContainer(row: row, width: 280, rosterEnabled: true)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.frame.width, 280)
        XCTAssertLessThanOrEqual(container.frame.height, MenuGatewayAccountRow.collapsedMinimumHeight)
        XCTAssertFalse(row.showsTrailingBadge)
        XCTAssertFalse(row.showsClickableRoutingPill)
        XCTAssertTrue(row.allowsPinning)
        XCTAssertTrue(row.tooltipSummary.contains("Double-click to release pin"))
        XCTAssertTrue(row.accessibilitySummary.contains("Pinned, manual override, double-click to release"))
        for summary in [row.tooltipSummary, row.accessibilitySummary] {
            XCTAssertTrue(summary.localizedCaseInsensitiveContains("Double-click to release"))
            XCTAssertFalse(summary.localizedCaseInsensitiveContains("Click On to pause"))
            XCTAssertFalse(summary.contains("Unpinned"))
        }
    }

    func testPinnedGatewayRowNeverReadsUnpinnedOrRepeatsPinnedInSummaries() {
        let base = MenuGatewayAccountRow(
            rank: 2, memberKey: "claude-b.json", displayIdentity: "b@example.test", providerName: "Claude"
        )
        var pinnedIdle = base
        pinnedIdle.isSticky = true
        XCTAssertEqual(pinnedIdle.selectionStateLabel, "Pinned")
        XCTAssertFalse(pinnedIdle.accessibilitySummary.contains("Unpinned"))
        XCTAssertTrue(pinnedIdle.accessibilitySummary.contains("Pinned, manual override, double-click to release"))
        XCTAssertTrue(pinnedIdle.tooltipSummary.contains("Claude — Pinned manual override"))

        var pinnedActive = pinnedIdle
        pinnedActive.isActive = true
        pinnedActive.selectionLabel = "Pinned"
        XCTAssertFalse(pinnedActive.tooltipSummary.contains("Pinned — Pinned manual override"))
        XCTAssertFalse(pinnedActive.tooltipSummary.contains("Pinned manual override"))
        XCTAssertEqual(pinnedActive.tooltipSummary.components(separatedBy: " — ").filter { $0 == "Pinned" }.count, 1)
        XCTAssertEqual(pinnedActive.accessibilitySummary.components(separatedBy: ", ").filter { $0 == "Pinned" }.count, 1)

        var lockedPinned = pinnedIdle
        lockedPinned.isEnabled = false
        lockedPinned.disabledReason = GatewayEditLock.fallbackReason
        XCTAssertFalse(lockedPinned.allowsPinning)
        XCTAssertTrue(lockedPinned.accessibilitySummary.contains("Pinned, manual override"))
        XCTAssertFalse(lockedPinned.accessibilitySummary.contains("double-click to release"))

        var unmanagedPinned = pinnedIdle
        unmanagedPinned.canManage = false
        XCTAssertTrue(unmanagedPinned.accessibilitySummary.contains("Pinned, manual override"))
        XCTAssertFalse(base.updating(isActive: false).accessibilitySummary.contains("Pinned"))
        XCTAssertTrue(base.accessibilitySummary.contains("Unpinned, double-click to pin"))

        var unmanagedUnpinned = base
        unmanagedUnpinned.canManage = false
        XCTAssertFalse(unmanagedUnpinned.accessibilitySummary.contains("Unpinned"))

        var routed = base
        routed.isActive = true
        routed.selectionLabel = "Currently in use"
        XCTAssertTrue(routed.accessibilitySummary.contains("Currently in use"))
        XCTAssertFalse(routed.accessibilitySummary.contains("Unpinned"))
    }

    func testGatewayRoutingHelpOnlyOffersClickWhenThePillIsClickable() {
        let enabled = MenuGatewayAccountRow(
            rank: 1, memberKey: "claude-a.json", displayIdentity: "a@example.test", providerName: "Claude"
        )
        XCTAssertFalse(enabled.showsClickableRoutingPill)
        XCTAssertEqual(enabled.routingHelp, "Routing on")
        XCTAssertFalse(enabled.tooltipSummary.contains("click to pause"))

        let paused = enabled.updating(isDisabled: true)
        XCTAssertTrue(paused.showsClickableRoutingPill)
        XCTAssertEqual(paused.routingHelp, "Paused · click to resume routing")

        XCTAssertEqual(enabled.updating(isDisabledByGroup: true).routingHelp, "Routing paused by its group")
        var unmanaged = enabled
        unmanaged.canManage = false
        XCTAssertEqual(unmanaged.routingHelp, GatewayAccountListPresentation.unmanagedHelp)
        var locked = enabled
        locked.isEnabled = false
        locked.disabledReason = GatewayEditLock.fallbackReason
        XCTAssertEqual(locked.routingHelp, GatewayEditLock.fallbackReason)
    }

    func testUnmanagedGroupOffAndPausedGatewayAccountsKeepStatusBadgesWithoutPinning() {
        let rows = [
            MenuGatewayAccountRow(rank: 1, memberKey: "a", displayIdentity: "a", providerName: "Claude", canManage: false),
            MenuGatewayAccountRow(rank: 2, memberKey: "b", displayIdentity: "b", providerName: "Claude", isDisabledByGroup: true),
            MenuGatewayAccountRow(rank: 3, memberKey: "c", displayIdentity: "c", providerName: "Claude", isDisabled: true),
        ]
        XCTAssertEqual(rows.map(\.routingPillLabel), ["Unmanaged", "Group Off", "Paused"])
        for row in rows {
            XCTAssertTrue(row.showsTrailingBadge)
            XCTAssertFalse(row.allowsPinning)
        }
        XCTAssertEqual(rows.map(\.showsClickableRoutingPill), [false, false, true])
    }

    func testGatewayRowWithLongServerLabelsKeepsShortRowHeightAt280Points() {
        let longPrimary = UsageWindow(
            label: "Claude Opus 4 extended weekly model-scoped limit window", usedPercent: 64,
            windowSeconds: 604_800, resetAt: nil
        )
        let longSecondary = UsageWindow(
            label: "Gemini 3 Pro High cadence every five hours across regions", usedPercent: 100,
            windowSeconds: 18_000, resetAt: nil
        )
        let duplicate = UsageWindow(label: longSecondary.label, usedPercent: 12, windowSeconds: 18_000, resetAt: nil)
        let short = MenuGatewayAccountRow(
            rank: 3, memberKey: "provider", displayIdentity: "account@example.test",
            providerName: "Antigravity", windows: [fiveHourWindow(64), weeklyWindow(100)]
        )
        var long = short
        long.windows = [longPrimary, longSecondary]
        var duplicateLabels = short
        duplicateLabels.windows = [longSecondary, duplicate]

        let shortContainer = MenuGatewayRowContainer(row: short, width: 280, rosterEnabled: true)
        let longContainer = MenuGatewayRowContainer(row: long, width: 280, rosterEnabled: true)
        let duplicateContainer = MenuGatewayRowContainer(row: duplicateLabels, width: 280, rosterEnabled: true)
        for container in [shortContainer, longContainer, duplicateContainer] {
            container.layoutSubtreeIfNeeded()
            XCTAssertEqual(container.frame.width, 280)
            XCTAssertEqual(container.subviews.first?.frame.width, 280)
            XCTAssertGreaterThanOrEqual(container.frame.height, MenuGatewayAccountRow.expandedMinimumHeight)
        }
        XCTAssertEqual(longContainer.frame.height, shortContainer.frame.height)
        XCTAssertEqual(duplicateContainer.frame.height, shortContainer.frame.height)
        XCTAssertTrue(longContainer.row.accessibilitySummary.contains(longPrimary.label))
        XCTAssertTrue(longContainer.row.accessibilitySummary.contains(longSecondary.label))
    }

    func testGatewayRowSummariesPreserveBucketLabelsResetHelpAndQuotaStates() {
        let reset = Date(timeIntervalSince1970: 123_456)
        let windows = [
            UsageWindow(label: "Gemini Pro", usedPercent: 82, windowSeconds: 0, resetAt: reset),
            UsageWindow(label: "Gemini Flash", usedPercent: 16, windowSeconds: 0, resetAt: nil),
            UsageWindow(label: "Claude", usedPercent: 54, windowSeconds: 0, resetAt: reset),
        ]
        var row = MenuGatewayAccountRow(
            rank: 1, memberKey: "antigravity", displayIdentity: "account@example.test",
            providerName: "Antigravity", windows: windows, isCollapsed: true,
            compactPair: (windows[0], windows[2])
        )
        for summary in [row.tooltipSummary, row.accessibilitySummary] {
            XCTAssertTrue(summary.contains("Gemini Pro 82% used, \(MenuAccountPresentation.resetHelp(for: windows[0]))"))
            XCTAssertTrue(summary.contains("Gemini Flash 16% used, Reset time unavailable"))
            XCTAssertTrue(summary.contains("Claude 54% used, \(MenuAccountPresentation.resetHelp(for: windows[2]))"))
        }

        row.windows = []
        row.compactPair = (nil, nil)
        row.quotaNoticeText = "Quota rate-limited · retry in 45s"
        XCTAssertTrue(row.tooltipSummary.contains("Quota rate-limited · retry in 45s"))
        XCTAssertTrue(row.accessibilitySummary.contains("Quota rate-limited · retry in 45s"))

        row.needsLogin = true
        XCTAssertTrue(row.tooltipSummary.contains("Sign-in required"))
        XCTAssertTrue(row.accessibilitySummary.contains("Sign-in required"))
    }

    func testCollapsedGatewayRowHonorsExplicitEmptyCompactPairForModelScopedWindows() {
        let modelScoped = [
            UsageWindow(label: "5h", usedPercent: 90, windowSeconds: 0, resetAt: nil),
            UsageWindow(label: "Weekly", usedPercent: 100, windowSeconds: 0, resetAt: nil),
        ]
        let row = MenuGatewayAccountRow(
            rank: 1,
            memberKey: "claude-a.json",
            displayIdentity: "claude@example.test",
            providerName: "Claude",
            windows: modelScoped,
            isCollapsed: true,
            compactPair: (nil, nil),
            needsLogin: false
        )
        XCTAssertNil(row.resolvedCompactPair)

        // When needsLogin is true, an empty pair still resolves so red alert tracks render.
        var loginRow = row
        loginRow.needsLogin = true
        XCTAssertNotNil(loginRow.resolvedCompactPair)
        XCTAssertNil(loginRow.resolvedCompactPair?.primary)
        XCTAssertNil(loginRow.resolvedCompactPair?.secondary)
    }

    func testPausedProviderRowFitsThreeQuotaWindowsAt280Points() {
        let windows = [
            UsageWindow(label: "Gemini Pro", usedPercent: 82, windowSeconds: 0, resetAt: nil),
            UsageWindow(label: "Gemini Flash", usedPercent: 16, windowSeconds: 0, resetAt: nil),
            UsageWindow(label: "Claude", usedPercent: 54, windowSeconds: 0, resetAt: nil),
        ]
        let twoWindows = MenuPausedAccountRowContainer(row: MenuPausedAccountRow(
            alias: "paused@example.test", planLabel: nil, isEnabled: true, needsLogin: false,
            cooldownUntil: nil, windows: Array(windows.prefix(2)), reportsMissingFiveHourWeekly: false
        ), width: 280) {}
        let threeWindows = MenuPausedAccountRowContainer(row: MenuPausedAccountRow(
            alias: "paused@example.test", planLabel: nil, isEnabled: true, needsLogin: false,
            cooldownUntil: nil, windows: windows, reportsMissingFiveHourWeekly: false
        ), width: 280) {}
        threeWindows.layoutSubtreeIfNeeded()

        XCTAssertEqual(threeWindows.frame.width, 280)
        XCTAssertEqual(threeWindows.subviews.first?.frame.width, 280)
        XCTAssertGreaterThan(threeWindows.frame.height, twoWindows.frame.height)
        for window in windows {
            XCTAssertTrue(threeWindows.row.accessibilitySummary.contains("\(window.label) \(window.usedPercent)% used"))
        }
    }

    func testPausedRowRendersQuotaAndCapsAndExposesSummaries() {
        var row = MenuPausedAccountRow(
            alias: "paused-account", planLabel: "Team", isEnabled: true, needsLogin: false,
            cooldownUntil: Date(timeIntervalSince1970: 1), windows: [fiveHourWindow(78), weeklyWindow(65)],
            usageLimitSettings: .init(enabled: true, fiveHourPercent: 75, weeklyPercent: 90)
        )
        let capped = MenuPausedAccountRowContainer(row: row, width: 360) {}
        row.usageLimitSettings = .disabled
        let uncapped = MenuPausedAccountRowContainer(row: row, width: 360) {}
        let noQuota = MenuPausedAccountRowContainer(row: MenuPausedAccountRow(
            alias: "paused-account", planLabel: "Team", isEnabled: true, needsLogin: false,
            cooldownUntil: nil, windows: []
        ), width: 360) {}

        XCTAssertGreaterThan(capped.frame.height, uncapped.frame.height)
        XCTAssertGreaterThan(uncapped.frame.height, noQuota.frame.height)
        XCTAssertEqual(capped.toolTip, "paused-account — Team — Paused — 5h 78% · Weekly 65% — Caps 75% / 90% — Click to enable routing")
        let summary = capped.row.accessibilitySummary
        XCTAssertTrue(summary.contains("paused-account, Team, Paused"))
        XCTAssertTrue(summary.contains("5h 78% used, Reset time unavailable"))
        XCTAssertTrue(summary.contains("Weekly 65% used, Reset time unavailable"))
        XCTAssertTrue(summary.contains("usage caps 75% 5-hour and 90% weekly"))
        XCTAssertTrue(summary.contains("Cooling down until limit reset"))
        XCTAssertTrue(summary.contains("Click to enable routing"))
        XCTAssertEqual(capped.accessibilityLabel(), summary)
        XCTAssertEqual(capped.accessibilityRole(), .button)
    }

    func testPausedRowExplainsSignInAndUnavailableQuotaInEachRoutingMode() {
        var needsLogin = MenuPausedAccountRow(
            alias: "sign-in", planLabel: nil, isEnabled: true, needsLogin: true,
            cooldownUntil: nil, windows: []
        )
        for (embedded, expected) in [
            (true, "Sign-in required · re-authenticate in Providers"),
            (false, "Sign-in required · re-authenticate account"),
        ] {
            needsLogin.embeddedRouting = embedded
            XCTAssertEqual(needsLogin.emptyUsageCaption, expected)
            XCTAssertTrue(needsLogin.tooltipSummary.contains(expected))
            XCTAssertTrue(needsLogin.accessibilitySummary.contains(expected))
        }

        var unavailable = MenuPausedAccountRow(
            alias: "missing-quota", planLabel: nil, isEnabled: false, needsLogin: false,
            cooldownUntil: nil, windows: []
        )
        XCTAssertEqual(unavailable.emptyUsageCaption, "Quota unavailable · refresh usage")
        XCTAssertTrue(unavailable.tooltipSummary.contains(unavailable.emptyUsageCaption))
        XCTAssertTrue(unavailable.accessibilitySummary.contains(unavailable.emptyUsageCaption))
        XCTAssertTrue(unavailable.tooltipSummary.hasSuffix("Unavailable"))
        XCTAssertTrue(unavailable.accessibilitySummary.hasSuffix("Unavailable"))
        unavailable.disabledReason = GatewayEditLock.fallbackReason
        XCTAssertTrue(unavailable.tooltipSummary.hasSuffix(GatewayEditLock.fallbackReason))
        XCTAssertTrue(unavailable.accessibilitySummary.hasSuffix(GatewayEditLock.fallbackReason))
        XCTAssertFalse(unavailable.tooltipSummary.contains("Click to enable routing"))
        XCTAssertFalse(unavailable.accessibilitySummary.contains("Click to enable routing"))
    }

    func testPausedRowReportsMissingQuotaWindowInCaptionAndSummaries() {
        let fiveHour = fiveHourWindow(78)
        let weekly = weeklyWindow(65)
        let daily = UsageWindow(label: "Daily", usedPercent: 40, windowSeconds: 86_400, resetAt: nil)
        let missingFiveHour = "5-hour quota unavailable"
        let missingWeekly = "Weekly quota unavailable"
        let missingBoth = "5-hour & weekly quota unavailable"
        let cases: [(windows: [UsageWindow], expectedCaption: String?)] = [
            ([weekly], missingFiveHour),
            ([fiveHour], missingWeekly),
            ([daily], missingBoth),
            ([fiveHour, weekly], nil),
            ([], nil),
        ]

        for (windows, expectedCaption) in cases {
            let row = MenuPausedAccountRow(
                alias: "paused-account", planLabel: nil, isEnabled: true, needsLogin: false,
                cooldownUntil: nil, windows: windows
            )
            let windowLabels = windows.map(\.label).joined(separator: ", ")
            XCTAssertEqual(row.missingWindowCaption, expectedCaption, "Windows: \(windowLabels)")
            for caption in [missingFiveHour, missingWeekly, missingBoth] {
                XCTAssertEqual(row.tooltipSummary.contains(caption), expectedCaption == caption, "Windows: \(windowLabels)")
                XCTAssertEqual(row.accessibilitySummary.contains(caption), expectedCaption == caption, "Windows: \(windowLabels)")
            }
        }
    }

    func testPausedRowContainerSynchronizesWithWiderSubmenu() {
        let row = MenuPausedAccountRow(
            alias: "paused-account", planLabel: nil, isEnabled: true, needsLogin: false,
            cooldownUntil: nil, windows: [fiveHourWindow(78), weeklyWindow(65)]
        )
        let container = MenuPausedAccountRowContainer(row: row, width: 280) {}
        let item = NSMenuItem(title: "Enable Routing", action: nil, keyEquivalent: "")
        item.view = container
        let submenu = NSMenu()
        submenu.minimumWidth = 400
        submenu.addItem(item)
        let paused = NSMenuItem(title: "Paused Accounts", action: nil, keyEquivalent: "")
        paused.submenu = submenu
        let menu = NSMenu()
        menu.addItem(paused)
        submenu.update()
        let width = ceil(submenu.size.width)
        XCTAssertGreaterThan(width, container.frame.width)

        MenuAccountPresentation.synchronizeCustomViewWidths(in: menu)

        XCTAssertEqual(container.frame.width, width)
        XCTAssertEqual(container.subviews.first?.frame, container.bounds)
        XCTAssertGreaterThanOrEqual(container.frame.height, 36)
    }

    func testPausedRowContainerEnablesOnlyOnMouseUpInsideAfterPress() throws {
        for enabled in [true, false] {
            var enableCalls = 0
            var trackingEndedCalls = 0
            let row = MenuPausedAccountRow(
                alias: "paused-account", planLabel: nil, isEnabled: enabled, needsLogin: false,
                cooldownUntil: nil, windows: [weeklyWindow(65)]
            )
            let container = MenuPausedAccountRowContainer(row: row) { enableCalls += 1 }
            container.onPointerTrackingEnded = { trackingEndedCalls += 1 }
            let inside = NSPoint(x: container.bounds.midX, y: container.bounds.midY)
            let outside = NSPoint(x: container.bounds.maxX + 10, y: container.bounds.midY)
            func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: container.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0
                ))
            }

            XCTAssertFalse(container.isTrackingPointer)
            container.mouseDown(with: try mouseEvent(.leftMouseDown, at: inside))
            XCTAssertEqual(container.isTrackingPointer, enabled)
            XCTAssertEqual(trackingEndedCalls, 0)
            XCTAssertEqual(enableCalls, 0)
            container.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: outside))
            container.mouseUp(with: try mouseEvent(.leftMouseUp, at: outside))
            XCTAssertFalse(container.isTrackingPointer)
            XCTAssertEqual(trackingEndedCalls, enabled ? 1 : 0)
            XCTAssertEqual(enableCalls, 0)

            container.mouseUp(with: try mouseEvent(.leftMouseUp, at: inside))
            XCTAssertEqual(enableCalls, 0)
            XCTAssertEqual(trackingEndedCalls, enabled ? 1 : 0)
            container.mouseDown(with: try mouseEvent(.leftMouseDown, at: inside))
            XCTAssertEqual(container.isTrackingPointer, enabled)
            container.mouseUp(with: try mouseEvent(.leftMouseUp, at: inside))
            XCTAssertFalse(container.isTrackingPointer)
            XCTAssertEqual(trackingEndedCalls, enabled ? 2 : 0)
            XCTAssertEqual(enableCalls, enabled ? 1 : 0)

            container.mouseDown(with: try mouseEvent(.leftMouseDown, at: inside))
            XCTAssertEqual(container.isTrackingPointer, enabled)
            container.viewDidMoveToWindow()
            XCTAssertFalse(container.isTrackingPointer)
            XCTAssertEqual(trackingEndedCalls, enabled ? 3 : 0)
            container.mouseUp(with: try mouseEvent(.leftMouseUp, at: inside))
            XCTAssertEqual(trackingEndedCalls, enabled ? 3 : 0)
            XCTAssertEqual(enableCalls, enabled ? 1 : 0)
        }
    }

    func testPausedRowContainerMenuActivationAndAccessibilityPressRespectEnabledState() {
        for enabled in [true, false] {
            var enableCalls = 0
            let row = MenuPausedAccountRow(
                alias: "paused-account", planLabel: nil, isEnabled: enabled, needsLogin: false,
                cooldownUntil: nil, windows: [weeklyWindow(65)]
            )
            let container = MenuPausedAccountRowContainer(row: row) { enableCalls += 1 }
            let item = NSMenuItem(
                title: "Enable Routing",
                action: #selector(MenuPausedAccountRowContainer.selectFromMenu(_:)),
                keyEquivalent: ""
            )

            XCTAssertEqual(container.acceptsFirstResponder, enabled)
            XCTAssertEqual(container.validateMenuItem(item), row.isEnabled)
            container.selectFromMenu(item)
            XCTAssertEqual(enableCalls, enabled ? 1 : 0)
            XCTAssertEqual(container.accessibilityPerformPress(), enabled)
            XCTAssertEqual(enableCalls, enabled ? 2 : 0)
        }
    }

    func testMenuDistinguishesLastRoutedAccountFromDefaultForNewTasks() {
        let presentation = AccountMenuSelectionPresentation.resolve(
            defaultAlias: "default",
            lastRoutedAlias: "routed",
            accounts: [menuAccount("default"), menuAccount("routed")]
        )

        XCTAssertEqual(presentation.displayedAlias, "routed")
        XCTAssertEqual(presentation.lastRoutedTitle, "Last routed: routed")
        XCTAssertEqual(presentation.defaultTitle, "Default for new tasks: default")
    }

    func testMenuFallsBackToDefaultWhenLastRoutedAccountIsArchived() {
        let presentation = AccountMenuSelectionPresentation.resolve(
            defaultAlias: "default",
            lastRoutedAlias: "archived",
            accounts: [menuAccount("default"), menuAccount("archived", archivedAt: Date(timeIntervalSince1970: 1))]
        )

        XCTAssertEqual(presentation.displayedAlias, "default")
        XCTAssertEqual(presentation.lastRoutedTitle, "Last routed: archived (archived)")
        XCTAssertEqual(presentation.defaultTitle, "Default for new tasks: default")
    }

    func testMenuSuppressesRemovedLastRoutedAccountAndKeepsDefault() {
        let presentation = AccountMenuSelectionPresentation.resolve(
            defaultAlias: "default",
            lastRoutedAlias: "removed",
            accounts: [menuAccount("default")]
        )

        XCTAssertEqual(presentation.displayedAlias, "default")
        XCTAssertEqual(presentation.lastRoutedTitle, "Last routed: none")
        XCTAssertEqual(presentation.defaultTitle, "Default for new tasks: default")
    }

    func testMenuDoesNotExpireLastRoutedPresentationByIdleAge() {
        let presentation = AccountMenuSelectionPresentation.resolve(
            defaultAlias: "default",
            lastRoutedAlias: "routed",
            accounts: [menuAccount("default"), menuAccount("routed")]
        )

        XCTAssertEqual(presentation.displayedAlias, "routed")
        XCTAssertEqual(presentation.lastRoutedTitle, "Last routed: routed")
    }

    func testDoubleClickUsesStickyActionWithoutSingleClickAction() throws {
        var singleClicks = 0
        var doubleClicks = 0
        let row = MenuAccountRow(
            rank: 1,
            alias: "account",
            isActive: true,
            isSticky: false,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil
        )
        let container = MenuRowContainer(
            row: row,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 0
        ))

        container.mouseDown(with: event)

        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)
    }

    func testCapPausedRowBlocksSingleClickButKeepsDoubleClickOverride() throws {
        var singleClicks = 0
        var doubleClicks = 0
        let row = MenuAccountRow(
            rank: 1,
            alias: "capped",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 80, windowSeconds: 18_000, resetAt: nil)],
            costEstimate: nil,
            usageLimitSettings: AccountUsageLimitSettings(enabled: true, fiveHourPercent: 80, weeklyPercent: 90)
        )
        let container = MenuRowContainer(
            row: row,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )
        let singleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0
        ))
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 2,
            pressure: 0
        ))

        container.mouseDown(with: singleClick)
        container.mouseDown(with: doubleClick)

        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)
    }

    func testCappedAccountCannotBeActivatedEvenWhenStickyOverrideIsPresent() {
        XCTAssertFalse(AccountRoutingPresentation.canMakeActive(
            routingEnabled: true,
            usageLimitReached: true,
            stickyOverride: false
        ))
        XCTAssertFalse(AccountRoutingPresentation.canMakeActive(
            routingEnabled: true,
            usageLimitReached: true,
            stickyOverride: true
        ))
        XCTAssertTrue(AccountRoutingPresentation.canMakeActive(
            routingEnabled: true,
            usageLimitReached: false,
            stickyOverride: false
        ))
    }

    func testStickyCapRowBlocksSingleClickButKeepsDoubleClickOverride() throws {
        var singleClicks = 0
        var doubleClicks = 0
        let row = MenuAccountRow(
            rank: 1,
            alias: "pinned-cap",
            isActive: true,
            isSticky: true,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 80, windowSeconds: 18_000, resetAt: nil)],
            costEstimate: nil,
            usageLimitSettings: AccountUsageLimitSettings(enabled: true, fiveHourPercent: 80, weeklyPercent: 90)
        )
        let container = MenuRowContainer(
            row: row,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 4,
            clickCount: 2,
            pressure: 0
        ))

        container.mouseDown(with: event)
        container.mouseDown(with: doubleClick)

        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)
    }

    func testEmbeddedGatewayRowIgnoresSingleAndTripleClicksAndExposesPinAccessibility() throws {
        var singleClicks = 0
        var doubleClicks = 0
        let unpinnedRow = MenuAccountRow(
            rank: 1,
            alias: "gateway-alpha",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            selectionLabel: "Pinned",
            allowsSingleClick: false
        )
        let unpinnedContainer = MenuRowContainer(
            row: unpinnedRow,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )

        let singleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 10, clickCount: 1, pressure: 0
        ))
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 11, clickCount: 2, pressure: 0
        ))
        let tripleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 12, clickCount: 3, pressure: 0
        ))
        let enterKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))

        unpinnedContainer.mouseDown(with: singleClick)
        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 0)

        unpinnedContainer.mouseDown(with: doubleClick)
        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)

        unpinnedContainer.mouseDown(with: tripleClick)
        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)

        XCTAssertFalse(unpinnedContainer.accessibilityPerformPress())
        unpinnedContainer.keyDown(with: enterKey)
        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 1)
        XCTAssertEqual(unpinnedContainer.accessibilityCustomActions()?.map(\.name), ["Pin manual override"])
        XCTAssertEqual(unpinnedContainer.accessibilityRole(), .group)
        XCTAssertEqual(unpinnedContainer.accessibilityHelp(), "Double-click or use Actions to pin manual override")
        XCTAssertTrue(unpinnedRow.accessibilitySummary.contains("Unpinned"))
        XCTAssertFalse(unpinnedRow.accessibilitySummary.contains("Not selected"))
        XCTAssertTrue(unpinnedRow.accessibilitySummary.contains("double-click to pin"))
        XCTAssertFalse(unpinnedRow.accessibilitySummary.contains("sticky until quota error"))

        // Invoke the accessibility custom action via its ObjC target/selector to prove VoiceOver Actions work.
        let pinAction = try XCTUnwrap(unpinnedContainer.accessibilityCustomActions()?.first)
        XCTAssertTrue(invokeAccessibilityCustomAction(pinAction))
        XCTAssertEqual(doubleClicks, 2)

        // mouseUp is absorbed without triggering single- or double-click callbacks.
        let mouseUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 13, clickCount: 1, pressure: 0
        ))
        unpinnedContainer.mouseUp(with: mouseUp)
        XCTAssertEqual(singleClicks, 0)
        XCTAssertEqual(doubleClicks, 2)

        // validateMenuItem returns false for embedded rows (even when enabled) and true for enabled uncapped legacy rows.
        let dummyItem = NSMenuItem(title: "test", action: nil, keyEquivalent: "")
        XCTAssertFalse(unpinnedContainer.validateMenuItem(dummyItem))
        unpinnedContainer.updateTrackingAreas()
        XCTAssertEqual(unpinnedContainer.trackingAreas.first?.options.contains(.activeAlways), true)

        let pinnedRow = MenuAccountRow(
            rank: 1,
            alias: "gateway-alpha",
            isActive: true,
            isSticky: true,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            selectionLabel: "Pinned",
            allowsSingleClick: false
        )
        let pinnedContainer = MenuRowContainer(
            row: pinnedRow,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )
        XCTAssertEqual(pinnedContainer.accessibilityCustomActions()?.map(\.name), ["Release manual override"])
        XCTAssertEqual(pinnedContainer.accessibilityRole(), .group)
        XCTAssertEqual(pinnedContainer.accessibilityHelp(), "Double-click or use Actions to release manual override")
        XCTAssertFalse(pinnedContainer.validateMenuItem(dummyItem))
        let releaseAction = try XCTUnwrap(pinnedContainer.accessibilityCustomActions()?.first)
        XCTAssertTrue(invokeAccessibilityCustomAction(releaseAction))
        XCTAssertEqual(doubleClicks, 3)

        XCTAssertTrue(pinnedRow.accessibilitySummary.contains("Pinned"))
        XCTAssertTrue(pinnedRow.accessibilitySummary.contains("double-click to release"))
        XCTAssertFalse(pinnedRow.accessibilitySummary.lowercased().contains("pinned, pinned"))
        XCTAssertFalse(pinnedRow.accessibilitySummary.contains("Not selected"))
        XCTAssertFalse(pinnedRow.accessibilitySummary.contains("sticky until quota error"))
        XCTAssertFalse(pinnedRow.accessibilitySummary.contains("double-click to pin"))

        let legacyStickyRow = MenuAccountRow(
            rank: 1,
            alias: "legacy-alpha",
            isActive: true,
            isSticky: true,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            allowsSingleClick: true
        )
        let legacyContainer = MenuRowContainer(
            row: legacyStickyRow,
            width: 340,
            isEnabled: true,
            onSelect: { singleClicks += 1 },
            onDoubleClick: { doubleClicks += 1 }
        )
        XCTAssertEqual(legacyContainer.accessibilityRole(), .button)
        XCTAssertTrue(legacyContainer.validateMenuItem(dummyItem))
        XCTAssertTrue(legacyStickyRow.accessibilitySummary.contains("sticky until quota error"))
    }

    func testLockedPinnedAndDisabledCapPausedRowsOmitActionableDoubleClickCopyAndValidation() throws {
        let dummyItem = NSMenuItem(title: "test", action: nil, keyEquivalent: "")

        let lockedPinnedRow = MenuAccountRow(
            rank: 1,
            alias: "gateway-alpha",
            isActive: true,
            isSticky: true,
            isEnabled: false,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            selectionLabel: "Pinned",
            allowsSingleClick: false,
            disabledReason: GatewayEditLock.fallbackReason
        )
        var lockedSingleClicks = 0
        var lockedDoubleClicks = 0
        let lockedPinnedContainer = MenuRowContainer(
            row: lockedPinnedRow,
            width: 340,
            isEnabled: false,
            onSelect: { lockedSingleClicks += 1 },
            onDoubleClick: { lockedDoubleClicks += 1 }
        )
        let lockedDoubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 9,
            clickCount: 2,
            pressure: 0
        ))
        lockedPinnedContainer.mouseDown(with: lockedDoubleClick)
        XCTAssertEqual(lockedSingleClicks, 0)
        XCTAssertEqual(lockedDoubleClicks, 0)
        lockedPinnedContainer.updateTrackingAreas()
        XCTAssertEqual(lockedPinnedContainer.trackingAreas.first?.options.contains(.activeAlways), true)
        XCTAssertEqual(lockedPinnedContainer.accessibilityRole(), .group)
        let lockedHelp = lockedPinnedContainer.accessibilityHelp() ?? ""
        XCTAssertFalse(lockedHelp.contains("Double-click"))
        XCTAssertFalse(lockedHelp.contains("Actions"))
        XCTAssertTrue(lockedPinnedContainer.accessibilityCustomActions()?.isEmpty ?? true)
        XCTAssertFalse(lockedPinnedContainer.validateMenuItem(dummyItem))
        XCTAssertTrue(lockedPinnedRow.accessibilitySummary.contains("Pinned"))
        XCTAssertTrue(lockedPinnedRow.accessibilitySummary.contains(GatewayEditLock.fallbackReason))
        XCTAssertTrue(lockedPinnedRow.accessibilitySummary.contains("manual override"))
        XCTAssertFalse(lockedPinnedRow.accessibilitySummary.contains("double-click to release"))
        XCTAssertFalse(lockedPinnedRow.accessibilitySummary.contains("Not selected"))
        XCTAssertFalse(lockedPinnedRow.accessibilitySummary.lowercased().contains("pinned, pinned"))

        let capWindow = [UsageWindow(label: "5h", usedPercent: 95, windowSeconds: 18_000, resetAt: nil)]
        let capSettings = AccountUsageLimitSettings(enabled: true, fiveHourPercent: 80, weeklyPercent: 90)

        let disabledCappedLegacy = MenuAccountRow(
            rank: 1,
            alias: "legacy-capped",
            isActive: false,
            isSticky: false,
            isEnabled: false,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: capWindow,
            costEstimate: nil,
            usageLimitSettings: capSettings,
            allowsSingleClick: true,
            disabledReason: GatewayEditLock.fallbackReason
        )
        let disabledCappedContainer = MenuRowContainer(
            row: disabledCappedLegacy,
            width: 340,
            isEnabled: false,
            onSelect: {},
            onDoubleClick: {}
        )
        XCTAssertFalse(disabledCappedContainer.validateMenuItem(dummyItem))
        XCTAssertTrue(disabledCappedLegacy.accessibilitySummary.contains("paused by usage cap"))
        XCTAssertFalse(disabledCappedLegacy.accessibilitySummary.contains("double-click to pin"))
        XCTAssertFalse(disabledCappedLegacy.statusHelp.contains("double-click to pin"))

        let disabledStickyCappedEmbedded = MenuAccountRow(
            rank: 1,
            alias: "gw-capped",
            isActive: true,
            isSticky: true,
            isEnabled: false,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: capWindow,
            costEstimate: nil,
            usageLimitSettings: capSettings,
            selectionLabel: "Pinned",
            allowsSingleClick: false,
            disabledReason: GatewayEditLock.fallbackReason
        )
        XCTAssertTrue(disabledStickyCappedEmbedded.accessibilitySummary.contains("paused by usage cap"))
        XCTAssertFalse(disabledStickyCappedEmbedded.accessibilitySummary.contains("double-click to release"))
        XCTAssertFalse(disabledStickyCappedEmbedded.accessibilitySummary.contains("sticky manual override"))
        XCTAssertFalse(disabledStickyCappedEmbedded.statusHelp.contains("double-click to release"))
    }

    func testSynchronizeCustomViewWidthsStretchesSummaryAndAccountRowsToWiderMenuWithoutGrowingIt() throws {
        let menu = NSMenu()
        let summaryView = MenuSummaryView(
            title: "● Embedded · Working — gateway · 11s ago",
            detail: "5/5 accounts available"
        ).makeMenuView(width: 360)
        let summaryItem = NSMenuItem(title: "Summary", action: nil, keyEquivalent: "")
        summaryItem.view = summaryView
        menu.addItem(summaryItem)

        let wideTitle = "A deliberately wide native menu item that exceeds the initial custom row width"
        let caption = NSMenuItem(title: wideTitle, action: nil, keyEquivalent: "")
        caption.isEnabled = false
        menu.addItem(caption)

        let row = MenuAccountRow(
            rank: 1,
            alias: "gateway-alpha",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [
                UsageWindow(label: "5h", usedPercent: 2, windowSeconds: 18_000, resetAt: nil),
                UsageWindow(label: "Weekly", usedPercent: 48, windowSeconds: 604_800, resetAt: nil),
            ],
            costEstimate: nil,
            selectionLabel: "Pinned",
            allowsSingleClick: false
        )
        let rowContainer = MenuRowContainer(row: row, width: 360, isEnabled: true, onSelect: {}, onDoubleClick: {})
        let rowItem = NSMenuItem(title: "gateway-alpha", action: nil, keyEquivalent: "")
        rowItem.view = rowContainer
        menu.addItem(rowItem)

        let providers = NSMenuItem(title: "Providers · Reachable · v8.1.14", action: nil, keyEquivalent: "")
        providers.submenu = NSMenu()
        menu.addItem(providers)

        let taskBoard = NSMenuItem(title: "Task Board…", action: nil, keyEquivalent: "t")
        taskBoard.keyEquivalentModifierMask = [.command]
        menu.addItem(taskBoard)

        menu.update()
        let resolvedWidth = ceil(menu.size.width)
        XCTAssertGreaterThan(resolvedWidth, 360)
        let initialSummaryHeight = summaryView.frame.height
        let initialRowHeight = rowContainer.frame.height
        XCTAssertGreaterThan(initialSummaryHeight, 0)
        XCTAssertGreaterThan(initialRowHeight, 36)

        MenuAccountPresentation.synchronizeCustomViewWidths(in: menu)

        XCTAssertEqual(summaryView.frame.width, resolvedWidth)
        XCTAssertEqual(summaryView.subviews.first?.frame.width, resolvedWidth)
        XCTAssertGreaterThan(summaryView.frame.height, 0)
        XCTAssertEqual(rowContainer.frame.width, resolvedWidth)
        XCTAssertEqual(rowContainer.subviews.first?.frame.width, resolvedWidth)
        XCTAssertGreaterThanOrEqual(rowContainer.frame.height, 36)
        XCTAssertEqual(rowContainer.subviews.first?.frame.height, rowContainer.frame.height)
        menu.update()
        XCTAssertEqual(ceil(menu.size.width), resolvedWidth)

        // Menus with narrow native items, submenus, and shortcuts keep custom views at their initial 360pt width.
        let compactMenu = NSMenu()
        let compactSummary = MenuSummaryView(
            title: "● Ready — idle · 5 served",
            detail: "5/5 accounts available"
        ).makeMenuView(width: 360)
        let compactSummaryItem = NSMenuItem(title: "Summary", action: nil, keyEquivalent: "")
        compactSummaryItem.view = compactSummary
        compactMenu.addItem(compactSummaryItem)
        let compactContainer = MenuRowContainer(row: row, width: 360, isEnabled: true, onSelect: {}, onDoubleClick: {})
        let compactItem = NSMenuItem(title: "gateway-alpha", action: nil, keyEquivalent: "")
        compactItem.view = compactContainer
        compactMenu.addItem(compactItem)
        let compactProviders = NSMenuItem(title: "Providers", action: nil, keyEquivalent: "")
        compactProviders.submenu = NSMenu()
        compactMenu.addItem(compactProviders)
        compactMenu.addItem(NSMenuItem(title: "Refresh Usage", action: nil, keyEquivalent: ""))
        let quit = NSMenuItem(title: "Quit CodexSwap", action: nil, keyEquivalent: "q")
        quit.keyEquivalentModifierMask = [.command]
        compactMenu.addItem(quit)

        let compactSummaryHeight = compactSummary.frame.height
        let compactRowHeight = compactContainer.frame.height
        MenuAccountPresentation.synchronizeCustomViewWidths(in: compactMenu)
        XCTAssertEqual(ceil(compactMenu.size.width), 360)
        XCTAssertEqual(compactSummary.frame.width, 360)
        XCTAssertEqual(compactSummary.subviews.first?.frame.width, 360)
        XCTAssertEqual(compactSummary.frame.height, compactSummaryHeight)
        XCTAssertEqual(compactContainer.frame.width, 360)
        XCTAssertEqual(compactContainer.subviews.first?.frame.width, 360)
        XCTAssertEqual(compactContainer.frame.height, compactRowHeight)

        // Unmanaged GatewayAccountRow stretches both inline on a wider main menu and inside a wide Providers submenu.
        let unmanaged = GatewayAccount(id: "u-1", provider: "codex", email: "unmanaged@example.test", disabled: false)
        let longManaged = GatewayAccount(
            id: "m-1",
            provider: "codex",
            email: "very-long-organization-service-account-identifier@example.test",
            disabled: false,
            success: 1,
            failed: 0,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "codex-long.json",
            authIndex: "idx-long"
        )
        let inlineMenu = NSMenu()
        let wideCaption = NSMenuItem(title: wideTitle, action: nil, keyEquivalent: "")
        wideCaption.isEnabled = false
        inlineMenu.addItem(wideCaption)
        let inlineQuit = NSMenuItem(title: "Quit CodexSwap", action: nil, keyEquivalent: "q")
        inlineQuit.keyEquivalentModifierMask = [.command]
        inlineMenu.addItem(inlineQuit)
        GatewayMenuPresentation(GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: [unmanaged]))
            .append(to: inlineMenu)
        MenuAccountPresentation.synchronizeCustomViewWidths(in: inlineMenu)
        let inlineWidth = ceil(inlineMenu.size.width)
        XCTAssertGreaterThan(inlineWidth, 360)
        let inlineGatewayView = try XCTUnwrap(inlineMenu.items.compactMap(\.view).first)
        XCTAssertEqual(inlineGatewayView.frame.width, inlineWidth)
        XCTAssertEqual(inlineGatewayView.subviews.first?.frame.width, inlineWidth)

        let collapsedAccounts = [unmanaged, longManaged] + (0..<5).map {
            GatewayAccount(id: "extra-\($0)", provider: "antigravity", email: "ag-\($0)@example.test", disabled: false)
        }
        let collapsedSnapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: collapsedAccounts)
        let collapsedModel = GatewayViewModel(runtime: GatewayRuntime(.running, connection: collapsedSnapshot))
        let collapsedMenu = NSMenu()
        GatewayMenuPresentation(collapsedSnapshot, phase: .running)
            .append(to: collapsedMenu, model: collapsedModel)
        MenuAccountPresentation.synchronizeCustomViewWidths(in: collapsedMenu)
        let providersSubmenu = try XCTUnwrap(collapsedMenu.items.first?.submenu)
        let submenuWidth = ceil(providersSubmenu.size.width)
        XCTAssertGreaterThan(submenuWidth, 360)
        let submenuGatewayViews = providersSubmenu.items.compactMap(\.view)
        XCTAssertFalse(submenuGatewayViews.isEmpty)
        for view in submenuGatewayViews {
            XCTAssertEqual(view.frame.width, submenuWidth)
            XCTAssertEqual(view.subviews.first?.frame.width, submenuWidth)
            XCTAssertGreaterThan(view.frame.height, 0)
        }
    }

    func testEmptyUsageCaptionDistinguishesNeedsLoginAndRoutingMode() {
        let gatewayNeedsLogin = MenuAccountRow(
            rank: 1,
            alias: "gateway-expired",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: true,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            selectionLabel: "Pinned",
            allowsSingleClick: false
        )
        XCTAssertEqual(gatewayNeedsLogin.emptyUsageCaption, "Sign-in required · re-authenticate in Providers")

        let legacyNeedsLogin = MenuAccountRow(
            rank: 1,
            alias: "legacy-expired",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: true,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            allowsSingleClick: true
        )
        XCTAssertEqual(legacyNeedsLogin.emptyUsageCaption, "Sign-in required · re-authenticate account")

        let healthyEmpty = MenuAccountRow(
            rank: 1,
            alias: "healthy-empty",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            allowsSingleClick: false
        )
        XCTAssertEqual(healthyEmpty.emptyUsageCaption, "Quota unavailable · refresh usage")

        // Accessibility summary parity & zero duplicate wording across modes.
        XCTAssertTrue(gatewayNeedsLogin.accessibilitySummary.contains("Sign-in required, re-authenticate in Providers"))
        XCTAssertFalse(gatewayNeedsLogin.accessibilitySummary.contains("needs sign-in"))
        XCTAssertFalse(gatewayNeedsLogin.accessibilitySummary.contains("Quota unavailable"))
        XCTAssertEqual(
            gatewayNeedsLogin.accessibilitySummary.components(separatedBy: "Sign-in required").count - 1,
            1
        )

        XCTAssertTrue(legacyNeedsLogin.accessibilitySummary.contains("Sign-in required, re-authenticate account"))
        XCTAssertFalse(legacyNeedsLogin.accessibilitySummary.contains("needs sign-in"))
        XCTAssertFalse(legacyNeedsLogin.accessibilitySummary.contains("Quota unavailable"))
        XCTAssertEqual(
            legacyNeedsLogin.accessibilitySummary.components(separatedBy: "Sign-in required").count - 1,
            1
        )

        XCTAssertTrue(healthyEmpty.accessibilitySummary.contains("Quota unavailable, refresh usage"))
        XCTAssertFalse(healthyEmpty.accessibilitySummary.contains("Sign-in required"))

        // needsLogin with non-empty windows keeps window summaries and mode-specific sign-in copy without "Quota unavailable".
        let needsLoginWithWindows = MenuAccountRow(
            rank: 2,
            alias: "stale-with-windows",
            isActive: false,
            isSticky: false,
            isEnabled: true,
            needsLogin: true,
            isDraining: false,
            cooldownUntil: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 18, windowSeconds: 18_000, resetAt: nil)],
            costEstimate: nil,
            allowsSingleClick: false
        )
        XCTAssertTrue(needsLoginWithWindows.accessibilitySummary.contains("5h 18% used"))
        XCTAssertTrue(needsLoginWithWindows.accessibilitySummary.contains("Sign-in required, re-authenticate in Providers"))
        XCTAssertFalse(needsLoginWithWindows.accessibilitySummary.contains("Quota unavailable"))

        // MenuRowContainer height bounds for wrapped empty-usage / needsLogin rows across widths, plus widening re-measure.
        for width in [CGFloat(340), CGFloat(360), CGFloat(400)] {
            let container = MenuRowContainer(
                row: gatewayNeedsLogin,
                width: width,
                isEnabled: true,
                onSelect: {},
                onDoubleClick: {}
            )
            XCTAssertGreaterThanOrEqual(container.frame.height, 36)
            XCTAssertLessThanOrEqual(container.frame.height, 64, "width \(width) exceeded 64pt")
        }
        let narrowContainer = MenuRowContainer(
            row: gatewayNeedsLogin,
            width: 280,
            isEnabled: true,
            onSelect: {},
            onDoubleClick: {}
        )
        XCTAssertGreaterThanOrEqual(narrowContainer.frame.height, 36)
        XCTAssertLessThanOrEqual(narrowContainer.frame.height, 80, "narrow 280pt row exceeded 80pt")
        let heightAt280 = narrowContainer.frame.height
        narrowContainer.synchronizeToMenuWidth(380)
        XCTAssertEqual(narrowContainer.frame.width, 380)
        XCTAssertGreaterThanOrEqual(narrowContainer.frame.height, 36)
        XCTAssertLessThanOrEqual(narrowContainer.frame.height, min(heightAt280, 64))
    }

    private func invokeAccessibilityCustomAction(_ action: NSAccessibilityCustomAction) -> Bool {
        guard let target = action.target as? NSObject,
              let selector = action.selector,
              let imp = target.method(for: selector) else {
            return false
        }
        typealias ActionIMP = @convention(c) (AnyObject, Selector) -> ObjCBool
        let fn = unsafeBitCast(imp, to: ActionIMP.self)
        return fn(target, selector).boolValue
    }
}
