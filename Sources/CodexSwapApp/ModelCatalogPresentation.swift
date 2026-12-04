import Foundation
import SwapKit

enum ModelCatalogLoadState: Equatable {
    case idle
    case loading
    case loaded([GatewayModelDescriptor], updatedAt: Date)
    case failed(String)
}

struct ModelCatalogGroup: Identifiable, Equatable {
    let owner: String
    let title: String
    let models: [GatewayModelDescriptor]

    var id: String { owner }
}

enum ModelCatalogPresentation {
    static let otherOwner = "other"
    static let allProvidersTitle = "All Providers"
    static let stoppedTitle = "Gateway Not Running"
    static let stoppedMessage = "Start the embedded gateway to browse the models it serves."

    static func owner(_ model: GatewayModelDescriptor) -> String {
        let trimmed = model.ownedBy?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? otherOwner : trimmed.lowercased()
    }

    static func ownerTitle(_ owner: String) -> String {
        switch owner {
        case otherOwner: "Other"
        case "openai": "OpenAI"
        case "google": "Google"
        default: GatewayMenuPresentation.providerName(owner)
        }
    }

    static func owners(in models: [GatewayModelDescriptor]) -> [String] {
        Array(Set(models.map(owner))).sorted(by: ownerOrder)
    }

    static func matches(_ model: GatewayModelDescriptor, search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return model.id.localizedCaseInsensitiveContains(query)
            || ownerTitle(owner(model)).localizedCaseInsensitiveContains(query)
    }

    static func groups(
        _ models: [GatewayModelDescriptor],
        owner filter: String? = nil,
        search: String = ""
    ) -> [ModelCatalogGroup] {
        var seen = Set<String>()
        let unique = models.filter { seen.insert($0.id).inserted }
        let visible = unique.filter { (filter == nil || owner($0) == filter) && matches($0, search: search) }
        return Dictionary(grouping: visible, by: owner)
            .sorted { ownerOrder($0.key, $1.key) }
            .map { owner, members in
                ModelCatalogGroup(
                    owner: owner,
                    title: ownerTitle(owner),
                    models: members.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
                )
            }
    }

    static func countText(total: Int, visible: Int) -> String {
        let noun = "model\(total == 1 ? "" : "s")"
        return visible == total ? "\(total) \(noun)" : "\(visible) of \(total) \(noun)"
    }

    static func updatedText(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "Updated just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "Updated \(minutes)m ago" }
        return "Updated \(minutes / 60)h ago"
    }

    static func copyAnnouncement(_ modelID: String) -> String {
        "Copied model ID \(modelID)"
    }

    private static func ownerOrder(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == otherOwner { return false }
        if rhs == otherOwner { return true }
        return ownerTitle(lhs).localizedCaseInsensitiveCompare(ownerTitle(rhs)) == .orderedAscending
    }
}
