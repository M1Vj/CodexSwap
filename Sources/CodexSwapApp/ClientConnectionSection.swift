import AppKit
import SwiftUI
import SwapKit

enum SecretKeyStatus: Equatable {
    case copied
    case failed(String)
}

/// Manages masked reveal, 30-second auto-remask, and concealed clipboard copy for a single
/// managed secret row without leaking state across sibling keys or aborting in-flight copies
/// when macOS presents a Keychain prompt (`didResignActiveNotification`).
@MainActor
final class SecretKeyRowController: ObservableObject {
    @Published private(set) var revealedKey: String?
    @Published private(set) var status: SecretKeyStatus?

    let accessibilityName: String
    let isQuotaHub: Bool
    private let revealDuration: Duration
    private let announce: (String) -> Void

    private var revealTask: Task<Void, Never>?
    private var remaskTask: Task<Void, Never>?
    private var copyTask: Task<Void, Never>?

    init(
        accessibilityName: String,
        isQuotaHub: Bool = false,
        revealDuration: Duration = ClientConnectionPresentation.revealDuration,
        announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) {
        self.accessibilityName = accessibilityName
        self.isQuotaHub = isQuotaHub
        self.revealDuration = revealDuration
        self.announce = announce
    }

    var isRevealed: Bool {
        revealedKey.map { !$0.isEmpty } ?? false
    }

    func toggleReveal(fetch: @escaping @Sendable () async throws -> String) {
        if isRevealed {
            mask()
            return
        }
        guard revealTask == nil else { return }
        revealTask = Task { [weak self] in
            defer {
                if let self, !Task.isCancelled { self.revealTask = nil }
            }
            do {
                let key = try await fetch()
                guard let self, !Task.isCancelled else { return }
                guard !key.isEmpty else {
                    let message = ClientConnectionPresentation.keyErrorMessage(GatewayError.unavailable, isQuotaHub: self.isQuotaHub)
                    self.status = .failed(message)
                    self.announce(message)
                    return
                }
                self.revealedKey = key
                self.status = nil
                self.remaskTask?.cancel()
                let duration = self.revealDuration
                self.remaskTask = Task { [weak self] in
                    try? await Task.sleep(for: duration)
                    guard let self, !Task.isCancelled else { return }
                    self.revealedKey = nil
                    self.remaskTask = nil
                    self.announce("\(self.accessibilityName) hidden")
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                let message = ClientConnectionPresentation.keyErrorMessage(error, isQuotaHub: self.isQuotaHub)
                self.status = .failed(message)
                self.announce(message)
            }
        }
    }

    func copy(
        fetch: @escaping @Sendable () async throws -> String,
        writePasteboard: @escaping (String) -> Bool,
        onCopied: @escaping () -> Void = {}
    ) {
        copyTask?.cancel()
        copyTask = Task { [weak self] in
            defer {
                if let self, !Task.isCancelled { self.copyTask = nil }
            }
            do {
                let key = try await fetch()
                guard let self, !Task.isCancelled else { return }
                guard !key.isEmpty else {
                    let message = ClientConnectionPresentation.keyErrorMessage(GatewayError.unavailable, isQuotaHub: self.isQuotaHub)
                    self.status = .failed(message)
                    self.announce(message)
                    return
                }
                guard writePasteboard(key) else {
                    let message = "Couldn't write to the clipboard."
                    self.status = .failed(message)
                    self.announce(message)
                    return
                }
                onCopied()
                self.status = .copied
                self.announce("\(self.accessibilityName) copied")
            } catch {
                guard let self, !Task.isCancelled else { return }
                let message = ClientConnectionPresentation.keyErrorMessage(error, isQuotaHub: self.isQuotaHub)
                self.status = .failed(message)
                self.announce(message)
            }
        }
    }

    /// Masks any visible secret without aborting an in-flight copy (safe on Hide and resign-active).
    func mask() {
        revealTask?.cancel()
        revealTask = nil
        remaskTask?.cancel()
        remaskTask = nil
        revealedKey = nil
    }

    /// Cancels both reveal and in-flight copy work when the view disappears.
    func cancelAll() {
        mask()
        copyTask?.cancel()
        copyTask = nil
    }

    func clearCopiedStatus() {
        if status == .copied {
            status = nil
        }
    }
}

/// Loopback endpoints, the managed client key, T3 Code Quota Hub access, and copy-ready client setup.
struct ClientConnectionSection: View {
    @ObservedObject var gateway: GatewayViewModel
    let codexProxyURL: URL?
    let openGateway: () -> Void
    @StateObject private var clientKeyController = SecretKeyRowController(
        accessibilityName: "Client API key",
        isQuotaHub: false
    )
    @StateObject private var quotaHubKeyController = SecretKeyRowController(
        accessibilityName: "Quota Hub key",
        isQuotaHub: true
    )

    private var port: Int { gateway.configuration.port }
    private var quotaHubURL: String { ClientConnectionPresentation.quotaHubURL(proxyURL: codexProxyURL) }

    private var sampleModel: String? {
        if case let .loaded(models, _) = gateway.modelCatalog {
            return models.first(where: { ClientConnectionPresentation.isSafeSnippetModelID($0.id) })?.id
        }
        return nil
    }

    var body: some View {
        Form {
            if let banner = EngineScopePresentation.banner(
                for: .clientConnection,
                embeddedGatewayEnabled: gateway.configuration.embeddedGatewayEnabled
            ) {
                Section {
                    EngineScopeBanner(model: banner, openGateway: openGateway)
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
                ManagedSecretKeyRow(
                    controller: clientKeyController,
                    rowTitle: "API key",
                    copyButtonTitle: "Copy API Key",
                    revealHelp: "Shows the key for 30 seconds.",
                    copyHelp: "Copies the key as concealed data and clears the clipboard after 60 seconds.",
                    fetchKey: { try await gateway.clientAPIKey() },
                    secretPasteboard: gateway.secretPasteboard,
                    onCopied: { quotaHubKeyController.clearCopiedStatus() }
                )
                Text(ClientConnectionPresentation.environmentHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecretKeyStatusView(status: clientKeyController.status)
            }
            Section("T3 Code Quota Hub") {
                LabeledContent {
                    HStack(spacing: 6) {
                        Text(quotaHubURL)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CopyTextButton(text: quotaHubURL, label: "Copy T3 Code Quota Hub URL")
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Hub URL")
                        Text("CLIProxyAPI-compatible localhost quota bridge")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ManagedSecretKeyRow(
                    controller: quotaHubKeyController,
                    rowTitle: "Quota Hub Key",
                    copyButtonTitle: "Copy Hub Key",
                    revealHelp: "Shows the Quota Hub key for 30 seconds.",
                    copyHelp: "Copies the Quota Hub key as concealed data and clears the clipboard after 60 seconds.",
                    fetchKey: { try await gateway.quotaHubKey() },
                    secretPasteboard: gateway.secretPasteboard,
                    onCopied: { clientKeyController.clearCopiedStatus() }
                )
                Text(ClientConnectionPresentation.quotaHubSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(ClientConnectionPresentation.quotaHubSetupHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecretKeyStatusView(status: quotaHubKeyController.status)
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
        .onDisappear {
            clientKeyController.cancelAll()
            quotaHubKeyController.cancelAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            clientKeyController.mask()
            quotaHubKeyController.mask()
        }
    }
}

private struct ManagedSecretKeyRow: View {
    @ObservedObject var controller: SecretKeyRowController
    let rowTitle: String
    let copyButtonTitle: String
    let revealHelp: String
    let copyHelp: String
    let fetchKey: @Sendable () async throws -> String
    let secretPasteboard: SecretPasteboard
    let onCopied: () -> Void

    var body: some View {
        LabeledContent(rowTitle) {
            HStack(spacing: 8) {
                Text(ClientConnectionPresentation.displayedKey(controller.revealedKey, isRevealed: controller.isRevealed))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel(controller.accessibilityName)
                    .accessibilityValue(ClientConnectionPresentation.accessibilityKeyValue(controller.revealedKey, isRevealed: controller.isRevealed))
                Button(ClientConnectionPresentation.revealButtonTitle(isRevealed: controller.isRevealed)) {
                    controller.toggleReveal(fetch: fetchKey)
                }
                .accessibilityLabel("\(ClientConnectionPresentation.revealButtonTitle(isRevealed: controller.isRevealed)) \(controller.accessibilityName)")
                .help(revealHelp)
                Button(copyButtonTitle) {
                    controller.copy(
                        fetch: fetchKey,
                        writePasteboard: { secretPasteboard.copy($0) != nil },
                        onCopied: onCopied
                    )
                }
                .help(copyHelp)
            }
        }
    }
}

private struct SecretKeyStatusView: View {
    let status: SecretKeyStatus?

    var body: some View {
        switch status {
        case .copied:
            TintedStatusLabel("Copied. The clipboard clears in 60 seconds unless you copy something else.",
                              systemImage: "checkmark.circle.fill", tint: .green)
        case let .failed(message):
            TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
        case nil:
            EmptyView()
        }
    }
}

/// Plain-text copy button for non-secret values.
struct CopyTextButton: View {
    let text: String
    let label: String
    var title: String?
    @State private var copied = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied = true
            AccessibilityNotification.Announcement("Copied").post()
            copyFeedbackTask?.cancel()
            copyFeedbackTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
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
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }
}
