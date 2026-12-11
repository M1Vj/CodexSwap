import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class AccountGroupStoreTests: XCTestCase {
    func testNamesMembershipAndProviderIsolation() throws {
        var store = AccountGroupStore(url: nil)
        XCTAssertNil(store.createGroup(name: " \r\n\t", provider: "codex"))
        let first = try XCTUnwrap(store.createGroup(
            name: "  First\r\n\n  Group \t", provider: " CoDeX\n", memberKeys: ["a", "a", "b"]
        )?.group)
        XCTAssertEqual(first.name, "First Group")
        XCTAssertEqual(first.provider, "codex")
        XCTAssertEqual(first.memberKeys, ["a", "b"])
        XCTAssertTrue(first.routingEnabled)
        XCTAssertFalse(first.isCollapsed)

        let other = try XCTUnwrap(store.createGroup(name: "Other", provider: "gemini", memberKeys: ["a"])?.group)
        let last = try XCTUnwrap(store.createGroup(name: "Last", provider: "codex", memberKeys: ["a"])?.group)
        XCTAssertEqual(store.group(containingMemberKey: "a", provider: " CODEX ")?.id, last.id)
        XCTAssertEqual(store.group(containingMemberKey: "a", provider: "gemini"), other)
        XCTAssertEqual(store.group(id: first.id)?.memberKeys, ["b"])
        XCTAssertFalse(store.renameGroup(id: last.id, name: "\n "))
        XCTAssertTrue(store.renameGroup(id: last.id, name: String(repeating: "🟢", count: 60)))
        XCTAssertEqual(store.group(id: last.id)?.name.count, AccountGroupStore.maxGroupNameLength)
        store.reload()
        XCTAssertEqual(store.groups(forProvider: "CODEX").map(\.id), [first.id, last.id])
    }

    func testRoutingToggleRestoresOnlyMembersPausedByGroup() throws {
        var store = AccountGroupStore(url: nil)
        let group = try XCTUnwrap(store.createGroup(name: "Group", provider: "codex", memberKeys: ["a", "b", "c"])?.group)

        XCTAssertEqual(store.setGroupRoutingEnabled(false, groupID: group.id, currentlyEnabledMemberKeys: ["c", "a", "outside"]),
                       AccountGroupRoutingDelta(membersToDisable: ["a", "c"], membersToEnable: []))
        XCTAssertEqual(store.group(id: group.id)?.membersPausedByGroup, ["a", "c"])
        XCTAssertTrue(store.isMemberInDisabledGroup("b", provider: "codex"))
        XCTAssertFalse(store.isMemberInDisabledGroup("b", provider: "gemini"))
        XCTAssertEqual(store.setGroupRoutingEnabled(false, groupID: group.id, currentlyEnabledMemberKeys: []), .empty)
        XCTAssertEqual(store.setGroupRoutingEnabled(true, groupID: group.id, currentlyEnabledMemberKeys: []),
                       AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: ["a", "c"]))
        XCTAssertEqual(store.group(id: group.id)?.membersPausedByGroup, [])
        XCTAssertFalse(store.isMemberInDisabledGroup("a", provider: "codex"))
    }

    func testAssignmentTransfersGroupPausesAndRejectsForeignTargets() throws {
        var store = AccountGroupStore(url: nil)
        let source = try XCTUnwrap(store.createGroup(
            name: "Source", provider: "codex", memberKeys: ["a", "b", "c", "individual"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["a", "b", "c"]
        ))
        XCTAssertEqual(source.routingDelta, AccountGroupRoutingDelta(membersToDisable: ["a", "b", "c"], membersToEnable: []))
        let target = try XCTUnwrap(store.createGroup(name: "Target", provider: "codex", routingEnabled: false)?.group)
        let foreign = try XCTUnwrap(store.createGroup(name: "Foreign", provider: "gemini")?.group)

        XCTAssertEqual(store.assignMember("a", toGroupID: foreign.id, provider: "codex", currentlyEnabled: false), .empty)
        XCTAssertEqual(store.assignMember("a", toGroupID: UUID(), provider: "codex", currentlyEnabled: false), .empty)
        XCTAssertEqual(store.group(containingMemberKey: "a", provider: "codex")?.id, source.group.id)

        XCTAssertEqual(store.assignMember("a", toGroupID: target.id, provider: "CODEX", currentlyEnabled: false), .empty)
        XCTAssertEqual(store.assignMember("b", toGroupID: target.id, provider: "codex", currentlyEnabled: true),
                       AccountGroupRoutingDelta(membersToDisable: ["b"], membersToEnable: []))
        XCTAssertEqual(store.assignMember("individual", toGroupID: target.id, provider: "codex", currentlyEnabled: false), .empty)
        XCTAssertEqual(store.assignMember("fresh", toGroupID: target.id, provider: "codex", currentlyEnabled: true),
                       AccountGroupRoutingDelta(membersToDisable: ["fresh"], membersToEnable: []))
        XCTAssertEqual(store.assignMember("fresh", toGroupID: target.id, provider: "codex", currentlyEnabled: false), .empty)
        XCTAssertEqual(store.group(id: target.id)?.memberKeys, ["a", "b", "individual", "fresh"])
        XCTAssertEqual(store.group(id: target.id)?.membersPausedByGroup, ["a", "b", "fresh"])

        XCTAssertEqual(store.assignMember("c", toGroupID: nil, provider: "codex", currentlyEnabled: false),
                       AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: ["c"]))
        XCTAssertNil(store.group(containingMemberKey: "c", provider: "codex"))
        XCTAssertEqual(store.group(id: source.group.id)?.membersPausedByGroup, [])
        XCTAssertEqual(store.deleteGroup(id: target.id)?.routingDelta,
                       AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: ["a", "b", "fresh"]))
        XCTAssertNil(store.group(containingMemberKey: "individual", provider: "codex"))
        XCTAssertNil(store.deleteGroup(id: target.id))
    }

    func testCreatingGroupsMovesMembersAndRestoresOrTransfersPauses() throws {
        var store = AccountGroupStore(url: nil)
        let original = try XCTUnwrap(store.createGroup(
            name: "Original", provider: "codex", memberKeys: ["restore", "transfer", "individual"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["restore", "transfer"]
        )?.group)
        let enabled = try XCTUnwrap(store.createGroup(
            name: "Enabled", provider: "codex", memberKeys: ["restore", "individual", "restore"]
        ))
        let disabled = try XCTUnwrap(store.createGroup(
            name: "Disabled", provider: "codex", memberKeys: ["transfer", "fresh"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["fresh"]
        ))

        XCTAssertEqual(enabled.group.memberKeys, ["restore", "individual"])
        XCTAssertEqual(enabled.routingDelta, AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: ["restore"]))
        XCTAssertEqual(disabled.group.membersPausedByGroup, ["transfer", "fresh"])
        XCTAssertEqual(disabled.routingDelta, AccountGroupRoutingDelta(membersToDisable: ["fresh"], membersToEnable: []))
        XCTAssertEqual(store.group(id: original.id)?.memberKeys, [])
        XCTAssertEqual(store.group(id: original.id)?.membersPausedByGroup, [])
    }

    func testFlatOrderMovesListedMembersAndPreservesUnlistedPositions() throws {
        var store = AccountGroupStore(url: nil)
        let enabled = try XCTUnwrap(store.createGroup(
            name: "Enabled", provider: "codex", memberKeys: ["a", "hold", "b", "leave", "toDisabled"]
        )?.group)
        let foreign = try XCTUnwrap(store.createGroup(name: "Foreign", provider: "gemini", memberKeys: ["a"])?.group)
        let source = try XCTUnwrap(store.createGroup(
            name: "Source", provider: "codex", memberKeys: ["restore", "transfer", "ungroup", "keep"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["restore", "transfer", "ungroup", "keep"]
        )?.group)
        let target = try XCTUnwrap(store.createGroup(name: "Target", provider: "codex", routingEnabled: false)?.group)
        let omitted = try XCTUnwrap(store.createGroup(name: "Omitted", provider: "codex", memberKeys: ["other"])?.group)

        let delta = store.applyFlatOrder(provider: " CODEX ", sections: [
            .init(groupID: foreign.id, memberKeys: ["restore", "hold"]),
            .init(groupID: target.id, memberKeys: ["transfer", "toDisabled"]),
            .init(groupID: enabled.id, memberKeys: ["b", "restore", "a", "b"]),
            .init(groupID: nil, memberKeys: ["leave", "ungroup", "transfer"])
        ], currentlyEnabledKeys: ["a", "leave", "toDisabled"])

        XCTAssertEqual(delta, AccountGroupRoutingDelta(membersToDisable: ["toDisabled"], membersToEnable: ["restore", "ungroup"]))
        XCTAssertEqual(store.groups.map(\.id), [target.id, foreign.id, enabled.id, source.id, omitted.id])
        XCTAssertEqual(store.group(id: enabled.id)?.memberKeys, ["b", "hold", "restore", "a"])
        XCTAssertEqual(store.group(id: target.id)?.memberKeys, ["transfer", "toDisabled"])
        XCTAssertEqual(store.group(id: target.id)?.membersPausedByGroup, ["transfer", "toDisabled"])
        XCTAssertEqual(store.group(id: source.id)?.memberKeys, ["keep"])
        XCTAssertEqual(store.group(id: source.id)?.membersPausedByGroup, ["keep"])
        XCTAssertEqual(store.group(id: foreign.id), foreign)
        XCTAssertEqual(store.group(id: omitted.id), omitted)
        XCTAssertNil(store.group(containingMemberKey: "leave", provider: "codex"))
        XCTAssertNil(store.group(containingMemberKey: "ungroup", provider: "codex"))
    }

    func testExplicitReorderingAndPriorityFlattening() throws {
        var store = AccountGroupStore(url: nil)
        let first = try XCTUnwrap(store.createGroup(name: "First", provider: "codex", memberKeys: ["a", "b", "missing"])?.group)
        let foreign = try XCTUnwrap(store.createGroup(name: "Foreign", provider: "gemini", memberKeys: ["ungrouped"])?.group)
        let second = try XCTUnwrap(store.createGroup(name: "Second", provider: "codex", memberKeys: ["c", "d"])?.group)
        let third = try XCTUnwrap(store.createGroup(name: "Third", provider: "codex", memberKeys: ["e"])?.group)

        store.reorderGroups(orderedGroupIDs: [second.id, foreign.id, second.id, UUID()], provider: "cOdEx")
        store.reorderMembers(orderedMemberKeys: ["d", "d", "unknown"], inGroupID: second.id)

        XCTAssertEqual(store.groups.map(\.id), [second.id, foreign.id, first.id, third.id])
        XCTAssertEqual(store.group(id: second.id)?.memberKeys, ["d", "c"])
        XCTAssertEqual(store.group(id: foreign.id), foreign)
        XCTAssertEqual(store.flattenedPriorityOrder(
            provider: "codex", allMemberKeys: ["ungrouped", "b", "d", "a", "ungrouped", "z", "c", "d", "e"]
        ), ["d", "c", "a", "b", "e", "ungrouped", "z"])
        XCTAssertEqual(store.flattenedPriorityOrder(provider: "missing", allMemberKeys: ["b", "a", "b"]), ["b", "a"])
    }

    func testReconcilePrunesOnlyExplicitProviderKeysAndTheirPauseState() throws {
        var store = AccountGroupStore(url: nil)
        let local = try XCTUnwrap(store.createGroup(
            name: "Local", provider: "codex", memberKeys: ["removed", "archived", "unavailable"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["removed", "archived", "unavailable"]
        )?.group)
        let foreign = try XCTUnwrap(store.createGroup(name: "Foreign", provider: "gemini", memberKeys: ["removed"])?.group)

        store.removeMember("removed", provider: "codex")
        store.reconcile(provider: "CODEX", archivedOrRemovedKeys: ["archived", "unknown"])
        XCTAssertEqual(store.group(id: local.id)?.memberKeys, ["unavailable"])
        XCTAssertEqual(store.group(id: local.id)?.membersPausedByGroup, ["unavailable"])
        XCTAssertEqual(store.group(id: foreign.id), foreign)
        XCTAssertEqual(store.setGroupRoutingEnabled(true, groupID: local.id, currentlyEnabledMemberKeys: []),
                       AccountGroupRoutingDelta(membersToDisable: [], membersToEnable: ["unavailable"]))
    }

    func testPrivatePersistenceAndReloadAcrossStores() throws {
        try withStoreURL { url in
            var writer = AccountGroupStore(url: url)
            var reader = AccountGroupStore(url: url)
            let first = try XCTUnwrap(writer.createGroup(
                name: "First", provider: "codex", memberKeys: ["a"],
                routingEnabled: false, currentlyEnabledMemberKeys: ["a"]
            )?.group)
            XCTAssertTrue(reader.groups.isEmpty)
            reader.reload()
            XCTAssertEqual(reader.groups, [first])

            XCTAssertTrue(writer.setCollapsed(true, groupID: first.id))
            XCTAssertEqual(reader.toggleCollapsed(groupID: first.id), false)
            let other = try XCTUnwrap(writer.createGroup(name: "Other", provider: "gemini")?.group)
            writer.reload()
            XCTAssertEqual(writer.groups.map(\.id), [first.id, other.id])
            XCTAssertEqual(writer.group(id: first.id)?.isCollapsed, false)
            XCTAssertEqual(writer.group(id: first.id)?.membersPausedByGroup, ["a"])
            XCTAssertFalse(writer.setCollapsed(true, groupID: UUID()))
            XCTAssertNil(writer.toggleCollapsed(groupID: UUID()))

            XCTAssertEqual(try fileMode(at: url), 0o600)
            XCTAssertEqual(try fileMode(at: lockURL(for: url)), 0o600)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            XCTAssertEqual(Set(names), [url.lastPathComponent, lockURL(for: url).lastPathComponent])
        }
    }

    func testUnsafeLockPathRejectsMutationAndRoutingDelta() throws {
        try withStoreURL { url in
            var store = AccountGroupStore(url: url)
            let original = try XCTUnwrap(store.createGroup(name: "Group", provider: "codex", memberKeys: ["a"])?.group)
            let before = try Data(contentsOf: url)
            let lock = lockURL(for: url)
            try FileManager.default.removeItem(at: lock)
            try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: url)

            XCTAssertEqual(store.setGroupRoutingEnabled(false, groupID: original.id, currentlyEnabledMemberKeys: ["a"]), .empty)
            XCTAssertNil(store.createGroup(name: "Rejected", provider: "codex"))
            XCTAssertEqual(store.groups, [original])
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    func testRestorePersistsPriorGroupsAndTheirPauseOwnership() throws {
        try withStoreURL { url in
            var store = AccountGroupStore(url: url)
            let group = try XCTUnwrap(store.createGroup(
                name: "Original", provider: "codex", memberKeys: ["group-paused", "individual"],
                routingEnabled: false, currentlyEnabledMemberKeys: ["group-paused"]
            )?.group)
            let prior = store.groups
            _ = store.setGroupRoutingEnabled(true, groupID: group.id, currentlyEnabledMemberKeys: [])
            XCTAssertNotNil(store.createGroup(name: "New", provider: "gemini"))
            XCTAssertNotEqual(AccountGroupStore(url: url).groups, prior)

            store.restore(groups: prior)

            let reloaded = AccountGroupStore(url: url)
            XCTAssertEqual(store.groups, prior)
            XCTAssertEqual(reloaded.groups, prior)
            XCTAssertEqual(reloaded.group(id: group.id)?.membersPausedByGroup, ["group-paused"])
            XCTAssertEqual(try fileMode(at: url), 0o600)
        }
    }

    func testGroupPausedKeysIncludeOnlyDisabledGroupsForTheProvider() {
        var store = AccountGroupStore(url: nil)
        var enabled = AccountGroup(name: "Enabled", provider: "codex", memberKeys: ["enabled"])
        enabled.membersPausedByGroup = ["enabled"]
        store.restore(groups: [
            AccountGroup(name: "First", provider: "codex", memberKeys: ["first", "individual"],
                         routingEnabled: false, membersPausedByGroup: ["first"]),
            AccountGroup(name: "Second", provider: "codex", memberKeys: ["second"],
                         routingEnabled: false, membersPausedByGroup: ["second"]),
            AccountGroup(name: "Other", provider: "gemini", memberKeys: ["foreign"],
                         routingEnabled: false, membersPausedByGroup: ["foreign"]),
            enabled
        ])

        XCTAssertEqual(store.allGroupPausedMemberKeys(provider: "CoDeX"), ["first", "second"])
        XCTAssertEqual(store.allGroupPausedMemberKeys(provider: "gemini"), ["foreign"])
        XCTAssertTrue(store.allGroupPausedMemberKeys(provider: "unknown").isEmpty)
    }

    func testSnapshotSymlinkRejectsLoadAndMutation() throws {
        try withStoreURL { url in
            let target = url.deletingLastPathComponent().appendingPathComponent("target.json")
            let group = AccountGroup(name: "Target", provider: "codex")
            let original = try JSONEncoder().encode([group])
            try original.write(to: target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

            var store = AccountGroupStore(url: url)
            XCTAssertTrue(store.groups.isEmpty)
            XCTAssertNil(store.createGroup(name: "Rejected", provider: "codex"))
            store.restore(groups: [group])
            XCTAssertTrue(store.groups.isEmpty)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), target.path)
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
    }

    func testSupportDirectorySymlinkRejectsLoadAndMutation() throws {
        try withStoreURL { url in
            let directory = url.deletingLastPathComponent()
            let target = directory.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let original = try JSONEncoder().encode([AccountGroup(name: "Target", provider: "codex")])
            let targetURL = AppPaths.accountGroupsFile(supportDir: target)
            try original.write(to: targetURL)
            let link = directory.appendingPathComponent("link", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            var store = AccountGroupStore(url: AppPaths.accountGroupsFile(supportDir: link))
            XCTAssertTrue(store.groups.isEmpty)
            XCTAssertNil(store.createGroup(name: "Rejected", provider: "codex"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(for: targetURL).path))
            XCTAssertEqual(try Data(contentsOf: targetURL), original)
        }
    }

    func testAutoArchiveKeepsGroupPausedAliasesAndArchivesIndividuallyPausedMembers() async throws {
        let groupURL = try makeStoreURL()
        let directory = groupURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        var groups = AccountGroupStore(url: groupURL)
        let pausedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AccountStore(url: directory.appendingPathComponent("accounts.json"), clock: { pausedAt })
        let deadline = pausedAt.addingTimeInterval(AccountStore.automaticArchiveDelay)
        let group = try XCTUnwrap(groups.createGroup(
            name: "Disabled", provider: "codex", memberKeys: ["group-paused", "individual"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["group-paused"]
        )?.group)
        await store.upsert(Account(alias: "group-paused", accessToken: "token", routingEnabled: false))
        await store.upsert(Account(alias: "individual", accessToken: "token", routingEnabled: false))

        let archived = await store.archiveDueAccounts(now: deadline)
        let protected = await store.account("group-paused")
        XCTAssertEqual(archived.map(\.alias), ["individual"])
        XCTAssertEqual(archived.first?.archivedAt, deadline)
        XCTAssertNil(protected?.archivedAt)
        XCTAssertEqual(protected?.routingPausedAt, pausedAt)

        _ = groups.deleteGroup(id: group.id)
        let afterGroupRemoval = await store.archiveDueAccounts(now: deadline)
        XCTAssertEqual(afterGroupRemoval.map(\.alias), ["group-paused"])
    }

    func testAutoArchiveProtectsOverdueMemberWhileResumeIsStagedBeforeCommit() async throws {
        let groupURL = try makeStoreURL()
        let directory = groupURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        var groups = AccountGroupStore(url: groupURL)
        let pausedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AccountStore(url: directory.appendingPathComponent("accounts.json"), clock: { pausedAt })
        let deadline = pausedAt.addingTimeInterval(AccountStore.automaticArchiveDelay)
        let group = try XCTUnwrap(groups.createGroup(
            name: "PausedGroup", provider: "codex", memberKeys: ["delayed"],
            routingEnabled: false, currentlyEnabledMemberKeys: ["delayed"]
        )?.group)
        await store.upsert(Account(alias: "delayed", accessToken: "token", routingEnabled: false))

        // Stage the resume in memory (backend-first pattern) without committing to disk yet.
        var staged = groups.previewCopy()
        let delta = staged.setGroupRoutingEnabled(true, groupID: group.id, currentlyEnabledMemberKeys: [])
        XCTAssertEqual(delta.membersToEnable, ["delayed"])

        // A concurrent archival poll runs before the async backend enable settles.
        let archivedDuringResume = await store.archiveDueAccounts(now: deadline)
        let duringResume = await store.account("delayed")
        XCTAssertTrue(archivedDuringResume.isEmpty)
        XCTAssertNil(duringResume?.archivedAt)

        // Backend enable succeeds, then the group store commits on disk.
        await store.setRoutingEnabled("delayed", enabled: true)
        _ = groups.setGroupRoutingEnabled(true, groupID: group.id, currentlyEnabledMemberKeys: [])
        let afterResume = await store.account("delayed")
        XCTAssertEqual(afterResume?.routingEnabled, true)
        XCTAssertNil(afterResume?.archivedAt)
        XCTAssertEqual(AccountGroupStore(url: groupURL).group(id: group.id)?.routingEnabled, true)
    }

    func testContendedWriterWaitsAndReadsLatestStateUnderLock() throws {
        try withStoreURL { url in
            let stale = AccountGroupStore(url: url)
            let lock = lockURL(for: url)
            let fd = Darwin.open(lock.path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return XCTFail("Could not open the contention lock") }
            defer { _ = Darwin.close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { return XCTFail("Could not take the contention lock") }

            let began = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var writer = stale
                began.signal()
                defer { finished.signal() }
                XCTAssertNotNil(writer.createGroup(name: "Contender", provider: "codex"))
            }
            XCTAssertEqual(began.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(finished.wait(timeout: .now() + 0.15), .timedOut)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

            let existing = AccountGroup(name: "Existing", provider: "codex")
            do {
                try JSONEncoder().encode([existing]).write(to: url, options: .atomic)
            } catch {
                _ = flock(fd, LOCK_UN)
                _ = finished.wait(timeout: .now() + 5)
                throw error
            }
            XCTAssertEqual(flock(fd, LOCK_UN), 0)
            XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(AccountGroupStore(url: url).groups.map(\.name), ["Existing", "Contender"])
        }
    }

    func testCorruptSnapshotIsPreserved() throws {
        try withStoreURL { url in
            var store = AccountGroupStore(url: url)
            let original = try XCTUnwrap(store.createGroup(name: "Original", provider: "codex")?.group)
            let corrupt = Data("incomplete".utf8)
            try corrupt.write(to: url)

            store.reload()
            XCTAssertEqual(store.groups, [original])
            XCTAssertFalse(store.renameGroup(id: original.id, name: "Rejected"))
            XCTAssertEqual(try Data(contentsOf: url), corrupt)
        }
    }

    func testWriteFailureLeavesGroupsAndRoutingUnchanged() throws {
        try withStoreURL { url in
            let parent = url.deletingLastPathComponent()
            let nameLimit = pathconf(parent.path, _PC_NAME_MAX)
            guard nameLimit > 20 else { throw XCTSkip("Could not determine the maximum filename length") }
            // The destination and lock fit, while the UUID suffix makes the temporary name too long.
            let longURL = parent.appendingPathComponent(String(repeating: "a", count: nameLimit - 10))
            let original = AccountGroup(name: "Original", provider: "codex", memberKeys: ["a"])
            let before = try JSONEncoder().encode([original])
            try before.write(to: longURL)
            var store = AccountGroupStore(url: longURL)

            XCTAssertEqual(store.setGroupRoutingEnabled(false, groupID: original.id, currentlyEnabledMemberKeys: ["a"]), .empty)
            XCTAssertEqual(store.groups, [original])
            XCTAssertEqual(try Data(contentsOf: longURL), before)
            XCTAssertEqual(try fileMode(at: lockURL(for: longURL)), 0o600)
        }
    }

    func testReloadDeduplicatesMembershipWithinEachNormalizedProvider() throws {
        try withStoreURL { url in
            var first = AccountGroup(name: "First", provider: "codex", memberKeys: ["a"], routingEnabled: false,
                                     membersPausedByGroup: ["a"])
            first.provider = " CODEX "
            first.memberKeys = ["a", "a"]
            let second = AccountGroup(name: "Second", provider: "codex", memberKeys: ["a", "b"], routingEnabled: false,
                                      membersPausedByGroup: ["a", "b"])
            let foreign = AccountGroup(name: "Other", provider: "gemini", memberKeys: ["a"])
            try JSONEncoder().encode([first, second, foreign]).write(to: url)

            let store = AccountGroupStore(url: url)
            XCTAssertEqual(store.groups(forProvider: "codex").map(\.memberKeys), [["a"], ["b"]])
            XCTAssertEqual(store.group(id: second.id)?.membersPausedByGroup, ["b"])
            XCTAssertEqual(store.group(id: foreign.id), foreign)
        }
    }

    func testPersistedAnthropicGroupLoadsAsClaude() throws {
        try withStoreURL { url in
            var legacy = AccountGroup(name: "Legacy", provider: "claude", memberKeys: ["a"])
            legacy.provider = "anthropic"
            let current = AccountGroup(name: "Current", provider: "claude", memberKeys: ["a", "b"])
            let data = try JSONEncoder().encode([legacy, current])
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"anthropic\""))
            try data.write(to: url)

            let store = AccountGroupStore(url: url)
            XCTAssertEqual(store.group(id: legacy.id)?.provider, "claude")
            XCTAssertEqual(store.groups(forProvider: " Anthropic ").map(\.id), [legacy.id, current.id])
            XCTAssertEqual(store.groups(forProvider: "claude").map(\.memberKeys), [["a"], ["b"]])
            XCTAssertEqual(store.group(containingMemberKey: "a", provider: "ANTHROPIC")?.id, legacy.id)
        }
    }

    func testGatewayGroupKeyPrefersCredentialName() {
        let unmanaged = GatewayAccount(id: "opaque", provider: "codex")
        let managed = GatewayAccount(
            id: "opaque", provider: "codex", email: nil, disabled: nil, success: nil, failed: nil,
            recentRequests: [], quota: nil, modelQuotas: [:], credentialName: "credential", authIndex: "index"
        )
        XCTAssertEqual(unmanaged.stableGroupKey, "opaque")
        XCTAssertEqual(managed.stableGroupKey, "credential")
    }

    func testReorderMembersBatchUpdatesMultipleGroupsAtomically() throws {
        try withStoreURL { url in
            var store = AccountGroupStore(url: url)
            let g1 = try XCTUnwrap(store.createGroup(name: "Primary", provider: "codex", memberKeys: ["a", "b"])?.group)
            let g2 = try XCTUnwrap(store.createGroup(name: "Secondary", provider: "codex", memberKeys: ["c", "d"])?.group)

            store.reorderMembersBatch([
                (groupID: g1.id, orderedMemberKeys: ["b", "a"]),
                (groupID: g2.id, orderedMemberKeys: ["d", "c"]),
            ])

            XCTAssertTrue(store.lastWriteSucceeded)
            let reloaded = AccountGroupStore(url: url)
            XCTAssertEqual(reloaded.group(id: g1.id)?.memberKeys, ["b", "a"])
            XCTAssertEqual(reloaded.group(id: g2.id)?.memberKeys, ["d", "c"])
        }
    }

    private func withStoreURL(_ body: (URL) throws -> Void) throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try body(url)
    }

    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("account-groups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return AppPaths.accountGroupsFile(supportDir: directory)
    }

    private func lockURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock")
    }

    private func fileMode(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap((attributes[.posixPermissions] as? NSNumber)?.intValue)
    }
}
