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
                       CutoverPresentation.switchingLockReason)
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
}
