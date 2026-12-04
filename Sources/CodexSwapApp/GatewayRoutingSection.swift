import SwiftUI
import SwapKit

/// CLIProxyAPI routing policy, saved live with a short debounce.
struct GatewayRoutingSection: View {
    @ObservedObject var model: GatewayViewModel

    private var routing: GatewayRoutingOptions { model.configuration.routing }
    private var lockHelp: String? {
        model.canEditRouting ? nil : (model.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
    }

    var body: some View {
        Section {
            if let lockHelp {
                Label(lockHelp, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let banner = EngineScopePresentation.banner(for: .gatewayRoutingPolicy, engine: model.configuration.engine) {
                EngineScopeBanner(copy: banner)
            }
            strategyPicker
            affinityControls
            retryControls
            footer
        } header: {
            Text("Routing Policy (CLIProxyAPI)")
        }
        .disabled(!model.canEditRouting)
        .help(lockHelp ?? "Changes save automatically and restart the gateway with the new policy.")
    }

    private var strategyPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Strategy")
                .font(.callout.weight(.semibold))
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
        }
    }

    @ViewBuilder
    private var retryControls: some View {
        Stepper(value: binding(\.requestRetry), in: GatewayRoutingOptions.requestRetryRange) {
            LabeledContent("Retry rounds", value: GatewayRoutingPresentation.retryRoundsLabel(routing.requestRetry))
        }
        .accessibilityValue(GatewayRoutingPresentation.retryRoundsLabel(routing.requestRetry))
        Stepper(
            value: Binding(
                get: { routing.maxRetryInterval },
                set: { value in
                    model.updateRouting { $0.maxRetryInterval = GatewayRoutingPresentation.steppedRetryInterval(value) }
                }
            ),
            in: GatewayRoutingOptions.maxRetryIntervalRange,
            step: GatewayRoutingPresentation.maxRetryIntervalStep
        ) {
            LabeledContent("Max retry wait", value: GatewayRoutingPresentation.maxRetryWaitLabel(routing.maxRetryInterval))
        }
        .accessibilityValue(GatewayRoutingPresentation.maxRetryWaitLabel(routing.maxRetryInterval))
        Toggle("Cool down failing accounts", isOn: Binding(
            get: { !routing.disableCooling },
            set: { enabled in model.updateRouting { $0.disableCooling = !enabled } }
        ))
        Text("Retries and cooldown decide how the gateway recovers from 429s and failing credentials.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var footer: some View {
        HStack {
            Button("Restore Defaults", action: model.restoreDefaultRouting)
                .disabled(GatewayRoutingPresentation.isDefault(routing))
            Spacer()
            saveStatus
        }
    }

    @ViewBuilder
    private var saveStatus: some View {
        switch model.routingSaveStatus {
        case .idle:
            EmptyView()
        case .pending:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Saving…").font(.caption).foregroundStyle(.secondary)
            }
        case .applied:
            TintedStatusLabel("Applied", systemImage: "checkmark.circle.fill", tint: .green)
        case .savedPendingRestart:
            TintedStatusLabel(GatewayRoutingSaveStatus.savedPendingRestart.message ?? "",
                              systemImage: "clock", tint: .secondary)
        case let .failed(message):
            TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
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
