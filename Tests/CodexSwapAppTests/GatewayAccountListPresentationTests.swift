import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class GatewayAccountListPresentationTests: XCTestCase {
    private func account(
        _ id: String, provider: String, email: String? = nil, disabled: Bool? = false,
        success: Int? = nil, failed: Int? = nil, priority: Int? = nil, weight: Int? = nil,
        status: String? = nil, statusMessage: String? = nil, manageable: Bool = true
    ) -> GatewayAccount {
        GatewayAccount(
            id: id, provider: provider, email: email, disabled: disabled, success: success, failed: failed,
            recentRequests: [], quota: nil, modelQuotas: [:], priority: priority, weight: weight,
            status: status, statusMessage: statusMessage,
            credentialName: manageable ? "\(id).json" : nil, authIndex: nil
        )
    }

    func testGivenMixedProvidersWhenGroupingThenCodexBuiltInsPluginsAndUnknownAreOrdered() {
        let accounts = [
            account("u", provider: "unknown"), account("z", provider: "zeta-plugin"),
            account("c", provider: "claude"), account("x", provider: "codex"),
            account("a", provider: "antigravity"), account("p", provider: "alpha-plugin"),
        ]
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts).map(\.provider),
                       ["codex", "claude", "antigravity", "alpha-plugin", "zeta-plugin", "unknown"])
        XCTAssertEqual(GatewayAccountListPresentation.providers(in: accounts),
                       ["codex", "claude", "antigravity", "alpha-plugin", "zeta-plugin", "unknown"])
    }

    func testGivenGroupWhenSortingAccountsThenEmailsSortCaseInsensitivelyAndMissingEmailsGoLast() {
        let accounts = [
            account("3", provider: "codex"),
            account("2", provider: "codex", email: "beta@example.test"),
            account("1", provider: "codex", email: "Alpha@example.test"),
        ]
        let group = try? XCTUnwrap(GatewayAccountListPresentation.groups(accounts).first)
        XCTAssertEqual(group?.accounts.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(group?.title, "Codex")
    }

    func testNonCodexAccountsSortByDescendingPriorityThenEmailAndID() {
        for provider in ["antigravity", "claude"] {
            let accounts = [
                account("b", provider: provider, email: "alpha@example.test", priority: 2),
                account("low", provider: provider, email: "aardvark@example.test"),
                account("beta", provider: provider, email: "beta@example.test", priority: 2),
                account("high", provider: provider, email: "zeta@example.test", priority: 9),
                account("a", provider: provider, email: "Alpha@example.test", priority: 2),
            ]
            let sorted = GatewayAccountListPresentation.sortedAccounts(accounts, forProvider: provider)
            XCTAssertEqual(sorted.map(\.id), ["high", "a", "b", "beta", "low"], provider)
        }
    }

    func testTabProvidersKeepOneCodexTabBeforeBuiltInsPluginsAndUnknown() {
        let accounts = [
            account("unknown", provider: "unknown"), account("zeta", provider: "zeta-plugin"),
            account("gravity", provider: "antigravity"), account("gateway-codex", provider: "codex"),
            account("claude", provider: "claude"), account("alpha", provider: "alpha-plugin"),
            account("another-codex", provider: "CODEX"), account("another-claude", provider: "CLAUDE"),
        ]
        XCTAssertEqual(GatewayAccountListPresentation.tabProviders(codexCount: 3, gatewayAccounts: accounts),
                       ["codex", "claude", "antigravity", "alpha-plugin", "zeta-plugin", "unknown"])
        XCTAssertEqual(GatewayAccountListPresentation.tabProviders(codexCount: 0, gatewayAccounts: []), ["codex"])
    }

    func testGroupSectionsKeepGroupRankAndDisplayOrderWithUngroupedLast() {
        let groups = [
            AccountGroup(name: "Primary", provider: "claude", memberKeys: ["a.json", "b.json"]),
            AccountGroup(name: "Empty", provider: "claude"),
            AccountGroup(name: "Reserve", provider: "claude", memberKeys: ["c.json"]),
        ]
        let accounts = ["x", "c", "b", "a", "y"].map { account($0, provider: "claude") }
        let sections = AccountGroupSectionPresentation.sections(accounts, key: \.stableGroupKey, groups: groups)

        XCTAssertEqual(sections.map(\.group), [groups[0], groups[1], groups[2], nil])
        XCTAssertEqual(sections.map(\.rank), [1, 2, 3, nil])
        XCTAssertEqual(sections.map { $0.items.map(\.id) }, [["b", "a"], [], ["c"], ["x", "y"]])
        XCTAssertEqual(sections.last?.id, "ungrouped")

        let searchSections = AccountGroupSectionPresentation.sections(
            accounts, key: \.stableGroupKey, groups: groups, dropEmptyGroups: true
        )
        XCTAssertEqual(searchSections.map(\.rank), [1, 3, nil])
    }

    func testMovingAccountsChangesTheirSectionOrderAndRejectsCrossSectionMoves() throws {
        let primary = AccountGroup(name: "Primary", provider: "claude", memberKeys: ["a", "b"])
        let reserve = AccountGroup(name: "Reserve", provider: "claude", memberKeys: ["c"])
        let sections = AccountGroupSectionPresentation.sections(
            ["a", "b", "c", "x", "y"], key: { $0 }, groups: [primary, reserve]
        )

        for (key, delta) in [("a", 1), ("b", -1)] {
            let move = try XCTUnwrap(AccountGroupSectionPresentation.flattenedOrder(
                afterMoving: key, by: delta, in: sections, key: { $0 }
            ))
            XCTAssertEqual(move.sectionGroupID, primary.id)
            XCTAssertEqual(move.sectionKeys, ["b", "a"])
            XCTAssertEqual(move.flattened, ["b", "a", "c", "x", "y"])
        }

        let ungroupedMove = try XCTUnwrap(AccountGroupSectionPresentation.flattenedOrder(
            afterMoving: "y", by: -1, in: sections, key: { $0 }
        ))
        XCTAssertNil(ungroupedMove.sectionGroupID)
        XCTAssertEqual(ungroupedMove.sectionKeys, ["y", "x"])
        XCTAssertEqual(ungroupedMove.flattened, ["a", "b", "c", "y", "x"])

        for (key, delta) in [("b", 1), ("c", -1), ("c", 1), ("x", -1)] {
            XCTAssertNil(AccountGroupSectionPresentation.flattenedOrder(
                afterMoving: key, by: delta, in: sections, key: { $0 }
            ), "\(key) moved by \(delta)")
        }
    }

    func testGatewayGroupSectionsExcludeUnmanagedAccountsFromRanking() throws {
        let first = account("first", provider: "claude")
        let second = account("second", provider: "claude")
        let external = account("external", provider: "claude", manageable: false)
        let paused = AccountGroup(
            name: "Reserve", provider: "claude",
            memberKeys: [first.stableGroupKey, external.stableGroupKey, second.stableGroupKey],
            routingEnabled: false
        )
        let (sections, unmanaged) = AccountGroupSectionPresentation.gatewaySections(
            [first, external, second], groups: [paused]
        )

        XCTAssertEqual(sections.map { $0.items.map(\.id) }, [[first.id, second.id]])
        XCTAssertEqual(unmanaged.map(\.id), [external.id])
        XCTAssertEqual(GatewayAccountListPresentation.mutationDisabledReason(
            external, settingsLocked: false, lockReason: nil
        ), GatewayAccountListPresentation.unmanagedHelp)
        XCTAssertNil(AccountGroupSectionPresentation.flattenedOrder(
            afterMoving: external.stableGroupKey, by: 1, in: sections, key: \.stableGroupKey
        ))
        let move = try XCTUnwrap(AccountGroupSectionPresentation.flattenedOrder(
            afterMoving: first.stableGroupKey, by: 1, in: sections, key: \.stableGroupKey
        ))
        XCTAssertEqual(move.flattened, [second.stableGroupKey, first.stableGroupKey])
    }

    func testGatewayGroupSectionsKeepOnlyTheReadOnlyBucketWhenAllAccountsAreUnmanaged() {
        let external = account("external", provider: "claude", manageable: false)
        let (sections, unmanaged) = AccountGroupSectionPresentation.gatewaySections([external], groups: [])

        XCTAssertTrue(sections.isEmpty)
        XCTAssertEqual(unmanaged.map(\.id), [external.id])
    }

    func testRoutingOffLocksOnlyMembersOfThatGroup() {
        let paused = AccountGroup(name: "Reserve", provider: "claude", memberKeys: ["paused"], routingEnabled: false)
        let enabled = AccountGroup(name: "Primary", provider: "claude", memberKeys: ["enabled"])
        let groups = [enabled, paused]

        XCTAssertEqual(AccountGroupSectionPresentation.groupRoutingBlockReason(for: "paused", in: groups),
                       "Routing is off for group “Reserve”. Turn the group back on to route this account.")
        XCTAssertNil(AccountGroupSectionPresentation.groupRoutingBlockReason(for: "enabled", in: groups))
        XCTAssertNil(AccountGroupSectionPresentation.groupRoutingBlockReason(for: "ungrouped", in: groups))
    }

    func testGivenProviderFilterAndSearchWhenGroupingThenOnlyMatchingAccountsRemain() {
        let accounts = [
            account("a", provider: "codex", email: "first@example.test"),
            account("b", provider: "claude", email: "second@example.test"),
            account("c", provider: "claude", email: "third@example.test", statusMessage: "Token expired"),
        ]
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts, provider: "claude").flatMap { $0.accounts.map(\.id) },
                       ["b", "c"])
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts, search: "FIRST").flatMap { $0.accounts.map(\.id) },
                       ["a"])
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts, search: "expired").flatMap { $0.accounts.map(\.id) },
                       ["c"])
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts, search: "Claude").count, 1)
        XCTAssertTrue(GatewayAccountListPresentation.groups(accounts, provider: "codex", search: "third").isEmpty)
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts, search: "   ").count, 2)
    }

    func testGivenAccountSignalsWhenBuildingRowStatusThenTextNeverReliesOnColorAlone() {
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("d", provider: "codex", disabled: true)),
                       GatewayAccountRowStatus(text: "Disabled", systemImage: "pause.circle.fill", tone: .inactive))
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("e", provider: "codex", status: "error")).text,
                       "Needs attention")
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("f", provider: "codex", success: 1, failed: 1)).tone,
                       .critical)
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("g", provider: "codex", success: 8, failed: 2)).text,
                       "Degraded")
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("h", provider: "codex", success: 9, failed: 0)).text,
                       "Healthy")
        XCTAssertEqual(GatewayAccountListPresentation.rowStatus(account("i", provider: "codex")).text, "No recent data")
    }

    func testGivenGroupAccountsWhenSummarizingHealthThenCountsAreListed() {
        let accounts = [
            account("a", provider: "codex", success: 9, failed: 0),
            account("b", provider: "codex", success: 1, failed: 1),
            account("c", provider: "codex", disabled: true),
        ]
        XCTAssertEqual(GatewayAccountListPresentation.healthSummary(accounts),
                       "3 accounts · 1 healthy · 1 failing · 1 disabled")
        XCTAssertEqual(GatewayAccountListPresentation.healthSummary([account("d", provider: "codex")]),
                       "1 account · 1 no data")
    }

    func testGivenPriorityInputWhenParsingThenOnlyNonnegativeWholeNumbersAreValid() {
        XCTAssertEqual(GatewayAccountListPresentation.parsePriority("0"), .valid(0))
        XCTAssertEqual(GatewayAccountListPresentation.parsePriority(" 7 "), .valid(7))
        for invalid in ["", "  ", "-1", "1.5", "abc"] {
            XCTAssertNotNil(GatewayAccountListPresentation.parsePriority(invalid).message, invalid)
            XCTAssertNil(GatewayAccountListPresentation.parsePriority(invalid).value, invalid)
        }
    }

    func testGivenWeightInputWhenParsingThenRangeIsOneToOneMillion() {
        XCTAssertEqual(GatewayAccountListPresentation.parseWeight("1"), .valid(1))
        XCTAssertEqual(GatewayAccountListPresentation.parseWeight("1000000"), .valid(1_000_000))
        for invalid in ["0", "1000001", "-4", "", "2.5", "many"] {
            XCTAssertNotNil(GatewayAccountListPresentation.parseWeight(invalid).message, invalid)
        }
    }

    func testGivenAccountWhenCheckingMutationsThenLockAndExternalOwnershipDisableControls() {
        let managed = account("m", provider: "codex")
        let external = account("x", provider: "codex", manageable: false)
        XCTAssertTrue(managed.canManage)
        XCTAssertNil(GatewayAccountListPresentation.mutationDisabledReason(managed, settingsLocked: false, lockReason: nil))
        XCTAssertEqual(GatewayAccountListPresentation.mutationDisabledReason(external, settingsLocked: false, lockReason: nil),
                       "Managed outside CodexSwap")
        XCTAssertEqual(GatewayAccountListPresentation.mutationDisabledReason(managed, settingsLocked: true, lockReason: "Locked."),
                       "Locked.")
        XCTAssertEqual(GatewayAccountListPresentation.mutationDisabledReason(managed, settingsLocked: true, lockReason: nil),
                       GatewayEditLock.fallbackReason)
    }

    func testGivenPriorityAndWeightWhenBuildingChipThenDefaultsAreShownForMissingValues() {
        XCTAssertEqual(GatewayAccountListPresentation.priorityWeightChip(account("a", provider: "codex")), "P0 · W1")
        XCTAssertEqual(GatewayAccountListPresentation.priorityWeightChip(
            account("b", provider: "codex", priority: 5, weight: 20)), "P5 · W20")
        XCTAssertTrue(GatewayAccountListPresentation.priorityWeightAccessibilityLabel(
            account("c", provider: "codex", priority: 2)).hasPrefix("Priority 2, weight 1"))
    }

    func testGivenAccountWithoutEmailWhenShowingIdentityThenIDIsUsed() {
        XCTAssertEqual(GatewayAccountListPresentation.identity(account("id-only", provider: "codex")), "id-only")
        XCTAssertEqual(GatewayAccountListPresentation.identity(account("i", provider: "codex", email: "")), "i")
        XCTAssertEqual(GatewayAccountListPresentation.identity(
            account("i", provider: "codex", email: "user@example.test")), "user@example.test")
    }

    func testGivenAccountWithErrorOrMissingEmailWhenBuildingRowAccessibilityLabelThenStatusMessageAndIdentityAreAnnounced() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let errored = GatewayAccount(
            id: "acc-err",
            provider: "codex",
            email: "user@example.test",
            disabled: false,
            success: 2,
            failed: 3,
            recentRequests: [],
            quota: GatewayQuota(
                observedAt: now.addingTimeInterval(-120),
                usedPercentByWindow: ["5h": 42]
            ),
            modelQuotas: [:],
            priority: 5,
            weight: 10,
            status: "error",
            statusMessage: "Token expired",
            credentialName: "acc-err.json",
            authIndex: nil
        )
        let erroredLabel = GatewayAccountListPresentation.rowAccessibilityLabel(account: errored, now: now)
        XCTAssertTrue(erroredLabel.contains("Codex · user@example.test"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("Needs attention"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("Token expired"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("priority 5"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("weight 10"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("2 succeeded, 3 failed"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("Updated 2m ago"), erroredLabel)
        XCTAssertTrue(erroredLabel.contains("42 percent observed usage"), erroredLabel)

        let emailLess = account(
            "opaque-account-42",
            provider: "claude",
            email: nil,
            disabled: true,
            statusMessage: "   "
        )
        let emailLessLabel = GatewayAccountListPresentation.rowAccessibilityLabel(account: emailLess, now: now)
        XCTAssertTrue(emailLessLabel.contains("Claude · opaque-account-42"), emailLessLabel)
        XCTAssertTrue(emailLessLabel.contains("Disabled"), emailLessLabel)
        XCTAssertFalse(emailLessLabel.contains("priority "), emailLessLabel)
        XCTAssertFalse(emailLessLabel.contains("weight "), emailLessLabel)
        XCTAssertFalse(emailLessLabel.contains(", ,"), emailLessLabel)
    }

    func testGivenSameEmailPlusAndTeamAccountsWhenBuildingRowAccessibilityLabelThenPlanDisambiguatesVoiceOver() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let plus = GatewayAccount(
            id: "codex-plus",
            provider: "codex",
            email: "member@example.test",
            disabled: false,
            planType: "plus"
        )
        let team = GatewayAccount(
            id: "codex-team",
            provider: "codex",
            email: "member@example.test",
            disabled: false,
            planType: "team"
        )
        let peers = [plus, team]

        let plusLabel = GatewayAccountListPresentation.rowAccessibilityLabel(account: plus, peers: peers, now: now)
        let teamLabel = GatewayAccountListPresentation.rowAccessibilityLabel(account: team, peers: peers, now: now)
        XCTAssertTrue(plusLabel.contains("Codex · member@example.test · Plus"), plusLabel)
        XCTAssertTrue(teamLabel.contains("Codex · member@example.test · Team"), teamLabel)

        let explicitLabel = GatewayAccountListPresentation.rowAccessibilityLabel(
            account: team,
            displayIdentity: "member@example.test · Team",
            now: now
        )
        XCTAssertTrue(explicitLabel.contains("Codex · member@example.test · Team"), explicitLabel)
    }

    func testGivenMenuActionsWhenSettingsAddsRowsThenMenuDefaultsStayUnchanged() {
        XCTAssertEqual(GatewayMenuAccountAction.available(for: account("a", provider: "claude")),
                       [.setDisabled(true), .refresh, .remove])
        XCTAssertEqual(GatewayMenuAccountAction.available(for: account("a", provider: "codex"), showsPriority: true),
                       [.setDisabled(true), .setPriority, .refresh, .remove])
    }

    func testGivenMixedAnthropicAndClaudeAccountsWhenListingThenTheyShareOneClaudeTab() {
        let accounts = [
            account("x", provider: "codex"),
            account("a1", provider: "anthropic", email: "a1@example.test", priority: 1),
            account("c1", provider: "claude", email: "c1@example.test", priority: 5),
            account("a2", provider: " Anthropic ", email: "a2@example.test", priority: 3),
            account("g", provider: "antigravity"),
        ]
        XCTAssertEqual(GatewayAccountListPresentation.tabProviders(codexCount: 1, gatewayAccounts: accounts),
                       ["codex", "claude", "antigravity"])
        XCTAssertEqual(GatewayAccountListPresentation.providers(in: accounts), ["codex", "claude", "antigravity"])
        XCTAssertEqual(GatewayAccountListPresentation.accounts(accounts, forProvider: "anthropic").map(\.id),
                       ["a1", "c1", "a2"])
        XCTAssertEqual(GatewayAccountListPresentation.accounts(accounts, forProvider: "CLAUDE").count, 3)

        let claude = GatewayAccountListPresentation.groups(accounts, provider: "anthropic")
        XCTAssertEqual(claude.map(\.provider), ["claude"])
        XCTAssertEqual(claude.first?.title, "Claude")
        XCTAssertEqual(claude.first?.accounts.map(\.id), ["c1", "a2", "a1"])
        XCTAssertEqual(GatewayAccountListPresentation.groups(accounts).map(\.provider),
                       ["codex", "claude", "antigravity"])
    }

    func testGivenAnthropicOnlyRosterWhenListingThenTabIsClaude() {
        let accounts = [account("a1", provider: "anthropic"), account("a2", provider: "ANTHROPIC")]
        XCTAssertEqual(GatewayAccountListPresentation.tabProviders(codexCount: 0, gatewayAccounts: accounts),
                       ["codex", "claude"])
        XCTAssertTrue(
            GatewayAccountListPresentation.providerSortKey("anthropic")
                == GatewayAccountListPresentation.providerSortKey("claude")
        )
    }

    func testGivenGroupsWhenFilteringForAnthropicThenClaudeGroupsReturnInPriorityOrder() {
        var legacy = AccountGroup(name: "Legacy", provider: "claude", memberKeys: ["a1"])
        legacy.provider = "anthropic"
        let top = AccountGroup(name: "Top", provider: "claude", memberKeys: ["c1"])
        let codex = AccountGroup(name: "Codex", provider: "codex", memberKeys: ["x"])
        let groups = [legacy, codex, top]
        XCTAssertEqual(GatewayAccountListPresentation.accountGroups(groups, forProvider: "anthropic").map(\.id),
                       [legacy.id, top.id])
        XCTAssertEqual(GatewayAccountListPresentation.accountGroups(groups, forProvider: " Claude ").map(\.id),
                       [legacy.id, top.id])
        XCTAssertEqual(GatewayAccountListPresentation.accountGroups(groups, forProvider: "codex").map(\.id), [codex.id])
    }
}
