import AppKit
import SwiftUI
import SwapKit

struct GatewayMenuPresentation {
    struct Group {
        let provider: String
        let accounts: [GatewayAccount]
    }

    let title: String
    let groups: [Group]
    let collapsed: Bool

    init(_ snapshot: GatewaySnapshot) {
        title = "Providers · \(Self.statusText(snapshot))"
        let accounts = snapshot.status == .reachable ? snapshot.accounts : []
        groups = Dictionary(grouping: accounts, by: \.provider).map { provider, accounts in
            Group(provider: provider, accounts: accounts.sorted {
                ($0.email ?? "", $0.id) < ($1.email ?? "", $1.id)
            })
        }.sorted { $0.provider < $1.provider }
        collapsed = accounts.count > 6
    }

    static func statusText(_ snapshot: GatewaySnapshot) -> String {
        if snapshot.status == .reachable, let version = snapshot.version { return "Reachable · \(version)" }
        return snapshot.status.message
    }

    static func providerName(_ provider: String) -> String {
        switch provider {
        case "codex": "Codex"
        case "claude": "Claude"
        case "antigravity": "Antigravity"
        case "gemini", "gemini-cli": "Gemini"
        case "unknown": "Unknown provider"
        default: provider
        }
    }

    static func quotaSummary(_ account: GatewayAccount, now: Date = Date()) -> (percent: Double?, freshness: String) {
        let observations = ([account.quota].compactMap { $0 } + account.modelQuotas.values)
            .filter { !$0.usedPercentByWindow.isEmpty }
        let recent = observations.filter {
            guard let age = $0.observedAt.map({ now.timeIntervalSince($0) }) else { return false }
            return (0..<900).contains(age)
        }
        guard let observation = recent.max(by: { ($0.observedAt ?? .distantPast) < ($1.observedAt ?? .distantPast) }),
              let timestamp = observation.observedAt, let percent = observation.usedPercentByWindow.values.max() else {
            return (nil, "No recent quota data")
        }
        let minutes = Int(now.timeIntervalSince(timestamp) / 60)
        return (percent, minutes == 0 ? "Updated just now" : "Updated \(minutes)m ago")
    }

    @MainActor
    func append(to menu: NSMenu) {
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.addItem(header)
        let list: NSMenu
        if collapsed {
            list = NSMenu()
            header.submenu = list
        } else {
            list = menu
            header.isEnabled = false
        }
        for group in groups {
            let provider = Self.providerName(group.provider)
            let heading = NSMenuItem(title: provider, action: nil, keyEquivalent: "")
            heading.indentationLevel = 1
            heading.isEnabled = false
            list.addItem(heading)
            for account in group.accounts {
                let row = GatewayAccountRow(provider: provider, account: account)
                let view = NSHostingView(rootView: row)
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                let item = NSMenuItem(title: account.email ?? provider, action: nil, keyEquivalent: "")
                item.view = view
                list.addItem(item)
            }
        }
    }
}

private struct GatewayAccountRow: View {
    let provider: String
    let account: GatewayAccount

    var body: some View {
        let name = [provider, account.email].compactMap { $0 }.joined(separator: " · ")
        let state = account.disabled.map { $0 ? "Disabled" : "Enabled" } ?? "State unavailable"
        let count = "\(account.success.map(String.init) ?? "—") succeeded · \(account.failed.map(String.init) ?? "—") failed"
        let quota = GatewayMenuPresentation.quotaSummary(account)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(state).foregroundStyle(.secondary)
            }
            HStack {
                Text(count)
                Spacer()
                Text(quota.freshness)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let percent = quota.percent {
                ProgressView(value: percent, total: 100)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .frame(width: 360)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([name, state, count, quota.freshness, quota.percent.map { "\(Int($0)) percent observed usage" }]
            .compactMap { $0 }.joined(separator: ", "))
    }
}
