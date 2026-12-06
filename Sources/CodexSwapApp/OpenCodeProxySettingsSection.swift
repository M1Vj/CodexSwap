import AsyncHTTPClient
import SwiftUI
import SwapKit

enum OpenCodeProxySettingsPresentation {
    struct Row: Identifiable, Equatable, Sendable {
        let modelID: String
        let isFreeChat: Bool
        let isNonChat: Bool
        let isExcluded: Bool
        let isBlockedByFreeOnly: Bool
        let isExposed: Bool

        var id: String { modelID }
    }

    static func exposedModels(
        discovered: [BridgedModel],
        enabled: Bool,
        freeModelsOnly: Bool,
        excludedModels: [String]
    ) -> [BridgedModel] {
        var settings = SwapKit.Settings.default
        settings.openCodeProxyModelsEnabled = enabled
        settings.openCodeProxyFreeModelsOnly = freeModelsOnly
        settings.openCodeProxyExcludedModels = excludedModels
        return DispatcherUpstream.filterDispatcherModels(discovered, settings: settings)
    }

    static func statusSummary(
        reachable: Bool,
        discoveredCount: Int,
        exposedCount: Int
    ) -> String {
        guard reachable else {
            return "Offline — local OpenCode Proxy is not listening"
        }
        return "Reachable · \(discoveredCount) discovered · \(exposedCount) exposed to Codex"
    }

    static func visibleRows(
        discovered: [BridgedModel],
        enabled: Bool,
        freeModelsOnly: Bool,
        excludedModels: [String],
        search: String
    ) -> [Row] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let excluded = Set(
            SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels)
                .map { $0.lowercased() }
        )
        let sorted = discovered.sorted {
            $0.modelID.localizedCaseInsensitiveCompare($1.modelID) == .orderedAscending
        }
        return sorted.compactMap { model in
            let id = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            if !query.isEmpty, !id.lowercased().contains(query) {
                return nil
            }
            let isNonChat = DispatcherUpstream.isNonChatModelID(id)
            let isFreeChat = DispatcherUpstream.isFreeChatModelID(id)
            let isExcluded = excluded.contains(id.lowercased())
            let isBlockedByFreeOnly = freeModelsOnly && !isFreeChat
            let isExposed = enabled && !isExcluded && !isBlockedByFreeOnly
            return Row(
                modelID: id,
                isFreeChat: isFreeChat,
                isNonChat: isNonChat,
                isExcluded: isExcluded,
                isBlockedByFreeOnly: isBlockedByFreeOnly,
                isExposed: isExposed
            )
        }
    }
}

/// Manages exposure and filtering of models discovered from the local OpenCode Proxy.
struct OpenCodeProxySettingsSection: View {
    let onSettingsChanged: @Sendable (SwapKit.Settings) -> Void

    @State private var enabled = SwapKit.Settings.default.openCodeProxyModelsEnabled
    @State private var freeModelsOnly = SwapKit.Settings.default.openCodeProxyFreeModelsOnly
    @State private var excludedModels: [String] = SwapKit.Settings.default.openCodeProxyExcludedModels
    @State private var discoveredModels: [BridgedModel] = []
    @State private var rosterReachable = false
    @State private var hasCheckedRoster = false
    @State private var isRefreshingRoster = false
    @State private var search = ""
    @State private var persistenceMessage: String?
    @State private var editGeneration = SettingsEditGeneration()
    @State private var lastSaveTask: Task<Void, Never>?
    @State private var usageRefreshRevision: UInt = 0

    init(onSettingsChanged: @escaping @Sendable (SwapKit.Settings) -> Void = { _ in }) {
        self.onSettingsChanged = onSettingsChanged
    }

    private var exposedCount: Int {
        OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discoveredModels,
            enabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels
        ).count
    }

    private var visibleRows: [OpenCodeProxySettingsPresentation.Row] {
        OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discoveredModels,
            enabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels,
            search: search
        )
    }

    private var hasUnhiddenNonChatModels: Bool {
        guard !freeModelsOnly else { return false }
        let excluded = Set(
            SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels)
                .map { $0.lowercased() }
        )
        return discoveredModels.contains { model in
            DispatcherUpstream.isNonChatModelID(model.modelID)
                && !excluded.contains(model.modelID.lowercased())
        }
    }

    var body: some View {
        SettingsSection(title: "OpenCode Proxy") {
            Text("Local OpenCode Proxy models are routed through its own endpoint without consuming Codex account quota.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(rosterReachable ? Color.primary : Color.secondary)
                Spacer()
                Button {
                    Task { await refreshRoster(forceInvalidate: true) }
                } label: {
                    if isRefreshingRoster {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Refreshing…")
                        }
                    } else {
                        Text("Refresh Roster")
                    }
                }
                .disabled(isRefreshingRoster)
            }

            Toggle("Expose OpenCode Proxy models in Codex", isOn: Binding(
                get: { enabled },
                set: { newValue in
                    enabled = newValue
                    persist()
                }
            ))
            Text("When off, Codex only sees genuine Codex models and no traffic routes to the local OpenCode Proxy.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Free chat models only", isOn: Binding(
                get: { freeModelsOnly },
                set: { newValue in
                    freeModelsOnly = newValue
                    persist()
                }
            ))
            .disabled(!enabled)
            Text("Filters out paid duplicates, embeddings, image, video, and transcription models.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("Disabling exposure or changing filters takes effect immediately on Codex's next model refresh.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let persistenceMessage {
                TintedStatusLabel(
                    persistenceMessage,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    emphasized: true
                )
            }
        }
        .task {
            await reload()
            await refreshRoster(forceInvalidate: false)
        }

        if enabled {
            SettingsSection(title: "Discovered Models") {
                HStack(spacing: 8) {
                    SearchField(text: $search, prompt: "Filter discovered models")
                    Spacer()
                    if !excludedModels.isEmpty {
                        Button("Enable All") {
                            excludedModels = []
                            persist()
                        }
                    }
                    if hasUnhiddenNonChatModels {
                        Button("Hide Non-Chat") {
                            hideNonChatModels()
                        }
                    }
                }

                if discoveredModels.isEmpty {
                    Text(
                        rosterReachable
                            ? "The local OpenCode Proxy is reachable but did not report any models."
                            : "Start the local OpenCode Proxy and click Refresh Roster to inspect discovered models."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                } else {
                    Text("Showing \(visibleRows.count) of \(discoveredModels.count) discovered · \(exposedCount) exposed to Codex")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if visibleRows.isEmpty {
                        Text("No discovered models match \"\(search)\".")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(visibleRows) { row in
                                    modelRow(row)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(maxHeight: 280)
                    }
                }
            }
        }

        BridgedUsageSection(pricingRevision: usageRefreshRevision)
    }

    private var statusDotColor: Color {
        guard hasCheckedRoster else { return .secondary }
        return rosterReachable ? .green : .secondary
    }

    private var statusText: String {
        guard hasCheckedRoster else {
            return "Checking local OpenCode Proxy…"
        }
        return OpenCodeProxySettingsPresentation.statusSummary(
            reachable: rosterReachable,
            discoveredCount: discoveredModels.count,
            exposedCount: exposedCount
        )
    }

    @ViewBuilder
    private func modelRow(_ row: OpenCodeProxySettingsPresentation.Row) -> some View {
        HStack(spacing: 8) {
            Text(row.modelID)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(row.isExposed ? Color.primary : Color.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)

            if row.isFreeChat {
                badge("Free", tint: .green)
            }
            if row.isNonChat {
                badge("Non-chat", tint: .orange)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { !row.isExcluded && !row.isBlockedByFreeOnly },
                set: { isEnabled in
                    setModel(row.modelID, enabled: isEnabled)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(row.isBlockedByFreeOnly)
            .accessibilityLabel("Expose \(row.modelID)")
        }
        .padding(.vertical, 2)
    }

    private func badge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private func setModel(_ modelID: String, enabled isEnabled: Bool) {
        let key = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        var next = excludedModels.filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key
        }
        if !isEnabled {
            next.append(modelID)
        }
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(next)
        persist()
    }

    private func hideNonChatModels() {
        let nonChatIDs = discoveredModels
            .map(\.modelID)
            .filter { DispatcherUpstream.isNonChatModelID($0) }
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels + nonChatIDs)
        persist()
    }

    private func reload() async {
        let token = editGeneration.generation
        let settings = await SettingsStoreBridge.current()
        guard editGeneration.canApplyReload(token) else { return }
        enabled = settings.openCodeProxyModelsEnabled
        freeModelsOnly = settings.openCodeProxyFreeModelsOnly
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(settings.openCodeProxyExcludedModels)
    }

    private func refreshRoster(forceInvalidate: Bool) async {
        guard !isRefreshingRoster else { return }
        isRefreshingRoster = true
        defer { isRefreshingRoster = false }
        if forceInvalidate {
            await DispatcherCatalogCache.shared.invalidate()
        }
        let snapshot = await DispatcherCatalogCache.shared.liveRosterSnapshot(httpClient: HTTPClient.shared)
        rosterReachable = snapshot.reachable
        discoveredModels = snapshot.models
        hasCheckedRoster = true
    }

    private func persist() {
        let token = editGeneration.markEdited()
        let enabledValue = enabled
        let freeOnlyValue = freeModelsOnly
        let excludedValue = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels)
        let callback = onSettingsChanged
        let previous = lastSaveTask
        lastSaveTask = Task { @MainActor in
            await previous?.value
            guard editGeneration.generation == token else { return }
            do {
                let updated = try await SettingsStoreBridge.updatePersisting { settings in
                    settings.openCodeProxyModelsEnabled = enabledValue
                    settings.openCodeProxyFreeModelsOnly = freeOnlyValue
                    settings.openCodeProxyExcludedModels = excludedValue
                }
                guard editGeneration.markPersisted(token) else { return }
                persistenceMessage = nil
                usageRefreshRevision &+= 1
                callback(updated)
            } catch {
                guard editGeneration.generation == token else { return }
                persistenceMessage = "OpenCode Proxy settings could not be saved. Your changes remain visible; try again."
            }
        }
    }
}
