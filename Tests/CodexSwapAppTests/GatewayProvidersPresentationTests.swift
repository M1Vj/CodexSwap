import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class GatewayProvidersPresentationTests: XCTestCase {
    func testGivenEveryProviderEnumWhenTitledThenTitlesAreDistinctAndReadable() {
        XCTAssertEqual(GatewayWebSearchCacheTTL.allCases.map(GatewayProvidersPresentation.title),
                       ["1 hour", "6 hours", "24 hours", "72 hours"])
        XCTAssertEqual(GatewayStreamBootstrapTimeout.allCases.map(GatewayProvidersPresentation.title),
                       ["No limit", "10 seconds", "20 seconds", "30 seconds", "60 seconds"])
        XCTAssertEqual(GatewayAntigravityEndpointMode.allCases.map(GatewayProvidersPresentation.title),
                       ["v1internal (Default)", "Auto", "v1alpha"])
        XCTAssertEqual(GatewayTOSPauseWindow.allCases.map(GatewayProvidersPresentation.title),
                       ["Off", "1 hour", "6 hours", "12 hours", "24 hours"])
        XCTAssertEqual(GatewayImageGenerationMode.allCases.map(GatewayProvidersPresentation.title),
                       ["Enabled", "Images API only", "Passthrough", "Disabled everywhere"])
        XCTAssertEqual(GatewayVideoCacheTTL.allCases.map(GatewayProvidersPresentation.title),
                       ["1 hour", "3 hours", "6 hours", "12 hours", "24 hours"])
    }

    func testGivenHelpersWhenPresentedThenEachChoiceHasADistinctOneLineHelper() {
        let endpointHelpers = GatewayAntigravityEndpointMode.allCases.map(GatewayProvidersPresentation.helper)
        let imageHelpers = GatewayImageGenerationMode.allCases.map(GatewayProvidersPresentation.helper)
        for helpers in [endpointHelpers, imageHelpers] {
            XCTAssertEqual(Set(helpers).count, helpers.count)
            XCTAssertTrue(helpers.allSatisfy { !$0.isEmpty && !$0.contains("\n") })
        }
        XCTAssertEqual(
            GatewayProvidersPresentation.helper(.v1alpha),
            "Prefer the v1alpha directory; auth, permission, location, and quota denials do not fall back."
        )
        XCTAssertEqual(
            GatewayProvidersPresentation.helper(.disabledAll),
            "Disable image_generation on all routes and return 404 for /v1/images/*."
        )
        XCTAssertEqual(
            GatewayProvidersPresentation.claudeSessionDatePinKVStoreCaption,
            "Applies only when the local KV store is disabled in Gateway › Network; otherwise session date pins persist permanently."
        )
    }

    func testGivenSessionDatePinWhenLabeledThenZeroExplainsHourContinuity() {
        XCTAssertEqual(GatewayProvidersPresentation.sessionDatePinLabel(0), "Off (1h continuity)")
        XCTAssertEqual(GatewayProvidersPresentation.sessionDatePinLabel(1), "1 day")
        XCTAssertEqual(GatewayProvidersPresentation.sessionDatePinLabel(7), "7 days")
    }

    func testGivenWebSearchCacheLimitWhenSteppedThenItSnapsToSixtyFourInsideRange() {
        XCTAssertEqual(GatewayProvidersPresentation.steppedWebSearchCacheLimit(1000), 960)
        XCTAssertEqual(GatewayProvidersPresentation.steppedWebSearchCacheLimit(10), 64)
        XCTAssertEqual(GatewayProvidersPresentation.steppedWebSearchCacheLimit(9999), 4096)
        XCTAssertEqual(GatewayProvidersPresentation.webSearchCacheLimitLabel(1024), "1024 entries")
    }

    func testGivenCustomUpstreamCompressionSizeWhenParsedThenRangeIsEnforced() {
        XCTAssertEqual(GatewayProvidersPresentation.parseCompressionMinBytes("512"), .valid(512))
        XCTAssertEqual(GatewayProvidersPresentation.parseCompressionMinBytes("2000000"),
                       .invalid(GatewayProvidersPresentation.compressionMinBytesError))
    }

    func testGivenDefaultOptionsWhenSummarizedThenEverySectionReadsDefaults() {
        let options = GatewayProviderOptions()
        XCTAssertTrue(GatewayProvidersPresentation.isDefault(options))
        for section in GatewayProviderSection.allCases {
            XCTAssertTrue(GatewayProvidersPresentation.isDefault(section, options), section.title)
            XCTAssertEqual(GatewayProvidersPresentation.summary(section, options), "Defaults", section.title)
        }
        XCTAssertEqual(GatewayProviderSection.allCases.map(\.title),
                       ["Codex", "Claude", "Antigravity", "xAI & Devin", "Multimedia"])
    }

    func testGivenCodexChangesWhenSummarizedThenEnabledFeaturesAreListed() {
        let options = GatewayProviderOptions(
            codexEnableApplyPatch: true, codexOptimizeMultiAgentV2: true,
            codexWebSearchCacheEnabled: true, codexWebSearchCacheTTL: .sixHours,
            codexWebsocketCompression: false
        )
        XCTAssertEqual(GatewayProvidersPresentation.summary(.codex, options),
                       "Multi-Agent v2 · apply_patch · search cache 6h · no WebSocket deflate")
        XCTAssertFalse(GatewayProvidersPresentation.isDefault(.codex, options))
        XCTAssertTrue(GatewayProvidersPresentation.isDefault(.claude, options))

        // Nested Codex fields changed while parent toggles remain off must never display "Defaults".
        let nestedOnlyCases: [GatewayProviderOptions] = [
            GatewayProviderOptions(codexWebSearchCacheTTL: .sixHours),
            GatewayProviderOptions(codexWebSearchCacheLimit: 512),
            GatewayProviderOptions(codexStreamBootstrapTimeout: .twentySeconds),
            GatewayProviderOptions(codexUpstreamRequestCompressionMinBytes: 4096),
        ]
        for nested in nestedOnlyCases {
            XCTAssertFalse(GatewayProvidersPresentation.isDefault(.codex, nested))
            XCTAssertEqual(GatewayProvidersPresentation.summary(.codex, nested), GatewayProvidersPresentation.customizedSummary)
        }

        // Active parent toggles surface non-default nested values in summary.
        let nestedActive = GatewayProviderOptions(
            codexWebSearchCacheEnabled: true,
            codexWebSearchCacheTTL: .oneHour,
            codexWebSearchCacheLimit: 512,
            codexStreamBootstrapBuffering: true,
            codexStreamBootstrapTimeout: .twentySeconds,
            codexUpstreamRequestCompression: true,
            codexUpstreamRequestCompressionMinBytes: 4096
        )
        XCTAssertEqual(
            GatewayProvidersPresentation.summary(.codex, nestedActive),
            "bootstrap buffering 20s · search cache 1h, 512 entries · zstd ≥ 4 KB"
        )
    }

    func testGivenClaudeChangesWhenSummarizedThenDatePinAndScopeAreListed() {
        let options = GatewayProviderOptions(
            claudeToolSearch: true, claudeSessionDatePinDays: 0, claudeOAuthIncludeCreateAPIKey: false
        )
        XCTAssertEqual(GatewayProvidersPresentation.summary(.claude, options),
                       "tool_search · date pin Off (1h continuity) · no create_api_key scope")
    }

    func testGivenAntigravityXAIDevinAndMultimediaChangesWhenSummarizedThenEachSectionReportsItsOwn() {
        let options = GatewayProviderOptions(
            antigravityCredits: false, antigravityEndpointMode: .auto, antigravityTOSPauseWindow: .sixHours,
            xaiInjectXSearch: true, devinModelLevelCooling: true,
            disableImageGeneration: .chatDisabled, videoResultAuthCacheTTL: .twelveHours
        )
        XCTAssertEqual(GatewayProvidersPresentation.summary(.antigravity, options), "no credits · Auto · TOS pause 6h")
        XCTAssertEqual(GatewayProvidersPresentation.summary(.xaiDevin, options), "x_search · Devin model cooling")
        XCTAssertEqual(GatewayProvidersPresentation.summary(.multimedia, options),
                       "Images API only · video cache 12 hours")
        XCTAssertTrue(GatewayProvidersPresentation.isDefault(.codex, options))
    }

    func testGivenCustomOptionsWhenRestoringOneSectionThenOnlyThatSectionResets() {
        let original = GatewayProviderOptions(
            codexOptimizeMultiAgentV2: true, codexWebSearchCacheLimit: 128, codexDisableCloaking: true,
            claudeDisableCloakMode: true, antigravityConnectionPoolEnabled: true,
            xaiInjectXSearch: true, disableImageGeneration: .disabledAll
        )
        for section in GatewayProviderSection.allCases {
            var options = original
            section.restoreDefaults(&options)
            XCTAssertTrue(GatewayProvidersPresentation.isDefault(section, options), section.title)
            for other in GatewayProviderSection.allCases where other != section {
                XCTAssertEqual(GatewayProvidersPresentation.summary(other, options),
                               GatewayProvidersPresentation.summary(other, original), "\(section) touched \(other)")
            }
        }
        var all = original
        GatewayProviderSection.allCases.forEach { $0.restoreDefaults(&all) }
        XCTAssertEqual(all, GatewayProviderOptions())
    }
}
