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

    var canChangeGatewayEndpoint: Bool { !cutoverSettingsLocked && configuration.engine == .legacy }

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
            for await runtime in stream { self?.runtime = runtime }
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

    func reloadAfterCutover(allowsGatewayStartup: Bool) {
        cutoverSettingsLocked = !allowsGatewayStartup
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
                LabeledContent("Codex routing engine",
                               value: model.configuration.engine == .gateway ? "CLIProxyAPI" : "Legacy")
                LabeledContent("Status", value: status)
                if let error = model.runtime.lastError {
                    Text(error).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Port", text: $port)
                        .monospacedDigit()
                        .onSubmit { model.setPort(port) }
                    Button("Apply Port") { model.setPort(port) }
                        .disabled(port == String(model.configuration.port))
                }
                .disabled(!model.canChangeGatewayEndpoint)
                LabeledContent("Upstream CLIProxyAPI", value: model.upstreamVersion)
                LabeledContent("Running version", value: model.runtime.connection.version ?? "—")
                LabeledContent("Data directory") {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.dataDirectory])
                    }
                    .help(model.dataDirectory.path)
                    .disabled(!FileManager.default.fileExists(atPath: model.dataDirectory.path))
                }
                Button("Restart", action: model.restart)
                    .disabled(!model.configuration.embeddedGatewayEnabled)
                if let error = model.settingsError {
                    Text(error).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { port = String(model.configuration.port) }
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
}
