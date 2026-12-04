import SwiftUI
import SwapKit

/// CLIProxyAPI `client:`, `upstream:`, `oauth.providers:` and `multimedia:` settings by provider.
struct GatewayProvidersSection: View {
    @ObservedObject var model: GatewayViewModel
    @State private var codexAdvancedExpanded = false
    @State private var claudeAdvancedExpanded = false
    @State private var codexResetToken = 0

    private var providers: GatewayProviderOptions { model.configuration.providers }
    private var lockReason: String? {
        model.canEditRouting ? nil : (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
    }

    var body: some View {
        Group {
            if let lockReason {
                Section { GatewayPolicyLockBanner(reason: lockReason) }
            }
            providerSection(.codex) { codexControls }
            providerSection(.claude) { claudeControls }
            providerSection(.antigravity) { antigravityControls }
            providerSection(.xaiDevin) {
                Toggle("Inject native x_search tool (xAI)", isOn: binding(\.xaiInjectXSearch))
                Toggle("Model-level quota cooling (Devin)", isOn: binding(\.devinModelLevelCooling))
            }
            providerSection(.multimedia) { multimediaControls }
            GatewayPolicyFooter(
                restoreTitle: "Restore Defaults",
                restoreDisabled: GatewayProvidersPresentation.isDefault(providers),
                status: model.routingSaveStatus,
                editable: model.canEditRouting,
                gatewayEnabled: model.configuration.embeddedGatewayEnabled
            ) {
                codexResetToken += 1
                model.restoreDefaultProviders()
            }
        }
        .disabled(!model.canEditRouting)
    }

    private func providerSection<Content: View>(
        _ section: GatewayProviderSection, @ViewBuilder content: () -> Content
    ) -> some View {
        Section {
            content()
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text(section.title)
                Spacer()
                Button("Reset") {
                    if section == .codex { codexResetToken += 1 }
                    model.restoreDefaultProviders(section)
                }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(GatewayProvidersPresentation.isDefault(section, providers))
                    .help("Restore \(section.title) defaults")
                    .accessibilityLabel("Restore \(section.title) defaults")
            }
        } footer: {
            Text(GatewayProvidersPresentation.summary(section, providers))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var codexControls: some View {
        Toggle("Optimize for Multi-Agent v2", isOn: binding(\.codexOptimizeMultiAgentV2))
        Toggle("Advertise freeform apply_patch", isOn: binding(\.codexEnableApplyPatch))
        Toggle("Model-level quota cooling", isOn: binding(\.codexModelLevelCooling))
            .help("Cool down only the exhausted model instead of the whole account.")
        Toggle("Stream bootstrap buffering", isOn: binding(\.codexStreamBootstrapBuffering))
        if providers.codexStreamBootstrapBuffering {
            Picker("Bootstrap timeout", selection: binding(\.codexStreamBootstrapTimeout)) {
                ForEach(GatewayStreamBootstrapTimeout.allCases, id: \.self) { timeout in
                    Text(GatewayProvidersPresentation.title(timeout)).tag(timeout)
                }
            }
        }
        Toggle("Web search result cache", isOn: binding(\.codexWebSearchCacheEnabled))
        if providers.codexWebSearchCacheEnabled {
            Picker("Cache TTL", selection: binding(\.codexWebSearchCacheTTL)) {
                ForEach(GatewayWebSearchCacheTTL.allCases, id: \.self) { ttl in
                    Text(GatewayProvidersPresentation.title(ttl)).tag(ttl)
                }
            }
            GatewayValueStepper(
                title: "Max cached entries", value: providers.codexWebSearchCacheLimit,
                range: GatewayProviderOptions.codexWebSearchCacheLimitRange,
                step: GatewayProvidersPresentation.webSearchCacheLimitStep,
                label: GatewayProvidersPresentation.webSearchCacheLimitLabel
            ) { value in model.updateProviders { $0.codexWebSearchCacheLimit = value } }
        }
        DisclosureGroup("Advanced Codex Transport", isExpanded: $codexAdvancedExpanded) {
            Toggle("Zstd upstream request compression", isOn: binding(\.codexUpstreamRequestCompression))
            if providers.codexUpstreamRequestCompression {
                GatewayPresetValuePicker(
                    title: "Minimum body size",
                    value: providers.codexUpstreamRequestCompressionMinBytes,
                    presets: GatewayProvidersPresentation.compressionMinBytesPresets,
                    customLabel: GatewayPolicyFormat.bytesLabel,
                    customPrompt: "0–1048576",
                    unit: "bytes",
                    resetToken: codexResetToken,
                    parse: GatewayProvidersPresentation.parseCompressionMinBytes
                ) { value in model.updateProviders { $0.codexUpstreamRequestCompressionMinBytes = value } }
            }
            Toggle("WebSocket permessage-deflate compression", isOn: binding(\.codexWebsocketCompression))
            Toggle("Disable Codex header cloaking", isOn: binding(\.codexDisableCloaking))
            Toggle("Orphan delegation compatibility", isOn: binding(\.codexOrphanDelegationCompatibility))
            Toggle("Experimental WebSocket response steering", isOn: binding(\.codexResponseSteering))
        }
    }

    @ViewBuilder
    private var claudeControls: some View {
        Toggle("Model-level quota cooling", isOn: binding(\.claudeModelLevelCooling))
            .help("Cool down only the exhausted model instead of the whole account.")
        Toggle("Enable tool_search on Responses routes", isOn: binding(\.claudeToolSearch))
        Toggle("Server-side refusal fallback", isOn: binding(\.claudeServerSideFallback))
        Toggle("Show Codex commentary as visible text", isOn: binding(\.claudeShowCodexCommentary))
        GatewayValueStepper(
            title: "Session date pin", value: providers.claudeSessionDatePinDays,
            range: GatewayProviderOptions.claudeSessionDatePinDaysRange,
            label: GatewayProvidersPresentation.sessionDatePinLabel
        ) { value in model.updateProviders { $0.claudeSessionDatePinDays = value } }
        .disabled(!model.configuration.network.kvStoreDisabled)
        Text(GatewayProvidersPresentation.claudeSessionDatePinKVStoreCaption)
            .font(.caption)
            .foregroundStyle(.secondary)
        Toggle("Include org:create_api_key OAuth scope", isOn: binding(\.claudeOAuthIncludeCreateAPIKey))
        DisclosureGroup("Advanced Claude Cloaking", isExpanded: $claudeAdvancedExpanded) {
            Toggle("Disable Claude Code cloaking", isOn: binding(\.claudeDisableCloakMode))
            Toggle("Return original model IDs in model list", isOn: binding(\.claudeDisableCloakingModelList))
        }
    }

    @ViewBuilder
    private var antigravityControls: some View {
        Toggle("Use Antigravity credits as last resort", isOn: binding(\.antigravityCredits))
        Picker("Upstream endpoint mode", selection: binding(\.antigravityEndpointMode)) {
            ForEach(GatewayAntigravityEndpointMode.allCases, id: \.self) { mode in
                Text(GatewayProvidersPresentation.title(mode)).tag(mode)
            }
        }
        Text(GatewayProvidersPresentation.helper(providers.antigravityEndpointMode))
            .font(.caption)
            .foregroundStyle(.secondary)
        Toggle("HTTP connection pooling", isOn: binding(\.antigravityConnectionPoolEnabled))
        Toggle("Validate thinking-block signatures", isOn: binding(\.antigravitySignatureCacheEnabled))
        Toggle("Skip background refresh on TOS violation", isOn: binding(\.antigravitySkipRefreshOnTOSViolation))
        Picker("Pool pause after TOS violation", selection: binding(\.antigravityTOSPauseWindow)) {
            ForEach(GatewayTOSPauseWindow.allCases, id: \.self) { window in
                Text(GatewayProvidersPresentation.title(window)).tag(window)
            }
        }
    }

    @ViewBuilder
    private var multimediaControls: some View {
        Picker("Image generation", selection: binding(\.disableImageGeneration)) {
            ForEach(GatewayImageGenerationMode.allCases, id: \.self) { mode in
                Text(GatewayProvidersPresentation.title(mode)).tag(mode)
            }
        }
        Text(GatewayProvidersPresentation.helper(providers.disableImageGeneration))
            .font(.caption)
            .foregroundStyle(.secondary)
        Picker("Video auth cache TTL", selection: binding(\.videoResultAuthCacheTTL)) {
            ForEach(GatewayVideoCacheTTL.allCases, id: \.self) { ttl in
                Text(GatewayProvidersPresentation.title(ttl)).tag(ttl)
            }
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<GatewayProviderOptions, Value>) -> Binding<Value> {
        Binding(
            get: { model.configuration.providers[keyPath: keyPath] },
            set: { value in model.updateProviders { $0[keyPath: keyPath] = value } }
        )
    }
}
