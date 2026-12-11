import SwiftUI
import SwapKit

/// An account offered in the group editor checklist.
struct AccountGroupMemberOption: Identifiable, Equatable {
    let key: String
    let displayName: String
    let detail: String?

    var id: String { key }
}

/// Header strip plus one summary card per group, in routing priority order.
struct ProviderAccountGroupsBar: View {
    let provider: String
    let groups: [AccountGroup]
    let memberOptions: [AccountGroupMemberOption]
    let actions: SettingsActions
    var disabledReason: String? = nil
    @State private var editorMode: AccountGroupEditorSheet.Mode?

    private var providerName: String {
        provider == "codex" ? "Codex" : GatewayMenuPresentation.providerName(provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Account Groups")
                        .font(.headline)
                    Text("Top group and top account have the highest routing priority.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    editorMode = .create(preselectedKeys: [])
                } label: {
                    Label("New Group…", systemImage: "folder.badge.plus")
                }
                .disabled(memberOptions.isEmpty)
                .help(disabledReason ?? (memberOptions.isEmpty
                      ? "Add a \(providerName) account before creating a group."
                      : "Create a \(providerName) group and choose its accounts"))
                .accessibilityLabel("New \(providerName) account group")
            }

            if !groups.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        AccountGroupSummaryCard(
                            group: group,
                            rank: index + 1,
                            memberCount: memberCount(group),
                            isFirst: index == 0,
                            isLast: index == groups.count - 1,
                            disabledReason: disabledReason,
                            actions: actions,
                            move: { move(group.id, by: $0) },
                            rename: { editorMode = .rename(group) }
                        )
                    }
                }
            }
        }
        .sheet(item: $editorMode) { mode in
            AccountGroupEditorSheet(
                mode: mode,
                provider: provider,
                memberOptions: memberOptions,
                existingGroups: groups,
                onCreate: { name, keys in actions.createAccountGroup(name, provider, keys) },
                onRename: { id, name in actions.renameAccountGroup(id, name) },
                disabledReason: disabledReason
            )
        }
    }

    private func memberCount(_ group: AccountGroup) -> Int {
        let known = Set(memberOptions.map(\.key))
        return group.memberKeys.filter(known.contains).count
    }

    private func move(_ groupID: UUID, by delta: Int) {
        var ids = groups.map(\.id)
        guard let index = ids.firstIndex(of: groupID), ids.indices.contains(index + delta) else { return }
        ids.swapAt(index, index + delta)
        actions.reorderAccountGroups(provider, ids)
    }
}

private struct AccountGroupSummaryCard: View {
    let group: AccountGroup
    let rank: Int
    let memberCount: Int
    let isFirst: Bool
    let isLast: Bool
    let disabledReason: String?
    let actions: SettingsActions
    let move: (Int) -> Void
    let rename: () -> Void
    @State private var deleteConfirmationPresented = false

    private var routingBinding: Binding<Bool> {
        Binding(
            get: { group.routingEnabled },
            set: { actions.setAccountGroupRouting(group.id, $0) }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            AccountGroupRankBadge(rank: rank)
            VStack(alignment: .leading, spacing: 3) {
                Text(group.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    StatusChip(text: AccountGroupCopy.memberCount(memberCount), tint: .secondary)
                    if !group.routingEnabled {
                        StatusChip(text: "Routing Off", tint: .orange)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Toggle("Routing", isOn: routingBinding)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(disabledReason != nil)
                .help(disabledReason ?? (group.routingEnabled
                    ? "Pause every account in “\(group.name)”"
                    : "Resume the accounts this group paused"))
                .accessibilityLabel("Routing for group \(group.name)")
            HStack(spacing: 2) {
                Button { move(-1) } label: {
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold))
                }
                .disabled(isFirst || disabledReason != nil)
                .help(disabledReason ?? "Raise “\(group.name)” priority")
                .accessibilityLabel("Move group \(group.name) up")
                Button { move(1) } label: {
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }
                .disabled(isLast || disabledReason != nil)
                .help(disabledReason ?? "Lower “\(group.name)” priority")
                .accessibilityLabel("Move group \(group.name) down")
            }
            .buttonStyle(.borderless)
            Menu {
                Button("Rename…", action: rename)
                Divider()
                Button("Delete Group…", role: .destructive) { deleteConfirmationPresented = true }
                    .disabled(disabledReason != nil)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Edit group")
            .accessibilityLabel("Edit group \(group.name)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(group.routingEnabled ? 0.04 : 0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(group.routingEnabled ? Color.primary.opacity(0.08) : Color.orange.opacity(0.35))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Group \(rank): \(group.name)")
        .accessibilityAction(named: "Move up") { if !isFirst && disabledReason == nil { move(-1) } }
        .accessibilityAction(named: "Move down") { if !isLast && disabledReason == nil { move(1) } }
        .onChange(of: disabledReason) { _, reason in
            if reason != nil { deleteConfirmationPresented = false }
        }
        .confirmationDialog(
            "Delete group “\(group.name)”?",
            isPresented: $deleteConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Delete Group", role: .destructive) {
                guard disabledReason == nil else { return }
                actions.deleteAccountGroup(group.id)
            }
            .disabled(disabledReason != nil)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AccountGroupCopy.deleteMessage(group, memberCount: memberCount))
        }
    }
}

/// Small `#1` capsule used on group cards and section headers.
struct AccountGroupRankBadge: View {
    let rank: Int

    var body: some View {
        Text("#\(rank)")
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.08), in: Capsule())
            .accessibilityLabel("Priority \(rank)")
    }
}

/// Collapsible title row above a group's accounts (or the trailing Ungrouped block).
struct AccountGroupSectionHeader: View {
    let group: AccountGroup?
    let rank: Int?
    let count: Int
    var isCollapsed = false
    var toggleCollapsed: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let toggleCollapsed {
                Button(action: toggleCollapsed) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 14)
                }
                .buttonStyle(.borderless)
                .help(isCollapsed ? "Show accounts" : "Hide accounts")
                .accessibilityLabel(isCollapsed ? "Expand \(title)" : "Collapse \(title)")
            }
            if let rank { AccountGroupRankBadge(rank: rank) }
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(group == nil ? .secondary : .primary)
                .lineLimit(1)
            Text(AccountGroupCopy.memberCount(count))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let group, !group.routingEnabled {
                StatusChip(text: "Routing Off", tint: .orange)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onTapGesture { toggleCollapsed?() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var title: String { group?.name ?? "Ungrouped" }
}

/// One-click group chip on an account card: shows the current group and moves the account.
struct AccountGroupAssignmentMenu: View {
    let memberKey: String
    let provider: String
    let accountName: String
    let groups: [AccountGroup]
    let actions: SettingsActions
    var disabledReason: String? = nil
    @State private var newGroupPresented = false

    private var currentGroup: AccountGroup? {
        AccountGroupSectionPresentation.group(containing: memberKey, in: groups)
    }

    var body: some View {
        Menu {
            Button {
                assign(nil)
            } label: {
                checkLabel("Ungrouped", selected: currentGroup == nil)
            }
            if !groups.isEmpty { Divider() }
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                Button {
                    assign(group.id)
                } label: {
                    checkLabel("#\(index + 1) \(group.name)\(group.routingEnabled ? "" : " (Routing Off)")",
                               selected: currentGroup?.id == group.id)
                }
            }
            Divider()
            Button("New Group with This Account…") { newGroupPresented = true }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: currentGroup == nil ? "tray" : "folder")
                    .accessibilityHidden(true)
                Text(currentGroup.map { "Group: \($0.name)" } ?? "Ungrouped")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.caption.weight(.medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .disabled(disabledReason != nil)
        .help(disabledReason ?? "Move \(accountName) to another group")
        .accessibilityLabel("Group for \(accountName): \(currentGroup?.name ?? "Ungrouped")")
        .sheet(isPresented: $newGroupPresented) {
            AccountGroupEditorSheet(
                mode: .create(preselectedKeys: [memberKey]),
                provider: provider,
                memberOptions: [],
                existingGroups: groups,
                onCreate: { name, keys in actions.createAccountGroup(name, provider, keys) },
                onRename: { _, _ in },
                disabledReason: disabledReason
            )
        }
    }

    private func assign(_ groupID: UUID?) {
        guard disabledReason == nil, currentGroup?.id != groupID else { return }
        actions.assignAccountToGroup(memberKey, provider, groupID)
    }

    @ViewBuilder
    private func checkLabel(_ title: String, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}

/// Create a group (name + account checklist) or rename an existing one.
struct AccountGroupEditorSheet: View {
    enum Mode: Identifiable {
        case create(preselectedKeys: [String])
        case rename(AccountGroup)

        var id: String {
            switch self {
            case .create: "create"
            case let .rename(group): "rename-\(group.id.uuidString)"
            }
        }
    }

    let mode: Mode
    let provider: String
    let memberOptions: [AccountGroupMemberOption]
    let existingGroups: [AccountGroup]
    let onCreate: (_ name: String, _ memberKeys: [String]) -> Void
    let onRename: (_ groupID: UUID, _ name: String) -> Void
    var disabledReason: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selectedKeys: Set<String> = []
    @FocusState private var nameFocused: Bool

    private var isCreate: Bool {
        if case .create = mode { return true }
        return false
    }

    private var editingGroupID: UUID? {
        if case let .rename(group) = mode { return group.id }
        return nil
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameError: String? {
        AccountGroupCopy.nameError(trimmedName, existing: existingGroups, excluding: editingGroupID)
    }

    private var providerName: String {
        provider == "codex" ? "Codex" : GatewayMenuPresentation.providerName(provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(isCreate ? "New \(providerName) Group" : "Rename Group")
                    .font(.headline)
                Text(isCreate
                     ? "New groups start at the lowest priority. Reorder them from the Account Groups list."
                     : "Only the name changes. Members and priority stay the same.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(16)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if let disabledReason {
                    TintedStatusLabel(disabledReason, systemImage: "lock.fill", tint: .secondary)
                }
                LabeledContent("Name") {
                    TextField("e.g. Primary", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit(save)
                        .accessibilityLabel("Group name")
                }
                if !trimmedName.isEmpty, let nameError {
                    TintedStatusLabel(nameError, systemImage: "exclamationmark.triangle.fill", tint: .red,
                                      emphasized: true)
                }
                if isCreate && !memberOptions.isEmpty {
                    memberChecklist
                }
            }
            .padding(16)

            Spacer(minLength: 0)
            Divider()

            HStack {
                if isCreate && !memberOptions.isEmpty {
                    Text(AccountGroupCopy.memberCount(selectedKeys.count) + " selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isCreate ? "Create Group" : "Rename", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(disabledReason != nil || nameError != nil)
            }
            .padding(12)
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: isCreate && !memberOptions.isEmpty ? 420 : 220)
        .onAppear {
            switch mode {
            case let .create(preselected):
                selectedKeys = Set(preselected)
            case let .rename(group):
                name = group.name
            }
            nameFocused = true
        }
    }

    private var memberChecklist: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Accounts")
                .font(.callout.weight(.medium))
            List {
                ForEach(memberOptions) { option in
                    Toggle(isOn: selectionBinding(option.key)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.displayName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let caption = caption(for: option) {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 160)
        }
    }

    private func caption(for option: AccountGroupMemberOption) -> String? {
        let current = AccountGroupSectionPresentation.group(containing: option.key, in: existingGroups)
        let move = current.map { selectedKeys.contains(option.key) ? "Moves from “\($0.name)”" : "In “\($0.name)”" }
        return [option.detail, move].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
    }

    private func selectionBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { selectedKeys.contains(key) },
            set: { selected in
                if selected { selectedKeys.insert(key) } else { selectedKeys.remove(key) }
            }
        )
    }

    private func save() {
        guard disabledReason == nil, nameError == nil else { return }
        switch mode {
        case .create(let preselected):
            let order = memberOptions.map(\.key) + preselected + selectedKeys.sorted()
            var seen: Set<String> = []
            let keys = order.filter { selectedKeys.contains($0) && seen.insert($0).inserted }
            onCreate(trimmedName, keys)
        case let .rename(group):
            if trimmedName != group.name { onRename(group.id, trimmedName) }
        }
        dismiss()
    }
}

enum AccountGroupCopy {
    static func memberCount(_ count: Int) -> String {
        "\(count) account\(count == 1 ? "" : "s")"
    }

    static func nameError(_ trimmedName: String, existing: [AccountGroup], excluding groupID: UUID?) -> String? {
        if trimmedName.isEmpty { return "Enter a group name." }
        if trimmedName.count > AccountGroupStore.maxGroupNameLength {
            return "Use \(AccountGroupStore.maxGroupNameLength) characters or fewer."
        }
        let duplicate = existing.contains {
            $0.id != groupID && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }
        return duplicate ? "A group with this name already exists." : nil
    }

    static func deleteMessage(_ group: AccountGroup, memberCount count: Int) -> String {
        var message = count == 0
            ? "The group is empty."
            : "Its \(memberCount(count)) become ungrouped."
        if !group.membersPausedByGroup.isEmpty {
            message += " Accounts this group paused are turned back on."
        }
        return message
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
