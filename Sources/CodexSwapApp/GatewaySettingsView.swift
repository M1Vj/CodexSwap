import AppKit
import SwiftUI
import SwapKit

@MainActor
final class GatewayViewModel: NSObject, ObservableObject {
    @Published private(set) var runtime = GatewayRuntime()
    @Published private(set) var configuration = EmbeddedGatewaySettings()
    @Published private(set) var settingsError: String?
    @Published private(set) var signIn: GatewaySignInPresentation?

    private let settings = GatewaySettingsStore()
    let supervisor = GatewaySupervisor()
    private var updates: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var catalog: Task<Void, Never>?
    var signInTask: Task<Void, Never>?
    var credentialTask: Task<Void, Never>?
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
        super.init()
    }

    init(runtime: GatewayRuntime, cutoverSettingsLocked: Bool = false) {
        self.runtime = runtime
        self.cutoverSettingsLocked = cutoverSettingsLocked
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
        await request?.value
        await catalog?.value
        await credentialTask?.value
    }

    func reloadAfterCutover(allowsGatewayStartup: Bool, clearLocalProxyRestoreError: Bool = false) {
        cutoverSettingsLocked = !allowsGatewayStartup
        if clearLocalProxyRestoreError {
            localProxyRestoreError = nil
        }
        if let loaded = try? settings.load() { configuration = loaded }
    }

    func prepareForQuit() -> GatewaySupervisor {
        updates?.cancel()
        request?.cancel()
        catalog?.cancel()
        signInTask?.cancel()
        credentialTask?.cancel()
        return supervisor
    }

    private func save(_ draft: EmbeddedGatewaySettings) {
        guard canChangeGatewayEndpoint else { return }
        do {
            try settings.save(draft)
            configuration = draft
            settingsError = nil
            apply()
        } catch {
            settingsError = GatewayError.settingsUnavailable.localizedDescription
        }
    }

    private func apply() {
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
            Section("Gateway") {
                Toggle("Embedded gateway (preview)", isOn: Binding(
                    get: { model.configuration.embeddedGatewayEnabled },
                    set: { model.setEnabled($0) }
                ))
                .disabled(!model.canChangeGatewayEndpoint)
                .help(model.cutoverLockReason ?? "Run the bundled CLIProxyAPI gateway inside CodexSwap.")
                LabeledContent("Codex routing engine",
                               value: CutoverPresentation.engineDisplayName(model.configuration.engine))
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: statusSymbol.name)
                                .foregroundStyle(statusSymbol.color)
                                .accessibilityHidden(true)
                            Text(status)
                        }
                        .accessibilityElement(children: .combine)
                        if model.runtime.phase == .crashed {
                            Button("Restart", action: model.restart)
                                .controlSize(.small)
                                .disabled(model.cutoverSettingsLocked)
                                .accessibilityLabel("Restart gateway")
                                .help(model.cutoverSettingsLocked
                                      ? (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                                      : "Restart the bundled gateway.")
                        }
                    }
                }
                if let error = model.runtime.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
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
                LabeledContent("Running version", value: model.runtime.connection.version ?? "—")
                LabeledContent("Data directory") {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.dataDirectory])
                    }
                    .help(model.dataDirectory.path)
                    .disabled(!FileManager.default.fileExists(atPath: model.dataDirectory.path))
                }
                if model.runtime.phase != .crashed {
                    Button("Restart", action: model.restart)
                        .disabled(!model.configuration.embeddedGatewayEnabled || model.cutoverSettingsLocked)
                        .accessibilityLabel("Restart gateway")
                        .help(model.cutoverSettingsLocked
                              ? (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                              : "Restart the bundled gateway.")
                }
                if let error = model.settingsError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            CutoverSection(model: model)
        }
        .formStyle(.grouped)
        .onAppear {
            port = String(model.configuration.port)
            model.cutoverControls?.refresh()
        }
        .onChange(of: model.configuration.port) { _, newPort in port = String(newPort) }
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

/// Live engine switch state with in-app apply and rollback, so no state is a dead end.
private struct CutoverSection: View {
    @ObservedObject var model: GatewayViewModel

    var body: some View {
        Section("Cutover") {
            switch CutoverPresentation.sectionState(
                plan: model.cutoverPlan,
                runningOperation: model.cutoverOperation,
                engine: model.configuration.engine
            ) {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking engine switch status…").foregroundStyle(.secondary)
                }
            case let .ready(counts, blockedReason, lastAttempt):
                Text("Move Codex routing and your accounts into the bundled CLIProxyAPI gateway.")
                    .foregroundStyle(.secondary)
                if let lastAttempt {
                    CutoverNoticeLine(
                        "Last switch was undone: \(lastAttempt.headline) \(lastAttempt.recovery)",
                        systemImage: "arrow.uturn.backward.circle",
                        tint: .orange
                    )
                }
                LabeledContent("Ready to move", value: "\(counts.ready)")
                LabeledContent("Already in gateway", value: "\(counts.alreadyPresent)")
                LabeledContent("Conflicts", value: "\(counts.conflict)")
                LabeledContent("Skipped", value: "\(counts.skipped)")
                if let blockedReason {
                    CutoverNoticeLine(blockedReason, systemImage: "exclamationmark.circle", tint: .orange)
                }
                HStack {
                    Button("Switch to Embedded Engine…") { model.cutoverControls?.apply() }
                        .disabled(blockedReason != nil || model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                }
            case let .unavailable(copy):
                CutoverNoticeLine(copy.headline, systemImage: "exclamationmark.circle", tint: .orange)
                Text(copy.recovery).foregroundStyle(.secondary)
                HStack {
                    Button("Refresh") { model.cutoverControls?.refresh() }
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                }
            case let .running(title, progress):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(title)
                }
                Text(progress).foregroundStyle(.secondary)
                Text(CutoverPresentation.switchingLockReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case let .interruptedApply(copy, progress, details):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(copy.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(copy.message)
                        .foregroundStyle(.primary)
                    Text(progress)
                        .foregroundStyle(.primary)
                    if let details {
                        Text(details)
                            .foregroundStyle(.primary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button(copy.resumeTitle) { model.cutoverControls?.apply() }
                        .disabled(model.cutoverControls == nil)
                    Button(copy.rollbackTitle) { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .interruptedRollback(copy, details):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(copy.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                    }
                    Text(copy.message)
                        .foregroundStyle(.primary)
                    if let details {
                        Text(details)
                            .foregroundStyle(.primary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button(copy.retryTitle) { model.cutoverControls?.rollback(false) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .applied(summary):
                embeddedEngineActiveHeader
                Text(summary).foregroundStyle(.secondary)
                localProxyRestoreBanner
                HStack {
                    Button("Roll Back to Legacy Routing…") { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .appliedWithLocalProxyAdoption(summary, lastAttempt, details):
                embeddedEngineActiveHeader
                Text(summary).foregroundStyle(.secondary)
                localProxyRestoreBanner
                if let lastAttempt {
                    CutoverNoticeLine(
                        "Last local proxy adoption was undone: \(lastAttempt.headline) \(lastAttempt.recovery)",
                        systemImage: "arrow.uturn.backward.circle",
                        tint: .orange
                    )
                }
                if let details {
                    Text(details).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Adopt Bundled Local Proxy…") { model.cutoverControls?.apply() }
                        .disabled(model.cutoverControls == nil)
                    Button("Roll Back to Legacy Routing…") { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .rollbackFailed(copy):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Rollback didn't finish")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                    }
                    Text(copy.headline)
                        .foregroundStyle(.primary)
                    Text(copy.recovery)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button("Retry Rollback") { model.cutoverControls?.rollback(false) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            }
            if let plan = model.cutoverPlan {
                DisclosureGroup("Technical details") {
                    Text(CutoverPresentation.technicalDetails(plan))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var embeddedEngineActiveHeader: some View {
        Label {
            Text("Embedded engine active")
                .font(.headline)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var localProxyRestoreBanner: some View {
        if let restoreError = model.localProxyRestoreError {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Bundled local proxy didn't start")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(restoreError.headline)
                        .foregroundStyle(.primary)
                    Text(restoreError.recovery)
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
                HStack {
                    Button(model.retryingLocalProxyRestore ? "Retrying Local Proxy…" : "Retry Local Proxy") {
                        model.cutoverControls?.retryLocalProxyRestore()
                    }
                    .disabled(model.cutoverControls == nil || model.retryingLocalProxyRestore || model.cutoverSettingsLocked)
                    Button("Open Diagnostics") {
                        model.cutoverControls?.openDiagnostics()
                    }
                    .disabled(model.cutoverControls == nil)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
            )
        }
    }
}

private struct CutoverNoticeLine: View {
    let message: String
    let systemImage: String
    let tint: Color

    init(_ message: String, systemImage: String, tint: Color) {
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
