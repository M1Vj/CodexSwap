import CoreFoundation
import Foundation

struct AntigravityQuotaFetcher: Sendable {
    private static let discoveryURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    private static let summaryURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    private static let modelsURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!
    private static let quotaURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!
    private static let discoveryBody = Data(
        #"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.utf8
    )
    private static let familyLabels = ["Claude", "Gemini Pro", "Gemini Flash"]
    #if arch(arm64)
    private static let userAgent = "antigravity/hub/2.38.0 darwin/arm64"
    #else
    private static let userAgent = "antigravity/hub/2.38.0 darwin/amd64"
    #endif

    let http: GatewayQuotaHTTP

    func fetch(accessToken: String, projectID: String?) async -> (GatewayQuotaFetchResult, String?) {
        let project: String
        var discovered: String?
        if let projectID {
            project = projectID
        } else {
            switch await post(Self.discoveryURL, accessToken: accessToken, body: Self.discoveryBody) {
            case .body(let data):
                guard let id = Self.project(from: data) else { return (.unavailable, nil) }
                project = id
                discovered = id
            case .forbidden: return (.unavailable, nil)
            case .failure(let failure): return (failure, nil)
            }
        }
        guard let body = try? JSONEncoder().encode(["project": project]) else { return (.unavailable, discovered) }
        let result = await fetchQuota(accessToken: accessToken, body: body)
        return (result, discovered)
    }

    private func fetchQuota(accessToken: String, body: Data) async -> GatewayQuotaFetchResult {
        var summaryHadTransientFailure = false
        switch await post(Self.summaryURL, accessToken: accessToken, body: body) {
        case .body(let data):
            let buckets = Self.summaryBuckets(data)
            if !buckets.isEmpty { return .measured(buckets) }
        case .failure(.needsLogin): return .needsLogin
        case .failure(.rateLimited(let until)): return .rateLimited(until)
        case .failure(.transientFailure): summaryHadTransientFailure = true
        case .failure, .forbidden: break
        }

        switch await post(Self.modelsURL, accessToken: accessToken, body: body) {
        case .body(let data):
            let candidates = Self.modelCandidates(data)
            guard !candidates.isEmpty else { return summaryHadTransientFailure ? .transientFailure : .unavailable }
            if candidates.contains(where: { $0.remainingFraction < 1 }) {
                return .measured(Self.groupedBuckets(candidates))
            }
        case .forbidden: break
        case .failure(.unavailable) where summaryHadTransientFailure: return .transientFailure
        case .failure(let failure): return failure
        }

        // Model discovery can report default full quotas. Only the quota endpoint verifies those values.
        switch await post(Self.quotaURL, accessToken: accessToken, body: body) {
        case .body(let data):
            let buckets = Self.quotaBuckets(data)
            return buckets.isEmpty ? .unavailable : .measured(buckets)
        case .failure(.needsLogin): return .needsLogin
        case .failure(.rateLimited(let until)): return .rateLimited(until)
        case .failure(.transientFailure): return .transientFailure
        case .failure, .forbidden: return .unavailable
        }
    }

    private func post(_ url: URL, accessToken: String, body: Data) async -> GatewayQuotaHTTPResponse {
        await http.request(url: url, accessToken: accessToken, body: body, headers: ["User-Agent": Self.userAgent])
    }

    private struct Candidate {
        let label: String
        let remainingFraction: Double
        let resetAt: Date?

        var fallbackID: String { label.lowercased().replacingOccurrences(of: " ", with: "_") }
        var usedPercent: Int { Int((100 * (1 - remainingFraction)).rounded()) }

        var bucket: GatewayProviderQuotaBucket {
            return .init(
                id: fallbackID, label: label, usedPercent: usedPercent, resetAt: resetAt, scope: .modelScoped
            )
        }
    }

    private struct SummaryBucket {
        let id: String
        let reading: Candidate
        let windowSeconds: Int?
        let windowLabel: String?

        var label: String { windowLabel.map { "\(reading.label) \($0)" } ?? reading.label }

        func merging(_ other: Self) -> Self {
            let reset = [reading.resetAt, other.reading.resetAt].compactMap { $0 }.min()
            return .init(
                id: id,
                reading: Candidate(
                    label: reading.label,
                    remainingFraction: min(reading.remainingFraction, other.reading.remainingFraction),
                    resetAt: reset
                ),
                windowSeconds: windowSeconds ?? other.windowSeconds,
                windowLabel: windowLabel ?? other.windowLabel
            )
        }
    }

    private static func project(from data: Data) -> String? {
        let project = jsonObject(data)?["cloudaicompanionProject"]
        if let name = cleanLabel(project) { return name }
        guard let object = project as? [String: Any] else { return nil }
        return cleanLabel(object["id"]) ?? cleanLabel(object["projectId"])
    }

    private static func summaryBuckets(_ data: Data) -> [GatewayProviderQuotaBucket] {
        guard let root = jsonObject(data) else { return [] }
        let response = root["response"] as? [String: Any]
        let envelopes: [[String: Any]?] = [
            response, response?["summary"] as? [String: Any], root["summary"] as? [String: Any], root,
        ]
        for envelope in envelopes {
            guard let groups = envelope?["groups"] as? [[String: Any]] else { continue }
            let candidates = groups.flatMap { group in
                ((group["buckets"] as? [[String: Any]]) ?? []).compactMap { bucket in
                    summaryBucket(from: bucket, group: group)
                }
            }
            guard !candidates.isEmpty else { continue }
            let distinct = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { $0.merging($1) }).values
            let labelCounts = Dictionary(grouping: distinct, by: { $0.label.lowercased() }).mapValues(\.count)
            return distinct.sorted { lhs, rhs in
                let leftRank = familyLabels.firstIndex(of: lhs.reading.label) ?? familyLabels.count
                let rightRank = familyLabels.firstIndex(of: rhs.reading.label) ?? familyLabels.count
                if leftRank != rightRank { return leftRank < rightRank }
                let leftLabel = lhs.reading.label.lowercased()
                let rightLabel = rhs.reading.label.lowercased()
                if leftLabel != rightLabel { return leftLabel < rightLabel }
                let leftWindow = lhs.windowSeconds ?? Int.max
                let rightWindow = rhs.windowSeconds ?? Int.max
                return leftWindow == rightWindow ? lhs.id < rhs.id : leftWindow < rightWindow
            }.map { bucket in
                let label = labelCounts[bucket.label.lowercased(), default: 0] > 1
                    ? "\(bucket.label) (\(bucket.id))" : bucket.label
                return .init(
                    id: bucket.id, label: label, usedPercent: bucket.reading.usedPercent,
                    windowSeconds: bucket.windowSeconds, resetAt: bucket.reading.resetAt, scope: .modelScoped
                )
            }
        }
        return []
    }

    private static func summaryBucket(from bucket: [String: Any], group: [String: Any]) -> SummaryBucket? {
        let groupNames = names(in: group)
        let labels = names(in: bucket) + groupNames
        guard let label = labels.lazy.compactMap(familyLabel).first ?? labels.first,
              let reading = candidate(from: bucket, label: label, acceptsNestedRemaining: true) else { return nil }
        let id = cleanLabel(bucket["bucketId"]) ?? cleanLabel(bucket["id"])
        let window = cleanLabel(bucket["window"])
        let idSuffix = id?.split(separator: "-").last.map(String.init)
        let seconds = positiveSeconds(bucket["windowSeconds"]) ?? cadenceSeconds(window ?? idSuffix)
        let groupID = cleanLabel(group["groupId"]) ?? cleanLabel(group["id"])
            ?? groupNames.first?.lowercased().replacingOccurrences(of: " ", with: "_")
        let fallbackBase: String
        if let groupID, groupID != reading.fallbackID {
            fallbackBase = "\(groupID):\(reading.fallbackID)"
        } else {
            fallbackBase = reading.fallbackID
        }
        let cadenceID = seconds.map { String($0) } ?? window?.lowercased()
        let fallback = cadenceID.map { "\(fallbackBase):\($0)" } ?? fallbackBase
        return SummaryBucket(
            id: id ?? fallback, reading: reading,
            windowSeconds: seconds, windowLabel: seconds.map(cadenceLabel) ?? window
        )
    }

    private static func positiveSeconds(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let seconds = Int(exactly: number.doubleValue), seconds > 0 else { return nil }
        return seconds
    }

    private static func cadenceSeconds(_ value: String?) -> Int? {
        guard let window = value?.lowercased(), let suffix = window.last else { return nil }
        switch window {
        case "five_hour": return 18_000
        case "daily": return 86_400
        case "weekly", "seven_day": return 604_800
        default: break
        }
        let unit: Int
        switch suffix {
        case "s": unit = 1
        case "m": unit = 60
        case "h": unit = 3_600
        case "d": unit = 86_400
        case "w": unit = 604_800
        default: return nil
        }
        guard let count = Int(window.dropLast()), count > 0, count <= Int.max / unit else { return nil }
        return count * unit
    }

    private static func cadenceLabel(_ seconds: Int) -> String {
        switch seconds {
        case 604_800: return "Weekly"
        case 86_400: return "Daily"
        default:
            for (unit, suffix) in [(604_800, "w"), (86_400, "d"), (3_600, "h"), (60, "m")] where seconds % unit == 0 {
                return "\(seconds / unit)\(suffix)"
            }
            return "\(seconds)s"
        }
    }

    private static func modelCandidates(_ data: Data) -> [Candidate] {
        guard let models = jsonObject(data)?["models"] as? [String: Any] else { return [] }
        return models.compactMap { modelID, value in
            guard let label = familyLabel(modelID), let model = value as? [String: Any],
                  let quota = model["quotaInfo"] as? [String: Any] else { return nil }
            return candidate(from: quota, label: label)
        }
    }

    private static func quotaBuckets(_ data: Data) -> [GatewayProviderQuotaBucket] {
        guard let buckets = jsonObject(data)?["buckets"] as? [[String: Any]] else { return [] }
        let candidates = buckets.compactMap { bucket -> Candidate? in
            guard let modelID = cleanLabel(bucket["modelId"]), let label = familyLabel(modelID) else { return nil }
            return candidate(from: bucket, label: label)
        }
        return groupedBuckets(candidates)
    }

    private static func candidate(
        from bucket: [String: Any], label: String, acceptsNestedRemaining: Bool = false
    ) -> Candidate? {
        let remaining = acceptsNestedRemaining ? bucket["remaining"] : nil
        let nested = remaining as? [String: Any]
        let value = bucket["remainingFraction"] ?? nested?["remainingFraction"] ?? remaining
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let fraction = number.doubleValue
        guard fraction.isFinite, (0...1).contains(fraction) else { return nil }
        let reset = (bucket["resetTime"] ?? nested?["resetTime"]) as? String
        return Candidate(label: label, remainingFraction: fraction, resetAt: GatewayQuotaHTTP.parseISODate(reset))
    }

    private static func groupedBuckets(_ candidates: [Candidate]) -> [GatewayProviderQuotaBucket] {
        let byLabel = Dictionary(candidates.map { ($0.label.lowercased(), $0) }, uniquingKeysWith: { first, second in
            if first.remainingFraction != second.remainingFraction {
                return first.remainingFraction < second.remainingFraction ? first : second
            }
            let firstReset = first.resetAt ?? .distantFuture
            let secondReset = second.resetAt ?? .distantFuture
            if firstReset != secondReset { return firstReset < secondReset ? first : second }
            return first.label <= second.label ? first : second
        })
        return byLabel.values.map(\.bucket).sorted { lhs, rhs in
            let leftRank = familyLabels.firstIndex(of: lhs.label) ?? familyLabels.count
            let rightRank = familyLabels.firstIndex(of: rhs.label) ?? familyLabels.count
            return leftRank == rightRank ? lhs.label.lowercased() < rhs.label.lowercased() : leftRank < rightRank
        }
    }

    private static func names(in object: [String: Any]) -> [String] {
        let fields = ["displayName", "label", "name", "modelId"]
        return fields.compactMap { cleanLabel(object[$0]) }
            + ((object["modelIds"] as? [String]) ?? []).compactMap { cleanLabel($0) }
    }

    private static func familyLabel(_ label: String) -> String? {
        let lower = label.lowercased()
        if lower.contains("claude") { return "Claude" }
        guard lower.contains("gemini") else { return nil }
        if lower.contains("pro") { return "Gemini Pro" }
        if lower.contains("flash") { return "Gemini Flash" }
        return nil
    }

    private static func cleanLabel(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
