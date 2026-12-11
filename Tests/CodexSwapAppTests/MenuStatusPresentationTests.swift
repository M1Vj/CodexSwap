import AppKit
import XCTest
@testable import SwapKit
@testable import CodexSwapApp

@MainActor
final class MenuStatusPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100_000)

    private func input(_ configure: (inout MenuStatusInput) -> Void = { _ in }) -> MenuStatusInput {
        var value = MenuStatusInput(
            proxyPort: 58_432,
            servedCount: 5,
            gatewayPhase: .running,
            gatewayStatus: .reachable,
            accountCount: 2,
            eligibleAccountCount: 2,
            now: now
        )
        configure(&value)
        return value
    }

    func testHealthTierDerivationCoversEveryTier() {
        let cases: [(MenuStatusInput, MenuHealthTier)] = [
            (input(), .ok),
            (input { $0.tasksRunning = true }, .working),
            (input { $0.lastActivityAt = now.addingTimeInterval(-10) }, .working),
            (input { $0.proxyPort = nil }, .offline),
            (input { $0.routingState = .needsRepair("fixture") }, .error),
            (input { $0.gatewayBlockedReason = "A previous migration was interrupted." }, .error),
            (input { $0.gatewayEnabled = false }, .error),
            (input { $0.gatewayPhase = .crashed }, .error),
            (input { $0.gatewayStatus = .unreachable }, .degraded),
            (input { $0.gatewayPhase = .starting }, .degraded),
            (input { $0.localProxyRestoreFailed = true }, .degraded),
            (input { $0.eligibleAccountCount = 0 }, .degraded),
        ]
        for (index, (value, expected)) in cases.enumerated() {
            XCTAssertEqual(MenuStatusPresentation(value).tier, expected, "case \(index)")
        }
    }

    func testEachTierHasADistinctGlyphAndWorkingUsesAnActivitySpecificGlyph() {
        let ok = MenuStatusPresentation(input())
        let degraded = MenuStatusPresentation(input { $0.eligibleAccountCount = 0 })
        let error = MenuStatusPresentation(input { $0.routingState = .needsRepair("fixture") })
        let offline = MenuStatusPresentation(input { $0.proxyPort = nil })
        let working = MenuStatusPresentation(input { $0.tasksRunning = true })
        let routing = MenuStatusPresentation(input { $0.lastActivityAt = now.addingTimeInterval(-10) })

        XCTAssertEqual(routing.tier, .working)
        XCTAssertEqual(Set([ok, degraded, error, offline, working, routing].map(\.symbolName)).count, 6)
        XCTAssertEqual(degraded.tint, .orange)
        XCTAssertEqual(degraded.tint.color, .systemOrange)
        XCTAssertEqual(error.tint, .red)
        XCTAssertEqual(error.tint.color, .systemRed)
        XCTAssertEqual(working.tint, .green)
        XCTAssertTrue(ok.usesTemplateImage)
        XCTAssertTrue(offline.usesTemplateImage)
        XCTAssertFalse(error.usesTemplateImage)
    }

    func testAccessibilityDescriptionNamesAppAndState() {
        XCTAssertEqual(MenuStatusPresentation(input()).accessibilityDescription, "CodexSwap, Ready")
        XCTAssertEqual(
            MenuStatusPresentation(input { $0.gatewayPhase = .crashed }).accessibilityDescription,
            "CodexSwap, Needs attention — gateway crashed"
        )
        XCTAssertEqual(
            MenuStatusPresentation(input { $0.gatewayStatus = .unreachable }).accessibilityDescription,
            "CodexSwap, Degraded — gateway unreachable"
        )
    }

    func testSummaryTitleDescribesRoutingActivityAndGatewayHealth() {
        XCTAssertEqual(MenuStatusPresentation(input()).summaryTitle, "● Ready — idle · 5 served")
        XCTAssertEqual(MenuStatusPresentation(input { $0.servedCount = 0 }).summaryTitle,
                       "● Ready — waiting for Codex on :58432")
        XCTAssertEqual(MenuStatusPresentation(input {
            $0.lastActivityAt = now.addingTimeInterval(-60)
            $0.lastActivityAlias = "fixture"
        }).summaryTitle, "● Working — fixture · 1m ago")
        XCTAssertEqual(MenuStatusPresentation(input { $0.routingState = .disabled }).summaryTitle,
                       "● Proxy ready — routing disabled")
        XCTAssertEqual(MenuStatusPresentation(input { $0.gatewayPhase = .crashed }).summaryTitle,
                       "⚠ Gateway crashed — restart from Providers")
        XCTAssertEqual(MenuStatusPresentation(input { $0.gatewayStatus = .unreachable }).summaryTitle,
                       "⚠ Gateway unreachable")
        XCTAssertEqual(MenuStatusPresentation(input { $0.proxyPort = nil }).summaryTitle,
                       "○ Offline — proxy not running")
    }

    func testBlockedGatewayReportsErrorWithReasonEvenWhenDisabled() {
        let blocked = MenuStatusPresentation(input {
            $0.gatewayBlockedReason = "  A previous migration was interrupted.\n"
            $0.gatewayEnabled = false
            $0.routingState = .needsRepair("fixture")
        })

        XCTAssertEqual(blocked.tier, .error)
        XCTAssertEqual(blocked.reason, "gateway blocked")
        XCTAssertEqual(blocked.summaryTitle, "⚠ Gateway blocked — A previous migration was interrupted.")
    }

    func testDisabledGatewayReportsErrorAndPointsToSettings() {
        let disabled = MenuStatusPresentation(input {
            $0.gatewayEnabled = false
            $0.gatewayPhase = .crashed
        })

        XCTAssertEqual(disabled.tier, .error)
        XCTAssertEqual(disabled.reason, "gateway off")
        XCTAssertEqual(disabled.summaryTitle, "⚠ Embedded gateway off — turn it on in Gateway settings")
    }

    func testRoutingRepairTakesPrecedenceOverUnreachableOrStartingGateway() {
        for (phase, status) in [(GatewayRuntime.Phase.running, GatewayStatus.unreachable), (.starting, .reachable)] {
            let repair = MenuStatusPresentation(input {
                $0.gatewayPhase = phase
                $0.gatewayStatus = status
                $0.routingState = .needsRepair("fixture")
            })
            XCTAssertEqual(repair.tier, .error)
            XCTAssertEqual(repair.reason, "routing needs repair")
            XCTAssertEqual(repair.summaryTitle, "⚠ Proxy ready — routing needs repair")
        }
    }

    func testTierAndSummaryTitleStayAlignedAcrossDegradedAndErrorStates() {
        let crashedLocked = MenuStatusPresentation(input {
            $0.gatewayPhase = .crashed
            $0.settingsLocked = true
        })
        XCTAssertEqual(crashedLocked.tier, .error)
        XCTAssertEqual(crashedLocked.summaryTitle, "⚠ Gateway crashed — open Gateway settings")

        let localProxyDegraded = MenuStatusPresentation(input { $0.localProxyRestoreFailed = true })
        XCTAssertEqual(localProxyDegraded.tier, .degraded)
        XCTAssertEqual(localProxyDegraded.reason, "local proxy didn't start")
        XCTAssertEqual(localProxyDegraded.summaryTitle, "⚠ Local proxy didn't start — open Gateway settings")

        let crashOverLocalProxy = MenuStatusPresentation(input {
            $0.gatewayPhase = .crashed
            $0.localProxyRestoreFailed = true
        })
        XCTAssertEqual(crashOverLocalProxy.tier, .error)
        XCTAssertEqual(crashOverLocalProxy.reason, "gateway crashed")

        let zeroEligible = MenuStatusPresentation(input { $0.eligibleAccountCount = 0 })
        XCTAssertEqual(zeroEligible.tier, .degraded)
        XCTAssertEqual(zeroEligible.summaryTitle, "⚠ Degraded — no accounts available")

        let unhealthyInputs = [
            input { $0.gatewayBlockedReason = "A previous migration rollback failed." },
            input { $0.gatewayEnabled = false },
            input { $0.routingState = .needsRepair("fixture") },
            input { $0.gatewayPhase = .crashed },
            input { $0.gatewayPhase = .starting },
            input { $0.gatewayStatus = .unreachable },
            input { $0.localProxyRestoreFailed = true },
            input { $0.eligibleAccountCount = 0 },
            input {
                $0.eligibleAccountCount = 0
                $0.routingState = .disabled
            },
        ]
        for (index, sample) in unhealthyInputs.enumerated() {
            let presentation = MenuStatusPresentation(sample)
            XCTAssertTrue(presentation.tier == .degraded || presentation.tier == .error, "case \(index)")
            XCTAssertFalse(presentation.summaryTitle.hasPrefix("●"), "case \(index): \(presentation.summaryTitle)")
        }
    }
}
