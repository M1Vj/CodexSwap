import AppKit
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class GatewayMenuPresentationTests: XCTestCase {
    func testGivenRemoveActionWhenConfirmationIsDeclinedThenNoMutationRuns() async {
        let account = GatewayAccount(id: "fixture", provider: "codex", email: "sample@example.test")
        let command = GatewayMenuAccountCommand(action: .remove, account: account)
        var confirmation: String?
        var calls = 0
        await command.run(confirmRemoval: { confirmation = $0; return false }) { _, _ in calls += 1 }
        XCTAssertEqual(confirmation, "Codex · sample@example.test")
        XCTAssertEqual(calls, 0)

        await command.run(confirmRemoval: { _ in true }) { action, target in
            XCTAssertEqual(action, .remove)
            XCTAssertEqual(target, account)
            calls += 1
        }
        XCTAssertEqual(calls, 1)
    }

    func testGivenAccountStatusWhenBuildingControlsThenEnableOrDisableMatchesState() {
        XCTAssertEqual(GatewayMenuAccountAction.available(for: .init(id: "a", provider: "codex", disabled: false)),
                       [.setDisabled(true), .refresh, .remove])
        XCTAssertEqual(GatewayMenuAccountAction.available(for: .init(id: "b", provider: "codex", disabled: true)),
                       [.setDisabled(false), .refresh, .remove])
    }

    func testPriorityActionIsAvailableForNonCodexProvidersWhenRequested() {
        for provider in ["antigravity", "claude"] {
            let account = GatewayAccount(id: provider, provider: provider, disabled: false)
            XCTAssertEqual(GatewayMenuAccountAction.available(for: account, showsPriority: true),
                           [.setDisabled(true), .setPriority, .refresh, .remove], provider)
            XCTAssertFalse(GatewayMenuAccountAction.available(for: account).contains(.setPriority), provider)
        }
    }

    func testProviderSelectionPrefersLiveDeltaThenPinThenRecentRequestThenEligibleRank() {
        let now = Date(timeIntervalSince1970: 72_000)
        let paused = providerAccount("paused", provider: "claude", priority: 100, disabled: true)
        let ranked = providerAccount("ranked", provider: "claude", priority: 30)
        let recent = providerAccount("recent", provider: "anthropic", priority: 20, success: 3, recentRequests: [
            GatewayRequestBucket(time: "19:00-19:10", success: 0, failed: 0),
            GatewayRequestBucket(time: "19:10-19:20", success: 3, failed: 0),
        ])
        let deltaBefore = providerAccount("delta", provider: "claude", priority: 10)
        let deltaAfter = providerAccount("delta", provider: "claude", priority: 10, success: 1, recentRequests: [
            GatewayRequestBucket(time: "19:00-19:10", success: 1, failed: 0),
            GatewayRequestBucket(time: "19:10-19:20", success: 0, failed: 0),
        ])
        let activeAccounts = [paused, ranked, recent, deltaAfter]
        var tracker = GatewayActiveAccountTracker()
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: [paused, ranked, recent, deltaBefore]))
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: activeAccounts))

        XCTAssertEqual(
            tracker.resolveGateway(providerID: " Claude ", accounts: activeAccounts, pinnedMemberKey: ranked.stableGroupKey, now: now),
            GatewayActiveAccountSelection(alias: deltaAfter.stableGroupKey, source: .lastRouted)
        )
        XCTAssertEqual(
            tracker.resolveGateway(providerID: "claude", accounts: activeAccounts, pinnedMemberKey: deltaAfter.stableGroupKey, now: now),
            GatewayActiveAccountSelection(alias: deltaAfter.stableGroupKey, source: .pinned)
        )
        XCTAssertEqual(
            tracker.resolveGateway(providerID: "claude", accounts: activeAccounts, pinnedMemberKey: nil, now: now),
            GatewayActiveAccountSelection(alias: deltaAfter.stableGroupKey, source: .lastRouted)
        )
        XCTAssertEqual(
            coldTrackerSelection(accounts: activeAccounts, pinnedMemberKey: ranked.stableGroupKey, now: now),
            GatewayActiveAccountSelection(alias: ranked.stableGroupKey, source: .pinned)
        )

        var coldTracker = GatewayActiveAccountTracker()
        coldTracker.observeGatewaySnapshot(.init(status: .reachable, accounts: activeAccounts))
        XCTAssertEqual(
            coldTracker.resolveGateway(providerID: "claude", accounts: activeAccounts, pinnedMemberKey: nil, now: now),
            GatewayActiveAccountSelection(alias: recent.stableGroupKey, source: .lastRouted)
        )
        XCTAssertEqual(
            coldTracker.resolveGateway(
                providerID: "claude", accounts: [deltaBefore, paused, ranked], pinnedMemberKey: paused.stableGroupKey, now: now
            ),
            GatewayActiveAccountSelection(alias: ranked.stableGroupKey, source: .nextInRotation)
        )
    }

    func testProviderSelectionKeepsCodexClaudeAndAntigravityActivityIsolated() {
        let providers = ["codex", "claude", "antigravity"]
        let topAccounts = providers.map { providerAccount("top", provider: $0, priority: 2) }
        let idlePeers = providers.map { providerAccount("peer", provider: $0, priority: 1) }
        let activePeers = providers.map { providerAccount("peer", provider: $0, priority: 1, success: 1) }
        let baseline = topAccounts + idlePeers
        let claudeRouted = topAccounts + [idlePeers[0], activePeers[1], idlePeers[2]]
        var tracker = GatewayActiveAccountTracker()
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: baseline))
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: claudeRouted))
        for (index, provider) in providers.enumerated() {
            let expected = provider == "claude"
                ? GatewayActiveAccountSelection(alias: idlePeers[index].stableGroupKey, source: .lastRouted)
                : GatewayActiveAccountSelection(alias: topAccounts[index].stableGroupKey, source: .nextInRotation)
            XCTAssertEqual(tracker.resolveGateway(providerID: provider, accounts: claudeRouted, pinnedMemberKey: nil), expected)
        }

        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: topAccounts + activePeers))
        tracker.notePinnedMember(topAccounts[1].stableGroupKey, forProvider: "Anthropic")
        tracker.notePinnedMember(nil, forProvider: "claude")
        for (index, provider) in providers.enumerated() {
            let expected = provider == "claude"
                ? GatewayActiveAccountSelection(alias: topAccounts[index].stableGroupKey, source: .nextInRotation)
                : GatewayActiveAccountSelection(alias: idlePeers[index].stableGroupKey, source: .lastRouted)
            XCTAssertEqual(tracker.resolveGateway(providerID: provider, accounts: baseline, pinnedMemberKey: nil), expected)
        }
    }

    private func coldTrackerSelection(
        accounts: [GatewayAccount], pinnedMemberKey: String?, ineligibleMemberKeys: Set<String> = [], now: Date
    ) -> GatewayActiveAccountSelection {
        var tracker = GatewayActiveAccountTracker()
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: accounts))
        return tracker.resolveGateway(
            providerID: "claude", accounts: accounts, pinnedMemberKey: pinnedMemberKey,
            ineligibleMemberKeys: ineligibleMemberKeys, now: now
        )
    }

    func testProviderSelectionSkipsIneligibleAccountsForPinRecentAndRotation() {
        let now = Date(timeIntervalSince1970: 72_000)
        let exhaustedTop = providerAccount("exhausted", provider: "claude", priority: 50)
        let needsLoginRecent = providerAccount("login", provider: "claude", priority: 40, success: 4, recentRequests: [
            GatewayRequestBucket(time: "19:10-19:20", success: 4, failed: 0),
        ])
        let healthy = providerAccount("healthy", provider: "claude", priority: 10)
        let accounts = [exhaustedTop, needsLoginRecent, healthy]
        let ineligible: Set<String> = [exhaustedTop.stableGroupKey, needsLoginRecent.stableGroupKey]

        XCTAssertEqual(
            coldTrackerSelection(accounts: accounts, pinnedMemberKey: nil, now: now),
            GatewayActiveAccountSelection(alias: needsLoginRecent.stableGroupKey, source: .lastRouted)
        )
        XCTAssertEqual(
            coldTrackerSelection(accounts: accounts, pinnedMemberKey: nil, ineligibleMemberKeys: ineligible, now: now),
            GatewayActiveAccountSelection(alias: healthy.stableGroupKey, source: .nextInRotation)
        )
        XCTAssertEqual(
            coldTrackerSelection(
                accounts: accounts, pinnedMemberKey: exhaustedTop.stableGroupKey, ineligibleMemberKeys: ineligible, now: now
            ),
            GatewayActiveAccountSelection(alias: healthy.stableGroupKey, source: .nextInRotation)
        )
        XCTAssertEqual(
            coldTrackerSelection(
                accounts: accounts, pinnedMemberKey: healthy.stableGroupKey, ineligibleMemberKeys: ineligible, now: now
            ),
            GatewayActiveAccountSelection(alias: healthy.stableGroupKey, source: .pinned)
        )
        XCTAssertEqual(
            coldTrackerSelection(
                accounts: accounts, pinnedMemberKey: exhaustedTop.stableGroupKey,
                ineligibleMemberKeys: ineligible.union([healthy.stableGroupKey]), now: now
            ),
            GatewayActiveAccountSelection(alias: nil, source: nil)
        )
        XCTAssertEqual(
            coldTrackerSelection(accounts: [], pinnedMemberKey: nil, now: now),
            GatewayActiveAccountSelection(alias: nil, source: nil)
        )
    }

    func testProviderSelectionReportsLiveFailoverAwayFromExhaustedPin() {
        let now = Date(timeIntervalSince1970: 72_000)
        let pinnedBefore = providerAccount("pinned", provider: "claude", priority: 90, success: 7)
        let backupBefore = providerAccount("backup", provider: "anthropic", priority: 10, success: 2)
        let backupAfter = providerAccount("backup", provider: "anthropic", priority: 10, success: 5)
        var tracker = GatewayActiveAccountTracker()
        tracker.notePinnedMember(pinnedBefore.stableGroupKey, forProvider: "claude")
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: [pinnedBefore, backupBefore]))
        XCTAssertEqual(
            tracker.resolveGateway(
                providerID: "claude", accounts: [pinnedBefore, backupBefore], pinnedMemberKey: pinnedBefore.stableGroupKey, now: now
            ),
            GatewayActiveAccountSelection(alias: pinnedBefore.stableGroupKey, source: .pinned)
        )

        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: [pinnedBefore, backupAfter]))
        for ineligible in [Set<String>(), [pinnedBefore.stableGroupKey], [pinnedBefore.stableGroupKey, backupAfter.stableGroupKey]] {
            XCTAssertEqual(
                tracker.resolveGateway(
                    providerID: "Anthropic", accounts: [pinnedBefore, backupAfter],
                    pinnedMemberKey: pinnedBefore.stableGroupKey, ineligibleMemberKeys: ineligible, now: now
                ),
                GatewayActiveAccountSelection(alias: backupAfter.stableGroupKey, source: .lastRouted),
                "\(ineligible)"
            )
        }

        tracker.notePinnedMember(backupAfter.stableGroupKey, forProvider: "claude")
        XCTAssertEqual(
            tracker.resolveGateway(
                providerID: "claude", accounts: [pinnedBefore, backupAfter],
                pinnedMemberKey: backupAfter.stableGroupKey, ineligibleMemberKeys: [pinnedBefore.stableGroupKey], now: now
            ),
            GatewayActiveAccountSelection(alias: backupAfter.stableGroupKey, source: .pinned)
        )
    }

    func testMixedAnthropicAndClaudeAccountsMergeIntoOneClaudeTabAndTracker() {
        let legacy = providerAccount("legacy", provider: "Anthropic", priority: 5)
        let current = providerAccount("current", provider: "claude", priority: 1, success: 1)
        let paused = providerAccount("paused", provider: " anthropic ", priority: 9, disabled: true)
        let codex = GatewayAccount(id: "gateway-codex", provider: "Codex", disabled: false)
        let snapshot = GatewaySnapshot(status: .reachable, accounts: [legacy, codex, current, paused])

        let tabs = GatewayMenuPresentation.providerTabs(codexAccounts: [], gatewaySnapshot: snapshot)
        XCTAssertEqual(tabs.map { $0.providerID }, ["codex", "claude"])
        XCTAssertEqual(tabs.map { $0.title }, ["Codex", "Claude"])
        XCTAssertEqual(tabs.map { $0.totalCount }, [1, 3])
        XCTAssertEqual(tabs.map { $0.activeCount }, [1, 2])

        let currentBefore = providerAccount("current", provider: "claude", priority: 1)
        var tracker = GatewayActiveAccountTracker()
        tracker.observeGatewaySnapshot(.init(status: .reachable, accounts: [legacy, codex, currentBefore, paused]))
        tracker.observeGatewaySnapshot(snapshot)
        for providerID in ["claude", "anthropic", " Anthropic "] {
            XCTAssertEqual(
                tracker.resolveGateway(providerID: providerID, accounts: snapshot.accounts, pinnedMemberKey: legacy.stableGroupKey),
                GatewayActiveAccountSelection(alias: current.stableGroupKey, source: .lastRouted),
                providerID
            )
        }
        XCTAssertEqual(
            tracker.resolveGateway(providerID: "codex", accounts: snapshot.accounts, pinnedMemberKey: nil),
            GatewayActiveAccountSelection(alias: codex.stableGroupKey, source: .nextInRotation)
        )
    }

    func testReplacingProviderPinRestoresPrioritiesInReverseOrderWhenStoreWriteFails() async {
        let oldPinned = providerAccount("old", provider: "claude", priority: 9)
        let target = providerAccount("new", provider: "anthropic", priority: 2)
        let existingRecord = GatewayProviderPinRecord(
            memberKey: oldPinned.stableGroupKey, previousPriority: 4, pinnedPriority: 9
        )
        let snapshot = GatewaySnapshot(status: .reachable, accounts: [oldPinned, target])

        for failsRollback in [false, true] {
            let calls = ProviderPinActionLog()
            let model = GatewayViewModel(
                runtime: GatewayRuntime(.running, connection: snapshot),
                actions: GatewayViewModelActions(
                    refreshAccounts: { await calls.record("refresh") },
                    clearSessionAffinity: { _ in
                        await calls.record("clear affinity")
                        return 0
                    },
                    setPriority: { priority, account in
                        await calls.record("\(account.stableGroupKey):\(priority)")
                        if failsRollback, account == target, priority == 2 { throw GatewayError.unavailable }
                    }
                )
            )
            let result = await model.applyGatewayProviderPinToggle(
                providerID: " Anthropic ",
                memberKey: target.stableGroupKey,
                existingRecord: existingRecord,
                fetchLiveSnapshot: { snapshot }
            ) { proposedRecord in
                XCTAssertTrue(model.accountOperationInFlight)
                XCTAssertEqual(proposedRecord, GatewayProviderPinRecord(
                    memberKey: target.stableGroupKey, previousPriority: 2, pinnedPriority: 5
                ))
                return false
            }
            guard case .failure(let error) = result else {
                XCTFail("The pin succeeded even though the store rejected it")
                continue
            }
            XCTAssertTrue(error.message.contains("Couldn’t save the gateway account pin"))
            XCTAssertEqual(error.rollbackFailed, failsRollback)
            XCTAssertEqual(error.message.contains("could not be rolled back"), failsRollback)
            let recorded = await calls.values
            XCTAssertEqual(recorded, [
                "\(oldPinned.stableGroupKey):4", "\(target.stableGroupKey):5",
                "\(target.stableGroupKey):2", "\(oldPinned.stableGroupKey):9", "refresh",
            ])
            XCTAssertFalse(model.accountOperationInFlight)
        }
    }

    private actor ProviderPinActionLog {
        private(set) var values: [String] = []

        func record(_ value: String) { values.append(value) }
    }

    private func providerAccount(
        _ id: String, provider: String, priority: Int, disabled: Bool = false, success: Int = 0,
        recentRequests: [GatewayRequestBucket] = []
    ) -> GatewayAccount {
        GatewayAccount(
            id: "\(provider):\(id)", provider: provider, email: "\(provider)-\(id)@example.test", disabled: disabled,
            success: success, failed: 0, recentRequests: recentRequests, quota: nil, modelQuotas: [:],
            priority: priority, credentialName: "\(provider)-\(id).json", authIndex: nil
        )
    }

    func testUnconfiguredAndUnreachableEachShowASingleWarningLine() {
        for (status, title) in [
            (GatewayStatus.notConfigured, "⚠ Providers · Not configured"),
            (.unreachable, "⚠ Providers · Unreachable"),
        ] {
            let presentation = GatewayMenuPresentation(GatewaySnapshot(status: status))
            let menu = NSMenu()
            presentation.append(to: menu)
            XCTAssertEqual(menu.items.count, 1)
            XCTAssertEqual(menu.items.first?.title, title)
            XCTAssertEqual(menu.items.first?.isEnabled, false)
            XCTAssertNil(menu.items.first?.submenu)
        }
    }

    func testReachableVersionAndProviderGroupsAreInlineForSixAccounts() {
        let accounts = (0..<6).map {
            GatewayAccount(id: String($0), provider: $0.isMultiple(of: 2) ? "codex" : "claude")
        }
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .reachable, version: "8.0.4", accounts: accounts))
        XCTAssertEqual(presentation.title, "Providers · Reachable · 8.0.4")
        XCTAssertEqual(presentation.groups.map(\.provider), ["claude", "codex"])
        XCTAssertFalse(presentation.collapsed)
        let menu = NSMenu()
        presentation.append(to: menu)
        XCTAssertEqual(menu.items.count, 9)
        XCTAssertNil(menu.items.first?.submenu)
    }

    func testSevenAccountsCollapseIntoTheProvidersSubmenu() {
        let accounts = (0..<7).map { GatewayAccount(id: String($0), provider: "antigravity") }
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .reachable, accounts: accounts))
        let menu = NSMenu()
        presentation.append(to: menu)
        XCTAssertTrue(presentation.collapsed)
        XCTAssertEqual(menu.items.count, 1)
        XCTAssertEqual(menu.items.first?.submenu?.items.count, 8)
    }

    func testProviderTabsUseProviderOrderAndCountOnlyUnarchivedCodexAccounts() {
        let codexAccounts = [
            Account(alias: "active"), Account(alias: "paused", routingEnabled: false),
            Account(alias: "archived", archivedAt: Date(timeIntervalSince1970: 1)),
        ]
        let gatewayAccounts = [
            GatewayAccount(id: "zeta", provider: "zeta-plugin", disabled: true),
            GatewayAccount(id: "gravity", provider: "antigravity", disabled: false),
            GatewayAccount(id: "gateway-codex", provider: "codex", disabled: false),
            GatewayAccount(id: "claude-paused", provider: "claude", disabled: true),
            GatewayAccount(id: "alpha", provider: "alpha-plugin", disabled: false),
            GatewayAccount(id: "claude-active", provider: "claude", disabled: false),
        ]
        let tabs = GatewayMenuPresentation.providerTabs(
            codexAccounts: codexAccounts, gatewaySnapshot: GatewaySnapshot(status: .reachable, accounts: gatewayAccounts)
        )

        XCTAssertEqual(tabs.map { $0.providerID }, ["codex", "claude", "antigravity", "alpha-plugin", "zeta-plugin"])
        XCTAssertEqual(tabs.map { $0.title }, ["Codex", "Claude", "Antigravity", "alpha-plugin", "zeta-plugin"])
        XCTAssertEqual(tabs.map { $0.totalCount }, [2, 2, 1, 1, 1])
        XCTAssertEqual(tabs.map { $0.activeCount }, [1, 1, 1, 1, 0])
    }

    func testUnreachableGatewayOmitsCachedProviderTabsAndKeepsCodexRoster() {
        let snapshot = GatewaySnapshot(status: .unreachable, accounts: [
            GatewayAccount(id: "cached-claude", provider: "claude"),
            GatewayAccount(id: "cached-codex", provider: "codex"),
        ])
        let tabs = GatewayMenuPresentation.providerTabs(codexAccounts: [Account(alias: "local")], gatewaySnapshot: snapshot)
        XCTAssertEqual(tabs.map { $0.providerID }, ["codex"])
        XCTAssertEqual(tabs.map { $0.totalCount }, [1])
        XCTAssertEqual(tabs.map { $0.activeCount }, [1])

        let empty = GatewayMenuPresentation.providerTabs(codexAccounts: [], gatewaySnapshot: snapshot)
        XCTAssertEqual(empty.map { $0.providerID }, ["codex"])
        XCTAssertEqual(empty.map { $0.totalCount }, [0])
        XCTAssertEqual(empty.map { $0.activeCount }, [0])
    }

    func testReachableGatewaySuppliesCodexTabCountsWithoutActiveLocalAccounts() {
        let snapshot = GatewaySnapshot(status: .reachable, accounts: [
            GatewayAccount(id: "gateway-codex", provider: "CODEX", disabled: false),
            GatewayAccount(id: "gateway-codex-paused", provider: "codex", disabled: true),
            GatewayAccount(id: "claude", provider: "claude", disabled: false),
        ])
        let localRosters: [[Account]] = [
            [],
            [Account(alias: "archived", archivedAt: Date(timeIntervalSince1970: 1))],
            [Account(alias: "paused", routingEnabled: false)],
        ]
        for codexAccounts in localRosters {
            let tabs = GatewayMenuPresentation.providerTabs(codexAccounts: codexAccounts, gatewaySnapshot: snapshot)

            XCTAssertEqual(tabs.map { $0.providerID }, ["codex", "claude"])
            XCTAssertEqual(tabs.map { $0.totalCount }, [2, 1])
            XCTAssertEqual(tabs.map { $0.activeCount }, [1, 1])
        }
    }

    func testQuotaMeterRequiresRecentTimestampAndShowsObservedFreshness() {
        let now = Date(timeIntervalSince1970: 30_000)
        let fresh = GatewayQuota(observedAt: now.addingTimeInterval(-180), usedPercentByWindow: ["primary": 37.5])
        let stale = GatewayQuota(observedAt: now.addingTimeInterval(-901), usedPercentByWindow: ["primary": 90])
        let account = GatewayAccount(id: "sample", provider: "codex", quota: stale, modelQuotas: ["sample": fresh])
        let old = GatewayAccount(id: "old", provider: "codex", quota: stale)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(account, now: now).percent, 37.5)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(account, now: now).freshness, "Updated 3m ago")
        XCTAssertNil(GatewayMenuPresentation.quotaSummary(old, now: now).percent)
        XCTAssertEqual(GatewayMenuPresentation.quotaSummary(old, now: now).freshness, "No recent quota data")
    }

    func testFreshClaudeAndCodexQuotasProjectFiveHourBeforeWeeklyUsage() {
        let now = Date(timeIntervalSince1970: 30_000)
        let observedAt = now.addingTimeInterval(-899)
        let claude = GatewayAccount(id: "claude", provider: "claude", quota: GatewayQuota(
            observedAt: observedAt, usedPercentByWindow: ["7d": 64, "5h": 21.5]
        ))
        let codex = GatewayAccount(id: "codex", provider: "codex", modelQuotas: ["model": GatewayQuota(
            observedAt: observedAt, usedPercentByWindow: ["secondary": 75, "primary": 32]
        )])

        XCTAssertEqual(GatewayMenuPresentation.usageWindows(for: claude, now: now), [
            UsageWindow(label: "5h", usedPercent: 22, windowSeconds: 18_000, resetAt: nil),
            UsageWindow(label: "Weekly", usedPercent: 64, windowSeconds: 604_800, resetAt: nil),
        ])
        XCTAssertEqual(GatewayMenuPresentation.usageWindows(for: codex, now: now), [
            UsageWindow(label: "5h", usedPercent: 32, windowSeconds: 18_000, resetAt: nil),
            UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800, resetAt: nil),
        ])
    }

    private let quotaNow = Date(timeIntervalSince1970: 30_000)

    private func quotaBucket(
        _ id: String, _ label: String, _ used: Int, seconds: Int? = nil, resetAt: Date? = nil,
        scope: GatewayProviderQuotaScope = .modelScoped
    ) -> GatewayProviderQuotaBucket {
        .init(id: id, label: label, usedPercent: used, windowSeconds: seconds, resetAt: resetAt, scope: scope)
    }

    private func liveQuota(
        for account: GatewayAccount, _ buckets: [GatewayProviderQuotaBucket] = [],
        state: GatewayProviderQuotaState = .measured, age: TimeInterval = 0, cooldownUntil: Date? = nil
    ) -> GatewayProviderQuotaSnapshot {
        .init(memberKey: account.stableGroupKey, providerID: account.provider, state: state,
              buckets: buckets, fetchedAt: quotaNow.addingTimeInterval(-age), cooldownUntil: cooldownUntil)
    }

    func testClaudeLiveWindowsOrderAndCompactPairKeepAccountWideSlots() {
        let account = GatewayAccount(id: "claude", provider: "claude", quota: .init(
            observedAt: quotaNow, usedPercentByWindow: ["5h": 12, "7d": 24]
        ))
        let sonnet = quotaBucket("seven_day_sonnet", "Sonnet", 100, seconds: 604_800)
        let opus = quotaBucket("seven_day_opus", "Opus", 82, seconds: 604_800)
        let weekly = quotaBucket("seven_day", "Weekly", 63, seconds: 604_800, scope: .accountWide)
        let fiveHour = quotaBucket("five_hour", "5h", 41, seconds: 18_000, scope: .accountWide)
        let quota = liveQuota(for: account, [sonnet, weekly, fiveHour, opus])
        let windows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: quota, now: quotaNow)

        XCTAssertEqual(windows.map(\.label), ["5h", "Weekly", "Sonnet", "Opus"])
        XCTAssertEqual(windows.map(\.usedPercent), [41, 63, 100, 82])
        let pair = GatewayMenuPresentation.compactQuotaPair(for: "claude", windows: windows, liveQuota: quota, now: quotaNow)
        XCTAssertEqual(pair.primary?.label, "5h")
        XCTAssertEqual(pair.secondary?.label, "Weekly")

        let withoutWeekly = liveQuota(for: account, [opus, fiveHour, sonnet])
        let onlyWeekly = liveQuota(for: account, [opus, weekly, sonnet])
        let partialCases: [(GatewayProviderQuotaSnapshot, String?, String?)] = [
            (withoutWeekly, "5h", nil), (onlyWeekly, nil, "Weekly"),
        ]
        for (partial, primary, secondary) in partialCases {
            let partialWindows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: partial, now: quotaNow)
            let partialPair = GatewayMenuPresentation.compactQuotaPair(
                for: "claude", windows: partialWindows, liveQuota: partial, now: quotaNow
            )
            XCTAssertEqual(partialPair.primary?.label, primary)
            XCTAssertEqual(partialPair.secondary?.label, secondary)
        }

        let stale = liveQuota(for: account, [sonnet, weekly, fiveHour, opus], age: 1_200)
        for fallback in [stale, nil] {
            let passive = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: fallback, now: quotaNow)
            XCTAssertEqual(passive.map(\.label), ["5h", "Weekly"])
            XCTAssertEqual(passive.map(\.usedPercent), [12, 24])
        }
    }

    func testAntigravityLiveWindowsAndCompactPairOrderByUtilizationResetLabelAndID() {
        let account = GatewayAccount(id: "antigravity", provider: "antigravity")
        let earlier = quotaNow.addingTimeInterval(300)
        let later = quotaNow.addingTimeInterval(600)
        let low = quotaBucket("low", "Low", 10, resetAt: earlier)
        let high = quotaBucket("high", "High", 100, resetAt: later)
        let zulu = quotaBucket("z", "Zulu", 90, resetAt: earlier)
        let beta = quotaBucket("b", "Beta", 90, resetAt: later)
        let unknownReset = quotaBucket("no-reset", "Aardvark", 90)
        let alphaB = quotaBucket("alpha-b", "Alpha", 90, seconds: 3600, resetAt: earlier)
        let alphaA = quotaBucket("alpha-a", "Alpha", 90, seconds: 7200, resetAt: earlier)
        let quota = liveQuota(for: account, [low, zulu, beta, alphaB, high, unknownReset, alphaA])
        let windows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: quota, now: quotaNow)

        XCTAssertEqual(windows.map(\.label), ["Low", "Zulu", "Beta", "Alpha", "High", "Aardvark", "Alpha"])
        let pair = GatewayMenuPresentation.compactQuotaPair(for: "antigravity", windows: windows, liveQuota: quota, now: quotaNow)
        XCTAssertEqual(pair.primary?.label, "High")
        XCTAssertEqual(pair.secondary?.label, "Alpha")
        XCTAssertEqual(pair.secondary?.windowSeconds, 7200)
        XCTAssertEqual(pair.secondary?.resetAt, earlier)

        for buckets in [[low], []] {
            let snapshot = liveQuota(for: account, buckets)
            let projected = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: snapshot, now: quotaNow)
            let compact = GatewayMenuPresentation.compactQuotaPair(
                for: "antigravity", windows: projected, liveQuota: snapshot, now: quotaNow
            )
            XCTAssertEqual(compact.primary?.label, buckets.first?.label)
            XCTAssertNil(compact.secondary)
        }
    }

    func testClaudeCollapseAndRecoveryDependOnAccountWideWeeklyQuotaOrLogin() {
        let account = GatewayAccount(id: "claude", provider: "claude")
        let sonnet = quotaBucket("seven_day_sonnet", "Sonnet", 100, seconds: 604_800)
        let depleted = quotaBucket("seven_day", "Weekly", 100, seconds: 604_800, scope: .accountWide)
        let available = quotaBucket("seven_day", "Weekly", 99, seconds: 604_800, scope: .accountWide)
        let cases = [
            (liveQuota(for: account, [depleted]), true, false),
            (liveQuota(for: account, [sonnet, available]), false, true),
            (liveQuota(for: account, [sonnet]), false, false),
            (liveQuota(for: account, state: .needsLogin), true, false),
            (liveQuota(for: account, [available], age: 1_200), false, false),
            (liveQuota(for: account, [available], state: .unavailable), false, false),
            (liveQuota(for: account, [available], state: .rateLimited), false, false),
        ]

        assertQuotaCollapse(for: account, cases: cases)
    }

    func testAntigravityCollapseRequiresEveryBucketDepletedAndRecoveryRequiresOneAvailable() {
        let account = GatewayAccount(id: "antigravity", provider: "antigravity")
        let depleted = quotaBucket("pro", "Gemini Pro", 100)
        let anotherDepleted = quotaBucket("flash", "Gemini Flash", 100)
        let available = quotaBucket("flash", "Gemini Flash", 99)
        let cases = [
            (liveQuota(for: account, [depleted, anotherDepleted]), true, false),
            (liveQuota(for: account, [depleted, available]), false, true),
            (liveQuota(for: account), false, false),
            (liveQuota(for: account, state: .needsLogin), true, false),
            (liveQuota(for: account, [available], age: 1_200), false, false),
            (liveQuota(for: account, [available], state: .rateLimited), false, false),
            (liveQuota(for: account, [available], state: .unavailable), false, false),
        ]

        assertQuotaCollapse(for: account, cases: cases)
    }

    private func assertQuotaCollapse(
        for account: GatewayAccount, cases: [(GatewayProviderQuotaSnapshot, Bool, Bool)],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for (snapshot, autoCollapse, recovered) in cases {
            let windows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: snapshot, now: quotaNow)
            XCTAssertEqual(GatewayMenuPresentation.shouldAutoCollapse(
                providerID: account.provider, liveQuota: snapshot, windows: windows, now: quotaNow
            ), autoCollapse, "\(snapshot.state), \(snapshot.buckets.map(\.usedPercent))", file: file, line: line)
            XCTAssertEqual(GatewayMenuPresentation.hasConfirmedRecovery(
                providerID: account.provider, liveQuota: snapshot, windows: windows, now: quotaNow
            ), recovered, "\(snapshot.state), \(snapshot.buckets.map(\.usedPercent))", file: file, line: line)
        }
    }

    func testClaudeCollapseFallsBackToGatewayWeeklyWhenLiveQuotaIsMissingOrStale() {
        let depletedGateway = GatewayAccount(id: "claude-depleted", provider: "claude", quota: .init(
            observedAt: quotaNow, usedPercentByWindow: ["5h": 20, "7d": 100]
        ))
        let availableGateway = GatewayAccount(id: "claude-available", provider: "claude", quota: .init(
            observedAt: quotaNow, usedPercentByWindow: ["5h": 20, "7d": 40]
        ))
        let staleDepleted = liveQuota(
            for: availableGateway,
            [quotaBucket("seven_day", "Weekly", 100, seconds: 604_800, scope: .accountWide)],
            age: 1_200
        )
        let cases: [(GatewayAccount, GatewayProviderQuotaSnapshot?, Bool)] = [
            (depletedGateway, nil, true),
            (availableGateway, staleDepleted, false),
        ]
        for (account, snapshot, expected) in cases {
            let windows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: snapshot, now: quotaNow)
            XCTAssertEqual(GatewayMenuPresentation.shouldAutoCollapse(
                providerID: "claude", liveQuota: snapshot, windows: windows, now: quotaNow
            ), expected, account.id)
            XCTAssertFalse(GatewayMenuPresentation.hasConfirmedRecovery(
                providerID: "claude", liveQuota: snapshot, windows: windows, now: quotaNow
            ), account.id)
        }
    }

    func testStaleNeedsLoginStillAutoCollapsesWithoutConfirmingRecovery() {
        for provider in ["claude", "antigravity"] {
            let account = GatewayAccount(id: provider, provider: provider)
            assertQuotaCollapse(for: account, cases: [
                (liveQuota(for: account, state: .needsLogin, age: 1_200), true, false),
            ])
        }
    }

    func testAntigravityCompactPairFallsBackToWindowsWhenLiveQuotaIsStale() {
        let account = GatewayAccount(id: "antigravity", provider: "antigravity")
        let stale = liveQuota(for: account, [quotaBucket("live-only", "Live Only", 100)], age: 1_200)
        let windows = [
            UsageWindow(label: "Gemini Flash", usedPercent: 30, windowSeconds: 18_000, resetAt: nil),
            UsageWindow(label: "Gemini Pro", usedPercent: 80, windowSeconds: 18_000, resetAt: nil),
        ]
        let pair = GatewayMenuPresentation.compactQuotaPair(
            for: "antigravity", windows: windows, liveQuota: stale, now: quotaNow
        )
        XCTAssertEqual(pair.primary?.label, "Gemini Pro")
        XCTAssertEqual(pair.secondary?.label, "Gemini Flash")
    }

    func testAntigravityRateLimitedSnapshotWithFreshDepletedBucketsCollapsesWithoutRecovery() {
        let account = GatewayAccount(id: "antigravity", provider: "antigravity")
        let depleted = [quotaBucket("pro", "Gemini Pro", 100), quotaBucket("flash", "Gemini Flash", 100)]
        assertQuotaCollapse(for: account, cases: [
            (liveQuota(for: account, depleted, state: .rateLimited), true, false),
            (liveQuota(for: account, depleted, state: .rateLimited, cooldownUntil: quotaNow.addingTimeInterval(45)), true, false),
        ])
    }

    func testLiveQuotaFreshnessNoticesAndPausedRowsReflectProviderState() {
        let account = GatewayAccount(id: "claude-paused", provider: "claude", disabled: true)
        let measured = liveQuota(for: account, [quotaBucket("sonnet", "Sonnet", 46)], age: 60)
        let paused = GatewayMenuPresentation.pausedGatewayAccountRow(
            account: account, among: [account], isEnabled: true, disabledReason: nil,
            liveQuota: measured, now: quotaNow
        )
        XCTAssertEqual(paused.windows.map(\.label), ["Sonnet"])
        XCTAssertEqual(paused.windows.map(\.usedPercent), [46])
        XCTAssertFalse(paused.needsLogin)
        XCTAssertEqual(GatewayMenuPresentation.liveQuotaFreshnessText(
            for: account, liveQuota: measured, now: quotaNow
        ), "Updated 1m ago")
        XCTAssertNil(GatewayMenuPresentation.liveQuotaNoticeText(
            for: "claude", liveQuota: measured, windows: paused.windows, now: quotaNow
        ))

        let login = liveQuota(for: account, state: .needsLogin)
        let limited = liveQuota(for: account, state: .rateLimited, cooldownUntil: quotaNow.addingTimeInterval(45))
        let cases = [
            (login, "Sign-in required", "Sign-in required · re-authenticate in Providers", true),
            (limited, "Rate-limited · retry in 45s", "Quota rate-limited · retry in 45s", false),
            (liveQuota(for: account), "No recent quota data", "Quota unavailable · refresh usage", false),
            (liveQuota(for: account, state: .unavailable), "No recent quota data", "Quota unavailable · refresh usage", false),
        ]
        for (snapshot, freshness, notice, needsLogin) in cases {
            XCTAssertEqual(GatewayMenuPresentation.liveQuotaFreshnessText(
                for: account, liveQuota: snapshot, now: quotaNow
            ), freshness)
            XCTAssertEqual(GatewayMenuPresentation.liveQuotaNoticeText(
                for: "claude", liveQuota: snapshot, windows: [], now: quotaNow
            ), notice)
            let row = GatewayMenuPresentation.pausedGatewayAccountRow(
                account: account, among: [account], isEnabled: true, disabledReason: nil,
                liveQuota: snapshot, now: quotaNow
            )
            XCTAssertTrue(row.windows.isEmpty)
            XCTAssertEqual(row.needsLogin, needsLogin)
            XCTAssertTrue(row.emptyUsageCaption.contains(notice))
        }
    }

    func testUsageWindowsOmitStaleAndEmptyObservations() {
        let now = Date(timeIntervalSince1970: 30_000)
        let atCutoff = GatewayQuota(observedAt: now.addingTimeInterval(-900), usedPercentByWindow: ["primary": 25])
        let older = GatewayQuota(observedAt: now.addingTimeInterval(-901), usedPercentByWindow: ["secondary": 50])
        let empty = GatewayQuota(observedAt: now, usedPercentByWindow: [:])
        let staleAccount = GatewayAccount(id: "stale", provider: "codex", quota: atCutoff, modelQuotas: ["model": older])
        let emptyAccount = GatewayAccount(id: "empty", provider: "claude", quota: empty)

        XCTAssertTrue(GatewayMenuPresentation.usageWindows(for: staleAccount, now: now).isEmpty)
        XCTAssertTrue(GatewayMenuPresentation.usageWindows(for: emptyAccount, now: now).isEmpty)
        XCTAssertTrue(GatewayMenuPresentation.usageWindows(for: .init(id: "none", provider: "claude"), now: now).isEmpty)
    }

    func testProviderWarningsReflectGatewayHealthAndStartup() {
        XCTAssertTrue(GatewayMenuPresentation.needsAttention(status: .notConfigured, phase: nil))
        XCTAssertFalse(GatewayMenuPresentation.needsAttention(status: .reachable, phase: .running))
        XCTAssertFalse(GatewayMenuPresentation.needsAttention(status: .unreachable, phase: .starting))
        XCTAssertTrue(GatewayMenuPresentation.needsAttention(status: .notConfigured, phase: .crashed))
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .notConfigured)).title,
                       "⚠ Providers · Not configured")
    }

    func testCrashedAndStartingPhasesDescribeTheGatewayInsteadOfTheStaleStatus() {
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .notConfigured), phase: .crashed).title,
                       "⚠ Providers · Gateway crashed")
        XCTAssertEqual(GatewayMenuPresentation(GatewaySnapshot(status: .unreachable), phase: .starting).title,
                       "Providers · Starting…")
    }

    func testRecoveryActionMatchesEachFailureMode() {
        let cases: [(GatewayStatus, GatewayRuntime.Phase?, ProvidersRecoveryAction?)] = [
            (.reachable, .running, nil),
            (.unreachable, .running, .restartGateway),
            (.notConfigured, .crashed, .restartGateway),
            (.managementKeyMissing, .running, .openGatewaySettings),
            (.managementKeyRejected, .running, .openGatewaySettings),
            (.managementAccessDenied, .running, .openGatewaySettings),
            (.invalidConfiguration, .running, .openGatewaySettings),
            (.notConfigured, nil, .openGatewaySettings),
            (.unsupported, .running, .openGatewaySettings),
            (.invalidResponse, .running, .openGatewaySettings),
            (.keychainUnavailable, .running, .openGatewaySettings),
            (.unreachable, .starting, nil),
        ]
        for (status, phase, expected) in cases {
            XCTAssertEqual(GatewayMenuPresentation.recoveryAction(status: status, phase: phase), expected,
                           "\(status) \(String(describing: phase))")
        }
        XCTAssertEqual(GatewayMenuPresentation.recoveryAction(status: .unreachable, phase: .running,
                                                              settingsLocked: true), .openGatewaySettings)
        XCTAssertEqual(ProvidersRecoveryAction.restartGateway.title, "Restart Gateway")
        XCTAssertEqual(ProvidersRecoveryAction.openGatewaySettings.title, "Open Gateway Settings…")
    }

    func testGatewayFailuresOfferSettingsWithoutADiagnosticsMenuItem() throws {
        let statuses: [GatewayStatus] = [.unsupported, .invalidResponse, .keychainUnavailable]
        for status in statuses {
            let presentation = GatewayMenuPresentation(GatewaySnapshot(status: status), phase: .running)
            var received: [ProvidersRecoveryAction] = []
            let menu = NSMenu()
            presentation.append(to: menu) { received.append($0) }

            XCTAssertNil(menu.item(withTitle: "Diagnostics…"), "\(status)")
            let settings = try XCTUnwrap(menu.item(withTitle: "Open Gateway Settings…"), "\(status)")
            let target = try XCTUnwrap(settings.target as? ClosureMenuTarget, "\(status)")
            target.invoke(settings)
            XCTAssertEqual(received, [.openGatewaySettings], "\(status)")
        }
    }

    func testRecoveryItemIsAppendedOnlyWithAHandlerAndInvokesTheMatchedAction() throws {
        let presentation = GatewayMenuPresentation(GatewaySnapshot(status: .unreachable), phase: .running)
        let quiet = NSMenu()
        presentation.append(to: quiet)
        XCTAssertEqual(quiet.items.count, 1)

        var received: [ProvidersRecoveryAction] = []
        let menu = NSMenu()
        presentation.append(to: menu) { received.append($0) }
        XCTAssertEqual(menu.items.map(\.title), ["⚠ Providers · Unreachable", "Restart Gateway"])
        let item = try XCTUnwrap(menu.items.last)
        let target = try XCTUnwrap(item.target as? ClosureMenuTarget)
        XCTAssertTrue((item.representedObject as? ClosureMenuTarget) === target)
        target.invoke(item)
        XCTAssertEqual(received, [.restartGateway])
    }

    func testOmittingAccountRowsKeepsProvidersHeaderAndAddAccountSubmenu() throws {
        for count in [2, 7] {
            let accounts = (0..<count).map { index in
                GatewayAccount(id: "\(index)", provider: "claude", email: "user\(index)@example.test")
            }
            let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: accounts)
            let model = GatewayViewModel(runtime: GatewayRuntime(.running, connection: snapshot))
            let menu = NSMenu()

            GatewayMenuPresentation(snapshot).append(to: menu, model: model, includeAccountRows: false)

            XCTAssertEqual(menu.items.map(\.title), ["Providers · Reachable · 8.1.14", "Add Account"])
            XCTAssertNil(menu.items.first?.submenu)
            let addAccount = try XCTUnwrap(menu.item(withTitle: "Add Account")?.submenu)
            XCTAssertEqual(addAccount.items.map(\.title), GatewayOAuthProvider.builtIn.map(\.name))
        }
    }

    func testOmittingAccountRowsKeepsSignInProgressAndRecoveryAction() throws {
        let snapshot = GatewaySnapshot(status: .unreachable)
        let model = GatewayViewModel(runtime: GatewayRuntime(.running, connection: snapshot))
        model.updateSignIn(GatewaySignInPresentation(provider: "Claude"))
        let menu = NSMenu()
        var received: [ProvidersRecoveryAction] = []
        GatewayMenuPresentation(snapshot, phase: .running).append(
            to: menu, model: model, includeAccountRows: false
        ) { received.append($0) }

        XCTAssertEqual(menu.items.map(\.title), [
            "⚠ Providers · Unreachable", "Signing in to Claude…", "Cancel Sign-in", "Restart Gateway",
        ])
        let restart = try XCTUnwrap(menu.item(withTitle: "Restart Gateway"))
        let target = try XCTUnwrap(restart.target as? ClosureMenuTarget)
        target.invoke(restart)
        XCTAssertEqual(received, [.restartGateway])
    }

    func testAccountHealthUsesTheWorstOfFailureRateAndRecentQuota() {
        let now = Date(timeIntervalSince1970: 40_000)
        let recent = { (percent: Double) in GatewayQuota(observedAt: now.addingTimeInterval(-60), usedPercentByWindow: ["primary": percent]) }
        XCTAssertNil(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex"), now: now))
        XCTAssertNil(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", disabled: true, success: 1, failed: 9), now: now))
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 99, failed: 1), now: now), .healthy)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 8, failed: 2), now: now), .strained)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(.init(id: "a", provider: "codex", success: 1, failed: 1), now: now), .critical)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(
            .init(id: "a", provider: "codex", success: 10, failed: 0, quota: recent(95)), now: now), .critical)
        XCTAssertEqual(GatewayMenuPresentation.accountHealth(
            .init(id: "a", provider: "codex", quota: recent(60)), now: now), .strained)
    }

    func testRequestCountCopyIsReadableForTooltipsAndVoiceOver() {
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex")),
                       "Request counts unavailable")
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex", success: 0, failed: 0)),
                       "No requests yet")
        XCTAssertEqual(GatewayMenuPresentation.requestCountsDescription(.init(id: "a", provider: "codex", success: 3, failed: 1)),
                       "3 succeeded, 1 failed (25% failed)")
        XCTAssertEqual(GatewayMenuPresentation.compactCounts(.init(id: "a", provider: "codex", success: 3)), "3 ok · — failed")
    }

    func testAccountHealthGlyphHelpAndRoundedAccessibilityLabel() {
        let now = Date(timeIntervalSince1970: 50_000)
        XCTAssertNil(GatewayMenuPresentation.healthSymbolName(for: nil))
        XCTAssertNil(GatewayMenuPresentation.healthSymbolName(for: .healthy))
        XCTAssertEqual(GatewayMenuPresentation.healthSymbolName(for: .strained), "exclamationmark.triangle.fill")
        XCTAssertEqual(GatewayMenuPresentation.healthSymbolName(for: .critical), "xmark.octagon.fill")

        let quota = GatewayQuota(observedAt: now.addingTimeInterval(-120), usedPercentByWindow: ["primary": 37.5])
        let strained = GatewayAccount(id: "s", provider: "codex", email: "user@example.test",
                                      disabled: false, success: 8, failed: 2, quota: quota)
        let help = GatewayMenuPresentation.accountHelp(strained, now: now)
        XCTAssertTrue(help.contains("Health: strained"), help)
        XCTAssertTrue(help.contains("8 succeeded, 2 failed (20% failed)"), help)
        XCTAssertTrue(help.contains("38% observed usage"), help)
        XCTAssertTrue(help.contains("Updated 2m ago"), help)

        let accessibility = GatewayMenuPresentation.accountAccessibilityLabel(provider: "Codex", account: strained, now: now)
        XCTAssertTrue(accessibility.contains("health strained"), accessibility)
        XCTAssertTrue(accessibility.contains("38 percent observed usage"), accessibility)
        XCTAssertFalse(accessibility.contains("37 percent"), accessibility)

        let disabled = GatewayAccount(id: "d", provider: "codex", email: "off@example.test", disabled: true)
        XCTAssertFalse(GatewayMenuPresentation.accountHelp(disabled, now: now).contains("Health:"))
    }

    func testSettingsLockedStateDisablesRestartRecoveryAndPreservesLockFlag() {
        let locked = GatewayMenuPresentation(
            GatewaySnapshot(status: .unreachable), phase: .running, settingsLocked: true
        )
        XCTAssertTrue(locked.settingsLocked)
        XCTAssertEqual(locked.recoveryAction, .openGatewaySettings)
    }

    func testSettingsLockedDisablesBuiltAddAccountAndManagementSubmenuItems() throws {
        let account = GatewayAccount(
            id: "managed-1",
            provider: "codex",
            email: "managed@example.test",
            disabled: false,
            success: 4,
            failed: 0,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "codex-managed.json",
            authIndex: "fixture-index"
        )
        XCTAssertTrue(account.canManage)
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.8", accounts: [account])
        let runtime = GatewayRuntime(.running, connection: snapshot)

        let lockedModel = GatewayViewModel(runtime: runtime, legacyJournalStatus: .applying)
        let lockedPresentation = GatewayMenuPresentation(snapshot, phase: .running, settingsLocked: true)
        let lockedMenu = NSMenu()
        lockedPresentation.append(to: lockedMenu, model: lockedModel)

        let lockedAddAccount = try XCTUnwrap(lockedMenu.items.first(where: { $0.title == "Add Account" }))
        XCTAssertFalse(lockedAddAccount.isEnabled)
        XCTAssertNil(lockedAddAccount.submenu)
        XCTAssertNotNil(lockedAddAccount.toolTip)

        let lockedManage = try XCTUnwrap(lockedMenu.items.first(where: { $0.title == "managed@example.test" }))
        let lockedSubmenu = try XCTUnwrap(lockedManage.submenu)
        XCTAssertFalse(lockedSubmenu.autoenablesItems)
        let lockedActions = lockedSubmenu.items.filter { $0.action != nil }
        XCTAssertEqual(lockedActions.map(\.title), ["Disable", "Set Priority…", "Refresh Credentials", "Remove Account…"])
        for actionItem in lockedActions {
            XCTAssertFalse(actionItem.isEnabled, "\(actionItem.title) must be disabled when locked")
            XCTAssertNotNil(actionItem.toolTip, "\(actionItem.title) should explain why it is locked")
        }

        let unlockedModel = GatewayViewModel(runtime: runtime)
        let unlockedPresentation = GatewayMenuPresentation(snapshot, phase: .running, settingsLocked: false)
        let unlockedMenu = NSMenu()
        unlockedPresentation.append(to: unlockedMenu, model: unlockedModel)

        let unlockedAddAccount = try XCTUnwrap(unlockedMenu.items.first(where: { $0.title == "Add Account" }))
        XCTAssertTrue(unlockedAddAccount.isEnabled)
        XCTAssertNotNil(unlockedAddAccount.submenu)

        let unlockedManage = try XCTUnwrap(unlockedMenu.items.first(where: { $0.title == "managed@example.test" }))
        let unlockedActions = try XCTUnwrap(unlockedManage.submenu).items.filter { $0.action != nil }
        XCTAssertEqual(unlockedActions.map(\.title), ["Disable", "Set Priority…", "Refresh Credentials", "Remove Account…"])
        for actionItem in unlockedActions {
            XCTAssertTrue(actionItem.isEnabled, "\(actionItem.title) should be enabled when unlocked")
        }
    }

    func testEmbeddedRosterCaptionAndLockedDisabledRow() {
        XCTAssertEqual(
            GatewayMenuPresentation.embeddedRosterCaption,
            "Click to collapse · drag to rank · double-click to pin."
        )
        let lockedRow = MenuAccountRow(
            rank: 1,
            alias: "fixture",
            isActive: false,
            isSticky: false,
            isEnabled: false,
            needsLogin: false,
            isDraining: false,
            cooldownUntil: nil,
            windows: [],
            costEstimate: nil,
            allowsSingleClick: false,
            disabledReason: GatewayEditLock.fallbackReason
        )
        XCTAssertTrue(lockedRow.accessibilitySummary.contains(GatewayEditLock.fallbackReason))
        XCTAssertFalse(lockedRow.accessibilitySummary.contains("Unavailable"))
        XCTAssertFalse(lockedRow.accessibilitySummary.contains("double-click to pin"))

        let bare = MenuAccountRow(
            rank: 1, alias: "fixture", isActive: false, isSticky: false, isEnabled: false, needsLogin: false,
            isDraining: false, cooldownUntil: nil, windows: [], costEstimate: nil
        )
        XCTAssertTrue(bare.accessibilitySummary.contains("Unavailable"))
    }

    func testRosterPolicyCoversSettingsLocksAndGatewayHealthStates() {
        let reachable = GatewaySnapshot(status: .reachable, version: "8.1.14")
        let unreachable = GatewaySnapshot(status: .unreachable)
        let notConfigured = GatewaySnapshot(status: .notConfigured)

        // Gateway reachable unlocked.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: true,
                caption: GatewayMenuPresentation.embeddedRosterCaption,
                disabledReason: nil
            )
        )

        // A lock uses the fallback copy unless given a specific reason.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                settingsLocked: true,
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: GatewayEditLock.fallbackReason,
                disabledReason: GatewayEditLock.fallbackReason
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                settingsLocked: true,
                lockReason: "A previous migration was interrupted.",
                gatewaySnapshot: reachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "A previous migration was interrupted.",
                disabledReason: "A previous migration was interrupted."
            )
        )

        // Gateway unreachable, starting, and crashed.
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                gatewaySnapshot: unreachable,
                gatewayPhase: .running
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded gateway — Unreachable",
                disabledReason: "Embedded gateway: Unreachable"
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                gatewaySnapshot: unreachable,
                gatewayPhase: .starting
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded gateway — Starting…",
                disabledReason: "Embedded gateway: Starting…"
            )
        )
        XCTAssertEqual(
            GatewayMenuPresentation.rosterPolicy(
                gatewaySnapshot: notConfigured,
                gatewayPhase: .crashed
            ),
            EmbeddedMenuRosterPolicy(
                isEnabled: false,
                caption: "Embedded gateway — Gateway crashed",
                disabledReason: "Embedded gateway: Gateway crashed"
            )
        )
    }

    func testRoutingDetailsTitlesForEmbeddedMode() {
        XCTAssertEqual(
            GatewayMenuPresentation.routingDetailsTitles(pinnedAlias: nil),
            ["Routing: Embedded gateway", "Pinned account: none"]
        )
        XCTAssertEqual(
            GatewayMenuPresentation.routingDetailsTitles(pinnedAlias: "alpha"),
            ["Routing: Embedded gateway", "Pinned account: alpha · highest priority until released or unavailable"]
        )
    }

    func testMenuPinToggleGateEnforcesSettingsLocksReachabilityAndInFlightExclusivity() {
        var gate = MenuPinToggleGate()

        XCTAssertFalse(gate.canBegin(
            settingsLocked: true, gatewayReachable: true, accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            settingsLocked: false, gatewayReachable: false, accountOperationInFlight: false
        ))
        XCTAssertFalse(gate.canBegin(
            settingsLocked: false, gatewayReachable: true, accountOperationInFlight: true
        ))
        XCTAssertTrue(gate.tryBegin(
            settingsLocked: false, gatewayReachable: true, accountOperationInFlight: false
        ))
        XCTAssertTrue(gate.inFlight)
        XCTAssertFalse(gate.tryBegin(
            settingsLocked: false, gatewayReachable: true, accountOperationInFlight: false
        ))

        gate.finish()
        XCTAssertFalse(gate.inFlight)
        XCTAssertTrue(gate.canBegin(
            settingsLocked: false, gatewayReachable: true, accountOperationInFlight: false
        ))
    }

    func testGatewayUsageAutoRefreshTrackerHandlesSingleAttemptTokenRotationManualRefreshReachabilityResetAndStaleCancellation() throws {
        var tracker = GatewayUsageAutoRefreshTracker()
        let idA = UUID()
        let idB = UUID()
        let window = UsageWindow(label: "5h", usedPercent: 12, windowSeconds: 18_000, resetAt: nil)

        func makeAccount(
            id: UUID,
            alias: String,
            token: String,
            usage: [UsageWindow] = [],
            needsLogin: Bool = false,
            routingEnabled: Bool = true
        ) -> Account {
            Account(
                alias: alias,
                accountID: "acct-\(alias)",
                accessToken: token,
                needsLogin: needsLogin,
                usage: usage,
                routingEnabled: routingEnabled,
                telemetryID: id
            )
        }

        let accountA = makeAccount(id: idA, alias: "alpha", token: "secret-token-a-1")

        // 1. Unreachable gateway at startup does NOT trigger and does NOT record attempts.
        XCTAssertNil(tracker.nextBatch(
            accounts: [accountA],
            isGatewayMode: true,
            isGatewayReachable: false,
            isTaskInFlight: false
        ))
        XCTAssertTrue(tracker.attempts.isEmpty)

        // 2. Reachable gateway triggers once; stored digest never contains raw token; transient failure does NOT loop.
        let batch1 = try XCTUnwrap(tracker.nextBatch(
            accounts: [accountA],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertEqual(batch1.accountIDs, [idA])
        XCTAssertEqual(batch1.aliases, ["alpha"])
        XCTAssertNotEqual(tracker.attempts[idA]?.tokenDigest, "secret-token-a-1")
        XCTAssertNil(tracker.nextBatch(
            accounts: [accountA],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))

        // 3. Second account arriving mid-flight waits while isTaskInFlight == true, then fires cleanly once idle.
        let accountB = makeAccount(id: idB, alias: "beta", token: "secret-token-b-1")
        XCTAssertNil(tracker.nextBatch(
            accounts: [accountA, accountB],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: true
        ))
        let batch2 = try XCTUnwrap(tracker.nextBatch(
            accounts: [accountA, accountB],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertEqual(batch2.accountIDs, [idB])
        XCTAssertEqual(batch2.aliases, ["beta"])

        // 4. Populated usage & removed accounts are pruned so later empty usage can re-trigger.
        let populatedA = makeAccount(id: idA, alias: "alpha", token: "secret-token-a-1", usage: [window])
        XCTAssertNil(tracker.nextBatch(
            accounts: [populatedA],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertNil(tracker.attempts[idA])
        XCTAssertNil(tracker.attempts[idB])

        // 5. In-place token rotation, same-token needsLogin recovery, and same-token !routingEnabled recovery all re-trigger.
        let idC = UUID()
        let failedA = makeAccount(id: idA, alias: "alpha", token: "secret-token-a-1")
        let attemptedB = makeAccount(id: idB, alias: "beta", token: "secret-token-b-1")
        let attemptedC = makeAccount(id: idC, alias: "gamma", token: "secret-token-c-1")
        let batch3 = try XCTUnwrap(tracker.nextBatch(
            accounts: [failedA, attemptedB, attemptedC],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertEqual(batch3.accountIDs, [idA, idB, idC])
        XCTAssertNotNil(tracker.attempts[idB])
        XCTAssertNotNil(tracker.attempts[idC])

        // Transition ALREADY-attempted B to needsLogin=true and C to routingEnabled=false with the SAME tokens:
        // prune() must clear their attempts immediately (without removing them from accounts).
        let loggedOutB = makeAccount(id: idB, alias: "beta", token: "secret-token-b-1", needsLogin: true)
        let disabledC = makeAccount(id: idC, alias: "gamma", token: "secret-token-c-1", routingEnabled: false)
        XCTAssertNil(tracker.nextBatch(
            accounts: [failedA, loggedOutB, disabledC],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertNotNil(tracker.attempts[idA])
        XCTAssertNil(tracker.attempts[idB], "needsLogin transition must clear prior attempt for same-token recovery")
        XCTAssertNil(tracker.attempts[idC], "disabled transition must clear prior attempt for same-token re-enable")

        // Now rotate A, recover B with SAME token, and re-enable C with SAME token: all 3 re-trigger!
        let rotatedA = makeAccount(id: idA, alias: "alpha", token: "secret-token-a-2")
        let recoveredB = makeAccount(id: idB, alias: "beta", token: "secret-token-b-1", needsLogin: false)
        let reenabledC = makeAccount(id: idC, alias: "gamma", token: "secret-token-c-1", routingEnabled: true)
        let batch4 = try XCTUnwrap(tracker.nextBatch(
            accounts: [rotatedA, recoveredB, reenabledC],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertEqual(batch4.accountIDs, [idA, idB, idC])

        // 6. Manual Refresh Usage coordination + stale manual-generation & stale-cancellation non-clobbering.
        let manualGen = tracker.beginManualRefresh()
        XCTAssertGreaterThan(manualGen, batch4.generation)
        let populatedB = makeAccount(id: idB, alias: "beta", token: "secret-token-b-1", usage: [window])
        tracker.recordManualRefreshResult(accounts: [rotatedA, populatedB], generation: manualGen)
        XCTAssertNil(tracker.attempts[idB], "populated account must be pruned after manual refresh")
        XCTAssertEqual(tracker.attempts[idA]?.generation, manualGen)

        // A stale cancelled auto-refresh from batch4 must NOT clobber manual refresh's attempt!
        tracker.revertCancelled(accountIDs: batch4.accountIDs, generation: batch4.generation)
        XCTAssertEqual(tracker.attempts[idA]?.generation, manualGen)
        XCTAssertNil(tracker.nextBatch(
            accounts: [rotatedA, populatedB],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))

        // Stale manual generation after reset() or newer beginManualRefresh() is ignored.
        let supersededManualGen = tracker.beginManualRefresh()
        tracker.reset()
        tracker.recordManualRefreshResult(accounts: [rotatedA], generation: supersededManualGen)
        XCTAssertTrue(tracker.attempts.isEmpty, "stale manual generation after reset must be ignored")
        let olderManualGen = tracker.beginManualRefresh()
        let newerManualGen = tracker.beginManualRefresh()
        tracker.recordManualRefreshResult(accounts: [rotatedA], generation: olderManualGen)
        XCTAssertTrue(tracker.attempts.isEmpty, "superseded manual generation must be ignored")
        tracker.recordManualRefreshResult(accounts: [rotatedA], generation: newerManualGen)
        XCTAssertEqual(tracker.attempts[idA]?.generation, newerManualGen)

        // Matching-generation cancellation DOES revert only its own entries.
        let rotatedA3 = makeAccount(id: idA, alias: "alpha", token: "secret-token-a-3")
        let batch5 = try XCTUnwrap(tracker.nextBatch(
            accounts: [rotatedA3],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        tracker.revertCancelled(accountIDs: batch5.accountIDs, generation: batch5.generation)
        XCTAssertNil(tracker.attempts[idA])

        // 7. Leaving gateway mode resets attempts and advances the generation.
        let finalBatch = try XCTUnwrap(tracker.nextBatch(
            accounts: [rotatedA3],
            isGatewayMode: true,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertNotNil(tracker.attempts[idA])
        XCTAssertNil(tracker.nextBatch(
            accounts: [rotatedA3],
            isGatewayMode: false,
            isGatewayReachable: true,
            isTaskInFlight: false
        ))
        XCTAssertTrue(tracker.attempts.isEmpty)
        XCTAssertGreaterThan(tracker.generation, finalBatch.generation)
    }

    func testSignInFinalizingTitleAndMenuHidesCancelItem() {
        var presentation = GatewaySignInPresentation(provider: "Codex")
        XCTAssertEqual(presentation.title, "Signing in to Codex…")
        presentation.finalizing = true
        XCTAssertEqual(presentation.title, "Finishing Codex sign-in…")

        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14")
        let model = GatewayViewModel(runtime: GatewayRuntime(.running, connection: snapshot))
        model.updateSignIn(presentation)
        let menu = NSMenu()
        GatewayMenuPresentation(snapshot, phase: .running).append(to: menu, model: model)
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("Finishing Codex sign-in…"))
        XCTAssertFalse(titles.contains("Cancel Sign-in"))

        presentation.cancelling = true
        XCTAssertEqual(presentation.title, "Cancelling Codex sign-in…")
    }

    func testSnapshotRefreshCoalescerQueuesMidSettingsUpdatesAndIsolatesResets() throws {
        var coalescer = SnapshotRefreshCoalescer()

        // First request spawns drain loop; synchronous duplicate before beginPass coalesces into pass 1.
        let gen1 = try XCTUnwrap(coalescer.requestRefresh())
        XCTAssertNil(coalescer.requestRefresh())
        XCTAssertFalse(coalescer.pending)

        // Immediately on beginPass (before awaiting SettingsStoreBridge.current()), fetchStarted becomes true.
        XCTAssertTrue(coalescer.beginPass(generation: gen1))
        XCTAssertTrue(coalescer.fetchStarted)

        // A settings/snapshot request arriving during SettingsStoreBridge.current() MUST queue a follow-up pass.
        XCTAssertNil(coalescer.requestRefresh())
        XCTAssertTrue(coalescer.pending)
        XCTAssertTrue(coalescer.finishPass(generation: gen1), "queued update must schedule pass 2")

        // Pass 2 clears pending and finishes cleanly when no further requests arrive.
        XCTAssertTrue(coalescer.beginPass(generation: gen1))
        XCTAssertFalse(coalescer.pending)
        XCTAssertFalse(coalescer.finishPass(generation: gen1))
        XCTAssertFalse(coalescer.isRunning)

        // Reset invalidates previous generation so a cancelled task's defer never clobbers a newer refresh.
        let staleGen = try XCTUnwrap(coalescer.requestRefresh())
        XCTAssertTrue(coalescer.beginPass(generation: staleGen))
        coalescer.reset()
        let freshGen = try XCTUnwrap(coalescer.requestRefresh())
        XCTAssertGreaterThan(freshGen, staleGen)
        XCTAssertFalse(coalescer.beginPass(generation: staleGen))
        XCTAssertFalse(coalescer.finishPass(generation: staleGen))
        coalescer.finishDrain(generation: staleGen)
        XCTAssertTrue(coalescer.isRunning, "stale generation finishDrain must not clobber active fresh generation")
        XCTAssertTrue(coalescer.beginPass(generation: freshGen))
        XCTAssertFalse(coalescer.finishPass(generation: freshGen))
        XCTAssertFalse(coalescer.isRunning)
    }

    func testEmailLessNonTeamAccountNeverDisplaysRawHexAccountIDInMenu() throws {
        let rawHexID = "a1b2c3d4e5f60718293a4b5c"
        let emailLessPlus = GatewayAccount(
            id: rawHexID,
            provider: "codex",
            email: nil,
            disabled: false,
            success: nil,
            failed: nil,
            recentRequests: [],
            quota: nil,
            modelQuotas: [:],
            credentialName: "codex-anon.json",
            authIndex: "fixture-index",
            planType: "plus"
        )
        let snapshot = GatewaySnapshot(status: .reachable, version: "8.1.14", accounts: [emailLessPlus])
        let model = GatewayViewModel(runtime: GatewayRuntime(.running, connection: snapshot))
        let presentation = GatewayMenuPresentation(snapshot, phase: .running)

        XCTAssertNil(GatewayMenuPresentation.menuDisplayIdentity(for: emailLessPlus, among: [emailLessPlus]))

        let menu = NSMenu()
        presentation.append(to: menu, model: model)
        let allTitles = menu.items.flatMap { item in
            [item.title] + (item.submenu?.items.map(\.title) ?? [])
        }
        XCTAssertFalse(allTitles.contains(where: { $0.contains(rawHexID) }), "Raw hex ID leaked into menu titles: \(allTitles)")
        XCTAssertTrue(allTitles.contains("Codex account"), "Expected fallback 'Codex account' in \(allTitles)")
    }

    func testRetryCountdownHandlesExtremeFutureDeadlinesWithoutOverflow() {
        let now = Date(timeIntervalSince1970: 1_797_004_800)
        XCTAssertEqual(GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(30), now: now), "30s")
        XCTAssertEqual(GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(240), now: now), "4m")
        XCTAssertEqual(GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(3_900), now: now), "1h 5m")
        XCTAssertEqual(GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(7_200), now: now), "2h")
        XCTAssertEqual(GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(90_000), now: now), "1d 1h")
        let huge = GatewayMenuPresentation.retryCountdown(until: now.addingTimeInterval(TimeInterval(Int.max)), now: now)
        XCTAssertFalse(huge.isEmpty)
        let distant = GatewayMenuPresentation.retryCountdown(until: .distantFuture, now: now)
        XCTAssertFalse(distant.isEmpty)
    }

    func testClaudeCompactQuotaPairIgnoresModelScopedBucketsLabeledWeeklyOrFiveHour() {
        let now = Date(timeIntervalSince1970: 1_797_004_800)
        let scopedOnly = GatewayProviderQuotaSnapshot(
            memberKey: "claude-a.json",
            providerID: "claude",
            state: .measured,
            buckets: [
                GatewayProviderQuotaBucket(
                    id: "custom_5h", label: "5h", usedPercent: 95,
                    windowSeconds: 18_000, resetAt: now.addingTimeInterval(600), scope: .modelScoped
                ),
                GatewayProviderQuotaBucket(
                    id: "custom_weekly", label: "Weekly", usedPercent: 100,
                    windowSeconds: 604_800, resetAt: now.addingTimeInterval(3_600), scope: .modelScoped
                ),
            ],
            fetchedAt: now
        )
        let account = GatewayAccount(
            id: "claude-a", provider: "claude", email: "a@example.test",
            disabled: false, success: 1, failed: 0, recentRequests: [], quota: nil, modelQuotas: [:],
            credentialName: "claude-a.json", authIndex: "idx"
        )
        let windows = GatewayMenuPresentation.liveUsageWindows(for: account, liveQuota: scopedOnly, now: now)
        let pair = GatewayMenuPresentation.compactQuotaPair(
            for: "claude", windows: windows, liveQuota: scopedOnly, now: now
        )
        XCTAssertNil(pair.primary)
        XCTAssertNil(pair.secondary)
        XCTAssertFalse(GatewayMenuPresentation.shouldAutoCollapse(
            providerID: "claude", liveQuota: scopedOnly, windows: windows, now: now
        ))
    }

    func testLegacyAnthropicCollapsePreferenceMigratesToCanonicalClaudeKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("menu-collapse-v1.json")

        let legacyKey = try XCTUnwrap(
            GatewayMenuPresentation.legacyGatewayCollapseKey(rawProviderID: "anthropic", memberKey: "claude-1.json")
        )
        let canonicalKey = GatewayMenuPresentation.gatewayCollapseKey(providerID: "anthropic", memberKey: "claude-1.json")
        XCTAssertEqual(legacyKey, "provider:anthropic:claude-1.json")
        XCTAssertEqual(canonicalKey, "provider:claude:claude-1.json")

        var initial = MenuAccountCollapseStore(url: fileURL)
        initial.setCollapsed(true, for: legacyKey, autoCollapse: false)
        XCTAssertTrue(initial.explicitlyCollapsed.contains(legacyKey))

        var upgraded = MenuAccountCollapseStore(url: fileURL)
        upgraded.migrateKey(from: legacyKey, to: canonicalKey)
        XCTAssertTrue(upgraded.isCollapsed(key: canonicalKey, autoCollapse: false))
        XCTAssertFalse(upgraded.explicitlyCollapsed.contains(legacyKey))

        let persisted = MenuAccountCollapseStore(url: fileURL)
        XCTAssertEqual(persisted.explicitlyCollapsed, [canonicalKey])
    }
}
