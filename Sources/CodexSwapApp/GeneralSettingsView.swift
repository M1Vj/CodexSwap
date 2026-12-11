import SwiftUI
import SwapKit

struct GeneralSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel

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
                            gatewayVersion: gateway.runtime.connection.version ?? gateway.upstreamVersion
                        ))
                        Button("Gateway…") {
                            gateway.requestedGatewayTab = .overview
                            model.requestedPane = .gateway
                        }
                            .controlSize(.small)
                            .accessibilityLabel("Open Gateway settings")
                    }
                }
                if gateway.isGatewayEditLocked {
                    TintedStatusLabel(gateway.gatewayEditLockReason ?? GatewayEditLock.fallbackReason,
                                      systemImage: "lock.fill", tint: .secondary)
                }
            }

            SettingsSection(title: "Routing Policy") {
                LabeledContent("Gateway policy") {
                    Text(GatewayRoutingPresentation.summary(gateway.configuration.routing))
                        .multilineTextAlignment(.trailing)
                }
                Button("Edit in Gateway…") {
                    gateway.requestedGatewayTab = .routing
                    model.requestedPane = .gateway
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
