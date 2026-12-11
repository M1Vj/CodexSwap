import AppKit
import QuartzCore
import SwiftUI
import SwapKit

// MARK: - Data model

enum MenuRosterEntry {
    case codex(alias: String, row: MenuAccountRow)
    case gateway(memberKey: String, row: MenuGatewayAccountRow)

    var memberKey: String {
        switch self {
        case let .codex(alias, _): alias
        case let .gateway(memberKey, _): memberKey
        }
    }

    var slotKey: String {
        switch self {
        case let .codex(alias, _): "codex:\(alias)"
        case let .gateway(memberKey, _): "gateway:\(memberKey)"
        }
    }

    var rank: Int {
        switch self {
        case let .codex(_, row): row.rank
        case let .gateway(_, row): row.rank
        }
    }

    var isRanked: Bool {
        switch self {
        case .codex: true
        case let .gateway(_, row): row.canManage && row.isRankable
        }
    }

    var isCollapsed: Bool {
        switch self {
        case let .codex(_, row): row.isCollapsed
        case let .gateway(_, row): row.isCollapsed
        }
    }

    var displayName: String {
        switch self {
        case let .codex(alias, _): alias
        case let .gateway(_, row): row.displayIdentity
        }
    }

    @MainActor
    func updating(
        rank: Int? = nil,
        isDragging: Bool? = nil,
        isCollapsed: Bool? = nil,
        isDisabled: Bool? = nil,
        isDisabledByGroup: Bool? = nil,
        isActive: Bool? = nil,
        isSticky: Bool? = nil
    ) -> MenuRosterEntry {
        switch self {
        case let .codex(alias, row):
            return .codex(alias: alias, row: row.updating(rank: rank, isDragging: isDragging, isCollapsed: isCollapsed))
        case let .gateway(memberKey, row):
            return .gateway(memberKey: memberKey, row: row.updating(
                rank: rank,
                isDragging: isDragging,
                isCollapsed: isCollapsed,
                isDisabled: isDisabled,
                isDisabledByGroup: isDisabledByGroup,
                isActive: isActive,
                isSticky: isSticky
            ))
        }
    }

    fileprivate var signature: EntrySignature {
        switch self {
        case let .codex(_, row):
            EntrySignature(rank: row.rank, isCollapsed: row.isCollapsed, isDragging: row.isDragging,
                           isDisabled: false, isDisabledByGroup: false,
                           isActive: row.isActive, isSticky: row.isSticky)
        case let .gateway(_, row):
            EntrySignature(rank: row.rank, isCollapsed: row.isCollapsed, isDragging: row.isDragging,
                           isDisabled: row.isDisabled, isDisabledByGroup: row.isDisabledByGroup,
                           isActive: row.isActive, isSticky: row.isSticky)
        }
    }
}

fileprivate struct EntrySignature: Equatable {
    let rank: Int
    let isCollapsed: Bool
    let isDragging: Bool
    let isDisabled: Bool
    let isDisabledByGroup: Bool
    let isActive: Bool
    let isSticky: Bool
}

struct MenuRosterGroupSection {
    let groupID: UUID?
    let name: String
    var routingEnabled: Bool
    var isCollapsed: Bool
    var entries: [MenuRosterEntry]
    var rankRange: ClosedRange<Int>?
    let showHeader: Bool

    init(
        groupID: UUID?,
        name: String,
        routingEnabled: Bool = true,
        isCollapsed: Bool = false,
        entries: [MenuRosterEntry],
        rankRange: ClosedRange<Int>? = nil,
        showHeader: Bool = true
    ) {
        self.groupID = groupID
        self.name = name
        self.routingEnabled = routingEnabled
        self.isCollapsed = isCollapsed
        self.entries = entries
        self.rankRange = rankRange ?? Self.rankRange(of: entries)
        self.showHeader = showHeader
    }

    var slotKey: String { "group:\(groupID?.uuidString ?? "ungrouped")" }

    static func rankRange(of entries: [MenuRosterEntry]) -> ClosedRange<Int>? {
        let ranks = entries.compactMap { $0.isRanked ? $0.rank : nil }
        guard let lower = ranks.min(), let upper = ranks.max() else { return nil }
        return lower...upper
    }
}

struct MenuProviderPanelData {
    var tab: MenuProviderTab
    var caption: String?
    var isEnabled: Bool
    var allowsReorder: Bool
    var disabledReason: String?
    var sections: [MenuRosterGroupSection]
    var emptyMessage: String

    init(
        tab: MenuProviderTab,
        caption: String? = nil,
        isEnabled: Bool = true,
        allowsReorder: Bool = true,
        disabledReason: String? = nil,
        sections: [MenuRosterGroupSection],
        emptyMessage: String = "No accounts"
    ) {
        self.tab = tab
        self.caption = caption
        self.isEnabled = isEnabled
        self.allowsReorder = allowsReorder
        self.disabledReason = disabledReason
        self.sections = sections
        self.emptyMessage = emptyMessage
    }

    var namedGroupCount: Int { sections.filter { $0.groupID != nil }.count }
}

/// Pure, unit-testable roster mutations. Ranks run top group first, top account first.
@MainActor
enum MenuGroupedRosterModel {
    static func renumbered(_ sections: [MenuRosterGroupSection]) -> [MenuRosterGroupSection] {
        var rank = 1
        return sections.map { section in
            var copy = section
            let start = rank
            copy.entries = section.entries.map { entry in
                guard entry.isRanked else { return entry }
                defer { rank += 1 }
                return entry.updating(rank: rank)
            }
            copy.rankRange = rank > start ? start...(rank - 1) : nil
            return copy
        }
    }

    /// Moves a ranked entry; `insertionIndex` indexes the destination after the entry is removed.
    /// Returns nil for an unranked source, a no-op, or an out-of-range source or section.
    static func movingEntry(
        in sections: [MenuRosterGroupSection],
        fromSection: Int,
        fromIndex: Int,
        toSection: Int,
        insertionIndex: Int
    ) -> [MenuRosterGroupSection]? {
        guard sections.indices.contains(fromSection), sections.indices.contains(toSection),
              sections[fromSection].entries.indices.contains(fromIndex),
              sections[fromSection].entries[fromIndex].isRanked else { return nil }
        var copy = sections
        let moved = copy[fromSection].entries.remove(at: fromIndex)
        let clamped = min(max(0, insertionIndex), copy[toSection].entries.count)
        guard fromSection != toSection || clamped != fromIndex else { return nil }
        let destination = copy[toSection]
        let pausedByGroup = destination.groupID != nil && !destination.routingEnabled
        copy[toSection].entries.insert(moved.updating(isDragging: false, isDisabledByGroup: pausedByGroup), at: clamped)
        return renumbered(copy)
    }

    /// Moves a named group among the named groups; unnamed sections keep their slots.
    static func movingGroup(
        in sections: [MenuRosterGroupSection],
        from sectionIndex: Int,
        toNamedPosition position: Int
    ) -> [MenuRosterGroupSection]? {
        guard sections.indices.contains(sectionIndex), sections[sectionIndex].groupID != nil else { return nil }
        let namedSlots = sections.indices.filter { sections[$0].groupID != nil }
        guard let from = namedSlots.firstIndex(of: sectionIndex) else { return nil }
        var named = namedSlots.map { sections[$0] }
        let moved = named.remove(at: from)
        let clamped = min(max(0, position), named.count)
        guard clamped != from else { return nil }
        named.insert(moved, at: clamped)
        var copy = sections
        for (slot, section) in zip(namedSlots, named) {
            copy[slot] = section
        }
        return renumbered(copy)
    }

    static func sectionInputs(_ sections: [MenuRosterGroupSection]) -> [AccountGroupSectionInput] {
        sections.map { section in
            AccountGroupSectionInput(groupID: section.groupID, memberKeys: section.entries.filter(\.isRanked).map(\.memberKey))
        }
    }
}

// MARK: - Slot views

@MainActor
protocol MenuGroupedRosterSlotView: NSView {
    func setMenuHighlighted(_ highlighted: Bool)
}

extension MenuRowContainer: MenuGroupedRosterSlotView {}

private struct HostedMenuGatewayAccountRow: View {
    let row: MenuGatewayAccountRow

    var body: some View {
        row.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Passive host for a gateway account row; the parent roster owns all pointer handling.
@MainActor
final class MenuGatewayRowContainer: NSView, MenuWidthSynchronizable, MenuGroupedRosterSlotView {
    private(set) var row: MenuGatewayAccountRow
    private let hostingView: NSHostingView<HostedMenuGatewayAccountRow>
    private let rosterEnabled: Bool
    var onToggleCollapse: (() -> Void)?
    var onToggleRouting: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    private var hovering = false {
        didSet { if hovering != oldValue { applyBackground() } }
    }

    static func height(for row: MenuGatewayAccountRow, width: CGFloat) -> CGFloat {
        let minimum = row.isCollapsed ? MenuGatewayAccountRow.collapsedMinimumHeight : MenuGatewayAccountRow.expandedMinimumHeight
        return max(minimum, ceil(NSHostingView(rootView: row.frame(width: width)).fittingSize.height))
    }

    init(row: MenuGatewayAccountRow, width: CGFloat, rosterEnabled: Bool) {
        self.row = row
        self.rosterEnabled = rosterEnabled
        let hosting = NSHostingView(rootView: HostedMenuGatewayAccountRow(row: row))
        hosting.sizingOptions = []
        hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height(for: row, width: width)))
        wantsLayer = true
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        refreshAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateRow(_ updated: MenuGatewayAccountRow, width: CGFloat) {
        row = updated
        hostingView.rootView = HostedMenuGatewayAccountRow(row: updated)
        let effectiveWidth = width > 0 ? width : frame.width
        let height = Self.height(for: updated, width: effectiveWidth)
        if frame.width != effectiveWidth || frame.height != height {
            setFrameSize(NSSize(width: effectiveWidth, height: height))
            layoutSubtreeIfNeeded()
        }
        refreshAccessibility()
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        setFrameSize(NSSize(width: width, height: Self.height(for: row, width: width)))
        layoutSubtreeIfNeeded()
    }

    func setMenuHighlighted(_ highlighted: Bool) { hovering = highlighted }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBackground()
    }

    private func applyBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovering && rosterEnabled
                ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor
                : nil
        }
    }

    func refreshAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(row.accessibilitySummary)
        setAccessibilityEnabled(rosterEnabled && row.isEnabled)
        toolTip = row.tooltipSummary
        guard rosterEnabled && row.isEnabled else {
            setAccessibilityCustomActions(nil)
            setAccessibilityHelp(nil)
            return
        }
        var actions = [NSAccessibilityCustomAction(
            name: row.isCollapsed ? "Expand account details" : "Collapse account details",
            target: self,
            selector: #selector(performToggleCollapseAction)
        )]
        if row.allowsPinning, onDoubleClick != nil {
            actions.append(NSAccessibilityCustomAction(
                name: row.isSticky ? "Release manual override" : "Pin manual override",
                target: self,
                selector: #selector(performDoubleClickAction)
            ))
        }
        if row.allowsRoutingToggle, onToggleRouting != nil {
            actions.append(NSAccessibilityCustomAction(
                name: row.isDisabled ? "Resume routing" : "Pause routing",
                target: self,
                selector: #selector(performToggleRoutingAction)
            ))
        }
        if onMoveUp != nil {
            actions.append(NSAccessibilityCustomAction(name: "Move up in ranking", target: self, selector: #selector(performMoveUpAction)))
        }
        if onMoveDown != nil {
            actions.append(NSAccessibilityCustomAction(name: "Move down in ranking", target: self, selector: #selector(performMoveDownAction)))
        }
        setAccessibilityCustomActions(actions)
        var help = ["Press to \(row.isCollapsed ? "expand" : "collapse") quota details."]
        if row.allowsPinning, onDoubleClick != nil {
            help.append("Double-click or use Actions to \(row.isSticky ? "release" : "pin") manual override.")
        }
        if row.allowsRoutingToggle, onToggleRouting != nil {
            help.append("Press Shift+Return or Option+Space to toggle routing.")
        } else if !row.canManage {
            help.append("\(row.routingHelp).")
        }
        if onMoveUp != nil || onMoveDown != nil { help.append("Use Actions to reorder.") }
        setAccessibilityHelp(help.joined(separator: " "))
    }

    override func accessibilityPerformPress() -> Bool {
        guard rosterEnabled, let onToggleCollapse else { return false }
        onToggleCollapse()
        return true
    }

    @objc private func performToggleCollapseAction() -> Bool { accessibilityPerformPress() }

    @objc private func performToggleRoutingAction() -> Bool {
        guard rosterEnabled, row.allowsRoutingToggle, let onToggleRouting else { return false }
        onToggleRouting()
        return true
    }

    @objc private func performDoubleClickAction() -> Bool {
        guard rosterEnabled, row.allowsPinning, let onDoubleClick else { return false }
        onDoubleClick()
        return true
    }

    @objc private func performMoveUpAction() -> Bool {
        guard rosterEnabled, let onMoveUp else { return false }
        onMoveUp()
        return true
    }

    @objc private func performMoveDownAction() -> Bool {
        guard rosterEnabled, let onMoveDown else { return false }
        onMoveDown()
        return true
    }
}

private struct HostedMenuGroupHeaderRow: View {
    let row: MenuGroupHeaderRow

    var body: some View {
        row.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Passive host for a group header; the parent roster owns all pointer handling.
@MainActor
final class MenuGroupHeaderContainer: NSView, MenuWidthSynchronizable, MenuGroupedRosterSlotView {
    private(set) var row: MenuGroupHeaderRow
    private let hostingView: NSHostingView<HostedMenuGroupHeaderRow>
    private let rosterEnabled: Bool
    var onToggleCollapse: (() -> Void)?
    var onToggleRouting: (() -> Void)?
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    private var hovering = false {
        didSet { if hovering != oldValue { applyBackground() } }
    }
    private var isDropTarget = false {
        didSet { if isDropTarget != oldValue { applyBackground() } }
    }

    init(row: MenuGroupHeaderRow, width: CGFloat, rosterEnabled: Bool) {
        self.row = row
        self.rosterEnabled = rosterEnabled
        let hosting = NSHostingView(rootView: HostedMenuGroupHeaderRow(row: row))
        hosting.sizingOptions = []
        hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: MenuGroupHeaderRow.height))
        wantsLayer = true
        layer?.cornerRadius = 6
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        refreshAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateRow(_ updated: MenuGroupHeaderRow) {
        guard updated != row else { return }
        row = updated
        hostingView.rootView = HostedMenuGroupHeaderRow(row: updated)
        refreshAccessibility()
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        setFrameSize(NSSize(width: width, height: MenuGroupHeaderRow.height))
        layoutSubtreeIfNeeded()
    }

    func setMenuHighlighted(_ highlighted: Bool) { hovering = highlighted }

    func setDropTargetHighlighted(_ highlighted: Bool) { isDropTarget = highlighted }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBackground()
    }

    private func applyBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isDropTarget {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
                layer?.borderWidth = 1
            } else {
                layer?.backgroundColor = hovering && rosterEnabled
                    ? NSColor.labelColor.withAlphaComponent(0.07).cgColor
                    : nil
                layer?.borderWidth = 0
            }
        }
    }

    func refreshAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(row.accessibilitySummary)
        setAccessibilityEnabled(rosterEnabled)
        toolTip = row.tooltipSummary
        guard rosterEnabled else {
            setAccessibilityCustomActions(nil)
            return
        }
        var actions = [NSAccessibilityCustomAction(
            name: row.isCollapsed ? "Expand group" : "Collapse group",
            target: self,
            selector: #selector(performToggleCollapseAction)
        )]
        if row.showsRoutingToggle, row.canToggleRouting, onToggleRouting != nil {
            actions.append(NSAccessibilityCustomAction(
                name: row.routingEnabled ? "Turn group routing off" : "Turn group routing on",
                target: self,
                selector: #selector(performToggleRoutingAction)
            ))
        }
        if onMoveUp != nil {
            actions.append(NSAccessibilityCustomAction(name: "Move group up", target: self, selector: #selector(performMoveUpAction)))
        }
        if onMoveDown != nil {
            actions.append(NSAccessibilityCustomAction(name: "Move group down", target: self, selector: #selector(performMoveDownAction)))
        }
        setAccessibilityCustomActions(actions)
        setAccessibilityHelp(row.tooltipSummary)
    }

    override func accessibilityPerformPress() -> Bool {
        guard rosterEnabled, let onToggleCollapse else { return false }
        onToggleCollapse()
        return true
    }

    @objc private func performToggleCollapseAction() -> Bool { accessibilityPerformPress() }

    @objc private func performToggleRoutingAction() -> Bool {
        guard rosterEnabled, let onToggleRouting else { return false }
        onToggleRouting()
        return true
    }

    @objc private func performMoveUpAction() -> Bool {
        guard rosterEnabled, let onMoveUp else { return false }
        onMoveUp()
        return true
    }

    @objc private func performMoveDownAction() -> Bool {
        guard rosterEnabled, let onMoveDown else { return false }
        onMoveDown()
        return true
    }
}

private struct MenuRosterNote: View, Equatable {
    let text: String
    let isEmptyState: Bool

    var body: some View {
        Text(text)
            .font(.system(size: isEmptyState ? 11 : 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, isEmptyState ? 6 : 1)
            .padding(.bottom, isEmptyState ? 8 : 4)
            .accessibilityElement(children: .combine)
    }
}

@MainActor
private final class MenuRosterNoteContainer: NSView {
    private(set) var note: MenuRosterNote
    private let hostingView: NSHostingView<MenuRosterNote>

    static func height(for note: MenuRosterNote, width: CGFloat) -> CGFloat {
        max(1, ceil(NSHostingView(rootView: note.frame(width: width)).fittingSize.height))
    }

    init(note: MenuRosterNote, width: CGFloat) {
        self.note = note
        let hosting = NSHostingView(rootView: note)
        hosting.sizingOptions = []
        hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height(for: note, width: width)))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(note: MenuRosterNote, width: CGFloat) {
        if note != self.note {
            self.note = note
            hostingView.rootView = note
        }
        let height = Self.height(for: note, width: width)
        if frame.width != width || frame.height != height {
            setFrameSize(NSSize(width: width, height: height))
        }
    }
}

// MARK: - Grouped roster

/// Multi-provider menu roster: provider tabs on top, collapsible account groups below.
/// Every interaction (tab switch, group collapse, routing toggles, drag-to-rank) runs
/// inside the open `NSMenu` and resizes it live without dismissing it.
@MainActor
final class MenuGroupedRosterView: NSView, NSMenuItemValidation, MenuWidthSynchronizable {
    override var isFlipped: Bool { true }

    private enum SingleClickAction {
        case select(alias: String)
        case toggleCollapse
    }

    private struct PendingSingleClick {
        let key: String
        let action: SingleClickAction
    }

    private enum PinTarget {
        case codex(alias: String)
        case gateway(providerID: String, memberKey: String)
    }

    private struct PendingPinPress {
        let key: String
        let target: PinTarget
    }

    /// A repeated click that counts as a double-click gesture; `pin` is nil when no pin handler exists.
    private struct DoubleClickGesture {
        let pin: PinTarget?
    }

    private enum SlotKind: Equatable {
        case header(sectionIndex: Int)
        case entry(sectionIndex: Int, entryIndex: Int)
    }

    private struct RosterSlot {
        let kind: SlotKind
        let key: String
    }

    private enum PressTarget: Equatable {
        case header(sectionIndex: Int)
        case headerRoutingToggle(sectionIndex: Int)
        case entry(sectionIndex: Int, entryIndex: Int)
        case gatewayRoutingToggle(sectionIndex: Int, entryIndex: Int)
    }

    private struct PressState {
        let target: PressTarget
        let slotKey: String
        let startPoint: NSPoint
        let originalFrame: NSRect
        let hitRect: NSRect
        let pressOffset: CGFloat
        var exceededClickTravel = false
        var dragUnavailable = false
    }

    private struct DropCandidate {
        enum Destination: Equatable {
            case entry(sectionIndex: Int, insertionIndex: Int)
            case group(namedPosition: Int)
        }

        let destination: Destination
        let lineY: CGFloat?
        let anchorMidY: CGFloat
        let intoHeaderKey: String?
    }

    private struct DragState {
        enum Kind: Equatable {
            case entry(sectionIndex: Int, entryIndex: Int)
            case group(sectionIndex: Int)
        }

        let kind: Kind
        let draggedKeys: [String]
        let relativeOffsets: [CGFloat]
        let blockHeight: CGFloat
        let candidates: [DropCandidate]
        var currentCandidate: Int?
    }

    private(set) var panels: [MenuProviderPanelData]
    private(set) var selectedProviderID: String?
    private(set) var lastAccessibilityAnnouncement: String?
    private(set) var tabBarView: MenuProviderTabBarView?

    private let doubleClickGraceInterval: TimeInterval
    private let onSelectProvider: ((String) -> Void)?
    private let onSelectCodex: ((String) -> Void)?
    private let onDoubleClickCodex: ((String) -> Void)?
    private let onToggleAccountCollapse: ((String, String, Bool) -> Void)?
    private let onToggleGroupCollapse: ((UUID, Bool) -> Void)?
    private let onToggleGroupRouting: ((UUID, Bool) -> Void)?
    private let onToggleGatewayAccountDisabled: ((String, Bool) -> Void)?
    private let onReorderGroups: ((String, [UUID]) -> Void)?
    private let onApplySectionOrder: ((String, [AccountGroupSectionInput]) -> Void)?

    var onDragStateChanged: ((Bool) -> Void)?
    var onPointerTrackingEnded: (() -> Void)?
    /// Pins (or releases) a manual override for a managed gateway account: `(providerID, memberKey)`.
    var onDoubleClickGateway: ((_ providerID: String, _ memberKey: String) -> Void)? {
        didSet { rewireGatewayDoubleClicks() }
    }

    private var slotViews: [String: NSView] = [:]
    private var appliedSignatures: [String: EntrySignature] = [:]
    private var visibleSlots: [RosterSlot] = []
    private var captionView: MenuRosterNoteContainer?
    private var emptyView: MenuRosterNoteContainer?
    private var contentTop: CGFloat = 0
    private let dropIndicatorLayer = CALayer()
    private var dropTargetHeaderKey: String?

    private var press: PressState?
    private var drag: DragState?
    private var pendingPinPress: PendingPinPress?
    private nonisolated(unsafe) var pendingSingleClickTimer: Timer?
    private nonisolated(unsafe) var cursorPushed = false
    private var pendingSingleClick: PendingSingleClick?
    private var singleClickGeneration: UInt64 = 0
    private var lastClickKey: String?
    private var lastClickTimestamp: TimeInterval?
    private var consecutiveClicksOnKey = 0
    private var hoveredKey: String?
    private(set) var focusedKey: String?

    var isDragging: Bool { drag != nil }
    var isTrackingPointer: Bool {
        press != nil || drag != nil || pendingPinPress != nil || pendingSingleClickTimer != nil
            || tabBarView?.isTrackingPointer == true
    }

    var visibleSlotKeys: [String] { visibleSlots.map(\.key) }

    init(
        panels: [MenuProviderPanelData],
        selectedProviderID: String?,
        width: CGFloat = 360,
        doubleClickGraceInterval: TimeInterval = MenuAccountRosterView.defaultDoubleClickGraceInterval,
        onSelectProvider: ((String) -> Void)? = nil,
        onSelectCodex: ((String) -> Void)? = nil,
        onDoubleClickCodex: ((String) -> Void)? = nil,
        onToggleAccountCollapse: ((String, String, Bool) -> Void)? = nil,
        onToggleGroupCollapse: ((UUID, Bool) -> Void)? = nil,
        onToggleGroupRouting: ((UUID, Bool) -> Void)? = nil,
        onToggleGatewayAccountDisabled: ((String, Bool) -> Void)? = nil,
        onReorderGroups: ((String, [UUID]) -> Void)? = nil,
        onApplySectionOrder: ((String, [AccountGroupSectionInput]) -> Void)? = nil,
        onDoubleClickGateway: ((_ providerID: String, _ memberKey: String) -> Void)? = nil
    ) {
        self.onDoubleClickGateway = onDoubleClickGateway
        self.panels = panels
        let resolved = panels.first { $0.tab.providerID == selectedProviderID }?.tab.providerID
            ?? panels.first?.tab.providerID
        self.selectedProviderID = resolved
        self.doubleClickGraceInterval = doubleClickGraceInterval
        self.onSelectProvider = onSelectProvider
        self.onSelectCodex = onSelectCodex
        self.onDoubleClickCodex = onDoubleClickCodex
        self.onToggleAccountCollapse = onToggleAccountCollapse
        self.onToggleGroupCollapse = onToggleGroupCollapse
        self.onToggleGroupRouting = onToggleGroupRouting
        self.onToggleGatewayAccountDisabled = onToggleGatewayAccountDisabled
        self.onReorderGroups = onReorderGroups
        self.onApplySectionOrder = onApplySectionOrder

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

        if panels.count > 1 {
            let bar = MenuProviderTabBarView(tabs: panels.map(\.tab), selectedProviderID: resolved, width: initialWidth)
            bar.onSelectProvider = { [weak self] providerID in
                self?.selectProvider(providerID)
            }
            bar.onWillBeginTracking = { [weak self] in
                self?.cancelPendingSingleClick()
            }
            bar.onPointerTrackingEnded = { [weak self] in
                self?.notifyPointerTrackingEndedIfIdle()
            }
            addSubview(bar)
            tabBarView = bar
        }

        reloadContent(rebuild: true, notifyMenu: false)
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    deinit {
        if let timer = pendingSingleClickTimer {
            pendingSingleClickTimer = nil
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                nonisolated(unsafe) let detachedTimer = timer
                DispatchQueue.main.async {
                    detachedTimer.invalidate()
                }
            }
        }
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

    // MARK: Accessors

    private var selectedPanelIndex: Int? {
        panels.firstIndex { $0.tab.providerID == selectedProviderID }
    }

    var currentPanel: MenuProviderPanelData? {
        selectedPanelIndex.map { panels[$0] }
    }

    private var currentWidth: CGFloat { bounds.width > 0 ? bounds.width : frame.width }

    private var panelIsInteractive: Bool { currentPanel?.isEnabled == true }

    private func locateEntry(key: String) -> (section: Int, entry: Int)? {
        guard let panel = currentPanel else { return nil }
        for (si, section) in panel.sections.enumerated() {
            if let ei = section.entries.firstIndex(where: { $0.slotKey == key }) {
                return (si, ei)
            }
        }
        return nil
    }

    private func locateSection(key: String) -> Int? {
        currentPanel?.sections.firstIndex { $0.slotKey == key }
    }

    private func slotHeight(_ key: String) -> CGFloat {
        slotViews[key]?.frame.height ?? 0
    }

    private var visibleContentHeight: CGFloat {
        visibleSlots.reduce(CGFloat(0)) { $0 + slotHeight($1.key) }
    }

    // MARK: NSView overrides

    override var acceptsFirstResponder: Bool { !panels.isEmpty }

    override var intrinsicContentSize: NSSize { frame.size }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, NSPointInRect(point, frame) else { return nil }
        let local = convert(point, from: superview)
        if let tabBarView, tabBarView.frame.contains(local) {
            return tabBarView
        }
        return self
    }

    override func layout() {
        super.layout()
        guard drag == nil else { return }
        let width = currentWidth
        guard width > 0 else { return }
        if let tabBarView, tabBarView.frame.width != width {
            tabBarView.setFrameSize(NSSize(width: width, height: MenuProviderTabLayout.height))
        }
        for view in slotViews.values where view.frame.width != width {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.layoutSubtreeIfNeeded()
        }
        for note in [captionView, emptyView].compactMap({ $0 }) where note.frame.width != width {
            note.setFrameSize(NSSize(width: width, height: note.frame.height))
        }
        layoutSlots(animated: false)
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width, drag == nil else { return }
        setFrameSize(NSSize(width: width, height: frame.height))
        tabBarView?.synchronizeToMenuWidth(width)
        for view in slotViews.values {
            (view as? any MenuWidthSynchronizable)?.synchronizeToMenuWidth(width)
        }
        layoutAll(notifyMenu: false)
        layoutSubtreeIfNeeded()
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
            cancelPendingInteractions()
            clearHover()
        }
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        var children: [Any] = []
        if let tabBarView { children.append(tabBarView) }
        if let captionView { children.append(captionView) }
        children += visibleSlots.compactMap { slotViews[$0.key] }
        if let emptyView { children.append(emptyView) }
        return children
    }

    // MARK: Content building

    private func reloadContent(rebuild: Bool, notifyMenu: Bool, animated: Bool = false) {
        if rebuild {
            for view in slotViews.values { view.removeFromSuperview() }
            slotViews.removeAll()
            appliedSignatures.removeAll()
            hoveredKey = nil
            focusedKey = nil
            toolTip = nil
        }
        let width = currentWidth
        guard let pi = selectedPanelIndex else {
            visibleSlots = []
            updateNotes(panel: nil, width: width)
            layoutAll(notifyMenu: notifyMenu, animated: animated)
            return
        }
        let panel = panels[pi]
        let showGroupHandles = panel.isEnabled && panel.allowsReorder && panel.namedGroupCount > 1
            && onReorderGroups != nil
        var slots: [RosterSlot] = []
        var liveKeys: Set<String> = []

        for (si, section) in panel.sections.enumerated() {
            if section.showHeader {
                let key = section.slotKey
                liveKeys.insert(key)
                let row = MenuGroupHeaderRow(
                    groupID: section.groupID,
                    name: section.name,
                    memberCount: section.entries.count,
                    rankRange: section.rankRange,
                    routingEnabled: section.routingEnabled,
                    isCollapsed: section.isCollapsed,
                    showDragHandle: showGroupHandles && section.groupID != nil,
                    canToggleRouting: panel.isEnabled && onToggleGroupRouting != nil
                )
                let header: MenuGroupHeaderContainer
                if let existing = slotViews[key] as? MenuGroupHeaderContainer {
                    header = existing
                    header.updateRow(row)
                } else {
                    header = makeHeaderContainer(row: row, key: key, width: width, rosterEnabled: panel.isEnabled)
                    slotViews[key] = header
                    addSubview(header)
                }
                header.isHidden = false
                slots.append(RosterSlot(kind: .header(sectionIndex: si), key: key))
            }
            let entriesVisible = !(section.showHeader && section.isCollapsed)
            for (ei, entry) in section.entries.enumerated() {
                let key = entry.slotKey
                liveKeys.insert(key)
                let view = ensureEntryView(entry, key: key, width: width, rosterEnabled: panel.isEnabled)
                view.isHidden = !entriesVisible
                if entriesVisible {
                    slots.append(RosterSlot(kind: .entry(sectionIndex: si, entryIndex: ei), key: key))
                }
            }
        }

        for (key, view) in slotViews where !liveKeys.contains(key) {
            view.removeFromSuperview()
            slotViews[key] = nil
            appliedSignatures[key] = nil
        }
        visibleSlots = slots
        let visibleKeys = Set(slots.map(\.key))
        if let hoveredKey, !visibleKeys.contains(hoveredKey) { self.hoveredKey = nil }
        if let focusedKey, !visibleKeys.contains(focusedKey) { self.focusedKey = nil }
        refreshMoveActions()
        updateNotes(panel: panel, width: width)
        layoutAll(notifyMenu: notifyMenu, animated: animated)
    }

    private func makeHeaderContainer(row: MenuGroupHeaderRow, key: String, width: CGFloat, rosterEnabled: Bool) -> MenuGroupHeaderContainer {
        let header = MenuGroupHeaderContainer(row: row, width: width, rosterEnabled: rosterEnabled)
        header.onToggleCollapse = { [weak self] in
            guard let self, let si = self.locateSection(key: key) else { return }
            self.toggleSectionCollapse(si)
        }
        if row.groupID != nil, onToggleGroupRouting != nil {
            header.onToggleRouting = { [weak self] in
                guard let self, let si = self.locateSection(key: key) else { return }
                self.toggleGroupRouting(si)
            }
        }
        header.refreshAccessibility()
        return header
    }

    private func ensureEntryView(_ entry: MenuRosterEntry, key: String, width: CGFloat, rosterEnabled: Bool) -> NSView {
        let signature = entry.signature
        switch entry {
        case let .codex(alias, row):
            if let container = slotViews[key] as? MenuRowContainer {
                if appliedSignatures[key] != signature {
                    container.updateRow(row, width: width)
                    appliedSignatures[key] = signature
                }
                return container
            }
            let container = MenuRowContainer(
                row: row,
                width: width,
                isEnabled: rosterEnabled,
                onSelect: { [weak self] in self?.onSelectCodex?(alias) },
                onDoubleClick: onDoubleClickCodex == nil ? nil : { [weak self] in self?.onDoubleClickCodex?(alias) },
                onToggleCollapse: onToggleAccountCollapse == nil ? nil : { [weak self] in self?.toggleEntryCollapse(key: key) }
            )
            container.forwardsEventsToParentRoster = true
            if width > container.frame.width {
                container.synchronizeToMenuWidth(width)
            }
            slotViews[key] = container
            appliedSignatures[key] = signature
            addSubview(container)
            return container
        case let .gateway(memberKey, row):
            if let container = slotViews[key] as? MenuGatewayRowContainer {
                if appliedSignatures[key] != signature {
                    container.updateRow(row, width: width)
                    appliedSignatures[key] = signature
                }
                return container
            }
            let container = MenuGatewayRowContainer(row: row, width: width, rosterEnabled: rosterEnabled)
            container.onToggleCollapse = { [weak self] in self?.toggleEntryCollapse(key: key) }
            if onToggleGatewayAccountDisabled != nil {
                container.onToggleRouting = { [weak self] in self?.toggleGatewayDisabled(key: key) }
            }
            wireGatewayDoubleClick(container, memberKey: memberKey)
            container.refreshAccessibility()
            slotViews[key] = container
            appliedSignatures[key] = signature
            addSubview(container)
            return container
        }
    }

    private func wireGatewayDoubleClick(_ container: MenuGatewayRowContainer, memberKey: String) {
        if onDoubleClickGateway != nil, let providerID = selectedProviderID {
            container.onDoubleClick = { [weak self] in self?.onDoubleClickGateway?(providerID, memberKey) }
        } else {
            container.onDoubleClick = nil
        }
    }

    /// Keeps already-built gateway rows in sync when the pin handler is assigned after init.
    private func rewireGatewayDoubleClicks() {
        guard let panel = currentPanel else { return }
        for entry in panel.sections.flatMap(\.entries) {
            guard case let .gateway(memberKey, _) = entry,
                  let container = slotViews[entry.slotKey] as? MenuGatewayRowContainer else { continue }
            wireGatewayDoubleClick(container, memberKey: memberKey)
            container.refreshAccessibility()
        }
    }

    private func updateNotes(panel: MenuProviderPanelData?, width: CGFloat) {
        let captionText: String? = {
            guard let panel else { return nil }
            if let caption = panel.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                return caption
            }
            if !panel.isEnabled, let reason = panel.disabledReason, !reason.isEmpty {
                return reason
            }
            return nil
        }()
        captionView = updatedNote(captionView, text: captionText, isEmptyState: false, width: width)
        let emptyText: String? = visibleSlots.isEmpty ? (panel?.emptyMessage ?? "No accounts") : nil
        emptyView = updatedNote(emptyView, text: emptyText, isEmptyState: true, width: width)
    }

    private func updatedNote(_ existing: MenuRosterNoteContainer?, text: String?, isEmptyState: Bool, width: CGFloat) -> MenuRosterNoteContainer? {
        guard let text else {
            existing?.removeFromSuperview()
            return nil
        }
        let note = MenuRosterNote(text: text, isEmptyState: isEmptyState)
        if let existing {
            existing.update(note: note, width: width)
            return existing
        }
        let container = MenuRosterNoteContainer(note: note, width: width)
        addSubview(container)
        return container
    }

    private func layoutAll(notifyMenu: Bool, animated: Bool = false) {
        let width = currentWidth
        var y: CGFloat = 0
        if let tabBarView {
            tabBarView.frame = NSRect(x: 0, y: 0, width: width, height: MenuProviderTabLayout.height)
            y = tabBarView.frame.maxY
        }
        if let captionView {
            captionView.frame = NSRect(x: 0, y: y, width: width, height: captionView.frame.height)
            y = captionView.frame.maxY
        }
        contentTop = y
        for slot in visibleSlots {
            guard let view = slotViews[slot.key], view.frame.width != width else { continue }
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
        }
        layoutSlots(animated: animated && window != nil)
        y += visibleContentHeight
        if let emptyView {
            emptyView.frame = NSRect(x: 0, y: y, width: width, height: emptyView.frame.height)
            y = emptyView.frame.maxY
        }
        applyHeight(max(1, y), notifyMenu: notifyMenu)
    }

    private func applyHeight(_ height: CGFloat, notifyMenu: Bool) {
        guard frame.height != height else { return }
        setFrameSize(NSSize(width: frame.width, height: height))
        invalidateIntrinsicContentSize()
        guard notifyMenu, let item = enclosingMenuItem, let menu = item.menu else { return }
        menu.itemChanged(item)
        menu.update()
    }

    /// Positions visible slots from `contentTop`. During a drag, dragged slots are skipped
    /// and slots at or below `gapY` (in compacted coordinates) shift down by `gapHeight`.
    private func layoutSlots(animated: Bool, excluding: Set<String> = [], gapY: CGFloat? = nil, gapHeight: CGFloat = 0) {
        var targets: [(NSView, NSPoint)] = []
        var y = contentTop
        for slot in visibleSlots where !excluding.contains(slot.key) {
            guard let view = slotViews[slot.key] else { continue }
            let shift: CGFloat = (gapY.map { y >= $0 - 0.5 } ?? false) ? gapHeight : 0
            targets.append((view, NSPoint(x: 0, y: y + shift)))
            y += view.frame.height
        }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                for (view, origin) in targets where view.frame.origin != origin {
                    view.animator().frame.origin = origin
                }
            }
        } else {
            for (view, origin) in targets where view.frame.origin != origin {
                view.frame.origin = origin
            }
        }
    }

    private func refreshMoveActions() {
        guard let panel = currentPanel else { return }
        let canReorderEntries = panel.isEnabled && panel.allowsReorder && onApplySectionOrder != nil
        let canReorderGroups = panel.isEnabled && panel.allowsReorder && onReorderGroups != nil && panel.namedGroupCount > 1
        let rankedKeys = panel.sections.flatMap { $0.entries.filter(\.isRanked).map(\.slotKey) }
        let namedKeys = panel.sections.filter { $0.groupID != nil }.map(\.slotKey)
        for (key, view) in slotViews {
            let moveUp: (() -> Void)?
            let moveDown: (() -> Void)?
            if let header = view as? MenuGroupHeaderContainer {
                let position = namedKeys.firstIndex(of: key)
                moveUp = (canReorderGroups && (position ?? 0) > 0) ? { [weak self] in self?.moveGroup(key: key, delta: -1) } : nil
                moveDown = (canReorderGroups && position.map { $0 < namedKeys.count - 1 } == true)
                    ? { [weak self] in self?.moveGroup(key: key, delta: 1) } : nil
                header.onMoveUp = moveUp
                header.onMoveDown = moveDown
                header.refreshAccessibility()
                continue
            }
            let position = rankedKeys.firstIndex(of: key)
            moveUp = (canReorderEntries && (position ?? 0) > 0) ? { [weak self] in self?.moveEntry(key: key, delta: -1) } : nil
            moveDown = (canReorderEntries && position.map { $0 < rankedKeys.count - 1 } == true)
                ? { [weak self] in self?.moveEntry(key: key, delta: 1) } : nil
            if let codex = view as? MenuRowContainer {
                codex.updateMoveActions(onMoveUp: moveUp, onMoveDown: moveDown)
            } else if let gateway = view as? MenuGatewayRowContainer {
                gateway.onMoveUp = moveUp
                gateway.onMoveDown = moveDown
                gateway.refreshAccessibility()
            }
        }
    }

    // MARK: Mutations

    func selectProvider(_ providerID: String) {
        guard providerID != selectedProviderID,
              let panel = panels.first(where: { $0.tab.providerID == providerID }) else { return }
        cancelPendingSingleClick()
        resetClickSequence()
        selectedProviderID = providerID
        tabBarView?.setSelectedProviderID(providerID)
        reloadContent(rebuild: true, notifyMenu: true)
        announce("Showing \(panel.tab.title) accounts")
        onSelectProvider?(providerID)
        notifyPointerTrackingEndedIfIdle()
    }

    private func notifyPointerTrackingEndedIfIdle() {
        guard !isTrackingPointer else { return }
        onPointerTrackingEnded?()
    }

    private func toggleSectionCollapse(_ sectionIndex: Int) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled,
              panels[pi].sections.indices.contains(sectionIndex) else { return }
        let section = panels[pi].sections[sectionIndex]
        guard section.showHeader else { return }
        let next = !section.isCollapsed
        panels[pi].sections[sectionIndex].isCollapsed = next
        reloadContent(rebuild: false, notifyMenu: true)
        let name = section.groupID == nil ? "Ungrouped accounts" : "Group \(section.name)"
        announce("\(next ? "Collapsed" : "Expanded") \(name)")
        if let groupID = section.groupID {
            onToggleGroupCollapse?(groupID, next)
        }
    }

    private func toggleGroupRouting(_ sectionIndex: Int) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled, onToggleGroupRouting != nil,
              panels[pi].sections.indices.contains(sectionIndex),
              let groupID = panels[pi].sections[sectionIndex].groupID else { return }
        let next = !panels[pi].sections[sectionIndex].routingEnabled
        panels[pi].sections[sectionIndex].routingEnabled = next
        panels[pi].sections[sectionIndex].entries = panels[pi].sections[sectionIndex].entries.map {
            $0.updating(isDisabledByGroup: !next)
        }
        reloadContent(rebuild: false, notifyMenu: true)
        announce("Group \(panels[pi].sections[sectionIndex].name) routing \(next ? "on" : "off")")
        onToggleGroupRouting?(groupID, next)
    }

    private func toggleGatewayDisabled(key: String) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled, onToggleGatewayAccountDisabled != nil,
              case let (si, ei)? = locateEntry(key: key),
              case let .gateway(memberKey, row) = panels[pi].sections[si].entries[ei],
              row.allowsRoutingToggle else { return }
        let next = !row.isDisabled
        panels[pi].sections[si].entries[ei] = .gateway(memberKey: memberKey, row: row.updating(isDisabled: next))
        reloadContent(rebuild: false, notifyMenu: true)
        announce("\(row.displayIdentity) routing \(next ? "paused" : "on")")
        onToggleGatewayAccountDisabled?(memberKey, next)
    }

    private func toggleEntryCollapse(key: String) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled,
              case let (si, ei)? = locateEntry(key: key) else { return }
        let entry = panels[pi].sections[si].entries[ei]
        let next = !entry.isCollapsed
        panels[pi].sections[si].entries[ei] = entry.updating(isCollapsed: next)
        reloadContent(rebuild: false, notifyMenu: true)
        if hoveredKey == key {
            toolTip = slotViews[key]?.toolTip
        }
        announce("\(next ? "Collapsed" : "Expanded") \(entry.displayName)")
        onToggleAccountCollapse?(panels[pi].tab.providerID, entry.memberKey, next)
    }

    private func commitEntryMove(fromSection: Int, fromIndex: Int, toSection: Int, insertionIndex: Int) -> Bool {
        guard let pi = selectedPanelIndex,
              let updated = MenuGroupedRosterModel.movingEntry(
                in: panels[pi].sections,
                fromSection: fromSection,
                fromIndex: fromIndex,
                toSection: toSection,
                insertionIndex: insertionIndex
              ) else { return false }
        panels[pi].sections = updated
        reloadContent(rebuild: false, notifyMenu: true, animated: true)
        let target = updated[toSection]
        let movedEntry = target.entries[min(max(0, insertionIndex), target.entries.count - 1)]
        let groupName = target.groupID == nil ? "Ungrouped" : target.name
        announce("Moved \(movedEntry.displayName) to rank #\(movedEntry.rank) in \(groupName)")
        onApplySectionOrder?(panels[pi].tab.providerID, MenuGroupedRosterModel.sectionInputs(updated))
        return true
    }

    private func commitGroupMove(fromSection: Int, toNamedPosition position: Int) -> Bool {
        guard let pi = selectedPanelIndex,
              let updated = MenuGroupedRosterModel.movingGroup(
                in: panels[pi].sections, from: fromSection, toNamedPosition: position
              ) else { return false }
        let name = panels[pi].sections[fromSection].name
        panels[pi].sections = updated
        reloadContent(rebuild: false, notifyMenu: true, animated: true)
        announce("Moved group \(name) to position \(position + 1)")
        onReorderGroups?(panels[pi].tab.providerID, updated.compactMap(\.groupID))
        return true
    }

    private func moveEntry(key: String, delta: Int) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled, panels[pi].allowsReorder,
              onApplySectionOrder != nil, case let (si, ei)? = locateEntry(key: key) else { return }
        let sections = panels[pi].sections
        let entries = sections[si].entries
        guard entries[ei].isRanked else { return }
        let isReachable: (Int) -> Bool = { sections[$0].showHeader || sections[$0].entries.contains(where: \.isRanked) }
        if delta < 0 {
            if let previous = entries.prefix(ei).lastIndex(where: \.isRanked) {
                _ = commitEntryMove(fromSection: si, fromIndex: ei, toSection: si, insertionIndex: previous)
            } else if let previous = sections.indices.prefix(si).last(where: isReachable) {
                _ = commitEntryMove(fromSection: si, fromIndex: ei, toSection: previous, insertionIndex: sections[previous].entries.count)
            }
        } else {
            if let next = entries.dropFirst(ei + 1).firstIndex(where: \.isRanked) {
                // Removing the source shifts the next ranked entry one slot up.
                _ = commitEntryMove(fromSection: si, fromIndex: ei, toSection: si, insertionIndex: next)
            } else if let next = sections.indices.dropFirst(si + 1).first(where: isReachable) {
                _ = commitEntryMove(fromSection: si, fromIndex: ei, toSection: next, insertionIndex: 0)
            }
        }
    }

    private func moveGroup(key: String, delta: Int) {
        guard let pi = selectedPanelIndex, panels[pi].isEnabled, panels[pi].allowsReorder,
              onReorderGroups != nil, let si = locateSection(key: key) else { return }
        let named = panels[pi].sections.indices.filter { panels[pi].sections[$0].groupID != nil }
        guard let position = named.firstIndex(of: si) else { return }
        let target = position + delta
        guard named.indices.contains(target) else { return }
        _ = commitGroupMove(fromSection: si, toNamedPosition: target)
    }

    private func announce(_ announcement: String) {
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

    // MARK: Menu item

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        panelIsInteractive && !visibleSlots.isEmpty
    }

    @objc func selectFromMenu(_ sender: Any?) {
        guard panelIsInteractive, let key = focusedKey ?? hoveredKey else { return }
        cancelPendingSingleClick()
        activateSlot(key: key)
    }

    private func activateSlot(key: String) {
        if let si = locateSection(key: key) {
            toggleSectionCollapse(si)
            return
        }
        guard let pi = selectedPanelIndex, case let (si, ei)? = locateEntry(key: key) else { return }
        switch panels[pi].sections[si].entries[ei] {
        case let .codex(alias, row):
            if onToggleAccountCollapse != nil {
                toggleEntryCollapse(key: key)
            } else if row.allowsSingleClickSelection {
                onSelectCodex?(alias)
            }
        case .gateway:
            toggleEntryCollapse(key: key)
        }
    }

    // MARK: Hover & focus

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }

    override func mouseExited(with event: NSEvent) {
        guard press == nil else { return }
        clearHover()
    }

    func setMenuHighlighted(_ highlighted: Bool) {
        if !highlighted { clearHover() }
    }

    private func updateHover(with event: NSEvent) {
        guard panelIsInteractive, drag == nil, press == nil else {
            if drag != nil || !panelIsInteractive { clearHover() }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let next = bounds.contains(point) ? visibleSlot(atY: point.y)?.key : nil
        guard next != hoveredKey else { return }
        setHighlight(next)
        hoveredKey = next
        if let next { focusedKey = next }
        toolTip = next.flatMap { slotViews[$0]?.toolTip }
    }

    private func setHighlight(_ key: String?) {
        for slot in visibleSlots {
            (slotViews[slot.key] as? any MenuGroupedRosterSlotView)?.setMenuHighlighted(slot.key == key)
        }
    }

    private func clearHover() {
        hoveredKey = nil
        setHighlight(nil)
        toolTip = nil
    }

    private func setKeyboardFocus(_ key: String?) {
        focusedKey = key
        hoveredKey = key
        setHighlight(key)
        toolTip = key.flatMap { slotViews[$0]?.toolTip }
    }

    private func visibleSlot(atY y: CGFloat) -> RosterSlot? {
        visibleSlots.first { slot in
            guard let frame = slotViews[slot.key]?.frame else { return false }
            return y >= frame.minY && y < frame.maxY
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Escape
            if press != nil || drag != nil || pendingPinPress != nil || pendingSingleClickTimer != nil {
                cancelPendingInteractions()
                return
            }
        case 123, 124: // Left / Right arrow
            if let tabBarView {
                tabBarView.selectAdjacentTab(delta: event.keyCode == 123 ? -1 : 1)
                return
            }
        case 125, 126: // Down / Up arrow
            guard panelIsInteractive, !visibleSlots.isEmpty else { break }
            let delta = event.keyCode == 126 ? -1 : 1
            if event.modifierFlags.contains(.option), let key = focusedKey ?? hoveredKey {
                if locateSection(key: key) != nil {
                    moveGroup(key: key, delta: delta)
                } else {
                    moveEntry(key: key, delta: delta)
                }
                setKeyboardFocus(visibleSlots.contains { $0.key == key } ? key : nil)
                return
            }
            let keys = visibleSlots.map(\.key)
            let next: Int
            if let current = (focusedKey ?? hoveredKey).flatMap({ keys.firstIndex(of: $0) }) {
                next = min(max(0, current + delta), keys.count - 1)
            } else {
                next = delta > 0 ? 0 : keys.count - 1
            }
            setKeyboardFocus(keys[next])
            return
        case 36, 76, 49: // Return, Enter, Space
            let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
            let isRoutingShortcut = event.keyCode == 49 ? modifiers == .option : modifiers == .shift
            if isRoutingShortcut {
                if panelIsInteractive, let key = focusedKey {
                    if let sectionIndex = locateSection(key: key) {
                        toggleGroupRouting(sectionIndex)
                    } else {
                        toggleGatewayDisabled(key: key)
                    }
                }
                return
            }
            if panelIsInteractive, let key = focusedKey ?? hoveredKey {
                cancelPendingSingleClick()
                activateSlot(key: key)
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }

    // MARK: Pointer

    private func pressTarget(at point: NSPoint) -> (target: PressTarget, key: String, frame: NSRect, hitRect: NSRect)? {
        guard let panel = currentPanel, let slot = visibleSlot(atY: point.y),
              let frame = slotViews[slot.key]?.frame else { return nil }
        switch slot.kind {
        case let .header(si):
            let section = panel.sections[si]
            if section.groupID != nil, onToggleGroupRouting != nil {
                let width = MenuGroupHeaderRow.routingToggleHitWidth + MenuGroupHeaderRow.horizontalPadding
                let zone = NSRect(x: frame.maxX - width, y: frame.minY, width: width, height: frame.height)
                if zone.contains(point) {
                    return (.headerRoutingToggle(sectionIndex: si), slot.key, frame, zone)
                }
            }
            return (.header(sectionIndex: si), slot.key, frame, frame)
        case let .entry(si, ei):
            if case let .gateway(_, row) = panel.sections[si].entries[ei],
               row.showsClickableRoutingPill, onToggleGatewayAccountDisabled != nil {
                let width = MenuGatewayAccountRow.routingToggleHitWidth + MenuGatewayAccountRow.horizontalPadding
                let height = row.isCollapsed ? frame.height : min(frame.height, MenuGatewayAccountRow.topLineHitHeight)
                let zone = NSRect(x: frame.maxX - width, y: frame.minY, width: width, height: height)
                if zone.contains(point) {
                    return (.gatewayRoutingToggle(sectionIndex: si, entryIndex: ei), slot.key, frame, zone)
                }
            }
            return (.entry(sectionIndex: si, entryIndex: ei), slot.key, frame, frame)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let tabBarView, tabBarView.frame.contains(point) {
            tabBarView.mouseDown(with: event)
            return
        }
        guard let panel = currentPanel, panelIsInteractive, press == nil, drag == nil,
              let hit = pressTarget(at: point) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let withinDoubleClickWindow: Bool
        if doubleClickGraceInterval > 0, let lastTimestamp = lastClickTimestamp {
            withinDoubleClickWindow = (now - lastTimestamp) <= doubleClickGraceInterval
        } else {
            withinDoubleClickWindow = true
        }

        if case let .entry(si, ei) = hit.target,
           event.clickCount >= 2, lastClickKey == hit.key, withinDoubleClickWindow,
           let gesture = doubleClickGesture(for: panel.sections[si].entries[ei], providerID: panel.tab.providerID) {
            let nextCount = consecutiveClicksOnKey + 1
            consecutiveClicksOnKey = nextCount
            lastClickTimestamp = now
            focusedKey = hit.key
            cancelPendingSingleClick()
            if nextCount == 2, let pin = gesture.pin {
                pendingPinPress = PendingPinPress(key: hit.key, target: pin)
                setHighlight(hit.key)
                runTrackingLoop()
            } else {
                onPointerTrackingEnded?()
            }
            return
        }

        if let pending = pendingSingleClick, pending.key != hit.key || !withinDoubleClickWindow {
            flushPendingSingleClick()
        } else {
            cancelPendingSingleClick()
        }
        resetClickSequence()

        guard let view = slotViews[hit.key], !view.isHidden else {
            onPointerTrackingEnded?()
            return
        }
        let currentFrame = view.frame
        var hitRect = hit.hitRect
        if currentFrame.minY != hit.frame.minY {
            hitRect = hitRect.offsetBy(dx: 0, dy: currentFrame.minY - hit.frame.minY)
        }
        let dragUnavailable: Bool
        if case let .entry(si, ei) = hit.target {
            dragUnavailable = !panel.sections[si].entries[ei].isRanked
        } else {
            dragUnavailable = false
        }
        press = PressState(
            target: hit.target,
            slotKey: hit.key,
            startPoint: point,
            originalFrame: hit.frame,
            hitRect: hitRect,
            pressOffset: min(max(0, point.y - currentFrame.minY), currentFrame.height),
            dragUnavailable: dragUnavailable
        )
        focusedKey = hit.key
        hoveredKey = hit.key
        setHighlight(hit.key)
        runTrackingLoop()
    }

    /// NSMenu runs its own event loop; tracking locally in `.eventTracking` keeps the
    /// matching mouse-up inside this view so it never dismisses the menu.
    private func runTrackingLoop() {
        guard let window else { return }
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .keyDown, .rightMouseDown],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { [weak self] trackedEvent, stop in
            guard let self, let trackedEvent, self.press != nil || self.pendingPinPress != nil else {
                stop.pointee = true
                return
            }
            switch trackedEvent.type {
            case .leftMouseDragged:
                self.handlePointerDragged(at: self.convert(trackedEvent.locationInWindow, from: nil))
            case .leftMouseUp:
                self.handlePointerUp(at: self.convert(trackedEvent.locationInWindow, from: nil))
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
        handlePointerDragged(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil || pendingPinPress != nil else { return }
        handlePointerUp(at: convert(event.locationInWindow, from: nil))
    }

    private func handlePointerDragged(at point: NSPoint) {
        if let pin = pendingPinPress {
            let inside = slotViews[pin.key]?.frame.contains(point) == true
            (slotViews[pin.key] as? any MenuGroupedRosterSlotView)?.setMenuHighlighted(inside)
            return
        }
        guard var current = press else { return }
        if abs(point.y - current.startPoint.y) >= MenuRosterDragSession.dragThreshold {
            current.exceededClickTravel = true
        }
        press = current
        if drag != nil {
            renderDrag(pointerY: point.y)
            return
        }
        switch current.target {
        case .headerRoutingToggle, .gatewayRoutingToggle:
            (slotViews[current.slotKey] as? any MenuGroupedRosterSlotView)?
                .setMenuHighlighted(current.hitRect.contains(point))
        case let .header(si):
            guard current.exceededClickTravel, !current.dragUnavailable else { return }
            if beginGroupDrag(sectionIndex: si) {
                renderDrag(pointerY: point.y)
            } else {
                press?.dragUnavailable = true
            }
        case let .entry(si, ei):
            guard current.exceededClickTravel, !current.dragUnavailable else { return }
            if beginEntryDrag(sectionIndex: si, entryIndex: ei) {
                renderDrag(pointerY: point.y)
            } else {
                press?.dragUnavailable = true
            }
        }
    }

    private func handlePointerUp(at point: NSPoint) {
        if let pin = pendingPinPress {
            pendingPinPress = nil
            let inside = slotViews[pin.key]?.frame.contains(point) == true
            if inside {
                switch pin.target {
                case let .codex(alias):
                    onDoubleClickCodex?(alias)
                case let .gateway(providerID, memberKey):
                    onDoubleClickGateway?(providerID, memberKey)
                }
            } else {
                resetClickSequence()
            }
            (slotViews[pin.key] as? any MenuGroupedRosterSlotView)?.setMenuHighlighted(inside)
            onPointerTrackingEnded?()
            return
        }
        guard let current = press else { return }
        press = nil
        if drag != nil {
            finishDrag(commit: true)
            return
        }
        let travelled = current.exceededClickTravel
            || abs(point.y - current.startPoint.y) >= MenuRosterDragSession.dragThreshold
        let inside: Bool
        switch current.target {
        case .headerRoutingToggle, .gatewayRoutingToggle:
            inside = current.hitRect.contains(point)
        case .header, .entry:
            let liveFrame = slotViews[current.slotKey]?.frame
            inside = !travelled && (liveFrame?.contains(point) == true || current.originalFrame.contains(point))
        }
        guard inside, let pi = selectedPanelIndex else {
            resetClickSequence()
            onPointerTrackingEnded?()
            return
        }
        switch current.target {
        case let .header(si):
            toggleSectionCollapse(si)
        case let .headerRoutingToggle(si):
            toggleGroupRouting(si)
        case .gatewayRoutingToggle:
            toggleGatewayDisabled(key: current.slotKey)
        case let .entry(si, ei):
            guard panels[pi].sections.indices.contains(si),
                  panels[pi].sections[si].entries.indices.contains(ei) else { break }
            switch panels[pi].sections[si].entries[ei] {
            case let .gateway(_, row):
                if row.allowsPinning, onDoubleClickGateway != nil {
                    recordFirstClick(key: current.slotKey)
                    scheduleOrFireSingleClick(key: current.slotKey, action: .toggleCollapse, awaitsDoubleClick: true)
                    return
                }
                toggleEntryCollapse(key: current.slotKey)
            case let .codex(alias, row):
                recordFirstClick(key: current.slotKey)
                let awaitsDoubleClick = onDoubleClickCodex != nil
                if onToggleAccountCollapse != nil {
                    scheduleOrFireSingleClick(key: current.slotKey, action: .toggleCollapse, awaitsDoubleClick: awaitsDoubleClick)
                    return
                }
                if row.allowsSingleClickSelection, onSelectCodex != nil {
                    scheduleOrFireSingleClick(key: current.slotKey, action: .select(alias: alias), awaitsDoubleClick: awaitsDoubleClick)
                    return
                }
            }
        }
        onPointerTrackingEnded?()
    }

    // MARK: Single click / double click

    private func recordFirstClick(key: String) {
        lastClickKey = key
        lastClickTimestamp = ProcessInfo.processInfo.systemUptime
        consecutiveClicksOnKey = 1
    }

    /// Codex rows always treat a repeated click as a double-click gesture (pinning only with a
    /// handler); gateway rows do so only when the account can be pinned and a handler exists.
    private func doubleClickGesture(for entry: MenuRosterEntry, providerID: String) -> DoubleClickGesture? {
        switch entry {
        case let .codex(alias, _):
            return DoubleClickGesture(pin: onDoubleClickCodex == nil ? nil : .codex(alias: alias))
        case let .gateway(memberKey, row):
            guard row.allowsPinning, onDoubleClickGateway != nil else { return nil }
            return DoubleClickGesture(pin: .gateway(providerID: providerID, memberKey: memberKey))
        }
    }

    private func scheduleOrFireSingleClick(key: String, action: SingleClickAction, awaitsDoubleClick: Bool) {
        cancelPendingSingleClick()
        let delay = doubleClickGraceInterval
        guard awaitsDoubleClick, delay > 0 else {
            performSingleClick(key: key, action: action)
            onPointerTrackingEnded?()
            return
        }
        let generation = singleClickGeneration
        pendingSingleClick = PendingSingleClick(key: key, action: action)
        // Schedule in both `.common` and `.eventTracking` so the grace timer fires while
        // the NSMenu tracking run loop owns the main thread.
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.singleClickGeneration == generation else { return }
                self.pendingSingleClickTimer = nil
                self.pendingSingleClick = nil
                self.resetClickSequence()
                self.performSingleClick(key: key, action: action)
                self.onPointerTrackingEnded?()
            }
        }
        pendingSingleClickTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func flushPendingSingleClick() {
        guard let pending = pendingSingleClick else {
            cancelPendingSingleClick()
            return
        }
        cancelPendingSingleClick()
        performSingleClick(key: pending.key, action: pending.action)
    }

    private func performSingleClick(key: String, action: SingleClickAction) {
        switch action {
        case let .select(alias):
            onSelectCodex?(alias)
        case .toggleCollapse:
            toggleEntryCollapse(key: key)
        }
    }

    private func cancelPendingSingleClick() {
        singleClickGeneration &+= 1
        pendingSingleClickTimer?.invalidate()
        pendingSingleClickTimer = nil
        pendingSingleClick = nil
    }

    private func resetClickSequence() {
        lastClickKey = nil
        lastClickTimestamp = nil
        consecutiveClicksOnKey = 0
    }

    /// Abandons every in-flight press, drag, pin press, and unfired single click without
    /// mutating state (Escape and menu dismissal must never commit a pending click).
    func cancelPendingInteractions() {
        let hadPointerWork = press != nil || pendingPinPress != nil || pendingSingleClickTimer != nil
        cancelPendingSingleClick()
        resetClickSequence()
        if let pin = pendingPinPress {
            (slotViews[pin.key] as? any MenuGroupedRosterSlotView)?.setMenuHighlighted(false)
        }
        pendingPinPress = nil
        press = nil
        tabBarView?.cancelPendingInteractions()
        if drag != nil {
            finishDrag(commit: false)
        } else {
            popCursorIfNeeded()
            if hadPointerWork {
                onPointerTrackingEnded?()
            }
        }
    }

    // MARK: Drag

    private func beginEntryDrag(sectionIndex si: Int, entryIndex ei: Int) -> Bool {
        guard let panel = currentPanel, panel.isEnabled, panel.allowsReorder, onApplySectionOrder != nil,
              panel.sections.indices.contains(si), panel.sections[si].entries.indices.contains(ei),
              panel.sections[si].entries[ei].isRanked else { return false }
        let key = panel.sections[si].entries[ei].slotKey
        let height = slotHeight(key)
        let candidates = entryDropCandidates(panel: panel, from: (si, ei), draggedHeight: height)
        guard candidates.count > 1 else { return false }
        startDrag(DragState(
            kind: .entry(sectionIndex: si, entryIndex: ei),
            draggedKeys: [key],
            relativeOffsets: [0],
            blockHeight: height,
            candidates: candidates
        ))
        return true
    }

    private func beginGroupDrag(sectionIndex si: Int) -> Bool {
        guard let panel = currentPanel, panel.isEnabled, panel.allowsReorder, onReorderGroups != nil,
              panel.sections.indices.contains(si), panel.sections[si].groupID != nil,
              panel.namedGroupCount > 1 else { return false }
        let keys = visibleSlots.filter { slot in
            switch slot.kind {
            case let .header(index): index == si
            case let .entry(index, _): index == si
            }
        }.map(\.key)
        guard let firstKey = keys.first, let blockTop = slotViews[firstKey]?.frame.minY else { return false }
        let offsets = keys.map { (slotViews[$0]?.frame.minY ?? blockTop) - blockTop }
        let blockHeight = keys.reduce(CGFloat(0)) { $0 + slotHeight($1) }
        let candidates = groupDropCandidates(panel: panel, from: si, blockHeight: blockHeight)
        guard candidates.count > 1 else { return false }
        startDrag(DragState(
            kind: .group(sectionIndex: si),
            draggedKeys: keys,
            relativeOffsets: offsets,
            blockHeight: blockHeight,
            candidates: candidates
        ))
        return true
    }

    private func entryDropCandidates(panel: MenuProviderPanelData, from: (Int, Int), draggedHeight h: CGFloat) -> [DropCandidate] {
        var result: [DropCandidate] = []
        var y = contentTop
        for (si, section) in panel.sections.enumerated() {
            var headerTop: CGFloat?
            if section.showHeader {
                headerTop = y
                y += slotHeight(section.slotKey)
            }
            let remaining = section.entries.enumerated()
                .filter { !(si == from.0 && $0.offset == from.1) }
                .map(\.element)
            if section.showHeader, section.isCollapsed, let headerTop {
                result.append(DropCandidate(
                    destination: .entry(sectionIndex: si, insertionIndex: remaining.count),
                    lineY: nil,
                    anchorMidY: headerTop + slotHeight(section.slotKey) / 2,
                    intoHeaderKey: section.slotKey
                ))
                continue
            }
            guard section.showHeader || !remaining.isEmpty || si == from.0 else { continue }
            for (index, entry) in remaining.enumerated() {
                result.append(DropCandidate(
                    destination: .entry(sectionIndex: si, insertionIndex: index),
                    lineY: y,
                    anchorMidY: y + h / 2,
                    intoHeaderKey: nil
                ))
                y += slotHeight(entry.slotKey)
            }
            result.append(DropCandidate(
                destination: .entry(sectionIndex: si, insertionIndex: remaining.count),
                lineY: y,
                anchorMidY: y + h / 2,
                intoHeaderKey: nil
            ))
        }
        return result
    }

    private func sectionBlockHeight(panel: MenuProviderPanelData, sectionIndex si: Int) -> CGFloat {
        visibleSlots.reduce(CGFloat(0)) { total, slot in
            switch slot.kind {
            case let .header(index) where index == si: total + slotHeight(slot.key)
            case let .entry(index, _) where index == si: total + slotHeight(slot.key)
            default: total
            }
        }
    }

    private func groupDropCandidates(panel: MenuProviderPanelData, from g0: Int, blockHeight h: CGFloat) -> [DropCandidate] {
        var result: [DropCandidate] = []
        var y = contentTop
        var position = 0
        var lastNamedEnd: CGFloat?
        for (si, section) in panel.sections.enumerated() where si != g0 {
            let height = sectionBlockHeight(panel: panel, sectionIndex: si)
            if section.groupID != nil {
                result.append(DropCandidate(
                    destination: .group(namedPosition: position),
                    lineY: y,
                    anchorMidY: y + h / 2,
                    intoHeaderKey: nil
                ))
                position += 1
                y += height
                lastNamedEnd = y
            } else {
                y += height
            }
        }
        if let lastNamedEnd {
            result.append(DropCandidate(
                destination: .group(namedPosition: position),
                lineY: lastNamedEnd,
                anchorMidY: lastNamedEnd + h / 2,
                intoHeaderKey: nil
            ))
        }
        return result
    }

    private func startDrag(_ state: DragState) {
        cancelPendingSingleClick()
        resetClickSequence()
        drag = state
        onDragStateChanged?(true)
        clearHover()
        if !cursorPushed {
            NSCursor.closedHand.push()
            cursorPushed = true
        }
        for (index, key) in state.draggedKeys.enumerated() {
            guard let view = slotViews[key] else { continue }
            addSubview(view, positioned: .above, relativeTo: nil)
            setDraggingAppearance(view, dragging: true, isLead: index == 0)
        }
    }

    private func setDraggingAppearance(_ view: NSView, dragging: Bool, isLead: Bool) {
        let width = currentWidth
        if let codex = view as? MenuRowContainer {
            codex.updateRow(codex.currentRow.updating(isDragging: dragging), width: width)
        } else if let gateway = view as? MenuGatewayRowContainer {
            gateway.updateRow(gateway.row.updating(isDragging: dragging), width: width)
        } else if let header = view as? MenuGroupHeaderContainer {
            header.updateRow(header.row.updating(isDragging: dragging))
        }
        view.wantsLayer = true
        view.layer?.zPosition = dragging ? 100 : 0
        view.alphaValue = (dragging && !isLead) ? 0.85 : 1
        if dragging && isLead {
            view.layer?.shadowColor = NSColor.black.cgColor
            view.layer?.shadowOpacity = 0.22
            view.layer?.shadowRadius = 6
            view.layer?.shadowOffset = CGSize(width: 0, height: -2)
        } else {
            view.layer?.shadowOpacity = 0
            view.layer?.shadowRadius = 0
            view.layer?.shadowOffset = .zero
        }
    }

    private func renderDrag(pointerY: CGFloat) {
        guard var state = drag, let current = press else { return }
        let contentBottom = contentTop + visibleContentHeight
        let maxTop = max(contentTop, contentBottom - state.blockHeight)
        let top = min(max(contentTop, pointerY - current.pressOffset), maxTop)
        for (index, key) in state.draggedKeys.enumerated() {
            slotViews[key]?.frame.origin = NSPoint(x: 0, y: top + state.relativeOffsets[index])
        }
        let best: Int?
        if case .entry = state.kind,
           let header = state.candidates.firstIndex(where: { candidate in
               guard let key = candidate.intoHeaderKey,
                     let header = slotViews[key] as? MenuGroupHeaderContainer,
                     header.row.groupID != nil else { return false }
               return pointerY >= header.frame.minY && pointerY < header.frame.maxY
           }) {
            best = header
        } else {
            let midY = top + state.blockHeight / 2
            best = state.candidates.indices.min {
                abs(state.candidates[$0].anchorMidY - midY) < abs(state.candidates[$1].anchorMidY - midY)
            }
        }
        guard best != state.currentCandidate, let best else { return }
        state.currentCandidate = best
        drag = state
        let candidate = state.candidates[best]
        layoutSlots(
            animated: window != nil,
            excluding: Set(state.draggedKeys),
            gapY: candidate.lineY,
            gapHeight: candidate.lineY == nil ? 0 : state.blockHeight
        )
        setDropTargetHeader(candidate.intoHeaderKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let lineY = candidate.lineY {
            let inset: CGFloat
            if case let .entry(sectionIndex, _) = candidate.destination,
               currentPanel?.sections[sectionIndex].showHeader == true {
                inset = 20
            } else {
                inset = 8
            }
            dropIndicatorLayer.isHidden = false
            dropIndicatorLayer.frame = CGRect(
                x: inset,
                y: max(0, min(bounds.height - 2, lineY - 1)),
                width: max(0, bounds.width - inset - 8),
                height: 2
            )
        } else {
            dropIndicatorLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func setDropTargetHeader(_ key: String?) {
        guard key != dropTargetHeaderKey else { return }
        if let previous = dropTargetHeaderKey {
            (slotViews[previous] as? MenuGroupHeaderContainer)?.setDropTargetHighlighted(false)
        }
        dropTargetHeaderKey = key
        if let key {
            (slotViews[key] as? MenuGroupHeaderContainer)?.setDropTargetHighlighted(true)
        }
    }

    private func finishDrag(commit: Bool) {
        guard let state = drag else { return }
        drag = nil
        press = nil
        popCursorIfNeeded()
        setDropTargetHeader(nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropIndicatorLayer.isHidden = true
        CATransaction.commit()
        for (index, key) in state.draggedKeys.enumerated() {
            guard let view = slotViews[key] else { continue }
            setDraggingAppearance(view, dragging: false, isLead: index == 0)
        }
        var applied = false
        if commit, let index = state.currentCandidate, state.candidates.indices.contains(index) {
            switch (state.kind, state.candidates[index].destination) {
            case let (.entry(si, ei), .entry(ts, insertion)):
                applied = commitEntryMove(fromSection: si, fromIndex: ei, toSection: ts, insertionIndex: insertion)
            case let (.group(si), .group(position)):
                applied = commitGroupMove(fromSection: si, toNamedPosition: position)
            default:
                break
            }
        }
        if !applied {
            reloadContent(rebuild: false, notifyMenu: true, animated: true)
        }
        onDragStateChanged?(false)
    }

    private func popCursorIfNeeded() {
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}
