import SwiftUI
import SwapKit

/// Live status of the shared debounced gateway policy save.
struct GatewayPolicySaveStatusView: View {
    let status: GatewayRoutingSaveStatus

    var body: some View {
        Group {
            switch status {
            case .idle:
                EmptyView()
            case .pending:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Saving…").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            case .applied:
                TintedStatusLabel("Applied", systemImage: "checkmark.circle.fill", tint: .green)
            case .savedPendingRestart:
                TintedStatusLabel(GatewayRoutingSaveStatus.savedPendingRestart.message ?? "",
                                  systemImage: "clock", tint: .secondary)
            case let .failed(message):
                TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
        }
        .onChange(of: status) { _, newStatus in
            if case let .failed(message) = newStatus {
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }
}

/// Explains why a policy editor is read-only.
struct GatewayPolicyLockBanner: View {
    let reason: String

    var body: some View {
        TintedStatusLabel(reason, systemImage: "lock.fill", tint: .secondary, font: .callout)
    }
}

/// Restore-defaults button plus the shared save status, used at the bottom of every policy tab.
struct GatewayPolicyFooter: View {
    let restoreTitle: String
    let restoreDisabled: Bool
    let status: GatewayRoutingSaveStatus
    let editable: Bool
    var gatewayEnabled = true
    let restore: () -> Void

    var body: some View {
        Section {
            HStack {
                Button(restoreTitle, action: restore)
                    .disabled(restoreDisabled || !editable)
                Spacer()
                GatewayPolicySaveStatusView(status: status)
            }
        } footer: {
            Text(gatewayEnabled
                 ? "Changes save automatically and restart the gateway with the new settings."
                 : "Changes save automatically and take effect the next time the gateway starts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Seconds stepper whose zero value reads as "Disabled" (or a custom title).
struct GatewaySecondsStepper: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    var step = GatewayPolicyFormat.secondsStep
    var zeroTitle = "Disabled"
    let commit: (Int) -> Void

    var body: some View {
        let label = GatewayPolicyFormat.secondsLabel(value, zero: zeroTitle)
        Stepper(
            value: Binding(
                get: { value },
                set: { commit(GatewayPolicyFormat.stepped($0, step: step, in: range)) }
            ),
            in: range,
            step: step
        ) {
            LabeledContent(title, value: label)
        }
        .accessibilityLabel(title)
        .accessibilityValue(label)
    }
}

/// Integer stepper with a formatted value label.
struct GatewayValueStepper: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    var step = 1
    let label: (Int) -> String
    let commit: (Int) -> Void

    var body: some View {
        Stepper(
            value: Binding(
                get: { value },
                set: { commit(GatewayPolicyFormat.stepped($0, step: step, in: range)) }
            ),
            in: range,
            step: step
        ) {
            LabeledContent(title, value: label(value))
        }
        .accessibilityLabel(title)
        .accessibilityValue(label(value))
    }
}

/// Menu of fixed presets plus "Custom…", which reveals a validated whole-number field.
struct GatewayPresetValuePicker: View {
    let title: String
    let value: Int
    let presets: [GatewayPreset]
    let customLabel: (Int) -> String
    let customPrompt: String
    let unit: String
    var resetToken: Int = 0
    let parse: (String) -> GatewayInputValidation<Int>
    let commit: (Int) -> Void

    @State private var customSelected = false
    @State private var customText = ""
    @State private var customError: String?

    private var matchesPreset: Bool { presets.contains { $0.value == value } }
    private var showsCustomField: Bool { customSelected || !matchesPreset }

    var body: some View {
        Picker(title, selection: selection) {
            ForEach(presets, id: \.self) { preset in
                Text(preset.title).tag(Optional(preset.value))
            }
            Divider()
            Text(matchesPreset || customSelected ? "Custom…" : "Custom (\(customLabel(value)))")
                .tag(Int?.none)
        }
        .pickerStyle(.menu)
        .onChange(of: value) { _, newValue in
            let matches = presets.contains { $0.value == newValue }
            customSelected = false
            customError = nil
            customText = matches ? "" : String(newValue)
        }
        .onChange(of: resetToken) { _, _ in
            customSelected = false
            customError = nil
            customText = matchesPreset ? "" : String(value)
        }
        if showsCustomField {
            HStack(spacing: 8) {
                TextField(customPrompt, text: $customText)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(maxWidth: 140)
                    .accessibilityLabel("Custom \(title.lowercased()) in \(unit)")
                    .onSubmit(applyCustom)
                    .onChange(of: customText) { _, _ in customError = nil }
                Text(unit).foregroundStyle(.secondary)
                Spacer()
                Button("Set", action: applyCustom)
                    .disabled(customText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Set custom \(title.lowercased())")
            }
            .onAppear { if customText.isEmpty { customText = matchesPreset ? "" : String(value) } }
            if let customError {
                TintedStatusLabel(customError, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
        }
    }

    private var selection: Binding<Int?> {
        Binding(
            get: { showsCustomField ? nil : value },
            set: { choice in
                customError = nil
                if let choice {
                    customSelected = false
                    customText = ""
                    commit(choice)
                } else {
                    customSelected = true
                    customText = matchesPreset ? "" : String(value)
                }
            }
        )
    }

    private func applyCustom() {
        switch parse(customText) {
        case let .valid(parsed):
            customError = nil
            customSelected = false
            customText = String(parsed)
            commit(parsed)
        case let .invalid(message):
            customError = message
            AccessibilityNotification.Announcement(message).post()
        }
    }
}
