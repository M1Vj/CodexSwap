import SwiftUI
import SwapKit

/// CLIProxyAPI `requests:` and `server.response-compression` settings.
struct GatewayNetworkSection: View {
    @ObservedObject var model: GatewayViewModel
    @State private var proxyText = ""
    @State private var proxyError: String?
    @State private var resetToken = 0

    private var network: GatewayNetworkOptions { model.configuration.network }
    private var lockReason: String? {
        model.canEditRouting ? nil : (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
    }
    private var trimmedProxyText: String { proxyText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            Section {
                if let lockReason { GatewayPolicyLockBanner(reason: lockReason) }
                proxyEditor
            } header: {
                Text("Outbound Proxy")
            } footer: {
                Text(GatewayNetworkPresentation.summary(network))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Connections & Headers") {
                GatewaySecondsStepper(
                    title: "TLS handshake timeout", value: network.tlsHandshakeTimeoutSeconds,
                    range: GatewayNetworkOptions.tlsHandshakeTimeoutSecondsRange
                ) { value in model.updateNetwork { $0.tlsHandshakeTimeoutSeconds = value } }
                Toggle("Forward filtered upstream response headers", isOn: binding(\.passthroughHeaders))
                    .help("Pass safe upstream response headers through to clients.")
                GatewaySecondsStepper(
                    title: "Non-stream keep-alive", value: network.nonstreamKeepaliveInterval,
                    range: GatewayNetworkOptions.nonstreamKeepaliveIntervalRange
                ) { value in model.updateNetwork { $0.nonstreamKeepaliveInterval = value } }
            }
            Section("SSE Streaming") { streamingControls }
            Section("Response Compression") { compressionControls }
            Section("Storage & Session State") {
                Toggle(GatewayNetworkPresentation.kvStoreDisabledTitle, isOn: binding(\.kvStoreDisabled))
                Text(GatewayNetworkPresentation.kvStoreDisabledHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GatewayPolicyFooter(
                restoreTitle: "Restore Defaults",
                restoreDisabled: GatewayNetworkPresentation.isDefault(network),
                status: model.routingSaveStatus,
                editable: model.canEditRouting,
                gatewayEnabled: model.configuration.embeddedGatewayEnabled
            ) {
                proxyText = ""
                proxyError = nil
                resetToken += 1
                model.restoreDefaultNetwork()
            }
        }
        .disabled(!model.canEditRouting)
        .onAppear { proxyText = network.proxyURL }
        .onChange(of: model.configuration.network.proxyURL) { _, value in
            proxyText = value
            proxyError = nil
        }
    }

    @ViewBuilder
    private var proxyEditor: some View {
        HStack(spacing: 8) {
            TextField("Proxy URL", text: $proxyText, prompt: Text(GatewayNetworkPresentation.proxyURLPrompt))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .accessibilityLabel("Outbound proxy URL")
                .accessibilityHint("http, https, socks5, or socks5h, without credentials")
                .onSubmit(applyProxy)
                .onChange(of: proxyText) { _, _ in proxyError = nil }
            Button("Apply", action: applyProxy)
                .disabled(trimmedProxyText == network.proxyURL)
                .accessibilityLabel("Apply outbound proxy URL")
            Button("Clear") {
                proxyText = ""
                proxyError = nil
                model.updateNetwork { $0.proxyURL = "" }
            }
            .disabled(network.proxyURL.isEmpty && proxyText.isEmpty)
            .accessibilityLabel("Clear outbound proxy URL")
        }
        if let proxyError {
            TintedStatusLabel(proxyError, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
        }
        Text(GatewayNetworkPresentation.proxyURLHelp)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var streamingControls: some View {
        GatewaySecondsStepper(
            title: "SSE keep-alive", value: network.streamKeepaliveSeconds,
            range: GatewayNetworkOptions.streamKeepaliveSecondsRange
        ) { value in model.updateNetwork { $0.streamKeepaliveSeconds = value } }
        Toggle("Send heartbeat before first token", isOn: binding(\.sendKeepaliveBeforeFirstToken))
            .disabled(!GatewayNetworkPresentation.heartbeatAvailable(network))
            .help(GatewayNetworkPresentation.heartbeatAvailable(network)
                  ? "Keep idle streams open while the model is still thinking."
                  : GatewayNetworkPresentation.heartbeatNeedsKeepaliveCaption)
        if !GatewayNetworkPresentation.heartbeatAvailable(network) {
            Text(GatewayNetworkPresentation.heartbeatNeedsKeepaliveCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        GatewayValueStepper(
            title: "Pre-first-byte bootstrap retries", value: network.streamBootstrapRetries,
            range: GatewayNetworkOptions.streamBootstrapRetriesRange,
            label: GatewayNetworkPresentation.bootstrapRetriesLabel
        ) { value in model.updateNetwork { $0.streamBootstrapRetries = value } }
    }

    @ViewBuilder
    private var compressionControls: some View {
        Toggle("Compress responses", isOn: binding(\.responseCompressionEnabled))
        if network.responseCompressionEnabled {
            GatewayPresetValuePicker(
                title: "Minimum response size",
                value: network.responseCompressionMinBytes,
                presets: GatewayNetworkPresentation.compressionMinBytesPresets,
                customLabel: GatewayPolicyFormat.bytesLabel,
                customPrompt: "0–1048576",
                unit: "bytes",
                resetToken: resetToken,
                parse: GatewayNetworkPresentation.parseCompressionMinBytes
            ) { value in model.updateNetwork { $0.responseCompressionMinBytes = value } }
            Text(GatewayNetworkPresentation.compressionMinBytesNonStreamingCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func applyProxy() {
        switch GatewayNetworkPresentation.validateProxyURL(proxyText) {
        case let .valid(normalized):
            proxyError = nil
            proxyText = normalized
            model.updateNetwork { $0.proxyURL = normalized }
        case let .invalid(message):
            proxyError = message
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<GatewayNetworkOptions, Value>) -> Binding<Value> {
        Binding(
            get: { model.configuration.network[keyPath: keyPath] },
            set: { value in model.updateNetwork { $0[keyPath: keyPath] = value } }
        )
    }
}
