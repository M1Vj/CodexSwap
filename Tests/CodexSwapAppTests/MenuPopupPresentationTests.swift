import AppKit
import SwiftUI
import XCTest
import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuPopupPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_750_400) // Nov 4, 2026 UTC

    private func context(_ locale: String = "en_US") -> UsageResetPresentation {
        UsageResetPresentation(
            now: now, locale: Locale(identifier: locale),
            calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(secondsFromGMT: 0)!
        )
    }

    private func row(windows: [UsageWindow]? = nil, enabled: Bool = true, capped: Bool = false,
                     rank: Int = 1, alias: String = "Primary account", isActive: Bool = true, needsLogin: Bool = false) -> MenuAccountRow {
        MenuAccountRow(
            rank: rank, alias: alias, isActive: isActive, isSticky: false,
            isEnabled: enabled, needsLogin: needsLogin, isDraining: false, cooldownUntil: nil,
            windows: windows ?? [
                UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: now.addingTimeInterval(7_200)),
                UsageWindow(label: "Weekly", usedPercent: 74, windowSeconds: 604_800, resetAt: now.addingTimeInterval(500_000))
            ], costEstimate: 12.34,
            usageLimitSettings: capped ? .init(enabled: true, fiveHourPercent: 20, weeklyPercent: 70) : .disabled,
            selectionLabel: "Last routed", resetContext: context()
        )
    }

    func testBothWindowsShowCalendarDateAndTimeWithFullAccessibleTimestamp() {
        for seconds in [18_000, 604_800] {
            let window = UsageWindow(label: "quota", usedPercent: 24, windowSeconds: seconds, resetAt: now.addingTimeInterval(7_200))
            let text = MenuAccountPresentation.resetCaption(for: window, context: context())
            XCTAssertTrue(text.contains("Nov"), text)
            XCTAssertTrue(text.contains("4"), text)
            XCTAssertTrue(text.contains(":"), text)
            XCTAssertFalse(text.contains("2026"), text)
            XCTAssertFalse(text.contains("…"), text)
            XCTAssertFalse(text.lowercased().contains("reset"), text)
            let columnWidth: CGFloat = (360 - 20 - 12) / 2
            XCTAssertLessThanOrEqual(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11)]).size().width, columnWidth)
            let help = MenuAccountPresentation.resetHelp(for: window, context: context())
            XCTAssertTrue(help.contains("2026"), help)
            XCTAssertTrue(help.contains("GMT"), help)
        }
    }

    func testUnknownElapsedAndCrossYearResetStatesRemainHonest() {
        func window(_ date: Date?) -> UsageWindow {
            UsageWindow(label: "Weekly", usedPercent: 100, windowSeconds: 604_800, resetAt: date)
        }
        XCTAssertEqual(MenuAccountPresentation.resetCaption(for: window(nil), context: context()), "Time unavailable")
        XCTAssertEqual(MenuAccountPresentation.resetCaption(for: window(now.addingTimeInterval(-10)), context: context()), "Updating…")
        XCTAssertEqual(MenuAccountPresentation.resetCaption(for: window(now.addingTimeInterval(-901)), context: context()), "Awaiting update")
        let nextYear = MenuAccountPresentation.resetCaption(for: window(now.addingTimeInterval(90 * 86_400)), context: context())
        XCTAssertTrue(nextYear.contains("2027"), nextYear)
    }

    func testCostNamesApiEquivalentValueAndRejectsUnknownOrInvalidValues() {
        XCTAssertEqual(MenuAccountPresentation.costText(12.34), "~$12.34")
        XCTAssertEqual(MenuAccountPresentation.costText(0), "~$0.00")
        XCTAssertNil(MenuAccountPresentation.costText(nil))
        XCTAssertNil(MenuAccountPresentation.costText(.nan))
        XCTAssertNil(MenuAccountPresentation.costText(.infinity))
        XCTAssertNil(MenuAccountPresentation.costText(-1))
        XCTAssertTrue(row().accessibilitySummary.contains("lifetime observed usage, not a bill"))
    }

    func testStatusAndAccessibilityDescribePauseAndSelectionWithoutSymbols() {
        XCTAssertEqual(row(capped: true).statusLabel, "Usage cap reached")
        XCTAssertTrue(row(capped: true).accessibilitySummary.contains("paused by usage cap"))
        XCTAssertTrue(row().accessibilitySummary.contains("Last routed"))
        XCTAssertTrue(row().accessibilitySummary.contains("74% used"))
        var cooling = row()
        cooling = MenuAccountRow(
            rank: cooling.rank, alias: cooling.alias, isActive: false, isSticky: false,
            isEnabled: true, needsLogin: false, isDraining: true, cooldownUntil: now,
            windows: [], costEstimate: nil
        )
        XCTAssertEqual(cooling.statusLabel, "Cooling down · Usage from others")
        XCTAssertEqual(cooling.statusHelp, "Cooling down · Usage from others")
        XCTAssertFalse(cooling.statusHelp.contains("caps enabled"))
    }

    func testPoolCaptionUsesAvailabilityWhenWeeklyQuotaIsCoolingDown() {
        let ready = Account(alias: "ready", accessToken: "synthetic-fixture")
        let cooling = Account(alias: "weekly-full", accessToken: "synthetic-fixture", disabledUntil: ["Weekly": now.addingTimeInterval(600)])
        let pool = UsageAnalytics.poolSummary(accounts: [ready, cooling], drainingAliases: [], now: now)
        XCTAssertEqual(MenuAccountPresentation.poolCaption(pool), "1/2 accounts available")
    }

    func testNativeMenuActionKeyboardAndAccessibilityPreserveSelectionGuards() throws {
        for (enabled, capped) in [(true, false), (false, false), (true, true)] {
            var selections = 0
            let container = MenuRowContainer(row: row(enabled: enabled, capped: capped), width: 340, isEnabled: enabled,
                onSelect: { selections += 1 }, onDoubleClick: {})
            let allowed = enabled && !capped
            XCTAssertEqual(container.accessibilityPerformPress(), allowed)
            container.selectFromMenu(nil)
            let enter = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            container.keyDown(with: enter)
            XCTAssertEqual(selections, allowed ? 3 : 0)
            XCTAssertEqual(container.accessibilityCustomActions()?.map(\.name) ?? [], enabled ? ["Pin manual override"] : [])
        }
    }

    func testRowsMeasureAtTheirActualWidthForLongLocalizedDates() {
        for locale in ["en_US", "de_DE", "fr_FR", "ar_SA"] {
            var sample = row()
            sample.resetContext = context(locale)
            for width: CGFloat in [280, 340, 360, 400] {
                let container = MenuRowContainer(row: sample, width: width, isEnabled: true, onSelect: {})
                let measured = NSHostingView(rootView: sample.frame(width: width)).fittingSize
                XCTAssertEqual(container.frame.width, width)
                XCTAssertGreaterThan(container.frame.height, 40)
                XCTAssertGreaterThanOrEqual(container.frame.height, ceil(measured.height))
                XCTAssertLessThanOrEqual(container.frame.height, width >= 340 ? 64 : 80)
            }
        }
    }

    /// Opt-in synthetic evidence only; never opens the app or reads live accounts.
    func testRenderSyntheticNativePopupFixturesWhenRequested() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CODEXSWAP_RENDER_FIXTURES"] == "1",
              let directory = environment["CODEXSWAP_MENU_FIXTURE_DIR"] else {
            throw XCTSkip("Set CODEXSWAP_RENDER_FIXTURES=1 and CODEXSWAP_MENU_FIXTURE_DIR to render popup fixtures")
        }
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for (name, appearance, width) in [("light", NSAppearance.Name.aqua, CGFloat(360)), ("dark", .darkAqua, 360), ("narrow", .aqua, 280)] {
            let surface = FixtureSurface(frame: NSRect(x: 0, y: 0, width: width, height: 1))
            surface.appearance = NSAppearance(named: appearance)
            surface.wantsLayer = true
            var y: CGFloat = 0
            func add(_ view: NSView, height: CGFloat) {
                view.frame = NSRect(x: 0, y: y, width: width, height: height)
                surface.addSubview(view)
                y += height
            }
            let header = NSHostingView(rootView: MenuSummaryView(title: "● Ready — idle · 42 served", detail: "1/4 accounts available · 1 task running").frame(width: width))
            add(header, height: ceil(header.fittingSize.height))
            for sample in [row(), row(capped: true, rank: 2, alias: "Account with usage cap", isActive: false), MenuAccountRow(
                rank: 3, alias: "Weekly quota exhausted", isActive: false, isSticky: false, isEnabled: true,
                needsLogin: false, isDraining: false, cooldownUntil: now.addingTimeInterval(500_000), windows: [
                    UsageWindow(label: "5h", usedPercent: 30, windowSeconds: 18_000, resetAt: now.addingTimeInterval(7_200)),
                    UsageWindow(label: "Weekly", usedPercent: 100, windowSeconds: 604_800, resetAt: now.addingTimeInterval(500_000))
                ], costEstimate: nil, resetContext: context(), isCollapsed: true, allowsClickToCollapse: true
            ), row(rank: 4, alias: "Account needing attention", isActive: false, needsLogin: true)
            ] {
                let container = MenuRowContainer(row: sample, width: width, isEnabled: true, onSelect: {})
                add(container, height: container.frame.height)
            }
            let actions = [
                ("Refresh Usage", ""), ("Warm Quota Windows…", ""),
                ("Task Board…", "⌘T"), ("Settings…", "⌘,"), ("Quit CodexSwap", "⌘Q"),
            ]
            for (title, shortcut) in actions {
                let label = NSTextField(labelWithString: title)
                label.font = .menuFont(ofSize: 13)
                label.textColor = .labelColor
                let wrapper = NSView()
                label.frame = NSRect(x: 10, y: 2, width: width - 20, height: 20)
                wrapper.addSubview(label)
                if !shortcut.isEmpty {
                    let key = NSTextField(labelWithString: shortcut)
                    key.font = label.font
                    key.textColor = .secondaryLabelColor
                    key.alignment = .right
                    key.frame = NSRect(x: width - 58, y: 2, width: 48, height: 20)
                    wrapper.addSubview(key)
                }
                add(wrapper, height: 24)
            }
            surface.frame = NSRect(x: 0, y: 0, width: width, height: y + 6)
            let window = NSWindow(contentRect: surface.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = surface
            surface.appearance?.performAsCurrentDrawingAppearance {
                surface.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            surface.layoutSubtreeIfNeeded()
            for case let container as MenuRowContainer in surface.subviews {
                let row = container.currentRow
                XCTAssertEqual(container.frame.width, width, "\(name) fixture row \(row.rank)")
                if row.isCollapsed {
                    XCTAssertLessThanOrEqual(container.frame.height, 32, "\(name) fixture row \(row.rank)")
                }
                print("Compact fixture row \(row.rank): \(container.frame.height) points")
            }
            try writeFixture(surface, to: output.appendingPathComponent("compact-menu-\(name).png"),
                             width: Int(width), heightRange: 210...500)
            print("Synthetic fixture \(name): \(Int(width))x\(Int(y + 6)) points")
            window.orderOut(nil)
        }
        try renderGroupedFixtures(in: output)
    }

    private func renderGroupedFixtures(in output: URL) throws {
        let panels = groupedFixturePanels()
        let variants: [(provider: String, name: String, appearance: NSAppearance.Name, heights: ClosedRange<Int>)] = [
            ("codex", "grouped-menubar-codex-light", .aqua, 185...300),
            ("codex", "grouped-menubar-codex-dark", .darkAqua, 185...300),
            ("antigravity", "grouped-menubar-antigravity-light", .aqua, 155...215),
            ("claude", "grouped-menubar-claude-dark", .darkAqua, 68...120),
        ]
        let width: CGFloat = 360
        for variant in variants {
            let roster = MenuGroupedRosterView(
                panels: panels, selectedProviderID: variant.provider, width: width,
                onToggleGroupRouting: { _, _ in },
                onToggleGatewayAccountDisabled: { _, _ in },
                onReorderGroups: { _, _ in },
                onApplySectionOrder: { _, _ in }
            )
            let surface = FixtureSurface(frame: NSRect(
                x: 0, y: 0, width: width, height: roster.intrinsicContentSize.height
            ))
            surface.appearance = NSAppearance(named: variant.appearance)
            surface.wantsLayer = true
            surface.addSubview(roster)
            let window = NSWindow(contentRect: surface.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = surface
            defer { window.orderOut(nil) }
            surface.appearance?.performAsCurrentDrawingAppearance {
                surface.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            surface.layoutSubtreeIfNeeded()
            try writeFixture(surface, to: output.appendingPathComponent("\(variant.name).png"),
                             width: Int(width), heightRange: variant.heights)
        }
    }

    private func groupedFixturePanels() -> [MenuProviderPanelData] {
        func codex(_ alias: String, rank: Int, collapsed: Bool = false) -> MenuRosterEntry {
            let sample = row(rank: rank, alias: alias, isActive: rank == 1)
                .updating(isCollapsed: collapsed)
            return .codex(alias: alias, row: sample)
        }
        func gateway(
            _ key: String, rank: Int, provider: String = "Antigravity",
            isDisabled: Bool = false, isDisabledByGroup: Bool = false, windows: [UsageWindow] = []
        ) -> MenuRosterEntry {
            .gateway(memberKey: key, row: MenuGatewayAccountRow(
                rank: rank, memberKey: key, displayIdentity: "\(key)@example.test", providerName: provider,
                isDisabled: isDisabled, isDisabledByGroup: isDisabledByGroup,
                statusText: isDisabled ? "Paused" : "Ready", statusTone: isDisabled ? .inactive : .healthy,
                windows: windows, showDragHandle: true, isCollapsed: windows.isEmpty, resetContext: context()
            ))
        }
        return [
            MenuProviderPanelData(
                tab: MenuProviderTab(providerID: "codex", title: "Codex", accountCount: 10, activeCount: 8),
                sections: [
                    .init(groupID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "Primary",
                          entries: [codex("Codex primary", rank: 1), codex("Codex secondary", rank: 2, collapsed: true)]),
                    .init(groupID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "Backup",
                          routingEnabled: false, isCollapsed: true,
                          entries: [codex("Codex reserve A", rank: 3), codex("Codex reserve B", rank: 4)]),
                    .init(groupID: nil, name: "Ungrouped", entries: [codex("Codex solo", rank: 5, collapsed: true)]),
                ]
            ),
            MenuProviderPanelData(
                tab: MenuProviderTab(providerID: "antigravity", title: "Antigravity", accountCount: 6, activeCount: 2),
                sections: [
                    .init(groupID: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "Fast Pool",
                          entries: [gateway("fast-one", rank: 1), gateway("fast-two", rank: 2),
                                    gateway("fast-three", rank: 3, isDisabled: true)]),
                    .init(groupID: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, name: "Reserve",
                          routingEnabled: false, isCollapsed: true,
                          entries: [gateway("reserve-one", rank: 4, isDisabledByGroup: true),
                                    gateway("reserve-two", rank: 5, isDisabledByGroup: true),
                                    gateway("reserve-three", rank: 6, isDisabledByGroup: true)]),
                ]
            ),
            MenuProviderPanelData(
                tab: MenuProviderTab(providerID: "claude", title: "Claude", accountCount: 1, activeCount: 1),
                sections: [.init(groupID: nil, name: "Ungrouped", entries: [gateway(
                    "claude", rank: 1, provider: "Claude",
                    windows: [
                        UsageWindow(label: "5h", usedPercent: 34, windowSeconds: 18_000, resetAt: now.addingTimeInterval(7_200)),
                        UsageWindow(label: "Weekly", usedPercent: 62, windowSeconds: 604_800, resetAt: now.addingTimeInterval(500_000)),
                    ]
                )], showHeader: false)]
            ),
        ]
    }

    private func writeFixture(_ surface: NSView, to file: URL, width: Int, heightRange: ClosedRange<Int>) throws {
        surface.displayIfNeeded()
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: file, options: .atomic)

        let name = file.lastPathComponent
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), name)
        let saved = try Data(contentsOf: file)
        XCTAssertFalse(saved.isEmpty, name)
        let image = try XCTUnwrap(NSBitmapImageRep(data: saved), name)
        let scale = image.pixelsWide > width ? 2 : 1
        XCTAssertEqual(image.pixelsWide, width * scale, name)
        XCTAssertEqual(CGFloat(image.pixelsHigh) / CGFloat(scale), surface.bounds.height, accuracy: 1, name)
        XCTAssertGreaterThanOrEqual(image.pixelsHigh, heightRange.lowerBound * scale, name)
        XCTAssertLessThanOrEqual(image.pixelsHigh, heightRange.upperBound * scale, name)
    }
}

private final class FixtureSurface: NSView {
    override var isFlipped: Bool { true }
}
