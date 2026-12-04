import AppKit
import SwiftUI
import SwapKit

@MainActor
final class GatewayViewModel: NSObject, ObservableObject {
    @Published private(set) var runtime = GatewayRuntime()
    @Published private(set) var configuration = EmbeddedGatewaySettings()
    @Published private(set) var settingsError: String?
    @Published private(set) var signIn: GatewaySignInPresentation?
    @Published private(set) var routingSaveStatus: GatewayRoutingSaveStatus = .idle
    @Published private(set) var modelCatalog: ModelCatalogLoadState = .idle
    @Published private(set) var accountOperationInFlight = false

    let settings: GatewaySettingsStore
    let supervisor = GatewaySupervisor()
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
    var signInWindow: NSPanel?
    @Published private(set) var cutoverSettingsLocked = false

    /// App-owned engine switch commands. The app delegate owns the orchestrator,
    /// confirmations and lifecycle; the settings view only requests actions.
    struct CutoverControls {
        let refresh: @MainActor () -> Void
        let apply: @MainActor () -> Void
        let rollback: @MainActor (_ confirm: Bool) -> Void
        let retryLocalProxyRestore: @MainActor () -> Void
        let openDiagnostics: @MainActor () -> Void
    }

    var cutoverControls: CutoverControls?
    /// Called whenever the supervisor publishes a runtime change (status icon & menu refresh).
    var onRuntimeChange: (@MainActor () -> Void)?
    @Published private(set) var cutoverPlan: CutoverPlan?
    @Published private(set) var cutoverOperation: CutoverOperation?
    @Published private(set) var localProxyRestoreError: CutoverPresentation.FailureCopy?
    @Published private(set) var retryingLocalProxyRestore = false

    override init() {
        settings = GatewaySettingsStore()
        super.init()
    }

    init(runtime: GatewayRuntime, cutoverSettingsLocked: Bool = false,
         settingsStore: GatewaySettingsStore = GatewaySettingsStore()) {
        self.runtime = runtime
        self.cutoverSettingsLocked = cutoverSettingsLocked
        settings = settingsStore
        super.init()
    }

    var canChangeGatewayEndpoint: Bool { !cutoverSettingsLocked && configuration.engine == .legacy }

    var cutoverLockReason: String? {
        CutoverPresentation.lockReason(
            engine: configuration.engine,
            settingsLocked: cutoverSettingsLocked,
            operationRunning: cutoverOperation != nil,
            planStatus: cutoverPlan?.status
        )
    }

    func updateCutover(plan: CutoverPlan?) {
        // A busy reply describes a rejected request, not the live journal.
        guard plan?.failureCode != "busy" else { return }
        cutoverPlan = plan
    }

    func setCutoverOperation(_ operation: CutoverOperation?) { cutoverOperation = operation }

    func setLocalProxyRestoreError(_ error: CutoverPresentation.FailureCopy?) {
        localProxyRestoreError = error
    }

    func setRetryingLocalProxyRestore(_ retrying: Bool) {
        retryingLocalProxyRestore = retrying
    }

    func updateSignIn(_ value: GatewaySignInPresentation?) { signIn = value }

    func updateRoutingSaveStatus(_ status: GatewayRoutingSaveStatus) { routingSaveStatus = status }

    func updateModelCatalog(_ state: ModelCatalogLoadState) { modelCatalog = state }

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

    func start(allowsGatewayStartup: Bool = true) {
        let stream = supervisor.updates
        updates = Task { [weak self] in
            for await runtime in stream {
                self?.runtime = runtime
                self?.onRuntimeChange?()
            }
        }
        do {
            configuration = try settings.load() ?? EmbeddedGatewaySettings()
            cutoverSettingsLocked = !allowsGatewayStartup
            if allowsGatewayStartup { apply() }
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
        guard let port = Int(value), EmbeddedGatewaySettings.portRange.contains(port) else {
            settingsError = "Enter a port from 1 to 65535."
            return
        }
        var draft = configuration
        draft.port = port
        save(draft)
    }

    func restart() { if !cutoverSettingsLocked { apply() } }

    func pauseForCutover() async {
        cutoverSettingsLocked = true
        cancelGatewaySignIn()
        request?.cancel()
        catalog?.cancel()
        credentialTask?.cancel()
        cancelPendingRoutingSave()
        let pendingModels = modelCatalogTask
        cancelPendingModelCatalog()
        await request?.value
        await catalog?.value
        await credentialTask?.value
        await pendingModels?.value
    }

    func reloadAfterCutover(allowsGatewayStartup: Bool, clearLocalProxyRestoreError: Bool = false) {
        cutoverSettingsLocked = !allowsGatewayStartup
        if clearLocalProxyRestoreError {
            localProxyRestoreError = nil
        }
        configuration = (try? settings.load()) ?? EmbeddedGatewaySettings()
    }

    func prepareForQuit() -> GatewaySupervisor {
        updates?.cancel()
        request?.cancel()
        catalog?.cancel()
        signInTask?.cancel()
        credentialTask?.cancel()
        routingSaveTask?.cancel()
        cancelPendingModelCatalog()
        return supervisor
    }

    private func save(_ draft: EmbeddedGatewaySettings) {
        guard canChangeGatewayEndpoint else { return }
        cancelPendingRoutingSave()
        do {
            try settings.save(draft)
            configuration = draft
            settingsError = nil
            apply()
        } catch {
            settingsError = GatewayError.settingsUnavailable.localizedDescription
        }
    }

    func apply() {
        cancelGatewaySignIn()
        request?.cancel()
        catalog?.cancel()
        request = Task { [supervisor, configuration] in
            guard !Task.isCancelled else { return }
            await supervisor.configure(configuration)
        }
        guard configuration.embeddedGatewayEnabled else { return }
        catalog = Task { [supervisor] in
            guard let data = try? await CodexModelCatalogService().loadGatewayCatalog(), !Task.isCancelled else { return }
            try? await supervisor.writeModelCatalog(data)
        }
    }
}

struct GatewaySettingsView: View {
    @ObservedObject var model: GatewayViewModel
    @State private var port = ""

    var body: some View {
        Form {
            statusSection
            Section("Embedded Gateway") {
                Toggle("Run embedded gateway", isOn: Binding(
                    get: { model.configuration.embeddedGatewayEnabled },
                    set: { model.setEnabled($0) }
                ))
                .disabled(!model.canChangeGatewayEndpoint)
                .help(model.cutoverLockReason ?? "Run the bundled CLIProxyAPI gateway inside CodexSwap.")
                LabeledContent("Codex routing engine",
                               value: CutoverPresentation.engineDisplayName(model.configuration.engine))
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
                .help(model.cutoverLockReason ?? "Port for the embedded gateway, 1–65535.")
                if let reason = model.cutoverLockReason {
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
            GatewayRoutingSection(model: model)
            CutoverSection(model: model)
        }
        .formStyle(.grouped)
        .onAppear {
            port = String(model.configuration.port)
            model.cutoverControls?.refresh()
        }
        .onChange(of: model.configuration.port) { _, newPort in port = String(newPort) }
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
                            engine: model.configuration.engine,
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
                    .help(model.cutoverSettingsLocked
                          ? (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                          : "Restart the bundled gateway.")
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
        if model.cutoverSettingsLocked { return true }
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
