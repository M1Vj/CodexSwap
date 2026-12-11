import AppKit
import XCTest
@testable import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuAccountRosterDragTests: XCTestCase {
    private struct CollapseCall: Equatable {
        let alias: String
        let collapsed: Bool
    }

    @MainActor
    final class LiveMenuDelegate: NSObject, NSMenuDelegate {
        private let onOpen: @MainActor (LiveMenuDelegate) -> Void
        private let onClose: @MainActor () -> Void
        private var timers: [Timer] = []
        private(set) var didClose = false

        init(
            onOpen: @escaping @MainActor (LiveMenuDelegate) -> Void,
            onClose: @escaping @MainActor () -> Void = {}
        ) {
            self.onOpen = onOpen
            self.onClose = onClose
        }

        func after(_ delay: TimeInterval = 0.08, _ action: @escaping @MainActor () -> Void) {
            let timer = Timer(timeInterval: delay, repeats: false) { _ in
                MainActor.assumeIsolated { action() }
            }
            timers.append(timer)
            // NSMenu and the roster's mouse-down handler both run nested event loops.
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .eventTracking)
        }

        func menuWillOpen(_ menu: NSMenu) {
            after { self.onOpen(self) }
        }

        func menuDidClose(_ menu: NSMenu) {
            didClose = true
            onClose()
        }

        func popUp(_ menu: NSMenu, onTimeout: @escaping @MainActor () -> Void = {}) {
            _ = NSApplication.shared
            menu.delegate = self
            defer {
                timers.forEach { $0.invalidate() }
                timers.removeAll()
                menu.delegate = nil
            }
            after(2) {
                XCTFail("The live menu did not finish tracking")
                onTimeout()
                menu.cancelTrackingWithoutAnimation()
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 500), in: nil)
            XCTAssertTrue(didClose)
        }
    }

    private func makeRow(
        rank: Int,
        alias: String,
        isActive: Bool = false,
        isSticky: Bool = false,
        isEnabled: Bool = true,
        allowsSingleClick: Bool = false,
        showDragHandle: Bool = true,
        windows: [UsageWindow] = [],
        allowsClickToCollapse: Bool = false
    ) -> MenuAccountRow {
        MenuAccountRow(
            rank: rank,
            alias: alias,
            isActive: isActive,
            isSticky: isSticky,
            isEnabled: isEnabled,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: windows,
            costEstimate: nil,
            selectionLabel: allowsSingleClick ? "Selected" : "Pinned",
            allowsSingleClick: allowsSingleClick,
            showDragHandle: showDragHandle,
            allowsClickToCollapse: allowsClickToCollapse
        )
    }

    private func makeItems(
        aliases: [String],
        isEnabled: Bool = true,
        allowsSingleClick: Bool = false
    ) -> [MenuRosterItem] {
        aliases.enumerated().map { index, alias in
            MenuRosterItem(
                alias: alias,
                row: makeRow(
                    rank: index + 1,
                    alias: alias,
                    isEnabled: isEnabled,
                    allowsSingleClick: allowsSingleClick
                )
            )
        }
    }

    private func mouseEvent(
        type: NSEvent.EventType,
        in view: NSView,
        localPoint: NSPoint,
        clickCount: Int = 1,
        eventNumber: Int = 1
    ) throws -> NSEvent {
        let windowPoint = view.convert(localPoint, to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: 0
        ))
    }

    private func click(_ roster: MenuAccountRosterView, at point: NSPoint, count: Int = 1) throws {
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: point, clickCount: count))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: point, clickCount: count))
    }

    private func makeCrossRowClickRoster(
        firstStartsCollapsed: Bool = false,
        isEnabled: Bool = true,
        doubleClickGraceInterval: TimeInterval = 0.05,
        onDoubleClick: @escaping (String) -> Void,
        onToggleCollapse: @escaping (String, Bool) -> Void
    ) -> MenuAccountRosterView {
        let items = ["alpha", "beta"].enumerated().map { index, alias in
            MenuRosterItem(alias: alias, row: makeRow(
                rank: index + 1, alias: alias, allowsSingleClick: true,
                windows: [UsageWindow(label: "Weekly", usedPercent: 60, windowSeconds: 604_800, resetAt: nil)],
                allowsClickToCollapse: true
            ).updating(isCollapsed: index == 0 && firstStartsCollapsed))
        }
        return MenuAccountRosterView(
            items: items, width: 360, isEnabled: isEnabled, allowsReorder: true,
            doubleClickGraceInterval: doubleClickGraceInterval,
            onSelect: { _ in XCTFail("A collapse click selected a row") },
            onDoubleClick: onDoubleClick,
            onToggleCollapse: onToggleCollapse,
            onReorder: { _ in XCTFail("A collapse click reordered the roster") }
        )
    }

    private func makeRosterMenuItem(_ roster: MenuAccountRosterView) -> NSMenuItem {
        let item = NSMenuItem(
            title: "Accounts", action: #selector(MenuAccountRosterView.selectFromMenu(_:)), keyEquivalent: ""
        )
        item.target = roster
        item.view = roster
        return item
    }

    private func keyEvent(
        code: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "",
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        ))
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

    // MARK: - MenuRosterDragSession Pure Logic

    func testDragSessionThresholdGatesPromotionUntilFivePoints() {
        let heights: [CGFloat] = [50, 50, 50]
        var session = MenuRosterDragSession(startIndex: 0, startY: 20)

        XCTAssertFalse(session.isDragging)
        XCTAssertFalse(session.update(pointerY: 24.9, draggedHeight: 50, slotHeights: heights))
        XCTAssertFalse(session.isDragging)
        XCTAssertEqual(session.currentTargetIndex, 0)

        XCTAssertFalse(session.update(pointerY: 15.1, draggedHeight: 50, slotHeights: heights))
        XCTAssertFalse(session.isDragging)

        XCTAssertTrue(session.update(pointerY: 25.0, draggedHeight: 50, slotHeights: heights))
        XCTAssertTrue(session.isDragging)
        XCTAssertEqual(session.currentTargetIndex, 0)

        // Remains active even if pointer returns near startY.
        XCTAssertTrue(session.update(pointerY: 21.0, draggedHeight: 50, slotHeights: heights))
        XCTAssertTrue(session.isDragging)
    }

    func testTargetIndexComputesSlotsAcrossEqualAndUnequalHeights() {
        // Equal heights: [50, 50, 50] -> boundaries at 50 and 100.
        let equal: [CGFloat] = [50, 50, 50]
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 25, slotHeights: equal, startIndex: 0), 0)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 49.9, slotHeights: equal, startIndex: 0), 0)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 50.0, slotHeights: equal, startIndex: 0), 1)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 99.9, slotHeights: equal, startIndex: 0), 1)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 100.0, slotHeights: equal, startIndex: 0), 2)

        // Tall dragged row (80) above two short rows (40, 40):
        // Clamped dragged mid-Y ranges from 40 to 120; must reach index 2 at bottom.
        let tallTop: [CGFloat] = [80, 40, 40]
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 40, slotHeights: tallTop, startIndex: 0), 0)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 61, slotHeights: tallTop, startIndex: 0), 1)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 120, slotHeights: tallTop, startIndex: 0), 2)

        // Short row (40) dragged down past a tall middle row (80) and short bottom row (40):
        let tallMid: [CGFloat] = [40, 80, 40]
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 59, slotHeights: tallMid, startIndex: 0), 0)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 60, slotHeights: tallMid, startIndex: 0), 1)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 120, slotHeights: tallMid, startIndex: 0), 2)

        // Tall bottom row (80) dragged up to index 0:
        let tallBottom: [CGFloat] = [40, 40, 80]
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 40, slotHeights: tallBottom, startIndex: 2), 0)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 80, slotHeights: tallBottom, startIndex: 2), 1)
        XCTAssertEqual(MenuRosterDragSession.targetIndex(forDraggedMidY: 120, slotHeights: tallBottom, startIndex: 2), 2)
    }

    func testReorderedAndSlotOriginsShiftSiblingsCleanly() {
        XCTAssertEqual(MenuRosterDragSession.reordered(["a", "b", "c"], from: 0, to: 2), ["b", "c", "a"])
        XCTAssertEqual(MenuRosterDragSession.reordered(["a", "b", "c"], from: 2, to: 0), ["c", "a", "b"])
        XCTAssertEqual(MenuRosterDragSession.reordered(["a", "b", "c"], from: 1, to: 1), ["a", "b", "c"])
        XCTAssertEqual(MenuRosterDragSession.reordered(["a", "b", "c"], from: 9, to: 0), ["a", "b", "c"])

        let heights: [CGFloat] = [40, 80, 50]
        XCTAssertEqual(
            MenuRosterDragSession.slotOrigins(heights: heights, draggingFrom: nil, targetIndex: nil),
            [0, 40, 120]
        )
        // Dragging index 0 (height 40) to target 1 -> visual order [1, 0, 2]:
        // index 1 -> 0, index 0 -> 80, index 2 -> 120.
        XCTAssertEqual(
            MenuRosterDragSession.slotOrigins(heights: heights, draggingFrom: 0, targetIndex: 1),
            [80, 0, 120]
        )
        // Dragging index 2 (height 50) to target 0 -> visual order [2, 0, 1]:
        // index 2 -> 0, index 0 -> 50, index 1 -> 90.
        XCTAssertEqual(
            MenuRosterDragSession.slotOrigins(heights: heights, draggingFrom: 2, targetIndex: 0),
            [50, 90, 0]
        )
    }

    // MARK: - MenuAccountRosterView Interactions

    func testDragReorderEmitsNewAliasOrderAndUpdatesOptimisticRanks() throws {
        var reorderedCalls: [[String]] = []
        var selectCalls: [String] = []
        var doubleClickCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { doubleClickCalls.append($0) },
            onReorder: { reorderedCalls.append($0) }
        )

        let row0MidY = roster.rowContainers[0].frame.midY
        let row2MidY = roster.rowContainers[2].frame.midY

        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 1))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 2))
        XCTAssertTrue(roster.isDragging)
        XCTAssertTrue(roster.rowContainers[0].currentRow.isDragging)

        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 3))

        XCTAssertFalse(roster.isDragging)
        XCTAssertEqual(reorderedCalls, [["beta", "gamma", "alpha"]])
        XCTAssertEqual(roster.items.map(\.alias), ["beta", "gamma", "alpha"])
        XCTAssertEqual(roster.items.map(\.row.rank), [1, 2, 3])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.rank), [1, 2, 3])
        XCTAssertTrue(roster.rowContainers.allSatisfy { !$0.currentRow.isDragging })
        XCTAssertTrue(selectCalls.isEmpty)
        XCTAssertTrue(doubleClickCalls.isEmpty)
    }

    func testDraggingCollapsedAndExpandedRowsPreservesCollapseStateAndUpdatesRanks() throws {
        let items = [
            MenuRosterItem(alias: "alpha", row: makeRow(rank: 1, alias: "alpha").updating(isCollapsed: true)),
            MenuRosterItem(alias: "beta", row: makeRow(rank: 2, alias: "beta")),
            MenuRosterItem(alias: "gamma", row: makeRow(rank: 3, alias: "gamma"))
        ]
        var reorderedCalls: [[String]] = []
        let roster = MenuAccountRosterView(
            items: items, width: 360, isEnabled: true, allowsReorder: true,
            onSelect: { _ in XCTFail("Dragging selected a row") },
            onDoubleClick: { _ in XCTFail("Dragging pinned a row") },
            onToggleCollapse: { _, _ in XCTFail("Dragging toggled collapse") },
            onReorder: { reorderedCalls.append($0) }
        )
        let initialHeights = roster.rowContainers.map { $0.frame.height }
        let initialRosterHeight = roster.frame.height
        XCTAssertLessThan(initialHeights[0], initialHeights[1])

        func dragFirstRowToBottom() throws {
            let start = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)
            let end = NSPoint(x: 40, y: roster.bounds.maxY - 1)
            roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: start))
            roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: end))
            XCTAssertTrue(roster.isDragging)
            roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: end))
            XCTAssertFalse(roster.isTrackingPointer)
        }

        try dragFirstRowToBottom() // Collapsed alpha crosses expanded beta and gamma.
        XCTAssertEqual(roster.items.map(\.alias), ["beta", "gamma", "alpha"])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, false, true])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.rank), [1, 2, 3])
        XCTAssertEqual(roster.rowContainers.map { $0.frame.height }, [initialHeights[1], initialHeights[2], initialHeights[0]])

        try dragFirstRowToBottom() // Expanded beta crosses collapsed alpha.
        XCTAssertEqual(reorderedCalls, [["beta", "gamma", "alpha"], ["gamma", "alpha", "beta"]])
        XCTAssertEqual(roster.items.map(\.alias), ["gamma", "alpha", "beta"])
        XCTAssertEqual(roster.items.map(\.row.rank), [1, 2, 3])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, true, false])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.rank), [1, 2, 3])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.isCollapsed), [false, true, false])
        XCTAssertEqual(roster.rowContainers.map { $0.frame.minY }, [0, initialHeights[2], initialHeights[2] + initialHeights[0]])
        XCTAssertEqual(roster.frame.height, initialRosterHeight)
    }

    func testSingleClickTogglesCollapseInPlaceAndReflowsRoster() throws {
        let items = [
            MenuRosterItem(alias: "first", row: makeRow(rank: 1, alias: "first")),
            MenuRosterItem(alias: "account-team", row: makeRow(
                rank: 2, alias: "Account", allowsSingleClick: true,
                windows: [UsageWindow(label: "Weekly", usedPercent: 60, windowSeconds: 604_800, resetAt: nil)],
                allowsClickToCollapse: true
            )),
            MenuRosterItem(alias: "last", row: makeRow(rank: 3, alias: "last"))
        ]
        var collapseCalls: [CollapseCall] = []
        let roster = MenuAccountRosterView(
            items: items, width: 360, isEnabled: true, allowsReorder: true, doubleClickGraceInterval: 0,
            onSelect: { _ in XCTFail("Toggling collapse selected a row") },
            onDoubleClick: { _ in XCTFail("A single click pinned a row") },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) },
            onReorder: { _ in XCTFail("Toggling collapse reordered the roster") }
        )
        let target = roster.rowContainers[1]
        let expandedHeight = target.frame.height
        let initialFrames = roster.rowContainers.map(\.frame)
        let initialRosterHeight = roster.frame.height

        func clickTarget() throws {
            let point = NSPoint(x: 40, y: target.frame.midY)
            roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: point))
            roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: point))
        }

        try clickTarget()
        let heightReduction = expandedHeight - target.frame.height
        XCTAssertTrue(roster.rowContainers[1] === target)
        XCTAssertTrue(roster.items[1].row.isCollapsed)
        XCTAssertTrue(target.currentRow.isCollapsed)
        XCTAssertLessThan(target.frame.height, expandedHeight)
        XCTAssertLessThanOrEqual(target.frame.height, 32)
        XCTAssertEqual(roster.rowContainers[0].frame, initialFrames[0])
        XCTAssertEqual(target.frame.origin, initialFrames[1].origin)
        XCTAssertEqual(roster.rowContainers[2].frame.minY, initialFrames[2].minY - heightReduction)
        XCTAssertEqual(roster.frame.height, initialRosterHeight - heightReduction)
        XCTAssertEqual(roster.lastAccessibilityAnnouncement, "Collapsed account-team")
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "account-team", collapsed: true)])

        try clickTarget()
        XCTAssertTrue(roster.rowContainers[1] === target)
        XCTAssertFalse(roster.items[1].row.isCollapsed)
        XCTAssertFalse(target.currentRow.isCollapsed)
        XCTAssertEqual(roster.rowContainers.map(\.frame), initialFrames)
        XCTAssertEqual(roster.frame.height, initialRosterHeight)
        XCTAssertEqual(roster.lastAccessibilityAnnouncement, "Expanded account-team")
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "account-team", collapsed: true),
            CollapseCall(alias: "account-team", collapsed: false),
        ])
    }

    func testDoubleClickPinsWithoutTriggeringDragOrSelect() throws {
        var reorderedCalls: [[String]] = []
        var selectCalls: [String] = []
        var doubleClickCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { doubleClickCalls.append($0) },
            onReorder: { reorderedCalls.append($0) }
        )

        let point = NSPoint(x: 50, y: roster.rowContainers[1].frame.midY)
        try click(roster, at: point, count: 1)
        XCTAssertTrue(doubleClickCalls.isEmpty)
        try click(roster, at: point, count: 2)

        XCTAssertFalse(roster.isDragging)
        XCTAssertEqual(doubleClickCalls, ["beta"])
        XCTAssertTrue(selectCalls.isEmpty)
        XCTAssertTrue(reorderedCalls.isEmpty)
    }

    func testUnpairedDoubleClickCountStartsSingleClickOnFreshRoster() throws {
        var selectCalls: [String] = []
        var pinCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360, isEnabled: true, allowsReorder: true, doubleClickGraceInterval: 0,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { pinCalls.append($0) },
            onReorder: { _ in XCTFail("A single click reordered the roster") }
        )
        let point = NSPoint(x: 40, y: roster.rowContainers[1].frame.midY)

        roster.mouseDown(with: try mouseEvent(
            type: .leftMouseDown, in: roster, localPoint: point, clickCount: 2
        ))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(pinCalls.isEmpty)
        XCTAssertTrue(selectCalls.isEmpty)

        roster.mouseUp(with: try mouseEvent(
            type: .leftMouseUp, in: roster, localPoint: point, clickCount: 2
        ))

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(selectCalls, ["beta"])
        XCTAssertTrue(pinCalls.isEmpty)
    }

    func testRejectedOutOfBoundsReleaseDoesNotArmDoubleClickPin() throws {
        var collapseCalls: [CollapseCall] = []
        var pinCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360, isEnabled: true, allowsReorder: true, doubleClickGraceInterval: 0,
            onSelect: { _ in XCTFail("Unexpected select") },
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) },
            onReorder: { _ in XCTFail("Unexpected reorder") }
        )
        let inside = NSPoint(x: 40, y: roster.rowContainers[1].frame.midY)
        let outside = NSPoint(x: -20, y: inside.y)

        // Press inside row 1, release outside bounds -> rejected click must not arm pin.
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: inside, clickCount: 1))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: outside, clickCount: 1))
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertTrue(pinCalls.isEmpty)

        // Next press on the same row arriving with clickCount == 2 treats as a fresh click, not a pin.
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: inside, clickCount: 2))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: inside, clickCount: 2))
        XCTAssertTrue(pinCalls.isEmpty)
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "beta", collapsed: true)])
    }

    func testDoubleClickPinsAndCancelsPendingCollapse() async throws {
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360, isEnabled: true, allowsReorder: true, doubleClickGraceInterval: 0.04,
            onSelect: { _ in XCTFail("A double click selected a row") },
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) },
            onReorder: { _ in XCTFail("A double click reordered the roster") }
        )
        let point = NSPoint(x: 40, y: roster.rowContainers[1].frame.midY)
        for clickCount in [1, 2] {
            roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: point, clickCount: clickCount))
            XCTAssertTrue(roster.isTrackingPointer)
            XCTAssertTrue(pinCalls.isEmpty)
            roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: point, clickCount: clickCount))
            XCTAssertEqual(pinCalls, clickCount == 1 ? [] : ["beta"])
            XCTAssertEqual(roster.isTrackingPointer, clickCount == 1)
            XCTAssertTrue(collapseCalls.isEmpty)
        }

        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(pinCalls, ["beta"])
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertFalse(roster.items[1].row.isCollapsed)
        XCTAssertNil(roster.lastAccessibilityAnnouncement)
    }

    func testDefaultDoubleClickGraceIntervalStaysResponsiveEvenWhenSystemIntervalIsLong() {
        XCTAssertEqual(
            MenuAccountRosterView.clampedDoubleClickGraceInterval(systemInterval: 1.1),
            0.22,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MenuAccountRosterView.clampedDoubleClickGraceInterval(systemInterval: 0.15),
            0.15,
            accuracy: 0.0001
        )
        XCTAssertLessThanOrEqual(MenuAccountRosterView.defaultDoubleClickGraceInterval, 0.22)
        XCTAssertGreaterThan(MenuAccountRosterView.defaultDoubleClickGraceInterval, 0)
    }

    func testSecondClickAfterGraceExpiresTogglesExpandEvenWhenSystemReportsClickCountTwo() async throws {
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            doubleClickGraceInterval: 0.04,
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
        )
        let point = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)

        // First click collapses after the responsive grace timer.
        try click(roster, at: point, count: 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "alpha", collapsed: true)])
        XCTAssertTrue(roster.items[0].row.isCollapsed)
        XCTAssertTrue(pinCalls.isEmpty)

        // Even if macOS still reports clickCount == 2 (because system doubleClickInterval can be 1.1s),
        // clicking again after our timer expired must expand cleanly instead of falsely pinning.
        let collapsedPoint = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)
        try click(roster, at: collapsedPoint, count: 2)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(pinCalls.isEmpty)
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "alpha", collapsed: true),
            CollapseCall(alias: "alpha", collapsed: false),
        ])
        XCTAssertFalse(roster.items[0].row.isCollapsed)
    }

    func testValidPinReleaseNotifiesPointerTrackingEnded() throws {
        var pinCalls: [String] = []
        var trackingEndedCount = 0
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360, isEnabled: true, allowsReorder: true, doubleClickGraceInterval: 0.04,
            onSelect: { _ in XCTFail("Unexpected select") },
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { _, _ in XCTFail("Unexpected collapse") },
            onReorder: { _ in XCTFail("Unexpected reorder") }
        )
        roster.onPointerTrackingEnded = { trackingEndedCount += 1 }
        let point = NSPoint(x: 40, y: roster.rowContainers[1].frame.midY)

        try click(roster, at: point, count: 1)
        XCTAssertEqual(trackingEndedCount, 0)
        try click(roster, at: point, count: 2)

        XCTAssertEqual(pinCalls, ["beta"])
        XCTAssertEqual(trackingEndedCount, 1)
        XCTAssertFalse(roster.isTrackingPointer)
    }

    func testOverThresholdVerticalDragInsideSingleRowDoesNotCollapseOrArmPin() throws {
        var collapseCalls: [CollapseCall] = []
        var pinCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: [MenuRosterItem(alias: "solo", row: makeRow(
                rank: 1, alias: "solo", allowsSingleClick: true,
                windows: [UsageWindow(label: "Weekly", usedPercent: 40, windowSeconds: 604_800, resetAt: nil)],
                allowsClickToCollapse: true
            ))],
            width: 360, isEnabled: true, allowsReorder: false, doubleClickGraceInterval: 0,
            onSelect: { _ in XCTFail("Unexpected select") },
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) },
            onReorder: { _ in XCTFail("Unexpected reorder") }
        )
        let row = roster.rowContainers[0]
        XCTAssertGreaterThan(row.frame.height, 30)
        let start = NSPoint(x: 40, y: row.frame.minY + 4)
        let dragged = NSPoint(x: 40, y: row.frame.minY + 14)
        XCTAssertTrue(row.frame.contains(dragged))

        // Over-threshold vertical movement inside a single row must reject click and not arm pin.
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: start, clickCount: 1))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: dragged, clickCount: 1))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: dragged, clickCount: 1))
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertTrue(pinCalls.isEmpty)

        // Dragging past threshold and returning to start point before release also rejects click.
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: start, clickCount: 2))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: dragged, clickCount: 2))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: start, clickCount: 2))
        XCTAssertTrue(pinCalls.isEmpty)
        XCTAssertTrue(collapseCalls.isEmpty)
    }

    func testDoubleClickPinCancelsWhenDraggedAndReleasedOutsideRow() throws {
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
        )
        let beta = NSPoint(x: 40, y: roster.rowContainers[1].frame.midY)
        let alpha = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)

        try click(roster, at: beta)
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(collapseCalls.isEmpty)
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: beta, clickCount: 2))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(pinCalls.isEmpty)
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: alpha, clickCount: 2))
        XCTAssertFalse(roster.isDragging)
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: alpha, clickCount: 2))

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertTrue(pinCalls.isEmpty)
        roster.cancelActiveDrag()
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, false])
    }

    func testFastCrossRowClickFlushesFirstCollapseAndDefersSecondWithoutPinning() async throws {
        let secondCollapse = expectation(description: "Cross-row click collapses beta after the grace interval")
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { alias, collapsed in
                collapseCalls.append(CollapseCall(alias: alias, collapsed: collapsed))
                if alias == "beta" { secondCollapse.fulfill() }
            }
        )

        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[0].frame.midY))
        XCTAssertTrue(collapseCalls.isEmpty)
        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[1].frame.midY), count: 2)

        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "alpha", collapsed: true)])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [true, false])
        XCTAssertTrue(pinCalls.isEmpty)

        let result = await XCTWaiter.fulfillment(of: [secondCollapse], timeout: 2)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "alpha", collapsed: true),
            CollapseCall(alias: "beta", collapsed: true),
        ])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [true, true])
        XCTAssertTrue(pinCalls.isEmpty)
    }

    func testFastThirdClickOnSecondRowPinsAndCancelsItsPendingCollapse() async throws {
        let secondCollapse = expectation(description: "Pinning beta cancels its pending collapse")
        secondCollapse.isInverted = true
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { alias, collapsed in
                collapseCalls.append(CollapseCall(alias: alias, collapsed: collapsed))
                if alias == "beta" { secondCollapse.fulfill() }
            }
        )

        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[0].frame.midY))
        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[1].frame.midY), count: 2)
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "alpha", collapsed: true)])
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(pinCalls.isEmpty)

        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[1].frame.midY), count: 3)
        XCTAssertEqual(pinCalls, ["beta"])
        XCTAssertFalse(roster.isTrackingPointer)

        let result = await XCTWaiter.fulfillment(of: [secondCollapse], timeout: 0.2)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "alpha", collapsed: true)])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [true, false])
        XCTAssertEqual(pinCalls, ["beta"])
    }

    func testFastCrossRowClickSurvivesFirstRowExpansionMovingSecondRowBelowRelease() async throws {
        let secondCollapse = expectation(description: "Mouse-up at beta's original position collapses beta")
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            firstStartsCollapsed: true,
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { alias, collapsed in
                collapseCalls.append(CollapseCall(alias: alias, collapsed: collapsed))
                if alias == "beta" { secondCollapse.fulfill() }
            }
        )
        let firstPoint = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)
        let secondRow = roster.rowContainers[1]
        let secondPoint = NSPoint(x: 40, y: secondRow.frame.minY + 1)

        try click(roster, at: firstPoint)
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertTrue(secondRow.frame.contains(secondPoint))
        roster.mouseDown(with: try mouseEvent(
            type: .leftMouseDown, in: roster, localPoint: secondPoint, clickCount: 2
        ))
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "alpha", collapsed: false)])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, false])
        XCTAssertLessThan(secondPoint.y, secondRow.frame.minY)
        roster.mouseUp(with: try mouseEvent(
            type: .leftMouseUp, in: roster, localPoint: secondPoint, clickCount: 2
        ))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(pinCalls.isEmpty)

        let result = await XCTWaiter.fulfillment(of: [secondCollapse], timeout: 2)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "alpha", collapsed: false),
            CollapseCall(alias: "beta", collapsed: true),
        ])
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, true])
        XCTAssertTrue(pinCalls.isEmpty)
    }

    func testHorizontalReleaseOutsideShiftedRowCancelsCollapse() throws {
        for outsideX: CGFloat in [-40, 420] {
            var collapseCalls: [CollapseCall] = []
            let roster = makeCrossRowClickRoster(
                firstStartsCollapsed: true,
                onDoubleClick: { _ in XCTFail("A cross-row click pinned an account") },
                onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
            )
            let firstPoint = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)
            let secondRow = roster.rowContainers[1]
            let secondPoint = NSPoint(x: 40, y: secondRow.frame.minY + 1)
            let firstExpansion = CollapseCall(alias: "alpha", collapsed: false)

            try click(roster, at: firstPoint)
            XCTAssertTrue(collapseCalls.isEmpty)
            roster.mouseDown(with: try mouseEvent(
                type: .leftMouseDown, in: roster, localPoint: secondPoint, clickCount: 2
            ))
            XCTAssertEqual(collapseCalls, [firstExpansion])
            XCTAssertLessThan(secondPoint.y, secondRow.frame.minY)

            roster.mouseUp(with: try mouseEvent(
                type: .leftMouseUp, in: roster, localPoint: NSPoint(x: outsideX, y: secondPoint.y), clickCount: 2
            ))

            XCTAssertFalse(roster.isTrackingPointer)
            roster.cancelActiveDrag()
            XCTAssertEqual(collapseCalls, [firstExpansion])
            XCTAssertFalse(roster.items[1].row.isCollapsed)
        }
    }

    func testReleaseAboveOriginalAndShiftedRowCancelsCollapseAndDoesNotArmPin() async throws {
        let betaCollapse = expectation(description: "Fresh click on beta collapses after the grace interval")
        var pinCalls: [String] = []
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            firstStartsCollapsed: true,
            onDoubleClick: { pinCalls.append($0) },
            onToggleCollapse: { alias, collapsed in
                collapseCalls.append(CollapseCall(alias: alias, collapsed: collapsed))
                if alias == "beta" { betaCollapse.fulfill() }
            }
        )
        let beta = roster.rowContainers[1]
        let originalFrame = beta.frame
        let press = NSPoint(x: 40, y: originalFrame.minY + 1)
        let release = NSPoint(x: 40, y: originalFrame.minY - 1)
        let alphaExpansion = CollapseCall(alias: "alpha", collapsed: false)

        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[0].frame.midY))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertTrue(originalFrame.contains(press))
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: press))
        XCTAssertEqual(collapseCalls, [alphaExpansion])
        XCTAssertGreaterThan(beta.frame.minY, press.y)
        XCTAssertFalse(originalFrame.contains(release))
        XCTAssertFalse(beta.frame.contains(release))
        XCTAssertLessThan(abs(press.y - release.y), MenuRosterDragSession.dragThreshold)
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: release))

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(collapseCalls, [alphaExpansion])
        XCTAssertFalse(roster.items[1].row.isCollapsed)

        try click(roster, at: NSPoint(x: 40, y: beta.frame.midY), count: 2)
        XCTAssertTrue(pinCalls.isEmpty)
        XCTAssertTrue(roster.isTrackingPointer)
        let result = await XCTWaiter.fulfillment(of: [betaCollapse], timeout: 2)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(collapseCalls, [alphaExpansion, CollapseCall(alias: "beta", collapsed: true)])
    }

    func testSingleClickBelowThresholdSelectsLegacyRowWithoutReordering() async throws {
        var reorderedCalls: [[String]] = []
        var selectCalls: [String] = []
        let selectionSettled = XCTestExpectation(description: "Single click selects a roster row")
        selectionSettled.assertForOverFulfill = true
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            doubleClickGraceInterval: 0.03,
            onSelect: {
                selectCalls.append($0)
                selectionSettled.fulfill()
            },
            onDoubleClick: { _ in },
            onReorder: { reorderedCalls.append($0) }
        )

        let startY = roster.rowContainers[1].frame.midY
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: startY), eventNumber: 20))
        XCTAssertTrue(roster.isTrackingPointer)
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 30, y: startY + 3.0), eventNumber: 21))
        XCTAssertFalse(roster.isDragging)
        XCTAssertTrue(roster.isTrackingPointer)
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 30, y: startY + 3.0), eventNumber: 22))
        XCTAssertTrue(roster.isTrackingPointer, "Background menu rebuilds stay deferred until the pending single click settles")
        XCTAssertTrue(selectCalls.isEmpty, "Single click should wait for double-click grace interval")

        let selectionResult = await XCTWaiter.fulfillment(of: [selectionSettled], timeout: 2)
        XCTAssertEqual(selectionResult, .completed, "The delayed selection callback must fire")

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(selectCalls, ["beta"])
        XCTAssertTrue(reorderedCalls.isEmpty)
    }

    func testReorderFiresBeforeDragStateChangedFalseAndIsTrackingPointerTracksLifecycle() throws {
        var events: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { _ in },
            onDoubleClick: { _ in },
            onReorder: { order in events.append("reorder:\(order.joined(separator: ","))") }
        )
        roster.onDragStateChanged = { dragging in
            events.append("drag:\(dragging)")
        }

        let row0MidY = roster.rowContainers[0].frame.midY
        let row2MidY = roster.rowContainers[2].frame.midY

        XCTAssertFalse(roster.isTrackingPointer)
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 100))
        XCTAssertTrue(roster.isTrackingPointer, "isTrackingPointer must be true immediately on mouseDown before 5pt threshold")
        XCTAssertFalse(roster.isDragging)

        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 101))
        XCTAssertTrue(roster.isDragging)
        XCTAssertTrue(roster.isTrackingPointer)

        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 102))
        XCTAssertFalse(roster.isDragging)
        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(events, ["drag:true", "reorder:beta,gamma,alpha", "drag:false"])

        // Also verify cancelActiveDrag clears isTrackingPointer before drag threshold.
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 103))
        XCTAssertTrue(roster.isTrackingPointer)
        roster.cancelActiveDrag()
        XCTAssertFalse(roster.isTrackingPointer)
    }

    func testOffRowHorizontalReleaseCancelsLegacySelection() async throws {
        var selectCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            doubleClickGraceInterval: 0.02,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { _ in },
            onReorder: { _ in }
        )

        let row0MidY = roster.rowContainers[0].frame.midY
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 110))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 420, y: row0MidY), eventNumber: 111))

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(selectCalls.isEmpty, "Releasing horizontally outside row bounds must cancel single-click selection")
    }

    func testViewDidMoveToWindowMidDragCancelsCleanlyAndNotifiesDragEnd() throws {
        var dragStates: [Bool] = []
        var reorderedCalls: [[String]] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { _ in },
            onDoubleClick: { _ in },
            onReorder: { reorderedCalls.append($0) }
        )
        roster.onDragStateChanged = { dragStates.append($0) }

        let row0MidY = roster.rowContainers[0].frame.midY
        let row2MidY = roster.rowContainers[2].frame.midY
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 120))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 121))
        XCTAssertTrue(roster.isDragging)

        // Simulate menu close detaching the view (window == nil).
        roster.viewDidMoveToWindow()

        XCTAssertFalse(roster.isDragging)
        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(dragStates, [true, false])
        XCTAssertTrue(reorderedCalls.isEmpty)
        XCTAssertTrue(roster.rowContainers.allSatisfy { !$0.currentRow.isDragging })
    }

    func testLegacyDoubleClickSequenceNeverActivatesSingleClickInMultiRowOrSingleRow() async throws {
        for aliases in [["alpha", "beta"], ["solo"]] {
            var selectCalls: [String] = []
            var doubleClickCalls: [String] = []
            let allowsReorder = aliases.count > 1
            let roster = MenuAccountRosterView(
                items: makeItems(aliases: aliases, allowsSingleClick: true),
                width: 360,
                isEnabled: true,
                allowsReorder: allowsReorder,
                doubleClickGraceInterval: 0.04,
                onSelect: { selectCalls.append($0) },
                onDoubleClick: { doubleClickCalls.append($0) },
                onReorder: { _ in }
            )

            let targetY = roster.rowContainers[0].frame.midY
            // Click 1 down + up
            roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 1, eventNumber: 130))
            roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 1, eventNumber: 131))
            XCTAssertTrue(selectCalls.isEmpty, "Click 1 must not immediately fire onSelect before double-click grace expires")
            XCTAssertTrue(roster.isTrackingPointer, "Background menu rebuilds must stay deferred during the double-click grace window")

            // Click 2 arrives within grace interval
            roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 2, eventNumber: 132))
            roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 2, eventNumber: 133))
            XCTAssertFalse(roster.isTrackingPointer)

            // Wait past the grace interval to prove click 1 was cancelled.
            try await Task.sleep(nanoseconds: 80_000_000)

            XCTAssertEqual(doubleClickCalls, [aliases[0]])
            XCTAssertTrue(selectCalls.isEmpty, "Double-click must cancel deferred single-click for \(aliases)")
        }
    }

    func testLegacyPendingSingleClickCancelsOnMenuCloseAndFlushesBeforeCrossRowDrag() async throws {
        // 1. Menu close (viewDidMoveToWindow with window == nil) cancels pending click.
        var selectCallsClose: [String] = []
        let rosterClose = MenuAccountRosterView(
            items: makeItems(aliases: ["solo"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: false,
            doubleClickGraceInterval: 0.04,
            onSelect: { selectCallsClose.append($0) },
            onDoubleClick: { _ in },
            onReorder: { _ in }
        )
        let soloY = rosterClose.rowContainers[0].frame.midY
        rosterClose.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: rosterClose, localPoint: NSPoint(x: 40, y: soloY), clickCount: 1, eventNumber: 140))
        rosterClose.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: rosterClose, localPoint: NSPoint(x: 40, y: soloY), clickCount: 1, eventNumber: 141))
        rosterClose.viewDidMoveToWindow()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(selectCallsClose.isEmpty)

        // 2. Pressing another row flushes the pending click before the drag starts.
        var selectCallsDrag: [String] = []
        var reorderedDrag: [[String]] = []
        let rosterDrag = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            doubleClickGraceInterval: 0.04,
            onSelect: { selectCallsDrag.append($0) },
            onDoubleClick: { _ in },
            onReorder: { reorderedDrag.append($0) }
        )
        let row0Y = rosterDrag.rowContainers[0].frame.midY
        let row1Y = rosterDrag.rowContainers[1].frame.midY
        rosterDrag.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), clickCount: 1, eventNumber: 142))
        rosterDrag.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), clickCount: 1, eventNumber: 143))
        XCTAssertTrue(selectCallsDrag.isEmpty)
        rosterDrag.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: rosterDrag, localPoint: NSPoint(x: 40, y: row1Y), clickCount: 1, eventNumber: 144))
        XCTAssertEqual(selectCallsDrag, ["alpha"])
        rosterDrag.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), eventNumber: 145))
        rosterDrag.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), eventNumber: 146))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(selectCallsDrag, ["alpha"])
        XCTAssertEqual(reorderedDrag, [["beta", "alpha"]])
    }

    func testMenuCloseDuringDoubleClickGraceCancelsUnrenderedCollapse() async throws {
        for callsMenuCloseHandler in [true, false] {
            var collapseCalls: [CollapseCall] = []
            let roster = makeCrossRowClickRoster(
                onDoubleClick: { _ in XCTFail("A single click pinned a row") },
                onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
            )

            try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[0].frame.midY))
            XCTAssertTrue(roster.isTrackingPointer)
            XCTAssertTrue(collapseCalls.isEmpty)
            XCTAssertFalse(roster.items[0].row.isCollapsed)

            if callsMenuCloseHandler {
                roster.cancelActiveDrag()
            }
            roster.viewDidMoveToWindow()
            try await Task.sleep(nanoseconds: 90_000_000)

            XCTAssertTrue(collapseCalls.isEmpty)
            XCTAssertFalse(roster.items[0].row.isCollapsed)
            XCTAssertFalse(roster.isTrackingPointer)
        }
    }

    func testEscapeDuringDoubleClickGraceCancelsPendingCollapse() async throws {
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            onDoubleClick: { _ in XCTFail("A single click pinned a row") },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
        )

        try click(roster, at: NSPoint(x: 40, y: roster.rowContainers[0].frame.midY))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertTrue(collapseCalls.isEmpty)

        roster.keyDown(with: try keyEvent(code: 53))
        XCTAssertFalse(roster.isTrackingPointer)
        roster.viewDidMoveToWindow()
        try await Task.sleep(nanoseconds: 90_000_000)

        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertFalse(roster.items[0].row.isCollapsed)
    }

    func testLiveMenuEscapeCancelsPendingCollapse() {
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            doubleClickGraceInterval: 0.4,
            onDoubleClick: { _ in XCTFail("A single click pinned a row") },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
        )
        let menu = NSMenu()
        menu.addItem(makeRosterMenuItem(roster))
        var pendingMouseUp: NSEvent?
        var postedEscape = false
        let delegate = LiveMenuDelegate(onOpen: { _ in
            do {
                let window = try XCTUnwrap(roster.window)
                let point = NSPoint(x: 40, y: roster.rowContainers[0].frame.midY)
                let down = try self.mouseEvent(type: .leftMouseDown, in: roster, localPoint: point)
                let up = try self.mouseEvent(type: .leftMouseUp, in: roster, localPoint: point)
                let escape = try self.keyEvent(code: 53, characters: "\u{001B}", windowNumber: window.windowNumber)

                // Feed the release to the window's nested pointer-tracking loop.
                pendingMouseUp = up
                window.postEvent(up, atStart: true)
                roster.mouseDown(with: down)
                pendingMouseUp = nil
                XCTAssertTrue(roster.isTrackingPointer)
                XCTAssertTrue(collapseCalls.isEmpty)

                NSApp.postEvent(escape, atStart: true)
                postedEscape = true
            } catch {
                XCTFail("Could not click the open menu: \(error)")
                menu.cancelTrackingWithoutAnimation()
            }
        }, onClose: {
            roster.cancelActiveDrag()
        })

        delegate.popUp(menu) {
            if let pendingMouseUp {
                // Release mouseDown's nested event loop if tracking times out there.
                roster.cancelActiveDrag()
                NSApp.postEvent(pendingMouseUp, atStart: true)
            }
        }

        XCTAssertTrue(postedEscape)
        XCTAssertTrue(collapseCalls.isEmpty)
        XCTAssertFalse(roster.items[0].row.isCollapsed)
        XCTAssertFalse(roster.isTrackingPointer)
    }

    func testLiveMenuResizesByRowHeightWhenCollapsingAndExpanding() {
        var collapseCalls: [CollapseCall] = []
        let menu = NSMenu()
        weak var weakRosterItem: NSMenuItem?
        let roster = makeCrossRowClickRoster(
            doubleClickGraceInterval: 0.04,
            onDoubleClick: { _ in XCTFail("Toggling collapse pinned a row") },
            onToggleCollapse: { alias, collapsed in
                collapseCalls.append(CollapseCall(alias: alias, collapsed: collapsed))
                if let item = weakRosterItem {
                    menu.itemChanged(item)
                    menu.update()
                }
            }
        )
        let rosterItem = makeRosterMenuItem(roster)
        weakRosterItem = rosterItem
        menu.addItem(rosterItem)
        menu.addItem(NSMenuItem(title: "Sibling", action: nil, keyEquivalent: ""))
        var checkedExpandedHeight = false

        let delegate = LiveMenuDelegate { tracking in
            guard let window = roster.window else {
                XCTFail("The open menu has no window")
                menu.cancelTrackingWithoutAnimation()
                return
            }
            let initialMenuHeight = window.frame.height
            let row = roster.rowContainers[0]
            let initialRowHeight = row.frame.height

            do {
                let collapsePoint = NSPoint(x: 40, y: row.frame.midY)
                let down = try self.mouseEvent(type: .leftMouseDown, in: roster, localPoint: collapsePoint)
                let up = try self.mouseEvent(type: .leftMouseUp, in: roster, localPoint: collapsePoint)
                window.postEvent(up, atStart: true)
                roster.mouseDown(with: down)
            } catch {
                XCTFail("Could not click to collapse: \(error)")
                menu.cancelTrackingWithoutAnimation()
                return
            }
            XCTAssertTrue(collapseCalls.isEmpty, "Nonzero grace interval must defer collapse until grace elapses")

            tracking.after(0.14) {
                let reduction = initialRowHeight - row.frame.height
                XCTAssertGreaterThan(reduction, 0)
                XCTAssertEqual(roster.window?.frame.height, initialMenuHeight - reduction)

                do {
                    let expandPoint = NSPoint(x: 40, y: row.frame.midY)
                    let down = try self.mouseEvent(type: .leftMouseDown, in: roster, localPoint: expandPoint)
                    let up = try self.mouseEvent(type: .leftMouseUp, in: roster, localPoint: expandPoint)
                    window.postEvent(up, atStart: true)
                    roster.mouseDown(with: down)
                } catch {
                    XCTFail("Could not click to expand: \(error)")
                    menu.cancelTrackingWithoutAnimation()
                    return
                }

                tracking.after(0.14) {
                    XCTAssertEqual(row.frame.height, initialRowHeight)
                    XCTAssertEqual(roster.window?.frame.height, initialMenuHeight)
                    checkedExpandedHeight = true
                    menu.cancelTrackingWithoutAnimation()
                }
            }
        }
        delegate.popUp(menu)

        XCTAssertTrue(checkedExpandedHeight)
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "alpha", collapsed: true),
            CollapseCall(alias: "alpha", collapsed: false),
        ])
    }

    func testKeyboardNavigationOptionReorderVoiceOverAnnouncementAndAccessibilityHelp() throws {
        var selectCalls: [String] = []
        var reorderedCalls: [[String]] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { _ in },
            onReorder: { reorderedCalls.append($0) }
        )

        // Accessibility help mentions reorder actions when move actions exist.
        XCTAssertTrue(
            roster.rowContainers[0].accessibilityHelp()?.contains("Use Move up or Move down actions to reorder.") == true
        )
        XCTAssertTrue(
            roster.rowContainers[0].toolTip?.contains("Drag to reorder") == true
        )

        // Down arrow focuses row 0, second Down focuses row 1.
        roster.keyDown(with: try keyEvent(code: 125))
        XCTAssertEqual(roster.focusedIndex, 0)
        roster.keyDown(with: try keyEvent(code: 125))
        XCTAssertEqual(roster.focusedIndex, 1)

        // Return activates focused row in Legacy mode.
        roster.keyDown(with: try keyEvent(code: 36))
        XCTAssertEqual(selectCalls, ["beta"])

        // Option+Up moves beta from rank #2 to rank #1 and records VoiceOver announcement.
        roster.keyDown(with: try keyEvent(code: 126, modifiers: [.option]))
        XCTAssertEqual(roster.focusedIndex, 0)
        XCTAssertEqual(reorderedCalls, [["beta", "alpha", "gamma"]])
        XCTAssertEqual(roster.lastAccessibilityAnnouncement, "Moved beta to rank #1")
    }

    func testReturnAndSpaceToggleCollapseOnFocusedRow() throws {
        var collapseCalls: [CollapseCall] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360, isEnabled: true, allowsReorder: true,
            onSelect: { _ in XCTFail("Return or Space selected a row") },
            onDoubleClick: { _ in XCTFail("Return or Space pinned a row") },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) },
            onReorder: { _ in XCTFail("Return or Space reordered the roster") }
        )
        roster.keyDown(with: try keyEvent(code: 125))
        roster.keyDown(with: try keyEvent(code: 125))
        XCTAssertEqual(roster.focusedIndex, 1)

        roster.keyDown(with: try keyEvent(code: 36))
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, true])
        XCTAssertEqual(roster.lastAccessibilityAnnouncement, "Collapsed beta")
        XCTAssertEqual(collapseCalls, [CollapseCall(alias: "beta", collapsed: true)])

        roster.keyDown(with: try keyEvent(code: 49))
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, false])
        XCTAssertEqual(roster.lastAccessibilityAnnouncement, "Expanded beta")
        XCTAssertEqual(roster.focusedIndex, 1)
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "beta", collapsed: true),
            CollapseCall(alias: "beta", collapsed: false),
        ])
    }

    func testMenuItemActivationTogglesDefaultAndFocusedRowsOnlyWhenEnabled() throws {
        var collapseCalls: [CollapseCall] = []
        let roster = makeCrossRowClickRoster(
            onDoubleClick: { _ in XCTFail("Menu activation pinned a row") },
            onToggleCollapse: { collapseCalls.append(CollapseCall(alias: $0, collapsed: $1)) }
        )
        let item = makeRosterMenuItem(roster)

        XCTAssertNil(roster.focusedIndex)
        XCTAssertTrue(roster.validateMenuItem(item))
        roster.selectFromMenu(item)
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [true, false])

        roster.keyDown(with: try keyEvent(code: 125))
        roster.keyDown(with: try keyEvent(code: 125))
        XCTAssertEqual(roster.focusedIndex, 1)
        XCTAssertTrue(roster.validateMenuItem(item))
        roster.selectFromMenu(item)
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [true, true])
        XCTAssertEqual(collapseCalls, [
            CollapseCall(alias: "alpha", collapsed: true),
            CollapseCall(alias: "beta", collapsed: true),
        ])

        let disabled = makeCrossRowClickRoster(
            isEnabled: false,
            onDoubleClick: { _ in XCTFail("Disabled menu activation pinned a row") },
            onToggleCollapse: { _, _ in XCTFail("Disabled menu activation toggled collapse") }
        )
        let disabledItem = makeRosterMenuItem(disabled)
        XCTAssertFalse(disabled.validateMenuItem(disabledItem))
        disabled.selectFromMenu(disabledItem)
        XCTAssertEqual(disabled.items.map(\.row.isCollapsed), [false, false])
    }

    func testEscapeCancelsActiveDragWithoutEmittingReorder() throws {
        var reorderedCalls: [[String]] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { _ in },
            onDoubleClick: { _ in },
            onReorder: { reorderedCalls.append($0) }
        )

        let originalOrigins = roster.rowContainers.map(\.frame.origin)
        let row0MidY = roster.rowContainers[0].frame.midY
        let row2MidY = roster.rowContainers[2].frame.midY

        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: row0MidY), eventNumber: 30))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 31))
        XCTAssertTrue(roster.isDragging)

        let escapeKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        roster.keyDown(with: escapeKey)

        XCTAssertFalse(roster.isDragging)
        XCTAssertEqual(roster.items.map(\.alias), ["alpha", "beta", "gamma"])
        XCTAssertEqual(roster.rowContainers.map(\.frame.origin), originalOrigins)
        XCTAssertTrue(roster.rowContainers.allSatisfy { !$0.currentRow.isDragging })

        // Releasing mouse after Escape cancel must not emit a reorder.
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: row2MidY), eventNumber: 32))
        XCTAssertTrue(reorderedCalls.isEmpty)
    }

    func testSynchronizeToMenuWidthWidensRosterAndAllChildRows() {
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 340,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { _ in },
            onDoubleClick: { _ in },
            onReorder: { _ in }
        )

        XCTAssertEqual(roster.frame.width, 340)
        roster.synchronizeToMenuWidth(430)

        XCTAssertEqual(roster.frame.width, 430)
        var expectedY: CGFloat = 0
        for container in roster.rowContainers {
            XCTAssertEqual(container.frame.width, 430)
            XCTAssertEqual(container.subviews.first?.frame.width, 430)
            XCTAssertEqual(container.frame.minY, expectedY)
            expectedY += container.frame.height
        }
        XCTAssertEqual(roster.frame.height, expectedY)
    }

    func testVoiceOverMoveUpAndMoveDownActionsReorderAndUpdateRanks() throws {
        var reorderedCalls: [[String]] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta", "gamma"]),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            onSelect: { _ in },
            onDoubleClick: { _ in },
            onReorder: { reorderedCalls.append($0) }
        )

        XCTAssertFalse(roster.isAccessibilityElement())
        XCTAssertEqual(roster.accessibilityChildren()?.count, 3)

        XCTAssertEqual(
            roster.rowContainers[0].accessibilityCustomActions()?.map(\.name),
            ["Pin manual override", "Move down in ranking"]
        )
        XCTAssertEqual(
            roster.rowContainers[1].accessibilityCustomActions()?.map(\.name),
            ["Pin manual override", "Move up in ranking", "Move down in ranking"]
        )
        XCTAssertEqual(
            roster.rowContainers[2].accessibilityCustomActions()?.map(\.name),
            ["Pin manual override", "Move up in ranking"]
        )

        // Move "alpha" down from index 0 -> index 1.
        let moveDown = try XCTUnwrap(
            roster.rowContainers[0].accessibilityCustomActions()?.first(where: { $0.name == "Move down in ranking" })
        )
        XCTAssertTrue(invokeAccessibilityCustomAction(moveDown))

        XCTAssertEqual(reorderedCalls, [["beta", "alpha", "gamma"]])
        XCTAssertEqual(roster.items.map(\.alias), ["beta", "alpha", "gamma"])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.rank), [1, 2, 3])
        XCTAssertEqual(
            roster.rowContainers[0].accessibilityCustomActions()?.map(\.name),
            ["Pin manual override", "Move down in ranking"]
        )
        XCTAssertEqual(
            roster.rowContainers[1].accessibilityCustomActions()?.map(\.name),
            ["Pin manual override", "Move up in ranking", "Move down in ranking"]
        )

        // Move "gamma" up from index 2 -> index 1.
        let moveUp = try XCTUnwrap(
            roster.rowContainers[2].accessibilityCustomActions()?.first(where: { $0.name == "Move up in ranking" })
        )
        XCTAssertTrue(invokeAccessibilityCustomAction(moveUp))

        XCTAssertEqual(reorderedCalls, [["beta", "alpha", "gamma"], ["beta", "gamma", "alpha"]])
        XCTAssertEqual(roster.items.map(\.alias), ["beta", "gamma", "alpha"])
        XCTAssertEqual(roster.rowContainers.map(\.currentRow.rank), [1, 2, 3])
    }

    func testDisabledRosterBlocksDragClickDoubleClickKeyboardAndCustomActions() throws {
        var reorderedCalls: [[String]] = []
        var selectCalls: [String] = []
        var doubleClickCalls: [String] = []
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], isEnabled: false, allowsSingleClick: true),
            width: 360,
            isEnabled: false,
            allowsReorder: true,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { doubleClickCalls.append($0) },
            onToggleCollapse: { _, _ in XCTFail("A disabled roster toggled collapse") },
            onReorder: { reorderedCalls.append($0) }
        )

        XCTAssertFalse(roster.acceptsFirstResponder)
        for container in roster.rowContainers {
            XCTAssertTrue(container.accessibilityCustomActions()?.isEmpty ?? true)
            XCTAssertFalse(container.accessibilityPerformPress())
        }

        let row0MidY = roster.rowContainers[0].frame.midY
        let row1MidY = roster.rowContainers[1].frame.midY

        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), eventNumber: 40))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 30, y: row1MidY), eventNumber: 41))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 30, y: row1MidY), eventNumber: 42))
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), clickCount: 2, eventNumber: 43))
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), eventNumber: 44))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), eventNumber: 45))
        roster.keyDown(with: try keyEvent(code: 125))
        roster.keyDown(with: try keyEvent(code: 36))
        roster.keyDown(with: try keyEvent(code: 49))

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertNil(roster.focusedIndex)
        XCTAssertNil(roster.lastAccessibilityAnnouncement)
        XCTAssertEqual(roster.items.map(\.row.isCollapsed), [false, false])
        XCTAssertTrue(reorderedCalls.isEmpty)
        XCTAssertTrue(selectCalls.isEmpty)
        XCTAssertTrue(doubleClickCalls.isEmpty)
    }

    // MARK: - GatewayAccountListPresentation & GatewayMenuPresentation

    func testSameEmailPlusAndTeamDisambiguateIdentityAndSearchMatchesTeam() throws {
        let plus = GatewayAccount(
            id: "codex-plus",
            provider: "codex",
            email: "member@example.test",
            priority: 10,
            planType: "plus"
        )
        let team = GatewayAccount(
            id: "codex-team",
            provider: "codex",
            email: "Member@example.test",
            priority: 20,
            planType: "team"
        )
        let soloPlus = GatewayAccount(
            id: "codex-solo-plus",
            provider: "codex",
            email: "solo@example.test",
            priority: 5,
            planType: "plus"
        )
        let soloTeam = GatewayAccount(
            id: "codex-solo-team",
            provider: "codex",
            email: "org@example.test",
            priority: 15,
            planType: "team"
        )

        let peers = [plus, team, soloPlus, soloTeam]
        XCTAssertEqual(GatewayAccountListPresentation.planBadge(plus), "Plus")
        XCTAssertEqual(GatewayAccountListPresentation.planBadge(team), "Team")
        XCTAssertEqual(
            GatewayAccountListPresentation.disambiguatedIdentity(plus, among: peers),
            "member@example.test · Plus"
        )
        XCTAssertEqual(
            GatewayAccountListPresentation.disambiguatedIdentity(team, among: peers),
            "Member@example.test · Team"
        )
        XCTAssertEqual(
            GatewayAccountListPresentation.disambiguatedIdentity(soloPlus, among: peers),
            "solo@example.test"
        )
        XCTAssertEqual(
            GatewayAccountListPresentation.disambiguatedIdentity(soloTeam, among: peers),
            "org@example.test · Team"
        )

        // Search for "team" matches only Team accounts.
        let teamMatches = GatewayAccountListPresentation.groups(peers, search: "team")
        let matchedIDs = teamMatches.flatMap { $0.accounts.map(\.id) }
        XCTAssertEqual(matchedIDs, ["codex-team", "codex-solo-team"])
    }

    func testAllProvidersSortByPriorityDescendingWithEmailTieBreak() throws {
        let lowCodex = GatewayAccount(
            id: "c-low",
            provider: "codex",
            email: "alpha@example.test",
            priority: 1,
            planType: "plus"
        )
        let highCodex = GatewayAccount(
            id: "c-high",
            provider: "codex",
            email: "zeta@example.test",
            priority: 100,
            planType: "team"
        )
        let tieCodexTeam = GatewayAccount(
            id: "c-tie-team",
            provider: "codex",
            email: "mid@example.test",
            priority: 50,
            planType: "team"
        )
        let tieCodexPlus = GatewayAccount(
            id: "c-tie-plus",
            provider: "codex",
            email: "mid@example.test",
            priority: 50,
            planType: "plus"
        )
        let claudeBeta = GatewayAccount(
            id: "cl-beta",
            provider: "claude",
            email: "beta@example.test",
            priority: 99
        )
        let claudeAlpha = GatewayAccount(
            id: "cl-alpha",
            provider: "claude",
            email: "alpha@example.test",
            priority: 1
        )

        let all = [lowCodex, highCodex, tieCodexTeam, tieCodexPlus, claudeBeta, claudeAlpha]
        let listGroups = GatewayAccountListPresentation.groups(all)
        let codexListGroup = try XCTUnwrap(listGroups.first(where: { $0.provider == "codex" }))
        let claudeListGroup = try XCTUnwrap(listGroups.first(where: { $0.provider == "claude" }))

        XCTAssertEqual(
            codexListGroup.accounts.map(\.id),
            ["c-high", "c-tie-plus", "c-tie-team", "c-low"]
        )
        XCTAssertEqual(
            claudeListGroup.accounts.map(\.id),
            ["cl-beta", "cl-alpha"]
        )

        for provider in ["codex", "claude", "antigravity"] {
            let accounts = [
                GatewayAccount(id: "tie-zeta", provider: provider, email: "Zeta@example.test", priority: 1),
                GatewayAccount(id: "tie-alpha", provider: provider, email: "alpha@example.test", priority: 1),
                GatewayAccount(id: "high", provider: provider, email: "zz-high@example.test", priority: 99),
            ]
            let expected = ["high", "tie-alpha", "tie-zeta"]
            let listGroup = try XCTUnwrap(GatewayAccountListPresentation.groups(accounts).first)
            XCTAssertEqual(listGroup.accounts.map(\.id), expected, provider)
            let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: accounts)
            let menuGroup = try XCTUnwrap(GatewayMenuPresentation(snapshot).groups.first)
            XCTAssertEqual(menuGroup.accounts.map(\.id), expected, provider)
        }

        XCTAssertEqual(
            GatewayMenuPresentation.embeddedRosterCaption,
            "Click to collapse · drag to rank · double-click to pin."
        )
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: all)
        let menuPresentation = GatewayMenuPresentation(snapshot, phase: .running, engine: .gateway)
        let codexMenuGroup = try XCTUnwrap(menuPresentation.groups.first(where: { $0.provider == "codex" }))
        XCTAssertEqual(
            codexMenuGroup.accounts.map(\.id),
            ["c-high", "c-tie-plus", "c-tie-team", "c-low"]
        )
        let claudeMenuGroup = try XCTUnwrap(menuPresentation.groups.first(where: { $0.provider == "claude" }))
        XCTAssertEqual(claudeMenuGroup.accounts.map(\.id), ["cl-beta", "cl-alpha"])

        // Menu items show disambiguated identities for same-email Plus & Team accounts.
        let menu = NSMenu()
        menuPresentation.append(to: menu)
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("mid@example.test · Plus"))
        XCTAssertTrue(titles.contains("mid@example.test · Team"))
        XCTAssertTrue(titles.contains("zeta@example.test · Team"))
        XCTAssertTrue(titles.contains("alpha@example.test"))
    }

    func testEscapeDuringLegacyDoubleClickGraceFiresPointerTrackingEndedOnceAndCancelsClick() async throws {
        var selectCalls: [String] = []
        var trackingEndedCount = 0
        let roster = MenuAccountRosterView(
            items: makeItems(aliases: ["alpha", "beta"], allowsSingleClick: true),
            width: 360,
            isEnabled: true,
            allowsReorder: true,
            doubleClickGraceInterval: 0.05,
            onSelect: { selectCalls.append($0) },
            onDoubleClick: { _ in },
            onReorder: { _ in }
        )
        roster.onPointerTrackingEnded = { trackingEndedCount += 1 }

        let targetY = roster.rowContainers[0].frame.midY
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 1, eventNumber: 300))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 40, y: targetY), clickCount: 1, eventNumber: 301))
        XCTAssertTrue(roster.isTrackingPointer)
        XCTAssertEqual(trackingEndedCount, 0)

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        roster.keyDown(with: esc)

        XCTAssertFalse(roster.isTrackingPointer)
        XCTAssertEqual(trackingEndedCount, 1, "Escape during single-click grace must flush queued menu rebuilds once")

        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertTrue(selectCalls.isEmpty)
        XCTAssertEqual(trackingEndedCount, 1)
    }
}
