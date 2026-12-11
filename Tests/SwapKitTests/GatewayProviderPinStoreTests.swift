import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class GatewayProviderPinStoreTests: XCTestCase {
    private let primary = GatewayProviderPinRecord(memberKey: "primary", previousPriority: 2, pinnedPriority: 10)
    private let secondary = GatewayProviderPinRecord(memberKey: "secondary", previousPriority: 3, pinnedPriority: 11)

    func testPersistenceMergesStaleSnapshotsAcrossProvidersAndKeepsPrivateModes() throws {
        try withStoreURL { parentURL in
            let supportDir = parentURL.deletingLastPathComponent().appendingPathComponent("support", isDirectory: true)
            let url = AppPaths.gatewayProviderPinsFile(supportDir: supportDir)
            var first = GatewayProviderPinStore(url: url)
            var second = GatewayProviderPinStore(url: url)

            XCTAssertTrue(first.setRecord(primary, forProvider: " ANTHROPIC\n"))
            XCTAssertNil(second.record(forProvider: "claude"))
            XCTAssertTrue(second.setRecord(secondary, forProvider: " Antigravity "))
            XCTAssertNil(first.record(forProvider: "antigravity"))
            first.reload()

            let expected = ["claude": primary, "antigravity": secondary]
            XCTAssertEqual(first.pinsByProvider, expected)
            XCTAssertEqual(second.record(forProvider: " ANTHROPIC "), primary)
            XCTAssertEqual(GatewayProviderPinStore(url: url).pinsByProvider, expected)
            XCTAssertEqual(try fileMode(at: supportDir), 0o700)
            XCTAssertEqual(try fileMode(at: url), 0o600)
            XCTAssertEqual(try fileMode(at: lockURL(for: url)), 0o600)
            XCTAssertEqual(
                Set(try FileManager.default.contentsOfDirectory(atPath: supportDir.path)),
                Set([url.lastPathComponent, lockURL(for: url).lastPathComponent])
            )
        }
    }

    func testLoadNormalizesExistingProviderKeysAndPrefersAnExactCanonicalKey() throws {
        try withStoreURL { url in
            var pins = [" Anthropic ": primary, " ANTIGRAVITY ": secondary]
            try writeFixture(JSONEncoder().encode(pins), to: url)
            var store = GatewayProviderPinStore(url: url)
            XCTAssertEqual(store.pinsByProvider, ["claude": primary, "antigravity": secondary])

            pins["claude"] = secondary
            try writeFixture(JSONEncoder().encode(pins), to: url)
            store.reload()
            XCTAssertEqual(store.pinsByProvider, ["claude": secondary, "antigravity": secondary])
        }
    }

    func testSnapshotSymlinkRejectsReadAndWrite() throws {
        try withStoreURL { url in
            let target = url.deletingLastPathComponent().appendingPathComponent("target.json")
            let contents = try JSONEncoder().encode(["claude": primary])
            try writeFixture(contents, to: target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

            var store = GatewayProviderPinStore(url: url)
            XCTAssertTrue(store.pinsByProvider.isEmpty)
            XCTAssertFalse(store.setRecord(secondary, forProvider: "claude"))
            XCTAssertFalse(store.removeRecord(forProvider: "claude"))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), target.path)
            XCTAssertEqual(try Data(contentsOf: target), contents)
        }
    }

    func testLockSymlinkRejectsMutationAndPreservesTheSnapshot() throws {
        try withStoreURL { url in
            var store = GatewayProviderPinStore(url: url)
            XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
            let contents = try Data(contentsOf: url)
            let lock = lockURL(for: url)
            try FileManager.default.removeItem(at: lock)
            try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: url)

            XCTAssertFalse(store.setRecord(secondary, forProvider: "claude"))
            XCTAssertEqual(store.record(forProvider: "claude"), primary)
            XCTAssertEqual(try Data(contentsOf: url), contents)
        }
    }

    func testSupportDirectorySymlinkRejectsReadAndWrite() throws {
        try withStoreURL { url in
            let directory = url.deletingLastPathComponent()
            let contents = try JSONEncoder().encode(["claude": primary])
            try writeFixture(contents, to: url)
            let link = directory.appendingPathComponent("link", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)

            var store = GatewayProviderPinStore(url: AppPaths.gatewayProviderPinsFile(supportDir: link))
            XCTAssertTrue(store.pinsByProvider.isEmpty)
            XCTAssertFalse(store.setRecord(secondary, forProvider: "claude"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(for: url).path))
            XCTAssertEqual(try Data(contentsOf: url), contents)
        }
    }

    func testCorruptAndNonPrivateSnapshotsArePreserved() throws {
        try withStoreURL { url in
            var store = GatewayProviderPinStore(url: url)
            XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
            let corrupt = Data("{".utf8)
            try writeFixture(corrupt, to: url)

            store.reload()
            XCTAssertEqual(store.record(forProvider: "claude"), primary)
            XCTAssertFalse(store.removeIfMatches(memberKey: primary.memberKey, providerID: "claude"))
            XCTAssertEqual(try Data(contentsOf: url), corrupt)

            let nonPrivate = try JSONEncoder().encode(["claude": secondary])
            try writeFixture(nonPrivate, to: url, mode: 0o644)
            XCTAssertTrue(GatewayProviderPinStore(url: url).pinsByProvider.isEmpty)
            store.reload()
            XCTAssertEqual(store.record(forProvider: "claude"), primary)
            XCTAssertFalse(store.setRecord(primary, forProvider: "claude"))
            XCTAssertEqual(try Data(contentsOf: url), nonPrivate)
            XCTAssertEqual(try fileMode(at: url), 0o644)
        }
    }

    func testNonRegularSnapshotRejectsReadAndWrite() throws {
        try withStoreURL { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            var store = GatewayProviderPinStore(url: url)

            XCTAssertTrue(store.pinsByProvider.isEmpty)
            XCTAssertFalse(store.setRecord(primary, forProvider: "claude"))
            XCTAssertEqual(
                try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
                .typeDirectory
            )
        }
    }

    func testWriteFailureRetainsExistingSnapshotAndInMemoryRecord() throws {
        try withStoreURL { baseURL in
            let directory = baseURL.deletingLastPathComponent()
            let nameLimit = pathconf(directory.path, _PC_NAME_MAX)
            guard nameLimit > 20 else { throw XCTSkip("Could not determine the maximum filename length") }
            let url = directory.appendingPathComponent(String(repeating: "a", count: nameLimit - 10))
            let contents = try JSONEncoder().encode(["claude": primary])
            try writeFixture(contents, to: url)
            var store = GatewayProviderPinStore(url: url)

            XCTAssertFalse(store.setRecord(secondary, forProvider: "claude"))
            XCTAssertEqual(store.record(forProvider: "claude"), primary)
            XCTAssertEqual(try Data(contentsOf: url), contents)
            XCTAssertEqual(try fileMode(at: lockURL(for: url)), 0o600)
        }
    }

    func testConditionalRemovalUsesLatestRecordAndLeavesOtherProvidersIntact() throws {
        try withStoreURL { url in
            var first = GatewayProviderPinStore(url: url)
            XCTAssertTrue(first.setRecord(primary, forProvider: "claude"))
            XCTAssertTrue(first.setRecord(primary, forProvider: "antigravity"))
            var stale = GatewayProviderPinStore(url: url)

            XCTAssertTrue(first.setRecord(secondary, forProvider: "claude"))
            XCTAssertTrue(stale.removeIfMatches(memberKey: primary.memberKey, providerID: "anthropic"))
            XCTAssertEqual(stale.record(forProvider: "claude"), secondary)
            XCTAssertTrue(stale.removeIfMatches(memberKey: secondary.memberKey, providerID: " ANTHROPIC "))
            XCTAssertEqual(GatewayProviderPinStore(url: url).pinsByProvider, ["antigravity": primary])

            XCTAssertTrue(first.removeRecord(forProvider: " ANTIGRAVITY "))
            stale.reload()
            XCTAssertTrue(stale.pinsByProvider.isEmpty)
        }
    }

    func testContendedWriterLockReturnsWithinOneSecond() throws {
        try withStoreURL { url in
            var store = GatewayProviderPinStore(url: url)
            XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
            let fd = Darwin.open(lockURL(for: url).path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { return XCTFail("Could not open the pin writer lock") }
            let lockFile = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("Could not hold the pin writer lock") }
            // Release eventually so a regression to blocking flock still fails the test promptly.
            let fallbackUnlock = DispatchSource.makeTimerSource()
            fallbackUnlock.setEventHandler { _ = flock(lockFile.fileDescriptor, LOCK_UN) }
            fallbackUnlock.schedule(deadline: .now() + .milliseconds(1_250))
            fallbackUnlock.activate()
            defer {
                fallbackUnlock.cancel()
                _ = flock(fd, LOCK_UN)
            }

            let clock = ContinuousClock()
            let started = clock.now
            XCTAssertFalse(store.setRecord(secondary, forProvider: "claude"))
            XCTAssertLessThan(started.duration(to: clock.now), .seconds(1))
            XCTAssertEqual(GatewayProviderPinStore(url: url).record(forProvider: "claude"), primary)
        }
    }

    func testInMemoryStoreUpdatesAndRetainsPinsOnReload() {
        var store = GatewayProviderPinStore(url: nil)
        XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
        store.reload()
        XCTAssertEqual(store.record(forProvider: "anthropic"), primary)
        XCTAssertTrue(store.removeRecord(forProvider: "anthropic"))
        XCTAssertTrue(store.pinsByProvider.isEmpty)
    }

    func testVerifiedPinRequiresTheSavedPriorityAndStrictLeadWithinTheProvider() {
        var store = GatewayProviderPinStore(url: nil)
        XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
        let peers = [
            account("peer", provider: " CLAUDE ", priority: 9),
            account("disabled-peer", priority: 50, disabled: true),
            account("foreign-peer", provider: "antigravity", priority: 100)
        ]

        for priority in [10, 11] {
            let target = account(primary.memberKey, provider: "Anthropic", priority: priority)
            XCTAssertEqual(
                store.verifiedPinnedMemberKey(forProvider: " ANTHROPIC ", in: peers + [target]),
                primary.memberKey
            )
        }
        XCTAssertNil(store.verifiedPinnedMemberKey(forProvider: "antigravity", in: peers))
    }

    func testVerifiedPinRejectsUnavailableTargetsAndNonLeadingPriorities() {
        var store = GatewayProviderPinStore(url: nil)
        XCTAssertTrue(store.setRecord(primary, forProvider: "claude"))
        let target = account(primary.memberKey, priority: 10)

        XCTAssertNil(store.verifiedPinnedMemberKey(forProvider: "claude", in: []))
        let invalidTargets = [
            account(primary.memberKey, priority: 10, disabled: true),
            account(primary.memberKey, priority: 10, managed: false),
            account(primary.memberKey, priority: 9),
            account(primary.memberKey, priority: nil),
            account(primary.memberKey, provider: "antigravity", priority: 10)
        ]
        for invalidTarget in invalidTargets {
            XCTAssertNil(store.verifiedPinnedMemberKey(forProvider: "claude", in: [invalidTarget]))
        }
        for peerPriority in [10, 11] {
            let enabledPeer = account("peer", priority: peerPriority, managed: false)
            XCTAssertNil(store.verifiedPinnedMemberKey(forProvider: "claude", in: [target, enabledPeer]))
        }
    }

    func testNextPinnedPriorityRaisesPriorityAboveEnabledPeersAndKeepsExistingLead() {
        let peer = account("peer", priority: 7, managed: false)
        let disabledPeer = account("disabled", priority: 100, disabled: true)
        let unranked = account("target", priority: nil)
        let leader = account("target", priority: 12)
        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: unranked, in: [peer, disabledPeer], replacing: nil), 8
        )
        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: leader, in: [leader, peer, disabledPeer], replacing: nil), 12
        )
        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: unranked, in: [disabledPeer], replacing: nil), 1
        )
    }

    func testNextPinnedPriorityUsesReplacedPeersRestoredPriority() {
        let target = account("target", priority: 3)
        let formerPin = account(primary.memberKey, priority: 10)
        let peer = account("peer", priority: 1)

        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: target, in: [formerPin, peer], replacing: primary), 3
        )
        let restored = GatewayProviderPinRecord(memberKey: primary.memberKey, previousPriority: 6, pinnedPriority: 10)
        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: target, in: [formerPin, peer], replacing: restored), 7
        )
    }

    func testNextPinnedPriorityReturnsNilWhenItCannotRaiseAboveTheCap() {
        let cap = GatewayProviderPinStore.maxPinPriority
        let unranked = account("target", priority: nil)
        let target = account("target", priority: cap)
        let belowCap = account("peer", priority: cap - 1)
        let atCap = account("peer", priority: cap)
        let aboveCapLeader = account("target", priority: cap + 1)

        XCTAssertEqual(GatewayProviderPinStore.nextPinnedPriority(for: unranked, in: [belowCap], replacing: nil), cap)
        XCTAssertNil(GatewayProviderPinStore.nextPinnedPriority(for: target, in: [atCap], replacing: nil))
        XCTAssertEqual(
            GatewayProviderPinStore.nextPinnedPriority(for: aboveCapLeader, in: [atCap], replacing: nil), cap + 1
        )
    }

    private func account(
        _ memberKey: String,
        provider: String = "claude",
        priority: Int?,
        disabled: Bool? = nil,
        managed: Bool = true
    ) -> GatewayAccount {
        GatewayAccount(
            id: managed ? "id-\(memberKey)" : memberKey, provider: provider, email: nil, disabled: disabled,
            success: nil, failed: nil, recentRequests: [], quota: nil, modelQuotas: [:],
            priority: priority, credentialName: managed ? memberKey : nil, authIndex: nil
        )
    }

    private func withStoreURL(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gateway-provider-pins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(AppPaths.gatewayProviderPinsFile(supportDir: directory))
    }

    private func writeFixture(_ contents: Data, to url: URL, mode: Int = 0o600) throws {
        try contents.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func lockURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock")
    }

    private func fileMode(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap((attributes[.posixPermissions] as? NSNumber)?.intValue)
    }
}
