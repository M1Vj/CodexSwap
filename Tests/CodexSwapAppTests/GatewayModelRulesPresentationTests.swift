import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class GatewayModelRulesPresentationTests: XCTestCase {
    private func alias(
        _ channel: GatewayOAuthChannel = .codex, name: String = "gpt-5-codex", alias: String = "codex-fast",
        displayName: String = "", fork: Bool = false, force: Bool = false,
        existing: [GatewayModelAliasRule] = []
    ) -> GatewayInputValidation<GatewayModelAliasRule> {
        GatewayModelRulesPresentation.validateAlias(
            channel: channel, name: name, alias: alias, displayName: displayName,
            fork: fork, forceMapping: force, existing: existing
        )
    }

    func testGivenEveryChannelWhenTitledThenTitlesAreDistinct() {
        let titles = GatewayOAuthChannel.allCases.map(GatewayModelRulesPresentation.title)
        XCTAssertEqual(titles, ["Codex", "Claude", "Antigravity", "Vertex AI", "AI Studio",
                                "Kimi", "Kimi.ai", "xAI", "Meta", "GitHub Copilot", "Devin"])
        XCTAssertEqual(Set(titles).count, titles.count)
    }

    func testGivenValidAliasWhenValidatedThenTrimmedRuleKeepsFlags() {
        let result = alias(.claude, name: " claude-sonnet-4 ", alias: "sonnet ", displayName: "  Sonnet  ",
                           fork: true, force: true)
        XCTAssertEqual(result, .valid(GatewayModelAliasRule(
            channel: .claude, name: "claude-sonnet-4", alias: "sonnet", displayName: "Sonnet",
            fork: true, forceMapping: true
        )))
        XCTAssertNil(alias(displayName: "   ").value?.displayName)
    }

    func testGivenInvalidAliasFieldsWhenValidatedThenTheMatchingErrorIsShown() {
        XCTAssertEqual(alias(name: ""), .invalid(GatewayModelRulesPresentation.aliasNameError))
        XCTAssertEqual(alias(name: "gpt 5"), .invalid(GatewayModelRulesPresentation.aliasNameError))
        XCTAssertEqual(alias(name: "gpt-*"), .invalid(GatewayModelRulesPresentation.aliasNameError))
        XCTAssertEqual(alias(alias: ""), .invalid(GatewayModelRulesPresentation.aliasAliasError))
        XCTAssertEqual(alias(alias: "fast*"), .invalid(GatewayModelRulesPresentation.aliasAliasError))
        XCTAssertEqual(alias(name: "same", alias: "same"), .invalid(GatewayModelRulesPresentation.aliasSameAsNameError))
        XCTAssertEqual(GatewayModelRulesPresentation.aliasSameAsNameError,
                       "Alias must differ from the upstream model name.")
        // Case-only alias is preserved to match CLIProxyAPI SanitizeOAuthModelAlias.
        XCTAssertNotNil(alias(name: "GPT-5", alias: "gpt-5").value)
        XCTAssertEqual(alias(displayName: "two\nlines"), .invalid(GatewayModelRulesPresentation.displayNameError))
        XCTAssertEqual(alias(displayName: String(repeating: "n", count: 121)),
                       .invalid(GatewayModelRulesPresentation.displayNameError))
    }

    func testGivenExistingAliasWhenAddingCaseVariantThenDuplicateIsRejectedPerChannel() {
        let existing = [GatewayModelAliasRule(channel: .codex, name: "gpt-5-codex", alias: "codex-fast")]
        XCTAssertEqual(alias(name: "GPT-5-CODEX", alias: "Codex-Fast", existing: existing),
                       .invalid(GatewayModelRulesPresentation.aliasDuplicateError("Codex-Fast", channel: .codex)))
        // Unique alias per channel even when upstream model name differs.
        XCTAssertEqual(alias(name: "gpt-5-mini", alias: "CODEX-FAST", existing: existing),
                       .invalid(GatewayModelRulesPresentation.aliasDuplicateError("CODEX-FAST", channel: .codex)))
        XCTAssertNotNil(alias(.claude, existing: existing).value)
        XCTAssertNotNil(alias(.kimiAI, existing: existing).value)
        XCTAssertNotNil(alias(alias: "codex-other", existing: existing).value)
        XCTAssertEqual(GatewayModelRulesPresentation.aliasDuplicateError("fast", channel: .copilot),
                       "Alias fast is already used for GitHub Copilot.")
    }

    func testGivenFullAliasListWhenAddingThenCapIsEnforced() {
        let full = (0..<GatewayModelRulesOptions.maxAliases).map {
            GatewayModelAliasRule(channel: .codex, name: "m\($0)", alias: "a\($0)")
        }
        XCTAssertEqual(alias(existing: full), .invalid(GatewayModelRulesPresentation.aliasCapError))
        XCTAssertEqual(GatewayModelRulesPresentation.aliasCapError, "You can add up to 100 aliases.")
    }

    func testGivenExclusionPatternsWhenValidatedThenWildcardsAreAllowed() {
        XCTAssertEqual(GatewayModelRulesPresentation.validateExclusion(channel: .claude, pattern: " claude-3-5-haiku-* ", existing: []),
                       .valid(GatewayExcludedModelRule(channel: .claude, pattern: "claude-3-5-haiku-*")))
        XCTAssertEqual(GatewayModelRulesPresentation.validateExclusion(channel: .codex, pattern: "gpt-5-codex-mini", existing: []),
                       .valid(GatewayExcludedModelRule(channel: .codex, pattern: "gpt-5-codex-mini")))
        for bad in ["", "two words", "bad\tpattern", String(repeating: "x", count: 161)] {
            XCTAssertEqual(GatewayModelRulesPresentation.validateExclusion(channel: .codex, pattern: bad, existing: []),
                           .invalid(GatewayModelRulesPresentation.exclusionPatternError), bad)
        }
    }

    func testGivenExistingExclusionWhenAddingDuplicateOrPastCapThenItIsRejected() {
        let existing = [GatewayExcludedModelRule(channel: .codex, pattern: "gpt-5-*")]
        XCTAssertEqual(GatewayModelRulesPresentation.validateExclusion(channel: .codex, pattern: "GPT-5-*", existing: existing),
                       .invalid(GatewayModelRulesPresentation.exclusionDuplicateError("GPT-5-*", channel: .codex)))
        XCTAssertNotNil(GatewayModelRulesPresentation.validateExclusion(channel: .xai, pattern: "gpt-5-*", existing: existing).value)
        let full = (0..<GatewayModelRulesOptions.maxExcludedModels).map {
            GatewayExcludedModelRule(channel: .codex, pattern: "m\($0)")
        }
        XCTAssertEqual(GatewayModelRulesPresentation.validateExclusion(channel: .codex, pattern: "new", existing: full),
                       .invalid(GatewayModelRulesPresentation.exclusionCapError))
        XCTAssertEqual(GatewayModelRulesPresentation.exclusionCapError, "You can exclude up to 200 models.")
    }

    func testGivenRulesWhenSortedThenChannelTitleThenNameOrderIsUsed() {
        let aliases = [
            GatewayModelAliasRule(channel: .codex, name: "b", alias: "x"),
            GatewayModelAliasRule(channel: .claude, name: "z", alias: "y"),
            GatewayModelAliasRule(channel: .codex, name: "A", alias: "x"),
        ]
        XCTAssertEqual(GatewayModelRulesPresentation.sortedAliases(aliases).map(\.id),
                       ["claude:z->y", "codex:A->x", "codex:b->x"])
        let exclusions = [
            GatewayExcludedModelRule(channel: .xai, pattern: "a"),
            GatewayExcludedModelRule(channel: .antigravity, pattern: "b"),
            GatewayExcludedModelRule(channel: .antigravity, pattern: "A*"),
        ]
        XCTAssertEqual(GatewayModelRulesPresentation.sortedExclusions(exclusions).map(\.id),
                       ["antigravity:A*", "antigravity:b", "xai:a"])
    }

    func testGivenRulesWhenFormattedThenMappingSummaryAndAccessibilityReadWell() {
        let rule = GatewayModelAliasRule(channel: .codex, name: "gpt-5", alias: "fast", displayName: "Fast",
                                         fork: true, forceMapping: true)
        XCTAssertEqual(GatewayModelRulesPresentation.mapping(rule), "gpt-5 → fast")
        XCTAssertEqual(GatewayModelRulesPresentation.aliasAccessibilityLabel(rule),
                       "Codex alias fast for gpt-5, shown as Fast, keeps the original model, forces response mapping")
        XCTAssertEqual(GatewayModelRulesPresentation.summary(GatewayModelRulesOptions()), "No rules")
        XCTAssertTrue(GatewayModelRulesPresentation.isEmpty(GatewayModelRulesOptions()))
        let rules = GatewayModelRulesOptions(
            aliases: [rule], excludedModels: [.init(channel: .codex, pattern: "a"), .init(channel: .codex, pattern: "b")]
        )
        XCTAssertEqual(GatewayModelRulesPresentation.summary(rules), "1 alias · 2 exclusions")
        XCTAssertFalse(GatewayModelRulesPresentation.isEmpty(rules))
    }
}
