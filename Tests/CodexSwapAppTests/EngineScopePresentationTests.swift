@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class EngineScopePresentationTests: XCTestCase {
    func testGivenLegacyOnlyFeaturesWhenLegacyEngineIsActiveThenNoBannerIsShown() {
        for feature in [EngineScopedFeature.interactiveExhaustionPolicy, .legacyRotation, .taskBoardAllowedAccounts] {
            XCTAssertEqual(feature.scope, .legacyOnly)
            XCTAssertNil(EngineScopePresentation.banner(for: feature, engine: .legacy))
            XCTAssertNotNil(EngineScopePresentation.banner(for: feature, engine: .gateway))
        }
    }

    func testGivenGatewayModeWhenShowingInteractiveExhaustionPolicyThenBannerPointsToGatewayRetries() throws {
        let banner = try XCTUnwrap(EngineScopePresentation.banner(for: .interactiveExhaustionPolicy, engine: .gateway))
        XCTAssertEqual(banner.title, "Legacy engine only")
        XCTAssertEqual(banner.message, "Gateway handles 429s via Retries & Cooldown")
        XCTAssertEqual(banner.action, .openGateway)
        XCTAssertEqual(banner.action?.title, "Open Gateway")
    }

    func testGivenGatewayModeWhenShowingLegacyRotationThenBannerExplainsRollbackWithoutAction() throws {
        let banner = try XCTUnwrap(EngineScopePresentation.banner(for: .legacyRotation, engine: .gateway))
        XCTAssertNil(banner.action)
        XCTAssertTrue(banner.message.contains("rollback"))
    }

    func testGivenGatewayModeWhenShowingTaskBoardAccountsThenBannerOffersGateway() throws {
        let banner = try XCTUnwrap(EngineScopePresentation.banner(for: .taskBoardAllowedAccounts, engine: .gateway))
        XCTAssertEqual(banner.title, "Legacy engine only")
        XCTAssertEqual(
            banner.message,
            "Gateway mode suspends account-scoped Task Board runs. Allowed Accounts applies again after rollback."
        )
        XCTAssertEqual(banner.action, .openGateway)
    }

    func testGivenGatewayRoutingPolicyWhenLegacyEngineIsActiveThenBannerScopesItToGatewayTraffic() throws {
        XCTAssertEqual(EngineScopedFeature.gatewayRoutingPolicy.scope, .gatewayOnly)
        XCTAssertNil(EngineScopePresentation.banner(for: .gatewayRoutingPolicy, engine: .gateway))
        let banner = try XCTUnwrap(EngineScopePresentation.banner(for: .gatewayRoutingPolicy, engine: .legacy))
        XCTAssertEqual(banner.title, "Embedded gateway only")
        XCTAssertNil(banner.action)
    }

    func testGivenGatewayIsOffWhenShowingCalloutsThenEachOffersOpenGateway() {
        for context in [GatewayOffContext.accounts, .clientConnection] {
            let copy = EngineScopePresentation.gatewayOffCallout(context)
            XCTAssertEqual(copy.action, .openGateway)
            XCTAssertFalse(copy.message.isEmpty)
        }
        let connect = EngineScopePresentation.gatewayOffCallout(.clientConnection)
        XCTAssertTrue(connect.message.contains("T3 Code Quota Hub"))
        XCTAssertTrue(connect.message.contains("Codex front door"))
    }

    func testGivenEngineWhenSummarizingThenGatewayIncludesVersionAndLegacyNamesSwiftProxy() {
        XCTAssertEqual(EngineScopePresentation.engineSummary(engine: .gateway, gatewayVersion: "v8.1.14"),
                       "Embedded Gateway · CLIProxyAPI v8.1.14")
        XCTAssertEqual(EngineScopePresentation.engineSummary(engine: .gateway, gatewayVersion: nil),
                       "Embedded Gateway · CLIProxyAPI")
        XCTAssertEqual(EngineScopePresentation.engineSummary(engine: .gateway, gatewayVersion: "Unavailable"),
                       "Embedded Gateway · CLIProxyAPI")
        XCTAssertEqual(EngineScopePresentation.engineSummary(engine: .gateway, gatewayVersion: ""),
                       "Embedded Gateway · CLIProxyAPI")
        XCTAssertEqual(EngineScopePresentation.engineSummary(engine: .legacy, gatewayVersion: "v8.1.14"),
                       "Legacy Swift proxy")
    }

    func testGivenScopeWhenCheckingActiveEngineThenOnlyMatchingEngineIsActive() {
        XCTAssertTrue(EngineScope.legacyOnly.isActive(for: .legacy))
        XCTAssertFalse(EngineScope.legacyOnly.isActive(for: .gateway))
        XCTAssertTrue(EngineScope.gatewayOnly.isActive(for: .gateway))
        XCTAssertFalse(EngineScope.gatewayOnly.isActive(for: .legacy))
    }
}
