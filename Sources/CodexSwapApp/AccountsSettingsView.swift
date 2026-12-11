import SwiftUI
import SwapKit

struct AccountsSettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var gateway: GatewayViewModel
    @State private var rankingSheetPresented = false
    private static let codexProvider = "codex"
    private var usesGateway: Bool { model.snapshot.routingEngine == .gateway }
    private var gatewayEnabled: Bool { gateway.configuration.embeddedGatewayEnabled }
    private var gatewayReachable: Bool { gateway.snapshot.status == .reachable }
    private var gatewayAccounts: [GatewayAccount] { gatewayReachable ? gateway.snapshot.accounts : [] }

    private var tabProviders: [String] {
        GatewayAccountListPresentation.tabProviders(
            codexCount: model.presentation.accounts.count,
            gatewayAccounts: gatewayAccounts
        )
    }

    private var selectedProvider: String {
        let selected = model.selectedAccountsProvider.lowercased()
        return tabProviders.contains(selected) ? selected : Self.codexProvider
    }

    private var codexGroups: [AccountGroup] { model.groups(forProvider: Self.codexProvider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tabBar
                .padding(.horizontal, 4)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if gatewayEnabled {
                        GatewayAccountStatusStrip(gateway: gateway)
                    } else if selectedProvider == Self.codexProvider, usesGateway,
                              let feedback = gateway.accountActionFeedback {
                        GatewayAccountActionFeedbackBanner(feedback: feedback, dismiss: gateway.dismissAccountActionFeedback)
                    }
                    if selectedProvider == Self.codexProvider {
                        codexTab
                    } else {
                        GatewayAccountsSection(
                            gateway: gateway,
                            openGateway: openGatewaySettings,
                            lockedProvider: selectedProvider,
                            model: model
                        )
                        .id(selectedProvider)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .sheet(isPresented: $rankingSheetPresented) {
            RankingSheet(model: model)
        }
        .onAppear(perform: normalizeSelectedProvider)
        .onChange(of: tabProviders) { _, _ in normalizeSelectedProvider() }
    }

    // MARK: Tabs and toolbar

    private var tabBar: some View {
        HStack(alignment: .center, spacing: 12) {
            if tabProviders.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    Picker("Provider", selection: Binding(
                        get: { selectedProvider },
                        set: { model.selectedAccountsProvider = $0 }
                    )) {
                        ForEach(tabProviders, id: \.self) { provider in
                            Text(tabTitle(provider)).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Account provider")
                }
            } else {
                Text("Codex Accounts")
                    .font(.headline)
            }
            Spacer(minLength: 8)
            toolbar
        }
    }

    @ViewBuilder
    private var toolbar: some View {
        HStack(spacing: 8) {
            if selectedProvider == Self.codexProvider && !usesGateway {
                Menu {
                    Button("Add in CodexBar…", action: model.actions.openCodexBar)
                        .disabled(!model.codexBarInstalled)
                        .accessibilityLabel("Open CodexBar to add an account")
                    Button("Add Standalone…", action: model.actions.addStandaloneAccount)
                        .accessibilityLabel("Add a standalone Codex account")
                } label: {
                    Label("Add Codex Account", systemImage: "person.badge.plus")
                }
                .fixedSize()
                .help("Add a Codex account through CodexBar or the standalone fallback")
                Button(action: model.actions.importAccounts) {
                    Label("Rescan Accounts", systemImage: "arrow.triangle.2.circlepath")
                        .labelStyle(.iconOnly)
                }
                .help("Rescan Codex accounts")
                .accessibilityLabel("Rescan Codex accounts")
            }
            if gatewayEnabled {
                GatewayAddAccountMenu(gateway: gateway)
                GatewayRefreshAccountsButton(gateway: gateway)
            }
        }
    }

    private func tabTitle(_ provider: String) -> String {
        if provider == Self.codexProvider {
            return "Codex (\(model.presentation.accounts.count))"
        }
        let count = gatewayAccounts.filter { $0.provider.lowercased() == provider }.count
        return "\(GatewayMenuPresentation.providerName(provider)) (\(count))"
    }

    /// Falls back to Codex once a provider tab is really gone; a gateway that is only
    /// restarting keeps the user's tab so it reappears when accounts load again.
    private func normalizeSelectedProvider() {
        let selected = model.selectedAccountsProvider.lowercased()
        guard selected != Self.codexProvider, !tabProviders.contains(selected) else { return }
        guard !gatewayEnabled || gatewayReachable else { return }
        model.selectedAccountsProvider = Self.codexProvider
    }

    private func openGatewaySettings() {
        gateway.requestedGatewayTab = .overview
        model.requestedPane = .gateway
    }

    // MARK: Codex tab

    @ViewBuilder
    private var codexTab: some View {
        Text(usesGateway
            ? "Codex quota, ranking, and resets per account. Groups set routing priority from top to bottom."
            : "CodexBar manages account credentials when available. CodexSwap imports its roster automatically.")
            .foregroundStyle(.secondary)

        if model.presentation.accounts.isEmpty && unlinkedCodexGatewayAccounts.isEmpty {
            ContentUnavailableView(
                "No Accounts",
                systemImage: "person.crop.circle.badge.plus",
                description: Text(usesGateway ? "Use Add Account to sign in to Codex."
                    : "Add an account through CodexBar or use the standalone fallback.")
            )
            .padding(.top, 40)
        } else if !model.presentation.accounts.isEmpty {
            ProviderAccountGroupsBar(
                provider: Self.codexProvider,
                groups: codexGroups,
                memberOptions: codexMemberOptions,
                actions: model.actions,
                disabledReason: codexGroupDisabledReason
            )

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

            codexAccountList
        }

        if !unlinkedCodexGatewayAccounts.isEmpty {
            unlinkedCodexGatewaySection
        }

        if !model.presentation.archivedAccounts.isEmpty {
            archivedSection
        }

        if !usesGateway && !model.codexBarInstalled {
            Label("CodexBar is not installed. Standalone login remains available.", systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var codexAccountList: some View {
        let sections = AccountGroupSectionPresentation.sections(
            model.presentation.accounts, key: \.alias, groups: codexGroups
        )
        ForEach(sections, id: \.id) { section in
            VStack(alignment: .leading, spacing: 8) {
                if !codexGroups.isEmpty {
                    AccountGroupSectionHeader(
                        group: section.group,
                        rank: section.rank,
                        count: section.items.count,
                        isCollapsed: section.group?.isCollapsed == true,
                        toggleCollapsed: section.group.map { group in
                            { model.actions.setAccountGroupCollapsed(group.id, !group.isCollapsed) }
                        }
                    )
                }
                if section.group?.isCollapsed != true {
                    if section.items.isEmpty {
                        Text("No accounts yet. Use an account's Group menu to add it here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 22)
                    }
                    ForEach(section.items) { account in
                        accountCard(account)
                    }
                }
            }
        }
    }

    private func accountCard(_ account: AccountSettingsRow) -> some View {
        AccountCard(
            account: account,
            model: model,
            gatewayAccount: usesGateway ? gatewayAccount(for: account) : nil,
            gateway: gateway,
            openRankingSheet: { rankingSheetPresented = true },
            groupAssignment: AccountGroupAssignmentMenu(
                memberKey: account.alias,
                provider: Self.codexProvider,
                accountName: account.alias,
                groups: codexGroups,
                actions: model.actions,
                disabledReason: codexGroupDisabledReason
            ),
            groupRoutingBlockReason: AccountGroupSectionPresentation.groupRoutingBlockReason(
                for: account.alias, in: codexGroups
            ),
            priorityManagedByGroups: !codexGroups.isEmpty
        )
    }

    private var unlinkedCodexGatewaySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(usesGateway ? "Gateway-Only Codex Credentials" : "Gateway Codex Credentials")
                .font(.headline)
                .padding(.top, 8)
            Text(usesGateway
                 ? "Signed in to the embedded gateway but not linked to a Codex account above."
                 : "Manage Codex credentials signed in to the embedded gateway.")
                .font(.callout)
                .foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(unlinkedCodexGatewayAccounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { Divider().padding(.vertical, 6) }
                        GatewayAccountSettingsRow(account: account, peers: unlinkedCodexGatewayAccounts, gateway: gateway)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private var archivedSection: some View {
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

    private var codexMemberOptions: [AccountGroupMemberOption] {
        model.presentation.accounts.map { account in
            let detail = [account.email.isEmpty ? nil : account.alias, GatewayAccount.formatPlanLabel(account.planType)]
                .compactMap { $0 }
                .joined(separator: " · ")
            return AccountGroupMemberOption(
                key: account.alias,
                displayName: account.email.isEmpty ? account.alias : account.email,
                detail: detail.isEmpty ? nil : detail
            )
        }
    }

    /// Gateway credentials that the Codex cards do not manage under the current routing engine.
    private var unlinkedCodexGatewayAccounts: [GatewayAccount] {
        let codex = GatewayAccountListPresentation.sortedAccounts(
            gatewayAccounts.filter { $0.provider.lowercased() == Self.codexProvider },
            forProvider: Self.codexProvider
        )
        guard usesGateway, !codex.isEmpty else { return codex }
        let rows = model.presentation.accounts + model.presentation.archivedAccounts
        let linked = Set(rows.compactMap { SettingsPresentation.matchGatewayAccount(for: $0, in: codex)?.id })
        return codex.filter { !linked.contains($0.id) }
    }

    private var codexGroupDisabledReason: String? {
        if !gateway.canEditRouting {
            return gateway.cutoverLockReason ?? CutoverPresentation.switchingLockReason
        }
        guard usesGateway else { return nil }
        if gateway.snapshot.status != .reachable {
            return "Embedded gateway: \(GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase))"
        }
        if gateway.accountOperationInFlight {
            return gateway.accountOperationSummary ?? "Another account change is still running."
        }
        return nil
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
        guard gatewayReachable else { return nil }
        return SettingsPresentation.matchGatewayAccount(for: row, in: gateway.snapshot.accounts)
    }
}

/// Drag-and-drop editor for the rotation ranking; saves one dense renumbering on apply.
private struct RankingSheet: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var order: [AccountSettingsRow] = []
    @State private var groupedOrder: [(id: String, title: String, routingEnabled: Bool, rows: [AccountSettingsRow])] = []

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Rotation Ranking")
                    .font(.headline)
                Text("Drag accounts to reorder. Rank #1 is picked first when routing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !groupedOrder.isEmpty {
                    Text("Accounts reorder within their group. Reorder groups on the Codex tab to change group priority.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)

            Divider()

            List {
                if groupedOrder.isEmpty {
                    rankingRows(order) { source, destination in
                        order.move(fromOffsets: source, toOffset: destination)
                    }
                } else {
                    ForEach(Array(groupedOrder.enumerated()), id: \.element.id) { sectionIndex, section in
                        let rankOffset = groupedOrder[..<sectionIndex].reduce(0) { $0 + $1.rows.count }
                        Section {
                            rankingRows(section.rows, rankOffset: rankOffset) { source, destination in
                                groupedOrder[sectionIndex].rows.move(fromOffsets: source, toOffset: destination)
                            }
                        } header: {
                            Text(section.routingEnabled ? section.title : "\(section.title) · Routing Off")
                        }
                    }
                }
            }
            .listStyle(.inset)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply Ranking") {
                    let rankedRows = groupedOrder.isEmpty ? order : groupedOrder.flatMap(\.rows)
                    model.actions.applyRanking(rankedRows.map(\.alias))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 500)
        .onAppear(perform: loadOrder)
    }

    private func loadOrder() {
        let groups = model.groups(forProvider: "codex")
        let accounts = model.presentation.accounts
        if groups.isEmpty {
            order = accounts
            groupedOrder = []
        } else {
            groupedOrder = AccountGroupSectionPresentation.sections(accounts, key: \.alias, groups: groups).map { section in
                (
                    id: section.id,
                    title: section.group?.name ?? "Ungrouped",
                    routingEnabled: section.group?.routingEnabled ?? true,
                    rows: section.items
                )
            }
        }
    }

    private func rankingRows(
        _ rows: [AccountSettingsRow],
        rankOffset: Int = 0,
        move: @escaping (IndexSet, Int) -> Void
    ) -> some View {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            let canMoveUp = index > 0
            let canMoveDown = index < rows.count - 1
            // Move destinations are insertion offsets in the original list.
            let moveUp = { move(IndexSet(integer: index), index - 1) }
            let moveDown = { move(IndexSet(integer: index), index + 2) }

            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
                    .help("Drag to reorder")
                Text("#\(rankOffset + index + 1)")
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
                    Button(action: moveUp) {
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canMoveUp)
                    .help("Move \(row.alias) up")
                    .accessibilityLabel("Move \(row.alias) up")

                    Button(action: moveDown) {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canMoveDown)
                    .help("Move \(row.alias) down")
                    .accessibilityLabel("Move \(row.alias) down")
                }
            }
            .padding(.vertical, 2)
            .modifier(RankingRowMoveAccessibilityModifier(
                canMoveUp: canMoveUp,
                canMoveDown: canMoveDown,
                onMoveUp: moveUp,
                onMoveDown: moveDown
            ))
        }
        .onMove { source, destination in
            guard source.allSatisfy(rows.indices.contains), (0...rows.count).contains(destination) else { return }
            move(source, destination)
        }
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
    var groupAssignment: AccountGroupAssignmentMenu? = nil
    /// Set when the account's group has routing off; per-account routing is then locked.
    var groupRoutingBlockReason: String? = nil
    var priorityManagedByGroups = false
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
                    gateway: gateway,
                    priorityManagedByGroups: priorityManagedByGroups
                )
                if gatewayAccount.canManage {
                    GatewayAccountMaintenanceMenu(
                        account: gatewayAccount,
                        displayIdentity: gatewayDisplayIdentity,
                        gateway: gateway,
                        disabledReason: GatewayAccountListPresentation.mutationDisabledReason(
                            gatewayAccount, settingsLocked: !gateway.canEditRouting, lockReason: gateway.cutoverLockReason
                        )
                    )
                }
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
            if let groupRoutingBlockReason {
                TintedStatusLabel(groupRoutingBlockReason, systemImage: "pause.circle", tint: .orange)
            } else if account.isManuallyRoutingDisabled {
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
            if let groupAssignment { groupAssignment }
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
        let blockedReason = routingMutationDisabledReason ?? groupRoutingBlockReason
        if account.routingEnabled {
            Button(AccountRoutingPresentation.action(routingEnabled: true)) {
                model.actions.setAccountRouting(account.alias, false)
            }
            .disabled(blockedReason != nil)
            .help(blockedReason ?? "Hide from menu rotation and exclude from automatic switching")
            .accessibilityLabel("Disable routing for \(account.alias)")
        } else {
            Button(AccountRoutingPresentation.action(routingEnabled: false)) {
                model.actions.setAccountRouting(account.alias, true)
            }
            .disabled(blockedReason != nil)
            .help(blockedReason ?? "Return this account to menu rotation and automatic switching")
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
