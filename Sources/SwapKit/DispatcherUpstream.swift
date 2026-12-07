import Darwin
import Foundation
import AsyncHTTPClient

/// Live roster of the local OpenCode dispatcher. The dispatcher needs no
/// OAuth from its callers: it manufactures its own credential and only asks for
/// x-opencode-* identity headers used purely for session affinity.
public struct DispatcherUpstream: Sendable {
    public static let defaultBaseURL = "http://127.0.0.1:58444"

    /// Redirect-disabled HTTP client for dispatcher roster fetches so `x-opencode-*`
    /// identity headers and roster payloads never follow cross-origin redirects.
    public static let noRedirectHTTPClient: HTTPClient = {
        var cfg = HTTPClient.Configuration()
        cfg.timeout = .init(connect: .seconds(15))
        cfg.httpVersion = .http1Only
        cfg.redirectConfiguration = .disallow
        return HTTPClient(eventLoopGroupProvider: .singleton, configuration: cfg)
    }()

    public let baseURL: String

    public init(baseURL: String = DispatcherUpstream.defaultBaseURL) {
        self.baseURL = baseURL
    }

    /// Identity headers the dispatcher expects on every call.
    public static func identityHeaders(sessionID: String = defaultSessionID, client: String = "codexswap") -> [String: String] {
        [
            "x-opencode-session": sessionID,
            "x-opencode-client": client,
            "x-opencode-request": UUID().uuidString,
            "x-opencode-project": client,
        ]
    }

    /// Stable per-process session affinity; the daemon's only hard requirement is the
    /// `ses_` prefix plus 26 alphanumerics.
    public static let defaultSessionID: String = {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return "ses_" + String(raw.prefix(26))
    }()

    enum RosterFetchOutcome: Sendable {
        case reachable([BridgedModel])
        case unreachable
        case cancelled
    }

    func fetchRoster(httpClient: HTTPClient) async -> RosterFetchOutcome {
        guard let base = BridgedModel.validatedBaseURL(baseURL) else { return .unreachable }
        // AsyncHTTPClient retries TCP connect refusal for up to the request timeout by default.
        // Fast-fail when a loopback dispatcher port is not listening so Codex traffic never stalls.
        if !Self.loopbackListenerAcceptsConnections(base) { return .unreachable }

        // Prefer `/zen/v1/models`, which exposes per-model reasoning effort tiers, model type,
        // context window, modalities, and pricing. Fall back to `/codex/models` only when the
        // rich endpoint is unimplemented (404/405/501) or returns an unparseable payload.
        if let zenURL = Self.zenModelsURL(from: base) {
            switch await fetchModelList(from: zenURL, httpClient: httpClient) {
            case .parsed(let models):
                return .reachable(models)
            case .fallbackEligible:
                break
            case .unreachable:
                return .unreachable
            case .cancelled:
                return .cancelled
            }
        }

        guard let codexURL = Self.codexModelsURL(from: base) else { return .unreachable }
        switch await fetchModelList(from: codexURL, httpClient: httpClient) {
        case .parsed(let models):
            return .reachable(models)
        case .fallbackEligible, .unreachable:
            return .unreachable
        case .cancelled:
            return .cancelled
        }
    }

    private enum EndpointFetchResult: Sendable {
        case parsed([BridgedModel])
        case fallbackEligible
        case unreachable
        case cancelled
    }

    private func fetchModelList(from url: URL, httpClient _: HTTPClient) async -> EndpointFetchResult {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = .GET
        for (name, value) in Self.identityHeaders() {
            request.headers.add(name: name, value: value)
        }
        // Always enforce the redirect-disabled roster client at the fetch boundary because
        // AsyncHTTPClient does not expose a client's redirectConfiguration to inspect, so an
        // arbitrary caller-supplied default HTTPClient could otherwise follow 3xx redirects
        // with x-opencode-* identity headers attached.
        do {
            try Task.checkCancellation()
            let response = try await Self.noRedirectHTTPClient.execute(request, timeout: .seconds(15))
            switch response.status.code {
            case 200:
                let body = try await response.body.collect(upTo: 8 * 1024 * 1024)
                guard let parsed = Self.parseModelsIfValid(body: Data(buffer: body), baseURL: baseURL) else {
                    return .fallbackEligible
                }
                return .parsed(parsed)
            case 404, 405, 501:
                return .fallbackEligible
            default:
                return .unreachable
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return .unreachable
        }
    }

    static func zenModelsURL(from base: URL) -> URL? {
        let trimmed = base.absoluteString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.hasSuffix("/zen/v1") {
            return URL(string: trimmed + "/models")
        }
        return URL(string: trimmed + "/zen/v1/models")
    }

    static func codexModelsURL(from base: URL) -> URL? {
        var trimmed = base.absoluteString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.hasSuffix("/zen/v1") {
            trimmed = String(trimmed.dropLast("/zen/v1".count))
        }
        return URL(string: trimmed + "/codex/models")
    }

    /// Fetches the dispatcher's truthful model roster and maps it to bridged,
    /// responses-passthrough entries. Returns an empty list on any failure so the
    /// codex lane is never degraded.
    public func models(httpClient: HTTPClient) async -> [BridgedModel] {
        switch await fetchRoster(httpClient: httpClient) {
        case .reachable(let models): return models
        case .unreachable, .cancelled: return []
        }
    }

    /// Returns `true` for non-loopback URLs (leaving reachability to `httpClient`), or
    /// performs a bounded non-blocking loopback TCP connect probe so `ECONNREFUSED` fails in <1ms.
    static func loopbackListenerAcceptsConnections(_ url: URL) -> Bool {
        guard let rawHost = url.host?.lowercased() else { return false }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isIPv6Loopback = host == "::1"
        let isIPv4Loopback = host == "127.0.0.1"
        let isLocalhost = host == "localhost"
        guard isIPv4Loopback || isIPv6Loopback || isLocalhost else { return true }
        let rawPort = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        guard (1...65_535).contains(rawPort) else { return false }
        let port = UInt16(rawPort)
        if isLocalhost {
            return probeTCPv4(address: "127.0.0.1", port: port) || probeTCPv6Loopback(port: port)
        }
        return isIPv6Loopback ? probeTCPv6Loopback(port: port) : probeTCPv4(address: host, port: port)
    }

    private static func probeTCPv4(address: String, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return false }
        return probeSocket(family: AF_INET) { fd in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func probeTCPv6Loopback(port: UInt16) -> Bool {
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback
        return probeSocket(family: AF_INET6) { fd in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    private static func probeSocket(family: Int32, connect: (Int32) -> Int32) -> Bool {
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        if connect(fd) == 0 { return true }
        let connectErrno = errno
        if connectErrno == ECONNREFUSED || connectErrno == EADDRNOTAVAIL || connectErrno == ENETUNREACH {
            return false
        }
        guard connectErrno == EINPROGRESS else { return true }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = Darwin.poll(&descriptor, 1, 100)
        guard ready > 0 else { return ready == 0 }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return true }
        return soError == 0
    }

    public static func parseModels(body: Data, baseURL: String) -> [BridgedModel] {
        parseModelsIfValid(body: body, baseURL: baseURL) ?? []
    }

    static func parseModelsIfValid(body: Data, baseURL: String) -> [BridgedModel]? {
        guard
            let object = extractModelListObject(from: body),
            let data = object["data"] as? [[String: Any]]
        else { return nil }
        let chatBase = chatCompletionsBaseURL(from: baseURL)
        let parsed: [BridgedModel] = data.compactMap { entry in
            guard let rawID = entry["id"] as? String else { return nil }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            let rawName = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawName?.isEmpty == false) ? rawName! : id
            let capabilities = parseCapabilities(from: entry)
            let upstream = parseUpstreamWire(from: entry)
            return BridgedModel(
                modelID: id,
                displayName: displayName,
                baseURL: chatBase,
                upstream: upstream,
                capabilities: capabilities
            )
        }
        // Preserve a genuinely empty `data: []` roster, but treat a non-empty `data`
        // array with zero usable model IDs as malformed so callers can fall back.
        if !data.isEmpty, parsed.isEmpty {
            return nil
        }
        return parsed
    }

    /// Parses an OpenAI-style `{"object":"list","data":[...]}` payload. If the local dispatcher
    /// replayed an interrupted upstream stream into the same HTTP response body (truncated JSON
    /// prefix immediately followed by a complete trailing JSON envelope), recovers the trailing
    /// valid list object regardless of key order or JSON formatting.
    static func extractModelListObject(from body: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           object["data"] is [[String: Any]] {
            return object
        }

        guard let range = trailingRootJSONObjectRange(in: body),
              range.lowerBound > body.startIndex else {
            return nil
        }
        let slice = body[range]
        if let object = try? JSONSerialization.jsonObject(with: slice) as? [String: Any],
           object["data"] is [[String: Any]] {
            return object
        }
        return nil
    }

    /// Scans backwards from the trailing `}` of `body` to find the matching root `{` of a
    /// complete JSON object, tracking JSON string literals and backslash escapes in O(N) time.
    static func trailingRootJSONObjectRange(in body: Data) -> Range<Data.Index>? {
        var end = body.endIndex
        while end > body.startIndex {
            let prev = body.index(before: end)
            let byte = body[prev]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                end = prev
            } else {
                break
            }
        }
        guard end > body.startIndex else { return nil }
        let lastIndex = body.index(before: end)
        guard body[lastIndex] == 0x7D else { return nil } // '}'

        var depth = 0
        var inString = false
        var idx = end
        while idx > body.startIndex {
            idx = body.index(before: idx)
            let byte = body[idx]
            if inString {
                if byte == 0x22 { // '"'
                    // Count consecutive backslashes immediately before this quote.
                    var slashCount = 0
                    var scan = idx
                    while scan > body.startIndex {
                        let before = body.index(before: scan)
                        if body[before] == 0x5C { // '\'
                            slashCount += 1
                            scan = before
                        } else {
                            break
                        }
                    }
                    if slashCount.isMultiple(of: 2) {
                        inString = false
                    }
                }
            } else {
                switch byte {
                case 0x22: // '"'
                    inString = true
                case 0x7D: // '}'
                    depth += 1
                case 0x7B: // '{'
                    depth -= 1
                    if depth == 0 {
                        return idx..<end
                    }
                    if depth < 0 {
                        return nil
                    }
                default:
                    break
                }
            }
        }
        return nil
    }

    static func parseUpstreamWire(from entry: [String: Any]) -> BridgedModel.UpstreamWire {
        let recommended = (entry["recommended_api"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if recommended == "responses" {
            return .responsesPassthrough
        }
        if (recommended == nil || recommended?.isEmpty == true),
           let apiMap = entry["api"] as? [String: Any] {
            let normalizedKeys = Set(
                apiMap.keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            )
            if normalizedKeys.contains("responses") && !normalizedKeys.contains("chat-completions") {
                return .responsesPassthrough
            }
        }
        return .chatCompletions
    }

    private static func parseCapabilities(from entry: [String: Any]) -> BridgedModelCapabilities? {
        let hasMetadata = entry["capabilities"] != nil
            || entry["type"] != nil
            || entry["cost"] != nil
            || entry["limit"] != nil
            || entry["modalities"] != nil
            || entry["api"] != nil
            || entry["recommended_api"] != nil
        guard hasMetadata else { return nil }

        let modelType: String? = (entry["type"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .flatMap { $0.isEmpty ? nil : $0 }

        var reasoningSupported: Bool?
        var supportedReasoningEfforts: [String]?
        var defaultReasoningEffort: String?
        var supportsReasoningEffortUpdates: Bool?

        if let caps = entry["capabilities"] as? [String: Any] {
            if let effortUpdates = caps["effort_updates"] as? Bool {
                supportsReasoningEffortUpdates = effortUpdates
            }
            if let reasoning = caps["reasoning"] as? [String: Any] {
                let supportedFlag = reasoning["supported"] as? Bool
                reasoningSupported = supportedFlag
                if supportedFlag == false {
                    supportedReasoningEfforts = []
                    defaultReasoningEffort = nil
                } else {
                    let rawEfforts = (reasoning["effort"] as? [String]) ?? []
                    let canonical = canonicalizeReasoningEfforts(rawEfforts)
                    supportedReasoningEfforts = canonical
                    let explicitDefault: String?
                    if let defaultObj = reasoning["default"] as? [String: Any],
                       (defaultObj["type"] as? String)?.lowercased() == "effort",
                       let value = defaultObj["value"] as? String {
                        explicitDefault = value
                    } else {
                        explicitDefault = nil
                    }
                    defaultReasoningEffort = preferredDefaultReasoningEffort(
                        from: canonical,
                        explicitDefault: explicitDefault
                    )
                }
            } else {
                reasoningSupported = false
                supportedReasoningEfforts = []
                defaultReasoningEffort = nil
            }
        }

        let contextWindow: Int? = (entry["limit"] as? [String: Any])
            .flatMap { strictPositiveInt($0["context"]) }

        let inputModalities: [String]? = ((entry["modalities"] as? [String: Any])?["input"] as? [String])
            .flatMap { normalizeCodexInputModalities($0) }

        let isFreeCost: Bool? = parseIsFreeTextCost(from: entry["cost"])
        let supportedAPIs: [String]? = parseSupportedAPIs(from: entry)

        return BridgedModelCapabilities(
            modelType: modelType,
            reasoningSupported: reasoningSupported,
            supportedReasoningEfforts: supportedReasoningEfforts,
            defaultReasoningEffort: defaultReasoningEffort,
            supportsReasoningEffortUpdates: supportsReasoningEffortUpdates,
            contextWindow: contextWindow,
            inputModalities: inputModalities,
            isFreeCost: isFreeCost,
            supportedAPIs: supportedAPIs
        )
    }

    private static func parseSupportedAPIs(from entry: [String: Any]) -> [String]? {
        if let apiMap = entry["api"] as? [String: Any] {
            let keys = Set(
                apiMap.keys
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
            if !keys.isEmpty {
                return keys.sorted()
            }
        }
        if let recommended = (entry["recommended_api"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !recommended.isEmpty {
            return [recommended]
        }
        return nil
    }

    private static func strictPositiveInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let parsed = UsageSafety.nonNegativeInteger(number),
              parsed > 0
        else { return nil }
        return parsed
    }

    private static func strictNonNegativeDouble(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let doubleVal = number.doubleValue
        guard doubleVal.isFinite, doubleVal >= 0 else { return nil }
        return doubleVal
    }

    private static func parseIsFreeTextCost(from rawCost: Any?) -> Bool? {
        guard let cost = rawCost as? [String: Any],
              let text = cost["text"] as? [String: Any]
        else { return nil }
        let input = text["input"] as? [String: Any]
        let output = text["output"] as? [String: Any]
        let cache = input?["cache"] as? [String: Any]
        let inputPrice = strictNonNegativeDouble(input?["price"])
        let outputPrice = strictNonNegativeDouble(output?["price"])
        let cacheReadPrice = strictNonNegativeDouble(cache?["read"])
        let cacheWritePrice = strictNonNegativeDouble(cache?["write"])

        // Fail closed: any known positive price excludes the model from free-only routing
        // even when another pricing field is omitted or invalid.
        for price in [inputPrice, outputPrice, cacheReadPrice, cacheWritePrice].compactMap({ $0 }) {
            if price > 0 { return false }
        }
        guard let inputPrice, let outputPrice else { return nil }
        return inputPrice == 0 && outputPrice == 0
    }

    static func normalizeCodexInputModalities(_ raw: [String]) -> [String]? {
        var hasText = false
        var hasImage = false
        for item in raw {
            let lower = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "text" || lower.hasPrefix("text/") {
                hasText = true
            } else if lower == "image" || lower.hasPrefix("image/") {
                hasImage = true
            }
        }
        var result: [String] = []
        if hasText { result.append("text") }
        if hasImage { result.append("image") }
        return result.isEmpty ? nil : result
    }

    /// Chat-Completions base for dispatcher entries. The dispatcher serves chat
    /// at `/zen/v1/chat/completions`, while `baseURL` points at the dispatcher
    /// root, so entries carry the versioned base the bridge appends to.
    /// Every dispatcher model is reachable over chat (chat-only models only
    /// over chat), so entries use the translation wire; the bridge translates
    /// Codex Responses requests with the caller's tools/prompts only.
    public static func chatCompletionsBaseURL(from baseURL: String) -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.hasSuffix("/zen/v1") { return trimmed }
        return trimmed + "/zen/v1"
    }

    /// True when an entry points at the local dispatcher, which requires the
    /// `x-opencode-*` session identity headers on every call.
    public static func isDispatcherEntry(_ entry: BridgedModel) -> Bool {
        guard let url = BridgedModel.validatedBaseURL(entry.baseURL),
              let host = url.host?.lowercased(),
              url.port == 58444
        else { return false }
        if host == "localhost" || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets[0] == "127" else { return false }
        return octets.dropFirst().allSatisfy { part in
            !part.isEmpty && part.allSatisfy(\.isNumber)
        }
    }

    /// Merges dispatcher-origin slugs into the upstream codex catalog JSON
    /// (`{"models":[...]}`). Genuine entries pass through untouched; each
    /// dispatcher slug clones a genuinely listed entry's field shape with
    /// `slug` replaced and `visibility`/`list` forced selectable, which is the
    /// shape Codex already consumes. Duplicates win for the genuine entry.
    static func isListedCatalogEntry(_ entry: [String: Any]) -> Bool {
        guard (entry["visibility"] as? String) == "list" else { return false }
        // The backend-api models schema carries `list: null` even on listed
        // entries (verified live: gpt-5.6-sol is visibility list with null
        // list); only an explicit false means unlisted.
        if let listed = entry["list"] as? Bool { return listed }
        return true
    }

    public static let dispatcherCloneMarkerKey = "codexswap_dispatcher_clone"
    public static let dispatcherCloneDescription = "Routed via local OpenCode Proxy"

    private static let nonChatModelSubstrings: [String] = [
        "embed",
        "bge-",
        "voyage-",
        "-image-",
        "-video-",
        "-audio-",
        "-transcribe",
        "nano-banana",
        "-live-",
        "-omni-",
        "-decision-",
    ]

    private static let nonChatModelSuffixes: [String] = [
        "-image",
        "-video",
        "-audio",
        "-live",
        "-omni",
        "-decision",
    ]

    /// Canonical Codex-accepted reasoning effort tokens in ascending order of reasoning depth.
    public static let canonicalCodexReasoningEfforts: [String] = [
        "none", "minimal", "low", "medium", "high", "xhigh", "max",
    ]

    private static let reasoningEffortOrderMap: [String: Int] = Dictionary(
        uniqueKeysWithValues: canonicalCodexReasoningEfforts.enumerated().map { ($1, $0) }
    )

    private static let preferredDefaultEffortOrder: [String] = [
        "high", "medium", "low", "xhigh", "max", "minimal", "none",
    ]

    public static func canonicalizeReasoningEfforts(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var filtered: [String] = []
        for item in raw {
            let normalized = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard reasoningEffortOrderMap[normalized] != nil, seen.insert(normalized).inserted else {
                continue
            }
            filtered.append(normalized)
        }
        return filtered.sorted {
            (reasoningEffortOrderMap[$0] ?? Int.max) < (reasoningEffortOrderMap[$1] ?? Int.max)
        }
    }

    public static func preferredDefaultReasoningEffort(
        from supported: [String],
        explicitDefault: String? = nil
    ) -> String? {
        let canonical = canonicalizeReasoningEfforts(supported)
        guard !canonical.isEmpty else { return nil }
        if let rawDefault = explicitDefault?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           canonical.contains(rawDefault) {
            return rawDefault
        }
        for preferred in preferredDefaultEffortOrder where canonical.contains(preferred) {
            return preferred
        }
        return canonical.first
    }

    static func defaultReasoningDescription(for effort: String) -> String {
        switch effort {
        case "none":
            return "Disable reasoning for fastest responses"
        case "minimal":
            return "Fastest responses with minimal reasoning"
        case "low":
            return "Fast responses with lighter reasoning"
        case "medium":
            return "Balances speed and reasoning depth for everyday tasks"
        case "high":
            return "Greater reasoning depth for complex problems"
        case "xhigh":
            return "Extra high reasoning depth for complex problems"
        case "max":
            return "Maximum reasoning depth for the hardest problems"
        default:
            return "Provider-native \(effort) reasoning"
        }
    }

    public static func isNonChatModelID(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if nonChatModelSubstrings.contains(where: { lower.contains($0) }) {
            return true
        }
        return nonChatModelSuffixes.contains(where: { lower.hasSuffix($0) })
    }

    public static func isNonChatModel(_ model: BridgedModel) -> Bool {
        if let type = model.capabilities?.modelType, !type.isEmpty, type != "chat" {
            return true
        }
        return isNonChatModelID(model.modelID)
    }

    public static func isFreeChatModelID(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, !isNonChatModelID(lower) else { return false }
        return lower.hasSuffix("-free") || lower == "big-pickle"
    }

    public static func isFreeChatModel(_ model: BridgedModel) -> Bool {
        guard !isNonChatModel(model) else { return false }
        if let isFree = model.capabilities?.isFreeCost {
            return isFree
        }
        return isFreeChatModelID(model.modelID)
    }

    public static func filterDispatcherModels(
        _ models: [BridgedModel],
        settings: Settings
    ) -> [BridgedModel] {
        guard settings.openCodeProxyModelsEnabled else { return [] }
        let excluded = Set(
            Settings.normalizeOpenCodeProxyExcludedModels(settings.openCodeProxyExcludedModels)
                .map { $0.lowercased() }
        )
        return models.filter { model in
            let normalizedID = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalizedID.isEmpty, !excluded.contains(normalizedID) else { return false }
            if settings.openCodeProxyFreeModelsOnly {
                return isFreeChatModel(model)
            }
            return true
        }
    }

    private static let codexAccountOnlyTemplateKeys: [String] = [
        "service_tiers",
        "additional_speed_tiers",
        "available_access_programs",
        "upgrade",
        "availability_nux",
        "multi_agent_reasoning_effort",
        "default_reasoning_level",
    ]

    public static func mergingDispatcherSlugs(
        upstreamCatalogBody: Data,
        dispatcherModels: [BridgedModel]
    ) -> Data? {
        guard
            var root = try? JSONSerialization.jsonObject(with: upstreamCatalogBody) as? [String: Any],
            var models = root["models"] as? [[String: Any]],
            !models.isEmpty
        else { return nil }
        var existing = Set(models.compactMap { $0["slug"] as? String })
        let template = models.first(where: isListedCatalogEntry) ?? models[0]
        var templateEffortDescriptions: [String: String] = [:]
        if let rawLevels = template["supported_reasoning_levels"] as? [[String: Any]] {
            for level in rawLevels {
                if let effort = level["effort"] as? String,
                   let description = level["description"] as? String,
                   !effort.isEmpty, !description.isEmpty {
                    templateEffortDescriptions[effort.lowercased()] = description
                }
            }
        }
        for entry in dispatcherModels where entry.enabled {
            guard existing.insert(entry.modelID).inserted else { continue }
            var clone = template
            for key in codexAccountOnlyTemplateKeys {
                clone.removeValue(forKey: key)
            }
            clone["slug"] = entry.modelID
            clone["display_name"] = entry.displayName.isEmpty ? entry.modelID : entry.displayName
            clone["description"] = Self.dispatcherCloneDescription
            clone[Self.dispatcherCloneMarkerKey] = true
            clone["visibility"] = "list"
            clone["list"] = true

            let canonicalEfforts = entry.capabilities?.supportedReasoningEfforts
                .map(Self.canonicalizeReasoningEfforts) ?? []
            clone["supported_reasoning_levels"] = canonicalEfforts.map { effort -> [String: Any] in
                [
                    "effort": effort,
                    "description": templateEffortDescriptions[effort] ?? Self.defaultReasoningDescription(for: effort),
                ]
            }
            if let defaultEffort = Self.preferredDefaultReasoningEffort(
                from: canonicalEfforts,
                explicitDefault: entry.capabilities?.defaultReasoningEffort
            ) {
                clone["default_reasoning_level"] = defaultEffort
            }
            // The Chat Completions bridge (`AlphaBridge`) translates Responses requests without
            // in-band `configuration_update` items or `input_image` parts, so chat-bridge clones
            // must never advertise capabilities that the translator cannot forward.
            if entry.upstream == .responsesPassthrough {
                clone["supports_reasoning_effort_updates"] = entry.capabilities?.supportsReasoningEffortUpdates ?? false
            } else {
                clone["supports_reasoning_effort_updates"] = false
            }

            // Never inherit Codex-account-only reasoning summary flags/formats from the template;
            // OpenCode Zen models do not declare Codex reasoning-summary support.
            if clone["supports_reasoning_summaries"] != nil {
                clone["supports_reasoning_summaries"] = false
            }
            if clone["default_reasoning_summary"] != nil {
                clone["default_reasoning_summary"] = "none"
            }
            clone.removeValue(forKey: "reasoning_summary_format")
            if let contextWindow = entry.capabilities?.contextWindow, contextWindow > 0 {
                clone["context_window"] = contextWindow
                clone.removeValue(forKey: "max_context_window")
            }
            if entry.upstream == .responsesPassthrough,
               let inputModalities = entry.capabilities?.inputModalities, !inputModalities.isEmpty {
                clone["input_modalities"] = inputModalities
            } else {
                clone["input_modalities"] = ["text"]
            }
            clone["supports_image_detail_original"] = false

            models.append(clone)
        }
        root["models"] = models
        return try? JSONSerialization.data(withJSONObject: root)
    }

    private static func normalizedAlphanumericLowercase(_ value: String) -> String {
        String(value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Removes dispatcher-cloned entries from a Codex `/models` catalog payload using
    /// strictly explicit or trusted provenance (zero label/description/list heuristics):
    /// 1. Explicit clone marker (`dispatcherCloneMarkerKey == true` or `dispatcherCloneDescription`), or
    /// 2. Trusted non-canonical dispatcher slug provenance (`knownDispatcherSlugs`).
    ///
    /// Unproven entries — including genuine prefixed (`family-latest`) and non-prefixed
    /// (`latest-family`) aliases sharing identical template metadata or differing `list` flags
    /// with a canonical peer — are ALWAYS preserved intact. Returns `nil` for malformed or empty
    /// payloads, returns `catalogData` untouched if zero entries were removed, and returns an empty
    /// sanitized catalog (`models: []`, preserving any other top-level JSON fields) when every entry
    /// was a clone.
    public static func strippingClonedDispatcherEntries(
        from catalogData: Data,
        knownDispatcherSlugs: Set<String> = []
    ) -> Data? {
        guard
            var root = try? JSONSerialization.jsonObject(with: catalogData) as? [String: Any],
            let models = root["models"] as? [[String: Any]],
            !models.isEmpty
        else { return nil }

        let normalizedKnownSlugs = Set(
            knownDispatcherSlugs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        let filtered = models.filter { entry in
            let isExplicitClone = (entry[dispatcherCloneMarkerKey] as? Bool) == true
                || (entry["description"] as? String) == dispatcherCloneDescription
            if isExplicitClone { return false }

            let slug = (entry["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = (entry["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let normSlug = normalizedAlphanumericLowercase(slug)
            let normDisplayName = normalizedAlphanumericLowercase(displayName)
            if !normSlug.isEmpty, normSlug == normDisplayName {
                return true
            }

            let slugLower = slug.lowercased()
            if !slugLower.isEmpty, normalizedKnownSlugs.contains(slugLower) {
                return false
            }

            return true
        }

        guard filtered.count < models.count else {
            return catalogData
        }
        root["models"] = filtered
        return try? JSONSerialization.data(withJSONObject: root)
    }
}

/// Caches the genuine codex slug set (from `codex debug models`) so dispatcher-origin
/// routing never shadows a codex model.
actor CodexCatalogSlugCache {
    typealias Loader = @Sendable () async throws -> Set<String>

    private enum LoadOutcome: Sendable {
        case loaded(Set<String>)
        case failed
        case cancelled
    }

    static let shared = CodexCatalogSlugCache()

    private let loader: Loader
    private let refreshInterval: TimeInterval
    private let maximumStaleness: TimeInterval
    private let now: @Sendable () -> Date
    private var lastSuccess: (fetchedAt: Date, slugs: Set<String>)?
    private var lastAttemptAt: Date?
    private var inFlight: Task<LoadOutcome, Never>?

    init(
        refreshInterval: TimeInterval = 60,
        maximumStaleness: TimeInterval = 600,
        now: @escaping @Sendable () -> Date = { Date() },
        loader: @escaping Loader = { try await CodexModelCatalogService().loadSlugs() }
    ) {
        self.refreshInterval = refreshInterval
        self.maximumStaleness = maximumStaleness
        self.now = now
        self.loader = loader
    }

    /// Failed loads back off for one refresh interval so a broken `codex` launch is
    /// not respawned per request, while the last good set ages out after
    /// `maximumStaleness` so slugs added by a Codex upgrade cannot stay shadowed.
    func slugs() async -> Set<String> {
        if let lastAttemptAt, now().timeIntervalSince(lastAttemptAt) < refreshInterval {
            return usableSlugs()
        }
        let task = startLoadIfNeeded()
        record(await task.value, from: task)
        return usableSlugs()
    }

    /// Non-blocking read for the `/models` endpoint. `codex debug models` may refresh
    /// its catalog through this proxy, so while a discovery runs `/models` gets no
    /// dispatcher entries; otherwise they would be recorded as genuine codex slugs.
    func peekSlugs() -> Set<String> {
        guard inFlight == nil else { return [] }
        let isDue = lastAttemptAt.map { now().timeIntervalSince($0) >= refreshInterval } ?? true
        if isDue {
            let task = startLoadIfNeeded()
            Task { record(await task.value, from: task) }
        }
        return usableSlugs()
    }

    /// The load belongs to the cache rather than to whichever request started it, so a
    /// cancelled caller cannot abort discovery for callers still waiting on it; the
    /// subprocess is bounded by its own command timeout.
    private func startLoadIfNeeded() -> Task<LoadOutcome, Never> {
        if let inFlight { return inFlight }
        let loader = self.loader
        let task = Task<LoadOutcome, Never> {
            do {
                return .loaded(try await loader())
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .failed
            }
        }
        inFlight = task
        return task
    }

    /// Joined callers can resume before the caller that started the load, so whichever
    /// resumes first records the outcome, exactly once per load.
    private func record(_ outcome: LoadOutcome, from task: Task<LoadOutcome, Never>) {
        guard inFlight == task else { return }
        inFlight = nil
        switch outcome {
        case .loaded(let slugs):
            lastSuccess = (now(), slugs)
            lastAttemptAt = now()
        case .failed:
            lastAttemptAt = now()
        case .cancelled:
            break
        }
    }

    private func usableSlugs() -> Set<String> {
        guard let lastSuccess,
              now().timeIntervalSince(lastSuccess.fetchedAt) < maximumStaleness
        else { return [] }
        return lastSuccess.slugs
    }
}

/// TTL-cached facade so each request does not refetch the dispatcher roster.
public actor DispatcherCatalogCache {
    public static let shared = DispatcherCatalogCache()

    private var cached: [BridgedModel] = []
    private var cachedReachable = false
    private var cachedAt: Date?
    private var everSeenDispatcherSlugs: Set<String> = []
    private var inFlight: Task<DispatcherUpstream.RosterFetchOutcome, Never>?
    private var inFlightWaiters: Set<UUID> = []
    private let ttlSeconds: TimeInterval
    private let upstream: DispatcherUpstream
    private let codexSlugs: CodexCatalogSlugCache

    public init(ttlSeconds: TimeInterval = 60, upstream: DispatcherUpstream = DispatcherUpstream()) {
        self.init(ttlSeconds: ttlSeconds, upstream: upstream, codexSlugs: .shared)
    }

    init(ttlSeconds: TimeInterval, upstream: DispatcherUpstream, codexSlugs: CodexCatalogSlugCache) {
        self.ttlSeconds = ttlSeconds
        self.upstream = upstream
        self.codexSlugs = codexSlugs
    }

    public func models(httpClient: HTTPClient) async -> [BridgedModel] {
        guard !Task.isCancelled else { return [] }
        if let cachedAt, Date().timeIntervalSince(cachedAt) < ttlSeconds {
            return cached
        }
        switch await fetchCoalesced(httpClient: httpClient) {
        case .reachable(let fresh): return fresh
        case .unreachable, .cancelled: return []
        }
    }

    public func invalidate() {
        cached = []
        cachedReachable = false
        cachedAt = nil
        inFlight?.cancel()
        inFlight = nil
        inFlightWaiters.removeAll()
    }

    public func knownCodexSlugs() async -> Set<String> {
        await codexSlugs.slugs()
    }

    /// Returns lowercase dispatcher model IDs observed in prior fetches (excluding any
    /// genuine Codex slugs) without issuing network requests. Fails closed (`[]`) until
    /// genuine Codex slugs are known so colliding genuine models can never be stripped.
    public func cachedKnownDispatcherSlugs() async -> Set<String> {
        guard !everSeenDispatcherSlugs.isEmpty else { return [] }
        let genuine = await codexSlugs.peekSlugs()
        guard !genuine.isEmpty else { return [] }
        let genuineLower = Set(genuine.map { $0.lowercased() })
        return everSeenDispatcherSlugs.subtracting(genuineLower)
    }

    /// Fetches trusted dispatcher slugs from the local OpenCode Proxy (fast-failing when the
    /// loopback listener is closed) excluding genuine Codex slugs, for one-time legacy catalog
    /// sanitization on gateway startup. Fails closed (`[]`) if genuine Codex slugs are unavailable.
    public func probeKnownDispatcherSlugs(
        httpClient: HTTPClient = DispatcherUpstream.noRedirectHTTPClient
    ) async -> Set<String> {
        let genuine = await codexSlugs.slugs()
        guard !genuine.isEmpty else { return [] }
        let snapshot = await liveRosterSnapshot(httpClient: httpClient, forceInvalidate: false)
        let candidateSlugs: Set<String>
        if snapshot.reachable, !snapshot.models.isEmpty {
            candidateSlugs = Set(
                snapshot.models.map { $0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
        } else {
            candidateSlugs = everSeenDispatcherSlugs
        }
        guard !candidateSlugs.isEmpty else { return [] }
        let genuineLower = Set(genuine.map { $0.lowercased() })
        return candidateSlugs.subtracting(genuineLower)
    }

    public func liveRosterSnapshot(
        httpClient: HTTPClient = DispatcherUpstream.noRedirectHTTPClient,
        forceInvalidate: Bool = false
    ) async -> (reachable: Bool, models: [BridgedModel]) {
        guard !Task.isCancelled else { return (false, []) }
        if forceInvalidate {
            invalidate()
        } else if let cachedAt,
                  Date().timeIntervalSince(cachedAt) < ttlSeconds,
                  cachedReachable,
                  !cached.isEmpty {
            return (true, cached)
        }
        // Bypass any cached empty or offline probe with a direct HTTP status-checked fetch.
        switch await upstream.fetchRoster(httpClient: httpClient) {
        case .reachable(let fresh):
            if !Task.isCancelled {
                cached = fresh
                cachedReachable = true
                cachedAt = Date()
                for model in fresh {
                    let slug = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !slug.isEmpty {
                        everSeenDispatcherSlugs.insert(slug)
                    }
                }
            }
            return (true, fresh)
        case .unreachable:
            if !Task.isCancelled {
                cached = []
                cachedReachable = false
                cachedAt = nil
            }
            return (false, [])
        case .cancelled:
            return (false, [])
        }
    }

    private func fetchCoalesced(httpClient: HTTPClient) async -> DispatcherUpstream.RosterFetchOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let waiterID = UUID()
        let task: Task<DispatcherUpstream.RosterFetchOutcome, Never>
        if let existing = inFlight {
            task = existing
        } else {
            let upstream = self.upstream
            let created = Task { await upstream.fetchRoster(httpClient: httpClient) }
            inFlight = created
            task = created
        }
        inFlightWaiters.insert(waiterID)
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, task: task) }
        }
        inFlightWaiters.remove(waiterID)
        if inFlight == task {
            inFlight = nil
            inFlightWaiters.removeAll()
            switch outcome {
            case .reachable(let fresh):
                cached = fresh
                cachedReachable = true
                cachedAt = Date()
                for model in fresh {
                    let slug = model.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !slug.isEmpty {
                        everSeenDispatcherSlugs.insert(slug)
                    }
                }
            case .unreachable:
                cached = []
                cachedReachable = false
                cachedAt = Date()
            case .cancelled:
                break
            }
        }
        return outcome
    }

    private func cancelWaiter(
        _ waiterID: UUID,
        task: Task<DispatcherUpstream.RosterFetchOutcome, Never>
    ) {
        guard inFlight == task else { return }
        inFlightWaiters.remove(waiterID)
        if inFlightWaiters.isEmpty {
            task.cancel()
        }
    }

    /// Snapshot combining merged bridged models with exact dispatcher roster provenance
    /// tied directly to each admitted dispatcher entry so disabled same-ID manual entries
    /// never suppress identity headers and alternate-port dispatchers stay covered.
    struct BridgedCatalogSnapshot: Sendable {
        let models: [BridgedModel]
        let admittedDispatcherModels: [BridgedModel]

        func isDispatcherOrigin(_ entry: BridgedModel) -> Bool {
            admittedDispatcherModels.contains(entry)
        }
    }

    func mergedBridgedCatalog(
        settings: Settings,
        httpClient: HTTPClient
    ) async -> BridgedCatalogSnapshot {
        guard settings.openCodeProxyModelsEnabled else {
            return BridgedCatalogSnapshot(
                models: settings.bridgedModels,
                admittedDispatcherModels: []
            )
        }
        let dispatcher = DispatcherUpstream.filterDispatcherModels(
            await models(httpClient: httpClient),
            settings: settings
        )
        guard !dispatcher.isEmpty else {
            return BridgedCatalogSnapshot(
                models: settings.bridgedModels,
                admittedDispatcherModels: []
            )
        }
        let codexSlugSet = await codexSlugs.slugs()
        let admittedDispatcher = codexSlugSet.isEmpty
            ? []
            : dispatcher.filter { !codexSlugSet.contains($0.modelID) }
        return BridgedCatalogSnapshot(
            models: settings.bridgedModels + admittedDispatcher,
            admittedDispatcherModels: admittedDispatcher
        )
    }

    /// Merged bridged catalog: user-declared bridged models plus the routable
    /// dispatcher roster (see `routableBridgedModels`).
    public func mergedBridgedModels(
        settings: Settings,
        httpClient: HTTPClient
    ) async -> [BridgedModel] {
        await mergedBridgedCatalog(settings: settings, httpClient: httpClient).models
    }

    /// Dispatcher entries safe to advertise in `/models`, kept identical to the
    /// routable set so Codex never lists a model the proxy would not route.
    public func routableDispatcherModels(
        settings: Settings,
        httpClient: HTTPClient
    ) async -> [BridgedModel] {
        guard settings.openCodeProxyModelsEnabled else { return [] }
        let dispatcher = DispatcherUpstream.filterDispatcherModels(
            await models(httpClient: httpClient),
            settings: settings
        )
        guard !dispatcher.isEmpty else { return [] }
        return Self.routableBridgedModels(
            declared: [],
            dispatcher: dispatcher,
            codexSlugs: await codexSlugs.peekSlugs()
        )
    }

    public func routableDispatcherModels(httpClient: HTTPClient) async -> [BridgedModel] {
        await routableDispatcherModels(settings: .default, httpClient: httpClient)
    }

    /// Codex slugs win collisions, and the dispatcher fails closed: without a known
    /// codex slug set its roster (which mirrors codex slugs such as `gpt-6.1-sol`)
    /// would hijack codex traffic away from account routing and Responses-only
    /// features like remote compaction.
    static func routableBridgedModels(
        declared: [BridgedModel],
        dispatcher: [BridgedModel],
        codexSlugs: Set<String>
    ) -> [BridgedModel] {
        guard !codexSlugs.isEmpty else { return declared }
        return declared + dispatcher.filter { !codexSlugs.contains($0.modelID) }
    }
}
