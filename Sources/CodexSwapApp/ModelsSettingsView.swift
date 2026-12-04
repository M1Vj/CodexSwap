import SwiftUI
import SwapKit

enum ModelsSettingsTab: String, CaseIterable, Identifiable {
    case catalog
    case aliases
    case connect
    case subagents
    case bridged

    var id: Self { self }

    var title: String {
        switch self {
        case .catalog: "Catalog"
        case .aliases: "Aliases"
        case .connect: "Connect"
        case .subagents: "Subagents"
        case .bridged: "Bridged"
        }
    }
}

struct ModelsSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    /// The settings window is AppKit-hosted (no SwiftUI scene), so the tab persists in user defaults.
    @AppStorage("codexswap.modelsTab") private var storedTab = ModelsSettingsTab.catalog.rawValue
    @State private var bridgedUsageRefresh = BridgedUsageRefreshState()

    private var tab: Binding<ModelsSettingsTab> {
        Binding(
            get: { ModelsSettingsTab(rawValue: storedTab) ?? .catalog },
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
            .frame(maxWidth: 520)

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
            case .subagents:
                Form {
                    SubagentModelsSection(model: model)
                }
                .formStyle(.grouped)
            case .bridged:
                Form {
                    BridgedModelsSection { persisted in
                        _ = bridgedUsageRefresh.applyPersistenceResult(persisted)
                    }
                    BridgedUsageSection(pricingRevision: bridgedUsageRefresh.revision)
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
