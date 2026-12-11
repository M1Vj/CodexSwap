import AppKit
import XCTest
@testable import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuGroupedRosterTests: XCTestCase {
    private let primaryID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let reserveID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let emptyID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    private struct ToggleCall<ID: Equatable>: Equatable {
        let id: ID
        let value: Bool
    }

    private func gateway(
        _ key: String,
        isDisabled: Bool = false,
        disabledByGroup: Bool = false,
        canManage: Bool = true,
        isEnabled: Bool = true,
        isSticky: Bool = false,
        providerName: String = "Antigravity"
    ) -> MenuRosterEntry {
        .gateway(memberKey: key, row: MenuGatewayAccountRow(
            rank: 90, memberKey: key, displayIdentity: "\(key)@example.test",
            providerName: providerName, isDisabled: isDisabled, isDisabledByGroup: disabledByGroup,
            canManage: canManage, isEnabled: isEnabled, statusText: "Ready", isCollapsed: true,
            isSticky: isSticky
        ))
    }

    private func sections(reserveCollapsed: Bool = false) -> [MenuRosterGroupSection] {
        [
            MenuRosterGroupSection(groupID: primaryID, name: "Primary", entries: [gateway("alpha"), gateway("beta")]),
            MenuRosterGroupSection(
                groupID: reserveID, name: "Reserve", routingEnabled: false, isCollapsed: reserveCollapsed,
                entries: [gateway("gamma", disabledByGroup: true)]
            ),
            MenuRosterGroupSection(groupID: nil, name: "Ungrouped", entries: [gateway("delta")]),
        ]
    }

    private func antigravityPanel(reserveCollapsed: Bool = false) -> MenuProviderPanelData {
        MenuProviderPanelData(
            tab: MenuProviderTab(providerID: "antigravity", title: "Antigravity", accountCount: 4, activeCount: 3),
            sections: MenuGroupedRosterModel.renumbered(sections(reserveCollapsed: reserveCollapsed))
        )
    }

    private func codexPanel() -> MenuProviderPanelData {
        let row = MenuAccountRow(
            rank: 1, alias: "solo", isActive: true, isSticky: false, isEnabled: true,
            needsLogin: false, isDraining: false, cooldownUntil: nil, windows: [], costEstimate: nil,
            isCollapsed: true
        )
        return MenuProviderPanelData(
            tab: MenuProviderTab(providerID: "codex", title: "Codex", accountCount: 1, activeCount: 1),
            sections: [MenuRosterGroupSection(
                groupID: nil, name: "Ungrouped", entries: [.codex(alias: "solo", row: row)], showHeader: false
            )]
        )
    }

    private func assertSections(
        _ sections: [MenuRosterGroupSection],
        ids: [UUID?],
        members: [[String]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(sections.map(\.groupID), ids, file: file, line: line)
        XCTAssertEqual(sections.map { $0.entries.map(\.memberKey) }, members, file: file, line: line)
        var nextRank = 1
        for (section, keys) in zip(sections, members) {
            let end = nextRank + keys.count
            XCTAssertEqual(section.entries.map(\.rank), Array(nextRank..<end), file: file, line: line)
            XCTAssertEqual(section.rankRange, keys.isEmpty ? nil : nextRank...(end - 1), file: file, line: line)
            nextRank = end
        }
    }

    private func disabledByGroup(_ entry: MenuRosterEntry) throws -> Bool {
        guard case let .gateway(_, row) = entry else {
            throw FixtureError.expectedGatewayRow
        }
        return row.isDisabledByGroup
    }

    private enum FixtureError: Error {
        case expectedGatewayRow
    }

    func testRenumberingFollowsSectionOrderAndClearsStaleEmptyRange() {
        var input = sections(reserveCollapsed: true)
        input.insert(MenuRosterGroupSection(groupID: emptyID, name: "Empty", entries: [], rankRange: 40...42), at: 1)

        let result = MenuGroupedRosterModel.renumbered(input)

        assertSections(result, ids: [primaryID, emptyID, reserveID, nil],
                       members: [["alpha", "beta"], [], ["gamma"], ["delta"]])
        XCTAssertTrue(result[2].isCollapsed)
        XCTAssertEqual(input[0].entries.map(\.rank), [90, 90])
    }

    func testSectionInputsIncludeOnlyRankedMembersInSectionOrder() {
        var input = sections()
        input[0].entries.insert(gateway("external", canManage: false), at: 1)
        input.insert(MenuRosterGroupSection(
            groupID: emptyID, name: "External", entries: [gateway("other", canManage: false)], rankRange: 90...90
        ), at: 1)

        let result = MenuGroupedRosterModel.renumbered(input)

        XCTAssertEqual(MenuGroupedRosterModel.sectionInputs(result), [
            .init(groupID: primaryID, memberKeys: ["alpha", "beta"]),
            .init(groupID: emptyID, memberKeys: []),
            .init(groupID: reserveID, memberKeys: ["gamma"]),
            .init(groupID: nil, memberKeys: ["delta"]),
        ])
        XCTAssertEqual(result[0].rankRange, 1...2)
        XCTAssertNil(result[1].rankRange)
        XCTAssertEqual(result[2].rankRange, 3...3)
        XCTAssertEqual(result[0].entries.map(\.rank), [1, 90, 2])
        XCTAssertNil(MenuGroupedRosterModel.movingEntry(
            in: result, fromSection: 0, fromIndex: 1, toSection: 2, insertionIndex: 0
        ))
    }

    func testMovingNamedGroupToTopRenumbersItsFirstAccountToOne() throws {
        let result = try XCTUnwrap(MenuGroupedRosterModel.movingGroup(in: sections(), from: 1, toNamedPosition: 0))

        assertSections(result, ids: [reserveID, primaryID, nil], members: [["gamma"], ["alpha", "beta"], ["delta"]])
        XCTAssertFalse(result[0].routingEnabled)
    }

    func testMovingEntryWithinAndBetweenNamedGroupsUpdatesRanksAndGroupRouting() throws {
        let within = try XCTUnwrap(MenuGroupedRosterModel.movingEntry(
            in: sections(), fromSection: 0, fromIndex: 0, toSection: 0, insertionIndex: 1
        ))
        assertSections(within, ids: [primaryID, reserveID, nil], members: [["beta", "alpha"], ["gamma"], ["delta"]])

        let intoReserve = try XCTUnwrap(MenuGroupedRosterModel.movingEntry(
            in: within, fromSection: 0, fromIndex: 1, toSection: 1, insertionIndex: 0
        ))
        assertSections(intoReserve, ids: [primaryID, reserveID, nil],
                       members: [["beta"], ["alpha", "gamma"], ["delta"]])
        XCTAssertTrue(try disabledByGroup(intoReserve[1].entries[0]))

        let outOfReserve = try XCTUnwrap(MenuGroupedRosterModel.movingEntry(
            in: intoReserve, fromSection: 1, fromIndex: 0, toSection: 0, insertionIndex: 1
        ))
        assertSections(outOfReserve, ids: [primaryID, reserveID, nil],
                       members: [["beta", "alpha"], ["gamma"], ["delta"]])
        XCTAssertFalse(try disabledByGroup(outOfReserve[0].entries[1]))
    }

    func testMovingEntryIntoAndOutOfUngroupedReranksEmptySections() throws {
        let ungrouped = try XCTUnwrap(MenuGroupedRosterModel.movingEntry(
            in: sections(), fromSection: 1, fromIndex: 0, toSection: 2, insertionIndex: 0
        ))
        assertSections(ungrouped, ids: [primaryID, reserveID, nil], members: [["alpha", "beta"], [], ["gamma", "delta"]])
        XCTAssertFalse(try disabledByGroup(ungrouped[2].entries[0]))

        let regrouped = try XCTUnwrap(MenuGroupedRosterModel.movingEntry(
            in: ungrouped, fromSection: 2, fromIndex: 0, toSection: 1, insertionIndex: 0
        ))
        assertSections(regrouped, ids: [primaryID, reserveID, nil], members: [["alpha", "beta"], ["gamma"], ["delta"]])
        XCTAssertTrue(try disabledByGroup(regrouped[1].entries[0]))
    }

    func testProviderTabCommitsOnMouseUpInsideAndCancelsOnDragOut() throws {
        let tabs = [codexPanel().tab, antigravityPanel().tab]
        let bar = MenuProviderTabBarView(tabs: tabs, selectedProviderID: "codex")
        var selections: [String] = []
        bar.onSelectProvider = { selections.append($0) }
        let codex = try tabPoint(in: bar, provider: "codex")
        let antigravity = try tabPoint(in: bar, provider: "antigravity")

        bar.mouseDown(with: try mouseEvent(.leftMouseDown, in: bar, at: antigravity))
        XCTAssertTrue(bar.isTrackingPointer)
        XCTAssertTrue(selections.isEmpty)
        XCTAssertEqual(bar.selectedProviderID, "codex")
        bar.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: bar, at: codex))
        bar.mouseUp(with: try mouseEvent(.leftMouseUp, in: bar, at: codex))
        XCTAssertFalse(bar.isTrackingPointer)
        XCTAssertTrue(selections.isEmpty)
        XCTAssertEqual(bar.selectedProviderID, "codex")

        try click(bar, at: antigravity)
        XCTAssertEqual(selections, ["antigravity"])
        XCTAssertEqual(bar.selectedProviderID, "antigravity")
    }

    func testTabBarVisibilityAndSwitchingProvidersSwapRowsAndHeight() throws {
        let codex = codexPanel()
        let single = MenuGroupedRosterView(panels: [codex], selectedProviderID: "codex")
        XCTAssertNil(single.tabBarView)
        XCTAssertEqual(single.visibleSlotKeys, ["codex:solo"])

        var selections: [String] = []
        let roster = MenuGroupedRosterView(
            panels: [codex, antigravityPanel()], selectedProviderID: "codex",
            onSelectProvider: { selections.append($0) }
        )
        let bar = try XCTUnwrap(roster.tabBarView)
        XCTAssertEqual(roster.intrinsicContentSize.height, single.intrinsicContentSize.height + bar.frame.height)
        let codexHeight = roster.intrinsicContentSize.height

        try click(bar, at: tabPoint(in: bar, provider: "antigravity"))
        XCTAssertEqual(roster.selectedProviderID, "antigravity")
        XCTAssertEqual(roster.visibleSlotKeys.filter { $0.hasPrefix("gateway:") },
                       ["gateway:alpha", "gateway:beta", "gateway:gamma", "gateway:delta"])
        XCTAssertFalse(roster.visibleSlotKeys.contains("codex:solo"))
        XCTAssertGreaterThan(roster.intrinsicContentSize.height, codexHeight)

        try click(bar, at: tabPoint(in: bar, provider: "codex"))
        XCTAssertEqual(roster.selectedProviderID, "codex")
        XCTAssertEqual(roster.visibleSlotKeys, ["codex:solo"])
        XCTAssertEqual(roster.intrinsicContentSize.height, codexHeight)
        XCTAssertEqual(selections, ["antigravity", "codex"])
    }

    func testProviderTabPressCancelsCodexSingleClickBeforeMouseUp() throws {
        let roster = MenuGroupedRosterView(
            panels: [codexPanel(), antigravityPanel()], selectedProviderID: "codex",
            doubleClickGraceInterval: 0.02,
            onDoubleClickCodex: { _ in XCTFail("A tab press pinned the Codex account") },
            onToggleAccountCollapse: { _, _, _ in XCTFail("The pending Codex click fired") }
        )
        let row = try XCTUnwrap(roster.subviews.first { $0 is MenuRowContainer })
        let bar = try XCTUnwrap(roster.tabBarView)
        let antigravity = try tabPoint(in: bar, provider: "antigravity")
        let codex = try tabPoint(in: bar, provider: "codex")
        var trackingEndCount = 0
        roster.onPointerTrackingEnded = {
            XCTAssertFalse(roster.isTrackingPointer)
            trackingEndCount += 1
        }
        defer { roster.onPointerTrackingEnded = nil }

        try click(roster, at: NSPoint(x: 40, y: row.frame.midY))
        XCTAssertTrue(roster.isTrackingPointer)
        bar.mouseDown(with: try mouseEvent(.leftMouseDown, in: bar, at: antigravity))
        XCTAssertTrue(bar.isTrackingPointer)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(trackingEndCount, 0)

        // Release without selecting a provider, so selection cannot cancel the pending click.
        bar.mouseUp(with: try mouseEvent(.leftMouseUp, in: bar, at: codex))
        XCTAssertEqual(roster.selectedProviderID, "codex")
        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(trackingEndCount, 1)
        XCTAssertEqual(roster.intrinsicContentSize.height, row.frame.maxY)
    }

    func testKeyboardAndVoiceOverTabSwitchesEndTrackingAfterCancellingCodexClick() throws {
        let roster = MenuGroupedRosterView(
            panels: [codexPanel(), antigravityPanel()], selectedProviderID: "codex",
            onDoubleClickCodex: { _ in XCTFail("Changing tabs pinned the Codex account") },
            onToggleAccountCollapse: { _, _, _ in XCTFail("The pending Codex click fired") }
        )
        let bar = try XCTUnwrap(roster.tabBarView)
        var endedOnProvider: [String] = []
        roster.onPointerTrackingEnded = {
            XCTAssertFalse(roster.isTrackingPointer)
            if let providerID = roster.selectedProviderID { endedOnProvider.append(providerID) }
        }
        defer { roster.onPointerTrackingEnded = nil }

        for useVoiceOver in [false, true] {
            let row = try XCTUnwrap(roster.subviews.first { $0 is MenuRowContainer })
            try click(roster, at: NSPoint(x: 40, y: row.frame.midY))
            XCTAssertTrue(roster.isTrackingPointer)
            if useVoiceOver {
                let tabs = try XCTUnwrap(bar.accessibilityChildren() as? [MenuProviderTabAccessibilityElement])
                XCTAssertTrue(tabs[1].accessibilityPerformPress())
            } else {
                roster.keyDown(with: try keyEvent(124))
            }
            XCTAssertEqual(roster.selectedProviderID, "antigravity")
            XCTAssertFalse(roster.isTrackingPointer)
            try click(bar, at: tabPoint(in: bar, provider: "codex"))
        }
        XCTAssertEqual(endedOnProvider, ["antigravity", "codex", "antigravity", "codex"])
    }

    func testGroupHeaderBodyCollapsesAndExpandsInPlace() throws {
        var collapseCalls: [ToggleCall<UUID>] = []
        let roster = MenuGroupedRosterView(
            panels: [antigravityPanel()], selectedProviderID: "antigravity",
            onToggleGroupCollapse: { collapseCalls.append(.init(id: $0, value: $1)) },
            onToggleGroupRouting: { _, _ in XCTFail("Header body click toggled routing") }
        )
        let primary = try header(primaryID, in: roster)
        let alpha = try account("alpha", in: roster)
        let beta = try account("beta", in: roster)
        let expandedHeight = roster.intrinsicContentSize.height
        let removedHeight = alpha.frame.height + beta.frame.height

        try click(roster, at: NSPoint(x: 40, y: primary.frame.midY))
        XCTAssertTrue(primary.row.isCollapsed)
        XCTAssertEqual(roster.currentPanel?.sections.first?.isCollapsed, true)
        XCTAssertTrue(alpha.isHidden)
        XCTAssertTrue(beta.isHidden)
        XCTAssertFalse(roster.visibleSlotKeys.contains("gateway:alpha"))
        XCTAssertEqual(roster.intrinsicContentSize.height, expandedHeight - removedHeight)

        try click(roster, at: NSPoint(x: 40, y: primary.frame.midY))
        XCTAssertFalse(primary.row.isCollapsed)
        XCTAssertFalse(alpha.isHidden)
        XCTAssertFalse(beta.isHidden)
        XCTAssertTrue(try header(primaryID, in: roster) === primary)
        XCTAssertEqual(roster.intrinsicContentSize.height, expandedHeight)
        XCTAssertEqual(collapseCalls, [.init(id: primaryID, value: true), .init(id: primaryID, value: false)])
    }

    func testGroupRoutingPillTogglesRoutingWithoutCollapsingGroup() throws {
        var routingCalls: [ToggleCall<UUID>] = []
        let roster = MenuGroupedRosterView(
            panels: [antigravityPanel()], selectedProviderID: "antigravity",
            onToggleGroupCollapse: { _, _ in XCTFail("Routing pill collapsed the group") },
            onToggleGroupRouting: { routingCalls.append(.init(id: $0, value: $1)) }
        )
        let primary = try header(primaryID, in: roster)
        let height = roster.intrinsicContentSize.height
        let pill = NSPoint(
            x: primary.frame.maxX - MenuGroupHeaderRow.horizontalPadding - MenuGroupHeaderRow.routingToggleHitWidth / 2,
            y: primary.frame.midY
        )

        try click(roster, at: pill)
        XCTAssertFalse(primary.row.routingEnabled)
        XCTAssertFalse(primary.row.isCollapsed)
        XCTAssertTrue(try account("alpha", in: roster).row.isDisabledByGroup)
        XCTAssertEqual(roster.intrinsicContentSize.height, height)
        try click(roster, at: pill)
        XCTAssertTrue(primary.row.routingEnabled)
        XCTAssertFalse(primary.row.isCollapsed)
        XCTAssertFalse(try account("alpha", in: roster).row.isDisabledByGroup)
        XCTAssertEqual(routingCalls, [.init(id: primaryID, value: false), .init(id: primaryID, value: true)])
    }

    func testDraggingGroupHeaderReordersGroupsAndCallsOnlyGroupReorder() throws {
        var providers: [String] = []
        var orders: [[UUID]] = []
        let roster = MenuGroupedRosterView(
            panels: [antigravityPanel()], selectedProviderID: "antigravity",
            onToggleGroupCollapse: { _, _ in XCTFail("Group drag collapsed the group") },
            onReorderGroups: {
                providers.append($0)
                orders.append($1)
            },
            onApplySectionOrder: { _, _ in XCTFail("Group drag applied account section order") }
        )
        let from = NSPoint(x: 40, y: try header(reserveID, in: roster).frame.midY)
        let to = NSPoint(x: 40, y: try header(primaryID, in: roster).frame.midY)

        try drag(roster, from: from, to: to)

        let panel = try XCTUnwrap(roster.currentPanel)
        assertSections(panel.sections, ids: [reserveID, primaryID, nil],
                       members: [["gamma"], ["alpha", "beta"], ["delta"]])
        XCTAssertEqual(try account("gamma", in: roster).row.rank, 1)
        XCTAssertEqual(try header(reserveID, in: roster).row.rankRange, 1...1)
        XCTAssertEqual(roster.visibleSlotKeys.first, panel.sections[0].slotKey)
        XCTAssertEqual(providers, ["antigravity"])
        XCTAssertEqual(orders, [[reserveID, primaryID]])
    }

    func testDraggingAccountsWithinGroupAndOntoCollapsedGroupRenumbersAndAppliesSections() throws {
        var providers: [String] = []
        var orders: [[AccountGroupSectionInput]] = []
        let roster = MenuGroupedRosterView(
            panels: [antigravityPanel(reserveCollapsed: true)], selectedProviderID: "antigravity",
            onToggleGroupCollapse: { _, _ in XCTFail("Account drag expanded the drop target") },
            onReorderGroups: { _, _ in XCTFail("Account drag reordered groups") },
            onApplySectionOrder: {
                providers.append($0)
                orders.append($1)
            }
        )
        let alpha = try account("alpha", in: roster)
        let beta = try account("beta", in: roster)
        let reserve = try header(reserveID, in: roster)
        let ids: [UUID?] = [primaryID, reserveID, nil]

        let afterBetaY = beta.frame.maxY - alpha.frame.height / 2
        try drag(roster, from: NSPoint(x: 40, y: alpha.frame.midY), to: NSPoint(x: 40, y: afterBetaY))
        let within = try XCTUnwrap(roster.currentPanel).sections
        assertSections(within, ids: ids, members: [["beta", "alpha"], ["gamma"], ["delta"]])

        // Drag targets are measured after removing the source row from the layout.
        let compactedHeaderMidY = reserve.frame.midY - beta.frame.height
        try drag(roster, from: NSPoint(x: 40, y: beta.frame.midY), to: NSPoint(x: 40, y: compactedHeaderMidY))
        let across = try XCTUnwrap(roster.currentPanel).sections
        assertSections(across, ids: ids, members: [["alpha"], ["gamma", "beta"], ["delta"]])
        XCTAssertTrue(reserve.row.isCollapsed)
        XCTAssertTrue(beta.isHidden)
        XCTAssertTrue(beta.row.isDisabledByGroup)
        XCTAssertEqual(beta.row.rank, 3)
        XCTAssertEqual(providers, ["antigravity", "antigravity"])
        XCTAssertEqual(orders, [
            [.init(groupID: primaryID, memberKeys: ["beta", "alpha"]),
             .init(groupID: reserveID, memberKeys: ["gamma"]),
             .init(groupID: nil, memberKeys: ["delta"])],
            [.init(groupID: primaryID, memberKeys: ["alpha"]),
             .init(groupID: reserveID, memberKeys: ["gamma", "beta"]),
             .init(groupID: nil, memberKeys: ["delta"])],
        ])
    }

    func testTallExpandedAccountDragTargetsTheFirstCollapsedHeaderUnderThePointer() throws {
        let sections = MenuGroupedRosterModel.renumbered([
            MenuRosterGroupSection(groupID: primaryID, name: "First", isCollapsed: true, entries: []),
            MenuRosterGroupSection(groupID: reserveID, name: "Second", isCollapsed: true, entries: []),
            MenuRosterGroupSection(
                groupID: nil, name: "Ungrouped",
                entries: [gateway("tall").updating(isCollapsed: false)], showHeader: false
            ),
        ])
        var panel = antigravityPanel()
        panel.sections = sections
        var orders: [[AccountGroupSectionInput]] = []
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onApplySectionOrder: { orders.append($1) }
        )
        let first = try header(primaryID, in: roster)
        let second = try header(reserveID, in: roster)
        let tall = try account("tall", in: roster)
        // Keep this regression independent of font-dependent SwiftUI fitting sizes.
        tall.setFrameSize(NSSize(width: tall.frame.width, height: 84))
        XCTAssertFalse(tall.row.isCollapsed)
        XCTAssertGreaterThan(tall.frame.height, 56)
        XCTAssertEqual(first.frame.height, 28)
        XCTAssertEqual(second.frame.height, 28)
        XCTAssertEqual(first.frame.maxY, second.frame.minY)

        try drag(roster, from: NSPoint(x: 40, y: tall.frame.minY + 1), to: NSPoint(x: 40, y: first.frame.midY))

        XCTAssertEqual(orders, [[
            .init(groupID: primaryID, memberKeys: ["tall"]),
            .init(groupID: reserveID, memberKeys: []),
            .init(groupID: nil, memberKeys: []),
        ]])
        XCTAssertTrue(tall.isHidden)
    }

    func testDraggingIntoExpandedGroupClearsSourceGroupRoutingRestriction() throws {
        var orders: [[AccountGroupSectionInput]] = []
        let roster = MenuGroupedRosterView(
            panels: [antigravityPanel()], selectedProviderID: "antigravity",
            onApplySectionOrder: { provider, order in
                XCTAssertEqual(provider, "antigravity")
                orders.append(order)
            }
        )
        let gamma = try account("gamma", in: roster)
        let alpha = try account("alpha", in: roster)
        XCTAssertTrue(gamma.row.isDisabledByGroup)

        try drag(roster, from: NSPoint(x: 40, y: gamma.frame.midY), to: NSPoint(x: 40, y: alpha.frame.midY))

        let sections = try XCTUnwrap(roster.currentPanel).sections
        assertSections(sections, ids: [primaryID, reserveID, nil], members: [["gamma", "alpha", "beta"], [], ["delta"]])
        XCTAssertFalse(gamma.isHidden)
        XCTAssertFalse(gamma.row.isDisabledByGroup)
        XCTAssertEqual(gamma.row.rank, 1)
        XCTAssertEqual(orders, [[
            .init(groupID: primaryID, memberKeys: ["gamma", "alpha", "beta"]),
            .init(groupID: reserveID, memberKeys: []),
            .init(groupID: nil, memberKeys: ["delta"]),
        ]])
    }

    func testDraggingUnmanagedGatewayRowPastThresholdDoesNotStartOrApplyAMove() throws {
        var panel = antigravityPanel(reserveCollapsed: true)
        panel.sections[2].entries.append(gateway("external", canManage: false))
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onApplySectionOrder: { _, _ in XCTFail("Dragging an unmanaged row applied section order") }
        )
        let start = NSPoint(x: 40, y: try account("external", in: roster).frame.midY)
        let end = NSPoint(x: 40, y: try header(reserveID, in: roster).frame.midY)
        XCTAssertGreaterThan(abs(end.y - start.y), 5)
        let originalKeys = roster.visibleSlotKeys
        defer { roster.cancelPendingInteractions() }

        roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: start))
        roster.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: roster, at: end))
        XCTAssertFalse(roster.isDragging)
        roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: end))

        XCTAssertFalse(roster.isDragging)
        XCTAssertEqual(roster.visibleSlotKeys, originalKeys)
        XCTAssertEqual(roster.currentPanel?.sections[2].entries.map(\.memberKey), ["delta", "external"])
    }

    func testPausedGatewayAccountPillResumesRoutingWhileStatusBadgesAreInert() throws {
        var routingCalls: [ToggleCall<String>] = []
        var panel = antigravityPanel()
        panel.sections[0].entries += [
            gateway("paused", isDisabled: true), gateway("unmanaged", canManage: false),
            gateway("unavailable", isEnabled: false),
        ]
        panel.sections = MenuGroupedRosterModel.renumbered(panel.sections)
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onToggleAccountCollapse: { _, key, _ in
                if key == "paused" { XCTFail("The Paused pill collapsed the row") }
            },
            onToggleGatewayAccountDisabled: { routingCalls.append(.init(id: $0, value: $1)) }
        )
        let paused = try account("paused", in: roster)
        let pillX = paused.frame.maxX - MenuGatewayAccountRow.horizontalPadding - MenuGatewayAccountRow.routingToggleHitWidth / 2
        XCTAssertTrue(paused.row.showsClickableRoutingPill)
        try click(roster, at: NSPoint(x: pillX, y: paused.frame.midY))
        XCTAssertFalse(paused.row.isDisabled)
        XCTAssertTrue(paused.row.isCollapsed)
        XCTAssertFalse(paused.row.showsClickableRoutingPill)

        for key in ["gamma", "unmanaged", "unavailable"] {
            let row = try account(key, in: roster)
            XCTAssertFalse(row.row.showsClickableRoutingPill)
            try click(roster, at: NSPoint(x: pillX, y: row.frame.midY))
            XCTAssertFalse(row.row.isDisabled)
        }
        XCTAssertEqual(routingCalls, [.init(id: "paused", value: false)])
    }

    func testGatewayQuotaRowsReflowOnCollapseAndExpandForBothProviders() throws {
        let cases = [
            ("claude", "Claude", ["5h", "Weekly", "Sonnet"]),
            ("antigravity", "Antigravity", ["Gemini Pro", "Gemini Flash", "Claude"]),
        ]
        for (providerID, providerName, labels) in cases {
            let memberKey = "\(providerID)-account"
            let windows = labels.enumerated().map { index, label in
                UsageWindow(label: label, usedPercent: (index + 1) * 25, windowSeconds: 0, resetAt: nil)
            }
            let row = MenuGatewayAccountRow(
                rank: 1, memberKey: memberKey, displayIdentity: "account@example.test",
                providerName: providerName, windows: windows, compactPair: (windows[0], windows[1])
            )
            let panel = MenuProviderPanelData(
                tab: MenuProviderTab(providerID: providerID, title: providerName, accountCount: 1, activeCount: 1),
                sections: [MenuRosterGroupSection(
                    groupID: nil, name: "Ungrouped",
                    entries: [.gateway(memberKey: memberKey, row: row)], showHeader: false
                )]
            )
            var collapseCalls: [ToggleCall<String>] = []
            let roster = MenuGroupedRosterView(
                panels: [panel], selectedProviderID: providerID, width: 280,
                doubleClickGraceInterval: 0.02,
                onToggleAccountCollapse: { provider, key, collapsed in
                    XCTAssertEqual(provider, providerID)
                    collapseCalls.append(.init(id: key, value: collapsed))
                },
                onToggleGatewayAccountDisabled: { _, _ in XCTFail("Clicking the row paused routing") }
            )
            roster.onDoubleClickGateway = { _, _ in XCTFail("A single click pinned an account") }
            let expandedHeight = roster.intrinsicContentSize.height
            let expandedRow = try account(memberKey, in: roster)
            let expandedRowHeight = expandedRow.frame.height
            let formerPillX = expandedRow.frame.maxX - 20

            try click(roster, at: NSPoint(x: formerPillX, y: expandedRow.frame.minY + 10))
            XCTAssertTrue(collapseCalls.isEmpty)
            XCTAssertFalse(expandedRow.row.isCollapsed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let collapsedRow = try account(memberKey, in: roster)
            XCTAssertTrue(collapsedRow.row.isCollapsed)
            XCTAssertEqual(collapsedRow.row.windows, windows)
            XCTAssertEqual(collapsedRow.row.compactPair?.primary, windows[0])
            XCTAssertEqual(collapsedRow.row.compactPair?.secondary, windows[1])
            XCTAssertLessThanOrEqual(collapsedRow.frame.height, 32)
            XCTAssertLessThan(roster.intrinsicContentSize.height, expandedHeight)

            try click(roster, at: NSPoint(x: 40, y: collapsedRow.frame.midY))
            XCTAssertTrue(collapsedRow.row.isCollapsed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let restoredRow = try account(memberKey, in: roster)
            XCTAssertFalse(restoredRow.row.isCollapsed)
            XCTAssertEqual(restoredRow.frame.height, expandedRowHeight)
            XCTAssertEqual(roster.intrinsicContentSize.height, expandedHeight)
            XCTAssertEqual(collapseCalls, [.init(id: memberKey, value: true), .init(id: memberKey, value: false)])
        }
    }

    func testGatewayDoubleClickPinsOnInsideReleaseAndCancelsPendingCollapse() throws {
        for (providerID, providerName) in [("claude", "Claude"), ("antigravity", "Antigravity")] {
            let memberKey = "\(providerID)-account"
            let panel = MenuProviderPanelData(
                tab: MenuProviderTab(providerID: providerID, title: providerName, accountCount: 1, activeCount: 1),
                sections: [MenuRosterGroupSection(
                    groupID: nil, name: "Ungrouped",
                    entries: [gateway(memberKey, providerName: providerName)], showHeader: false
                )]
            )
            var receivedKeys: [String] = []
            let roster = MenuGroupedRosterView(
                panels: [panel], selectedProviderID: providerID, doubleClickGraceInterval: 0.2,
                onToggleAccountCollapse: { _, _, _ in XCTFail("Double-click collapsed the account") },
                onToggleGatewayAccountDisabled: { _, _ in XCTFail("Double-click paused routing") }
            )
            roster.onDoubleClickGateway = { provider, key in
                XCTAssertEqual(provider, providerID)
                receivedKeys.append(key)
            }
            let row = try account(memberKey, in: roster)
            let inside = NSPoint(x: row.frame.maxX - 20, y: row.frame.midY)
            let outside = NSPoint(x: row.frame.maxX + 5, y: row.frame.midY)

            try click(roster, at: inside)
            XCTAssertTrue(roster.isTrackingPointer)
            roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: inside, clickCount: 2))
            XCTAssertTrue(receivedKeys.isEmpty)
            roster.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: roster, at: outside, clickCount: 2))
            roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: outside, clickCount: 2))
            XCTAssertTrue(receivedKeys.isEmpty)
            XCTAssertFalse(roster.isTrackingPointer)

            try click(roster, at: inside)
            roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: inside, clickCount: 2))
            XCTAssertTrue(receivedKeys.isEmpty)
            roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: inside, clickCount: 2))
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            XCTAssertEqual(receivedKeys, [memberKey])
            XCTAssertTrue(row.row.isCollapsed)
            XCTAssertFalse(roster.isTrackingPointer)
        }
    }

    func testGatewayVoiceOverPinAndReleaseBothInvokeProviderCallback() throws {
        for (isSticky, actionName) in [(false, "Pin manual override"), (true, "Release manual override")] {
            var panel = antigravityPanel()
            panel.sections[0].entries[0] = gateway("alpha", isSticky: isSticky)
            let roster = MenuGroupedRosterView(panels: [panel], selectedProviderID: "antigravity")
            var receivedKeys: [String] = []
            roster.onDoubleClickGateway = { provider, key in
                XCTAssertEqual(provider, "antigravity")
                receivedKeys.append(key)
            }
            let row = try account("alpha", in: roster)
            let action = try XCTUnwrap(row.accessibilityCustomActions()?.first { $0.name == actionName })
            let selector = try XCTUnwrap(action.selector)
            let target = try XCTUnwrap(action.target as? NSObject)
            let implementation = try XCTUnwrap(target.method(for: selector))
            typealias Action = @convention(c) (AnyObject, Selector) -> ObjCBool
            XCTAssertTrue(unsafeBitCast(implementation, to: Action.self)(target, selector).boolValue)
            XCTAssertEqual(receivedKeys, ["alpha"])
        }
    }

    func testEscapeAndMenuCloseCancelArmedGatewayPinAndPendingCollapse() throws {
        let cancellations: [(String, (MenuGroupedRosterView) throws -> Void)] = [
            ("Escape", { roster in roster.keyDown(with: try self.keyEvent(53, characters: "\u{1b}")) }),
            ("menu close", { roster in roster.viewDidMoveToWindow() }),
            ("cancel", { roster in roster.cancelPendingInteractions() }),
        ]
        for (label, cancel) in cancellations {
            let roster = MenuGroupedRosterView(
                panels: [antigravityPanel()], selectedProviderID: "antigravity", doubleClickGraceInterval: 0.2,
                onToggleAccountCollapse: { _, _, _ in XCTFail("\(label) let a pending gateway collapse fire") },
                onToggleGatewayAccountDisabled: { _, _ in XCTFail("\(label) toggled gateway routing") }
            )
            roster.onDoubleClickGateway = { _, _ in XCTFail("\(label) let an armed gateway pin fire") }
            let row = try account("alpha", in: roster)
            XCTAssertTrue(row.row.allowsPinning, label)
            let inside = NSPoint(x: 40, y: row.frame.minY + 8)

            try click(roster, at: inside)
            XCTAssertTrue(roster.isTrackingPointer, "\(label): single click should await the double-click window")
            try cancel(roster)
            XCTAssertFalse(roster.isTrackingPointer, label)

            try click(roster, at: inside)
            roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: inside, clickCount: 2))
            XCTAssertTrue(roster.isTrackingPointer, "\(label): second click should arm the pin press")
            try cancel(roster)
            XCTAssertFalse(roster.isTrackingPointer, label)
            roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: inside, clickCount: 2))

            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            XCTAssertTrue(row.row.isCollapsed, label)
            XCTAssertFalse(roster.isTrackingPointer, label)
        }
    }

    func testPausedGroupOffAndUnmanagedGatewayRowsCollapseImmediatelyAndKeepAQuickSecondClick() throws {
        var panel = antigravityPanel()
        panel.sections[0].entries += [gateway("paused", isDisabled: true), gateway("unmanaged", canManage: false)]
        panel.sections = MenuGroupedRosterModel.renumbered(panel.sections)
        var collapseCalls: [ToggleCall<String>] = []
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity", doubleClickGraceInterval: 0.2,
            onToggleAccountCollapse: { _, key, collapsed in collapseCalls.append(.init(id: key, value: collapsed)) },
            onToggleGatewayAccountDisabled: { _, _ in XCTFail("Clicking the row body toggled routing") }
        )
        roster.onDoubleClickGateway = { _, _ in XCTFail("An unpinnable gateway row armed a pin") }

        for key in ["paused", "gamma", "unmanaged"] {
            let container = try account(key, in: roster)
            XCTAssertFalse(container.row.allowsPinning, key)
            XCTAssertTrue(container.row.isCollapsed, key)
            let body = NSPoint(x: 40, y: container.frame.minY + 8)

            try click(roster, at: body)
            XCTAssertFalse(roster.isTrackingPointer, "\(key) waited for a double-click it can never use")
            XCTAssertEqual(collapseCalls.last, ToggleCall(id: key, value: false), key)
            XCTAssertFalse(try account(key, in: roster).row.isCollapsed, key)

            roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: body, clickCount: 2))
            roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: body, clickCount: 2))
            XCTAssertEqual(collapseCalls.last, ToggleCall(id: key, value: true), "\(key) swallowed the quick second click")
            XCTAssertTrue(try account(key, in: roster).row.isCollapsed, key)
            XCTAssertFalse(roster.isTrackingPointer, key)
        }
        XCTAssertEqual(collapseCalls.count, 6)
    }

    func testGatewayPinAndActiveStateSurviveInPlaceRowUpdatesOnTheSameContainer() throws {
        var panel = antigravityPanel()
        panel.sections[0].entries[0] = .gateway(memberKey: "alpha", row: MenuGatewayAccountRow(
            rank: 1, memberKey: "alpha", displayIdentity: "alpha@example.test", providerName: "Antigravity",
            statusText: "Ready", isCollapsed: true, isActive: true, isSticky: true, selectionLabel: "Pinned"
        ))
        panel.sections = MenuGroupedRosterModel.renumbered(panel.sections)
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity", onToggleAccountCollapse: { _, _, _ in }
        )
        let original = try account("alpha", in: roster)
        XCTAssertTrue(original.row.isActive)
        XCTAssertTrue(original.row.isSticky)

        try click(roster, at: NSPoint(x: 40, y: original.frame.minY + 8))
        let expanded = try account("alpha", in: roster)
        XCTAssertTrue(expanded === original, "A collapse toggle rebuilt the gateway row container")
        XCTAssertFalse(expanded.row.isCollapsed)
        XCTAssertTrue(expanded.row.isActive)
        XCTAssertTrue(expanded.row.isSticky)
        XCTAssertEqual(expanded.row.selectionLabel, "Pinned")
        XCTAssertEqual(expanded.toolTip, expanded.row.tooltipSummary)
        XCTAssertEqual(expanded.accessibilityLabel(), expanded.row.accessibilitySummary)

        let entry = try XCTUnwrap(roster.currentPanel?.sections[0].entries[0])
        for (active, sticky) in [(false, true), (true, false), (false, false), (true, true)] {
            guard case let .gateway(_, updated) = entry.updating(isActive: active, isSticky: sticky) else {
                throw FixtureError.expectedGatewayRow
            }
            XCTAssertEqual(updated.isActive, active)
            XCTAssertEqual(updated.isSticky, sticky)
            XCTAssertEqual(updated.rank, expanded.row.rank)
            XCTAssertFalse(updated.isCollapsed)
            expanded.updateRow(updated, width: expanded.frame.width)
            XCTAssertTrue(try account("alpha", in: roster) === expanded)
            XCTAssertEqual(expanded.toolTip, updated.tooltipSummary)
            XCTAssertEqual(expanded.accessibilityLabel(), updated.accessibilitySummary)
            XCTAssertEqual(expanded.accessibilityLabel()?.contains("Unpinned"), !active && !sticky)
        }
    }

    func testKeyboardRoutingShortcutsToggleOnlyEligibleFocusedSlots() throws {
        var groupCalls: [ToggleCall<UUID>] = []
        var accountCalls: [ToggleCall<String>] = []
        var panel = antigravityPanel()
        panel.sections[0].entries.append(gateway("unmanaged", canManage: false))
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onToggleAccountCollapse: { _, _, _ in XCTFail("Routing shortcut collapsed an account") },
            onToggleGroupCollapse: { _, _ in XCTFail("Routing shortcut collapsed a group") },
            onToggleGroupRouting: { groupCalls.append(.init(id: $0, value: $1)) },
            onToggleGatewayAccountDisabled: { accountCalls.append(.init(id: $0, value: $1)) }
        )
        let down = try keyEvent(125)
        let shiftReturn = try keyEvent(36, modifiers: .shift, characters: "\r")
        let optionSpace = try keyEvent(49, modifiers: .option, characters: " ")

        roster.keyDown(with: down)
        XCTAssertEqual(roster.focusedKey, panel.sections[0].slotKey)
        roster.keyDown(with: shiftReturn)
        XCTAssertFalse(try header(primaryID, in: roster).row.routingEnabled)
        roster.keyDown(with: optionSpace)
        XCTAssertTrue(try header(primaryID, in: roster).row.routingEnabled)

        roster.keyDown(with: down)
        XCTAssertEqual(roster.focusedKey, "gateway:alpha")
        roster.keyDown(with: optionSpace)
        XCTAssertTrue(try account("alpha", in: roster).row.isDisabled)
        roster.keyDown(with: shiftReturn)
        XCTAssertFalse(try account("alpha", in: roster).row.isDisabled)

        roster.keyDown(with: down)
        roster.keyDown(with: down)
        XCTAssertEqual(roster.focusedKey, "gateway:unmanaged")
        roster.keyDown(with: shiftReturn)
        roster.keyDown(with: optionSpace)
        roster.keyDown(with: down)
        roster.keyDown(with: down)
        XCTAssertEqual(roster.focusedKey, "gateway:gamma")
        roster.keyDown(with: shiftReturn)
        roster.keyDown(with: optionSpace)

        XCTAssertEqual(groupCalls, [.init(id: primaryID, value: false), .init(id: primaryID, value: true)])
        XCTAssertEqual(accountCalls, [.init(id: "alpha", value: true), .init(id: "alpha", value: false)])
    }

    func testOptionArrowDoesNotMoveFocusedUnmanagedGatewayRow() throws {
        var panel = antigravityPanel()
        panel.sections[0].entries.insert(gateway("external", canManage: false), at: 1)
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onApplySectionOrder: { _, _ in XCTFail("Moving an unmanaged row applied section order") }
        )
        let down = try keyEvent(125)
        for _ in 0..<3 { roster.keyDown(with: down) }
        XCTAssertEqual(roster.focusedKey, "gateway:external")

        for code: UInt16 in [126, 125] {
            roster.keyDown(with: try keyEvent(code, modifiers: .option))
            XCTAssertEqual(roster.focusedKey, "gateway:external")
            XCTAssertEqual(roster.currentPanel?.sections[0].entries.map(\.memberKey), ["alpha", "external", "beta"])
        }
    }

    func testMoveActionsAndKeyboardReorderUseRankedGatewayNeighbors() throws {
        var panel = antigravityPanel()
        panel.sections = MenuGroupedRosterModel.renumbered([
            MenuRosterGroupSection(groupID: nil, name: "Ungrouped", entries: [
                gateway("first", canManage: false), gateway("alpha"), gateway("external", canManage: false),
                gateway("beta"), gateway("last", canManage: false),
            ], showHeader: false),
        ])
        var orders: [[AccountGroupSectionInput]] = []
        let roster = MenuGroupedRosterView(
            panels: [panel], selectedProviderID: "antigravity",
            onApplySectionOrder: { orders.append($1) }
        )

        for key in ["first", "external", "last"] {
            XCTAssertEqual(try account(key, in: roster).accessibilityCustomActions()?.map(\.name), ["Expand account details"])
        }
        XCTAssertEqual(try account("alpha", in: roster).accessibilityCustomActions()?.map(\.name),
                       ["Expand account details", "Move down in ranking"])
        XCTAssertEqual(try account("beta", in: roster).accessibilityCustomActions()?.map(\.name),
                       ["Expand account details", "Move up in ranking"])

        let down = try keyEvent(125)
        roster.keyDown(with: down)
        roster.keyDown(with: down)
        XCTAssertEqual(roster.focusedKey, "gateway:alpha")
        roster.keyDown(with: try keyEvent(126, modifiers: .option))
        XCTAssertTrue(orders.isEmpty)
        roster.keyDown(with: try keyEvent(125, modifiers: .option))
        XCTAssertEqual(try account("alpha", in: roster).row.rank, 2)
        roster.keyDown(with: try keyEvent(126, modifiers: .option))
        XCTAssertEqual(try account("alpha", in: roster).row.rank, 1)
        XCTAssertEqual(orders, [
            [.init(groupID: nil, memberKeys: ["beta", "alpha"])],
            [.init(groupID: nil, memberKeys: ["alpha", "beta"])],
        ])
    }

    func testUnmanagedGatewayRowsOmitRanksAndShowUnmanagedEvenWhenGroupRoutingIsOff() throws {
        var panel = antigravityPanel()
        panel.sections[0].entries.insert(gateway("external", disabledByGroup: true, canManage: false), at: 1)
        panel.sections = MenuGroupedRosterModel.renumbered(panel.sections)
        let roster = MenuGroupedRosterView(panels: [panel], selectedProviderID: "antigravity")
        let external = try account("external", in: roster).row

        XCTAssertNil(external.rankLabel)
        XCTAssertEqual(external.routingPillLabel, "Unmanaged")
        XCTAssertEqual(external.routingHelp, "Managed outside CodexSwap")
        XCTAssertFalse(external.tooltipSummary.contains("#"))
        XCTAssertTrue(external.tooltipSummary.contains("Managed outside CodexSwap"))
        XCTAssertFalse(external.accessibilitySummary.contains("Rank"))
        XCTAssertTrue(external.accessibilitySummary.contains("Managed outside CodexSwap"))
        XCTAssertEqual(try account("alpha", in: roster).row.rankLabel, "#1")
        XCTAssertEqual(try account("beta", in: roster).row.rankLabel, "#2")
        XCTAssertEqual(try header(primaryID, in: roster).row.rankRange, 1...2)
    }

    func testSplitVisibleAndPausedGatewayAccountsKeepsDisabledGroupMembersInRoster() {
        let active = GatewayAccount(
            id: "antigravity-active.json", provider: "antigravity", email: "active@example.com",
            disabled: false, success: nil, failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "antigravity-active.json", authIndex: nil
        )
        let pausedInDisabledGroup = GatewayAccount(
            id: "antigravity-group-off.json", provider: "antigravity", email: "groupoff@example.com",
            disabled: true, success: nil, failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "antigravity-group-off.json", authIndex: nil
        )
        let individuallyPaused = GatewayAccount(
            id: "antigravity-paused.json", provider: "antigravity", email: "paused@example.com",
            disabled: true, success: nil, failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "antigravity-paused.json", authIndex: nil
        )
        let split = GatewayMenuPresentation.splitVisibleAndPausedGatewayAccounts(
            [active, pausedInDisabledGroup, individuallyPaused],
            isMemberInDisabledGroup: { $0 == "antigravity-group-off.json" }
        )
        XCTAssertEqual(split.visible.map(\.stableGroupKey), ["antigravity-active.json", "antigravity-group-off.json"])
        XCTAssertEqual(split.paused.map(\.stableGroupKey), ["antigravity-paused.json"])
    }

    func testMergeVisibleUngroupedOrderPreservesHiddenPausedAccountPositions() {
        // Reordering visible accounts C above B must leave hidden Paused A at index 0.
        let reordered = GatewayMenuPresentation.mergeVisibleUngroupedOrder(
            currentUngrouped: ["paused-a", "b", "c"],
            visibleUngrouped: ["c", "b"]
        )
        XCTAssertEqual(reordered, ["paused-a", "c", "b"])

        // Dragging a previously grouped account to the top of Ungrouped keeps it at rank 1
        // so hidden paused-a stays at rank 2 instead of shifting up to rank 1.
        let ungroupedAtTop = GatewayMenuPresentation.mergeVisibleUngroupedOrder(
            currentUngrouped: ["paused-a", "b", "paused-d", "c"],
            visibleUngrouped: ["from-group", "c", "b"]
        )
        XCTAssertEqual(ungroupedAtTop, ["from-group", "paused-a", "c", "paused-d", "b"])

        // Dragging a previously grouped account between B and C preserves paused-a at the top.
        let ungroupedMiddle = GatewayMenuPresentation.mergeVisibleUngroupedOrder(
            currentUngrouped: ["paused-a", "b", "c"],
            visibleUngrouped: ["b", "from-group", "c"]
        )
        XCTAssertEqual(ungroupedMiddle, ["paused-a", "b", "from-group", "c"])
    }

    func testPausedGatewayAccountRowFormatsClaudeWindowsObservedCountsAndUnmanagedState() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let claude = GatewayAccount(
            id: "claude-work.json",
            provider: "claude",
            email: "work@example.com",
            disabled: true,
            success: 4,
            failed: 0,
            recentRequests: [],
            quota: GatewayQuota(observedAt: now, usedPercentByWindow: ["5h": 30, "7d": 60]),
            modelQuotas: [:],
            credentialName: "claude-work.json",
            authIndex: nil,
            planType: "pro"
        )
        let antigravity = GatewayAccount(
            id: "antigravity-paused.json",
            provider: "antigravity",
            email: "ag@example.com",
            disabled: true,
            success: 12,
            failed: 1,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "antigravity-paused.json",
            authIndex: nil
        )
        let unmanaged = GatewayAccount(
            id: "antigravity-ext.json",
            provider: "antigravity",
            email: "ext@example.com",
            disabled: true
        )

        let claudeRow = GatewayMenuPresentation.pausedGatewayAccountRow(
            account: claude, among: [claude], isEnabled: true, disabledReason: nil, now: now
        )
        XCTAssertEqual(claudeRow.windows.map(\.label), ["5h", "Weekly"])
        XCTAssertEqual(claudeRow.resolvedActionLabel, "Enable")
        XCTAssertTrue(claudeRow.isEnabled)
        XCTAssertEqual(claudeRow.planLabel, "Pro")

        let agRow = GatewayMenuPresentation.pausedGatewayAccountRow(
            account: antigravity, among: [antigravity, unmanaged], isEnabled: true, disabledReason: nil, now: now
        )
        XCTAssertTrue(agRow.windows.isEmpty)
        XCTAssertTrue(agRow.emptyUsageCaption.contains("12 ok"))
        XCTAssertTrue(agRow.emptyUsageCaption.contains("1 failed"))
        XCTAssertEqual(agRow.resolvedActionLabel, "Enable")

        let unmanagedRow = GatewayMenuPresentation.pausedGatewayAccountRow(
            account: unmanaged, among: [antigravity, unmanaged], isEnabled: true, disabledReason: nil, now: now
        )
        XCTAssertFalse(unmanagedRow.isEnabled)
        XCTAssertEqual(unmanagedRow.resolvedActionLabel, "Unmanaged")
        XCTAssertTrue(unmanagedRow.emptyUsageCaption.contains("Managed externally"))
        XCTAssertTrue(unmanagedRow.tooltipSummary.contains("Managed externally"))
    }

    func testPausedAccountsMenuControllerSwitchesLiveAcrossProviderTabsAndHidesWhenEmpty() throws {
        let emptyMenu = NSMenu()
        let emptyController = MenuPausedAccountsMenuController()
        XCTAssertNil(emptyController.configure(
            entriesByProvider: ["codex": [], "antigravity": []],
            selectedProviderID: "codex",
            in: emptyMenu,
            delegate: nil
        ))
        XCTAssertTrue(emptyMenu.items.isEmpty)

        var enabled: [String] = []
        let makeEntry: (String) -> MenuPausedSubmenuEntry = { alias in
            MenuPausedSubmenuEntry(
                menuTitle: "Enable Routing — \(alias)",
                row: MenuPausedAccountRow(
                    alias: alias, planLabel: nil, isEnabled: true, needsLogin: false,
                    cooldownUntil: nil, windows: []
                ),
                onEnable: { enabled.append(alias) }
            )
        }
        let menu = NSMenu()
        let controller = MenuPausedAccountsMenuController()
        let item = try XCTUnwrap(controller.configure(
            entriesByProvider: [
                "codex": [makeEntry("codex-a"), makeEntry("codex-b")],
                "antigravity": [],
                "claude": [makeEntry("claude-a")],
            ],
            selectedProviderID: "codex",
            in: menu,
            delegate: nil
        ))

        XCTAssertFalse(item.isHidden)
        XCTAssertEqual(item.title, "Paused Accounts (2)")
        XCTAssertEqual(item.submenu?.items.map(\.title), ["Enable Routing — codex-a", "Enable Routing — codex-b"])

        controller.update(forProviderID: "antigravity", in: menu, delegate: nil)
        XCTAssertTrue(item.isHidden)
        XCTAssertNil(item.submenu)

        controller.update(forProviderID: "claude", in: menu, delegate: nil)
        XCTAssertFalse(item.isHidden)
        XCTAssertEqual(item.title, "Paused Accounts (1)")
        XCTAssertEqual(item.submenu?.items.map(\.title), ["Enable Routing — claude-a"])

        let claudeContainer = try XCTUnwrap(item.submenu?.items.first?.view as? MenuPausedAccountRowContainer)
        XCTAssertTrue(claudeContainer.accessibilityPerformPress())
        XCTAssertEqual(enabled, ["claude-a"])
    }

    func testLiveMenuUpdatesPausedAccountsItemWhenSwitchingProviderTabs() {
        let menu = NSMenu()
        let controller = MenuPausedAccountsMenuController()
        let codex = codexPanel()
        let antigravity = antigravityPanel()
        let claude = MenuProviderPanelData(
            tab: MenuProviderTab(providerID: "claude", title: "Claude", accountCount: 1, activeCount: 0),
            caption: nil,
            isEnabled: true,
            allowsReorder: false,
            disabledReason: nil,
            sections: [],
            emptyMessage: "All Claude accounts are paused — open Paused Accounts below."
        )
        let roster = MenuGroupedRosterView(
            panels: [codex, antigravity, claude],
            selectedProviderID: "codex",
            onSelectProvider: { providerID in
                controller.update(forProviderID: providerID, in: menu, delegate: nil)
            }
        )
        let rosterItem = NSMenuItem(
            title: "Accounts",
            action: #selector(MenuGroupedRosterView.selectFromMenu(_:)),
            keyEquivalent: ""
        )
        rosterItem.target = roster
        rosterItem.view = roster
        menu.addItem(rosterItem)

        let pausedItem = controller.configure(
            entriesByProvider: [
                "codex": [
                    MenuPausedSubmenuEntry(
                        menuTitle: "Enable Routing — paused-codex",
                        row: MenuPausedAccountRow(
                            alias: "paused-codex", planLabel: "Plus", isEnabled: true, needsLogin: false,
                            cooldownUntil: nil, windows: []
                        ),
                        onEnable: {}
                    ),
                ],
                "antigravity": [],
                "claude": [
                    MenuPausedSubmenuEntry(
                        menuTitle: "Enable Routing — paused-claude",
                        row: MenuPausedAccountRow(
                            alias: "paused-claude", planLabel: "Pro", isEnabled: true, needsLogin: false,
                            cooldownUntil: nil, windows: []
                        ),
                        onEnable: {}
                    ),
                ],
            ],
            selectedProviderID: "codex",
            in: menu,
            delegate: nil
        )
        var verifiedAllTabs = false
        let delegate = MenuAccountRosterDragTests.LiveMenuDelegate { tracking in
            do {
                let item = try XCTUnwrap(pausedItem)
                let initialWindow = try XCTUnwrap(roster.window)
                let initialChromeHeight = initialWindow.frame.height - roster.intrinsicContentSize.height
                XCTAssertFalse(item.isHidden)
                XCTAssertEqual(item.title, "Paused Accounts (1)")
                XCTAssertEqual(item.submenu?.items.map(\.title), ["Enable Routing — paused-codex"])

                let bar = try XCTUnwrap(roster.tabBarView)
                try self.click(bar, at: try self.tabPoint(in: bar, provider: "antigravity"))
                tracking.after {
                    XCTAssertFalse(tracking.didClose)
                    XCTAssertTrue(item.isHidden)
                    XCTAssertNil(item.submenu)
                    do {
                        let hiddenWindow = try XCTUnwrap(roster.window)
                        let hiddenChromeHeight = hiddenWindow.frame.height - roster.intrinsicContentSize.height
                        XCTAssertLessThan(hiddenChromeHeight, initialChromeHeight - 10)
                        try self.click(bar, at: try self.tabPoint(in: bar, provider: "claude"))
                        tracking.after {
                            XCTAssertFalse(tracking.didClose)
                            XCTAssertFalse(item.isHidden)
                            XCTAssertEqual(item.title, "Paused Accounts (1)")
                            XCTAssertEqual(item.submenu?.items.map(\.title), ["Enable Routing — paused-claude"])
                            if let restoredWindow = roster.window {
                                let restoredChromeHeight = restoredWindow.frame.height - roster.intrinsicContentSize.height
                                XCTAssertEqual(restoredChromeHeight, initialChromeHeight, accuracy: 2)
                            } else {
                                XCTFail("Expected live menu window on Claude tab")
                            }
                            verifiedAllTabs = true
                            menu.cancelTrackingWithoutAnimation()
                        }
                    } catch {
                        XCTFail("Failed switching to Claude tab: \(error)")
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            } catch {
                XCTFail("Live tab-dependent paused accounts check failed: \(error)")
                menu.cancelTrackingWithoutAnimation()
            }
        }
        delegate.popUp(menu)
        XCTAssertTrue(verifiedAllTabs)
    }

    func testLiveMenuResizesForGroupCollapseExpansionAndTabSwitchWithoutClosing() {
        var collapses: [ToggleCall<UUID>] = []
        var selections: [String] = []
        let codex = codexPanel()
        let antigravity = antigravityPanel()
        let roster = MenuGroupedRosterView(
            panels: [codex, antigravity], selectedProviderID: "antigravity",
            onSelectProvider: { selections.append($0) },
            onToggleGroupCollapse: { collapses.append(.init(id: $0, value: $1)) }
        )
        let menu = NSMenu()
        let item = NSMenuItem(
            title: "Accounts", action: #selector(MenuGroupedRosterView.selectFromMenu(_:)), keyEquivalent: ""
        )
        item.target = roster
        item.view = roster
        menu.addItem(item)
        menu.addItem(NSMenuItem(title: "Sibling", action: nil, keyEquivalent: ""))
        var checkedSwitch = false

        let delegate = MenuAccountRosterDragTests.LiveMenuDelegate { tracking in
            guard let window = roster.window else {
                XCTFail("The open menu has no window")
                menu.cancelTrackingWithoutAnimation()
                return
            }
            let initialMenuHeight = window.frame.height
            let initialRosterHeight = roster.intrinsicContentSize.height

            @MainActor
            func afterResize(to height: CGFloat, _ next: @escaping @MainActor () throws -> Void) {
                tracking.after {
                    XCTAssertFalse(tracking.didClose)
                    do {
                        let menuWindow = try XCTUnwrap(roster.window)
                        XCTAssertEqual(menuWindow.frame.height, height, accuracy: 1)
                        try next()
                    } catch {
                        XCTFail("Could not interact with the live menu: \(error)")
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            }

            do {
                let primary = try self.header(self.primaryID, in: roster)
                let headerPoint = NSPoint(x: 40, y: primary.frame.midY)
                let reduction = try self.account("alpha", in: roster).frame.height
                    + self.account("beta", in: roster).frame.height
                let bar = try XCTUnwrap(roster.tabBarView)
                let codexHeight = MenuGroupedRosterView(
                    panels: [codex, antigravity], selectedProviderID: "codex", width: roster.frame.width
                ).intrinsicContentSize.height

                try self.click(roster, at: headerPoint)
                afterResize(to: initialMenuHeight - reduction) {
                    XCTAssertTrue(primary.row.isCollapsed)
                    try self.click(roster, at: headerPoint)
                    afterResize(to: initialMenuHeight) {
                        XCTAssertFalse(primary.row.isCollapsed)
                        try self.click(bar, at: self.tabPoint(in: bar, provider: "codex"))
                        afterResize(to: initialMenuHeight - initialRosterHeight + codexHeight) {
                            XCTAssertEqual(roster.selectedProviderID, "codex")
                            XCTAssertEqual(roster.visibleSlotKeys, ["codex:solo"])
                            XCTAssertEqual(roster.intrinsicContentSize.height, codexHeight)
                            checkedSwitch = true
                            menu.cancelTrackingWithoutAnimation()
                        }
                    }
                }
            } catch {
                XCTFail("Could not prepare live menu interactions: \(error)")
                menu.cancelTrackingWithoutAnimation()
            }
        }
        delegate.popUp(menu) {
            if let window = roster.window,
               let release = try? self.mouseEvent(.leftMouseUp, in: roster, at: .zero) {
                window.postEvent(release, atStart: true)
            }
            roster.cancelPendingInteractions()
        }
        XCTAssertTrue(checkedSwitch)
        XCTAssertEqual(collapses, [.init(id: primaryID, value: true), .init(id: primaryID, value: false)])
        XCTAssertEqual(selections, ["codex"])
    }

    private func header(_ id: UUID, in roster: MenuGroupedRosterView) throws -> MenuGroupHeaderContainer {
        try XCTUnwrap(roster.subviews.compactMap { $0 as? MenuGroupHeaderContainer }.first { $0.row.groupID == id })
    }

    private func account(_ key: String, in roster: MenuGroupedRosterView) throws -> MenuGatewayRowContainer {
        try XCTUnwrap(roster.subviews.compactMap { $0 as? MenuGatewayRowContainer }.first { $0.row.memberKey == key })
    }

    private func tabPoint(in bar: MenuProviderTabBarView, provider: String) throws -> NSPoint {
        let index = try XCTUnwrap(bar.tabs.firstIndex { $0.providerID == provider })
        let frame = bar.segmentFrames[index]
        return NSPoint(x: frame.midX, y: frame.midY)
    }

    private func mouseEvent(
        _ type: NSEvent.EventType, in view: NSView, at point: NSPoint, clickCount: Int = 1
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 1, clickCount: clickCount, pressure: 0
        ))
    }

    private func keyEvent(_ code: UInt16, modifiers: NSEvent.ModifierFlags = [], characters: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        ))
    }

    private func click(_ view: NSView, at point: NSPoint) throws {
        let down = try mouseEvent(.leftMouseDown, in: view, at: point)
        let up = try mouseEvent(.leftMouseUp, in: view, at: point)
        if let window = view.window {
            window.postEvent(up, atStart: true)
            view.mouseDown(with: down)
        } else {
            view.mouseDown(with: down)
            view.mouseUp(with: up)
        }
    }

    private func drag(_ roster: MenuGroupedRosterView, from start: NSPoint, to end: NSPoint) throws {
        roster.mouseDown(with: try mouseEvent(.leftMouseDown, in: roster, at: start))
        let smallMove = NSPoint(x: start.x, y: start.y + 1)
        roster.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: roster, at: smallMove))
        XCTAssertFalse(roster.isDragging)
        roster.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: roster, at: end))
        XCTAssertTrue(roster.isDragging)
        roster.mouseUp(with: try mouseEvent(.leftMouseUp, in: roster, at: end))
        XCTAssertFalse(roster.isDragging)
    }
}
