import XCTest
@testable import CodexSwapApp

final class SettingsSidebarPresentationTests: XCTestCase {
    func testGivenSettingsPanesWhenEnumeratedThenOrderAndMetadataMatch() {
        XCTAssertEqual(
            SettingsPane.allCases.map(\.rawValue),
            ["general", "accounts", "gateway", "models", "quotaAndResets", "taskBoard", "usageMonitor", "diagnostics", "advanced"]
        )
        XCTAssertEqual(SettingsPane.models.title, "Models")
        XCTAssertEqual(SettingsPane.models.symbol, "square.stack.3d.up")
        XCTAssertEqual(SettingsPane.gateway.symbol, "arrow.triangle.branch")
        XCTAssertEqual(SettingsPane.quotaAndResets.title, "Quota & Resets")
        XCTAssertEqual(SettingsPane.taskBoard.title, "Task Board")
        XCTAssertEqual(SettingsPane.usageMonitor.title, "Usage Monitor")
        XCTAssertEqual(SettingsPane.usageMonitor.symbol, "chart.xyaxis.line")
    }

    func testGivenSidebarGroupsWhenFlattenedThenEachPaneAppearsExactlyOnce() {
        let flattened = SettingsSidebarPresentation.groups.flatMap(\.panes)
        XCTAssertEqual(flattened.count, SettingsPane.allCases.count)
        XCTAssertEqual(Set(flattened), Set(SettingsPane.allCases))
    }

    func testGivenSidebarWhenRenderedThenGroupsFollowTheApprovedInformationArchitecture() {
        let groups = SettingsSidebarPresentation.groups
        XCTAssertEqual(groups.map(\.title), [nil, "Routing", "Automation", "System"])
        XCTAssertEqual(groups.map(\.panes), [
            [.general],
            [.accounts, .gateway, .models],
            [.quotaAndResets, .taskBoard],
            [.usageMonitor, .diagnostics, .advanced],
        ])
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count)
    }

    func testGivenPaneWhenLookingUpItsGroupThenTheSidebarHeadingIsReturned() {
        XCTAssertNil(SettingsSidebarPresentation.groupTitle(for: .general))
        XCTAssertEqual(SettingsSidebarPresentation.groupTitle(for: .models), "Routing")
        XCTAssertEqual(SettingsSidebarPresentation.groupTitle(for: .taskBoard), "Automation")
        XCTAssertEqual(SettingsSidebarPresentation.groupTitle(for: .usageMonitor), "System")
        XCTAssertEqual(SettingsSidebarPresentation.groupTitle(for: .advanced), "System")
    }
}
