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
        let isReservedForCodex: Bool
        let isExposed: Bool

        var id: String { modelID }
    }

    static func exposedModels(
        discovered: [BridgedModel],
        enabled: Bool,
        freeModelsOnly: Bool,
        excludedModels: [String],
        reservedCodexSlugs: Set<String> = []
    ) -> [BridgedModel] {
        var settings = SwapKit.Settings.default
        settings.openCodeProxyModelsEnabled = enabled
        settings.openCodeProxyFreeModelsOnly = freeModelsOnly
        settings.openCodeProxyExcludedModels = excludedModels
        let filtered = DispatcherUpstream.filterDispatcherModels(discovered, settings: settings)
        let reserved = normalizedSlugSet(reservedCodexSlugs)
        guard !reserved.isEmpty else { return filtered }
        return filtered.filter {
            !reserved.contains($0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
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
        search: String,
        reservedCodexSlugs: Set<String> = []
    ) -> [Row] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let excluded = Set(
            SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels)
                .map { $0.lowercased() }
        )
        let reserved = normalizedSlugSet(reservedCodexSlugs)
        let sorted = discovered.sorted {
            $0.modelID.localizedCaseInsensitiveCompare($1.modelID) == .orderedAscending
        }
        return sorted.compactMap { model in
            let id = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            let normalizedID = id.lowercased()
            if !query.isEmpty, !normalizedID.contains(query) {
                return nil
            }
            let isNonChat = DispatcherUpstream.isNonChatModelID(id)
            let isFreeChat = DispatcherUpstream.isFreeChatModelID(id)
            let isExcluded = excluded.contains(normalizedID)
            let isBlockedByFreeOnly = freeModelsOnly && !isFreeChat
            let isReservedForCodex = reserved.contains(normalizedID)
            let isExposed = enabled && !isExcluded && !isBlockedByFreeOnly && !isReservedForCodex
            return Row(
                modelID: id,
                isFreeChat: isFreeChat,
                isNonChat: isNonChat,
                isExcluded: isExcluded,
                isBlockedByFreeOnly: isBlockedByFreeOnly,
                isReservedForCodex: isReservedForCodex,
                isExposed: isExposed
            )
        }
    }

    private static func normalizedSlugSet(_ raw: Set<String>) -> Set<String> {
        Set(
            raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }
}

/// Manages exposure and filtering of models discovered from the local OpenCode Proxy.
struct OpenCodeProxySettingsSection: View {
    let onSettingsChanged: @Sendable (SwapKit.Settings) -> Void

    @State private var enabled = SwapKit.Settings.default.openCodeProxyModelsEnabled
    @State private var freeModelsOnly = SwapKit.Settings.default.openCodeProxyFreeModelsOnly
    @State private var excludedModels: [String] = SwapKit.Settings.default.openCodeProxyExcludedModels
    @State private var discoveredModels: [BridgedModel] = []
    @State private var reservedCodexSlugs: Set<String> = []
    @State private var rosterReachable = false
    @State private var hasCheckedRoster = false
    @State private var isRefreshingRoster = false
    @State private var search = ""
    @State private var persistenceMessage: String?
    @State private var editGeneration = SettingsEditGeneration()
    @State private var rosterRefreshTask: Task<Void, Never>?
    @State private var rosterRefreshGeneration: UInt = 0
    @State private var usageRefreshRevision: UInt = 0

    init(onSettingsChanged: @escaping @Sendable (SwapKit.Settings) -> Void = { _ in }) {
        self.onSettingsChanged = onSettingsChanged
    }

    private var exposedCount: Int {
        OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discoveredModels,
            enabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels,
            reservedCodexSlugs: reservedCodexSlugs
        ).count
    }

    private var visibleRows: [OpenCodeProxySettingsPresentation.Row] {
        OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discoveredModels,
            enabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels,
            search: search,
            reservedCodexSlugs: reservedCodexSlugs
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
                    startRosterRefresh(forceInvalidate: true)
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
            startRosterRefresh(forceInvalidate: false)
        }
        .onDisappear {
            rosterRefreshTask?.cancel()
            rosterRefreshTask = nil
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
                        .frame(height: min(280, max(44, CGFloat(visibleRows.count) * 32 + 12)))
                    }
                }
            }
        }

        BridgedUsageSection(
            pricingRevision: usageRefreshRevision,
            title: "OpenCode Proxy Usage",
            emptyMessage: "No OpenCode Proxy traffic recorded yet."
        )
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
            if row.isReservedForCodex {
                badge("Reserved for Codex", tint: .secondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { !row.isExcluded && !row.isBlockedByFreeOnly && !row.isReservedForCodex },
                set: { isEnabled in
                    setModel(row.modelID, enabled: isEnabled)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(row.isBlockedByFreeOnly || row.isReservedForCodex)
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
        let settings = await SettingsStoreBridge.openCodeProxyPersistence.current()
        guard editGeneration.canApplyReload(token) else { return }
        enabled = settings.openCodeProxyModelsEnabled
        freeModelsOnly = settings.openCodeProxyFreeModelsOnly
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(settings.openCodeProxyExcludedModels)
    }

    private func startRosterRefresh(forceInvalidate: Bool) {
        rosterRefreshTask?.cancel()
        rosterRefreshGeneration &+= 1
        let generation = rosterRefreshGeneration
        isRefreshingRoster = true
        rosterRefreshTask = Task { @MainActor in
            defer {
                if rosterRefreshGeneration == generation {
                    isRefreshingRoster = false
                    rosterRefreshTask = nil
                }
            }
            guard !Task.isCancelled, rosterRefreshGeneration == generation else { return }
            async let snapshotTask = DispatcherCatalogCache.shared.liveRosterSnapshot(
                httpClient: HTTPClient.shared,
                forceInvalidate: forceInvalidate
            )
            async let codexSlugsTask = DispatcherCatalogCache.shared.knownCodexSlugs()
            let (snapshot, codexSlugs) = await (snapshotTask, codexSlugsTask)
            guard !Task.isCancelled, rosterRefreshGeneration == generation else { return }
            rosterReachable = snapshot.reachable
            discoveredModels = snapshot.models
            reservedCodexSlugs = codexSlugs
            hasCheckedRoster = true
        }
    }

    @MainActor
    private enum PersistSequence {
        static var nextID: UInt = 0
        static func allocate() -> UInt {
            nextID &+= 1
            if nextID == 0 { nextID = 1 }
            return nextID
        }
    }

    private func persist() {
        let token = editGeneration.markEdited()
        let operationID = PersistSequence.allocate()
        let snapshot = OpenCodeProxyModelSettings(
            modelsEnabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels
        )
        let callback = onSettingsChanged
        Task { @MainActor in
            do {
                let accepted = try await SettingsStoreBridge.openCodeProxyPersistence.persist(
                    snapshot,
                    operationID: operationID
                )
                guard accepted, editGeneration.markPersisted(token) else { return }
                persistenceMessage = nil
                usageRefreshRevision &+= 1
                let current = await SettingsStoreBridge.openCodeProxyPersistence.current()
                callback(current)
            } catch {
                guard editGeneration.generation == token else { return }
                persistenceMessage = "OpenCode Proxy settings could not be saved. Your changes remain visible; try again."
            }
        }
    }
}
