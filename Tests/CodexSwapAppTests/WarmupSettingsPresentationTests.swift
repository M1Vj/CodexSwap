import XCTest
@testable import CodexSwapApp
@testable import SwapKit

final class WarmupSettingsPresentationTests: XCTestCase {
    func testGivenExcludedAccountWhenPresentingThenProtectedRegardlessOfRoutingOrToggle() {
        for routingEnabled in [true, false] {
            for warmsWhenPaused in [true, false] {
                let presentation = WarmupAccountAccessPresentation(
                    isAllowed: false,
                    routingEnabled: routingEnabled,
                    warmsWhenRoutingPaused: warmsWhenPaused
                )
                XCTAssertEqual(presentation, .protected)
                XCTAssertEqual(presentation.statusText, "Protected — no warm-up requests")
                XCTAssertEqual(presentation.accessibilityHint, "Protected. No warm-up requests are sent.")
            }
        }
    }

    func testGivenAllowedActiveAccountWhenPresentingThenAllowedRegardlessOfToggle() {
        for warmsWhenPaused in [true, false] {
            let presentation = WarmupAccountAccessPresentation(
                isAllowed: true,
                routingEnabled: true,
                warmsWhenRoutingPaused: warmsWhenPaused
            )
            XCTAssertEqual(presentation, .allowed)
            XCTAssertEqual(presentation.statusText, "Allowed")
            XCTAssertEqual(presentation.accessibilityHint, "Allowed.")
        }
    }

    func testGivenAllowedPausedAccountAndToggleOffWhenPresentingThenSkippedPointingToToggle() {
        let presentation = WarmupAccountAccessPresentation(
            isAllowed: true,
            routingEnabled: false,
            warmsWhenRoutingPaused: false
        )
        XCTAssertEqual(presentation, .routingPausedSkipped)
        XCTAssertEqual(presentation.statusText, "Routing paused · skipped (turn on paused warm-up above)")
        XCTAssertEqual(
            presentation.accessibilityHint,
            "Routing paused. Skipped. Turn on Warm Accounts with Routing Paused above to include it."
        )
    }

    func testGivenAllowedPausedAccountAndToggleOnWhenPresentingThenWarmUpAllowed() {
        let presentation = WarmupAccountAccessPresentation(
            isAllowed: true,
            routingEnabled: false,
            warmsWhenRoutingPaused: true
        )
        XCTAssertEqual(presentation, .routingPausedWillWarm)
        XCTAssertEqual(presentation.statusText, "Routing paused · warm-up allowed")
        XCTAssertEqual(presentation.accessibilityHint, "Routing paused. Eligible for warm-up.")
    }

    func testGivenArchivedAllowedAccountWhenPresentingThenArchivedRegardlessOfRoutingOrToggle() {
        for routingEnabled in [true, false] {
            for warmsWhenPaused in [true, false] {
                let presentation = WarmupAccountAccessPresentation(
                    isAllowed: true,
                    isArchived: true,
                    routingEnabled: routingEnabled,
                    warmsWhenRoutingPaused: warmsWhenPaused
                )
                XCTAssertEqual(presentation, .archived)
                XCTAssertEqual(presentation.statusText, "Archived — skipped")
                XCTAssertEqual(presentation.accessibilityStatusText, "Archived, skipped")
                XCTAssertEqual(presentation.accessibilityHint, "Archived. Warm-up requests are never sent.")
            }
        }
    }

    func testGivenArchivedExcludedAccountWhenPresentingThenProtectedTakesPrecedence() {
        let presentation = WarmupAccountAccessPresentation(
            isAllowed: false,
            isArchived: true,
            routingEnabled: true,
            warmsWhenRoutingPaused: true
        )
        XCTAssertEqual(presentation, .protected)
    }

    func testGivenEveryPresentationWhenSpeakingStatusThenNoVisualSeparators() {
        let expected: [WarmupAccountAccessPresentation: String] = [
            .protected: "Protected, no warm-up requests",
            .archived: "Archived, skipped",
            .allowed: "Allowed",
            .routingPausedWillWarm: "Routing paused, warm-up allowed",
            .routingPausedSkipped: "Routing paused, skipped, turn on paused warm-up above",
        ]
        for (presentation, spoken) in expected {
            XCTAssertEqual(presentation.accessibilityStatusText, spoken)
            XCTAssertFalse(presentation.accessibilityStatusText.contains("·"), "\(presentation)")
            XCTAssertFalse(presentation.accessibilityStatusText.contains("—"), "\(presentation)")
        }
    }

    func testGivenEveryAccessStateWhenPresentingThenWarmingStatesMatchEngineEligibility() {
        for isAllowed in [true, false] {
            for isArchived in [true, false] {
                for routingEnabled in [true, false] {
                    for warmDisabledRoutingAccounts in [true, false] {
                        var account = Account(alias: "parity", accessToken: "token", routingEnabled: routingEnabled)
                        account.archivedAt = isArchived ? Date() : nil
                        var settings = Settings.default
                        settings.warmDisabledRoutingAccounts = warmDisabledRoutingAccounts
                        settings.warmupExcludedAccounts = isAllowed ? [] : [account.alias]

                        let presentation = WarmupAccountAccessPresentation(
                            isAllowed: isAllowed,
                            isArchived: account.isArchived,
                            routingEnabled: routingEnabled,
                            warmsWhenRoutingPaused: warmDisabledRoutingAccounts
                        )
                        let presentedAsWarming = presentation == .allowed || presentation == .routingPausedWillWarm

                        XCTAssertEqual(
                            presentedAsWarming,
                            AppEngine.quotaWarmupEligible(account, settings: settings),
                            "isAllowed=\(isAllowed) isArchived=\(isArchived) routingEnabled=\(routingEnabled) warmDisabledRoutingAccounts=\(warmDisabledRoutingAccounts)"
                        )
                    }
                }
            }
        }
    }

    func testGivenPausedWarmupOffWhenConfirmingThenCopyOmitsPausedNote() {
        let automatic = WarmupConfirmationCopy.automatic(warmDisabledRoutingAccounts: false)
        XCTAssertEqual(automatic.title, "Automatically warm allowed accounts?")
        XCTAssertEqual(automatic.button, "Enable Automatic Warm-up")
        XCTAssertEqual(
            automatic.message,
            "CodexSwap will send one small, real Codex request per allowed and eligible account when a new 5-hour cycle is available. Protected accounts are never warmed. This consumes a small amount of quota. OpenAI does not guarantee that one request starts every displayed quota window."
        )

        let manual = WarmupConfirmationCopy.manual(warmDisabledRoutingAccounts: false)
        XCTAssertEqual(manual.title, "Warm all allowed accounts now?")
        XCTAssertEqual(manual.button, "Warm Accounts")
        XCTAssertEqual(
            manual.message,
            "This forces one small, real Codex request through each allowed and eligible account, even if it was already warmed during the current cycle. Protected accounts are never warmed."
        )
    }

    func testGivenPausedWarmupOnWhenConfirmingThenCopyMentionsPausedAccountsStayOutOfRouting() {
        for copy in [
            WarmupConfirmationCopy.automatic(warmDisabledRoutingAccounts: true),
            WarmupConfirmationCopy.manual(warmDisabledRoutingAccounts: true),
        ] {
            XCTAssertTrue(copy.message.contains("routing paused"))
            XCTAssertTrue(copy.message.contains("aren’t protected will also be warmed"))
            XCTAssertTrue(copy.message.contains("excluded from normal routing"))
            XCTAssertTrue(copy.message.contains("Protected accounts are never warmed."))
        }
        XCTAssertTrue(
            WarmupConfirmationCopy.automatic(warmDisabledRoutingAccounts: true).message
                .hasSuffix("OpenAI does not guarantee that one request starts every displayed quota window.")
        )
    }

    func testGivenAutomaticWarmupEnabledWhenWideningToPausedAccountsThenConsentCopyExplainsScope() {
        let copy = WarmupConfirmationCopy.warmPausedWhileAutomaticEnabled
        XCTAssertEqual(copy.title, "Warm accounts with routing paused?")
        XCTAssertEqual(copy.button, "Enable for Paused Accounts")
        XCTAssertEqual(
            copy.message,
            "Automatic warm-up is already enabled, so allowed accounts with routing paused will begin receiving one small, real Codex warm-up request per new 5-hour cycle while remaining excluded from normal routing. Protected accounts are never warmed. This consumes a small amount of quota."
        )
        XCTAssertFalse(copy.message.contains(" also "))
        XCTAssertTrue(copy.message.contains("routing paused"))
        XCTAssertTrue(copy.message.contains("excluded from normal routing"))
        XCTAssertTrue(copy.message.contains("Protected accounts are never warmed."))
    }
}
