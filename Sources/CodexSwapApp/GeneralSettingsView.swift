import SwiftUI
import SwapKit

struct GeneralSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    @State private var legacyRotationExpanded = false

    private var engine: CodexRoutingEngine { gateway.configuration.engine }

    var body: some View {
        Form {
            SettingsSection(title: "Routing") {
                Toggle("Route Codex through CodexSwap", isOn: routingBinding)
                Text(routingDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if case let .needsRepair(reason) = model.snapshot.routingState {
                    TintedStatusLabel(reason, systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                      font: .callout, emphasized: true)
                    Button("Repair Routing…", action: model.actions.repairRouting)
                }
                LabeledContent("Engine") {
                    HStack(spacing: 8) {
                        Text(EngineScopePresentation.engineSummary(
                            engine: engine,
                            gatewayVersion: gateway.runtime.connection.version ?? gateway.upstreamVersion
                        ))
                        Button("Change…") {
                            gateway.requestedGatewayTab = .overview
                            model.requestedPane = .gateway
                        }
                            .controlSize(.small)
                            .accessibilityLabel("Change routing engine in Gateway settings")
                    }
                }
                if gateway.cutoverOperation != nil || gateway.cutoverSettingsLocked {
                    TintedStatusLabel(gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason,
                                      systemImage: "lock.fill", tint: .secondary)
                }
            }

            if engine == .gateway {
                SettingsSection(title: "Routing Policy") {
                    LabeledContent("Gateway policy") {
                        Text(GatewayRoutingPresentation.summary(gateway.configuration.routing))
                            .multilineTextAlignment(.trailing)
                    }
                    Button("Edit in Gateway…") {
                        gateway.requestedGatewayTab = .routing
                        model.requestedPane = .gateway
                    }
                    DisclosureGroup("Legacy rotation (inactive — used after rollback)", isExpanded: $legacyRotationExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            if let banner = EngineScopePresentation.banner(for: .legacyRotation, engine: engine) {
                                EngineScopeBanner(copy: banner)
                            }
                            legacyRotationControls
                        }
                        .padding(.top, 6)
                    }
                }
            } else {
                SettingsSection(title: "Account Rotation") {
                    legacyRotationControls
                }
            }

            SettingsSection(title: "Startup") {
                Toggle("Launch CodexSwap at Login", isOn: launchAtLoginBinding)
                Text("Independent from routing. Enable this only if you want the local proxy ready automatically after signing in to your Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            SettingsSection(title: "Privacy") {
                Toggle("Collect local metadata telemetry", isOn: telemetryBinding)
                Text("Optional, local-only metrics include bounded counts, timing, token totals, model/provider families, and retry outcomes. Prompts, responses, commands, paths, headers, OAuth data, and raw errors are never stored or uploaded. Request details are kept for 30 days; aggregates for 365 days and lifetime totals.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var legacyRotationControls: some View {
        Picker("Rotation order", selection: strategyBinding) {
            Text("Ranking (top rank first)").tag(RotationStrategy.priority)
            Text("Round-robin (spread evenly)").tag(RotationStrategy.roundRobin)
        }
        Text("Ranking acts as a sticky hold on the highest-ranked eligible account (#1 first), exhausting it completely before moving to the next rank. Double-click an account in the menu to pin a manual override. Round-robin spreads concurrent requests evenly across eligible accounts.")
            .font(.callout)
            .foregroundStyle(.secondary)
        Toggle("Prefer accounts draining from other users", isOn: smartSwitchBinding)
        Text("When enabled, CodexSwap polls every account each cycle and floats shared accounts whose quota is falling without your own traffic to the front of the rotation, ahead of their ranking position.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    private var routingBinding: Binding<Bool> {
        Binding(
            get: { model.settings.routeCodexAutomatically },
            set: { value in model.actions.setRouting(value) }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { model.settings.launchAtLogin },
            set: { value in model.actions.setLaunchAtLogin(value) }
        )
    }

    private var strategyBinding: Binding<RotationStrategy> {
        Binding(
            get: { model.settings.rotationStrategy },
            set: { model.actions.setStrategy($0) }
        )
    }

    private var smartSwitchBinding: Binding<Bool> {
        Binding(
            get: { model.settings.smartSwitchEnabled },
            set: { model.actions.setSmartSwitch($0) }
        )
    }

    private var telemetryBinding: Binding<Bool> {
        Binding(get: { model.settings.metadataTelemetryEnabled }, set: { model.actions.setMetadataTelemetry($0) })
    }

    private var routingDescription: String {
        switch model.snapshot.routingState {
        case .enabled: "Enabled for model requests only. Restart Codex after changing routing; your signed-in account still owns history and login."
        case .disabled: "Disabled. Codex is using its previous provider configuration."
        case .needsRepair: "The managed routing block changed outside CodexSwap and needs review."
        }
    }
}
