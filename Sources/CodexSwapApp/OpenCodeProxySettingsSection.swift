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
        let capabilitySummary: String?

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
            let isNonChat = DispatcherUpstream.isNonChatModel(model)
            let isFreeChat = DispatcherUpstream.isFreeChatModel(model)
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
                isExposed: isExposed,
                capabilitySummary: capabilitySummary(for: model.capabilities)
            )
        }
    }

    static func capabilitySummary(for capabilities: BridgedModelCapabilities?) -> String? {
        guard let capabilities else { return nil }
        var parts: [String] = []
        if let modelType = capabilities.modelType, !modelType.isEmpty, modelType != "chat" {
            parts.append(modelType.capitalized)
        }
        if let rawEfforts = capabilities.supportedReasoningEfforts {
            let efforts = DispatcherUpstream.canonicalizeReasoningEfforts(rawEfforts)
            if !efforts.isEmpty {
                let list = efforts.joined(separator: ", ")
                if efforts.count > 1,
                   let defaultEffort = DispatcherUpstream.preferredDefaultReasoningEffort(
                       from: efforts,
                       explicitDefault: capabilities.defaultReasoningEffort
                   ) {
                    parts.append("Reasoning: \(list) (default \(defaultEffort))")
                } else {
                    parts.append("Reasoning: \(list)")
                }
            } else if capabilities.reasoningSupported == true {
                parts.append("Reasoning: built-in")
            } else if capabilities.reasoningSupported == false {
                parts.append("No reasoning")
            }
        } else if capabilities.reasoningSupported == false {
            parts.append("No reasoning")
        }
        if let ctx = capabilities.contextWindow, ctx > 0 {
            parts.append(formattedContextWindow(ctx))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formattedContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let millions = Int((Double(tokens) / 1_000_000.0).rounded())
            return "\(millions)M ctx"
        }
        if tokens >= 1_000 {
            let thousands = Int((Double(tokens) / 1_000.0).rounded())
            return "\(thousands)K ctx"
        }
        return "\(tokens) ctx"
    }

    private static func normalizedSlugSet(_ raw: Set<String>) -> Set<String> {
        Set(
            raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }
}

/// Pure, unit-testable hydration + edit-gating state for OpenCode Proxy settings.
/// Blocks edits until the initial settings read hydrates from disk so an early toggle
/// click can never overwrite saved model exclusions or filter flags with defaults.
struct OpenCodeProxySettingsDraft: Equatable, Sendable {
    private(set) var hasHydrated = false
    private(set) var enabled = SwapKit.Settings.default.openCodeProxyModelsEnabled
    private(set) var freeModelsOnly = SwapKit.Settings.default.openCodeProxyFreeModelsOnly
    private(set) var excludedModels: [String] = SwapKit.Settings.default.openCodeProxyExcludedModels
    private(set) var editGeneration = SettingsEditGeneration()

    var reloadToken: UInt { editGeneration.generation }

    @discardableResult
    mutating func applyHydration(_ settings: SwapKit.Settings, token: UInt) -> Bool {
        guard editGeneration.canApplyReload(token) else { return false }
        enabled = settings.openCodeProxyModelsEnabled
        freeModelsOnly = settings.openCodeProxyFreeModelsOnly
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(settings.openCodeProxyExcludedModels)
        hasHydrated = true
        return true
    }

    mutating func setEnabled(_ value: Bool) -> (token: UInt, snapshot: OpenCodeProxyModelSettings)? {
        guard hasHydrated else { return nil }
        enabled = value
        return nextPersistPayload()
    }

    mutating func setFreeModelsOnly(_ value: Bool) -> (token: UInt, snapshot: OpenCodeProxyModelSettings)? {
        guard hasHydrated else { return nil }
        freeModelsOnly = value
        return nextPersistPayload()
    }

    mutating func setModel(_ modelID: String, enabled isEnabled: Bool) -> (token: UInt, snapshot: OpenCodeProxyModelSettings)? {
        guard hasHydrated else { return nil }
        let key = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        var next = excludedModels.filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key
        }
        if !isEnabled {
            next.append(modelID)
        }
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(next)
        return nextPersistPayload()
    }

    mutating func enableAll() -> (token: UInt, snapshot: OpenCodeProxyModelSettings)? {
        guard hasHydrated else { return nil }
        excludedModels = []
        return nextPersistPayload()
    }

    mutating func hideNonChat(in discovered: [BridgedModel]) -> (token: UInt, snapshot: OpenCodeProxyModelSettings)? {
        guard hasHydrated else { return nil }
        let nonChatIDs = discovered
            .filter { DispatcherUpstream.isNonChatModel($0) }
            .map(\.modelID)
        excludedModels = SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(excludedModels + nonChatIDs)
        return nextPersistPayload()
    }

    @discardableResult
    mutating func markPersisted(_ token: UInt) -> Bool {
        editGeneration.markPersisted(token)
    }

    func isCurrentGeneration(_ token: UInt) -> Bool {
        editGeneration.generation == token
    }

    private mutating func nextPersistPayload() -> (token: UInt, snapshot: OpenCodeProxyModelSettings) {
        let token = editGeneration.markEdited()
        let snapshot = OpenCodeProxyModelSettings(
            modelsEnabled: enabled,
            freeModelsOnly: freeModelsOnly,
            excludedModels: excludedModels
        )
        return (token, snapshot)
    }
}

/// Manages exposure and filtering of models discovered from the local OpenCode Proxy.
struct OpenCodeProxySettingsSection: View {
    let onSettingsChanged: @Sendable (SwapKit.Settings) -> Void

    @State private var draft = OpenCodeProxySettingsDraft()
    @State private var discoveredModels: [BridgedModel] = []
    @State private var reservedCodexSlugs: Set<String> = []
    @State private var rosterReachable = false
    @State private var hasCheckedRoster = false
    @State private var isRefreshingRoster = false
    @State private var search = ""
    @State private var persistenceMessage: String?
    @State private var rosterRefreshTask: Task<Void, Never>?
    @State private var rosterRefreshGeneration: UInt = 0
    @State private var usageRefreshRevision: UInt = 0

    init(onSettingsChanged: @escaping @Sendable (SwapKit.Settings) -> Void = { _ in }) {
        self.onSettingsChanged = onSettingsChanged
    }

    private var exposedCount: Int {
        OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discoveredModels,
            enabled: draft.enabled,
            freeModelsOnly: draft.freeModelsOnly,
            excludedModels: draft.excludedModels,
            reservedCodexSlugs: reservedCodexSlugs
        ).count
    }

    private var visibleRows: [OpenCodeProxySettingsPresentation.Row] {
        OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discoveredModels,
            enabled: draft.enabled,
            freeModelsOnly: draft.freeModelsOnly,
            excludedModels: draft.excludedModels,
            search: search,
            reservedCodexSlugs: reservedCodexSlugs
        )
    }

    private var hasUnhiddenNonChatModels: Bool {
        guard !draft.freeModelsOnly else { return false }
        let excluded = Set(
            SwapKit.Settings.normalizeOpenCodeProxyExcludedModels(draft.excludedModels)
                .map { $0.lowercased() }
        )
        return discoveredModels.contains { model in
            DispatcherUpstream.isNonChatModel(model)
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
                get: { draft.enabled },
                set: { newValue in
                    if let payload = draft.setEnabled(newValue) {
                        persist(payload.snapshot, token: payload.token)
                    }
                }
            ))
            .disabled(!draft.hasHydrated)
            Text("When off, Codex only sees genuine Codex models and no traffic routes to the local OpenCode Proxy.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Free chat models only", isOn: Binding(
                get: { draft.freeModelsOnly },
                set: { newValue in
                    if let payload = draft.setFreeModelsOnly(newValue) {
                        persist(payload.snapshot, token: payload.token)
                    }
                }
            ))
            .disabled(!draft.hasHydrated || !draft.enabled)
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
            guard !Task.isCancelled else { return }
            startRosterRefresh(forceInvalidate: false)
        }
        .onDisappear {
            rosterRefreshTask?.cancel()
            rosterRefreshTask = nil
        }

        if draft.hasHydrated && draft.enabled {
            SettingsSection(title: "Discovered Models") {
                HStack(spacing: 8) {
                    SearchField(text: $search, prompt: "Filter discovered models")
                    Spacer()
                    if !draft.excludedModels.isEmpty {
                        Button("Enable All") {
                            if let payload = draft.enableAll() {
                                persist(payload.snapshot, token: payload.token)
                            }
                        }
                        .disabled(!draft.hasHydrated)
                    }
                    if hasUnhiddenNonChatModels {
                        Button("Hide Non-Chat") {
                            if let payload = draft.hideNonChat(in: discoveredModels) {
                                persist(payload.snapshot, token: payload.token)
                            }
                        }
                        .disabled(!draft.hasHydrated)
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
                        let rowHeight: CGFloat = visibleRows.contains(where: { $0.capabilitySummary != nil }) ? 44 : 32
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(visibleRows) { row in
                                    modelRow(row)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: min(320, max(48, CGFloat(visibleRows.count) * rowHeight + 12)))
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
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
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
                }
                if let summary = row.capabilitySummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { !row.isExcluded && !row.isBlockedByFreeOnly && !row.isReservedForCodex },
                set: { isEnabled in
                    if let payload = draft.setModel(row.modelID, enabled: isEnabled) {
                        persist(payload.snapshot, token: payload.token)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!draft.hasHydrated || row.isBlockedByFreeOnly || row.isReservedForCodex)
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

    private func reload() async {
        let token = draft.reloadToken
        let settings = await SettingsStoreBridge.openCodeProxyPersistence.current()
        guard !Task.isCancelled else { return }
        _ = draft.applyHydration(settings, token: token)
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
                httpClient: DispatcherUpstream.noRedirectHTTPClient,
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

    private func persist(_ snapshot: OpenCodeProxyModelSettings, token: UInt) {
        let operationID = PersistSequence.allocate()
        let callback = onSettingsChanged
        Task { @MainActor in
            do {
                let accepted = try await SettingsStoreBridge.openCodeProxyPersistence.persist(
                    snapshot,
                    operationID: operationID
                )
                guard accepted, draft.markPersisted(token) else { return }
                persistenceMessage = nil
                usageRefreshRevision &+= 1
                let current = await SettingsStoreBridge.openCodeProxyPersistence.current()
                callback(current)
            } catch {
                guard draft.isCurrentGeneration(token) else { return }
                persistenceMessage = "OpenCode Proxy settings could not be saved. Your changes remain visible; try again."
            }
        }
    }
}
