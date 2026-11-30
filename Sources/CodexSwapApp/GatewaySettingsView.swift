import SwiftUI
import SwapKit

@MainActor
final class GatewayViewModel: ObservableObject {
    @Published private(set) var snapshot = GatewaySnapshot(status: .notConfigured)
    @Published private(set) var keySaved = false
    @Published private(set) var configuration = GatewayConfiguration()

    private let settings = GatewaySettingsStore()
    private let keychain = GatewayKeychain()
    private var polling: Task<Void, Never>?

    func start() {
        stop()
        keySaved = false
        do {
            guard let stored = try settings.load() else {
                snapshot = GatewaySnapshot(status: .notConfigured)
                return
            }
            configuration = stored
            _ = try stored.validatedEndpoint()
            snapshot = GatewaySnapshot(status: .managementKeyMissing)
            let keychain = self.keychain
            polling = Task { [weak self] in
                let keyRead = await Task.detached {
                    Result { try keychain.read(for: stored.validatedEndpoint()) }
                }.value
                guard !Task.isCancelled else { return }
                switch keyRead {
                case .success(nil): return
                case .failure:
                    self?.snapshot = GatewaySnapshot(status: .keychainUnavailable)
                case .success(let key?):
                    guard let client = try? CLIProxyAPIClient(configuration: stored, managementKey: key) else { return }
                    self?.keySaved = true
                    var schedule = GatewayPollSchedule(interval: stored.pollingInterval)
                    while !Task.isCancelled {
                        let current = await client.snapshot()
                        guard !Task.isCancelled, self != nil else { return }
                        self?.snapshot = current
                        try? await Task.sleep(for: schedule.nextDelay(after: current.status))
                    }
                }
            }
        } catch {
            snapshot = GatewaySnapshot(status: .invalidConfiguration)
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
    }

    func save(_ draft: GatewayConfiguration, key: String) async throws {
        let endpoint = try draft.validatedEndpoint()
        let keychain = self.keychain
        let settings = self.settings
        try await Task.detached {
            if !key.isEmpty { try keychain.save(key, for: endpoint) }
            try settings.save(draft)
        }.value
        start()
    }

    func test(_ draft: GatewayConfiguration, key: String) async -> String {
        do {
            let endpoint = try draft.validatedEndpoint()
            let keychain = self.keychain
            let value = if key.isEmpty {
                try await Task.detached { try keychain.read(for: endpoint) }.value
            } else {
                Optional(key)
            }
            guard let value else { return GatewayStatus.managementKeyMissing.message }
            let client = try CLIProxyAPIClient(configuration: draft, managementKey: value)
            let connection = await client.snapshot()
            return GatewayMenuPresentation.statusText(connection)
        } catch let error as GatewayError {
            return error.localizedDescription
        } catch {
            return GatewayStatus.unreachable.message
        }
    }
}

struct GatewaySettingsView: View {
    @ObservedObject var model: GatewayViewModel
    @State private var draft = GatewayConfiguration()
    @State private var key = ""
    @State private var feedback: String?
    @State private var busy = false

    var body: some View {
        Form {
            SettingsSection(title: "CLIProxyAPI") {
                TextField("Management endpoint", text: $draft.endpoint)
                    .accessibilityLabel("Gateway management endpoint")
                Toggle("Allow remote HTTPS endpoint", isOn: $draft.allowsRemote)
                    .accessibilityLabel("Allow remote HTTPS gateway endpoint")
                SecureField("New management key", text: $key)
                    .accessibilityLabel("New gateway management key")
                let saved = model.keySaved
                    && (try? draft.validatedEndpoint()) == (try? model.configuration.validatedEndpoint())
                LabeledContent("Management key", value: saved ? "Saved" : "Not set")
                Stepper(value: $draft.pollSeconds, in: GatewayConfiguration.pollRange) {
                    LabeledContent("Polling interval", value: "\(draft.pollSeconds) seconds")
                }
                .accessibilityLabel("Gateway polling interval")
                HStack {
                    Button("Save") {
                        let configuration = draft
                        let value = key
                        busy = true
                        feedback = nil
                        Task {
                            defer { busy = false }
                            do {
                                try await model.save(configuration, key: value)
                                key = ""
                                draft = model.configuration
                                feedback = "Gateway settings saved"
                            } catch let error as GatewayError {
                                feedback = error.localizedDescription
                            } catch {
                                feedback = GatewayError.settingsUnavailable.localizedDescription
                            }
                        }
                    }
                    .accessibilityLabel("Save gateway settings")
                    Button("Test connection") {
                        let configuration = draft
                        let value = key
                        busy = true
                        feedback = nil
                        Task {
                            feedback = await model.test(configuration, key: value)
                            busy = false
                        }
                    }
                    .accessibilityLabel("Test gateway connection")
                }
                if let feedback {
                    Text(feedback).foregroundStyle(.secondary)
                }
            }
            .disabled(busy)
        }
        .formStyle(.grouped)
        .onAppear { draft = model.configuration }
    }
}
