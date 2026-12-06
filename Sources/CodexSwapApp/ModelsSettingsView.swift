import SwiftUI
import SwapKit

enum ModelsSettingsTab: String, CaseIterable, Identifiable {
    case catalog
    case aliases
    case connect
    case openCodeProxy

    var id: Self { self }

    var title: String {
        switch self {
        case .catalog: "Catalog"
        case .aliases: "Aliases"
        case .connect: "Connect"
        case .openCodeProxy: "OpenCode Proxy"
        }
    }

    static func resolve(storedRawValue: String) -> Self {
        if let exact = Self(rawValue: storedRawValue) {
            return exact
        }
        switch storedRawValue {
        case "bridged":
            return .openCodeProxy
        default:
            return .catalog
        }
    }
}

struct ModelsSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    /// The settings window is AppKit-hosted (no SwiftUI scene), so the tab persists in user defaults.
    @AppStorage("codexswap.modelsTab") private var storedTab = ModelsSettingsTab.catalog.rawValue

    private var tab: Binding<ModelsSettingsTab> {
        Binding(
            get: { ModelsSettingsTab.resolve(storedRawValue: storedTab) },
            set: { storedTab = $0.rawValue }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Models section", selection: tab) {
                ForEach(ModelsSettingsTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)

            switch tab.wrappedValue {
            case .catalog:
                ModelCatalogSection(gateway: gateway, openGateway: openGateway)
            case .aliases:
                Form {
                    GatewayModelRulesSection(gateway: gateway)
                }
                .formStyle(.grouped)
            case .connect:
                ClientConnectionSection(
                    gateway: gateway,
                    codexProxyURL: model.snapshot.proxyURL,
                    openGateway: openGateway
                )
            case .openCodeProxy:
                Form {
                    OpenCodeProxySettingsSection { _ in
                        Task {
                            await DispatcherCatalogCache.shared.invalidate()
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func openGateway() {
        gateway.requestedGatewayTab = .overview
        model.requestedPane = .gateway
    }
}
