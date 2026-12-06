import SwiftUI
import SwapKit

/// Every provider credential the embedded gateway serves, managed in place.
struct GatewayAccountsSection: View {
    @ObservedObject var gateway: GatewayViewModel
    let openGateway: () -> Void
    @State private var search = ""
    @State private var providerFilter: String?

    private var locked: Bool { !gateway.canEditRouting }
    private var reachable: Bool { gateway.snapshot.status == .reachable }
    private var accounts: [GatewayAccount] { reachable ? gateway.snapshot.accounts : [] }
    private var availableProviders: [String] { GatewayAccountListPresentation.providers(in: accounts) }
    private var effectiveProviderFilter: String? {
        guard let providerFilter, availableProviders.contains(providerFilter) else { return nil }
        return providerFilter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Gateway Accounts")
                    .font(.headline)
                Spacer()
                if gateway.configuration.embeddedGatewayEnabled {
                    toolbar
                }
            }
            if !gateway.configuration.embeddedGatewayEnabled {
                EngineScopeBanner(copy: EngineScopePresentation.gatewayOffCallout(.accounts)) { _ in openGateway() }
            } else {
                content
            }
        }
        .onAppear {
            if let filter = providerFilter, !availableProviders.contains(filter) { providerFilter = nil }
        }
        .onChange(of: availableProviders) { _, providers in
            if let filter = providerFilter, !providers.contains(filter) { providerFilter = nil }
        }
        .onChange(of: gateway.accountActionFeedback) { _, feedback in
            if let feedback { AccessibilityNotification.Announcement(feedback.message).post() }
        }
    }

    @ViewBuilder
    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(GatewayOAuthProvider.builtIn, id: \.id) { provider in
                    Button(provider.name) { gateway.beginSignIn(provider: provider) }
                }
                if !gateway.snapshot.pluginOAuthProviders.isEmpty {
                    Divider()
                    ForEach(gateway.snapshot.pluginOAuthProviders, id: \.id) { provider in
                        Button(provider.name) { gateway.beginSignIn(provider: provider) }
                    }
                }
            } label: {
                Label("Add Account", systemImage: "plus")
            }
            .fixedSize()
            .disabled(locked || !reachable || gateway.signIn != nil)
            .help(locked ? (gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason)
                  : "Sign in to a provider through the embedded gateway.")
            Picker("Provider", selection: Binding(
                get: { effectiveProviderFilter },
                set: { providerFilter = $0 }
            )) {
                Text(GatewayAccountListPresentation.allProvidersTitle).tag(String?.none)
                ForEach(availableProviders, id: \.self) { provider in
                    Text(GatewayMenuPresentation.providerName(provider)).tag(Optional(provider))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Filter by provider")
            Button {
                gateway.refreshGatewayAccounts()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
            }
            .disabled(!reachable)
            .help("Refresh gateway accounts")
            .accessibilityLabel("Refresh gateway accounts")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let feedback = gateway.accountActionFeedback {
            GatewayAccountActionFeedbackBanner(feedback: feedback, dismiss: gateway.dismissAccountActionFeedback)
        }
        SearchField(text: $search, prompt: "Search gateway accounts")
        if locked {
            TintedStatusLabel(gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason,
                              systemImage: "lock.fill", tint: .secondary, font: .callout)
        }
        if gateway.accountOperationInFlight {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(gateway.accountOperationSummary ?? "Updating gateway account…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        if let signIn = gateway.signIn {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(signIn.title).font(.callout)
                Spacer()
                Button("Show", action: gateway.showGatewaySignIn)
                Button("Cancel", action: gateway.cancelGatewaySignIn)
                    .disabled(signIn.cancelling || signIn.finalizing)
            }
        }
        if !reachable {
            TintedStatusLabel(
                GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase),
                systemImage: gateway.runtime.phase == .starting ? "hourglass" : "exclamationmark.circle",
                tint: gateway.runtime.phase == .starting ? .secondary : .orange,
                font: .callout,
                emphasized: true
            )
        } else {
            let groups = GatewayAccountListPresentation.groups(accounts, provider: effectiveProviderFilter, search: search)
            if groups.isEmpty {
                if accounts.isEmpty {
                    ContentUnavailableView(
                        "No Gateway Accounts",
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text("Use Add Account to sign in to a provider.")
                    )
                } else if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                ForEach(groups) { group in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(group.accounts.enumerated()), id: \.element.id) { index, account in
                                if index > 0 { Divider().padding(.vertical, 6) }
                                GatewayAccountSettingsRow(account: account, peers: group.accounts, gateway: gateway)
                            }
                        }
                        .padding(.vertical, 2)
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(group.title).font(.callout.weight(.semibold))
                            Text(group.healthSummary).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

struct GatewayAccountSettingsRow: View {
    let account: GatewayAccount
    var peers: [GatewayAccount] = []
    @ObservedObject var gateway: GatewayViewModel
    @State private var removalConfirmationPresented = false

    private var displayIdentity: String {
        GatewayAccountListPresentation.disambiguatedIdentity(account, among: peers.isEmpty ? [account] : peers)
    }

    private var disabledReason: String? {
        GatewayAccountListPresentation.mutationDisabledReason(
            account, settingsLocked: !gateway.canEditRouting, lockReason: gateway.cutoverLockReason
        )
    }

    private var busy: Bool { gateway.accountOperationInFlight }

    var body: some View {
        let now = Date()
        let status = GatewayAccountListPresentation.rowStatus(account, now: now)
        let quota = GatewayMenuPresentation.quotaSummary(account, now: now)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: status.systemImage)
                .foregroundStyle(status.tone.color)
                .font(.body)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(displayIdentity)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(status.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if let message = account.statusMessage, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(message)
                }
                HStack(spacing: 8) {
                    Text(GatewayMenuPresentation.compactCounts(account))
                        .monospacedDigit()
                    if let percent = quota.percent {
                        ProgressView(value: min(100, max(0, percent)), total: 100)
                            .controlSize(.mini)
                            .frame(width: 70)
                            .accessibilityHidden(true)
                        Text("\(Int(percent.rounded()))% used")
                            .monospacedDigit()
                    }
                    Text(quota.freshness)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(GatewayAccountListPresentation.rowAccessibilityLabel(account: account, displayIdentity: displayIdentity, now: now))
            .help(GatewayMenuPresentation.accountHelp(account, now: now))
            Spacer(minLength: 8)
            if account.disabled != nil {
                Toggle("Enabled", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(disabledReason != nil || busy)
                    .help(disabledReason ?? (account.disabled == true ? "Enable this account" : "Disable this account"))
                    .accessibilityLabel("Use \(displayIdentity)")
            }
            GatewayPriorityWeightChip(account: account, displayIdentity: displayIdentity, gateway: gateway)
            Menu {
                Button("Refresh Credentials") { run(.refresh) }
                ForEach(GatewaySettingsAccountAction.allCases, id: \.self) { action in
                    Button {
                        gateway.perform(action, on: account)
                    } label: {
                        Label(action.title, systemImage: action.systemImage)
                    }
                    .disabled(action.unavailableReason(for: account) != nil)
                    .help(action.unavailableReason(for: account) ?? action.help)
                }
                Divider()
                Button("Remove Account…", role: .destructive) { removalConfirmationPresented = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(disabledReason != nil || busy)
            .help(disabledReason ?? "More actions")
            .accessibilityLabel("More actions for \(displayIdentity)")
        }
        .confirmationDialog(
            "Remove \(GatewayMenuPresentation.providerName(account.provider)) · \(displayIdentity)?",
            isPresented: $removalConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Remove Account", role: .destructive) {
                gateway.perform(GatewayMenuAccountCommand(action: .remove, account: account), confirmRemoval: { _ in true })
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The embedded gateway deletes this credential. Sign in again to restore it.")
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { account.disabled != true },
            set: { enabled in run(.setDisabled(!enabled)) }
        )
    }

    private func run(_ action: GatewayMenuAccountAction) {
        gateway.perform(GatewayMenuAccountCommand(action: action, account: account))
    }
}

/// Dismissible one-line result of the last Settings account action.
struct GatewayAccountActionFeedbackBanner: View {
    let feedback: GatewayAccountActionFeedback
    let dismiss: () -> Void

    private var style: (systemImage: String, tint: Color) {
        switch feedback.tone {
        case .success: ("checkmark.circle.fill", .green)
        case .warning: ("exclamationmark.circle.fill", .orange)
        case .failure: ("exclamationmark.triangle.fill", .red)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TintedStatusLabel(feedback.message, systemImage: style.systemImage, tint: style.tint,
                              font: .callout, emphasized: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss account action result")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(style.tint.opacity(0.10)))
        .accessibilityElement(children: .contain)
    }
}

/// Compact priority/weight badge that opens an inline editor.
struct GatewayPriorityWeightChip: View {
    let account: GatewayAccount
    var displayIdentity: String? = nil
    @ObservedObject var gateway: GatewayViewModel
    @State private var editorPresented = false

    private var disabledReason: String? {
        GatewayAccountListPresentation.mutationDisabledReason(
            account, settingsLocked: !gateway.canEditRouting, lockReason: gateway.cutoverLockReason
        )
    }

    private var resolvedDisplayIdentity: String {
        if let displayIdentity, !displayIdentity.isEmpty {
            return displayIdentity
        }
        let base = GatewayAccountListPresentation.identity(account)
        if let plan = account.workspacePlanLabel, !plan.isEmpty {
            return "\(base) · \(plan)"
        }
        return base
    }

    var body: some View {
        Button {
            editorPresented = true
        } label: {
            Text(GatewayAccountListPresentation.priorityWeightChip(account))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .disabled(disabledReason != nil || gateway.accountOperationInFlight)
        .help(disabledReason ?? "Edit priority and weight")
        .accessibilityLabel(GatewayAccountListPresentation.priorityWeightAccessibilityLabel(account))
        .popover(isPresented: $editorPresented, arrowEdge: .bottom) {
            GatewayPriorityWeightEditor(
                account: account,
                displayIdentity: resolvedDisplayIdentity,
                gateway: gateway,
                isPresented: $editorPresented
            )
        }
    }
}

private struct GatewayPriorityWeightEditor: View {
    let account: GatewayAccount
    var displayIdentity: String? = nil
    @ObservedObject var gateway: GatewayViewModel
    @Binding var isPresented: Bool
    @State private var priorityText = ""
    @State private var weightText = ""
    @State private var errorMessage: String?
    @State private var saving = false

    private var priority: GatewayAccountFieldValidation { GatewayAccountListPresentation.parsePriority(priorityText) }
    private var weight: GatewayAccountFieldValidation { GatewayAccountListPresentation.parseWeight(weightText) }
    private var weightActive: Bool { GatewayRoutingPresentation.weightIsActive(gateway.configuration.routing.strategy) }
    private var fieldsDisabled: Bool { saving || !gateway.canEditRouting }
    private var headerTitle: String {
        if let displayIdentity, !displayIdentity.isEmpty {
            return displayIdentity
        }
        let base = GatewayAccountListPresentation.identity(account)
        if let plan = account.workspacePlanLabel, !plan.isEmpty {
            return "\(base) · \(plan)"
        }
        return base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(headerTitle)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            field("Priority", text: $priorityText, placeholder: "0")
                .disabled(fieldsDisabled)
            Text(GatewayRoutingPresentation.priorityHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let message = priority.message {
                TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
            field("Weight", text: $weightText, placeholder: "1")
                .disabled(fieldsDisabled)
            if !weightActive {
                Text(GatewayRoutingPresentation.weightInactiveCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = weight.message {
                TintedStatusLabel(message, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
            if !gateway.canEditRouting {
                TintedStatusLabel(gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason,
                                  systemImage: "lock.fill", tint: .secondary)
            }
            if let errorMessage {
                TintedStatusLabel(errorMessage, systemImage: "exclamationmark.triangle.fill", tint: .red, emphasized: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(priority.value == nil || weight.value == nil || fieldsDisabled)
            }
        }
        .padding(16)
        .frame(width: 300)
        .onAppear {
            priorityText = String(account.priority ?? 0)
            weightText = String(account.weight ?? 1)
        }
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        LabeledContent(title) {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 110)
                .accessibilityLabel(title)
        }
    }

    private func save() {
        guard let priority = priority.value, let weight = weight.value else { return }
        saving = true
        errorMessage = nil
        Task {
            let failure = await gateway.updateGatewayAccountRouting(account, priority: priority, weight: weight)
            saving = false
            if let failure {
                errorMessage = failure
            } else {
                isPresented = false
            }
        }
    }
}

extension GatewayAccountStatusTone {
    var color: Color {
        switch self {
        case .healthy: .green
        case .warning: .orange
        case .critical: .red
        case .inactive, .unknown: .secondary
        }
    }
}
