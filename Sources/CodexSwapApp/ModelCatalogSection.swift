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
    @State private var copyFeedbackTask: Task<Void, Never>?

    private struct CatalogLoadKey: Equatable {
        let serving: Bool
        let locked: Bool
    }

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
                VStack(alignment: .leading, spacing: 10) {
                    if let status = gateway.modelDefinitionsStatus {
                        modelDefinitionsStatusBanner(status)
                    }
                    switch gateway.modelCatalog {
                    case .idle, .loading:
                        if gateway.cutoverSettingsLocked {
                            ContentUnavailableView {
                                Label("Models Unavailable", systemImage: "lock.fill")
                            } description: {
                                Text(gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                            }
                        } else {
                            ProgressView("Loading models…")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    case let .failed(message):
                        ContentUnavailableView {
                            Label("Couldn't Load Models", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(message)
                        } actions: {
                            Button("Retry", action: gateway.refreshModelCatalog)
                                .disabled(gateway.cutoverSettingsLocked)
                        }
                    case let .loaded(models, updatedAt):
                        catalog(models, updatedAt: updatedAt)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: CatalogLoadKey(serving: gateway.gatewayIsServing, locked: gateway.cutoverSettingsLocked)) {
            if gateway.gatewayIsServing, !gateway.cutoverSettingsLocked, gateway.modelCatalog == .idle {
                gateway.refreshModelCatalog()
            }
        }
        .onChange(of: gateway.modelDefinitionsStatus) { _, status in
            if let status {
                AccessibilityNotification.Announcement(status.message).post()
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private func modelDefinitionsStatusBanner(_ status: GatewayModelDefinitionsStatus) -> some View {
        HStack(spacing: 8) {
            switch status {
            case .reloaded:
                TintedStatusLabel(status.message, systemImage: "checkmark.circle.fill", tint: .green,
                                  font: .callout, emphasized: true)
            case .failed:
                TintedStatusLabel(status.message, systemImage: "exclamationmark.triangle.fill", tint: .red,
                                  font: .callout, emphasized: true)
            }
            Spacer()
            Button {
                gateway.updateModelDefinitionsStatus(nil)
            } label: {
                Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss model definitions status")
        }
    }

    private func catalog(_ models: [GatewayModelDescriptor], updatedAt: Date) -> some View {
        let availableOwners = ModelCatalogPresentation.owners(in: models)
        let effectiveOwnerFilter = ownerFilter.flatMap { availableOwners.contains($0) ? $0 : nil }
        let groups = ModelCatalogPresentation.groups(models, owner: effectiveOwnerFilter, search: search)
        let total = ModelCatalogPresentation.groups(models).reduce(0) { $0 + $1.models.count }
        let visible = groups.reduce(0) { $0 + $1.models.count }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ModelCatalogPresentation.countText(total: total, visible: visible))
                        .font(.headline)
                        .lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(ModelCatalogPresentation.updatedText(updatedAt, now: context.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    gateway.reloadModelDefinitions()
                } label: {
                    if gateway.modelDefinitionsRefreshing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Reloading…")
                        }
                    } else {
                        Label("Reload Definitions", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .fixedSize()
                .disabled(!gateway.canReloadModelDefinitions)
                .help(gateway.canEditRouting
                      ? "Ask the gateway to re-read its model definitions, then refresh the catalog"
                      : (gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason))
                .accessibilityLabel(gateway.modelDefinitionsRefreshing
                                    ? "Reloading model definitions" : "Reload model definitions")
                Button {
                    gateway.refreshModelCatalog()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .fixedSize()
                .disabled(gateway.cutoverSettingsLocked)
                .help(gateway.cutoverSettingsLocked
                      ? (gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                      : "Refresh model catalog")
                .accessibilityLabel("Refresh model catalog")
            }
            HStack(spacing: 10) {
                SearchField(text: $search, prompt: "Search models")
                Picker("Provider", selection: Binding(
                    get: { effectiveOwnerFilter },
                    set: { ownerFilter = $0 }
                )) {
                    Text(ModelCatalogPresentation.allProvidersTitle).tag(String?.none)
                    ForEach(availableOwners, id: \.self) { owner in
                        Text(ModelCatalogPresentation.ownerTitle(owner)).tag(Optional(owner))
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            if groups.isEmpty {
                if total == 0 {
                    ContentUnavailableView(
                        "No Models",
                        systemImage: "square.stack.3d.up.slash",
                        description: Text("Sign in to a provider in Accounts to add models.")
                    )
                } else if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search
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
        .onAppear {
            if let current = ownerFilter, !availableOwners.contains(current) { ownerFilter = nil }
        }
        .onChange(of: availableOwners) { _, owners in
            if let current = ownerFilter, !owners.contains(current) { ownerFilter = nil }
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
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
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
