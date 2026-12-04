import SwiftUI
import SwapKit

/// Every CLIProxyAPI `routing:` setting, saved live with a short debounce.
struct GatewayRoutingSection: View {
    @ObservedObject var model: GatewayViewModel
    @State private var pinnedModelText = ""
    @State private var pinnedModelError: String?
    @State private var resetToken = 0

    private var routing: GatewayRoutingOptions { model.configuration.routing }
    private var lockReason: String? {
        model.canEditRouting ? nil : (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
    }

    var body: some View {
        Group {
            Section {
                if let lockReason { GatewayPolicyLockBanner(reason: lockReason) }
                if let banner = EngineScopePresentation.banner(for: .gatewayRoutingPolicy, engine: model.configuration.engine) {
                    EngineScopeBanner(copy: banner)
                }
                strategyPicker
            } header: {
                Text("Strategy")
            } footer: {
                Text(GatewayRoutingPresentation.summary(routing))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Session Affinity") { affinityControls }
            Section("Prefix Matching") {
                Toggle("Require explicit model prefix on prefixed accounts", isOn: binding(\.forceModelPrefix))
                    .help("Accounts with a model prefix only serve requests that name that prefix.")
            }
            Section("Retries") { retryControls }
            Section("Cooldown") { cooldownControls }
            GatewayPolicyFooter(
                restoreTitle: "Restore Defaults",
                restoreDisabled: GatewayRoutingPresentation.isDefault(routing),
                status: model.routingSaveStatus,
                editable: model.canEditRouting,
                gatewayEnabled: model.configuration.embeddedGatewayEnabled
            ) {
                pinnedModelText = ""
                pinnedModelError = nil
                resetToken += 1
                model.restoreDefaultRouting()
            }
        }
        .disabled(!model.canEditRouting)
    }

    private var strategyPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(GatewayRoutingStrategy.allCases, id: \.self) { strategy in
                StrategyOption(
                    title: GatewayRoutingPresentation.title(strategy),
                    helper: GatewayRoutingPresentation.helper(strategy),
                    isSelected: routing.strategy == strategy
                ) {
                    model.updateRouting { $0.strategy = strategy }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Routing strategy")
    }

    @ViewBuilder
    private var affinityControls: some View {
        Toggle("Keep conversations on one account", isOn: binding(\.sessionAffinity))
        if routing.sessionAffinity {
            Picker("Remember for", selection: binding(\.sessionAffinityTTL)) {
                ForEach(GatewaySessionAffinityTTL.allCases, id: \.self) { ttl in
                    Text(GatewayRoutingPresentation.title(ttl)).tag(ttl)
                }
            }
            Toggle("Subagents share their parent's account", isOn: binding(\.sessionAffinitySubagents))
            Picker("Move to another account when", selection: binding(\.sessionAffinityRebindOn)) {
                ForEach(GatewayAffinityRebindPolicy.allCases, id: \.self) { policy in
                    Text(GatewayRoutingPresentation.title(policy)).tag(policy)
                }
            }
            if routing.sessionAffinityRebindOn == .never {
                Text(routing.sessionAffinityRebindOnModels.isEmpty
                     ? "All models stay pinned to their account while rebinding is set to Never."
                     : "All models stay pinned while rebinding is Never (\(routing.sessionAffinityRebindOnModels.count) saved pinned model\(routing.sessionAffinityRebindOnModels.count == 1 ? "" : "s") kept if you re-enable rebinding).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                pinnedModelsEditor
            }
        }
    }

    @ViewBuilder
    private var pinnedModelsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Pinned models (never rebind)")
                Spacer()
                Text(GatewayRoutingPresentation.pinnedModelsCount(routing.sessionAffinityRebindOnModels.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text("Conversations on these models stay on their account even when it fails.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("Model ID", text: $pinnedModelText, prompt: Text("gpt-5-codex"))
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .accessibilityLabel("Model to pin")
                    .onSubmit(addPinnedModel)
                    .onChange(of: pinnedModelText) { _, _ in pinnedModelError = nil }
                Button("Add", action: addPinnedModel)
                    .disabled(pinnedModelText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Add pinned model")
            }
            if let pinnedModelError {
                TintedStatusLabel(pinnedModelError, systemImage: "exclamationmark.triangle.fill",
                                  tint: .red, emphasized: true)
            }
            ForEach(routing.sessionAffinityRebindOnModels, id: \.self) { pinned in
                HStack(spacing: 8) {
                    Image(systemName: "pin.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(pinned)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        model.updateRouting { $0.sessionAffinityRebindOnModels.removeAll { $0 == pinned } }
                    } label: {
                        Label("Remove", systemImage: "minus.circle")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Unpin \(pinned)")
                    .accessibilityLabel("Unpin \(pinned)")
                }
            }
        }
    }

    @ViewBuilder
    private var retryControls: some View {
        GatewayValueStepper(
            title: "Retry rounds", value: routing.requestRetry,
            range: GatewayRoutingOptions.requestRetryRange,
            label: GatewayRoutingPresentation.retryRoundsLabel
        ) { value in model.updateRouting { $0.requestRetry = value } }
        GatewayValueStepper(
            title: "Accounts tried per request", value: routing.maxRetryCredentials,
            range: GatewayRoutingOptions.maxRetryCredentialsRange,
            label: GatewayRoutingPresentation.maxRetryCredentialsLabel
        ) { value in model.updateRouting { $0.maxRetryCredentials = value } }
        GatewaySecondsStepper(
            title: "Max retry wait", value: routing.maxRetryInterval,
            range: GatewayRoutingOptions.maxRetryIntervalRange,
            step: GatewayRoutingPresentation.maxRetryIntervalStep,
            zeroTitle: "No wait"
        ) { value in model.updateRouting { $0.maxRetryInterval = value } }
        Text("Retries decide how the gateway recovers from 429s and failing credentials.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var cooldownControls: some View {
        Toggle("Cool down failing accounts", isOn: Binding(
            get: { !routing.disableCooling },
            set: { enabled in model.updateRouting { $0.disableCooling = !enabled } }
        ))
        if routing.disableCooling {
            Text("Account cooldowns are disabled. Persistence and transient cooldown settings apply when cooling is enabled.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Toggle("Persist cooldowns across restarts", isOn: binding(\.saveCooldownStatus))
            .disabled(routing.disableCooling)
        GatewayPresetValuePicker(
            title: "Transient error cooldown",
            value: routing.transientErrorCooldownSeconds,
            presets: GatewayRoutingPresentation.transientCooldownPresets,
            customLabel: GatewayRoutingPresentation.transientCooldownLabel,
            customPrompt: "1–3600",
            unit: "seconds",
            resetToken: resetToken,
            parse: GatewayRoutingPresentation.parseTransientCooldown
        ) { value in model.updateRouting { $0.transientErrorCooldownSeconds = value } }
        .disabled(routing.disableCooling)
        Text("How long an account rests after a transient upstream error.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func addPinnedModel() {
        switch GatewayRoutingPresentation.validatePinnedModel(
            pinnedModelText, existing: routing.sessionAffinityRebindOnModels
        ) {
        case let .valid(pinned):
            model.updateRouting { $0.sessionAffinityRebindOnModels.append(pinned) }
            pinnedModelText = ""
            pinnedModelError = nil
        case let .invalid(message):
            pinnedModelError = message
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<GatewayRoutingOptions, Value>) -> Binding<Value> {
        Binding(
            get: { model.configuration.routing[keyPath: keyPath] },
            set: { value in model.updateRouting { $0[keyPath: keyPath] = value } }
        )
    }
}

private struct StrategyOption: View {
    let title: String
    let helper: String
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).foregroundStyle(.primary)
                    Text(helper).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
