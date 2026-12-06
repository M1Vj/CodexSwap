import SwiftUI
import SwapKit

struct AccountsSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    @State private var rankingSheetPresented = false
    private var usesGateway: Bool { model.snapshot.routingEngine == .gateway }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Codex Accounts")
                    .font(.headline)
                Text(usesGateway
                    ? "Codex quota, drag-and-drop ranking, and resets per account. Weight and non-Codex providers are managed under Gateway Accounts below."
                    : "CodexBar manages account credentials when available. CodexSwap imports its roster automatically.")
                    .foregroundStyle(.secondary)

                if model.presentation.accounts.isEmpty {
                    ContentUnavailableView(
                        "No Accounts",
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text(usesGateway ? "Add a Codex account in Gateway Accounts below."
                            : "Add an account through CodexBar or use the standalone fallback.")
                    )
                    .padding(.top, 40)
                } else {
                    HStack {
                        Button {
                            rankingSheetPresented = true
                        } label: {
                            Label("Reorder Ranking…", systemImage: "arrow.up.arrow.down")
                        }
                        .disabled(rankingDisabledReason != nil)
                        .help(rankingDisabledReason ?? "Drag accounts to reorder routing priority")
                        .accessibilityLabel("Open the ranking reorder sheet")
                        Text("Top rank is picked first. You can also drag accounts directly in the menu bar.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(model.presentation.accounts) { account in
                        AccountCard(
                            account: account,
                            model: model,
                            gatewayAccount: usesGateway ? gatewayAccount(for: account) : nil,
                            gateway: gateway,
                            openRankingSheet: { rankingSheetPresented = true }
                        )
                    }
                    if !model.presentation.archivedAccounts.isEmpty {
                        Text("Archived Accounts")
                            .font(.headline)
                            .padding(.top, 8)
                        ForEach(model.presentation.archivedAccounts) { account in
                            GroupBox {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(account.email.isEmpty ? account.alias : account.email)
                                        Text("Archived · historical usage only")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Restore") { model.actions.restoreAccount(account.alias) }
                                }
                            }
                        }
                    }
                }

                if !usesGateway {
                    HStack {
                        Button("Add in CodexBar…", action: model.actions.openCodexBar)
                            .disabled(!model.codexBarInstalled)
                            .accessibilityLabel("Open CodexBar to add an account")
                        Button("Add Standalone…", action: model.actions.addStandaloneAccount)
                            .accessibilityLabel("Add a standalone Codex account")
                        Button("Rescan Accounts", action: model.actions.importAccounts)
                    }
                    .padding(.top, 4)
                }

                if !usesGateway && !model.codexBarInstalled {
                    Label("CodexBar is not installed. Standalone login remains available.", systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Divider()
                    .padding(.vertical, 4)

                GatewayAccountsSection(gateway: gateway) {
                    gateway.requestedGatewayTab = .overview
                    model.requestedPane = .gateway
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
        }
        .sheet(isPresented: $rankingSheetPresented) {
            RankingSheet(model: model)
        }
    }

    private var rankingDisabledReason: String? {
        guard model.presentation.accounts.count > 1 else {
            return "Add at least two accounts to reorder ranking."
        }
        guard usesGateway else { return nil }
        if !gateway.canEditRouting {
            return gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason
        }
        if gateway.snapshot.status != .reachable {
            return "Embedded gateway: \(GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase))"
        }
        if gateway.accountOperationInFlight {
            return gateway.accountOperationSummary ?? "Another account change is still running."
        }
        return nil
    }

    /// The gateway credential backing a Codex card, matched unambiguously by email + workspace identity.
    private func gatewayAccount(for row: AccountSettingsRow) -> GatewayAccount? {
        guard gateway.snapshot.status == .reachable else { return nil }
        return SettingsPresentation.matchGatewayAccount(for: row, in: gateway.snapshot.accounts)
    }
}

/// Drag-and-drop editor for the rotation ranking; saves one dense renumbering on apply.
private struct RankingSheet: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var order: [AccountSettingsRow] = []

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Rotation Ranking")
                    .font(.headline)
                Text("Drag accounts to reorder. Rank #1 is picked first when routing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)

            Divider()

            List {
                ForEach(Array(order.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.tertiary)
                            .help("Drag to reorder")
                        Text("#\(index + 1)")
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .frame(width: 34, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            let (displayAlias, plan) = MenuAccountPresentation.displayAliasAndPlanBadge(
                                alias: row.alias,
                                planType: row.planType
                            )
                            HStack(spacing: 6) {
                                Text(displayAlias)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                if let plan {
                                    Text(plan)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                                if model.snapshot.routingEngine == .gateway {
                                    Text("P\(row.priority)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if !row.email.isEmpty && row.email.caseInsensitiveCompare(row.alias) != .orderedSame {
                                Text(row.email)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if !row.usageWindows.isEmpty {
                                Text(row.usageWindows.map { "\($0.label) \($0.usedPercent)%" }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if row.isActive {
                            TintedStatusLabel("Active", systemImage: "checkmark.circle.fill", tint: .green,
                                              emphasized: true)
                        }
                        if !row.routingEnabled {
                            TintedStatusLabel("Paused", systemImage: "pause.circle.fill", tint: .orange)
                        }
                        HStack(spacing: 4) {
                            Button {
                                moveRow(at: index, delta: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            .help("Move \(row.alias) up")
                            .accessibilityLabel("Move \(row.alias) up")

                            Button {
                                moveRow(at: index, delta: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index >= order.count - 1)
                            .help("Move \(row.alias) down")
                            .accessibilityLabel("Move \(row.alias) down")
                        }
                    }
                    .padding(.vertical, 2)
                    .modifier(RankingRowMoveAccessibilityModifier(
                        canMoveUp: index > 0,
                        canMoveDown: index < order.count - 1,
                        onMoveUp: { moveRow(at: index, delta: -1) },
                        onMoveDown: { moveRow(at: index, delta: 1) }
                    ))
                }
                .onMove { source, destination in
                    order.move(fromOffsets: source, toOffset: destination)
                }
            }
            .listStyle(.inset)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply Ranking") {
                    model.actions.applyRanking(order.map(\.alias))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 500)
        .onAppear { order = model.presentation.accounts }
    }

    private func moveRow(at index: Int, delta: Int) {
        let target = index + delta
        guard order.indices.contains(index), order.indices.contains(target) else { return }
        let moved = order.remove(at: index)
        order.insert(moved, at: target)
    }
}

private struct RankingRowMoveAccessibilityModifier: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        switch (canMoveUp, canMoveDown) {
        case (true, true):
            content
                .accessibilityAction(named: "Move up", onMoveUp)
                .accessibilityAction(named: "Move down", onMoveDown)
        case (true, false):
            content
                .accessibilityAction(named: "Move up", onMoveUp)
        case (false, true):
            content
                .accessibilityAction(named: "Move down", onMoveDown)
        case (false, false):
            content
        }
    }
}

/// One account as a self-contained card: identity header, usage meters, then controls.
private struct AccountCard: View {
    let account: AccountSettingsRow
    @ObservedObject var model: SettingsViewModel
    let gatewayAccount: GatewayAccount?
    @ObservedObject var gateway: GatewayViewModel
    let openRankingSheet: () -> Void
    @State private var resetConfirmationPresented = false
    @State private var archiveConfirmationPresented = false
    @State private var usageLimitsExpanded = false
    @State private var usageLimitsEnabledDraft = false
    @State private var fiveHourCapDraft = ""
    @State private var weeklyCapDraft = ""
    @State private var fiveHourValidationError: String?
    @State private var weeklyValidationError: String?
    private var usesGateway: Bool { model.snapshot.routingEngine == .gateway }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                header
                usageSection
                if !usesGateway { usageLimitsSection }
                statusLine
                Divider()
                controls
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            resetConfirmationTitle,
            isPresented: $resetConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Use Reset for \(account.alias)", role: .destructive) {
                model.actions.useResetCredit(account.alias, earliestExpiry)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This is a manual reset. Automatic-reset protection does not block it.")
        }
        .confirmationDialog(
            "Archive \(account.alias)?",
            isPresented: $archiveConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Archive Account", role: .destructive) {
                model.actions.archiveAccount(account.alias)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The account will leave routing and ranking, while its CodexBar management, OAuth credentials, and historical usage remain available.")
        }
        .onAppear(perform: syncUsageLimitDrafts)
        .onChange(of: account.usageLimitSettings) { _, _ in
            syncUsageLimitDrafts()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: account.isActive ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(account.isActive ? Color.green : Color.secondary.opacity(0.5))
                .font(.title3)
                .accessibilityLabel(account.isActive ? "Active account" : "Inactive account")
            VStack(alignment: .leading, spacing: 2) {
                Text(account.email.isEmpty ? account.alias : account.email)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            StatusChip(
                text: usesGateway ? "Gateway" : account.ownership == .codexBarManaged
                    ? "CodexBar"
                    : (account.canRemoveStandalone ? "Standalone" : "External / Unknown"),
                tint: .secondary
            )
            if let planLabel = GatewayAccount.formatPlanLabel(account.planType) {
                StatusChip(text: planLabel, tint: .secondary)
            }
            if let gatewayAccount {
                let gatewayDisplayIdentity = GatewayAccountListPresentation.disambiguatedIdentity(
                    gatewayAccount,
                    among: gateway.snapshot.accounts
                )
                GatewayPriorityWeightChip(
                    account: gatewayAccount,
                    displayIdentity: gatewayDisplayIdentity,
                    gateway: gateway
                )
            }
            if account.isDraining {
                StatusChip(text: "Draining by others", tint: .orange)
            }
            if account.needsLogin {
                StatusChip(text: "Needs sign-in", tint: .red)
            }
            if account.isActive {
                StatusChip(text: "Active", tint: .green)
            }
        }
    }

    private var subtitle: String {
        var parts = [account.alias]
        if account.rank > 0 { parts.append("Rank #\(account.rank) of \(account.rankCount)") }
        return parts.joined(separator: " · ")
    }

    // MARK: Usage meters

    @ViewBuilder
    private var usageSection: some View {
        if account.usageWindows.isEmpty {
            Text("No quota readings yet — waiting for the next poll.")
                .font(.callout)
                .foregroundStyle(.tertiary)
        } else {
            HStack(alignment: .top, spacing: 18) {
                ForEach(account.usageWindows, id: \.label) { window in
                    UsageBar(
                        label: window.label,
                        usedPercent: window.usedPercent,
                        tier: UsageAnalytics.healthTier(usedPercent: window.usedPercent),
                        caption: resetCaption(window)
                    )
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func resetCaption(_ window: UsageWindow) -> String? {
        UsageResetPresentation().appCaption(for: window)
    }

    // MARK: Usage limits

    private var usageLimitsSection: some View {
        DisclosureGroup(isExpanded: $usageLimitsExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Enable usage limits", isOn: usageLimitsEnabledBinding)
                    .toggleStyle(.checkbox)
                    .accessibilityHint("When enabled, this account is paused when either configured cap is reached.")

                usageLimitEditor(
                    window: .fiveHour,
                    draft: $fiveHourCapDraft,
                    validationError: fiveHourValidationError
                )
                usageLimitEditor(
                    window: .weekly,
                    draft: $weeklyCapDraft,
                    validationError: weeklyValidationError
                )

                if account.isPausedByUsageLimit {
                    TintedStatusLabel(usageLimitPauseDescription, systemImage: "pause.circle.fill", tint: .orange,
                                      emphasized: true)
                        .accessibilityLabel(usageLimitPauseDescription)
                } else if account.usageLimitSettings.enabled {
                    Label("Usage caps active", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Caps are saved per account and do not affect routing while disabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Label("Usage limits", systemImage: "gauge.with.dots.needle.67percent")
                    .font(.callout.weight(.medium))
                if account.isPausedByUsageLimit {
                    TintedStatusLabel("Paused by cap", systemImage: "pause.circle.fill", tint: .orange,
                                      font: .caption2.weight(.medium), emphasized: true)
                } else if account.usageLimitSettings.enabled {
                    Text("Enabled")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel("Usage limits")
    }

    private func usageLimitEditor(
        window: AccountUsageLimitWindow,
        draft: Binding<String>,
        validationError: String?
    ) -> some View {
        let current = account.usageWindow(for: window)
        let cap = AccountUsageLimitPresentation.cap(for: window, settings: account.usageLimitSettings)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(AccountUsageLimitPresentation.label(for: window))
                    .font(.callout)
                Spacer(minLength: 8)
                TextField("1–100", text: draft)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 66)
                    .accessibilityLabel("\(AccountUsageLimitPresentation.label(for: window)) cap percentage")
                    .accessibilityValue(draft.wrappedValue)
                    .onSubmit { commitUsageLimitDrafts() }
                    .onChange(of: draft.wrappedValue) { _, value in
                        setValidationError(for: window, value: value)
                    }
                Text("%")
                    .foregroundStyle(.secondary)
                Stepper(
                    "Adjust \(AccountUsageLimitPresentation.label(for: window)) cap",
                    value: stepperBinding(for: window),
                    in: AccountUsageLimitPresentation.allowedPercentRange
                )
                .labelsHidden()
                .controlSize(.small)
            }

            let currentText = current.map { "\($0.usedPercent)%" } ?? "—"
            HStack(spacing: 8) {
                Text("Current \(currentText)")
                Text("Cap \(cap)%")
                Text(resetDescription(for: current))
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let validationError {
                TintedStatusLabel(validationError, systemImage: "exclamationmark.triangle", tint: .red, emphasized: true)
                    .accessibilityLabel(validationError)
            }
        }
    }

    private var usageLimitsEnabledBinding: Binding<Bool> {
        Binding(
            get: { usageLimitsEnabledDraft },
            set: { enabled in
                usageLimitsEnabledDraft = enabled
                commitUsageLimitDrafts()
            }
        )
    }

    private func stepperBinding(for window: AccountUsageLimitWindow) -> Binding<Int> {
        Binding(
            get: {
                let draft = draftValue(for: window)
                return AccountUsageLimitPresentation.validatedPercent(from: draft)
                    ?? AccountUsageLimitPresentation.cap(for: window, settings: account.usageLimitSettings)
            },
            set: { value in
                setDraftValue("\(value)", for: window)
                setValidationError(for: window, value: "\(value)")
                commitUsageLimitDrafts()
            }
        )
    }

    private func syncUsageLimitDrafts() {
        usageLimitsEnabledDraft = account.usageLimitSettings.enabled
        fiveHourCapDraft = "\(account.usageLimitSettings.fiveHourPercent)"
        weeklyCapDraft = "\(account.usageLimitSettings.weeklyPercent)"
        fiveHourValidationError = nil
        weeklyValidationError = nil
    }

    private func commitUsageLimitDrafts() {
        let fiveHourError = AccountUsageLimitPresentation.validationError(for: fiveHourCapDraft)
        let weeklyError = AccountUsageLimitPresentation.validationError(for: weeklyCapDraft)
        fiveHourValidationError = fiveHourError
        weeklyValidationError = weeklyError
        guard let fiveHour = AccountUsageLimitPresentation.validatedPercent(from: fiveHourCapDraft),
              let weekly = AccountUsageLimitPresentation.validatedPercent(from: weeklyCapDraft) else {
            return
        }
        model.setUsageLimitSettings(
            account.alias,
            settings: AccountUsageLimitSettings(
                enabled: usageLimitsEnabledDraft,
                fiveHourPercent: fiveHour,
                weeklyPercent: weekly
            )
        )
    }

    private func draftValue(for window: AccountUsageLimitWindow) -> String {
        switch window {
        case .fiveHour: fiveHourCapDraft
        case .weekly: weeklyCapDraft
        }
    }

    private func setDraftValue(_ value: String, for window: AccountUsageLimitWindow) {
        switch window {
        case .fiveHour: fiveHourCapDraft = value
        case .weekly: weeklyCapDraft = value
        }
    }

    private func setValidationError(for window: AccountUsageLimitWindow, value: String) {
        switch window {
        case .fiveHour: fiveHourValidationError = AccountUsageLimitPresentation.validationError(for: value)
        case .weekly: weeklyValidationError = AccountUsageLimitPresentation.validationError(for: value)
        }
    }

    private func resetDescription(for window: UsageWindow?) -> String {
        guard let resetAt = window?.resetAt else { return "Reset unknown" }
        return "Reset \(resetAt.formatted(date: .abbreviated, time: .shortened))"
    }

    private var usageLimitPauseDescription: String {
        let windows = AccountUsageLimitWindow.allCases
            .filter { account.usageLimitReachedWindows.contains($0) }
            .map(AccountUsageLimitPresentation.label)
            .joined(separator: " and ")
        return windows.isEmpty ? "Paused by usage cap" : "Paused by usage cap (\(windows))"
    }

    // MARK: Status line

    private var statusLine: some View {
        HStack(spacing: 14) {
            Label {
                Text(resetCreditDescription)
                    .foregroundStyle(resetCreditColor)
            } icon: {
                Image(systemName: resetCreditIcon)
                    .foregroundStyle(resetCreditIconColor)
            }
            .font(.caption)
            if account.isPausedByUsageLimit {
                TintedStatusLabel(usageLimitPauseDescription, systemImage: "pause.circle", tint: .orange)
            }
            if account.isManuallyRoutingDisabled {
                TintedStatusLabel("Routing disabled manually — hidden from the menu rotation",
                                  systemImage: "pause.circle", tint: .orange)
            }
            Spacer()
            Toggle("Protect from Automatic Reset", isOn: resetProtectionBinding)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("Blocks automatic resets only. Manual Use Reset… still works after confirmation.")
        }
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 12) {
            rankControl
            Spacer()
            if !usesGateway { activationControl }
            routingControl
            Button("Use Reset…") { resetConfirmationPresented = true }
                .disabled(!resetAvailable)
                .accessibilityLabel("Use reset credit for \(account.alias)")
            if !usesGateway {
                Button("Archive…") { archiveConfirmationPresented = true }
                    .help("Remove this account from routing and ranking while keeping its credentials and usage")
                    .accessibilityLabel("Archive \(account.alias)")
                if account.ownership == .codexBarManaged {
                    Button("Manage", action: model.actions.openCodexBar)
                        .help("Remove or reauthenticate this account in CodexBar")
                        .accessibilityLabel("Manage \(account.alias) in CodexBar")
                } else if account.canRemoveStandalone {
                    Button("Remove", role: .destructive) { model.actions.removeAccount(account.alias) }
                        .accessibilityLabel("Remove \(account.alias)")
                }
            }
        }
    }

    private var rankControl: some View {
        HStack(spacing: 8) {
            Text("Rank #\(account.rank) of \(account.rankCount)")
                .font(.callout.monospacedDigit().weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .accessibilityLabel("Rank \(account.rank) of \(account.rankCount)")
            Button("Reorder…", action: openRankingSheet)
                .controlSize(.small)
                .disabled(account.rankCount <= 1 || isRoutingMutationDisabled)
                .help(isRoutingMutationDisabled ? (routingMutationDisabledReason ?? "Unavailable") : "Open the drag-and-drop ranking editor")
            }
    }

    @ViewBuilder
    private var activationControl: some View {
        if !AccountRoutingPresentation.canMakeActive(
            routingEnabled: account.routingEnabled,
            usageLimitReached: account.isPausedByUsageLimit
        ) {
            if account.isPausedByUsageLimit {
                TintedStatusLabel("Paused by usage cap", systemImage: "pause.circle.fill", tint: .orange,
                                  font: .callout, emphasized: true)
                    .help("This account reached a configured usage cap. Double-click it in the menu to pin a manual override.")
                    .accessibilityHint("Double-click this account in the menu to pin a manual override.")
            } else {
                EmptyView()
            }
        } else if !account.isActive {
            Button("Make Active") { model.actions.switchAccount(account.alias) }
                .accessibilityLabel("Make \(account.alias) active")
        } else {
            TintedStatusLabel("In use", systemImage: "checkmark", tint: .green, font: .callout, emphasized: true)
        }
    }

    private var routingMutationDisabledReason: String? {
        guard usesGateway else { return nil }
        if !gateway.canEditRouting {
            return gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason
        }
        if gateway.snapshot.status != .reachable {
            return "Embedded gateway: \(GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase))"
        }
        if gateway.accountOperationInFlight {
            return gateway.accountOperationSummary ?? "Another account change is still running."
        }
        return nil
    }

    private var isRoutingMutationDisabled: Bool {
        routingMutationDisabledReason != nil
    }

    @ViewBuilder
    private var routingControl: some View {
        if account.routingEnabled {
            Button(AccountRoutingPresentation.action(routingEnabled: true)) {
                model.actions.setAccountRouting(account.alias, false)
            }
            .disabled(isRoutingMutationDisabled)
            .help(routingMutationDisabledReason ?? "Hide from menu rotation and exclude from automatic switching")
            .accessibilityLabel("Disable routing for \(account.alias)")
        } else {
            Button(AccountRoutingPresentation.action(routingEnabled: false)) {
                model.actions.setAccountRouting(account.alias, true)
            }
            .disabled(isRoutingMutationDisabled)
            .help(routingMutationDisabledReason ?? "Return this account to menu rotation and automatic switching")
            .accessibilityLabel("Enable routing for \(account.alias)")
        }
    }

    // MARK: Helpers

    private var resetProtectionBinding: Binding<Bool> {
        Binding(
            get: { model.settings.autoResetProtectedAccounts.contains(account.alias) },
            set: { model.actions.setAutomaticResetProtection(account.alias, $0) }
        )
    }

    private var resetAvailable: Bool {
        if case .available(let count, _) = account.resetCreditStatus { return count > 0 }
        return false
    }

    private var earliestExpiry: Date? {
        if case .available(_, let expiry) = account.resetCreditStatus { return expiry }
        return nil
    }

    private var resetCreditDescription: String {
        switch account.resetCreditStatus {
        case .loading: "Checking reset credits…"
        case .noCredit: "No reset credit available"
        case let .available(count, expiry):
            expiry.map { "\(count) reset credit\(count == 1 ? "" : "s") · earliest expires \($0.formatted(date: .abbreviated, time: .shortened))" }
                ?? "\(count) reset credit\(count == 1 ? "" : "s") available"
        case .unavailable: "Reset-credit status unavailable"
        case .networkFailure: "Could not refresh reset credits — check your network"
        }
    }

    private var resetCreditIcon: String {
        switch account.resetCreditStatus {
        case .available(let count, _): count > 0 ? "bolt.badge.clock.fill" : "bolt.slash"
        case .networkFailure: "wifi.exclamationmark"
        default: "bolt"
        }
    }

    private var resetCreditColor: Color {
        switch account.resetCreditStatus {
        case .available(let count, _) where count > 0: .primary
        case .networkFailure: .primary
        default: .secondary
        }
    }

    private var resetCreditIconColor: Color {
        switch account.resetCreditStatus {
        case .available(let count, _) where count > 0: .primary
        case .networkFailure: .orange
        default: .secondary
        }
    }

    private var resetConfirmationTitle: String {
        if let expiry = earliestExpiry {
            return "Use the earliest-expiring reset credit for \(account.alias) (expires \(expiry.formatted(date: .abbreviated, time: .shortened)))?"
        }
        return "Use a reset credit for \(account.alias)?"
    }
}
