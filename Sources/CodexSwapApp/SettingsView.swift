import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case accounts
    case gateway
    case quotaAndResets
    case taskBoard
    case diagnostics
    case advanced

    var id: Self { self }

    var title: String {
        switch self {
        case .quotaAndResets: "Quota & Resets"
        case .taskBoard: "Task Board"
        case .diagnostics: "Diagnostics"
        default: rawValue.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .accounts: "person.2"
        case .gateway: "network"
        case .quotaAndResets: "gauge.with.dots.needle.67percent"
        case .taskBoard: "rectangle.3.group"
        case .diagnostics: "waveform.path.ecg"
        case .advanced: "wrench.and.screwdriver"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    @State private var selection: SettingsPane = .general
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(SettingsPane.allCases, selection: $selection) { pane in
                Label(pane.title, systemImage: pane.symbol)
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 155, ideal: 175)
        } detail: {
            Group {
                switch selection {
                case .general: GeneralSettingsView(model: model)
                case .accounts: AccountsSettingsView(model: model)
                case .gateway: GatewaySettingsView(model: gateway)
                case .quotaAndResets: QuotaResetsSettingsView(model: model)
                case .taskBoard: TaskBoardSettingsView(model: model)
                case .diagnostics: DiagnosticsView(onBackToSettings: { selection = .general })
                case .advanced: AdvancedSettingsView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)
            .navigationTitle(selection.title)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 780, minHeight: 520)
        .onChange(of: model.requestedPane) { _, pane in
            applyRequestedPane(pane)
        }
        .onAppear {
            applyRequestedPane(model.requestedPane)
        }
        .alert("CodexSwap", isPresented: messageIsPresented) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var messageIsPresented: Binding<Bool> {
        Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )
    }

    private func applyRequestedPane(_ pane: SettingsPane?) {
        guard let pane else { return }
        selection = pane
        model.requestedPane = nil
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }
}
