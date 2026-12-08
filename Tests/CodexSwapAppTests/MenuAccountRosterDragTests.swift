import AppKit
import XCTest
@testable import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuAccountRosterDragTests: XCTestCase {
    private func makeRow(
        rank: Int,
        alias: String,
        isActive: Bool = false,
        isSticky: Bool = false,
        isEnabled: Bool = true,
        allowsSingleClick: Bool = false,
        showDragHandle: Bool = true,
        windows: [UsageWindow] = []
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
            showDragHandle: showDragHandle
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
            windowNumber: 0,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: 0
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

        let row1MidY = roster.rowContainers[1].frame.midY
        roster.mouseDown(with: try mouseEvent(
            type: .leftMouseDown,
            in: roster,
            localPoint: NSPoint(x: 50, y: row1MidY),
            clickCount: 2,
            eventNumber: 10
        ))
        roster.mouseUp(with: try mouseEvent(
            type: .leftMouseUp,
            in: roster,
            localPoint: NSPoint(x: 50, y: row1MidY),
            clickCount: 2,
            eventNumber: 11
        ))

        XCTAssertFalse(roster.isDragging)
        XCTAssertEqual(doubleClickCalls, ["beta"])
        XCTAssertTrue(selectCalls.isEmpty)
        XCTAssertTrue(reorderedCalls.isEmpty)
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

    func testLegacyPendingSingleClickCancelsOnMenuCloseAndDragStart() async throws {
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

        // 2. Starting a drag on another row cancels prior pending single-click.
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
        rosterDrag.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: rosterDrag, localPoint: NSPoint(x: 40, y: row1Y), clickCount: 1, eventNumber: 144))
        rosterDrag.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), eventNumber: 145))
        rosterDrag.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: rosterDrag, localPoint: NSPoint(x: 40, y: row0Y), eventNumber: 146))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(selectCallsDrag.isEmpty)
        XCTAssertEqual(reorderedDrag, [["beta", "alpha"]])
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

        func keyEvent(code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: code
            ))
        }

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

    func testDisabledRosterBlocksDragClickDoubleClickAndCustomActions() throws {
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
            onReorder: { reorderedCalls.append($0) }
        )

        XCTAssertFalse(roster.acceptsFirstResponder)
        for container in roster.rowContainers {
            XCTAssertTrue(container.accessibilityCustomActions()?.isEmpty ?? true)
        }

        let row0MidY = roster.rowContainers[0].frame.midY
        let row1MidY = roster.rowContainers[1].frame.midY

        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), eventNumber: 40))
        roster.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, in: roster, localPoint: NSPoint(x: 30, y: row1MidY), eventNumber: 41))
        roster.mouseUp(with: try mouseEvent(type: .leftMouseUp, in: roster, localPoint: NSPoint(x: 30, y: row1MidY), eventNumber: 42))
        roster.mouseDown(with: try mouseEvent(type: .leftMouseDown, in: roster, localPoint: NSPoint(x: 30, y: row0MidY), clickCount: 2, eventNumber: 43))

        XCTAssertFalse(roster.isDragging)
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

    func testCodexAccountsSortByPriorityDescendingWhileOtherProvidersSortByEmail() throws {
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
            ["cl-alpha", "cl-beta"]
        )

        // GatewayMenuPresentation mirrors priority-descending Codex sorting and updated caption.
        XCTAssertEqual(
            GatewayMenuPresentation.embeddedRosterCaption,
            "Embedded engine — drag to rank · double-click to pin."
        )
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: all)
        let menuPresentation = GatewayMenuPresentation(snapshot, phase: .running, engine: .gateway)
        let codexMenuGroup = try XCTUnwrap(menuPresentation.groups.first(where: { $0.provider == "codex" }))
        XCTAssertEqual(
            codexMenuGroup.accounts.map(\.id),
            ["c-high", "c-tie-plus", "c-tie-team", "c-low"]
        )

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
