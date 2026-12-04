import AppKit
import SwiftUI
import SwapKit

/// Live `/v1/models` catalog served by the embedded gateway.
struct ModelCatalogSection: View {
    @ObservedObject var gateway: GatewayViewModel
    let openGateway: () -> Void
    @State private var search = ""
    @State private var ownerFilter: String?
    @State private var copiedID: String?

    var body: some View {
        Group {
            if !gateway.gatewayIsServing {
                ContentUnavailableView {
                    Label(ModelCatalogPresentation.stoppedTitle, systemImage: "network.slash")
                } description: {
                    Text(ModelCatalogPresentation.stoppedMessage)
                } actions: {
                    Button("Open Gateway", action: openGateway)
                }
            } else {
                switch gateway.modelCatalog {
                case .idle, .loading:
                    ProgressView("Loading models…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    ContentUnavailableView {
                        Label("Couldn't Load Models", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Retry", action: gateway.refreshModelCatalog)
                    }
                case let .loaded(models, updatedAt):
                    catalog(models, updatedAt: updatedAt)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: gateway.gatewayIsServing) {
            if gateway.gatewayIsServing, gateway.modelCatalog == .idle {
                gateway.refreshModelCatalog()
            }
        }
    }

    private func catalog(_ models: [GatewayModelDescriptor], updatedAt: Date) -> some View {
        let groups = ModelCatalogPresentation.groups(models, owner: ownerFilter, search: search)
        let total = ModelCatalogPresentation.groups(models).reduce(0) { $0 + $1.models.count }
        let visible = groups.reduce(0) { $0 + $1.models.count }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(ModelCatalogPresentation.countText(total: total, visible: visible))
                    .font(.headline)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(ModelCatalogPresentation.updatedText(updatedAt, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    gateway.refreshModelCatalog()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityLabel("Refresh model catalog")
            }
            HStack(spacing: 10) {
                SearchField(text: $search, prompt: "Search models")
                Picker("Provider", selection: $ownerFilter) {
                    Text(ModelCatalogPresentation.allProvidersTitle).tag(String?.none)
                    ForEach(ModelCatalogPresentation.owners(in: models), id: \.self) { owner in
                        Text(ModelCatalogPresentation.ownerTitle(owner)).tag(Optional(owner))
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            if groups.isEmpty {
                if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView(
                        "No Models",
                        systemImage: "square.stack.3d.up.slash",
                        description: Text("Sign in to a provider in Accounts to add models.")
                    )
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                List {
                    ForEach(groups) { group in
                        Section("\(group.title) · \(group.models.count)") {
                            ForEach(group.models) { model in
                                row(model)
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    private func row(_ model: GatewayModelDescriptor) -> some View {
        HStack(spacing: 8) {
            Text(model.id)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button {
                copy(model.id)
            } label: {
                Label(copiedID == model.id ? "Copied" : "Copy Model ID",
                      systemImage: copiedID == model.id ? "checkmark" : "doc.on.doc")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Copy model ID")
            .accessibilityLabel("Copy model ID \(model.id)")
        }
    }

    private func copy(_ id: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(id, forType: .string)
        copiedID = id
        AccessibilityNotification.Announcement(ModelCatalogPresentation.copyAnnouncement(id)).post()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedID == id { copiedID = nil }
        }
    }
}

/// Inline search box that works inside forms, lists and scroll views alike.
struct SearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel(prompt)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35), lineWidth: 1))
        .frame(maxWidth: 320)
    }
}
