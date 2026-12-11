import AppKit
import SwiftUI
import SwapKit

// MARK: - Group header

/// Collapsible header for one account group inside the provider roster. The trailing
/// routing pill occupies a fixed hit zone so the AppKit roster can tell a routing
/// toggle apart from a collapse/expand click or a drag.
struct MenuGroupHeaderRow: View, Equatable {
    static let height: CGFloat = 28
    static let horizontalPadding: CGFloat = 10
    /// Width of the trailing routing pill hit zone (excluding `horizontalPadding`).
    static let routingToggleHitWidth: CGFloat = 54

    let groupID: UUID?
    let name: String
    let memberCount: Int
    var rankRange: ClosedRange<Int>? = nil
    var routingEnabled: Bool = true
    var isCollapsed: Bool = false
    var showDragHandle: Bool = false
    var isDragging: Bool = false
    var canToggleRouting: Bool = true

    var isUngrouped: Bool { groupID == nil }

    /// True when the trailing routing pill is drawn and clickable.
    var showsRoutingToggle: Bool { groupID != nil }

    var body: some View {
        HStack(spacing: 5) {
            if showDragHandle && groupID != nil {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 10)
                .fixedSize()
                .accessibilityHidden(true)
            Text(displayName)
                .font(.system(size: isUngrouped ? 11 : 12, weight: .semibold))
                .foregroundStyle(isUngrouped ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(badgeText)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .fixedSize()
                .layoutPriority(2)
            if groupID != nil && !routingEnabled {
                Text("Routing Off")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                    .fixedSize()
                    .layoutPriority(2)
            }
            Spacer(minLength: 4)
            if showsRoutingToggle {
                routingPill
                    .frame(width: Self.routingToggleHitWidth, alignment: .trailing)
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(height: Self.height)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDragging ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .overlay {
            if isDragging {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var routingPill: some View {
        let isOn = routingEnabled
        return Text(isOn ? "On" : "Off")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
            .frame(width: 34)
            .padding(.vertical, 2)
            .background(
                Capsule().fill((isOn ? Color.accentColor : Color.primary).opacity(isOn ? 0.14 : 0.08))
            )
            .overlay(
                Capsule().strokeBorder((isOn ? Color.accentColor : Color.primary).opacity(isOn ? 0.30 : 0.12), lineWidth: 0.5)
            )
            .opacity(canToggleRouting ? 1 : 0.55)
            .fixedSize()
            .help(routingHelp)
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return isUngrouped ? "Ungrouped" : "Untitled Group" }
        return trimmed
    }

    var badgeText: String {
        let count = "\(max(0, memberCount))"
        guard let rankRange else { return count }
        let ranks = rankRange.lowerBound == rankRange.upperBound
            ? "#\(rankRange.lowerBound)"
            : "#\(rankRange.lowerBound)–\(rankRange.upperBound)"
        return "\(count) · \(ranks)"
    }

    var routingHelp: String {
        guard canToggleRouting else { return routingEnabled ? "Group routing on" : "Group routing off" }
        return routingEnabled ? "Group routing on · click to turn off" : "Group routing off · click to turn on"
    }

    func updating(
        rankRange: ClosedRange<Int>?? = nil,
        memberCount: Int? = nil,
        routingEnabled: Bool? = nil,
        isCollapsed: Bool? = nil,
        isDragging: Bool? = nil,
        showDragHandle: Bool? = nil
    ) -> MenuGroupHeaderRow {
        MenuGroupHeaderRow(
            groupID: groupID,
            name: name,
            memberCount: memberCount ?? self.memberCount,
            rankRange: rankRange ?? self.rankRange,
            routingEnabled: routingEnabled ?? self.routingEnabled,
            isCollapsed: isCollapsed ?? self.isCollapsed,
            showDragHandle: showDragHandle ?? self.showDragHandle,
            isDragging: isDragging ?? self.isDragging,
            canToggleRouting: canToggleRouting
        )
    }

    var tooltipSummary: String {
        var parts = [displayName]
        let noun = memberCount == 1 ? "account" : "accounts"
        parts.append("\(max(0, memberCount)) \(noun)")
        if let rankRange {
            parts.append(rankRange.lowerBound == rankRange.upperBound
                ? "rank #\(rankRange.lowerBound)"
                : "ranks #\(rankRange.lowerBound)–\(rankRange.upperBound)")
        }
        if groupID != nil {
            parts.append(routingEnabled ? "Routing on" : "Routing off")
        }
        var hints = [isCollapsed ? "Click to expand" : "Click to collapse"]
        if groupID != nil && canToggleRouting {
            hints.append("Click On/Off or press Shift+Return or Option+Space to toggle routing")
        }
        if showDragHandle && groupID != nil {
            hints.append("Drag to reorder groups")
        }
        parts.append(hints.joined(separator: " · "))
        return parts.joined(separator: " — ")
    }

    var accessibilitySummary: String {
        var parts = [isUngrouped ? "\(displayName) accounts" : "Group \(displayName)"]
        let noun = memberCount == 1 ? "account" : "accounts"
        parts.append("\(max(0, memberCount)) \(noun)")
        if let rankRange {
            parts.append(rankRange.lowerBound == rankRange.upperBound
                ? "rank \(rankRange.lowerBound)"
                : "ranks \(rankRange.lowerBound) to \(rankRange.upperBound)")
        }
        parts.append(isCollapsed ? "Collapsed" : "Expanded")
        if groupID != nil {
            parts.append(routingEnabled ? "Routing on" : "Routing off")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Gateway account row

/// Menu row for one non-Codex gateway account (Antigravity, Claude, Gemini, Kimi,
/// Copilot, ...). Mirrors `MenuAccountRow` metrics in both expanded and collapsed modes.
struct MenuGatewayAccountRow: View {
    static let collapsedMinimumHeight: CGFloat = 26
    static let expandedMinimumHeight: CGFloat = 36
    static let horizontalPadding: CGFloat = 10
    /// Width of the trailing Paused pill hit zone (excluding `horizontalPadding`).
    static let routingToggleHitWidth: CGFloat = 56
    /// Height of the top line that hosts the routing pill in expanded mode.
    static let topLineHitHeight: CGFloat = 26

    let rank: Int
    let memberKey: String
    let displayIdentity: String
    var planLabel: String? = nil
    let providerName: String
    var isDisabled: Bool = false
    var isDisabledByGroup: Bool = false
    var canManage: Bool = true
    var isEnabled: Bool = true
    var statusText: String = ""
    var statusSymbol: String = "circle.fill"
    var statusTone: GatewayAccountStatusTone = .unknown
    var countsText: String? = nil
    var freshnessText: String? = nil
    var observedPercent: Double? = nil
    var windows: [UsageWindow] = []
    var showDragHandle: Bool = false
    var isRankable: Bool = true
    var isDragging: Bool = false
    var isCollapsed: Bool = false
    var disabledReason: String? = nil
    var resetContext: UsageResetPresentation = .init()
    /// Provider-chosen collapsed bars (Antigravity model families); nil keeps 5h/Weekly pairing.
    var compactPair: (primary: UsageWindow?, secondary: UsageWindow?)? = nil
    var needsLogin: Bool = false
    var quotaNoticeText: String? = nil
    var isActive: Bool = false
    var isSticky: Bool = false
    var selectionLabel: String = "Unpinned"

    static let signInGuidance = "Sign-in required · re-authenticate in Providers"

    /// True when routing can be paused/resumed (keyboard shortcut, VoiceOver, or the Paused pill).
    var allowsRoutingToggle: Bool { canManage && isEnabled && !isDisabledByGroup }

    /// True only when a trailing status/routing badge should be drawn (never draws "On" for normal enabled rows).
    var showsTrailingBadge: Bool { !canManage || isDisabledByGroup || isDisabled }

    /// True only when the trailing badge itself is clickable to toggle routing (e.g., an inline "Paused" pill).
    var showsClickableRoutingPill: Bool { showsTrailingBadge && allowsRoutingToggle }

    /// True when a double-click can pin or release a manual override for this account.
    var allowsPinning: Bool { canManage && isEnabled && !isDisabled && !isDisabledByGroup }

    var rankLabel: String? { (canManage && isRankable) ? "#\(rank)" : nil }

    var isDimmed: Bool { isDisabled || isDisabledByGroup || !isEnabled }

    var body: some View {
        Group {
            if isCollapsed {
                collapsedBody
            } else {
                expandedBody
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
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
        .opacity(isDimmed ? 0.65 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    var resolvedCompactPair: (primary: UsageWindow?, secondary: UsageWindow?)? {
        if let compactPair {
            return (compactPair.primary != nil || compactPair.secondary != nil || needsLogin) ? compactPair : nil
        }
        guard !windows.isEmpty || needsLogin else { return nil }
        let pair = MenuAccountPresentation.compactWindowPair(from: windows)
        return (pair.fiveHour, pair.weekly)
    }

    private var collapsedBody: some View {
        HStack(spacing: 5) {
            identityPrefix(compact: true)
            Spacer(minLength: 6)
            if let pair = resolvedCompactPair {
                MenuCompactQuotaLines(
                    primary: pair.primary,
                    secondary: pair.secondary,
                    needsLogin: compactTrackAlert
                )
                .layoutPriority(2)
            } else if let observedPercent {
                MenuGatewayObservedBar(percent: observedPercent)
                    .frame(width: MenuCompactQuotaLines.barWidth * 2 + 4)
                    .layoutPriority(2)
            }
            if showsTrailingBadge {
                routingPill
            }
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                identityPrefix(compact: false)
                Spacer(minLength: 4)
                if showsTrailingBadge {
                    routingPill
                }
            }
            if !windows.isEmpty {
                usageGrid
            } else if needsLogin {
                Text(Self.signInGuidance)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let notice = visibleQuotaNotice {
                quotaNoticeLine(notice)
            } else {
                detailLine
            }
        }
    }

    private var visibleQuotaNotice: String? {
        guard let quotaNoticeText, !quotaNoticeText.isEmpty else { return nil }
        return quotaNoticeText
    }

    /// Codex-style quiet empty-quota caption; counts and freshness move to the tooltip and VoiceOver.
    private func quotaNoticeLine(_ notice: String) -> some View {
        HStack(spacing: 6) {
            if showsAttentionStatus, !statusText.isEmpty {
                Text(statusText)
                    .font(.system(size: 11, weight: statusTone == .critical ? .medium : .regular))
                    .foregroundStyle(statusTone.color)
                    .lineLimit(1)
                    .layoutPriority(2)
            }
            Text(notice)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Two columns per row; a single row for up to two windows (Codex parity), wrapped
    /// rows padded with an empty cell so the columns line up for 3+ buckets.
    @ViewBuilder
    private var usageGrid: some View {
        if windows.count <= 2 {
            HStack(alignment: .top, spacing: 12) {
                ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                    MenuGatewayUsageWindow(window: window, context: resetContext)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(stride(from: 0, to: windows.count, by: 2)), id: \.self) { start in
                    HStack(alignment: .top, spacing: 12) {
                        MenuGatewayUsageWindow(window: windows[start], context: resetContext)
                        if start + 1 < windows.count {
                            MenuGatewayUsageWindow(window: windows[start + 1], context: resetContext)
                        } else {
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }

    private var compactTrackAlert: Bool { needsLogin || statusTone == .critical }

    private var windowSummaries: [String] {
        windows.map {
            "\($0.label) \($0.usedPercent)% used, \(MenuAccountPresentation.resetHelp(for: $0, context: resetContext))"
        }
    }

    /// Sign-in guidance wins; otherwise the live-quota notice explains an empty quota area.
    private var quotaAlertText: String? {
        if needsLogin { return Self.signInGuidance }
        guard windows.isEmpty, let quotaNoticeText, !quotaNoticeText.isEmpty else { return nil }
        return quotaNoticeText
    }

    @ViewBuilder
    private func identityPrefix(compact: Bool) -> some View {
        if showDragHandle {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .fixedSize()
                .layoutPriority(2)
                .accessibilityHidden(true)
        }
        if let rankLabel {
            Text(rankLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .layoutPriority(2)
        }
        Text(displayIdentity)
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
                .help(allowsPinning ? "Pinned manual override; double-click to release" : "Pinned manual override")
                .accessibilityLabel("Pinned manual override")
        }
        if showsAlertIcon {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(needsLogin || statusTone == .critical ? Color.red : Color.orange)
                .fixedSize()
                .layoutPriority(2)
                .help(needsLogin ? Self.signInGuidance : statusText)
                .accessibilityHidden(true)
        }
    }

    /// Healthy rows stay quiet; only sign-in, critical, or warning states draw an alert glyph.
    private var showsAlertIcon: Bool { needsLogin || showsAttentionStatus }

    private var showsAttentionStatus: Bool {
        statusTone == .critical || statusTone == .warning
    }

    /// Used only when no quota notice applies (non-quota providers keep their observed detail line).
    private var detailLine: some View {
        HStack(spacing: 6) {
            if let observedPercent {
                MenuGatewayObservedBar(percent: observedPercent)
                    .frame(width: 64)
                Text("\(Int(observedPercent.rounded()))%")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if !statusText.isEmpty {
                Text(statusText)
                    .font(.system(size: 11, weight: statusTone == .critical ? .medium : .regular))
                    .foregroundStyle(showsAttentionStatus ? statusTone.color : Color.secondary)
                    .lineLimit(1)
                    .layoutPriority(showsAttentionStatus ? 2 : 1)
            }
            if let countsText, !countsText.isEmpty {
                Text(countsText)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Spacer(minLength: 0)
            if let freshnessText, !freshnessText.isEmpty {
                Text(freshnessText)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var routingPill: some View {
        let label = routingPillLabel
        let tint: Color
        if !canManage {
            tint = .secondary
        } else {
            tint = isDisabledByGroup ? .orange : (isDisabled ? .secondary : .green)
        }
        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(isDisabled && !isDisabledByGroup ? 0.10 : 0.14)))
            .overlay(Capsule().strokeBorder(tint.opacity(allowsRoutingToggle ? 0.30 : 0.12), lineWidth: 0.5))
            .opacity(allowsRoutingToggle || isDisabledByGroup ? 1 : 0.7)
            .fixedSize()
            .frame(minWidth: Self.routingToggleHitWidth - 8, alignment: .trailing)
            .layoutPriority(3)
            .help(routingHelp)
    }

    var routingPillLabel: String {
        if !canManage { return "Unmanaged" }
        if isDisabledByGroup { return "Group Off" }
        return isDisabled ? "Paused" : "On"
    }

    var routingHelp: String {
        if !canManage { return GatewayAccountListPresentation.unmanagedHelp }
        if isDisabledByGroup { return "Routing paused by its group" }
        if !isEnabled { return disabledReason ?? "Unavailable" }
        guard showsClickableRoutingPill else { return "Routing on" }
        return "Paused · click to resume routing"
    }

    /// Selection state spoken by VoiceOver; a pinned row never reads as "Unpinned" while idle.
    var selectionStateLabel: String {
        isActive ? selectionLabel : (isSticky ? "Pinned" : "Unpinned")
    }

    func updating(
        rank: Int? = nil,
        isDragging: Bool? = nil,
        isCollapsed: Bool? = nil,
        isDisabled: Bool? = nil,
        isDisabledByGroup: Bool? = nil,
        isActive: Bool? = nil,
        isSticky: Bool? = nil
    ) -> MenuGatewayAccountRow {
        MenuGatewayAccountRow(
            rank: rank ?? self.rank,
            memberKey: memberKey,
            displayIdentity: displayIdentity,
            planLabel: planLabel,
            providerName: providerName,
            isDisabled: isDisabled ?? self.isDisabled,
            isDisabledByGroup: isDisabledByGroup ?? self.isDisabledByGroup,
            canManage: canManage,
            isEnabled: isEnabled,
            statusText: statusText,
            statusSymbol: statusSymbol,
            statusTone: statusTone,
            countsText: countsText,
            freshnessText: freshnessText,
            observedPercent: observedPercent,
            windows: windows,
            showDragHandle: showDragHandle,
            isRankable: isRankable,
            isDragging: isDragging ?? self.isDragging,
            isCollapsed: isCollapsed ?? self.isCollapsed,
            disabledReason: disabledReason,
            resetContext: resetContext,
            compactPair: compactPair,
            needsLogin: needsLogin,
            quotaNoticeText: quotaNoticeText,
            isActive: isActive ?? self.isActive,
            isSticky: isSticky ?? self.isSticky,
            selectionLabel: selectionLabel
        )
    }

    var tooltipSummary: String {
        var parts = [rankLabel.map { "\($0) \(displayIdentity)" } ?? displayIdentity]
        if let planLabel, !planLabel.isEmpty { parts.append(planLabel) }
        parts.append(providerName)
        if isActive { parts.append(selectionLabel) }
        if isSticky && !isActive { parts.append("Pinned manual override") }
        if !statusText.isEmpty { parts.append(statusText) }
        if !windows.isEmpty {
            parts.append(windowSummaries.joined(separator: " · "))
        } else if let observedPercent {
            parts.append("Observed \(Int(observedPercent.rounded()))%")
        }
        if let quotaAlertText { parts.append(quotaAlertText) }
        if let countsText, !countsText.isEmpty { parts.append(countsText) }
        if let freshnessText, !freshnessText.isEmpty { parts.append(freshnessText) }
        if showsTrailingBadge { parts.append(routingPillLabel) }
        if !canManage { parts.append(routingHelp) }
        if !isEnabled {
            parts.append(disabledReason ?? "Unavailable")
        } else {
            var hints = [isCollapsed ? "Click to expand" : "Click to collapse"]
            if allowsPinning {
                hints.append(isSticky ? "Double-click to release pin" : "Double-click to pin")
            }
            if showsClickableRoutingPill && isDisabled {
                hints.append("Click Paused to resume")
            }
            if allowsRoutingToggle {
                hints.append("Shift+Return or Option+Space to toggle routing")
            }
            if showDragHandle { hints.append("Drag to reorder") }
            parts.append(hints.joined(separator: " · "))
        }
        return parts.joined(separator: " — ")
    }

    var accessibilitySummary: String {
        var parts = canManage ? ["Rank \(rank)"] : []
        parts += [displayIdentity, providerName]
        if let planLabel, !planLabel.isEmpty { parts.append(planLabel) }
        if isCollapsed { parts.append("Collapsed") }
        if canManage || isSticky { parts.append(selectionStateLabel) }
        if isSticky {
            parts.append(allowsPinning ? "manual override, double-click to release" : "manual override")
        } else if allowsPinning {
            parts.append("double-click to pin")
        }
        if !statusText.isEmpty { parts.append(statusText) }
        if !canManage {
            parts.append(routingHelp)
        } else if isDisabledByGroup {
            parts.append("Routing paused by group")
        } else {
            parts.append(isDisabled ? "Routing paused" : "Routing on")
        }
        if windows.isEmpty {
            if let observedPercent {
                parts.append("\(Int(observedPercent.rounded()))% observed usage")
            }
        } else {
            parts += windowSummaries
        }
        if let quotaAlertText { parts.append(quotaAlertText) }
        if let countsText, !countsText.isEmpty { parts.append(countsText) }
        if let freshnessText, !freshnessText.isEmpty { parts.append(freshnessText) }
        if !isEnabled { parts.append(disabledReason ?? "Unavailable") }
        return parts.joined(separator: ", ")
    }
}

/// Thin observed-usage capsule used when the provider exposes no quota windows.
struct MenuGatewayObservedBar: View {
    let percent: Double

    var body: some View {
        let clamped = min(100, max(0, percent.isFinite ? percent : 0))
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                if clamped > 0 {
                    Capsule()
                        .fill(UsageAnalytics.healthTier(usedPercent: Int(clamped.rounded())).color)
                        .frame(width: max(2, geometry.size.width * CGFloat(clamped) / 100))
                }
            }
        }
        .frame(height: MenuCompactQuotaLines.barHeight)
        .accessibilityHidden(true)
    }
}

/// Quota window bar for gateway rows; matches the Codex row's usage-window metrics.
private struct MenuGatewayUsageWindow: View {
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
