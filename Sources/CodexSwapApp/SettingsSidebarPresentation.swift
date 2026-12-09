import Foundation

struct SettingsSidebarGroup: Identifiable, Equatable {
    let title: String?
    let panes: [SettingsPane]

    var id: String { title ?? "ungrouped" }
}

enum SettingsSidebarPresentation {
    static let groups: [SettingsSidebarGroup] = [
        SettingsSidebarGroup(title: nil, panes: [.general]),
        SettingsSidebarGroup(title: "Routing", panes: [.accounts, .gateway, .models]),
        SettingsSidebarGroup(title: "Automation", panes: [.quotaAndResets, .taskBoard]),
        SettingsSidebarGroup(title: "System", panes: [.usageMonitor, .diagnostics, .advanced]),
    ]

    static func groupTitle(for pane: SettingsPane) -> String? {
        groups.first { $0.panes.contains(pane) }?.title
    }
}
