import AppKit
import SwiftUI
import SwapKit

/// Injectable async boundary for `GatewayViewModel` so tests run deterministically without
/// touching host disk, Keychain, or a live supervisor process.
struct GatewayViewModelActions: Sendable {
    var configure: @Sendable (EmbeddedGatewaySettings) async -> Void
    var syncModelCatalog: @Sendable () async -> Void
    var listModels: @Sendable () async throws -> [GatewayModelDescriptor]
    var refreshModelDefinitions: @Sendable () async throws -> Void
    var refreshAccounts: @Sendable () async -> Void
    var refreshAccountsAuthoritatively: @Sendable () async -> Bool
    var verifyAccount: @Sendable (GatewayAccount) async throws -> GatewayCredentialVerificationResult
    var resetCooldown: @Sendable (GatewayAccount) async throws -> Void
    var clearSessionAffinity: @Sendable (GatewayAccount) async throws -> Int
    var setDisabled: @Sendable (Bool, GatewayAccount) async throws -> Void
    var setPriority: @Sendable (Int, GatewayAccount) async throws -> Void
    var setWeight: @Sendable (Int, GatewayAccount) async throws -> Void
    var refreshCredential: @Sendable (GatewayAccount) async throws -> Void
    var removeAccount: @Sendable (GatewayAccount) async throws -> Void
    var accountManagement: @Sendable () async throws -> GatewayAccountManagement
    var quotaHubKey: @Sendable () async throws -> String
    var openURL: @Sendable (URL) async -> Void

    init(
        configure: @escaping @Sendable (EmbeddedGatewaySettings) async -> Void = { _ in },
        syncModelCatalog: @escaping @Sendable () async -> Void = {},
        listModels: @escaping @Sendable () async throws -> [GatewayModelDescriptor] = { throw GatewayError.unavailable },
        refreshModelDefinitions: @escaping @Sendable () async throws -> Void = { throw GatewayError.unavailable },
        refreshAccounts: @escaping @Sendable () async -> Void = {},
        refreshAccountsAuthoritatively: @escaping @Sendable () async -> Bool = { false },
        verifyAccount: @escaping @Sendable (GatewayAccount) async throws -> GatewayCredentialVerificationResult = { _ in
            throw GatewayError.unavailable
        },
        resetCooldown: @escaping @Sendable (GatewayAccount) async throws -> Void = { _ in
            throw GatewayError.unavailable
        },
        clearSessionAffinity: @escaping @Sendable (GatewayAccount) async throws -> Int = { _ in
            throw GatewayError.unavailable
        },
        setDisabled: @escaping @Sendable (Bool, GatewayAccount) async throws -> Void = { _, _ in
            throw GatewayError.unavailable
        },
        setPriority: @escaping @Sendable (Int, GatewayAccount) async throws -> Void = { _, _ in
            throw GatewayError.unavailable
        },
        setWeight: @escaping @Sendable (Int, GatewayAccount) async throws -> Void = { _, _ in
            throw GatewayError.unavailable
        },
        refreshCredential: @escaping @Sendable (GatewayAccount) async throws -> Void = { _ in
            throw GatewayError.unavailable
        },
        removeAccount: @escaping @Sendable (GatewayAccount) async throws -> Void = { _ in
            throw GatewayError.unavailable
        },
        accountManagement: @escaping @Sendable () async throws -> GatewayAccountManagement = {
            throw GatewayError.unavailable
        },
        quotaHubKey: @escaping @Sendable () async throws -> String = {
            throw GatewayError.unavailable
        },
        openURL: @escaping @Sendable (URL) async -> Void = { _ in }
    ) {
        self.configure = configure
        self.syncModelCatalog = syncModelCatalog
        self.listModels = listModels
        self.refreshModelDefinitions = refreshModelDefinitions
        self.refreshAccounts = refreshAccounts
        self.refreshAccountsAuthoritatively = refreshAccountsAuthoritatively
        self.verifyAccount = verifyAccount
        self.resetCooldown = resetCooldown
        self.clearSessionAffinity = clearSessionAffinity
        self.setDisabled = setDisabled
        self.setPriority = setPriority
        self.setWeight = setWeight
        self.refreshCredential = refreshCredential
        self.removeAccount = removeAccount
        self.accountManagement = accountManagement
        self.quotaHubKey = quotaHubKey
        self.openURL = openURL
    }

    static func live(_ supervisor: GatewaySupervisor) -> Self {
        Self(
            configure: { await supervisor.configure($0) },
            syncModelCatalog: {
                guard let data = try? await CodexModelCatalogService().loadGatewayCatalog(),
                      !Task.isCancelled else { return }
                try? await supervisor.writeModelCatalog(data)
            },
            listModels: { try await supervisor.listModels() },
            refreshModelDefinitions: { try await supervisor.refreshModelDefinitions() },
            refreshAccounts: { await supervisor.refreshAccounts() },
            refreshAccountsAuthoritatively: { await supervisor.refreshAccountsAuthoritatively() },
            verifyAccount: { try await supervisor.accountManagement().verify($0) },
            resetCooldown: { try await supervisor.accountManagement().resetCooldown(for: $0) },
            clearSessionAffinity: { try await supervisor.accountManagement().clearSessionAffinity(for: $0) },
            setDisabled: { try await supervisor.accountManagement().setDisabled($0, for: $1) },
            setPriority: { try await supervisor.accountManagement().setPriority($0, for: $1) },
            setWeight: { try await supervisor.accountManagement().setWeight($0, for: $1) },
            refreshCredential: { try await supervisor.accountManagement().refresh($0) },
            removeAccount: { try await supervisor.accountManagement().remove($0) },
            accountManagement: { try await supervisor.accountManagement() },
            quotaHubKey: { try GatewayKeychain().ensureQuotaHubKey() },
            openURL: { url in
                _ = await MainActor.run { NSWorkspace.shared.open(url) }
            }
        )
    }
}

@MainActor
final class GatewayViewModel: NSObject, ObservableObject {
    @Published private(set) var runtime = GatewayRuntime()
    @Published private(set) var configuration = EmbeddedGatewaySettings()
    @Published private(set) var settingsError: String?
    @Published private(set) var signIn: GatewaySignInPresentation?
    @Published private(set) var routingSaveStatus: GatewayRoutingSaveStatus = .idle
    @Published private(set) var modelCatalog: ModelCatalogLoadState = .idle
    @Published private(set) var accountOperationInFlight = false
    @Published private(set) var accountOperationSummary: String?
    @Published private(set) var accountActionFeedback: GatewayAccountActionFeedback?
    @Published private(set) var modelDefinitionsRefreshing = false
    @Published private(set) var modelDefinitionsStatus: GatewayModelDefinitionsStatus?
    @Published var requestedGatewayTab: GatewaySettingsTab?

    let settings: GatewaySettingsStore
    let supervisor: GatewaySupervisor
    let actions: GatewayViewModelActions
    let secretPasteboard = SecretPasteboard()
    private var updates: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var catalog: Task<Void, Never>?
    var signInTask: Task<Void, Never>?
    var credentialTask: Task<Void, Never>? {
        didSet { accountOperationInFlight = credentialTask != nil }
    }
    var routingSaveTask: Task<Void, Never>?
    var modelCatalogTask: Task<Void, Never>?
    var modelCatalogGeneration: UInt = 0
    var modelDefinitionsTask: Task<Void, Never>? {
        didSet { modelDefinitionsRefreshing = modelDefinitionsTask != nil }
    }
    var modelDefinitionsGeneration: UInt = 0
    var signInWindow: NSPanel?
    @Published private(set) var legacyJournalStatus: LocalProxyLifecycle.LegacyJournalStatus = .absent
    @Published private(set) var isTerminating = false
    var onRetryLocalProxyRestore: (@MainActor () -> Void)?
    /// Called whenever the supervisor publishes a runtime change (status icon & menu refresh).
    var onRuntimeChange: (@MainActor () -> Void)?
    /// Called whenever the OAuth sign-in presentation state changes (menu refresh only).
    var onSignInChange: (@MainActor () -> Void)?
    /// Called after an explicit gateway account removal succeeds (cleans collapse prefs & quota cache).
    var onAccountRemoved: (@MainActor (GatewayAccount) -> Void)?
    /// Captures existing Codex credential filenames before Codex OAuth starts.
    var onCodexSignInWillStart: (@MainActor () async -> Set<String>)?
    /// Reconciles duplicate Codex credentials and refreshes usage after Codex OAuth succeeds.
    var onCodexSignInCompleted: (@MainActor (_ previousNames: Set<String>) async -> Void)?
    @Published private(set) var localProxyRestoreError: String?
    @Published private(set) var retryingLocalProxyRestore = false
    /// The CodexSwap front-door proxy port; the gateway must never bind the same port.
    @Published private(set) var frontDoorProxyPort: Int?
    let legacyJournalURL: URL

    override init() {
        let supervisor = GatewaySupervisor()
        self.supervisor = supervisor
        self.settings = GatewaySettingsStore()
        self.actions = .live(supervisor)
        self.legacyJournalURL = Self.defaultLegacyJournalURL
        super.init()
    }

    init(
        runtime: GatewayRuntime,
        legacyJournalStatus: LocalProxyLifecycle.LegacyJournalStatus = .absent,
        settingsStore: GatewaySettingsStore = GatewaySettingsStore(),
        legacyJournalURL: URL = GatewayViewModel.defaultLegacyJournalURL,
        actions: GatewayViewModelActions? = nil
    ) {
        let supervisor = GatewaySupervisor()
        self.supervisor = supervisor
        self.runtime = runtime
        self.legacyJournalStatus = legacyJournalStatus
        self.settings = settingsStore
        self.legacyJournalURL = legacyJournalURL
        self.actions = actions ?? .live(supervisor)
        super.init()
    }

    nonisolated static var defaultLegacyJournalURL: URL {
        AppPaths.supportDir()
            .appendingPathComponent("Cutover", isDirectory: true)
            .appendingPathComponent("journal.json")
    }

    var legacyJournalDisplayPath: String {
        (legacyJournalURL.path as NSString).abbreviatingWithTildeInPath
    }

    var isGatewayEditLocked: Bool { isTerminating || !legacyJournalStatus.allowsGatewayStartup }
    var canChangeGatewayEndpoint: Bool { !isGatewayEditLocked && !accountOperationInFlight }

    var gatewayEditLockReason: String? {
        isTerminating ? "CodexSwap is shutting down." : gatewayStartupBlockReason
    }

    var gatewayStartupBlockReason: String? {
        switch legacyJournalStatus {
        case .absent, .applied, .rolledBack: nil
        case .applying, .rollingBack: "A previous migration was interrupted."
        case .rollbackFailed: "A previous migration rollback failed."
        case .unreadable: "The previous migration journal could not be verified."
        }
    }

    var gatewayRecoveryGuidance: String? {
        switch legacyJournalStatus {
        case .absent, .applied, .rolledBack:
            nil
        case .applying, .rollingBack:
            "Quit CodexSwap and open the previous build. In Settings → Gateway → Cutover, finish the migration or roll it back. Keep the migration journal and credential archives. Reopen this build once recovery is complete."
        case .rollbackFailed:
            "Quit CodexSwap and open the previous build. In Settings → Gateway → Cutover, read the reported port, launch-agent, or credential problem, resolve it, then retry rollback. Keep the migration journal and credential archives. Reopen this build once the previous build reports the migration rolled back."
        case .unreadable:
            "CodexSwap could not read or validate the migration journal at \(legacyJournalDisplayPath), so a previous build cannot use it either. Reveal the journal and confirm you own the Cutover folder (permissions 700) and the journal file (permissions 600); restore a damaged journal from a backup. Keep the journal and its credential archives in place, then reopen CodexSwap. See “Recover an interrupted migration” in docs/CLIPROXYAPI-GATEWAY.md."
        }
    }

    func setFrontDoorProxyPort(_ port: Int?) {
        frontDoorProxyPort = port
    }

    static func frontDoorPortConflictMessage(_ port: Int) -> String {
        "Port \(port) is CodexSwap's Codex proxy port. Choose a different gateway port."
    }

    func setTerminating(_ terminating: Bool) {
        isTerminating = terminating
        if !terminating, let pendingSave = routingSaveTask {
            pendingSave.cancel()
            saveRouting()
        }
    }

    func setLocalProxyRestoreError(_ error: String?) {
        localProxyRestoreError = error
    }

    func setRetryingLocalProxyRestore(_ retrying: Bool) {
        retryingLocalProxyRestore = retrying
    }

    func updateSignIn(_ value: GatewaySignInPresentation?) {
        signIn = value
        onSignInChange?()
    }

    func updateRoutingSaveStatus(_ status: GatewayRoutingSaveStatus) { routingSaveStatus = status }

    func updateModelCatalog(_ state: ModelCatalogLoadState) { modelCatalog = state }

    func updateModelDefinitionsStatus(_ status: GatewayModelDefinitionsStatus?) { modelDefinitionsStatus = status }

    func updateAccountActionFeedback(_ feedback: GatewayAccountActionFeedback?) { accountActionFeedback = feedback }

    func updateAccountOperationSummary(_ summary: String?) { accountOperationSummary = summary }

    /// Adopts a configuration the routing editor already validated and persisted (or is about to).
    func adoptConfiguration(_ value: EmbeddedGatewaySettings) { configuration = value }

    var snapshot: GatewaySnapshot { runtime.connection }
    var dataDirectory: URL { supervisor.dataDirectory }

    let upstreamVersion: String = {
        guard let url = Bundle.main.url(forResource: "UPSTREAM", withExtension: "lock"),
              let lock = try? String(contentsOf: url, encoding: .utf8),
              let line = lock.split(separator: "\n").first(where: { $0.hasPrefix("version=") }) else {
            return "Unavailable"
        }
        return String(line.dropFirst("version=".count))
    }()

    func start(
        legacyJournalStatus: LocalProxyLifecycle.LegacyJournalStatus = .absent,
        avoidingProxyPort proxyPort: Int? = nil
    ) {
        self.legacyJournalStatus = legacyJournalStatus
        if let proxyPort { frontDoorProxyPort = proxyPort }
        let stream = supervisor.updates
        updates = Task { [weak self] in
            for await runtime in stream {
                self?.runtime = runtime
                self?.onRuntimeChange?()
            }
        }
        do {
            configuration = try settings.loadOrDefault(avoidingProxyPort: frontDoorProxyPort)
            apply()
        } catch {
            settingsError = GatewayError.settingsUnavailable.localizedDescription
        }
    }

    func setEnabled(_ enabled: Bool) {
        var draft = configuration
        draft.embeddedGatewayEnabled = enabled
        save(draft)
    }

    func setPort(_ value: String) {
        guard canChangeGatewayEndpoint else { return }
        guard let port = Int(value), EmbeddedGatewaySettings.portRange.contains(port) else {
            settingsError = "Enter a port from 1 to 65535."
            return
        }
        var draft = configuration
        draft.port = port
        if let frontDoorProxyPort, draft.conflictsWithProxyPort(frontDoorProxyPort) {
            settingsError = Self.frontDoorPortConflictMessage(port)
            return
        }
        save(draft)
    }

    func restart() { if canChangeGatewayEndpoint { apply() } }

    func prepareForQuit() -> GatewaySupervisor {
        setTerminating(true)
        updates?.cancel()
        request?.cancel()
        catalog?.cancel()
        signInTask?.cancel()
        credentialTask?.cancel()
        updateAccountOperationSummary(nil)
        flushPendingPolicyOnQuit()
        cancelPendingModelCatalog()
        cancelModelDefinitionsReload()
        return supervisor
    }

    private func save(_ draft: EmbeddedGatewaySettings) {
        guard canChangeGatewayEndpoint else { return }
        let hadPendingPolicy = routingSaveTask != nil
        do {
            try settings.save(draft)
            routingSaveTask?.cancel()
            routingSaveTask = nil
            configuration = draft
            settingsError = nil
            apply()
            if hadPendingPolicy {
                updateRoutingSaveStatus(draft.embeddedGatewayEnabled ? .applied : .savedPendingRestart)
            }
        } catch {
            settingsError = GatewayError.settingsUnavailable.localizedDescription
        }
    }

    func apply() {
        guard !isGatewayEditLocked else { return }
        cancelSignInForLifecycle()
        cancelPendingModelCatalog()
        cancelModelDefinitionsReload()
        updateModelCatalog(.idle)
        updateModelDefinitionsStatus(nil)
        updateAccountActionFeedback(nil)
        request?.cancel()
        catalog?.cancel()
        let current = configuration
        request = Task { [actions, current] in
            guard !Task.isCancelled else { return }
            await actions.configure(current)
        }
        guard configuration.embeddedGatewayEnabled else { return }
        catalog = Task { [actions] in
            await actions.syncModelCatalog()
        }
    }
}

enum GatewaySettingsTab: String, CaseIterable, Identifiable {
    case overview
    case routing
    case network
    case providers

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .routing: "Routing"
        case .network: "Network"
        case .providers: "Providers"
        }
    }
}

struct GatewaySettingsView: View {
    @ObservedObject var model: GatewayViewModel
    /// The settings window is AppKit-hosted (no SwiftUI scene), so the tab persists in user defaults.
    @AppStorage("codexswap.gatewayTab") private var storedTab = GatewaySettingsTab.overview.rawValue
    @State private var port = ""

    private var tab: Binding<GatewaySettingsTab> {
        Binding(
            get: { GatewaySettingsTab(rawValue: storedTab) ?? .overview },
            set: { storedTab = $0.rawValue }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Gateway section", selection: tab) {
                ForEach(GatewaySettingsTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 440)

            Form {
                switch tab.wrappedValue {
                case .overview:
                    recoverySection
                    statusSection
                    embeddedGatewaySection
                case .routing:
                    GatewayRoutingSection(model: model)
                case .network:
                    GatewayNetworkSection(model: model)
                case .providers:
                    GatewayProvidersSection(model: model)
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            port = String(model.configuration.port)
            applyRequestedTab(model.requestedGatewayTab)
        }
        .onChange(of: model.configuration.port) { _, newPort in port = String(newPort) }
        .onChange(of: model.requestedGatewayTab) { _, requested in applyRequestedTab(requested) }
        .onChange(of: model.settingsError) { _, error in
            if let error { AccessibilityNotification.Announcement(error).post() }
        }
    }

    private func applyRequestedTab(_ requested: GatewaySettingsTab?) {
        guard let requested else { return }
        storedTab = requested.rawValue
        model.requestedGatewayTab = nil
    }

    @ViewBuilder
    private var recoverySection: some View {
        if let reason = model.gatewayStartupBlockReason {
            Section("Gateway recovery") {
                TintedStatusLabel(reason, systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                  font: .callout, emphasized: true)
                if let guidance = model.gatewayRecoveryGuidance {
                    Text(guidance)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if model.legacyJournalStatus == .unreadable {
                    Button("Reveal Journal") { revealLegacyJournal() }
                        .help("Show \(model.legacyJournalDisplayPath) in Finder.")
                        .disabled(legacyJournalRevealTarget == nil)
                }
            }
        } else if let error = model.localProxyRestoreError {
            Section("Bundled local proxy") {
                TintedStatusLabel(error, systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                  font: .callout, emphasized: true)
                Button(model.retryingLocalProxyRestore ? "Restoring…" : "Retry Local Proxy Restore") {
                    model.onRetryLocalProxyRestore?()
                }
                .disabled(model.isGatewayEditLocked || model.retryingLocalProxyRestore)
            }
        }
    }

    private var legacyJournalRevealTarget: URL? {
        let journal = model.legacyJournalURL
        if FileManager.default.fileExists(atPath: journal.path) { return journal }
        let folder = journal.deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    private func revealLegacyJournal() {
        guard let target = legacyJournalRevealTarget else { return }
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private var embeddedGatewaySection: some View {
        Section("Embedded Gateway") {
            Toggle("Run embedded gateway", isOn: Binding(
                get: { model.configuration.embeddedGatewayEnabled },
                set: { model.setEnabled($0) }
            ))
            .disabled(!model.canChangeGatewayEndpoint)
            .help(model.gatewayEditLockReason ?? model.accountOperationSummary ?? "Run the bundled CLIProxyAPI gateway inside CodexSwap. Turning it off pauses Codex routing until you turn it back on.")
            Text("Codex requests route through the embedded gateway. Turning it off pauses Codex routing until you turn it back on.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Port", text: $port, prompt: Text("1–65535"))
                    .monospacedDigit()
                    .accessibilityLabel("Gateway port")
                    .accessibilityHint("A port number from 1 to 65535")
                    .onSubmit { model.setPort(port) }
                Button("Apply Port") { model.setPort(port) }
                    .disabled(port == String(model.configuration.port))
            }
            .disabled(!model.canChangeGatewayEndpoint)
            .help(model.gatewayEditLockReason ?? model.accountOperationSummary ?? "Port for the embedded gateway, 1–65535.")
            GatewayValueStepper(
                title: "Health poll interval",
                value: model.configuration.connection.pollingInterval,
                range: GatewayConfiguration.pollRange,
                step: GatewayPolicyFormat.pollStep,
                label: GatewayPolicyFormat.pollLabel
            ) { value in model.setPollSeconds(value) }
            .disabled(!model.canEditRouting)
            .help(model.gatewayEditLockReason ?? "How often CodexSwap checks the gateway's health and accounts.")
            if model.routingSaveStatus != .idle {
                HStack {
                    Spacer()
                    GatewayPolicySaveStatusView(status: model.routingSaveStatus)
                }
            }
            if let reason = model.gatewayEditLockReason, model.gatewayStartupBlockReason == nil {
                Label(reason, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Upstream CLIProxyAPI", value: model.upstreamVersion)
            if let error = model.settingsError {
                TintedStatusLabel(error, systemImage: "exclamationmark.triangle.fill", tint: .red,
                                  font: .callout, emphasized: true)
            }
        }
    }

    private var statusSection: some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: statusSymbol.name)
                        .font(.system(size: 28))
                        .foregroundStyle(statusSymbol.color)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status)
                            .font(.title3.weight(.semibold))
                        Text(EngineScopePresentation.engineSummary(
                            gatewayVersion: model.runtime.connection.version ?? model.upstreamVersion
                        ))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                Button("Restart", action: model.restart)
                    .disabled(restartDisabled)
                    .accessibilityLabel("Restart gateway")
                    .help(model.gatewayEditLockReason ?? model.accountOperationSummary ?? "Restart the bundled gateway.")
                Button("Reveal Data Folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.dataDirectory])
                }
                .help("Show the gateway's data folder in Finder.")
                .disabled(!FileManager.default.fileExists(atPath: model.dataDirectory.path))
            }
            LabeledContent("Running version", value: model.runtime.connection.version ?? "—")
            LabeledContent("Port", value: String(model.configuration.port))
            if let error = model.runtime.lastError {
                TintedStatusLabel(error, systemImage: "exclamationmark.triangle.fill", tint: .red,
                                  font: .callout, emphasized: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var restartDisabled: Bool {
        if !model.canChangeGatewayEndpoint { return true }
        return model.runtime.phase != .crashed && !model.configuration.embeddedGatewayEnabled
    }

    private var status: String {
        switch model.runtime.phase {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: model.runtime.connection.version.map { "Running \($0)" } ?? "Running"
        case .crashed: "Crashed"
        }
    }

    private var statusSymbol: (name: String, color: Color) {
        switch model.runtime.phase {
        case .stopped: ("stop.circle", .secondary)
        case .starting: ("hourglass.circle", .orange)
        case .running: ("checkmark.circle.fill", .green)
        case .crashed: ("xmark.octagon.fill", .red)
        }
    }
}
