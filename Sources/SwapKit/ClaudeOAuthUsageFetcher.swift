import Foundation

struct ClaudeOAuthUsageFetcher: Sendable {
    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    let http: GatewayQuotaHTTP

    func fetch(accessToken: String) async -> GatewayQuotaFetchResult {
        switch await http.request(
            url: Self.endpoint,
            accessToken: accessToken,
            headers: ["anthropic-beta": "oauth-2025-04-20"]
        ) {
        case .body(let data):
            guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return .unavailable }
            let buckets = payload.buckets
            return buckets.isEmpty ? .unavailable : .measured(buckets)
        case .forbidden: return .unavailable
        case .failure(let failure): return failure
        }
    }

    private struct Window: Decodable {
        let utilization: Double?
        let resets_at: String?

        func bucket(
            id: String, label: String, seconds: Int?, scope: GatewayProviderQuotaScope
        ) -> GatewayProviderQuotaBucket? {
            guard let utilization, utilization.isFinite else { return nil }
            return .init(
                id: id, label: label, usedPercent: Int(min(100, max(0, utilization)).rounded()),
                windowSeconds: seconds, resetAt: GatewayQuotaHTTP.parseISODate(resets_at), scope: scope
            )
        }
    }

    private struct Limit: Decodable {
        let id: String
        let label: String?
        let name: String?
        let window_seconds: Int?
        let window: Window

        private enum CodingKeys: String, CodingKey { case id, label, name, window_seconds }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            label = try? values.decode(String.self, forKey: .label)
            name = try? values.decode(String.self, forKey: .name)
            window_seconds = try? values.decode(Int.self, forKey: .window_seconds)
            window = try Window(from: decoder)
        }
    }

    private struct Payload: Decodable {
        let buckets: [GatewayProviderQuotaBucket]

        private enum CodingKeys: String, CodingKey {
            case five_hour, seven_day, seven_day_sonnet, seven_day_opus, seven_day_oauth_apps, limits
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let definitions: [(CodingKeys, String, Int, GatewayProviderQuotaScope)] = [
                (.five_hour, "5h", 18_000, .accountWide),
                (.seven_day, "Weekly", 604_800, .accountWide),
                (.seven_day_sonnet, "Sonnet", 604_800, .modelScoped),
                (.seven_day_opus, "Opus", 604_800, .modelScoped),
                (.seven_day_oauth_apps, "Apps", 604_800, .modelScoped),
            ]
            var buckets = definitions.compactMap { key, label, seconds, scope in
                (try? values.decode(Window.self, forKey: key))?.bucket(
                    id: key.rawValue, label: label, seconds: seconds, scope: scope
                )
            }
            var seen: Set<String> = ["five_hour", "seven_day"]
            seen.formUnion(buckets.map(\.id))
            if var limits = try? values.nestedUnkeyedContainer(forKey: .limits) {
                while !limits.isAtEnd {
                    let item = try limits.superDecoder()
                    guard let limit = try? Limit(from: item) else { continue }
                    let id = limit.id.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = (limit.label ?? limit.name ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !id.isEmpty, let bucket = limit.window.bucket(
                        id: id, label: label.isEmpty ? id : label, seconds: limit.window_seconds, scope: .modelScoped
                    ), seen.insert(id).inserted else { continue }
                    buckets.append(bucket)
                }
            }
            self.buckets = buckets
        }
    }
}
