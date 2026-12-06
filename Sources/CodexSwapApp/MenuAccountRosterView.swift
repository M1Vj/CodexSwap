import AppKit
import QuartzCore

/// Pure, unit-testable drag state machine for direct menu-bar account ranking.
struct MenuRosterDragSession: Equatable, Sendable {
    static let dragThreshold: CGFloat = 5.0

    let startIndex: Int
    let startY: CGFloat
    var isDragging: Bool
    var currentTargetIndex: Int

    init(startIndex: Int, startY: CGFloat, isDragging: Bool = false, currentTargetIndex: Int? = nil) {
        self.startIndex = startIndex
        self.startY = startY
        self.isDragging = isDragging
        self.currentTargetIndex = currentTargetIndex ?? startIndex
    }

    mutating func update(pointerY: CGFloat, draggedHeight: CGFloat, slotHeights: [CGFloat]) -> Bool {
        guard !slotHeights.isEmpty else { return false }
        if !isDragging {
            guard abs(pointerY - startY) >= Self.dragThreshold else { return false }
            isDragging = true
        }
        let clampedStart = min(max(0, startIndex), slotHeights.count - 1)
        let initialTopY = slotHeights.prefix(clampedStart).reduce(0, +)
        let totalHeight = slotHeights.reduce(0, +)
        let maxTopY = max(0, totalHeight - draggedHeight)
        let clampedTopY = min(max(0, initialTopY + (pointerY - startY)), maxTopY)
        let draggedMidY = clampedTopY + draggedHeight / 2
        currentTargetIndex = Self.targetIndex(
            forDraggedMidY: draggedMidY,
            slotHeights: slotHeights,
            startIndex: clampedStart
        )
        return true
    }

    static func targetIndex(forDraggedMidY midY: CGFloat, slotHeights: [CGFloat], startIndex: Int) -> Int {
        guard slotHeights.count > 1 else { return 0 }
        let clampedStart = min(max(0, startIndex), slotHeights.count - 1)
        let draggedHeight = slotHeights[clampedStart]
        var siblingHeights = slotHeights
        siblingHeights.remove(at: clampedStart)

        var prefix: CGFloat = 0
        for (index, siblingHeight) in siblingHeights.enumerated() {
            let threshold = prefix + (siblingHeight + draggedHeight) / 2
            if midY < threshold {
                return index
            }
            prefix += siblingHeight
        }
        return slotHeights.count - 1
    }

    static func reordered<T>(_ items: [T], from: Int, to: Int) -> [T] {
        guard items.indices.contains(from) else { return items }
        let clampedTo = min(max(0, to), items.count - 1)
        guard from != clampedTo else { return items }
        var copy = items
        let moved = copy.remove(at: from)
        copy.insert(moved, at: clampedTo)
        return copy
    }

    static func slotOrigins(heights: [CGFloat], draggingFrom: Int?, targetIndex: Int?) -> [CGFloat] {
        guard !heights.isEmpty else { return [] }
        let visualOrder: [Int]
        if let from = draggingFrom, let target = targetIndex, heights.indices.contains(from) {
            visualOrder = reordered(Array(heights.indices), from: from, to: target)
        } else {
            visualOrder = Array(heights.indices)
        }

        var origins = Array(repeating: CGFloat(0), count: heights.count)
        var y: CGFloat = 0
        for originalIndex in visualOrder {
            origins[originalIndex] = y
            y += heights[originalIndex]
        }
        return origins
    }
}

struct MenuRosterItem {
    let alias: String
    let row: MenuAccountRow
}

/// Interactive AppKit container hosting a vertical stack of `MenuRowContainer` rows
/// inside a single `NSMenuItem` so users can drag-reorder accounts directly in the
/// menu bar without dismissing the menu.
@MainActor
final class MenuAccountRosterView: NSView, MenuWidthSynchronizable {
    override var isFlipped: Bool { true }

    private(set) var items: [MenuRosterItem]
    private(set) var rowContainers: [MenuRowContainer] = []
    private(set) var focusedIndex: Int?
    private(set) var lastAccessibilityAnnouncement: String?
    private let isEnabled: Bool
    private let allowsReorder: Bool
    private let doubleClickGraceInterval: TimeInterval
    private let onSelect: (String) -> Void
    private let onDoubleClick: ((String) -> Void)?
    private let onReorder: ([String]) -> Void

    private let dropIndicatorLayer = CALayer()
    private var dragSession: MenuRosterDragSession?
    private var pressOffsetInRow: CGFloat = 0
    private nonisolated(unsafe) var cursorPushed = false
    private var hoveredIndex: Int?
    private nonisolated(unsafe) var pendingSingleClickTask: Task<Void, Never>?
    private var singleClickGeneration: UInt64 = 0

    var onDragStateChanged: ((Bool) -> Void)?
    var onPointerTrackingEnded: (() -> Void)?
    var isDragging: Bool { dragSession?.isDragging == true }
    var isTrackingPointer: Bool { dragSession != nil || isDragging || pendingSingleClickTask != nil }

    init(
        items: [MenuRosterItem],
        width: CGFloat,
        isEnabled: Bool,
        allowsReorder: Bool,
        doubleClickGraceInterval: TimeInterval = NSEvent.doubleClickInterval,
        onSelect: @escaping (String) -> Void,
        onDoubleClick: ((String) -> Void)?,
        onReorder: @escaping ([String]) -> Void
    ) {
        self.items = items
        self.isEnabled = isEnabled
        self.allowsReorder = allowsReorder
        self.doubleClickGraceInterval = doubleClickGraceInterval
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.onReorder = onReorder

        let initialWidth = max(280, min(width, 400))
        super.init(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 1))
        autoresizingMask = [.width]
        autoresizesSubviews = false
        wantsLayer = true

        dropIndicatorLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        dropIndicatorLayer.cornerRadius = 1
        dropIndicatorLayer.isHidden = true
        dropIndicatorLayer.zPosition = 50
        layer?.addSublayer(dropIndicatorLayer)

        var containers: [MenuRowContainer] = []
        containers.reserveCapacity(items.count)
        for item in items {
            let alias = item.alias
            let doubleClickHandler: (() -> Void)? = onDoubleClick == nil ? nil : { [weak self] in
                self?.onDoubleClick?(alias)
            }
            let container = MenuRowContainer(
                row: item.row,
                width: initialWidth,
                isEnabled: isEnabled,
                onSelect: { [weak self] in self?.onSelect(alias) },
                onDoubleClick: doubleClickHandler
            )
            container.forwardsEventsToParentRoster = true
            containers.append(container)
            addSubview(container)
        }
        rowContainers = containers
        refreshMoveActions()

        let totalHeight = rowContainers.reduce(CGFloat(0)) { $0 + $1.frame.height }
        setFrameSize(NSSize(width: initialWidth, height: max(1, totalHeight)))
        layoutRows(animated: false)

        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    deinit {
        pendingSingleClickTask?.cancel()
        if cursorPushed {
            cursorPushed = false
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    NSCursor.pop()
                }
            } else {
                DispatchQueue.main.async {
                    NSCursor.pop()
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { rowContainers }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, NSPointInRect(point, frame) else { return nil }
        return self
    }

    override func layout() {
        super.layout()
        guard dragSession?.isDragging != true else { return }
        if bounds.width > 0 {
            for container in rowContainers where container.frame.width != bounds.width {
                container.setFrameSize(NSSize(width: bounds.width, height: container.frame.height))
                container.layoutSubtreeIfNeeded()
            }
        }
        layoutRows(animated: false)
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        var y: CGFloat = 0
        for container in rowContainers {
            container.synchronizeToMenuWidth(width)
            container.frame.origin = NSPoint(x: 0, y: y)
            y += container.frame.height
        }
        setFrameSize(NSSize(width: width, height: max(1, y)))
        layoutSubtreeIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dropIndicatorLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelActiveDrag()
            clearHover()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    func setMenuHighlighted(_ highlighted: Bool) {
        if !highlighted {
            clearHover()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let index = rowIndex(atY: point.y) else { return }
        focusedIndex = index

        if event.clickCount >= 2 {
            cancelPendingSingleClick()
            cancelActiveDrag()
            dragSession = nil
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick(items[index].alias)
            } else {
                onPointerTrackingEnded?()
            }
            return
        }

        if event.clickCount == 1 {
            cancelPendingSingleClick()
            let rowFrame = rowContainers[index].frame
            pressOffsetInRow = point.y - rowFrame.minY
            dragSession = MenuRosterDragSession(startIndex: index, startY: point.y)

            if let window {
                window.trackEvents(
                    matching: [.leftMouseDragged, .leftMouseUp, .keyDown, .rightMouseDown],
                    timeout: NSEvent.foreverDuration,
                    mode: .eventTracking
                ) { [weak self] trackedEvent, stop in
                    guard let self, let trackedEvent, self.dragSession != nil else {
                        stop.pointee = true
                        return
                    }
                    switch trackedEvent.type {
                    case .leftMouseDragged:
                        let localPoint = self.convert(trackedEvent.locationInWindow, from: nil)
                        self.handlePointerDragged(at: localPoint)
                    case .leftMouseUp:
                        let localPoint = self.convert(trackedEvent.locationInWindow, from: nil)
                        self.handlePointerUp(at: localPoint, clickCount: trackedEvent.clickCount)
                        stop.pointee = true
                    case .rightMouseDown:
                        self.handleCancelDrag()
                        stop.pointee = true
                    case .keyDown:
                        if trackedEvent.keyCode == 53 {
                            self.handleCancelDrag()
                            stop.pointee = true
                        }
                    default:
                        break
                    }
                }
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        handlePointerDragged(at: point)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        handlePointerUp(at: point, clickCount: event.clickCount)
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 53: // Escape
            if dragSession != nil || pendingSingleClickTask != nil {
                handleCancelDrag()
                return
            }
        case 126: // Up arrow
            if event.modifierFlags.contains(.option), allowsReorder, items.count > 1 {
                if let current = focusedIndex ?? hoveredIndex, current > 0, items.indices.contains(current) {
                    let alias = items[current].alias
                    moveItemByAlias(alias, delta: -1)
                    setKeyboardFocus(current - 1)
                }
                return
            }
            moveKeyboardFocus(delta: -1)
            return
        case 125: // Down arrow
            if event.modifierFlags.contains(.option), allowsReorder, items.count > 1 {
                if let current = focusedIndex ?? hoveredIndex, current < items.count - 1, items.indices.contains(current) {
                    let alias = items[current].alias
                    moveItemByAlias(alias, delta: 1)
                    setKeyboardFocus(current + 1)
                }
                return
            }
            moveKeyboardFocus(delta: 1)
            return
        case 36, 76, 49: // Return, Enter, Space
            if let current = focusedIndex ?? hoveredIndex,
               items.indices.contains(current),
               items[current].row.allowsSingleClickSelection {
                cancelPendingSingleClick()
                onSelect(items[current].alias)
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }

    private func handlePointerDragged(at point: NSPoint) {
        guard isEnabled, allowsReorder, items.count > 1, var session = dragSession else { return }
        let wasDragging = session.isDragging
        let heights = rowContainers.map(\.frame.height)
        guard rowContainers.indices.contains(session.startIndex) else { return }
        let draggedContainer = rowContainers[session.startIndex]

        let active = session.update(
            pointerY: point.y,
            draggedHeight: draggedContainer.frame.height,
            slotHeights: heights
        )
        dragSession = session
        guard active else { return }

        if !wasDragging {
            cancelPendingSingleClick()
            beginDragVisuals(for: session.startIndex)
        }

        let maxTopY = max(0, bounds.height - draggedContainer.frame.height)
        let clampedTopY = min(max(0, point.y - pressOffsetInRow), maxTopY)
        draggedContainer.frame.origin = NSPoint(x: 0, y: clampedTopY)

        let origins = MenuRosterDragSession.slotOrigins(
            heights: heights,
            draggingFrom: session.startIndex,
            targetIndex: session.currentTargetIndex
        )
        if window != nil {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                for (index, container) in rowContainers.enumerated() where index != session.startIndex {
                    let targetOrigin = NSPoint(x: 0, y: origins[index])
                    if container.frame.origin != targetOrigin {
                        container.animator().frame.origin = targetOrigin
                    }
                }
            }
        } else {
            for (index, container) in rowContainers.enumerated() where index != session.startIndex {
                container.frame.origin = NSPoint(x: 0, y: origins[index])
            }
        }

        let indicatorY = max(0, min(bounds.height - 2, origins[session.startIndex]))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropIndicatorLayer.isHidden = false
        dropIndicatorLayer.frame = CGRect(
            x: 8,
            y: indicatorY,
            width: max(0, bounds.width - 16),
            height: 2
        )
        CATransaction.commit()
    }

    private func handlePointerUp(at point: NSPoint, clickCount: Int) {
        guard let session = dragSession else { return }
        dragSession = nil

        if session.isDragging {
            endDragVisuals(for: session.startIndex)
            if session.currentTargetIndex != session.startIndex {
                applyReorder(from: session.startIndex, to: session.currentTargetIndex)
            } else {
                layoutRows(animated: window != nil)
            }
            onDragStateChanged?(false)
            return
        }

        if clickCount == 1,
           rowContainers.indices.contains(session.startIndex),
           items.indices.contains(session.startIndex),
           rowContainers[session.startIndex].frame.contains(point),
           items[session.startIndex].row.allowsSingleClickSelection {
            scheduleOrFireSingleClick(for: items[session.startIndex].alias)
        } else {
            onPointerTrackingEnded?()
        }
    }

    private func handleCancelDrag() {
        cancelActiveDrag()
    }

    func cancelActiveDrag() {
        let hadPendingClick = pendingSingleClickTask != nil
        cancelPendingSingleClick()
        guard let session = dragSession else {
            popCursorIfNeeded()
            if hadPendingClick {
                onPointerTrackingEnded?()
            }
            return
        }
        dragSession = nil
        if session.isDragging {
            endDragVisuals(for: session.startIndex)
            layoutRows(animated: window != nil)
            onDragStateChanged?(false)
        } else {
            popCursorIfNeeded()
            onPointerTrackingEnded?()
        }
    }

    private func scheduleOrFireSingleClick(for alias: String) {
        cancelPendingSingleClick()
        let delay = doubleClickGraceInterval
        guard onDoubleClick != nil, delay > 0 else {
            onSelect(alias)
            onPointerTrackingEnded?()
            return
        }
        let generation = singleClickGeneration
        pendingSingleClickTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled, self.singleClickGeneration == generation else { return }
            self.pendingSingleClickTask = nil
            self.onSelect(alias)
            self.onPointerTrackingEnded?()
        }
    }

    private func cancelPendingSingleClick() {
        singleClickGeneration &+= 1
        pendingSingleClickTask?.cancel()
        pendingSingleClickTask = nil
    }

    private func moveKeyboardFocus(delta: Int) {
        guard !items.isEmpty else { return }
        let nextIndex: Int
        if let current = focusedIndex ?? hoveredIndex {
            nextIndex = min(max(0, current + delta), items.count - 1)
        } else {
            nextIndex = delta >= 0 ? 0 : items.count - 1
        }
        setKeyboardFocus(nextIndex)
    }

    private func setKeyboardFocus(_ index: Int?) {
        focusedIndex = index
        hoveredIndex = index
        for (rowIdx, container) in rowContainers.enumerated() {
            container.setMenuHighlighted(rowIdx == index)
        }
        if let index, rowContainers.indices.contains(index) {
            toolTip = rowContainers[index].toolTip ?? rowContainers[index].currentRow.tooltipSummary
        } else {
            toolTip = nil
        }
    }

    private func beginDragVisuals(for index: Int) {
        onDragStateChanged?(true)
        clearHover()
        if !cursorPushed {
            NSCursor.closedHand.push()
            cursorPushed = true
        }
        guard rowContainers.indices.contains(index) else { return }
        let dragged = rowContainers[index]
        addSubview(dragged, positioned: .above, relativeTo: nil)
        dragged.updateRow(dragged.currentRow.updating(isDragging: true), width: bounds.width)
        dragged.wantsLayer = true
        dragged.layer?.zPosition = 100
        dragged.layer?.shadowColor = NSColor.black.cgColor
        dragged.layer?.shadowOpacity = 0.22
        dragged.layer?.shadowRadius = 6
        dragged.layer?.shadowOffset = CGSize(width: 0, height: -2)
    }

    private func endDragVisuals(for index: Int) {
        popCursorIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropIndicatorLayer.isHidden = true
        CATransaction.commit()

        guard rowContainers.indices.contains(index) else { return }
        let dragged = rowContainers[index]
        dragged.layer?.zPosition = 0
        dragged.layer?.shadowOpacity = 0
        dragged.layer?.shadowRadius = 0
        dragged.layer?.shadowOffset = .zero
        dragged.updateRow(dragged.currentRow.updating(isDragging: false), width: bounds.width)
    }

    private func popCursorIfNeeded() {
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    private func applyReorder(from: Int, to: Int) {
        guard items.indices.contains(from) else { return }
        let clampedTo = min(max(0, to), items.count - 1)
        guard from != clampedTo else {
            layoutRows(animated: window != nil)
            return
        }

        items = MenuRosterDragSession.reordered(items, from: from, to: clampedTo)
        rowContainers = MenuRosterDragSession.reordered(rowContainers, from: from, to: clampedTo)

        for index in items.indices {
            let updatedRow = items[index].row.updating(rank: index + 1, isDragging: false)
            items[index] = MenuRosterItem(alias: items[index].alias, row: updatedRow)
            rowContainers[index].updateRow(updatedRow, width: bounds.width)
        }
        refreshMoveActions()
        let totalHeight = rowContainers.reduce(CGFloat(0)) { $0 + $1.frame.height }
        if frame.height != max(1, totalHeight) {
            setFrameSize(NSSize(width: frame.width, height: max(1, totalHeight)))
        }
        layoutRows(animated: window != nil)
        onReorder(items.map(\.alias))
    }

    private func moveItemByAlias(_ alias: String, delta: Int) {
        guard isEnabled, allowsReorder, items.count > 1,
              let index = items.firstIndex(where: { $0.alias == alias }) else { return }
        let target = index + delta
        guard items.indices.contains(target) else { return }
        applyReorder(from: index, to: target)
        let newRank = target + 1
        let announcement = "Moved \(alias) to rank #\(newRank)"
        lastAccessibilityAnnouncement = announcement
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func refreshMoveActions() {
        let canReorder = isEnabled && allowsReorder && items.count > 1
        for index in rowContainers.indices {
            let alias = items[index].alias
            let moveUp: (() -> Void)? = (canReorder && index > 0)
                ? { [weak self] in self?.moveItemByAlias(alias, delta: -1) }
                : nil
            let moveDown: (() -> Void)? = (canReorder && index < items.count - 1)
                ? { [weak self] in self?.moveItemByAlias(alias, delta: 1) }
                : nil
            rowContainers[index].updateMoveActions(onMoveUp: moveUp, onMoveDown: moveDown)
        }
    }

    private func layoutRows(animated: Bool) {
        let heights = rowContainers.map(\.frame.height)
        let origins = MenuRosterDragSession.slotOrigins(heights: heights, draggingFrom: nil, targetIndex: nil)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                for (index, container) in rowContainers.enumerated() {
                    let targetOrigin = NSPoint(x: 0, y: origins[index])
                    if container.frame.origin != targetOrigin {
                        container.animator().frame.origin = targetOrigin
                    }
                }
            }
        } else {
            for (index, container) in rowContainers.enumerated() {
                container.frame.origin = NSPoint(x: 0, y: origins[index])
            }
        }
    }

    private func rowIndex(atY y: CGFloat) -> Int? {
        for (index, container) in rowContainers.enumerated() {
            if y >= container.frame.minY && y < container.frame.maxY {
                return index
            }
        }
        return nil
    }

    private func updateHover(with event: NSEvent) {
        guard isEnabled, dragSession?.isDragging != true else {
            clearHover()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let nextIndex = bounds.contains(point) ? rowIndex(atY: point.y) : nil
        guard nextIndex != hoveredIndex else { return }
        hoveredIndex = nextIndex
        if let nextIndex {
            focusedIndex = nextIndex
        }
        for (index, container) in rowContainers.enumerated() {
            container.setMenuHighlighted(index == nextIndex)
        }
        toolTip = nextIndex.map { rowContainers[$0].toolTip ?? rowContainers[$0].currentRow.tooltipSummary }
    }

    private func clearHover() {
        hoveredIndex = nil
        for container in rowContainers {
            container.setMenuHighlighted(false)
        }
        toolTip = nil
    }
}
