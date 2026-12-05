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
            disabledReason: CutoverPresentation.switchingLockReason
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
        XCTAssertTrue(lockedPinnedRow.accessibilitySummary.contains(CutoverPresentation.switchingLockReason))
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
            disabledReason: CutoverPresentation.switchingLockReason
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
            disabledReason: CutoverPresentation.switchingLockReason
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

        let caption = NSMenuItem(title: GatewayMenuPresentation.embeddedRosterCaption, action: nil, keyEquivalent: "")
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
        let details = NSMenuItem(title: "Routing & Task Details", action: nil, keyEquivalent: "")
        details.submenu = NSMenu()
        compactMenu.addItem(details)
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
        let wideCaption = NSMenuItem(title: GatewayMenuPresentation.embeddedRosterCaption, action: nil, keyEquivalent: "")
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
        GatewayMenuPresentation(collapsedSnapshot, phase: .running, engine: .gateway)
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
