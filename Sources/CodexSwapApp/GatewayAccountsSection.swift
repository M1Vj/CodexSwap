import SwiftUI
import SwapKit

/// Every provider credential the embedded gateway serves, managed in place.
///
/// With `lockedProvider` and `model`, the section renders one Settings → Accounts
/// provider tab: no provider filter or heading, accounts grouped by `AccountGroup`.
struct GatewayAccountsSection: View {
    @ObservedObject var gateway: GatewayViewModel
    let openGateway: () -> Void
    var lockedProvider: String? = nil
    var model: SettingsViewModel? = nil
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
        if let lockedProvider, let model {
            ProviderScopedGatewayAccounts(
                gateway: gateway,
                model: model,
                provider: GatewayMenuPresentation.normalizeProviderID(lockedProvider),
                openGateway: openGateway
            )
        } else {
            allProvidersBody
        }
    }

    private var allProvidersBody: some View {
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
                EngineScopeBanner(surface: .accounts, embeddedGatewayEnabled: gateway.configuration.embeddedGatewayEnabled, openGateway: openGateway)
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
    }

    @ViewBuilder
    private var toolbar: some View {
        HStack(spacing: 8) {
            GatewayAddAccountMenu(gateway: gateway)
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
            GatewayRefreshAccountsButton(gateway: gateway)
        }
    }

    @ViewBuilder
    private var content: some View {
        GatewayAccountStatusStrip(gateway: gateway)
        SearchField(text: $search, prompt: "Search gateway accounts")
        if !reachable {
            GatewayUnreachableLabel(gateway: gateway)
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

/// One provider tab's gateway accounts, sectioned by account group in priority order.
private struct ProviderScopedGatewayAccounts: View {
    @ObservedObject var gateway: GatewayViewModel
    @ObservedObject var model: SettingsViewModel
    let provider: String
    let openGateway: () -> Void
    @State private var search = ""

    private var reachable: Bool { gateway.snapshot.status == .reachable }
    private var providerName: String { GatewayMenuPresentation.providerName(provider) }
    private var providerAccounts: [GatewayAccount] {
        guard reachable else { return [] }
        return GatewayAccountListPresentation.sortedAccounts(
            GatewayAccountListPresentation.accounts(gateway.snapshot.accounts, forProvider: provider),
            forProvider: provider
        )
    }
    private var groups: [AccountGroup] { model.groups(forProvider: provider) }
    private var searching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var groupMutationDisabledReason: String? {
        if !gateway.canEditRouting {
            return gateway.gatewayEditLockReason ?? GatewayEditLock.fallbackReason
        }
        if !reachable {
            return "Embedded gateway: \(GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase))"
        }
        if gateway.accountOperationInFlight {
            return gateway.accountOperationSummary ?? "Another account change is still running."
        }
        return nil
    }

    private var rankingDisabledReason: String? {
        if let groupMutationDisabledReason { return groupMutationDisabledReason }
        if gateway.accountOperationInFlight {
            return gateway.accountOperationSummary ?? "Another account change is still running."
        }
        if searching { return "Clear the search to reorder accounts." }
        return nil
    }

    private var memberOptions: [AccountGroupMemberOption] {
        providerAccounts.filter(\.canManage).map { account in
            AccountGroupMemberOption(
                key: account.stableGroupKey,
                displayName: GatewayAccountListPresentation.disambiguatedIdentity(account, among: providerAccounts),
                detail: GatewayAccountListPresentation.planBadge(account)
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !gateway.configuration.embeddedGatewayEnabled {
                EngineScopeBanner(surface: .accounts, embeddedGatewayEnabled: gateway.configuration.embeddedGatewayEnabled, openGateway: openGateway)
            } else {
                ProviderAccountGroupsBar(
                    provider: provider,
                    groups: groups,
                    memberOptions: memberOptions,
                    actions: model.actions,
                    disabledReason: groupMutationDisabledReason
                )
                if !providerAccounts.isEmpty {
                    SearchField(text: $search, prompt: "Search \(providerName) accounts")
                }
                if !reachable {
                    GatewayUnreachableLabel(gateway: gateway)
                } else if providerAccounts.isEmpty {
                    ContentUnavailableView(
                        "No \(providerName) Accounts",
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text("Use Add Account to sign in to \(providerName).")
                    )
                } else {
                    sectionsView
                }
            }
        }
    }

    @ViewBuilder
    private var sectionsView: some View {
        let full = AccountGroupSectionPresentation.gatewaySections(providerAccounts, groups: groups)
        let visible = searching ? AccountGroupSectionPresentation.gatewaySections(
            providerAccounts.filter { GatewayAccountListPresentation.matches($0, search: search) },
            groups: groups,
            dropEmptyGroups: true
        ) : full
        if searching && visible.sections.isEmpty && visible.unmanaged.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ForEach(visible.sections, id: \.id) { section in
                sectionView(section, fullSections: full.sections)
            }
            if !visible.unmanaged.isEmpty {
                unmanagedSection(visible.unmanaged)
            }
        }
    }

    private func unmanagedSection(_ accounts: [GatewayAccount]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 { Divider().padding(.vertical, 6) }
                    GatewayAccountSettingsRow(account: account, peers: providerAccounts, gateway: gateway)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        } label: {
            Text("Managed Outside CodexSwap")
                .font(.callout.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func sectionView(
        _ section: AccountGroupSection<GatewayAccount>,
        fullSections: [AccountGroupSection<GatewayAccount>]
    ) -> some View {
        let expanded = section.group?.isCollapsed != true || searching
        return VStack(alignment: .leading, spacing: 6) {
            if groups.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(providerName).font(.callout.weight(.semibold))
                    Text(GatewayAccountListPresentation.healthSummary(section.items))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else {
                AccountGroupSectionHeader(
                    group: section.group,
                    rank: section.rank,
                    count: fullSections.first { $0.id == section.id }?.items.count ?? section.items.count,
                    isCollapsed: !expanded,
                    toggleCollapsed: section.group.map { group in
                        { model.actions.setAccountGroupCollapsed(group.id, !group.isCollapsed) }
                    }
                )
            }
            if expanded {
                GroupBox {
                    VStack(alignment: .leading, spacing: 0) {
                        if section.items.isEmpty {
                            Text("No accounts yet. Use an account's Group menu to add it here.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        }
                        ForEach(Array(section.items.enumerated()), id: \.element.id) { index, account in
                            if index > 0 { Divider().padding(.vertical, 6) }
                            row(account, fullSections: fullSections)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func row(_ account: GatewayAccount, fullSections: [AccountGroupSection<GatewayAccount>]) -> some View {
        let key = account.stableGroupKey
        return GatewayAccountSettingsRow(
            account: account,
            peers: providerAccounts,
            gateway: gateway,
            groupAssignment: AccountGroupAssignmentMenu(
                memberKey: key,
                provider: provider,
                accountName: GatewayAccountListPresentation.disambiguatedIdentity(account, among: providerAccounts),
                groups: groups,
                actions: model.actions,
                disabledReason: groupMutationDisabledReason
            ),
            groupRoutingBlockReason: AccountGroupSectionPresentation.groupRoutingBlockReason(for: key, in: groups),
            moveUp: movement(key, by: -1, in: fullSections),
            moveDown: movement(key, by: 1, in: fullSections),
            moveDisabledReason: rankingDisabledReason,
            priorityManagedByGroups: !groups.isEmpty
        )
    }

    private func movement(
        _ key: String,
        by delta: Int,
        in fullSections: [AccountGroupSection<GatewayAccount>]
    ) -> (() -> Void)? {
        guard let result = AccountGroupSectionPresentation.flattenedOrder(
            afterMoving: key, by: delta, in: fullSections, key: \.stableGroupKey
        ) else { return nil }
        let actions = model.actions
        let provider = provider
        return {
            if let groupID = result.sectionGroupID {
                actions.reorderAccountGroupMembers(groupID, result.sectionKeys)
            }
            actions.reorderGatewayProviderAccounts(provider, result.flattened)
        }
    }
}

extension AccountGroupSectionPresentation {
    static func gatewaySections(
        _ accounts: [GatewayAccount], groups: [AccountGroup], dropEmptyGroups: Bool = false
    ) -> (sections: [AccountGroupSection<GatewayAccount>], unmanaged: [GatewayAccount]) {
        let managed = accounts.filter(\.canManage)
        let unmanaged = accounts.filter { !$0.canManage }
        let rankedSections = sections(managed, key: \.stableGroupKey, groups: groups, dropEmptyGroups: dropEmptyGroups)
        return (rankedSections.filter { $0.group != nil || !$0.items.isEmpty }, unmanaged)
    }
}

/// "+ Add Account" OAuth menu shared by the Accounts toolbar and the legacy section header.
struct GatewayAddAccountMenu: View {
    @ObservedObject var gateway: GatewayViewModel

    private var locked: Bool { !gateway.canEditRouting }
    private var reachable: Bool { gateway.snapshot.status == .reachable }

    var body: some View {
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
        .help(locked ? (gateway.gatewayEditLockReason ?? GatewayEditLock.fallbackReason)
              : "Sign in to a provider through the embedded gateway.")
    }
}

struct GatewayRefreshAccountsButton: View {
    @ObservedObject var gateway: GatewayViewModel

    var body: some View {
        Button {
            gateway.refreshGatewayAccounts()
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
        }
        .disabled(gateway.snapshot.status != .reachable)
        .help("Refresh gateway accounts")
        .accessibilityLabel("Refresh gateway accounts")
    }
}

/// Action feedback, edit lock, in-flight operation and sign-in progress for gateway accounts.
struct GatewayAccountStatusStrip: View {
    @ObservedObject var gateway: GatewayViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let feedback = gateway.accountActionFeedback {
                GatewayAccountActionFeedbackBanner(feedback: feedback, dismiss: gateway.dismissAccountActionFeedback)
            }
            if !gateway.canEditRouting {
                TintedStatusLabel(gateway.gatewayEditLockReason ?? GatewayEditLock.fallbackReason,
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
        }
        .onChange(of: gateway.accountActionFeedback) { _, feedback in
            if let feedback { AccessibilityNotification.Announcement(feedback.message).post() }
        }
    }
}

struct GatewayUnreachableLabel: View {
    @ObservedObject var gateway: GatewayViewModel

    var body: some View {
        TintedStatusLabel(
            GatewayMenuPresentation.statusText(gateway.snapshot, phase: gateway.runtime.phase),
            systemImage: gateway.runtime.phase == .starting ? "hourglass" : "exclamationmark.circle",
            tint: gateway.runtime.phase == .starting ? .secondary : .orange,
            font: .callout,
            emphasized: true
        )
    }
}

struct GatewayAccountSettingsRow: View {
    let account: GatewayAccount
    var peers: [GatewayAccount] = []
    @ObservedObject var gateway: GatewayViewModel
    var groupAssignment: AccountGroupAssignmentMenu? = nil
    /// Set when the account's group has routing off; the per-account switch is then locked.
    var groupRoutingBlockReason: String? = nil
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    var moveDisabledReason: String? = nil
    var priorityManagedByGroups = false

    private var displayIdentity: String {
        GatewayAccountListPresentation.disambiguatedIdentity(account, among: peers.isEmpty ? [account] : peers)
    }

    private var disabledReason: String? {
        GatewayAccountListPresentation.mutationDisabledReason(
            account, settingsLocked: !gateway.canEditRouting, lockReason: gateway.gatewayEditLockReason
        )
    }

    private var toggleDisabledReason: String? {
        if let disabledReason { return disabledReason }
        return groupRoutingBlockReason
    }

    private var busy: Bool { gateway.accountOperationInFlight }

    var body: some View {
        let now = Date()
        let status = GatewayAccountListPresentation.rowStatus(account, now: now)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: status.systemImage)
                .foregroundStyle(status.tone.color)
                .font(.body)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                identitySummary(status: status, now: now)
                if groupAssignment != nil || groupRoutingBlockReason != nil {
                    HStack(spacing: 6) {
                        if let groupAssignment { groupAssignment }
                        if let groupRoutingBlockReason {
                            StatusChip(text: "Routing Off", tint: .orange)
                                .help(groupRoutingBlockReason)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            if moveUp != nil || moveDown != nil {
                moveButtons
            }
            if account.disabled != nil {
                Toggle("Enabled", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(toggleDisabledReason != nil || busy)
                    .help(toggleDisabledReason ?? (account.disabled == true ? "Enable this account" : "Disable this account"))
                    .accessibilityLabel("Use \(displayIdentity)")
            }
            GatewayPriorityWeightChip(
                account: account,
                displayIdentity: displayIdentity,
                gateway: gateway,
                priorityManagedByGroups: priorityManagedByGroups
            )
            GatewayAccountMaintenanceMenu(
                account: account,
                displayIdentity: displayIdentity,
                gateway: gateway,
                disabledReason: disabledReason
            )
        }
    }

    private func identitySummary(status: GatewayAccountRowStatus, now: Date) -> some View {
        let quota = GatewayMenuPresentation.quotaSummary(account, now: now)
        return VStack(alignment: .leading, spacing: 2) {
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
    }

    private var moveButtons: some View {
        HStack(spacing: 2) {
            Button { moveUp?() } label: {
                Image(systemName: "chevron.up").font(.caption.weight(.semibold))
            }
            .disabled(moveUp == nil || moveDisabledReason != nil)
            .help(moveDisabledReason ?? "Raise \(displayIdentity)'s routing priority")
            .accessibilityLabel("Move \(displayIdentity) up")
            Button { moveDown?() } label: {
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
            .disabled(moveDown == nil || moveDisabledReason != nil)
            .help(moveDisabledReason ?? "Lower \(displayIdentity)'s routing priority")
            .accessibilityLabel("Move \(displayIdentity) down")
        }
        .buttonStyle(.borderless)
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { account.disabled != true },
            set: { enabled in
                gateway.perform(GatewayMenuAccountCommand(action: .setDisabled(!enabled), account: account))
            }
        )
    }
}

struct GatewayAccountMaintenanceMenu: View {
    let account: GatewayAccount
    let displayIdentity: String
    @ObservedObject var gateway: GatewayViewModel
    let disabledReason: String?
    @State private var removalConfirmationPresented = false

    var body: some View {
        Menu {
            Button("Refresh Credentials") {
                gateway.perform(GatewayMenuAccountCommand(action: .refresh, account: account))
            }
            ForEach(GatewaySettingsAccountAction.allCases, id: \.self) { action in
                let unavailableReason = action.unavailableReason(for: account)
                Button {
                    gateway.perform(action, on: account)
                } label: {
                    Label(action.title, systemImage: action.systemImage)
                }
                .disabled(unavailableReason != nil)
                .help(unavailableReason ?? action.help)
            }
            Divider()
            Button("Remove Account…", role: .destructive) { removalConfirmationPresented = true }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(disabledReason != nil || gateway.accountOperationInFlight)
        .help(disabledReason ?? "More actions")
        .accessibilityLabel("More actions for \(displayIdentity)")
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
    var priorityManagedByGroups: Bool = false
    @State private var editorPresented = false

    private var disabledReason: String? {
        GatewayAccountListPresentation.mutationDisabledReason(
            account, settingsLocked: !gateway.canEditRouting, lockReason: gateway.gatewayEditLockReason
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
        .help(disabledReason ?? (priorityManagedByGroups ? "Edit weight" : "Edit priority and weight"))
        .accessibilityLabel(GatewayAccountListPresentation.priorityWeightAccessibilityLabel(account))
        .popover(isPresented: $editorPresented, arrowEdge: .bottom) {
            GatewayPriorityWeightEditor(
                account: account,
                displayIdentity: resolvedDisplayIdentity,
                gateway: gateway,
                isPresented: $editorPresented,
                priorityManagedByGroups: priorityManagedByGroups
            )
        }
    }
}

private struct GatewayPriorityWeightEditor: View {
    let account: GatewayAccount
    var displayIdentity: String? = nil
    @ObservedObject var gateway: GatewayViewModel
    @Binding var isPresented: Bool
    var priorityManagedByGroups: Bool = false
    @State private var priorityText = ""
    @State private var weightText = ""
    @State private var errorMessage: String?
    @State private var saving = false

    private var priority: GatewayAccountFieldValidation { GatewayAccountListPresentation.parsePriority(priorityText) }
    private var priorityToSave: Int? { priorityManagedByGroups ? account.priority ?? 0 : priority.value }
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
            let priorityFieldText = priorityManagedByGroups ? Binding.constant(String(account.priority ?? 0)) : $priorityText
            field("Priority", text: priorityFieldText, placeholder: "0")
                .disabled(fieldsDisabled || priorityManagedByGroups)
            Text(priorityManagedByGroups
                 ? "Priority follows Account Groups order above. Weight remains editable."
                 : GatewayRoutingPresentation.priorityHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !priorityManagedByGroups, let message = priority.message {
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
                TintedStatusLabel(gateway.gatewayEditLockReason ?? GatewayEditLock.fallbackReason,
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
                    .disabled(priorityToSave == nil || weight.value == nil || fieldsDisabled)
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
        guard !fieldsDisabled, let priority = priorityToSave, let weight = weight.value else { return }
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
