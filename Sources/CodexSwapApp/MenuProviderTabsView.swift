import AppKit
import SwiftUI

/// One provider tab in the status-menu roster tab strip (Codex, Antigravity, Claude, ...).
struct MenuProviderTab: Equatable, Identifiable {
    let providerID: String
    let title: String
    let accountCount: Int
    let activeCount: Int

    var id: String { providerID }

    var badgeText: String { "\(max(0, accountCount))" }

    var accessibilityLabel: String {
        let total = max(0, accountCount)
        let active = min(max(0, activeCount), total)
        let noun = total == 1 ? "account" : "accounts"
        return "\(title), \(active) active of \(total) \(noun)"
    }
}

/// Pure geometry for the tab strip. AppKit hit-testing and SwiftUI rendering both read
/// these frames so a click always lands on exactly the tab that is drawn under it.
enum MenuProviderTabLayout {
    static let height: CGFloat = 32
    static let horizontalInset: CGFloat = 10
    static let verticalInset: CGFloat = 5
    static let trackPadding: CGFloat = 2
    static let segmentSpacing: CGFloat = 2
    static let segmentHorizontalPadding: CGFloat = 8
    static let titleBadgeSpacing: CGFloat = 4
    static let minimumSegmentWidth: CGFloat = 40
    static let titleFontSize: CGFloat = 11
    static let badgeFontSize: CGFloat = 9.5
    static let badgeHorizontalPadding: CGFloat = 4
    static let activeDotSize: CGFloat = 5

    static var trackHeight: CGFloat { height - verticalInset * 2 }
    static var segmentHeight: CGFloat { trackHeight - trackPadding * 2 }

    @MainActor
    static func naturalWidth(for tab: MenuProviderTab) -> CGFloat {
        let titleFont = NSFont.systemFont(ofSize: titleFontSize, weight: .semibold)
        let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: badgeFontSize, weight: .semibold)
        let titleWidth = ceil((tab.title as NSString).size(withAttributes: [.font: titleFont]).width)
        let badgeWidth = ceil((tab.badgeText as NSString).size(withAttributes: [.font: badgeFont]).width)
            + badgeHorizontalPadding * 2
        let dotWidth = tab.activeCount > 0 ? activeDotSize + titleBadgeSpacing : 0
        return dotWidth + titleWidth + titleBadgeSpacing + badgeWidth + segmentHorizontalPadding * 2
    }

    /// Segment frames in the tab bar's flipped coordinate space. Segments grow
    /// proportionally to fill the track; when the natural widths overflow, they shrink
    /// toward `minimumSegmentWidth` and titles truncate with a tail ellipsis.
    @MainActor
    static func segmentFrames(for tabs: [MenuProviderTab], totalWidth: CGFloat) -> [CGRect] {
        guard !tabs.isEmpty else { return [] }
        let trackWidth = max(0, totalWidth - horizontalInset * 2)
        let available = max(0, trackWidth - trackPadding * 2 - segmentSpacing * CGFloat(tabs.count - 1))
        let natural = tabs.map(naturalWidth(for:))
        let widths = distribute(natural: natural, available: available, minimum: minimumSegmentWidth)
        var frames: [CGRect] = []
        frames.reserveCapacity(tabs.count)
        var x = horizontalInset + trackPadding
        let y = verticalInset + trackPadding
        for width in widths {
            frames.append(CGRect(x: x, y: y, width: width, height: segmentHeight))
            x += width + segmentSpacing
        }
        return frames
    }

    static func distribute(natural: [CGFloat], available: CGFloat, minimum: CGFloat) -> [CGFloat] {
        guard !natural.isEmpty else { return [] }
        let naturalTotal = natural.reduce(0, +)
        guard naturalTotal > 0, available > 0 else {
            return Array(repeating: max(0, available / CGFloat(natural.count)), count: natural.count)
        }
        if naturalTotal <= available {
            let extra = (available - naturalTotal) / CGFloat(natural.count)
            return natural.map { floor($0 + extra) }
        }
        let floorWidth = min(minimum, available / CGFloat(natural.count))
        let shrinkable = natural.map { max(0, $0 - floorWidth) }
        let shrinkableTotal = shrinkable.reduce(0, +)
        let overflow = naturalTotal - available
        guard shrinkableTotal > 0 else {
            return Array(repeating: floor(available / CGFloat(natural.count)), count: natural.count)
        }
        let ratio = min(1, overflow / shrinkableTotal)
        return zip(natural, shrinkable).map { width, slack in floor(width - slack * ratio) }
    }

    static func index(at point: CGPoint, in frames: [CGRect]) -> Int? {
        frames.firstIndex { $0.insetBy(dx: -segmentSpacing / 2, dy: -trackPadding).contains(point) }
    }
}

/// Compact segmented provider strip drawn inside the status menu.
struct MenuProviderTabBar: View {
    let tabs: [MenuProviderTab]
    let selectedProviderID: String?
    let segmentFrames: [CGRect]
    var hoveredIndex: Int? = nil
    var pressedIndex: Int? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
                .frame(height: MenuProviderTabLayout.trackHeight)
                .padding(.horizontal, MenuProviderTabLayout.horizontalInset)
                .padding(.top, MenuProviderTabLayout.verticalInset)
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                if segmentFrames.indices.contains(index) {
                    let frame = segmentFrames[index]
                    segment(
                        for: tab,
                        isSelected: tab.providerID == selectedProviderID,
                        isHovered: hoveredIndex == index,
                        isPressed: pressedIndex == index
                    )
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: MenuProviderTabLayout.height, maxHeight: MenuProviderTabLayout.height, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func segment(for tab: MenuProviderTab, isSelected: Bool, isHovered: Bool, isPressed: Bool) -> some View {
        let fill: Color = isSelected
            ? Color.accentColor.opacity(isPressed ? 0.24 : 0.16)
            : Color.primary.opacity(isPressed ? 0.12 : (isHovered ? 0.07 : 0))
        HStack(spacing: MenuProviderTabLayout.titleBadgeSpacing) {
            if tab.activeCount > 0 {
                Circle()
                    .fill(Color.green)
                    .frame(width: MenuProviderTabLayout.activeDotSize, height: MenuProviderTabLayout.activeDotSize)
                    .fixedSize()
                    .layoutPriority(2)
            }
            Text(tab.title)
                .font(.system(size: MenuProviderTabLayout.titleFontSize, weight: .semibold))
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.78))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(tab.badgeText)
                .font(.system(size: MenuProviderTabLayout.badgeFontSize, weight: .semibold).monospacedDigit())
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, MenuProviderTabLayout.badgeHorizontalPadding)
                .padding(.vertical, 1)
                .background(
                    Capsule().fill((isSelected ? Color.accentColor : Color.primary).opacity(isSelected ? 0.16 : 0.08))
                )
                .fixedSize()
                .layoutPriority(2)
        }
        .padding(.horizontal, MenuProviderTabLayout.segmentHorizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(fill)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
    }
}

/// VoiceOver element for one provider tab; pressing it selects the provider.
@MainActor
final class MenuProviderTabAccessibilityElement: NSAccessibilityElement {
    private nonisolated let onPress: @MainActor @Sendable () -> Void

    init(tab: MenuProviderTab, isSelected: Bool, onPress: @escaping @MainActor @Sendable () -> Void) {
        self.onPress = onPress
        super.init()
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(tab.accessibilityLabel)
        setAccessibilityValue(isSelected ? 1 : 0)
        setAccessibilitySelected(isSelected)
        setAccessibilityHelp(isSelected ? "Selected provider" : "Press to show \(tab.title) accounts")
    }

    override func accessibilityPerformPress() -> Bool {
        let action = onPress
        MainActor.assumeIsolated { action() }
        return true
    }
}

/// AppKit host for `MenuProviderTabBar`. It owns hit-testing and event tracking so a
/// tab switch fires on mouse-up inside the tab without ever dismissing the open NSMenu.
@MainActor
final class MenuProviderTabBarView: NSView, MenuWidthSynchronizable {
    override var isFlipped: Bool { true }

    private(set) var tabs: [MenuProviderTab]
    private(set) var selectedProviderID: String?
    private(set) var segmentFrames: [CGRect] = []
    private let hostingView: NSHostingView<MenuProviderTabBar>
    private var hoveredIndex: Int?
    private var pressedIndex: Int?
    private var trackingIndex: Int?
    private var accessibilityElements: [MenuProviderTabAccessibilityElement] = []

    var onSelectProvider: ((String) -> Void)?
    var onWillBeginTracking: (() -> Void)?
    var onPointerTrackingEnded: (() -> Void)?
    var isTrackingPointer: Bool { trackingIndex != nil }

    init(tabs: [MenuProviderTab], selectedProviderID: String?, width: CGFloat = 360) {
        self.tabs = tabs
        self.selectedProviderID = selectedProviderID
        let finalWidth = max(280, min(width, 400))
        let frames = MenuProviderTabLayout.segmentFrames(for: tabs, totalWidth: finalWidth)
        self.segmentFrames = frames
        let hosting = NSHostingView(rootView: MenuProviderTabBar(
            tabs: tabs,
            selectedProviderID: selectedProviderID,
            segmentFrames: frames
        ))
        hosting.sizingOptions = []
        self.hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: finalWidth, height: MenuProviderTabLayout.height))
        autoresizingMask = [.width]
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Account providers")
        rebuildAccessibilityElements()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize { frame.size }

    override var acceptsFirstResponder: Bool { !tabs.isEmpty }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, NSPointInRect(point, frame) else { return nil }
        return self
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        let frames = MenuProviderTabLayout.segmentFrames(for: tabs, totalWidth: bounds.width)
        if frames != segmentFrames {
            segmentFrames = frames
            render()
        }
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        setFrameSize(NSSize(width: width, height: MenuProviderTabLayout.height))
        segmentFrames = MenuProviderTabLayout.segmentFrames(for: tabs, totalWidth: width)
        render()
        layoutSubtreeIfNeeded()
    }

    func update(tabs: [MenuProviderTab], selectedProviderID: String?) {
        self.tabs = tabs
        self.selectedProviderID = selectedProviderID
        segmentFrames = MenuProviderTabLayout.segmentFrames(for: tabs, totalWidth: bounds.width > 0 ? bounds.width : frame.width)
        if let hoveredIndex, !tabs.indices.contains(hoveredIndex) { self.hoveredIndex = nil }
        render()
    }

    func setSelectedProviderID(_ providerID: String?) {
        guard providerID != selectedProviderID else { return }
        selectedProviderID = providerID
        render()
    }

    /// Clears hover/press visuals and abandons any in-flight press.
    func cancelPendingInteractions() {
        let wasTracking = trackingIndex != nil
        trackingIndex = nil
        pressedIndex = nil
        hoveredIndex = nil
        render()
        if wasTracking { onPointerTrackingEnded?() }
    }

    private func render() {
        hostingView.rootView = MenuProviderTabBar(
            tabs: tabs,
            selectedProviderID: selectedProviderID,
            segmentFrames: segmentFrames,
            hoveredIndex: hoveredIndex,
            pressedIndex: pressedIndex
        )
        toolTip = hoveredIndex.flatMap { tabs.indices.contains($0) ? tabs[$0].accessibilityLabel : nil }
        rebuildAccessibilityElements()
    }

    private func rebuildAccessibilityElements() {
        accessibilityElements = tabs.enumerated().map { index, tab in
            let providerID = tab.providerID
            let element = MenuProviderTabAccessibilityElement(
                tab: tab,
                isSelected: providerID == selectedProviderID
            ) { [weak self] in
                self?.commitSelection(providerID)
            }
            element.setAccessibilityParent(self)
            if segmentFrames.indices.contains(index) {
                element.setAccessibilityFrameInParentSpace(segmentFrames[index])
            }
            return element
        }
    }

    override func accessibilityChildren() -> [Any]? { accessibilityElements }

    // MARK: Pointer handling

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelPendingInteractions()
        }
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }

    override func mouseExited(with event: NSEvent) {
        guard trackingIndex == nil, hoveredIndex != nil else { return }
        hoveredIndex = nil
        render()
    }

    private func updateHover(with event: NSEvent) {
        guard trackingIndex == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let next = MenuProviderTabLayout.index(at: point, in: segmentFrames)
        guard next != hoveredIndex else { return }
        hoveredIndex = next
        render()
    }

    override func mouseDown(with event: NSEvent) {
        onWillBeginTracking?()
        let point = convert(event.locationInWindow, from: nil)
        beginPress(at: point)
        guard trackingIndex != nil else {
            onPointerTrackingEnded?()
            return
        }
        guard let window else { return }
        // NSMenu runs its own event loop; track the press locally in `.eventTracking`
        // so the matching mouse-up selects the tab instead of closing the menu.
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .rightMouseDown, .keyDown],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { [weak self] trackedEvent, stop in
            guard let self, let trackedEvent, self.trackingIndex != nil else {
                stop.pointee = true
                return
            }
            switch trackedEvent.type {
            case .leftMouseDragged:
                self.continuePress(at: self.convert(trackedEvent.locationInWindow, from: nil))
            case .leftMouseUp:
                self.finishPress(at: self.convert(trackedEvent.locationInWindow, from: nil))
                stop.pointee = true
            case .rightMouseDown:
                self.cancelPendingInteractions()
                stop.pointee = true
            case .keyDown:
                if trackedEvent.keyCode == 53 {
                    self.cancelPendingInteractions()
                    stop.pointee = true
                }
            default:
                break
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingIndex != nil else { return }
        continuePress(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingIndex != nil else { return }
        finishPress(at: convert(event.locationInWindow, from: nil))
    }

    private func beginPress(at point: NSPoint) {
        guard let index = MenuProviderTabLayout.index(at: point, in: segmentFrames) else { return }
        trackingIndex = index
        pressedIndex = index
        hoveredIndex = index
        render()
    }

    private func continuePress(at point: NSPoint) {
        guard let trackingIndex, segmentFrames.indices.contains(trackingIndex) else { return }
        let inside = MenuProviderTabLayout.index(at: point, in: segmentFrames) == trackingIndex
        let nextPressed: Int? = inside ? trackingIndex : nil
        guard nextPressed != pressedIndex else { return }
        pressedIndex = nextPressed
        render()
    }

    private func finishPress(at point: NSPoint) {
        guard let index = trackingIndex else { return }
        pressedIndex = nil
        let releasedInside = MenuProviderTabLayout.index(at: point, in: segmentFrames) == index
        hoveredIndex = MenuProviderTabLayout.index(at: point, in: segmentFrames)
        if releasedInside, tabs.indices.contains(index) {
            commitSelection(tabs[index].providerID)
        } else {
            render()
        }
        // A pointer selection stays in tracking until its selection callback returns.
        guard trackingIndex != nil else { return }
        trackingIndex = nil
        onPointerTrackingEnded?()
    }

    private func commitSelection(_ providerID: String) {
        selectedProviderID = providerID
        render()
        onSelectProvider?(providerID)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: // Left arrow
            selectAdjacentTab(delta: -1)
        case 124: // Right arrow
            selectAdjacentTab(delta: 1)
        default:
            super.keyDown(with: event)
        }
    }

    func selectAdjacentTab(delta: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.providerID == selectedProviderID } ?? 0
        let next = min(max(0, current + delta), tabs.count - 1)
        guard next != current || selectedProviderID == nil else { return }
        commitSelection(tabs[next].providerID)
    }
}
