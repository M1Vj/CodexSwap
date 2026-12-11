import Darwin
import Foundation

public struct AccountGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var provider: String
    public var memberKeys: [String]
    public var routingEnabled: Bool
    public var isCollapsed: Bool
    public var membersPausedByGroup: [String]

    public init(
        id: UUID = UUID(),
        name: String,
        provider: String,
        memberKeys: [String] = [],
        routingEnabled: Bool = true,
        isCollapsed: Bool = false,
        membersPausedByGroup: [String] = []
    ) {
        self.id = id
        self.name = name
        self.provider = Self.normalizedProvider(provider)
        self.memberKeys = Self.unique(memberKeys)
        self.routingEnabled = routingEnabled
        self.isCollapsed = isCollapsed
        let members = Set(memberKeys)
        self.membersPausedByGroup = routingEnabled ? [] : Self.unique(membersPausedByGroup).filter { members.contains($0) }
    }

    fileprivate static func normalizedProvider(_ provider: String) -> String {
        let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed == "anthropic" ? "claude" : trimmed
    }

    fileprivate static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }
}

public struct AccountGroupRoutingDelta: Equatable, Sendable {
    public let membersToDisable: [String]
    public let membersToEnable: [String]
    public static let empty = AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: [])

    public init(membersToDisable: [String], membersToEnable: [String]) {
        self.membersToDisable = membersToDisable
        self.membersToEnable = membersToEnable
    }
}

public struct AccountGroupSectionInput: Equatable, Sendable {
    public let groupID: UUID?
    public let memberKeys: [String]

    public init(groupID: UUID?, memberKeys: [String]) {
        self.groupID = groupID
        self.memberKeys = memberKeys
    }
}

public struct AccountGroupStore: Sendable {
    public static let maxGroupNameLength = 48
    private static let maximumSnapshotBytes = 4 * 1024 * 1024
    private let fileURL: URL?
    public private(set) var groups: [AccountGroup]
    public private(set) var lastWriteSucceeded: Bool = true

    public init(url: URL? = AppPaths.accountGroupsFile()) {
        fileURL = url
        groups = url.flatMap(Self.load) ?? []
    }

    init?(validating url: URL) {
        guard let loaded = Self.load(from: url) else { return nil }
        fileURL = url
        groups = loaded
    }

    public mutating func reload() {
        guard let fileURL, let loaded = Self.load(from: fileURL) else { return }
        groups = loaded
    }

    public mutating func restore(groups restored: [AccountGroup]) {
        mutate(fallback: ()) { $0 = restored }
    }

    /// Returns an in-memory copy (`fileURL == nil`) so callers can stage routing deltas
    /// and flattened priority order without touching disk until backend writes succeed.
    public func previewCopy() -> AccountGroupStore {
        var copy = AccountGroupStore(url: nil)
        copy.groups = groups
        return copy
    }

    public func groups(forProvider provider: String) -> [AccountGroup] {
        let provider = AccountGroup.normalizedProvider(provider)
        return groups.filter { $0.provider == provider }
    }

    public func allGroupPausedMemberKeys(provider: String) -> Set<String> {
        Set(groups(forProvider: provider).lazy.filter { !$0.routingEnabled }.flatMap(\.membersPausedByGroup))
    }

    public func group(id: UUID) -> AccountGroup? {
        groups.first { $0.id == id }
    }

    public func group(containingMemberKey key: String, provider: String) -> AccountGroup? {
        let provider = AccountGroup.normalizedProvider(provider)
        return groups.first { $0.provider == provider && $0.memberKeys.contains(key) }
    }

    public func isMemberInDisabledGroup(_ key: String, provider: String) -> Bool {
        group(containingMemberKey: key, provider: provider)?.routingEnabled == false
    }

    @discardableResult
    public mutating func createGroup(
        name: String,
        provider: String,
        memberKeys: [String] = [],
        routingEnabled: Bool = true,
        currentlyEnabledMemberKeys: Set<String> = []
    ) -> (group: AccountGroup, routingDelta: AccountGroupRoutingDelta)? {
        guard let name = Self.sanitizedName(name) else { return nil }
        let newGroup = AccountGroup(name: name, provider: provider, routingEnabled: routingEnabled)
        return mutate(fallback: nil) { groups in
            let target = groups.endIndex
            groups.append(newGroup)
            var changes = RoutingChanges()
            for key in AccountGroup.unique(memberKeys) {
                Self.moveMember(key, to: target, provider: newGroup.provider,
                                currentlyEnabled: currentlyEnabledMemberKeys.contains(key),
                                groups: &groups, changes: &changes)
            }
            return (groups[target], changes.delta)
        }
    }

    @discardableResult
    public mutating func renameGroup(id: UUID, name: String) -> Bool {
        guard let name = Self.sanitizedName(name) else { return false }
        return mutate(fallback: false) { groups in
            guard let index = groups.firstIndex(where: { $0.id == id }) else { return false }
            groups[index].name = name
            return true
        }
    }

    @discardableResult
    public mutating func deleteGroup(id: UUID) -> (removedGroup: AccountGroup, routingDelta: AccountGroupRoutingDelta)? {
        mutate(fallback: nil) { groups in
            guard let index = groups.firstIndex(where: { $0.id == id }) else { return nil }
            let removed = groups.remove(at: index)
            return (removed, AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: removed.membersPausedByGroup))
        }
    }

    @discardableResult
    public mutating func setCollapsed(_ collapsed: Bool, groupID: UUID) -> Bool {
        mutate(fallback: false) { groups in
            guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return false }
            groups[index].isCollapsed = collapsed
            return true
        }
    }

    @discardableResult
    public mutating func toggleCollapsed(groupID: UUID) -> Bool? {
        mutate(fallback: nil) { groups in
            guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return nil }
            groups[index].isCollapsed.toggle()
            return groups[index].isCollapsed
        }
    }

    public mutating func setGroupRoutingEnabled(
        _ enabled: Bool,
        groupID: UUID,
        currentlyEnabledMemberKeys: Set<String>
    ) -> AccountGroupRoutingDelta {
        mutate(fallback: .empty) { groups in
            guard let index = groups.firstIndex(where: { $0.id == groupID }),
                  groups[index].routingEnabled != enabled else { return .empty }
            groups[index].routingEnabled = enabled
            if enabled {
                let paused = groups[index].membersPausedByGroup
                groups[index].membersPausedByGroup = []
                return AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: paused)
            }
            let paused = groups[index].memberKeys.filter { currentlyEnabledMemberKeys.contains($0) }
            groups[index].membersPausedByGroup = paused
            return AccountGroupRoutingDelta(membersToDisable: paused, membersToEnable: [])
        }
    }

    public mutating func assignMember(
        _ memberKey: String,
        toGroupID targetGroupID: UUID?,
        provider: String,
        currentlyEnabled: Bool
    ) -> AccountGroupRoutingDelta {
        let provider = AccountGroup.normalizedProvider(provider)
        return mutate(fallback: .empty) { groups in
            let target = targetGroupID.flatMap { id in
                groups.firstIndex { $0.id == id && $0.provider == provider }
            }
            guard targetGroupID == nil || target != nil else { return .empty }
            var changes = RoutingChanges()
            Self.moveMember(memberKey, to: target, provider: provider, currentlyEnabled: currentlyEnabled,
                            groups: &groups, changes: &changes)
            return changes.delta
        }
    }

    public mutating func reorderGroups(orderedGroupIDs: [UUID], provider: String) {
        let provider = AccountGroup.normalizedProvider(provider)
        mutate(fallback: ()) { groups in
            Self.reorderGroups(&groups, orderedGroupIDs: orderedGroupIDs, provider: provider)
        }
    }

    public mutating func reorderMembers(orderedMemberKeys: [String], inGroupID groupID: UUID) {
        reorderMembersBatch([(groupID: groupID, orderedMemberKeys: orderedMemberKeys)])
    }

    /// Reorders member lists for multiple groups in a single locked, atomic disk write.
    public mutating func reorderMembersBatch(_ updates: [(groupID: UUID, orderedMemberKeys: [String])]) {
        guard !updates.isEmpty else { return }
        mutate(fallback: ()) { groups in
            for (groupID, orderedMemberKeys) in updates {
                guard let index = groups.firstIndex(where: { $0.id == groupID }) else { continue }
                let current = groups[index].memberKeys
                let available = Set(current)
                let requested = AccountGroup.unique(orderedMemberKeys).filter { available.contains($0) }
                let requestedSet = Set(requested)
                groups[index].memberKeys = requested + current.filter { !requestedSet.contains($0) }
            }
        }
    }

    public mutating func applyFlatOrder(
        provider: String,
        sections: [AccountGroupSectionInput],
        currentlyEnabledKeys: Set<String>
    ) -> AccountGroupRoutingDelta {
        let provider = AccountGroup.normalizedProvider(provider)
        return mutate(fallback: .empty) { groups in
            let indexByID = Dictionary(uniqueKeysWithValues: groups.indices.compactMap { index in
                groups[index].provider == provider ? (groups[index].id, index) : nil
            })
            var changes = RoutingChanges()
            var seenMembers: Set<String> = []
            var listedMembersByGroup: [Int: [String]] = [:]
            for section in sections {
                let target = section.groupID.flatMap { indexByID[$0] }
                guard section.groupID == nil || target != nil else { continue }
                for key in section.memberKeys where seenMembers.insert(key).inserted {
                    Self.moveMember(key, to: target, provider: provider,
                                    currentlyEnabled: currentlyEnabledKeys.contains(key),
                                    groups: &groups, changes: &changes)
                    if let target { listedMembersByGroup[target, default: []].append(key) }
                }
            }
            for (index, listed) in listedMembersByGroup {
                let listedSet = Set(listed)
                var ordered = listed.makeIterator()
                // Refill the listed slots while leaving omitted members in place.
                for slot in groups[index].memberKeys.indices {
                    guard listedSet.contains(groups[index].memberKeys[slot]), let key = ordered.next() else { continue }
                    groups[index].memberKeys[slot] = key
                }
            }
            Self.reorderGroups(&groups, orderedGroupIDs: sections.compactMap(\.groupID), provider: provider)
            return changes.delta
        }
    }

    /// Lists grouped members from highest to lowest priority, followed by ungrouped members
    /// in their existing order. Only keys in the supplied snapshot are included.
    public func flattenedPriorityOrder(provider: String, allMemberKeys: [String]) -> [String] {
        var remaining = Set(allMemberKeys)
        let grouped = groups(forProvider: provider).flatMap(\.memberKeys)
        return (grouped + allMemberKeys).filter { remaining.remove($0) != nil }
    }

    public mutating func removeMember(_ memberKey: String, provider: String) {
        reconcile(provider: provider, archivedOrRemovedKeys: [memberKey])
    }

    public mutating func reconcile(provider: String, archivedOrRemovedKeys: Set<String>) {
        guard !archivedOrRemovedKeys.isEmpty else { return }
        let provider = AccountGroup.normalizedProvider(provider)
        mutate(fallback: ()) { groups in
            for index in groups.indices where groups[index].provider == provider {
                groups[index].memberKeys.removeAll { archivedOrRemovedKeys.contains($0) }
                groups[index].membersPausedByGroup.removeAll { archivedOrRemovedKeys.contains($0) }
            }
        }
    }

    private struct RoutingChanges {
        var disable: [String] = []
        var enable: [String] = []

        var delta: AccountGroupRoutingDelta {
            AccountGroupRoutingDelta(membersToDisable: disable, membersToEnable: enable)
        }
    }

    private static func moveMember(
        _ key: String,
        to target: Int?,
        provider: String,
        currentlyEnabled: Bool,
        groups: inout [AccountGroup],
        changes: inout RoutingChanges
    ) {
        let source = groups.firstIndex { $0.provider == provider && $0.memberKeys.contains(key) }
        guard source != target else { return }
        var wasPausedByGroup = false
        if let source {
            wasPausedByGroup = groups[source].membersPausedByGroup.contains(key)
            groups[source].memberKeys.removeAll { $0 == key }
            groups[source].membersPausedByGroup.removeAll { $0 == key }
        }
        if let target {
            groups[target].memberKeys.append(key)
            if !groups[target].routingEnabled {
                if currentlyEnabled || wasPausedByGroup { groups[target].membersPausedByGroup.append(key) }
                if currentlyEnabled { changes.disable.append(key) }
                return
            }
        }
        if wasPausedByGroup { changes.enable.append(key) }
    }

    private static func reorderGroups(_ groups: inout [AccountGroup], orderedGroupIDs: [UUID], provider: String) {
        let indices = groups.indices.filter { groups[$0].provider == provider }
        let original = indices.map { groups[$0] }
        let byID = Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0) })
        let requested = AccountGroup.unique(orderedGroupIDs).compactMap { byID[$0] }
        let requestedIDs = Set(requested.map(\.id))
        let reordered = requested + original.filter { !requestedIDs.contains($0.id) }
        for (index, group) in zip(indices, reordered) {
            groups[index] = group
        }
    }

    private static func sanitizedName(_ name: String) -> String? {
        let singleLine = name.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(maxGroupNameLength)).trimmingCharacters(in: .whitespaces)
    }

    private mutating func mutate<Result>(fallback: Result, _ change: (inout [AccountGroup]) -> Result) -> Result {
        guard let fileURL else {
            lastWriteSucceeded = true
            return change(&groups)
        }
        lastWriteSucceeded = false
        let directory = fileURL.deletingLastPathComponent()
        var directoryFD = Self.openDirectory(directory)
        if directoryFD < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            directoryFD = Self.openDirectory(directory)
        }
        guard directoryFD >= 0 else { return fallback }
        defer { _ = Darwin.close(directoryFD) }

        let fileName = fileURL.lastPathComponent
        let lockFD = Darwin.openat(directoryFD, ".\(fileName).lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return fallback }
        defer { _ = Darwin.close(lockFD) }
        var lockInfo = stat()
        guard fstat(lockFD, &lockInfo) == 0, (lockInfo.st_mode & S_IFMT) == S_IFREG, lockInfo.st_uid == geteuid(),
              fchmod(lockFD, 0o600) == 0 else { return fallback }
        while flock(lockFD, LOCK_EX) != 0 {
            guard errno == EINTR else { return fallback }
        }
        defer { _ = flock(lockFD, LOCK_UN) }

        guard let latest = Self.load(fileName, in: directoryFD) else { return fallback }
        groups = latest
        var updated = latest
        let result = change(&updated)
        if updated != latest {
            guard Self.writeAtomicallyPrivate(updated, as: fileName, in: directoryFD) else { return fallback }
            groups = updated
        }
        lastWriteSucceeded = true
        return result
    }

    private static func openDirectory(_ url: URL) -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid() else {
            _ = Darwin.close(fd)
            errno = EACCES
            return -1
        }
        return fd
    }

    private static func load(from url: URL) -> [AccountGroup]? {
        let directoryFD = openDirectory(url.deletingLastPathComponent())
        guard directoryFD >= 0 else { return errno == ENOENT ? [] : nil }
        defer { _ = Darwin.close(directoryFD) }
        return load(url.lastPathComponent, in: directoryFD)
    }

    private static func load(_ fileName: String, in directoryFD: Int32) -> [AccountGroup]? {
        let fd = Darwin.openat(directoryFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? [] : nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_size <= off_t(maximumSnapshotBytes),
              let data = try? handle.read(upToCount: maximumSnapshotBytes + 1),
              data.count <= maximumSnapshotBytes,
              let decoded = try? JSONDecoder().decode([AccountGroup].self, from: data) else { return nil }

        var seenIDs: Set<UUID> = []
        var seenMembersByProvider: [String: Set<String>] = [:]
        return decoded.compactMap { group in
            guard let name = sanitizedName(group.name), seenIDs.insert(group.id).inserted else { return nil }
            let provider = AccountGroup.normalizedProvider(group.provider)
            let members = group.memberKeys.filter { seenMembersByProvider[provider, default: []].insert($0).inserted }
            return AccountGroup(id: group.id, name: name, provider: provider, memberKeys: members,
                                routingEnabled: group.routingEnabled, isCollapsed: group.isCollapsed,
                                membersPausedByGroup: group.membersPausedByGroup)
        }
    }

    private static func writeAtomicallyPrivate(_ groups: [AccountGroup], as fileName: String, in directoryFD: Int32) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(groups), data.count <= maximumSnapshotBytes else { return false }
        let temporary = ".\(fileName).\(UUID().uuidString).tmp"
        let fd = Darwin.openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let wroteAll = fchmod(fd, 0o600) == 0 && data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return buffer.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        let closed = Darwin.close(fd) == 0
        if wroteAll && closed && Darwin.renameat(directoryFD, temporary, directoryFD, fileName) == 0 {
            return true
        }
        _ = Darwin.unlinkat(directoryFD, temporary, 0)
        return false
    }
}
