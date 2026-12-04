import Foundation
import SwapKit

/// Copy and validation for CLIProxyAPI `oauth.model-alias` and `oauth.excluded-models`.
enum GatewayModelRulesPresentation {
    static let aliasNameError = "Enter the upstream model ID without spaces or wildcards."
    static let aliasAliasError = "Enter a client alias without spaces or wildcards."
    static let aliasSameAsNameError = "Alias must differ from the upstream model name."
    static let displayNameError = "Display names must be one line, up to \(GatewayModelRulesOptions.maxDisplayNameBytes) characters."
    static let aliasCapError = "You can add up to \(GatewayModelRulesOptions.maxAliases) aliases."
    static let exclusionPatternError = "Enter a model ID or glob pattern without spaces."
    static let exclusionCapError = "You can exclude up to \(GatewayModelRulesOptions.maxExcludedModels) models."
    static let emptySummary = "No rules"

    static func title(_ channel: GatewayOAuthChannel) -> String {
        switch channel {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .vertex: "Vertex AI"
        case .aistudio: "AI Studio"
        case .kimi: "Kimi"
        case .kimiAI: "Kimi.ai"
        case .xai: "xAI"
        case .meta: "Meta"
        case .copilot: "GitHub Copilot"
        case .devin: "Devin"
        }
    }

    static func aliasDuplicateError(_ alias: String, channel: GatewayOAuthChannel) -> String {
        "Alias \(alias) is already used for \(title(channel))."
    }

    static func exclusionDuplicateError(_ pattern: String, channel: GatewayOAuthChannel) -> String {
        "\(pattern) is already excluded for \(title(channel))."
    }

    static func validateAlias(
        channel: GatewayOAuthChannel,
        name rawName: String,
        alias rawAlias: String,
        displayName rawDisplayName: String,
        fork: Bool,
        forceMapping: Bool,
        existing: [GatewayModelAliasRule]
    ) -> GatewayInputValidation<GatewayModelAliasRule> {
        guard let name = GatewayModelRulesOptions.sanitizeModelToken(rawName, allowWildcard: false) else {
            return .invalid(aliasNameError)
        }
        guard let alias = GatewayModelRulesOptions.sanitizeModelToken(rawAlias, allowWildcard: false) else {
            return .invalid(aliasAliasError)
        }
        guard name != alias else { return .invalid(aliasSameAsNameError) }
        let trimmedDisplayName = rawDisplayName.trimmingCharacters(in: .whitespaces)
        var displayName: String?
        if !trimmedDisplayName.isEmpty {
            guard let clean = GatewayModelRulesOptions.sanitizeDisplayName(rawDisplayName) else {
                return .invalid(displayNameError)
            }
            displayName = clean
        }
        let duplicate = existing.contains {
            $0.channel == channel
                && $0.alias.caseInsensitiveCompare(alias) == .orderedSame
        }
        guard !duplicate else { return .invalid(aliasDuplicateError(alias, channel: channel)) }
        guard existing.count < GatewayModelRulesOptions.maxAliases else { return .invalid(aliasCapError) }
        return .valid(GatewayModelAliasRule(
            channel: channel, name: name, alias: alias, displayName: displayName,
            fork: fork, forceMapping: forceMapping
        ))
    }

    static func validateExclusion(
        channel: GatewayOAuthChannel,
        pattern rawPattern: String,
        existing: [GatewayExcludedModelRule]
    ) -> GatewayInputValidation<GatewayExcludedModelRule> {
        guard let pattern = GatewayModelRulesOptions.sanitizeModelToken(rawPattern, allowWildcard: true) else {
            return .invalid(exclusionPatternError)
        }
        let duplicate = existing.contains {
            $0.channel == channel && $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame
        }
        guard !duplicate else { return .invalid(exclusionDuplicateError(pattern, channel: channel)) }
        guard existing.count < GatewayModelRulesOptions.maxExcludedModels else { return .invalid(exclusionCapError) }
        return .valid(GatewayExcludedModelRule(channel: channel, pattern: pattern))
    }

    static func mapping(_ rule: GatewayModelAliasRule) -> String {
        "\(rule.name) → \(rule.alias)"
    }

    static func aliasAccessibilityLabel(_ rule: GatewayModelAliasRule) -> String {
        var parts = ["\(title(rule.channel)) alias \(rule.alias) for \(rule.name)"]
        if let displayName = rule.displayName { parts.append("shown as \(displayName)") }
        if rule.fork { parts.append("keeps the original model") }
        if rule.forceMapping { parts.append("forces response mapping") }
        return parts.joined(separator: ", ")
    }

    static func sortedAliases(_ rules: [GatewayModelAliasRule]) -> [GatewayModelAliasRule] {
        rules.sorted {
            let lhs = (title($0.channel), $0.name.lowercased(), $0.alias.lowercased())
            let rhs = (title($1.channel), $1.name.lowercased(), $1.alias.lowercased())
            return lhs < rhs
        }
    }

    static func sortedExclusions(_ rules: [GatewayExcludedModelRule]) -> [GatewayExcludedModelRule] {
        rules.sorted {
            (title($0.channel), $0.pattern.lowercased()) < (title($1.channel), $1.pattern.lowercased())
        }
    }

    static func countLabel(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }

    static func summary(_ rules: GatewayModelRulesOptions) -> String {
        guard !isEmpty(rules) else { return emptySummary }
        return [
            countLabel(rules.aliases.count, singular: "alias", plural: "aliases"),
            countLabel(rules.excludedModels.count, singular: "exclusion", plural: "exclusions"),
        ].joined(separator: " · ")
    }

    static func isEmpty(_ rules: GatewayModelRulesOptions) -> Bool {
        rules.aliases.isEmpty && rules.excludedModels.isEmpty
    }
}
