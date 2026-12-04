import AppKit
import SwiftUI
import SwapKit

/// Loopback endpoints, the managed client key, and copy-ready client setup.
struct ClientConnectionSection: View {
    @ObservedObject var gateway: GatewayViewModel
    let codexProxyURL: URL?
    let openGateway: () -> Void
    @State private var revealedKey: String?
    @State private var remaskTask: Task<Void, Never>?
    @State private var keyStatus: KeyStatus?

    private enum KeyStatus: Equatable {
        case copied
        case failed(String)
    }

    private var port: Int { gateway.configuration.port }

    private var sampleModel: String? {
        if case let .loaded(models, _) = gateway.modelCatalog { return models.first?.id }
        return nil
    }

    var body: some View {
        Form {
            if !gateway.configuration.embeddedGatewayEnabled {
                Section {
                    EngineScopeBanner(copy: EngineScopePresentation.gatewayOffCallout(.clientConnection)) { _ in
                        openGateway()
                    }
                }
            }
            Section("Endpoints") {
                ForEach(ClientConnectionPresentation.endpoints(port: port, codexProxyURL: codexProxyURL)) { endpoint in
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(endpoint.url)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            CopyTextButton(text: endpoint.url, label: "Copy \(endpoint.title) URL")
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(endpoint.title)
                            Text(endpoint.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("Client API Key") {
                LabeledContent("API key") {
                    HStack(spacing: 8) {
                        Text(ClientConnectionPresentation.displayedKey(revealedKey, isRevealed: revealedKey != nil))
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityLabel(revealedKey == nil ? "API key hidden" : "API key")
                        Button(ClientConnectionPresentation.revealButtonTitle(isRevealed: revealedKey != nil)) {
                            toggleReveal()
                        }
                        .help("Shows the key for 30 seconds.")
                        Button("Copy API Key", action: copyKey)
                            .help("Copies the key as concealed data and clears the clipboard after 60 seconds.")
                    }
                }
                Text(ClientConnectionPresentation.environmentHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                switch keyStatus {
                case .copied:
                    TintedStatusLabel("Copied. The clipboard clears in 60 seconds unless you copy something else.",
                                      systemImage: "checkmark.circle.fill", tint: .green)
                case let .failed(message):
                    TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
                case nil:
                    EmptyView()
                }
            }
            Section("Quick Setup") {
                ForEach(ClientConnectionPresentation.snippets(port: port, model: sampleModel)) { snippet in
                    DisclosureGroup(snippet.title) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(snippet.body)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                            HStack {
                                Spacer()
                                CopyTextButton(text: snippet.body, label: "Copy \(snippet.title) setup", title: "Copy Snippet")
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: mask)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            mask()
        }
    }

    private func toggleReveal() {
        guard revealedKey == nil else {
            mask()
            return
        }
        Task {
            do {
                let key = try await gateway.clientAPIKey()
                revealedKey = key
                keyStatus = nil
                remaskTask?.cancel()
                remaskTask = Task {
                    try? await Task.sleep(for: ClientConnectionPresentation.revealDuration)
                    guard !Task.isCancelled else { return }
                    revealedKey = nil
                }
            } catch {
                keyStatus = .failed(keyErrorMessage(error))
            }
        }
    }

    private func copyKey() {
        Task {
            do {
                let key = try await gateway.clientAPIKey()
                guard gateway.secretPasteboard.copy(key) != nil else {
                    keyStatus = .failed("Couldn't write to the clipboard.")
                    return
                }
                keyStatus = .copied
                AccessibilityNotification.Announcement("API key copied").post()
            } catch {
                keyStatus = .failed(keyErrorMessage(error))
            }
        }
    }

    private func mask() {
        remaskTask?.cancel()
        remaskTask = nil
        revealedKey = nil
    }

    private func keyErrorMessage(_ error: Error) -> String {
        (error as? GatewayError)?.localizedDescription ?? "The client API key isn't available."
    }
}

/// Plain-text copy button for non-secret values.
struct CopyTextButton: View {
    let text: String
    let label: String
    var title: String?
    @State private var copied = false

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied = true
            AccessibilityNotification.Announcement("Copied").post()
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            if let title {
                Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
            } else {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }
}
