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
        if let builtIn = GatewayOAuthProvider.builtIn.first(where: { $0.id == provider }) { return builtIn.name }
        switch provider {
        case "anthropic": return "Claude"
        case "gemini", "gemini-cli": return "Gemini"
        case "unknown": return "Unknown provider"
        default: return provider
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
    func append(to menu: NSMenu, model: GatewayViewModel? = nil) {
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
        if let model, let signIn = model.signIn {
            let progress = NSMenuItem(title: signIn.title, action: #selector(GatewayViewModel.showGatewaySignIn), keyEquivalent: "")
            progress.target = model
            let cancel = NSMenuItem(title: "Cancel Sign-in", action: #selector(GatewayViewModel.cancelGatewaySignIn), keyEquivalent: "")
            cancel.target = model
            list.addItem(progress)
            list.addItem(cancel)
        } else if let model, model.snapshot.status == .reachable {
            let item = NSMenuItem(title: "Add Account", action: nil, keyEquivalent: "")
            let providers = NSMenu()
            for provider in GatewayOAuthProvider.builtIn + model.snapshot.pluginOAuthProviders {
                let entry = NSMenuItem(title: provider.name, action: #selector(GatewayViewModel.addGatewayAccount(_:)), keyEquivalent: "")
                entry.target = model
                entry.representedObject = provider
                providers.addItem(entry)
            }
            item.submenu = providers
            list.addItem(item)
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
                guard let model, account.canManage else {
                    list.addItem(item)
                    continue
                }
                let manage = NSMenuItem(title: account.email ?? "\(provider) account", action: nil, keyEquivalent: "")
                manage.indentationLevel = 1
                let actions = NSMenu()
                actions.autoenablesItems = false
                actions.addItem(item)
                actions.addItem(.separator())
                for action in GatewayMenuAccountAction.available(
                    for: account, showsPriority: model.configuration.engine == .gateway
                ) {
                    let command = NSMenuItem(title: action.title, action: #selector(GatewayViewModel.manageGatewayAccount(_:)), keyEquivalent: "")
                    command.target = model
                    command.representedObject = GatewayMenuAccountCommand(action: action, account: account)
                    command.isEnabled = model.credentialTask == nil
                    actions.addItem(command)
                }
                manage.submenu = actions
                list.addItem(manage)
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
