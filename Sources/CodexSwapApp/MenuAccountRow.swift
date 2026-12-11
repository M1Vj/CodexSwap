import AppKit
import SwiftUI
import SwapKit

/// SwiftUI row rendered inside the status menu for one account.
/// Countdown strings are computed at render time; the menu rebuilds on every open,
/// so per-second ticking is unnecessary (and timers do not fire during menu tracking).
struct MenuAccountRow: View {
    let rank: Int
    let alias: String
    let isActive: Bool
    let isSticky: Bool
    let isEnabled: Bool
    let needsLogin: Bool
    let isDraining: Bool
    let cooldownUntil: Date?
    let windows: [UsageWindow]
    let costEstimate: Double?
    /// Read-only cap metadata. Settings edits remain in the Accounts pane.
    var usageLimitSettings: AccountUsageLimitSettings = .disabled
    var selectionLabel: String = "Selected"
    var resetContext: UsageResetPresentation = .init()
    var allowsSingleClick: Bool = true
    /// VoiceOver/tooltip context when the row cannot be selected (for example,
    /// while an engine switch is running). Falls back to "Unavailable".
    var disabledReason: String?
    var showDragHandle: Bool = false
    var isDragging: Bool = false
    var planLabel: String? = nil
    var isCollapsed: Bool = false
    var allowsClickToCollapse: Bool = false

    var body: some View {
        Group {
            if isCollapsed {
                collapsedBody
            } else {
                expandedBody
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            isDragging
                ? Color.accentColor.opacity(0.16)
                : (isActive ? Color.accentColor.opacity(0.10) : Color.clear)
        )
        .overlay {
            if isDragging {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
            }
        }
        .opacity(isEnabled ? 1 : 0.65)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var collapsedBody: some View {
        HStack(spacing: 5) {
            rowIdentityPrefix
            Spacer(minLength: 6)
            MenuCompactQuotaLines(
                windows: windows,
                needsLogin: needsLogin
            )
            .layoutPriority(2)
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                rowIdentityPrefix
                Spacer(minLength: 0)
                if let costText = MenuAccountPresentation.costText(costEstimate) {
                    Text(costText)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .layoutPriority(2)
                        .help("Estimated API-equivalent value of lifetime usage observed by CodexSwap; not your subscription bill or an additional charge.")
                }
            }
            if windows.isEmpty {
                Text(emptyUsageCaption)
                    .font(.system(size: 11, weight: needsLogin ? .medium : .regular))
                    .foregroundStyle(needsLogin ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                        MenuUsageWindow(window: window, context: resetContext)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var rowIdentityPrefix: some View {
        if showDragHandle {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .fixedSize()
                .layoutPriority(2)
                .accessibilityHidden(true)
        }
        Text("#\(rank)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .layoutPriority(2)
        Text(alias)
            .font(.system(size: 13, weight: isActive ? .semibold : .regular))
            .lineLimit(1)
            .truncationMode(.middle)
            .layoutPriority(1)
        if let planLabel, !planLabel.isEmpty {
            Text(planLabel)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .fixedSize()
                .layoutPriority(2)
        }
        if isSticky {
            Image(systemName: "pin.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .layoutPriority(2)
                .help(isEnabled ? "Pinned manual override; double-click to release" : "Pinned manual override")
                .accessibilityLabel("Pinned manual override")
        }
        if let statusLabel {
            Image(systemName: needsLogin ? "exclamationmark.triangle.fill" : isUsageLimitReached || cooldownUntil != nil ? "pause.circle" : isDraining ? "bolt.fill" : "gauge.with.dots.needle.50percent")
                .font(.system(size: 11))
                .foregroundStyle(needsLogin ? Color.red : Color.secondary)
                .fixedSize()
                .layoutPriority(2)
                .help(statusHelp)
                .accessibilityLabel(statusLabel)
        }
    }

    func updating(rank: Int? = nil, isDragging: Bool? = nil, isCollapsed: Bool? = nil) -> MenuAccountRow {
        MenuAccountRow(
            rank: rank ?? self.rank,
            alias: alias,
            isActive: isActive,
            isSticky: isSticky,
            isEnabled: isEnabled,
            needsLogin: needsLogin,
            isDraining: isDraining,
            cooldownUntil: cooldownUntil,
            windows: windows,
            costEstimate: costEstimate,
            usageLimitSettings: usageLimitSettings,
            selectionLabel: selectionLabel,
            resetContext: resetContext,
            allowsSingleClick: allowsSingleClick,
            disabledReason: disabledReason,
            showDragHandle: showDragHandle,
            isDragging: isDragging ?? self.isDragging,
            planLabel: planLabel,
            isCollapsed: isCollapsed ?? self.isCollapsed,
            allowsClickToCollapse: allowsClickToCollapse
        )
    }

    var tooltipSummary: String {
        var parts = ["#\(rank) \(alias)"]
        if let planLabel, !planLabel.isEmpty {
            parts.append(planLabel)
        }
        if !windows.isEmpty {
            parts.append(windows.map { "\($0.label) \($0.usedPercent)%" }.joined(separator: " · "))
        } else {
            parts.append(emptyUsageCaption)
        }
        if !isEnabled {
            parts.append(disabledReason ?? "Unavailable")
        } else {
            var hints: [String] = []
            if allowsClickToCollapse {
                hints.append(isCollapsed ? "Click to expand" : "Click to collapse")
            } else if allowsSingleClickSelection {
                hints.append("Click to select")
            }
            if showDragHandle {
                hints.append("Drag to reorder")
            }
            hints.append(isSticky ? "Double-click to release pin" : "Double-click to pin")
            parts.append(hints.joined(separator: " · "))
        }
        return parts.joined(separator: " — ")
    }

    var emptyUsageCaption: String {
        if needsLogin {
            return allowsSingleClick
                ? "Sign-in required · re-authenticate account"
                : "Sign-in required · re-authenticate in Providers"
        }
        return "Quota unavailable · refresh usage"
    }

    var accessibilitySummary: String {
        let selectionStatus: String
        if allowsSingleClick {
            selectionStatus = isActive ? selectionLabel : "Not selected"
        } else {
            selectionStatus = isActive ? selectionLabel : "Unpinned"
        }
        var parts = ["Rank \(rank)", alias]
        if let planLabel, !planLabel.isEmpty {
            parts.append(planLabel)
        }
        if isCollapsed {
            parts.append("Collapsed")
        }
        parts.append(selectionStatus)
        if !isEnabled { parts.append(disabledReason ?? "Unavailable") }
        if isSticky {
            if allowsSingleClick {
                parts.append("sticky until quota error")
            } else {
                parts.append(isEnabled ? "double-click to release" : "manual override")
            }
        } else if isEnabled && !allowsSingleClick && !isUsageLimitReached {
            parts.append("double-click to pin")
        }
        if windows.isEmpty {
            if !needsLogin {
                parts.append("Quota unavailable, refresh usage")
            }
        } else {
            parts += windows.map { "\($0.label) \($0.usedPercent)% used, \(MenuAccountPresentation.resetHelp(for: $0, context: resetContext))" }
        }
        if usageLimitSettings.enabled {
            parts.append("usage caps \(usageLimitSettings.fiveHourPercent)% 5-hour and \(usageLimitSettings.weeklyPercent)% weekly")
            if isUsageLimitReached {
                parts.append("paused by usage cap")
                if isSticky {
                    if allowsSingleClick {
                        parts.append(isEnabled ? "sticky manual override, double-click to release" : "sticky manual override")
                    }
                } else if isEnabled {
                    parts.append((allowsSingleClick && !allowsClickToCollapse)
                        ? "single-click disabled; double-click to pin a manual override"
                        : "double-click to pin a manual override")
                } else if allowsSingleClick && !allowsClickToCollapse {
                    parts.append("single-click disabled")
                }
            }
        }
        if needsLogin {
            parts.append(
                allowsSingleClick
                    ? "Sign-in required, re-authenticate account"
                    : "Sign-in required, re-authenticate in Providers"
            )
        }
        if cooldownUntil != nil { parts.append("Cooling down until limit reset") }
        if isDraining { parts.append("draining from other users") }
        if let cost = MenuAccountPresentation.costText(costEstimate) {
            parts.append("Estimated API-equivalent value \(cost), lifetime observed usage, not a bill")
        }
        return parts.joined(separator: ", ")
    }

    var statusLabel: String? {
        var parts: [String] = []
        if needsLogin { parts.append("Sign-in required") }
        if isUsageLimitReached { parts.append("Usage cap reached") }
        else if cooldownUntil != nil && !needsLogin { parts.append("Cooling down") }
        if isDraining { parts.append("Usage from others") }
        if usageLimitSettings.enabled && !isUsageLimitReached {
            parts.append("Caps \(usageLimitSettings.fiveHourPercent)% / \(usageLimitSettings.weeklyPercent)%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var statusHelp: String {
        guard usageLimitSettings.enabled else { return statusLabel ?? "" }
        let cap = "5-hour \(usageLimitSettings.fiveHourPercent)% · weekly \(usageLimitSettings.weeklyPercent)%"
        guard isUsageLimitReached else { return "\(statusLabel ?? "") · Usage caps enabled (\(cap))" }
        if isSticky {
            return isEnabled
                ? "Paused by usage cap (\(cap)); double-click to release the manual override"
                : "Paused by usage cap (\(cap)); manual override"
        }
        if !isEnabled {
            return (allowsSingleClick && !allowsClickToCollapse)
                ? "Paused by usage cap (\(cap)); single-click disabled"
                : "Paused by usage cap (\(cap))"
        }
        return (allowsSingleClick && !allowsClickToCollapse)
            ? "Paused by usage cap (\(cap)); single-click disabled, double-click to pin a manual override"
            : "Paused by usage cap (\(cap)); double-click to pin a manual override"
    }

    var allowsSingleClickSelection: Bool {
        allowsSingleClick && !isUsageLimitReached
    }

    private var isUsageLimitReached: Bool {
        guard usageLimitSettings.enabled else { return false }
        return AccountUsageLimitWindow.allCases.contains { window in
            guard let reading = AccountUsageLimitPresentation.usageWindow(for: window, in: windows) else { return false }
            return reading.usedPercent >= AccountUsageLimitPresentation.cap(for: window, settings: usageLimitSettings)
        }
    }
}

/// Menu-specific formatting keeps both windows' exact dates visible. Full year and
/// time zone remain available in help and VoiceOver, including elapsed readings.
enum MenuAccountPresentation {
    static func poolCaption(_ summary: UsageAnalytics.PoolSummary) -> String {
        "\(summary.eligibleCount)/\(summary.accountCount) accounts available"
    }

    static func resetCaption(for window: UsageWindow, context: UsageResetPresentation = .init()) -> String {
        guard let date = window.resetAt else { return "Time unavailable" }
        guard date > context.now else {
            return context.now.timeIntervalSince(date) <= 900 ? "Updating…" : "Awaiting update"
        }
        let formatter = DateFormatter()
        formatter.locale = context.locale
        formatter.calendar = context.calendar
        formatter.timeZone = context.timeZone
        let crossYear = context.calendar.component(.year, from: date) != context.calendar.component(.year, from: context.now)
        formatter.setLocalizedDateFormatFromTemplate(crossYear ? "yMMMd" : "MMMd")
        let day = formatter.string(from: date)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return "\(day), \(formatter.string(from: date))"
    }

    static func resetHelp(for window: UsageWindow, context: UsageResetPresentation = .init()) -> String {
        guard let date = window.resetAt else { return "Reset time unavailable" }
        var style = Date.FormatStyle(date: .complete, time: .complete)
        style.locale = context.locale
        style.calendar = context.calendar
        style.timeZone = context.timeZone
        return "Reset: \(date.formatted(style))"
    }

    static func costText(_ estimate: Double?) -> String? {
        guard let estimate, estimate.isFinite, estimate >= 0 else { return nil }
        return String(format: "~$%.2f", estimate)
    }

    /// Resolves the compact two-bar pair for collapsed menu rows: left bar is the
    /// 5-hour window and right bar is the weekly window. Non-5-hour windows (for
    /// example a daily/24-hour window) are never substituted into the 5-hour slot.
    static func compactWindowPair(from windows: [UsageWindow]) -> (fiveHour: UsageWindow?, weekly: UsageWindow?) {
        (
            AccountUsageLimitPresentation.usageWindow(for: .fiveHour, in: windows),
            AccountUsageLimitPresentation.usageWindow(for: .weekly, in: windows)
        )
    }

    /// Formats the displayed account label and plan badge so every known plan (`Plus`,
    /// `K12`, `Team`, `Pro`, `Free`, `Edu`, etc.) renders the same capsule badge.
    /// Strips only CodexSwap's auto-generated `" - <plan>"` disambiguation suffix/segment
    /// from the displayed label while leaving the canonical alias untouched for routing,
    /// ranking, and pinning.
    static func displayAliasAndPlanBadge(
        alias: String,
        planType: String?
    ) -> (displayAlias: String, planBadge: String?) {
        guard let plan = GatewayAccount.formatPlanLabel(planType), !plan.isEmpty else {
            return (alias, nil)
        }
        let escaped = NSRegularExpression.escapedPattern(for: plan)
        let middlePattern = #"\s+-\s+\#(escaped)(?=\s+-\s+)"#
        if let range = alias.range(of: middlePattern, options: [.regularExpression, .caseInsensitive]) {
            let stripped = alias.replacingCharacters(in: range, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                return (stripped, plan)
            }
        }
        let trailingPattern = #"\s+-\s+\#(escaped)$"#
        if let range = alias.range(of: trailingPattern, options: [.regularExpression, .caseInsensitive]) {
            let stripped = alias.replacingCharacters(in: range, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                return (stripped, plan)
            }
        }
        return (alias, plan)
    }

    /// Stretches fluid custom views (and recurses into submenus) to match the resolved
    /// `NSMenu` width whenever native items widen the menu past the initial row width.
    @MainActor
    static func synchronizeCustomViewWidths(in menu: NSMenu) {
        menu.update()
        let targetWidth = ceil(menu.size.width)
        if targetWidth > 0 {
            for item in menu.items {
                if let fluid = item.view as? any MenuWidthSynchronizable {
                    fluid.synchronizeToMenuWidth(targetWidth)
                } else if let view = item.view, view.autoresizingMask.contains(.width), view.frame.width < targetWidth {
                    view.setFrameSize(NSSize(width: targetWidth, height: view.frame.height))
                    view.layoutSubtreeIfNeeded()
                }
            }
        }
        for item in menu.items {
            if let submenu = item.submenu {
                synchronizeCustomViewWidths(in: submenu)
            }
        }
    }
}

@MainActor
protocol MenuWidthSynchronizable: NSView {
    func synchronizeToMenuWidth(_ width: CGFloat)
}

/// Line-only compact quota indicator for collapsed menu rows, with no text labels.
/// The window-list initializer keeps the 5-hour (left) / weekly (right) pairing;
/// the explicit-pair initializer lets providers without those windows choose their own two bars.
struct MenuCompactQuotaLines: View {
    static let barWidth: CGFloat = 38
    static let barHeight: CGFloat = 5

    let primary: UsageWindow?
    let secondary: UsageWindow?
    let needsLogin: Bool

    init(windows: [UsageWindow], needsLogin: Bool) {
        let pair = MenuAccountPresentation.compactWindowPair(from: windows)
        self.init(primary: pair.fiveHour, secondary: pair.weekly, needsLogin: needsLogin)
    }

    init(primary: UsageWindow?, secondary: UsageWindow?, needsLogin: Bool) {
        self.primary = primary
        self.secondary = secondary
        self.needsLogin = needsLogin
    }

    var body: some View {
        HStack(spacing: 4) {
            compactBar(for: primary)
            compactBar(for: secondary)
        }
        .fixedSize()
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func compactBar(for window: UsageWindow?) -> some View {
        let trackColor: Color = (needsLogin && window == nil)
            ? Color.red.opacity(0.22)
            : Color.primary.opacity(0.12)
        ZStack(alignment: .leading) {
            Capsule()
                .fill(trackColor)
                .frame(width: Self.barWidth, height: Self.barHeight)
            if let window {
                let clamped = min(100, max(0, window.usedPercent))
                if clamped > 0 {
                    Capsule()
                        .fill(UsageAnalytics.healthTier(usedPercent: clamped).color)
                        .frame(
                            width: max(2, Self.barWidth * CGFloat(clamped) / 100),
                            height: Self.barHeight
                        )
                }
            }
        }
        .frame(width: Self.barWidth, height: Self.barHeight, alignment: .leading)
    }
}

/// SwiftUI row rendered inside the `Paused Accounts` submenu so hovering Paused
/// Accounts immediately displays each paused account's quota windows, limits, and
/// sign-in status alongside a click-to-enable action.
struct MenuPausedAccountRow: View {
    let alias: String
    let planLabel: String?
    let isEnabled: Bool
    let needsLogin: Bool
    let cooldownUntil: Date?
    let windows: [UsageWindow]
    var usageLimitSettings: AccountUsageLimitSettings = .disabled
    var resetContext: UsageResetPresentation = .init()
    var embeddedRouting: Bool = true
    var disabledReason: String?
    var customEmptyCaption: String? = nil
    var actionLabel: String? = nil
    /// Providers whose quota is not split into 5-hour/weekly windows (Antigravity model
    /// families) turn this off so their bars are not captioned as missing Codex windows.
    var reportsMissingFiveHourWeekly: Bool = true

    var resolvedActionLabel: String {
        if let actionLabel, !actionLabel.isEmpty {
            return actionLabel
        }
        return isEnabled ? "Enable" : "Unavailable"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: needsLogin ? "exclamationmark.triangle.fill" : "pause.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(needsLogin ? Color.red : Color.secondary)
                    .fixedSize()
                    .layoutPriority(2)
                    .accessibilityHidden(true)
                Text(alias)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let planLabel, !planLabel.isEmpty {
                    Text(planLabel)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .fixedSize()
                        .layoutPriority(2)
                }
                Spacer(minLength: 4)
                Text(resolvedActionLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill((isEnabled ? Color.accentColor : Color.primary).opacity(0.10)))
                    .fixedSize()
                    .layoutPriority(2)
            }
            if windows.isEmpty {
                Text(emptyUsageCaption)
                    .font(.system(size: 11, weight: needsLogin ? .medium : .regular))
                    .foregroundStyle(needsLogin ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if windows.count <= 2 {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                        MenuUsageWindow(window: window, context: resetContext)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(stride(from: 0, to: windows.count, by: 2)), id: \.self) { start in
                        HStack(alignment: .top, spacing: 12) {
                            MenuUsageWindow(window: windows[start], context: resetContext)
                            if start + 1 < windows.count {
                                MenuUsageWindow(window: windows[start + 1], context: resetContext)
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            if let missingWindowCaption {
                Text(missingWindowCaption)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if needsLogin && !windows.isEmpty {
                Text(signInGuidance)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if usageLimitSettings.enabled {
                Text("Usage caps: 5h \(usageLimitSettings.fiveHourPercent)% · Weekly \(usageLimitSettings.weeklyPercent)%")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .opacity(isEnabled ? 1 : 0.65)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    var signInGuidance: String {
        embeddedRouting
            ? "Sign-in required · re-authenticate in Providers"
            : "Sign-in required · re-authenticate account"
    }

    var missingWindowCaption: String? {
        guard reportsMissingFiveHourWeekly, !windows.isEmpty else { return nil }
        let pair = MenuAccountPresentation.compactWindowPair(from: windows)
        switch (pair.fiveHour, pair.weekly) {
        case (nil, .some):
            return "5-hour quota unavailable"
        case (.some, nil):
            return "Weekly quota unavailable"
        case (nil, nil):
            return "5-hour & weekly quota unavailable"
        case (.some, .some):
            return nil
        }
    }

    var emptyUsageCaption: String {
        if needsLogin {
            return signInGuidance
        }
        if let customEmptyCaption, !customEmptyCaption.isEmpty {
            return customEmptyCaption
        }
        return "Quota unavailable · refresh usage"
    }

    var tooltipSummary: String {
        var parts = [alias]
        if let planLabel, !planLabel.isEmpty {
            parts.append(planLabel)
        }
        parts.append("Paused")
        if !windows.isEmpty {
            parts.append(windows.map { "\($0.label) \($0.usedPercent)%" }.joined(separator: " · "))
            if let missingWindowCaption {
                parts.append(missingWindowCaption)
            }
            if needsLogin {
                parts.append(signInGuidance)
            }
        } else {
            parts.append(emptyUsageCaption)
        }
        if usageLimitSettings.enabled {
            parts.append("Caps \(usageLimitSettings.fiveHourPercent)% / \(usageLimitSettings.weeklyPercent)%")
        }
        if isEnabled {
            parts.append("Click to enable routing")
        } else {
            parts.append(disabledReason ?? resolvedActionLabel)
        }
        return parts.joined(separator: " — ")
    }

    var accessibilitySummary: String {
        var parts = [alias]
        if let planLabel, !planLabel.isEmpty {
            parts.append(planLabel)
        }
        parts.append("Paused")
        if windows.isEmpty {
            parts.append(emptyUsageCaption)
        } else {
            parts += windows.map { "\($0.label) \($0.usedPercent)% used, \(MenuAccountPresentation.resetHelp(for: $0, context: resetContext))" }
            if let missingWindowCaption {
                parts.append(missingWindowCaption)
            }
            if needsLogin {
                parts.append(signInGuidance)
            }
        }
        if usageLimitSettings.enabled {
            parts.append("usage caps \(usageLimitSettings.fiveHourPercent)% 5-hour and \(usageLimitSettings.weeklyPercent)% weekly")
        }
        if cooldownUntil != nil {
            parts.append("Cooling down until limit reset")
        }
        if isEnabled {
            parts.append("Click to enable routing")
        } else {
            parts.append(disabledReason ?? resolvedActionLabel)
        }
        return parts.joined(separator: ", ")
    }
}

private struct HostedMenuPausedAccountRow: View {
    let row: MenuPausedAccountRow

    var body: some View {
        row.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Interactive AppKit container hosting a `MenuPausedAccountRow` inside the
/// `Paused Accounts` submenu so hovering highlights and displays full quota/limits
/// while clicking re-enables routing.
@MainActor
final class MenuPausedAccountRowContainer: NSView, NSMenuItemValidation, MenuWidthSynchronizable {
    let row: MenuPausedAccountRow
    private let hostingView: NSHostingView<HostedMenuPausedAccountRow>
    private let onEnable: () -> Void
    private var isTrackingPress = false
    var onPointerTrackingEnded: (() -> Void)?
    var isTrackingPointer: Bool { isTrackingPress }
    private var hovering = false {
        didSet {
            layer?.backgroundColor = hovering && row.isEnabled
                ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor
                : nil
        }
    }

    init(row: MenuPausedAccountRow, width: CGFloat = 360, onEnable: @escaping () -> Void) {
        self.row = row
        self.onEnable = onEnable
        let finalWidth = max(280, min(width, 400))
        let measured = NSHostingView(rootView: row.frame(width: finalWidth))
        let height = max(36, ceil(measured.fittingSize.height))
        let hosting = NSHostingView(rootView: HostedMenuPausedAccountRow(row: row))
        hosting.sizingOptions = []
        self.hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: finalWidth, height: height))
        autoresizingMask = [.width]
        wantsLayer = true
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(row.accessibilitySummary)
        setAccessibilityEnabled(row.isEnabled)
        toolTip = row.tooltipSummary
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        let height = max(36, ceil(NSHostingView(rootView: row.frame(width: width)).fittingSize.height))
        setFrameSize(NSSize(width: width, height: height))
        layoutSubtreeIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelPointerPress()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
    }

    override func mouseExited(with event: NSEvent) {
        if !isTrackingPress {
            hovering = false
        }
    }

    func setMenuHighlighted(_ highlighted: Bool) {
        hovering = highlighted
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        row.isEnabled
    }

    @objc func selectFromMenu(_ sender: Any?) {
        _ = accessibilityPerformPress()
    }

    override var acceptsFirstResponder: Bool { row.isEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard row.isEnabled else { return false }
        onEnable()
        return true
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76, 49].contains(event.keyCode) {
            _ = accessibilityPerformPress()
        } else {
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard row.isEnabled, event.clickCount == 1 else { return }
        isTrackingPress = true
        hovering = true
        guard let window else { return }
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .rightMouseDown, .keyDown],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { [weak self] trackedEvent, stop in
            guard let self, let trackedEvent, self.isTrackingPress else {
                stop.pointee = true
                return
            }
            switch trackedEvent.type {
            case .leftMouseDragged:
                let localPoint = self.convert(trackedEvent.locationInWindow, from: nil)
                self.hovering = self.bounds.contains(localPoint)
            case .leftMouseUp:
                let localPoint = self.convert(trackedEvent.locationInWindow, from: nil)
                self.finishPointerPress(at: localPoint)
                stop.pointee = true
            case .rightMouseDown:
                self.cancelPointerPress()
                stop.pointee = true
            case .keyDown:
                if trackedEvent.keyCode == 53 {
                    self.cancelPointerPress()
                    stop.pointee = true
                }
            default:
                break
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        hovering = bounds.contains(localPoint)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        finishPointerPress(at: localPoint)
    }

    private func finishPointerPress(at point: NSPoint) {
        let wasTracking = isTrackingPress
        let shouldEnable = wasTracking && row.isEnabled && bounds.contains(point)
        isTrackingPress = false
        hovering = false
        if shouldEnable {
            onEnable()
        }
        if wasTracking {
            onPointerTrackingEnded?()
        }
    }

    private func cancelPointerPress() {
        let wasTracking = isTrackingPress
        isTrackingPress = false
        hovering = false
        if wasTracking {
            onPointerTrackingEnded?()
        }
    }
}

struct MenuPausedSubmenuEntry {
    let menuTitle: String
    let row: MenuPausedAccountRow
    let onEnable: () -> Void
}

/// Manages a single provider-scoped `Paused Accounts (N)` submenu item in the status menu
/// and updates its visibility, title, and submenu rows live whenever the active provider tab changes.
@MainActor
final class MenuPausedAccountsMenuController {
    private(set) weak var menuItem: NSMenuItem?
    private(set) var selectedProviderID: String?
    private var entriesByProvider: [String: [MenuPausedSubmenuEntry]] = [:]
    private let activeContainers = NSHashTable<MenuPausedAccountRowContainer>.weakObjects()
    var onPointerTrackingEnded: (() -> Void)?

    var isTrackingPointer: Bool {
        activeContainers.allObjects.contains(where: \.isTrackingPointer)
    }

    func reset() {
        menuItem = nil
        selectedProviderID = nil
        entriesByProvider = [:]
        activeContainers.removeAllObjects()
    }

    @discardableResult
    func configure(
        entriesByProvider: [String: [MenuPausedSubmenuEntry]],
        selectedProviderID: String,
        in menu: NSMenu,
        delegate: NSMenuDelegate?,
        width: CGFloat = 360
    ) -> NSMenuItem? {
        reset()
        let normalized = Dictionary(
            entriesByProvider.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )
        self.entriesByProvider = normalized
        guard normalized.values.contains(where: { !$0.isEmpty }) else {
            self.selectedProviderID = selectedProviderID.lowercased()
            return nil
        }
        let item = NSMenuItem(title: "Paused Accounts (0)", action: nil, keyEquivalent: "")
        menu.addItem(item)
        self.menuItem = item
        update(forProviderID: selectedProviderID, in: menu, delegate: delegate, width: width)
        return item
    }

    func update(
        forProviderID providerID: String,
        in menu: NSMenu,
        delegate: NSMenuDelegate?,
        width: CGFloat = 360
    ) {
        let normalizedID = providerID.lowercased()
        selectedProviderID = normalizedID
        guard let item = menuItem else { return }
        activeContainers.removeAllObjects()
        let entries = entriesByProvider[normalizedID] ?? []
        if entries.isEmpty {
            item.title = "Paused Accounts (0)"
            item.submenu = nil
            item.isHidden = true
        } else {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            submenu.delegate = delegate
            for entry in entries {
                let container = MenuPausedAccountRowContainer(row: entry.row, width: width, onEnable: entry.onEnable)
                container.onPointerTrackingEnded = { [weak self] in
                    self?.onPointerTrackingEnded?()
                }
                activeContainers.add(container)
                let rowItem = NSMenuItem(
                    title: entry.menuTitle,
                    action: #selector(MenuPausedAccountRowContainer.selectFromMenu(_:)),
                    keyEquivalent: ""
                )
                rowItem.target = container
                rowItem.view = container
                rowItem.isEnabled = entry.row.isEnabled
                rowItem.toolTip = entry.row.tooltipSummary
                submenu.addItem(rowItem)
            }
            MenuAccountPresentation.synchronizeCustomViewWidths(in: submenu)
            item.title = "Paused Accounts (\(entries.count))"
            item.submenu = submenu
            item.isHidden = false
        }
        if menu.items.contains(where: { $0 === item }) {
            menu.itemChanged(item)
            menu.update()
        }
    }
}

private struct MenuUsageWindow: View {
    let window: UsageWindow
    let context: UsageResetPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(UsageAnalytics.healthTier(usedPercent: window.usedPercent).color.opacity(0.28))
                        .frame(width: geometry.size.width * CGFloat(min(100, max(0, window.usedPercent))) / 100)
                    Text("\(window.label) \(window.usedPercent)%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 5)
                }
            }
            .frame(height: 16)
            Text(MenuAccountPresentation.resetCaption(for: window, context: context))
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(MenuAccountPresentation.resetHelp(for: window, context: context))
    }
}

struct MenuSummaryView: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 12, weight: .semibold))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @MainActor
    func makeMenuView(width: CGFloat) -> NSView {
        MenuFluidContainer(content: self, initialWidth: width)
    }
}

@MainActor
final class MenuFluidContainer: NSView, MenuWidthSynchronizable {
    private let hostingView: NSView
    private let measureHeight: @MainActor (CGFloat) -> CGFloat

    init<Content: View>(content: Content, initialWidth: CGFloat, minimumHeight: CGFloat = 1) {
        let measure: @MainActor (CGFloat) -> CGFloat = { width in
            max(minimumHeight, ceil(NSHostingView(rootView: content.frame(width: width)).fittingSize.height))
        }
        let hosting = NSHostingView(rootView: content.frame(maxWidth: .infinity, alignment: .leading))
        hosting.sizingOptions = []
        self.hostingView = hosting
        self.measureHeight = measure
        super.init(frame: NSRect(x: 0, y: 0, width: initialWidth, height: measure(initialWidth)))
        autoresizingMask = [.width]
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        setFrameSize(NSSize(width: width, height: measureHeight(width)))
        layoutSubtreeIfNeeded()
    }
}

/// Horizontal usage bar with a percent label; fill color follows the health tier.
/// The track flexes to fill the row so wide menus never leave dead space.
struct UsageBar: View {
    let label: String
    let usedPercent: Int
    let tier: HealthTier
    let caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(usedPercent)%")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(tier.color)
                Text(caption ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(tier.color)
                        .frame(width: max(2, proxy.size.width * CGFloat(usedPercent) / 100))
                }
            }
            .frame(height: 4)
        }
        .frame(minWidth: 96, maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(usedPercent)% used\(caption.map { ", \($0)" } ?? "")")
    }
}

extension HealthTier {
    var color: Color {
        switch self {
        case .healthy: .green
        case .strained: .orange
        case .critical: .red
        }
    }
}

private struct HostedMenuAccountRow: View {
    let row: MenuAccountRow

    var body: some View {
        row.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// AppKit container that hosts a SwiftUI row inside an NSMenuItem and forwards clicks
/// to the menu action (custom views do not activate items by themselves).
@MainActor
final class MenuRowContainer: NSView, NSMenuItemValidation, MenuWidthSynchronizable {
    private var row: MenuAccountRow
    private let hostingView: NSHostingView<HostedMenuAccountRow>
    private var onSelect: (() -> Void)?
    private var onDoubleClick: (() -> Void)?
    private var onToggleCollapse: (() -> Void)?
    private var onMoveUp: (() -> Void)?
    private var onMoveDown: (() -> Void)?
    private let rowIsEnabled: Bool
    private var rowAllowsSingleClickSelection: Bool
    private var hovering = false {
        didSet { layer?.backgroundColor = hovering && rowIsEnabled ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor : nil }
    }

    var currentRow: MenuAccountRow { row }
    var forwardsEventsToParentRoster: Bool = false {
        didSet {
            if forwardsEventsToParentRoster != oldValue {
                updateTrackingAreas()
            }
        }
    }

    private static func minimumHeight(for row: MenuAccountRow) -> CGFloat {
        row.isCollapsed ? 26 : 36
    }

    init(
        row: MenuAccountRow,
        width: CGFloat,
        isEnabled: Bool,
        onSelect: @escaping () -> Void,
        onDoubleClick: (() -> Void)? = nil,
        onToggleCollapse: (() -> Void)? = nil,
        onMoveUp: (() -> Void)? = nil,
        onMoveDown: (() -> Void)? = nil
    ) {
        self.row = row
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.onToggleCollapse = onToggleCollapse
        self.onMoveUp = onMoveUp
        self.onMoveDown = onMoveDown
        self.rowIsEnabled = isEnabled
        self.rowAllowsSingleClickSelection = row.allowsSingleClickSelection
        let finalWidth = max(280, min(width, 400))
        // Measure at the initial menu width so wrapped dates never lose their last line,
        // while keeping the live hosted SwiftUI row fluid when NSMenu widens past it.
        let measured = NSHostingView(rootView: row.frame(width: finalWidth))
        let height = max(Self.minimumHeight(for: row), ceil(measured.fittingSize.height))
        let hosting = NSHostingView(rootView: HostedMenuAccountRow(row: row))
        hosting.sizingOptions = []
        self.hostingView = hosting
        super.init(frame: NSRect(x: 0, y: 0, width: finalWidth, height: height))
        autoresizingMask = [.width]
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

    func updateRow(_ updatedRow: MenuAccountRow, width: CGFloat) {
        row = updatedRow
        rowAllowsSingleClickSelection = updatedRow.allowsSingleClickSelection
        hostingView.rootView = HostedMenuAccountRow(row: updatedRow)
        let effectiveWidth = width > 0 ? width : frame.width
        let height = max(Self.minimumHeight(for: updatedRow), ceil(NSHostingView(rootView: updatedRow.frame(width: effectiveWidth)).fittingSize.height))
        if frame.width != effectiveWidth || frame.height != height {
            setFrameSize(NSSize(width: effectiveWidth, height: height))
            layoutSubtreeIfNeeded()
        }
        refreshAccessibility()
    }

    func updateMoveActions(onMoveUp: (() -> Void)?, onMoveDown: (() -> Void)?) {
        self.onMoveUp = onMoveUp
        self.onMoveDown = onMoveDown
        refreshAccessibility()
    }

    private func refreshAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole((row.allowsSingleClickSelection || onToggleCollapse != nil) ? .button : .group)
        setAccessibilityLabel(row.accessibilitySummary)
        setAccessibilityEnabled(rowIsEnabled)
        if rowIsEnabled {
            var actions: [NSAccessibilityCustomAction] = []
            if onToggleCollapse != nil {
                actions.append(NSAccessibilityCustomAction(
                    name: row.isCollapsed ? "Expand account details" : "Collapse account details",
                    target: self,
                    selector: #selector(performToggleCollapseAction)
                ))
            }
            if onDoubleClick != nil {
                actions.append(NSAccessibilityCustomAction(
                    name: row.isSticky ? "Release manual override" : "Pin manual override",
                    target: self,
                    selector: #selector(performPinAction)
                ))
            }
            if onMoveUp != nil {
                actions.append(NSAccessibilityCustomAction(
                    name: "Move up in ranking",
                    target: self,
                    selector: #selector(performMoveUpAction)
                ))
            }
            if onMoveDown != nil {
                actions.append(NSAccessibilityCustomAction(
                    name: "Move down in ranking",
                    target: self,
                    selector: #selector(performMoveDownAction)
                ))
            }
            setAccessibilityCustomActions(actions.isEmpty ? nil : actions)
            var helpParts: [String] = []
            if onToggleCollapse != nil {
                helpParts.append("Click to \(row.isCollapsed ? "expand" : "collapse") quota details")
            }
            if onDoubleClick != nil, !row.allowsSingleClickSelection {
                helpParts.append("Double-click or use Actions to \(row.isSticky ? "release" : "pin") manual override")
            }
            if onMoveUp != nil || onMoveDown != nil {
                helpParts.append("Use Move up or Move down actions to reorder.")
            }
            if helpParts.isEmpty {
                setAccessibilityHelp(nil)
            } else if helpParts.count == 1 {
                setAccessibilityHelp(helpParts[0])
            } else {
                setAccessibilityHelp(helpParts.joined(separator: ". "))
            }
        } else {
            setAccessibilityCustomActions(nil)
            setAccessibilityHelp(nil)
        }
        toolTip = row.tooltipSummary
    }

    func synchronizeToMenuWidth(_ width: CGFloat) {
        guard width > frame.width else { return }
        let height = max(Self.minimumHeight(for: row), ceil(NSHostingView(rootView: row.frame(width: width)).fittingSize.height))
        setFrameSize(NSSize(width: width, height: height))
        layoutSubtreeIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard !forwardsEventsToParentRoster else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hovering = false
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !forwardsEventsToParentRoster else { return }
        hovering = true
    }

    override func mouseExited(with event: NSEvent) {
        guard !forwardsEventsToParentRoster else { return }
        hovering = false
    }

    func setMenuHighlighted(_ highlighted: Bool) { hovering = highlighted }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        rowIsEnabled && (rowAllowsSingleClickSelection || onToggleCollapse != nil)
    }

    @objc func selectFromMenu(_ sender: Any?) {
        _ = accessibilityPerformPress()
    }

    override var acceptsFirstResponder: Bool { rowIsEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard rowIsEnabled else { return false }
        if let onToggleCollapse {
            onToggleCollapse()
            return true
        }
        guard rowAllowsSingleClickSelection else { return false }
        onSelect?()
        return true
    }

    @objc private func performToggleCollapseAction() -> Bool {
        guard rowIsEnabled, let onToggleCollapse else { return false }
        onToggleCollapse()
        return true
    }

    @objc private func performPinAction() -> Bool {
        guard rowIsEnabled, let onDoubleClick else { return false }
        onDoubleClick()
        return true
    }

    @objc private func performMoveUpAction() -> Bool {
        guard rowIsEnabled, let onMoveUp else { return false }
        onMoveUp()
        return true
    }

    @objc private func performMoveDownAction() -> Bool {
        guard rowIsEnabled, let onMoveDown else { return false }
        onMoveDown()
        return true
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76, 49].contains(event.keyCode) {
            _ = accessibilityPerformPress()
        } else {
            super.keyDown(with: event)
        }
    }

    /// Custom views bypass NSMenuItem's enabled state, so the disabled guard lives here.
    override func mouseDown(with event: NSEvent) {
        if forwardsEventsToParentRoster {
            super.mouseDown(with: event)
            return
        }
        guard rowIsEnabled else { return }
        if event.clickCount == 2 {
            onDoubleClick?()
        } else if event.clickCount == 1, rowAllowsSingleClickSelection {
            onSelect?()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if forwardsEventsToParentRoster {
            super.mouseUp(with: event)
            return
        }
        // Absorb mouse release so NSMenu never dismisses accidentally during single/double clicks.
    }
}
