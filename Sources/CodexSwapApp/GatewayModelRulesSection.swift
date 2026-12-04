import SwiftUI
import SwapKit

/// CLIProxyAPI `oauth.model-alias` and `oauth.excluded-models` rules.
struct GatewayModelRulesSection: View {
    @ObservedObject var gateway: GatewayViewModel

    @State private var aliasChannel: GatewayOAuthChannel = .codex
    @State private var aliasName = ""
    @State private var aliasAlias = ""
    @State private var aliasDisplayName = ""
    @State private var aliasFork = false
    @State private var aliasForceMapping = false
    @State private var aliasError: String?

    @State private var exclusionChannel: GatewayOAuthChannel = .codex
    @State private var exclusionPattern = ""
    @State private var exclusionError: String?
    @State private var clearAllConfirmationPresented = false

    private var rules: GatewayModelRulesOptions { gateway.configuration.modelRules }
    private var lockReason: String? {
        gateway.canEditRouting ? nil : (gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
    }

    var body: some View {
        Group {
            Section {
                if let lockReason { GatewayPolicyLockBanner(reason: lockReason) }
                aliasForm
            } header: {
                Text("Model Aliases")
            } footer: {
                Text("Expose an upstream model under another name. Fork keeps the original model listed too.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section(GatewayModelRulesPresentation.countLabel(
                rules.aliases.count, singular: "Configured Alias", plural: "Configured Aliases"
            )) {
                if rules.aliases.isEmpty {
                    Text("No aliases yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(GatewayModelRulesPresentation.sortedAliases(rules.aliases)) { rule in
                        aliasRow(rule)
                    }
                }
            }
            Section {
                exclusionForm
            } header: {
                Text("Excluded Models")
            } footer: {
                Text("Hide models from a provider. Use * as a wildcard, e.g. claude-3-5-haiku-*.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section(GatewayModelRulesPresentation.countLabel(
                rules.excludedModels.count, singular: "Configured Exclusion", plural: "Configured Exclusions"
            )) {
                if rules.excludedModels.isEmpty {
                    Text("No exclusions yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(GatewayModelRulesPresentation.sortedExclusions(rules.excludedModels)) { rule in
                        exclusionRow(rule)
                    }
                }
            }
            GatewayPolicyFooter(
                restoreTitle: "Clear All Rules",
                restoreDisabled: GatewayModelRulesPresentation.isEmpty(rules),
                status: gateway.routingSaveStatus,
                editable: gateway.canEditRouting,
                gatewayEnabled: gateway.configuration.embeddedGatewayEnabled
            ) {
                clearAllConfirmationPresented = true
            }
        }
        .disabled(!gateway.canEditRouting)
        .confirmationDialog(
            "Clear all model aliases and exclusions?",
            isPresented: $clearAllConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Clear All Rules", role: .destructive) {
                gateway.clearModelRules()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All configured model aliases and excluded model patterns will be removed from the gateway.")
        }
    }

    @ViewBuilder
    private var aliasForm: some View {
        channelPicker("Provider", selection: $aliasChannel)
            .accessibilityLabel("Alias provider")
            .onChange(of: aliasChannel) { _, _ in aliasError = nil }
        LabeledContent("Upstream model") {
            TextField("Upstream model", text: $aliasName, prompt: Text("gpt-5-codex"))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .accessibilityLabel("Upstream model name")
                .onSubmit(addAlias)
        }
        LabeledContent("Client alias") {
            TextField("Client alias", text: $aliasAlias, prompt: Text("codex-fast"))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .accessibilityLabel("Client alias")
                .onSubmit(addAlias)
        }
        LabeledContent("Display name") {
            TextField("Display name", text: $aliasDisplayName, prompt: Text("Optional"))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Optional display name")
                .onSubmit(addAlias)
        }
        Toggle("Fork (keep original model)", isOn: $aliasFork)
        Toggle("Force response mapping", isOn: $aliasForceMapping)
        HStack {
            if let aliasError {
                TintedStatusLabel(aliasError, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
            Spacer()
            Button("Add Alias", action: addAlias)
                .disabled(aliasName.trimmingCharacters(in: .whitespaces).isEmpty
                          || aliasAlias.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onChange(of: [aliasName, aliasAlias, aliasDisplayName]) { _, _ in aliasError = nil }
    }

    @ViewBuilder
    private var exclusionForm: some View {
        channelPicker("Provider", selection: $exclusionChannel)
            .accessibilityLabel("Excluded model provider")
            .onChange(of: exclusionChannel) { _, _ in exclusionError = nil }
        LabeledContent("Model or pattern") {
            TextField("Model or pattern", text: $exclusionPattern, prompt: Text("gpt-5-codex-mini"))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .accessibilityLabel("Model ID or glob pattern to exclude")
                .onSubmit(addExclusion)
        }
        HStack {
            if let exclusionError {
                TintedStatusLabel(exclusionError, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
            Spacer()
            Button("Add Exclusion", action: addExclusion)
                .disabled(exclusionPattern.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onChange(of: exclusionPattern) { _, _ in exclusionError = nil }
    }

    private func channelPicker(_ title: String, selection: Binding<GatewayOAuthChannel>) -> some View {
        Picker(title, selection: selection) {
            ForEach(GatewayOAuthChannel.allCases) { channel in
                Text(GatewayModelRulesPresentation.title(channel)).tag(channel)
            }
        }
    }

    private func aliasRow(_ rule: GatewayModelAliasRule) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    RuleBadge(text: GatewayModelRulesPresentation.title(rule.channel))
                    Text(GatewayModelRulesPresentation.mapping(rule))
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                if rule.displayName != nil || rule.fork || rule.forceMapping {
                    HStack(spacing: 6) {
                        if let displayName = rule.displayName {
                            Text(displayName).font(.caption).foregroundStyle(.secondary)
                        }
                        if rule.fork { RuleBadge(text: "Fork") }
                        if rule.forceMapping { RuleBadge(text: "Force") }
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(GatewayModelRulesPresentation.aliasAccessibilityLabel(rule))
            Spacer(minLength: 8)
            removeButton(label: "Remove alias \(rule.alias)") {
                gateway.updateModelRules { $0.aliases.removeAll { $0.id == rule.id } }
            }
        }
    }

    private func exclusionRow(_ rule: GatewayExcludedModelRule) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                RuleBadge(text: GatewayModelRulesPresentation.title(rule.channel))
                Text(rule.pattern)
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            removeButton(label: "Remove exclusion \(rule.pattern) for \(GatewayModelRulesPresentation.title(rule.channel))") {
                gateway.updateModelRules { $0.excludedModels.removeAll { $0.id == rule.id } }
            }
        }
    }

    private func removeButton(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Remove", systemImage: "minus.circle").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }

    private func addAlias() {
        switch GatewayModelRulesPresentation.validateAlias(
            channel: aliasChannel, name: aliasName, alias: aliasAlias, displayName: aliasDisplayName,
            fork: aliasFork, forceMapping: aliasForceMapping, existing: rules.aliases
        ) {
        case let .valid(rule):
            gateway.updateModelRules { $0.aliases.append(rule) }
            aliasName = ""
            aliasAlias = ""
            aliasDisplayName = ""
            aliasFork = false
            aliasForceMapping = false
            aliasError = nil
        case let .invalid(message):
            aliasError = message
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func addExclusion() {
        switch GatewayModelRulesPresentation.validateExclusion(
            channel: exclusionChannel, pattern: exclusionPattern, existing: rules.excludedModels
        ) {
        case let .valid(rule):
            gateway.updateModelRules { $0.excludedModels.append(rule) }
            exclusionPattern = ""
            exclusionError = nil
        case let .invalid(message):
            exclusionError = message
            AccessibilityNotification.Announcement(message).post()
        }
    }
}

private struct RuleBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
    }
}
