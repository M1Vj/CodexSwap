import XCTest
@testable import CodexSwapApp

final class EngineScopePresentationTests: XCTestCase {
    func testGivenGatewayIsOffWhenShowingCalloutsThenEachOffersOpenGateway() throws {
        let cases: [(EngineScopeSurface, String)] = [
            (.accounts, "sign in to Codex"),
            (.clientConnection, "OpenAI, Anthropic, and Gemini endpoints"),
        ]
        for (surface, messageFragment) in cases {
            let banner = try XCTUnwrap(EngineScopePresentation.banner(for: surface, embeddedGatewayEnabled: false))
            XCTAssertEqual(banner.title, "Embedded gateway is off")
            XCTAssertTrue(banner.message.contains(messageFragment))
            XCTAssertEqual(banner.systemImage, "network")
            XCTAssertEqual(banner.action, .openGateway)
            XCTAssertEqual(banner.action?.title, "Open Gateway")
        }
    }

    func testGivenGatewayIsEnabledWhenShowingSettingsThenNeitherSurfaceShowsACallout() {
        XCTAssertNil(EngineScopePresentation.banner(for: .accounts, embeddedGatewayEnabled: true))
        XCTAssertNil(EngineScopePresentation.banner(for: .clientConnection, embeddedGatewayEnabled: true))
    }

    func testGivenGatewayVersionWhenSummarizingThenOnlyAvailableVersionsAppear() {
        XCTAssertEqual(EngineScopePresentation.engineSummary(gatewayVersion: "v8.1.14"),
                       "Embedded Gateway · CLIProxyAPI v8.1.14")
        for version in [nil, "Unavailable", ""] {
            XCTAssertEqual(EngineScopePresentation.engineSummary(gatewayVersion: version),
                           "Embedded Gateway · CLIProxyAPI")
        }
    }
}
