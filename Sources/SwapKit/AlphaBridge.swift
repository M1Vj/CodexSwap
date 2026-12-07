import Foundation
import NIOCore
import NIOHTTP1
import AsyncHTTPClient

// MARK: - Alpha bridge (free-model lane)
//
// Some gateway-hosted free models (currently `x-preview-f-free`) only speak the
// Chat Completions wire, while Codex only speaks the Responses API. This bridge
// translates between them so such models can be served directly from the local
// proxy without consuming any CodexSwap account quota: requests for routed
// models never touch account selection, tokens, or rotation.

enum AlphaBridge {
    static let maxBodyBytes = 8 * 1024 * 1024

    enum BridgedModelResolution: Equatable {
        case none
        case matched(BridgedModel)
        case ambiguous(modelID: String)
        case payloadTooLarge(modelID: String, limit: Int)
    }

    enum DecodedRequestBody: Equatable {
        case decoded(Data)
        case invalidEncoding(String)
        case payloadTooLarge(limit: Int)
        case skippedUnavailableCodec
    }

    /// Decodes a request body according to its `Content-Encoding` header(s), distinguishing
    /// valid identity/zstd payloads from corrupt, mislabeled, unsupported, or oversized input.
    static func decodeRequestBody(
        _ data: Data,
        contentEncodings: [String],
        maxDecompressedBytes: Int = AlphaBridge.maxBodyBytes,
        decompressZstd: (Data, Int) -> ZstdRuntime.DecompressResult = ZstdRuntime.decompressResult
    ) -> DecodedRequestBody {
        let normalized = contentEncodings
            .flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        if normalized.isEmpty || normalized == ["identity"] {
            return .decoded(data)
        }
        if normalized == ["zstd"] || normalized == ["zstandard"] {
            guard ZstdRuntime.hasValidMagic(data) else {
                return .invalidEncoding("Invalid zstd-encoded request body")
            }
            switch decompressZstd(data, maxDecompressedBytes) {
            case .decompressed(let inflated):
                return .decoded(inflated)
            case .tooLarge:
                return .payloadTooLarge(limit: maxDecompressedBytes)
            case .invalidFrame:
                return .invalidEncoding("Invalid zstd-encoded request body")
            case .runtimeUnavailable:
                return .skippedUnavailableCodec
            }
        }
        return .invalidEncoding("Unsupported Content-Encoding header")
    }

    /// Decodes a request body per its Content-Encoding so the model ID can be read.
    /// Codex compresses large Responses bodies with zstd; Chat Completions gateways
    /// receive plain JSON from this lane. Returns nil when decoding fails.
    static func decodedRequestBody(
        _ data: Data,
        contentEncoding: String?,
        maxDecompressedBytes: Int = AlphaBridge.maxBodyBytes
    ) -> Data? {
        let encodings = contentEncoding.map { [$0] } ?? []
        switch decodeRequestBody(data, contentEncodings: encodings, maxDecompressedBytes: maxDecompressedBytes) {
        case .decoded(let decoded):
            return decoded
        case .invalidEncoding, .payloadTooLarge, .skippedUnavailableCodec:
            return nil
        }
    }

    /// Returns the enabled bridged-model entry matching `body`, if any.
    static func matchedEntry(
        in rawBody: Data,
        contentEncoding: String? = nil,
        catalog: [BridgedModel]
    ) -> BridgedModel? {
        guard case let .matched(entry) = resolveEntry(
            in: rawBody,
            contentEncoding: contentEncoding,
            catalog: catalog
        ) else { return nil }
        return entry
    }

    static func resolveEntry(
        in rawBody: Data,
        contentEncoding: String? = nil,
        catalog: [BridgedModel]
    ) -> BridgedModelResolution {
        guard let body = decodedRequestBody(rawBody, contentEncoding: contentEncoding) else { return .none }
        return resolveEntry(inDecodedBody: body, catalog: catalog)
    }

    static func resolveEntry(
        inDecodedBody body: Data,
        catalog: [BridgedModel],
        maxBridgedBodyBytes: Int = AlphaBridge.maxBodyBytes
    ) -> BridgedModelResolution {
        guard body.count >= 2,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let requested = object["model"] as? String,
              !requested.isEmpty else { return .none }

        let matches = catalog.filter { $0.enabled && $0.modelID == requested }
        switch matches.count {
        case 0:
            return .none
        case 1:
            if body.count > maxBridgedBodyBytes {
                return .payloadTooLarge(modelID: sanitizedModelID(requested), limit: maxBridgedBodyBytes)
            }
            return .matched(matches[0])
        default:
            return .ambiguous(modelID: sanitizedModelID(requested))
        }
    }

    private static func sanitizedModelID(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter { scalar in
            scalar.value == 45 || scalar.value == 46 || scalar.value == 95
                || (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
        }
        let value = String(String.UnicodeScalarView(allowed).prefix(64))
        return value.isEmpty ? "redacted" : value
    }

    /// Convenience for tests and tooling: is this body a request for an enabled entry?
    static func routedModel(in body: Data, catalog: [BridgedModel], contentEncoding: String? = nil) -> String? {
        matchedEntry(in: body, contentEncoding: contentEncoding, catalog: catalog)?.modelID
    }

    // MARK: Request translation

    enum ResolvedReasoningEffort: Equatable {
        case send(String)
        case omit
        case invalid
    }

    private static let reasoningEffortRank: [String: Int] = [
        "none": 0,
        "minimal": 1,
        "low": 2,
        "medium": 3,
        "high": 4,
        "xhigh": 5,
        "max": 6,
    ]

    /// Maps a Responses reasoning effort onto the effort vocabulary the legacy free
    /// gateway advertises (`low`, `high`, `max`).
    static func validatedEffort(_ raw: String?) -> String? {
        switch (raw ?? "").lowercased() {
        case "low", "minimal": return "low"
        case "high", "medium": return "high"
        case "max", "xhigh", "maximal", "ultra": return "max"
        case "": return "high"
        default: return nil
        }
    }

    /// Resolves a Responses reasoning effort against per-model upstream capabilities when
    /// available: preserves exact supported values (`none`, `minimal`, `low`, `medium`,
    /// `high`, `xhigh`, `max`), omits `reasoning_effort` for models with no selectable effort
    /// tiers, clamps stale/cross-model effort requests to the nearest supported tier, and
    /// fails closed on unrecognized effort strings.
    static func resolveReasoningEffort(
        _ raw: String?,
        capabilities: BridgedModelCapabilities?
    ) -> ResolvedReasoningEffort {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isOmitted = (trimmed == nil || trimmed!.isEmpty)

        let normalizedInput: String?
        if isOmitted {
            normalizedInput = nil
        } else {
            switch trimmed! {
            case "none", "minimal", "low", "medium", "high", "xhigh", "max":
                normalizedInput = trimmed!
            case "maximal", "ultra":
                normalizedInput = "max"
            default:
                return .invalid
            }
        }

        guard let rawSupported = capabilities?.supportedReasoningEfforts else {
            if normalizedInput == "none" {
                return .omit
            }
            guard let legacy = validatedEffort(raw) else { return .invalid }
            return .send(legacy)
        }

        let supported = DispatcherUpstream.canonicalizeReasoningEfforts(rawSupported)
        guard !supported.isEmpty else {
            return .omit
        }

        guard let requested = normalizedInput else {
            if let defaultEffort = DispatcherUpstream.preferredDefaultReasoningEffort(
                from: supported,
                explicitDefault: capabilities?.defaultReasoningEffort
            ) {
                return .send(defaultEffort)
            }
            return .omit
        }

        if supported.contains(requested) {
            return .send(requested)
        }

        guard let requestedRank = reasoningEffortRank[requested] else {
            return .invalid
        }
        // When the caller requested active reasoning (anything above "none"), avoid clamping
        // down to "none" if the model has any active reasoning effort tier available.
        let candidates: [String]
        if requested != "none" {
            let nonNone = supported.filter { $0 != "none" }
            candidates = nonNone.isEmpty ? supported : nonNone
        } else {
            candidates = supported
        }

        var best = candidates[0]
        var bestDistance = abs((reasoningEffortRank[best] ?? 0) - requestedRank)
        var bestRank = reasoningEffortRank[best] ?? 0
        for candidate in candidates.dropFirst() {
            let rank = reasoningEffortRank[candidate] ?? 0
            let distance = abs(rank - requestedRank)
            // Tie-break upward so e.g. `medium` between `low` and `high` selects `high`.
            if distance < bestDistance || (distance == bestDistance && rank > bestRank) {
                best = candidate
                bestDistance = distance
                bestRank = rank
            }
        }
        return .send(best)
    }

    static func chatRole(forResponsesRole role: String) -> String {
        switch role.lowercased() {
        case "developer", "system": return "system"
        case "assistant": return "assistant"
        default: return "user"
        }
    }

    /// Flattens one Responses `content` parts array into plain text.
    static func joinedText(ofContentParts parts: [[String: Any]]) -> String {
        parts.compactMap { part -> String? in
            if let text = part["text"] as? String, !text.isEmpty { return text }
            if let refusal = part["refusal"] as? String, !refusal.isEmpty { return refusal }
            return nil
        }
        .joined(separator: "\n")
    }

    /// Builds the Chat Completions JSON payload for a Responses request body.
    /// Returns nil when the body cannot be interpreted as a Responses request.
    static func chatPayload(
        fromResponsesData data: Data,
        model: String,
        capabilities: BridgedModelCapabilities? = nil
    ) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var messages: [[String: Any]] = []
        // Consecutive Responses `function_call` items merge into ONE assistant
        // message carrying multiple tool_calls; many Chat backends reject stacked
        // assistant messages. Tool outputs always immediately follow their calls.
        var pendingToolCalls: [[String: Any]] = []

        func flushPendingToolCalls() {
            guard !pendingToolCalls.isEmpty else { return }
            messages.append(["role": "assistant", "content": NSNull(), "tool_calls": pendingToolCalls])
            pendingToolCalls.removeAll(keepingCapacity: true)
        }

        if let instructions = root["instructions"] as? String, !instructions.isEmpty {
            messages.append(["role": "system", "content": instructions])
        }

        switch root["input"] {
        case let text as String:
            if !text.isEmpty { messages.append(["role": "user", "content": text]) }
        case let items as [[String: Any]]:
            for item in items {
                let type = item["type"] as? String ?? "message"
                switch type {
                case "message":
                    flushPendingToolCalls()
                    let role = chatRole(forResponsesRole: item["role"] as? String ?? "user")
                    let content: String
                    if let text = item["content"] as? String {
                        content = text
                    } else if let parts = item["content"] as? [[String: Any]] {
                        content = joinedText(ofContentParts: parts)
                    } else {
                        content = ""
                    }
                    messages.append(["role": role, "content": content])
                case "agent_message":
                    flushPendingToolCalls()
                    let content: String
                    if let text = item["content"] as? String {
                        content = text
                    } else if let parts = item["content"] as? [[String: Any]] {
                        content = joinedText(ofContentParts: parts)
                    } else {
                        content = ""
                    }
                    if !content.isEmpty {
                        messages.append(["role": "user", "content": content])
                    }
                case "function_call":
                    let callID = item["call_id"] as? String ?? item["id"] as? String ?? "call_\(UUID().uuidString)"
                    pendingToolCalls.append([
                        "id": callID,
                        "type": "function",
                        "function": [
                            "name": item["name"] as? String ?? "",
                            "arguments": item["arguments"] as? String ?? "",
                        ],
                    ])
                case "function_call_output", "custom_tool_call_output":
                    flushPendingToolCalls()
                    let output: Any
                    if let text = item["output"] as? String {
                        output = text
                    } else if let structured = item["output"] {
                        let encoded = (try? JSONSerialization.data(withJSONObject: structured)) ?? Data()
                        output = String(data: encoded, encoding: .utf8) ?? ""
                    } else {
                        output = ""
                    }
                    messages.append([
                        "role": "tool",
                        "tool_call_id": item["call_id"] as? String ?? "",
                        "content": output,
                    ])
                default:
                    // Reasoning and other item types have no Chat Completions equivalent.
                    flushPendingToolCalls()
                    continue
                }
            }
            flushPendingToolCalls()
        default:
            break
        }

        var payload: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": (root["stream"] as? Bool) ?? false,
        ]
        let rawEffort: String?
        if let rawReasoning = root["reasoning"], !(rawReasoning is NSNull) {
            guard let reasoning = rawReasoning as? [String: Any] else { return nil }
            if let rawValue = reasoning["effort"], !(rawValue is NSNull) {
                guard let effort = rawValue as? String else { return nil }
                rawEffort = effort
            } else {
                rawEffort = nil
            }
        } else {
            rawEffort = nil
        }
        switch resolveReasoningEffort(rawEffort, capabilities: capabilities) {
        case .send(let effort):
            payload["reasoning_effort"] = effort
        case .omit:
            break
        case .invalid:
            return nil
        }

        if let responseTools = root["tools"] as? [[String: Any]] {
            var customToolNames: [String] = []
            var toolNamespaces: [String: String] = [:]
            var toolOriginalNames: [String: String] = [:]
            var seenToolNames = Set<String>()

            // Duplicate tool names occur routinely: the Codex CLI ships both
            // flat function tools and namespace tools whose inner functions
            // share names (e.g. a flat wait_agent plus collab/wait_agent).
            // Flat tools keep their bare names; colliding namespace inners are
            // deterministically qualified as `<namespace>__<name>` (numeric
            // suffix on further collision) so every tool stays callable and
            // the request never fails.
            func uniqueToolName(_ desired: String, namespace: String? = nil) -> String {
                if !seenToolNames.contains(desired) {
                    seenToolNames.insert(desired)
                    if let namespace, !namespace.isEmpty {
                        toolNamespaces[desired] = namespace
                    }
                    return desired
                }
                if let namespace, !namespace.isEmpty {
                    let qualified = "\(namespace)__\(desired)"
                    if !seenToolNames.contains(qualified) {
                        seenToolNames.insert(qualified)
                        toolNamespaces[qualified] = namespace
                        toolOriginalNames[qualified] = desired
                        return qualified
                    }
                    var suffix = 2
                    while seenToolNames.contains("\(qualified)__\(suffix)") { suffix += 1 }
                    let suffixed = "\(qualified)__\(suffix)"
                    seenToolNames.insert(suffixed)
                    toolNamespaces[suffixed] = namespace
                    toolOriginalNames[suffixed] = desired
                    return suffixed
                }
                var suffix = 2
                while seenToolNames.contains("\(desired)__\(suffix)") { suffix += 1 }
                let suffixed = "\(desired)__\(suffix)"
                seenToolNames.insert(suffixed)
                return suffixed
            }

            let mapped: [[String: Any]] = {
                // Collect every emitted tool definition in input order, then
                // assign Chat-side names flat-first: ordinary function/custom
                // tools keep their bare names even when a namespace tool listed
                // earlier shares the name; the colliding namespace inner takes
                // `<namespace>__<name>`. Emission stays in input order.
                struct PendingTool {
                    let seq: Int
                    let kind: String
                    let source: [String: Any]
                    let namespace: String?
                }
                var pending: [PendingTool] = []
                for tool in responseTools {
                    switch tool["type"] as? String {
                    case "function", "custom", "freeform":
                        guard let name = tool["name"] as? String, !name.isEmpty else { continue }
                        pending.append(PendingTool(seq: pending.count, kind: tool["type"] as? String ?? "function", source: tool, namespace: nil))
                    case "namespace":
                        let nsName = (tool["name"] as? String) ?? ""
                        guard let inner = tool["tools"] as? [[String: Any]] else { continue }
                        for f in inner {
                            guard (f["name"] as? String)?.isEmpty == false else { continue }
                            pending.append(PendingTool(seq: pending.count, kind: "namespaced", source: f, namespace: nsName))
                        }
                    default:
                        // Hosted tools (web_search etc.) have no Chat equivalent here.
                        continue
                    }
                }
                var chatNames = [Int: String]()
                for entry in pending where entry.namespace == nil {
                    let name = entry.source["name"] as? String ?? ""
                    chatNames[entry.seq] = uniqueToolName(name)
                }
                for entry in pending where entry.namespace != nil {
                    let name = entry.source["name"] as? String ?? ""
                    chatNames[entry.seq] = uniqueToolName(name, namespace: entry.namespace)
                }
                return pending.sorted(by: { $0.seq < $1.seq }).compactMap { entry -> [String: Any]? in
                    guard let chatName = chatNames[entry.seq] else { return nil }
                    switch entry.kind {
                    case "custom", "freeform":
                        // Codex freeform tools (e.g. apply_patch) carry raw-text calls;
                        // adapt to a single-string-argument function so Chat backends
                        // can drive them.
                        customToolNames.append(chatName)
                        var function: [String: Any] = [
                            "name": chatName,
                            "parameters": [
                                "type": "object",
                                "properties": ["input": ["type": "string"]],
                                "required": ["input"],
                            ],
                        ]
                        if let description = entry.source["description"] as? String { function["description"] = description }
                        if let format = entry.source["format"] { function["x-freeform-format"] = format }
                        return ["type": "function", "function": function]
                    case "namespaced":
                        // Multi-agent v2 ships collaboration tools inside a namespace;
                        // flatten the inner function defs so the model can call them
                        // directly (spawn_agent / wait_agent / send_input / ...).
                        let nsName = entry.namespace ?? ""
                        var function: [String: Any] = ["name": chatName]
                        if let description = entry.source["description"] as? String {
                            function["description"] = "[\(nsName)] \(description)"
                        }
                        if let parameters = entry.source["parameters"] { function["parameters"] = parameters }
                        return ["type": "function", "function": function]
                    default:
                        var function: [String: Any] = ["name": chatName]
                        if let description = entry.source["description"] as? String { function["description"] = description }
                        if let parameters = entry.source["parameters"] { function["parameters"] = parameters }
                        return ["type": "function", "function": function]
                    }
                }
            }()
            if !mapped.isEmpty {
                payload["tools"] = mapped
                payload["x_custom_tool_names"] = customToolNames
                if !toolNamespaces.isEmpty {
                    payload["x_tool_namespaces"] = toolNamespaces
                }
                if !toolOriginalNames.isEmpty {
                    payload["x_tool_original_names"] = toolOriginalNames
                }
            }
        }
        switch root["tool_choice"] {
        case let name as String:
            payload["tool_choice"] = name
        case let choice as [String: Any]:
            if choice["type"] as? String == "function", let name = choice["name"] as? String {
                payload["tool_choice"] = ["type": "function", "function": ["name": name]]
            } else if choice["type"] as? String == "function", let function = choice["function"] as? [String: Any],
                      let name = function["name"] as? String {
                payload["tool_choice"] = ["type": "function", "function": ["name": name]]
            }
        default:
            break
        }
        if let parallel = root["parallel_tool_calls"] as? Bool {
            payload["parallel_tool_calls"] = parallel
        }
        // Responses max_output_tokens maps to the Chat budget; pad for reasoning
        // tokens, which consume the same completion budget on thinking models.
        if let maxOut = root["max_output_tokens"] as? Int, maxOut > 0 {
            payload["max_tokens"] = min(UsageSafety.saturatingAdd(maxOut, 16_384), 131_072)
        }
        return payload
    }

    // MARK: Response-object helpers

    static func responseObject(
        id: String,
        createdAt: Int,
        model: String,
        status: String,
        output: [[String: Any]],
        usage: [String: Any]? = nil,
        error: [String: Any]? = nil,
        incompleteDetails: [String: Any]? = nil
    ) -> [String: Any] {
        var response: [String: Any] = [
            "id": id,
            "object": "response",
            "created_at": createdAt,
            "status": status,
            "model": model,
            "output": output,
        ]
        if let usage { response["usage"] = usage }
        if let error { response["error"] = error }
        if let incompleteDetails { response["incomplete_details"] = incompleteDetails }
        return response
    }

    static func usageDict(fromChatUsage usage: [String: Any]) -> [String: Any] {
        func intField(_ name: String) -> Int {
            UsageSafety.nonNegativeInteger(usage[name]) ?? 0
        }
        func integralField(_ value: Any?) -> Int {
            UsageSafety.nonNegativeInteger(value) ?? 0
        }
        let promptDetails = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
        let cached = promptDetails["cached_tokens"]
            ?? usage["cached_input_tokens"]
            ?? usage["cache_read_tokens"]
        let cacheWrite = promptDetails["cache_write_tokens"]
            ?? usage["cache_write_input_tokens"]
            ?? usage["cache_write_tokens"]
            ?? usage["cache_creation_input_tokens"]
            ?? usage["cache_creation_tokens"]
        let cachedValue = UsageSafety.nonNegativeInteger(cached)
        let cacheWriteValue = UsageSafety.nonNegativeInteger(cacheWrite)
        let reasoning = (usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"]
        var inputDetails: [String: Any] = [:]
        if let cachedValue {
            inputDetails["cached_tokens"] = cachedValue
        }
        if let cacheWriteValue {
            inputDetails["cache_write_tokens"] = cacheWriteValue
        }
        var outputDetails: [String: Any] = [:]
        outputDetails["reasoning_tokens"] = integralField(reasoning)
        let input = intField("prompt_tokens")
        let outputTokens = intField("completion_tokens")
        let cachedSubset = min(max(0, inputDetails["cached_tokens"] as? Int ?? 0), max(0, input))
        let cacheWriteSubset = min(
            max(0, inputDetails["cache_write_tokens"] as? Int ?? 0),
            max(0, input) - cachedSubset
        )
        if cachedValue != nil { inputDetails["cached_tokens"] = cachedSubset }
        if cacheWriteValue != nil { inputDetails["cache_write_tokens"] = cacheWriteSubset }
        var dict: [String: Any] = [
            "input_tokens": input,
            "output_tokens": outputTokens,
            "output_tokens_details": outputDetails,
            "total_tokens": intField("total_tokens") == 0
                ? UsageSafety.saturatingAdd(input, outputTokens)
                : intField("total_tokens"),
        ]
        if !inputDetails.isEmpty { dict["input_tokens_details"] = inputDetails }
        if cacheWriteValue != nil { dict["cache_write_tokens"] = cacheWriteSubset }
        _ = dict.keys.contains("total_tokens")
        return dict
    }

    static func usageSample(model: String, fromChatUsage usage: [String: Any]) -> ProxyUsageSample {
        func intField(_ name: String) -> Int {
            UsageSafety.nonNegativeInteger(usage[name]) ?? 0
        }
        func integralField(_ value: Any?) -> Int {
            UsageSafety.nonNegativeInteger(value) ?? 0
        }
        let promptDetails = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
        let cached = promptDetails["cached_tokens"]
            ?? usage["cached_input_tokens"]
            ?? usage["cache_read_tokens"]
        let cacheWrite = promptDetails["cache_write_tokens"]
            ?? usage["cache_write_input_tokens"]
            ?? usage["cache_write_tokens"]
            ?? usage["cache_creation_input_tokens"]
            ?? usage["cache_creation_tokens"]
        let cachedValue = UsageSafety.nonNegativeInteger(cached)
        let cacheWriteValue = UsageSafety.nonNegativeInteger(cacheWrite)
        let cachedInt = cachedValue ?? 0
        let cacheWriteInt = cacheWriteValue ?? 0
        let input = intField("prompt_tokens")
        let cachedSubset = min(max(0, cachedInt), max(0, input))
        let cacheWriteSubset = min(max(0, cacheWriteInt), max(0, input) - cachedSubset)
        return ProxyUsageSample(
            model: model,
            inputTokens: max(0, input),
            cachedInputTokens: cachedSubset,
            cacheWriteInputTokens: cacheWriteSubset,
            outputTokens: intField("completion_tokens"),
            cachedInputPresence: cachedValue == nil ? .absent : .present,
            cacheWriteInputPresence: cacheWriteValue == nil ? .absent : .present
        )
    }
}

// MARK: - Streaming translation

/// Incremental translator that consumes Chat Completions SSE lines and emits the
/// Responses-API event sequence Codex expects: created, per-item added/delta/done,
/// then completed (or failed). Text is forwarded incrementally; function-call
/// arguments accumulate per upstream tool-call index.
struct AlphaSSETranslator {
    struct EmittedItem {
        let index: Int
        let json: [String: Any]
    }

    private(set) var responseID: String
    private let model: String
    private let toolNamespaces: [String: String]
    /// Maps a renamed Chat tool name back to its original Responses tool name.
    /// Populated only when a collision forced a rename; empty otherwise.
    private let toolOriginalNames: [String: String]
    let createdAt: Int
    private var createdEmitted = false
    private var messageStarted = false
    private var messageText = ""
    private var messageItemID: String
    private var toolCalls: [Int: (callID: String, itemID: String, name: String, arguments: String)] = [:]
    private var toolOrder: [Int] = []
    private(set) var pendingEvents: [Data] = []
    private(set) var finished = false
    private(set) var failed = false
    private(set) var failureCode: String?
    private(set) var failureMessage: String?
    private(set) var emittedVisibleOutput = false
    private var usageDict: [String: Any]?
    private var sawFinishReason: String?

    var usage: [String: Any]? { usageDict }
    var hasTerminalFinishReason: Bool { sawFinishReason != nil }

    var terminalStatus: String {
        switch sawFinishReason {
        case "length", "content_filter":
            return "incomplete"
        default:
            return "completed"
        }
    }

    var terminalEventType: String {
        terminalStatus == "incomplete" ? "response.incomplete" : "response.completed"
    }

    var incompleteDetails: [String: Any]? {
        switch sawFinishReason {
        case "length":
            return ["reason": "max_output_tokens"]
        case "content_filter":
            return ["reason": "content_filter"]
        default:
            return nil
        }
    }

    /// Drains every pending event (test + error-path convenience).
    mutating func drainAll() -> Data {
        drain()
    }

    /// Completed output items for building a full Responses object (non-streaming path).
    func orderedOutputItemsPublic() -> [[String: Any]] {
        let copy = self
        return copy.orderedOutputItems()
    }

    let customTools: Set<String>

    init(
        model: String,
        customTools: Set<String> = [],
        toolNamespaces: [String: String] = [:],
        toolOriginalNames: [String: String] = [:]
    ) {
        self.model = model
        self.customTools = customTools
        self.toolNamespaces = toolNamespaces
        self.toolOriginalNames = toolOriginalNames
        responseID = "resp_\(UUID().uuidString)"
        messageItemID = "msg_\(UUID().uuidString)"
        createdAt = Int(Date().timeIntervalSince1970)
    }

    mutating func process(_ raw: [UInt8]) {
        guard !finished else { return }
        var line = raw
        if line.count > 5, line[0] == UInt8(ascii: "d"), line[1] == UInt8(ascii: "a"),
           line[2] == UInt8(ascii: "t"), line[3] == UInt8(ascii: "a") {
            var start = 4
            if start < line.count, line[start] == UInt8(ascii: ":") { start += 1 }
            while start < line.count, line[start] == UInt8(ascii: " ") || line[start] == UInt8(ascii: "\t") { start += 1 }
            line = Array(line[start...])
        }
        let trimmed = line.filter { $0 != UInt8(ascii: "\r") }
        guard let text = String(bytes: trimmed, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        if text == "[DONE]" {
            finish()
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        if let errorValue = object["error"], !(errorValue is NSNull) {
            fail(errorObject: errorValue as? [String: Any])
            return
        }
        emitCreatedIfNeeded()
        if let usage = object["usage"] as? [String: Any] {
            usageDict = usage
        }
        guard let choices = object["choices"] as? [[String: Any]], let choice = choices.first else { return }
        let delta = choice["delta"] as? [String: Any] ?? [:]

        if let content = delta["content"] as? String, !content.isEmpty {
            startMessageIfNeeded()
            messageText += content
            emittedVisibleOutput = true
            appendEvent(type: "response.output_text.delta", payload: [
                "item_id": messageItemID,
                "output_index": 0,
                "content_index": 0,
                "delta": content,
            ])
        }

        if let calls = delta["tool_calls"] as? [[String: Any]] {
            for call in calls {
                let index = UsageSafety.nonNegativeInteger(call["index"]) ?? 0
                var entry = toolCalls[index] ?? {
                    toolOrder.append(index)
                    let callID = (call["id"] as? String) ?? "call_\(UUID().uuidString)"
                    let itemID = "fc_\(UUID().uuidString)"
                    let name = ((call["function"] as? [String: Any])?["name"] as? String) ?? ""
                    return (callID: callID, itemID: itemID, name: name, arguments: "")
                }()
                if let function = call["function"] as? [String: Any] {
                    // Gateways differ: some stream incremental fragments, others resend
                    // cumulative snapshots of name/arguments on every chunk. Blind
                    // concatenation corrupts cumulative streams (e.g. doubled tool
                    // names), so merge by prefix relationship and emit only new bytes.
                    if let name = function["name"] as? String, !name.isEmpty {
                        if entry.name.isEmpty || name.hasPrefix(entry.name) {
                            entry.name = name
                        } else if !entry.name.hasPrefix(name) {
                            entry.name += name
                        }
                    }
                    if let arguments = function["arguments"] as? String, !arguments.isEmpty {
                        var freshFragment = arguments
                        if !entry.arguments.isEmpty {
                            if arguments.hasPrefix(entry.arguments) {
                                freshFragment = String(arguments.dropFirst(entry.arguments.count))
                            } else if entry.arguments.hasPrefix(arguments) {
                                freshFragment = ""
                            }
                        }
                        entry.arguments += freshFragment
                        let isCustomCall = customTools.contains(entry.name)
                        if isCustomCall {
                            ensureToolAdded(index: index, entry: entry)
                        }
                        if !freshFragment.isEmpty && !isCustomCall {
                            emittedVisibleOutput = true
                            ensureToolAdded(index: index, entry: entry)
                            appendEvent(type: "response.function_call_arguments.delta", payload: [
                                "item_id": entry.itemID,
                                "output_index": outputIndexForTool(index: index),
                                "delta": freshFragment,
                            ])
                        }
                    }
                }
                toolCalls[index] = entry
            }
        }

        if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
            sawFinishReason = finishReason.lowercased()
        }
    }

    /// Translates a non-streaming Chat Completions JSON response object (`choices[].message`,
    /// `tool_calls`, `finish_reason`, `usage`, or `error`) into the translator's accumulated state.
    mutating func processChatCompletionObject(_ object: [String: Any]) {
        guard !finished else { return }
        if let errorValue = object["error"], !(errorValue is NSNull) {
            fail(errorObject: errorValue as? [String: Any])
            return
        }
        emitCreatedIfNeeded()
        if let usage = object["usage"] as? [String: Any] {
            usageDict = usage
        }
        if let choices = object["choices"] as? [[String: Any]], let choice = choices.first {
            let body = (choice["message"] as? [String: Any])
                ?? (choice["delta"] as? [String: Any])
                ?? [:]
            if let content = body["content"] as? String, !content.isEmpty {
                startMessageIfNeeded()
                messageText += content
                emittedVisibleOutput = true
            } else if let parts = body["content"] as? [[String: Any]] {
                let text = parts.compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty {
                    startMessageIfNeeded()
                    messageText += text
                    emittedVisibleOutput = true
                }
            }
            if let calls = body["tool_calls"] as? [[String: Any]] {
                for (offset, call) in calls.enumerated() {
                    let index = UsageSafety.nonNegativeInteger(call["index"]) ?? offset
                    var entry = toolCalls[index] ?? {
                        toolOrder.append(index)
                        let callID = (call["id"] as? String) ?? "call_\(UUID().uuidString)"
                        let itemID = "fc_\(UUID().uuidString)"
                        let name = ((call["function"] as? [String: Any])?["name"] as? String) ?? ""
                        return (callID: callID, itemID: itemID, name: name, arguments: "")
                    }()
                    if let function = call["function"] as? [String: Any] {
                        if let name = function["name"] as? String, !name.isEmpty {
                            entry.name = name
                        }
                        if let arguments = function["arguments"] as? String {
                            entry.arguments = arguments
                        }
                    }
                    toolCalls[index] = entry
                }
            }
            if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
                sawFinishReason = finishReason.lowercased()
            }
        }
        finish()
    }

    /// Feeds a raw stream chunk; returns the translated event bytes to write.
    mutating func feed(_ chunk: ByteBuffer) -> Data {
        let bytes = chunk.getBytes(at: chunk.readerIndex, length: chunk.readableBytes) ?? []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if !pendingLine.isEmpty {
                    process(pendingLine)
                    pendingLine.removeAll(keepingCapacity: true)
                }
            } else if byte != UInt8(ascii: "\r") {
                pendingLine.append(byte)
            }
        }
        return drain()
    }

    /// Flushes an unterminated tail line and returns any pending events.
    /// Does NOT finalize: callers decide between normal completion ([DONE] or
    /// finish_reason handled in process) and premature termination (fail()).
    mutating func finishFeed() -> Data {
        if !pendingLine.isEmpty {
            process(pendingLine)
            pendingLine.removeAll(keepingCapacity: true)
        }
        return drain()
    }

    // MARK: Private state machine

    private var pendingLine: [UInt8] = []

    private mutating func drain() -> Data {
        var out = Data()
        out.reserveCapacity(drainedCapacityHint())
        for event in pendingEvents { out.append(event) }
        pendingEvents.removeAll(keepingCapacity: true)
        return out
    }

    private func drainedCapacityHint() -> Int {
        pendingEvents.reduce(0) { $0 + $1.count }
    }

    private mutating func appendEvent(type: String, payload: [String: Any]) {
        var event = payload
        event["type"] = type
        emit(eventJSON: event)
    }

    private mutating func emit(eventJSON: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: eventJSON),
           let line = String(data: data, encoding: .utf8) {
            pendingEvents.append(Data("data: \(line)\n\n".utf8))
        }
    }

    private mutating func emitCreatedIfNeeded() {
        guard !createdEmitted else { return }
        createdEmitted = true
        let response = AlphaBridge.responseObject(
            id: responseID, createdAt: createdAt, model: model, status: "in_progress", output: []
        )
        emit(eventJSON: ["type": "response.created", "response": response])
    }

    private mutating func startMessageIfNeeded() {
        emitCreatedIfNeeded()
        guard !messageStarted else { return }
        messageStarted = true
        appendEvent(type: "response.output_item.added", payload: [
            "output_index": 0,
            "item": [
                "id": messageItemID,
                "type": "message",
                "role": "assistant",
                "status": "in_progress",
                "content": [] as [[String: Any]],
            ],
        ])
    }

    private func outputIndexForTool(index: Int) -> Int {
        1 + (toolOrder.firstIndex(of: index) ?? 0)
    }

    /// Restores the original Responses tool name for a Chat-side tool name.
    /// Collisions are renamed forward as `<namespace>__<name>`; the model calls
    /// the renamed tool, but Codex must receive the bare name plus namespace.
    private func responseToolName(forChatName chatName: String) -> String {
        toolOriginalNames[chatName] ?? chatName
    }

    private func decorateNamespacedToolItem(_ item: inout [String: Any], name: String) {        guard let namespace = toolNamespaces[name] else { return }
        item["namespace"] = namespace
        let originalName = toolOriginalNames[name] ?? name
        if namespace == "collaboration",
           ["spawn_agent", "send_message", "followup_task"].contains(originalName) {
            // Chat backends return plaintext JSON arguments. Mark the protected
            // collaboration fields as intentionally plaintext so Codex forwards
            // the task/message body as input_text instead of encrypted_content.
            item["encrypted_function_args"] = [String]()
        }
    }

    private mutating func ensureToolAdded(index: Int, entry: (callID: String, itemID: String, name: String, arguments: String)) {
        guard toolAddedAnnounced[index] != true else { return }
        toolAddedAnnounced[index] = true
        let itemType = customTools.contains(entry.name) ? "custom_tool_call" : "function_call"
        var item: [String: Any] = [
            "id": entry.itemID,
            "type": itemType,
            "call_id": entry.callID,
            "name": responseToolName(forChatName: entry.name),
            "arguments": "",
            "status": "in_progress",
        ]
        decorateNamespacedToolItem(&item, name: entry.name)
        appendEvent(type: "response.output_item.added", payload: [
            "output_index": outputIndexForTool(index: index),
            "item": item,
        ])
    }

    private var toolAddedAnnounced: [Int: Bool] = [:]

    private func resolvedToolArguments(
        for entry: (callID: String, itemID: String, name: String, arguments: String),
        itemStatus: String
    ) -> String {
        guard customTools.contains(entry.name),
              itemStatus == "completed",
              let data = entry.arguments.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = obj["input"] as? String else {
            return entry.arguments
        }
        return inner
    }

    private func orderedOutputItems() -> [[String: Any]] {
        let itemStatus = terminalStatus
        var items: [[String: Any]] = []
        if messageStarted {
            items.append([
                "id": messageItemID,
                "type": "message",
                "role": "assistant",
                "status": itemStatus,
                "content": [["type": "output_text", "text": messageText, "annotations": [] as [Any]]],
            ])
        }
        for index in toolOrder {
            guard let entry = toolCalls[index] else { continue }
            let isCustom = customTools.contains(entry.name)
            let callArguments = resolvedToolArguments(for: entry, itemStatus: itemStatus)
            var item: [String: Any] = [
                "id": entry.itemID,
                "type": isCustom ? "custom_tool_call" : "function_call",
                "call_id": entry.callID,
                "name": responseToolName(forChatName: entry.name),
                "arguments": callArguments,
                "status": itemStatus,
            ]
            decorateNamespacedToolItem(&item, name: entry.name)
            items.append(item)
        }
        return items
    }

    /// Emits done-events for every started item followed by response.completed (or response.incomplete).
    mutating func finish() {
        guard !finished else { return }
        finished = true
        emitCreatedIfNeeded()

        let isIncomplete = (terminalStatus == "incomplete")
        let itemStatus = terminalStatus

        if messageStarted {
            if !isIncomplete {
                appendEvent(type: "response.output_text.done", payload: [
                    "item_id": messageItemID,
                    "output_index": 0,
                    "content_index": 0,
                    "text": messageText,
                ])
            }
            appendEvent(type: "response.output_item.done", payload: [
                "output_index": 0,
                "item": [
                    "id": messageItemID,
                    "type": "message",
                    "role": "assistant",
                    "status": itemStatus,
                    "content": [["type": "output_text", "text": messageText, "annotations": [] as [Any]]],
                ],
            ])
        }
        for index in toolOrder {
            guard let entry = toolCalls[index] else { continue }
            let outputIndex = outputIndexForTool(index: index)
            let isCustom = customTools.contains(entry.name)
            if toolAddedAnnounced[index] != true {
                ensureToolAdded(index: index, entry: entry)
            }
            let callArguments = resolvedToolArguments(for: entry, itemStatus: itemStatus)
            let itemType = isCustom ? "custom_tool_call" : "function_call"
            if isCustom {
                if !isIncomplete {
                    appendEvent(type: "response.custom_tool_call_input.done", payload: [
                        "item_id": entry.itemID,
                        "input": callArguments,
                    ])
                }
            } else if !isIncomplete {
                appendEvent(type: "response.function_call_arguments.done", payload: [
                    "item_id": entry.itemID,
                    "output_index": outputIndex,
                    "arguments": callArguments,
                ])
            }
            var doneItem: [String: Any] = [
                "id": entry.itemID,
                "type": itemType,
                "call_id": entry.callID,
                "name": responseToolName(forChatName: entry.name),
                "arguments": callArguments,
                "status": itemStatus,
            ]
            decorateNamespacedToolItem(&doneItem, name: entry.name)
            appendEvent(type: "response.output_item.done", payload: [
                "output_index": outputIndex,
                "item": doneItem,
            ])
        }

        let usage = usageDict.map { AlphaBridge.usageDict(fromChatUsage: $0) }
        let response = AlphaBridge.responseObject(
            id: responseID,
            createdAt: createdAt,
            model: model,
            status: terminalStatus,
            output: orderedOutputItems(),
            usage: usage,
            incompleteDetails: incompleteDetails
        )
        emit(eventJSON: ["type": terminalEventType, "response": response])
    }

    /// Emits response.failed and stops further processing.
    mutating func fail(errorObject: [String: Any]?) {
        guard !finished else { return }
        finished = true
        failed = true
        if let err = errorObject {
            failureCode = err["code"] as? String ?? (err["type"] as? String)
            failureMessage = err["message"] as? String
        }
        emitCreatedIfNeeded()
        let response = AlphaBridge.responseObject(
            id: responseID,
            createdAt: createdAt,
            model: model,
            status: "failed",
            output: [],
            error: errorObject ?? ["code": "upstream_error", "message": "Free-model upstream failed"]
        )
        emit(eventJSON: ["type": "response.failed", "response": response])
    }
}

// MARK: - Live handler

extension AlphaBridge {
    enum BridgeError: Error {
        case unencodablePayload
    }

    /// Serves one bridged request end-to-end. Called from ProxyServer once the
    /// request has been recognized as routed; never touches account state.
    static func handle(
        entry: BridgedModel,
        body: Data,
        httpClient: HTTPClient,
        outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        sink: ProxyEventSink,
        log: (@Sendable (String) -> Void)? = nil,
        diagnosticsLog: DiagnosticsLog = .shared,
        bridgedUsageStore: BridgedUsageStore = .shared,
        trailingFinishGrace: Duration = .milliseconds(500),
        extraHeaders: [String: String] = [:]
    ) async throws {
        let correlationID = UUID()
        let startedAt = Date()
        diagnosticsLog.record(
            component: .alpha,
            operation: .request,
            outcome: .started,
            correlationID: correlationID
        )
        var didRecordFinal = false
        func recordFinal(
            outcome: DiagnosticOutcome,
            level: DiagnosticLevel = .info,
            code: DiagnosticCode = .none,
            status: Int? = nil,
            count: Int? = nil
        ) {
            didRecordFinal = true
            diagnosticsLog.record(
                component: .alpha,
                operation: .request,
                outcome: outcome,
                level: level,
                code: code,
                correlationID: correlationID,
                status: status,
                durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: startedAt),
                count: count
            )
        }
        defer {
            if !didRecordFinal {
                let cancelled = Task.isCancelled
                diagnosticsLog.record(
                    component: .alpha,
                    operation: .request,
                    outcome: cancelled ? .cancelled : .failed,
                    level: cancelled ? .info : .error,
                    code: cancelled ? .none : .unknown,
                    correlationID: correlationID,
                    durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: startedAt)
                )
            }
        }
        guard var payload = chatPayload(
            fromResponsesData: body,
            model: entry.modelID,
            capabilities: entry.capabilities
        ) else {
            recordFinal(outcome: .failed, level: .warning, code: .invalidInput, status: 400)
            try await writeHTTPError(outbound, status: .badRequest, code: "invalid_request", message: "Uninterpretable Responses request")
            return
        }
        var customToolNames: Set<String> = []
        if let names = payload.removeValue(forKey: "x_custom_tool_names") as? [String] {
            customToolNames = Set(names)
        }
        var toolNamespaces: [String: String] = [:]
        if let namespaces = payload.removeValue(forKey: "x_tool_namespaces") as? [String: String] {
            toolNamespaces = namespaces
        }
        var toolOriginalNames: [String: String] = [:]
        if let originals = payload.removeValue(forKey: "x_tool_original_names") as? [String: String] {
            toolOriginalNames = originals
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            recordFinal(outcome: .failed, level: .warning, code: .invalidInput, status: 400)
            try await writeHTTPError(outbound, status: .badRequest, code: "invalid_request", message: "Uninterpretable Responses request")
            return
        }
        let wantsStream = (payload["stream"] as? Bool) ?? false

        guard let base = BridgedModel.validatedBaseURL(entry.baseURL) else {
            recordFinal(outcome: .failed, level: .error, code: .invalidInput, status: 500)
            try await writeHTTPError(outbound, status: .internalServerError, code: "bad_bridged_base_url", message: "Bridged model has an invalid base URL")
            return
        }
        var request = HTTPClientRequest(url: base.appendingPathComponent("chat/completions").absoluteString)
        request.method = .POST
        request.headers.add(name: "Content-Type", value: "application/json")
        if !entry.apiKey.isEmpty {
            request.headers.add(name: "Authorization", value: "Bearer \(entry.apiKey)")
        }
        for (name, value) in extraHeaders {
            request.headers.add(name: name, value: value)
        }
        request.body = .bytes(ByteBuffer(bytes: payloadData))

        let wireLog: @Sendable (String) -> Void = { message in log?(message) }

        let maxUpstreamAttempts = 4
        var translator = AlphaSSETranslator(
            model: entry.modelID,
            customTools: customToolNames,
            toolNamespaces: toolNamespaces,
            toolOriginalNames: toolOriginalNames
        )
        var headWritten = false

        attemptLoop: for attempt in 1...maxUpstreamAttempts {
            if Task.isCancelled {
                recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                throw CancellationError()
            }
            let attemptStartedAt = Date()
            wireLog("attempt \(attempt)/\(maxUpstreamAttempts)")
            let resp: HTTPClientResponse
            do {
                resp = try await httpClient.execute(request, timeout: .seconds(600))
            } catch {
                if Self.isCancellation(error) {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                    throw CancellationError()
                }
                wireLog("attempt \(attempt) transport failure")
                let transportCode = DiagnosticCode.classify(error)
                if attempt < maxUpstreamAttempts {
                    diagnosticsLog.record(
                        component: .alpha,
                        operation: .request,
                        outcome: .retrying,
                        level: .warning,
                        code: transportCode,
                        correlationID: correlationID,
                        durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: attemptStartedAt),
                        count: attempt
                    )
                    do {
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    } catch {
                        recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                        throw CancellationError()
                    }
                    continue attemptLoop
                }
                recordFinal(outcome: .failed, level: .error, code: transportCode, status: 502, count: attempt)
                if wantsStream {
                    try await writeFailedEvent(outbound, code: "upstream_unreachable", message: "\(error)")
                } else {
                    try await writeHTTPError(outbound, status: .badGateway, code: "upstream_unreachable", message: "\(error)")
                }
                return
            }
            wireLog("attempt \(attempt) status \(resp.status.code)")

            if resp.status != .ok {
                var collected = ByteBuffer()
                do {
                    for try await chunk in resp.body {
                        try Task.checkCancellation()
                        collected.writeImmutableBuffer(chunk)
                        if collected.readableBytes > 64 * 1024 { break }
                    }
                } catch {
                    if Self.isCancellation(error) {
                        recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                        throw CancellationError()
                    }
                    throw error
                }
                let detail = String(buffer: collected)
                wireLog("attempt \(attempt) upstream status \(resp.status.code)")
                let retryable = resp.status.code == 429 || resp.status.code >= 500
                    || isPromptLengthFailure(code: String(resp.status.code), message: detail)
                if retryable, attempt < maxUpstreamAttempts {
                    diagnosticsLog.record(
                        component: .alpha,
                        operation: .request,
                        outcome: .retrying,
                        level: .warning,
                        code: Self.diagnosticsCode(for: Int(resp.status.code)),
                        correlationID: correlationID,
                        status: Int(resp.status.code),
                        durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: attemptStartedAt),
                        count: attempt
                    )
                    do {
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                    } catch {
                        recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                        throw CancellationError()
                    }
                    continue attemptLoop
                }
                recordFinal(
                    outcome: .failed,
                    level: .error,
                    code: Self.diagnosticsCode(for: Int(resp.status.code)),
                    status: Int(resp.status.code),
                    count: attempt
                )
                if wantsStream {
                    try await writeFailedEvent(outbound, code: "upstream_status_\(resp.status.code)", message: detail.isEmpty ? "Upstream returned \(resp.status.code)" : detail)
                } else {
                    try await writeHTTPError(outbound, status: resp.status, code: "upstream_status_\(resp.status.code)", message: detail.isEmpty ? "Upstream returned \(resp.status.code)" : detail)
                }
                return
            }

            if !wantsStream {
                var whole = ByteBuffer()
                do {
                    for try await chunk in resp.body {
                        try Task.checkCancellation()
                        whole.writeImmutableBuffer(chunk)
                        if whole.readableBytes > maxBodyBytes { break }
                    }
                } catch {
                    if Self.isCancellation(error) {
                        recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                        throw CancellationError()
                    }
                    throw error
                }
                let wholeData = Data(buffer: whole)
                if let object = try? JSONSerialization.jsonObject(with: wholeData) as? [String: Any] {
                    translator.processChatCompletionObject(object)
                } else {
                    let text = String(decoding: wholeData, as: UTF8.self)
                    for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
                        translator.process(Array(raw.utf8))
                    }
                    if !translator.finished { translator.finish() }
                }
                if translator.failed {
                    recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attempt)
                    try await writeHTTPError(
                        outbound,
                        status: .badGateway,
                        code: translator.failureCode ?? "upstream_error",
                        message: translator.failureMessage ?? "Free-model upstream failed"
                    )
                    return
                }
                let responseObj = AlphaBridge.responseObject(
                    id: translator.responseID,
                    createdAt: translator.createdAt,
                    model: entry.modelID,
                    status: translator.terminalStatus,
                    output: translator.orderedOutputItemsPublic(),
                    usage: translator.usage.map { AlphaBridge.usageDict(fromChatUsage: $0) },
                    incompleteDetails: translator.incompleteDetails
                )
                var jsonHeaders = HTTPHeaders()
                jsonHeaders.add(name: "Content-Type", value: "application/json")
                let bodyBytes = (try? JSONSerialization.data(withJSONObject: responseObj)) ?? Data("{}".utf8)
                try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: jsonHeaders)))
                try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: bodyBytes))))
                try await outbound.write(.end(nil))
                if let usage = translator.usage {
                    let sample = AlphaBridge.usageSample(model: entry.modelID, fromChatUsage: usage)
                    await sink.handle(ProxyEvent(kind: .usage, from: "alpha", to: nil, limit: nil, resetAt: nil, usage: sample))
                    await bridgedUsageStore.record(
                        modelID: entry.modelID,
                        inputTokens: sample.inputTokens,
                        cachedInputTokens: sample.cachedInputTokens,
                        cacheWriteInputTokens: sample.cacheWriteInputTokens,
                        outputTokens: sample.outputTokens,
                        cachedInputPresence: sample.cachedInputPresence,
                        cacheWriteInputPresence: sample.cacheWriteInputPresence
                    )
                }
                recordFinal(outcome: .succeeded, status: 200, count: attempt)
                return
            }

            if !headWritten {
                headWritten = true
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: "text/event-stream; charset=utf-8")
                headers.add(name: "Cache-Control", value: "no-cache")
                try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)))
            }
            if attempt > 1 {
                translator = AlphaSSETranslator(
                    model: entry.modelID,
                    customTools: customToolNames,
                    toolNamespaces: toolNamespaces,
                    toolOriginalNames: toolOriginalNames
                )
            }

            let loopState = StreamLoopState(translator: translator)
            let graceBox = TrailingFinishGraceBox()
            let readerTask = Task<Void, Error> {
                for try await chunk in resp.body {
                    try Task.checkCancellation()
                    loopState.tail += loopState.translator.feed(chunk)
                    if loopState.translator.failed {
                        let promptTooLong = isPromptLengthFailure(
                            code: loopState.translator.failureCode ?? "",
                            message: loopState.translator.failureMessage
                        )
                        // A prompt-length rejection before any client-visible output is
                        // backend-specific: a fresh connection may land elsewhere.
                        if promptTooLong && !loopState.translator.emittedVisibleOutput && attempt < maxUpstreamAttempts && !Task.isCancelled {
                            diagnosticsLog.record(
                                component: .alpha,
                                operation: .request,
                                outcome: .retrying,
                                level: .warning,
                                code: .invalidInput,
                                correlationID: correlationID,
                                durationMilliseconds: Self.diagnosticsDurationMilliseconds(since: attemptStartedAt),
                                count: attempt
                            )
                            loopState.shouldRetryPromptLength = true
                            break
                        }
                        break
                    }
                    if !loopState.tail.isEmpty {
                        try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: Array(loopState.tail)))))
                        if loopState.translator.finished && !loopState.translator.failed {
                            loopState.terminalEventDelivered = true
                        }
                        loopState.tail.removeAll(keepingCapacity: true)
                    }
                    if loopState.translator.finished {
                        graceBox.cancel()
                        break
                    }
                    if loopState.translator.hasTerminalFinishReason {
                        graceBox.armIfNeeded(grace: trailingFinishGrace)
                    }
                }
            }
            graceBox.attach(readerTask: readerTask)
            var readerError: Error?
            do {
                try await withTaskCancellationHandler {
                    try await readerTask.value
                } onCancel: {
                    graceBox.cancel()
                    readerTask.cancel()
                }
            } catch {
                readerError = error
            }
            graceBox.cancel()

            translator = loopState.translator
            var tail = loopState.tail
            var terminalEventDelivered = loopState.terminalEventDelivered
            let shouldRetryPromptLength = loopState.shouldRetryPromptLength

            if let error = readerError {
                if graceBox.didExpire && !Task.isCancelled {
                    // Upstream sent finish_reason and stayed open past the trailing-usage grace
                    // window; finalize cleanly below and release the upstream body.
                } else if terminalEventDelivered, Self.isCancellation(error) {
                    if let usage = translator.usage {
                        let sample = AlphaBridge.usageSample(model: entry.modelID, fromChatUsage: usage)
                        await sink.handle(ProxyEvent(kind: .usage, from: "alpha", to: nil, limit: nil, resetAt: nil, usage: sample))
                        await bridgedUsageStore.record(
                            modelID: entry.modelID,
                            inputTokens: sample.inputTokens,
                            cachedInputTokens: sample.cachedInputTokens,
                            cacheWriteInputTokens: sample.cacheWriteInputTokens,
                            outputTokens: sample.outputTokens,
                            cachedInputPresence: sample.cachedInputPresence,
                            cacheWriteInputPresence: sample.cacheWriteInputPresence
                        )
                    }
                    recordFinal(outcome: .succeeded, status: 200, count: attempt)
                    throw CancellationError()
                } else if Self.isCancellation(error) {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                    throw CancellationError()
                } else {
                    throw error
                }
            }
            if shouldRetryPromptLength {
                continue attemptLoop
            }
            if Task.isCancelled {
                if terminalEventDelivered {
                    if let usage = translator.usage {
                        let sample = AlphaBridge.usageSample(model: entry.modelID, fromChatUsage: usage)
                        await sink.handle(ProxyEvent(kind: .usage, from: "alpha", to: nil, limit: nil, resetAt: nil, usage: sample))
                        await bridgedUsageStore.record(
                            modelID: entry.modelID,
                            inputTokens: sample.inputTokens,
                            cachedInputTokens: sample.cachedInputTokens,
                            cacheWriteInputTokens: sample.cacheWriteInputTokens,
                            outputTokens: sample.outputTokens,
                            cachedInputPresence: sample.cachedInputPresence,
                            cacheWriteInputPresence: sample.cacheWriteInputPresence
                        )
                    }
                    recordFinal(outcome: .succeeded, status: 200, count: attempt)
                } else {
                    recordFinal(outcome: .cancelled, level: .info, code: .none, count: attempt)
                }
                throw CancellationError()
            }

            tail += translator.finishFeed()
            if !translator.finished && !translator.failed {
                if translator.hasTerminalFinishReason {
                    translator.finish()
                } else {
                    translator.fail(errorObject: [
                        "code": "upstream_stream_ended",
                        "message": "Free-model stream ended before completion",
                    ])
                }
                tail += translator.finishFeed()
            } else if !translator.finished {
                translator.finish()
                tail += translator.finishFeed()
            }
            if translator.failed,
               isPromptLengthFailure(code: translator.failureCode ?? "", message: translator.failureMessage) {
                tail += Data("data: {\"error\":{\"code\":\"prompt_too_long\",\"message\":\"Bridged model rejected the prompt length; compact this session (e.g. /compact) or start a new one.\"}}\n\n".utf8)
            }
            if !tail.isEmpty {
                try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: Array(tail)))))
                if translator.finished && !translator.failed {
                    terminalEventDelivered = true
                }
            }
            do {
                try await outbound.write(.end(nil))
            } catch {
                if !terminalEventDelivered {
                    throw error
                }
            }

            if let usage = translator.usage {
                let sample = AlphaBridge.usageSample(model: entry.modelID, fromChatUsage: usage)
                await sink.handle(ProxyEvent(kind: .usage, from: "alpha", to: nil, limit: nil, resetAt: nil, usage: sample))
                await bridgedUsageStore.record(
                    modelID: entry.modelID,
                    inputTokens: sample.inputTokens,
                    cachedInputTokens: sample.cachedInputTokens,
                    cacheWriteInputTokens: sample.cacheWriteInputTokens,
                    outputTokens: sample.outputTokens,
                    cachedInputPresence: sample.cachedInputPresence,
                    cacheWriteInputPresence: sample.cacheWriteInputPresence
                )
            }
            if translator.failed {
                recordFinal(outcome: .failed, level: .error, code: .unknown, status: 502, count: attempt)
            } else {
                recordFinal(outcome: .succeeded, status: 200, count: attempt)
            }
            return
        }
    }

    private final class StreamLoopState: @unchecked Sendable {
        var translator: AlphaSSETranslator
        var tail = Data()
        var terminalEventDelivered = false
        var shouldRetryPromptLength = false

        init(translator: AlphaSSETranslator) {
            self.translator = translator
        }
    }

    private final class TrailingFinishGraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var expired = false
        private var cancelled = false
        private var readerTask: Task<Void, Error>?
        private var timer: Task<Void, Never>?

        var didExpire: Bool { lock.withLock { expired } }

        func attach(readerTask: Task<Void, Error>) {
            let shouldCancel = lock.withLock { () -> Bool in
                self.readerTask = readerTask
                return expired || cancelled
            }
            if shouldCancel {
                readerTask.cancel()
            }
        }

        func armIfNeeded(grace: Duration) {
            lock.withLock {
                guard timer == nil, !expired, !cancelled else { return }
                timer = Task { [weak self] in
                    do {
                        try await Task.sleep(for: grace)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    let target = self.lock.withLock { () -> Task<Void, Error>? in
                        guard !self.cancelled, !self.expired else { return nil }
                        self.expired = true
                        return self.readerTask
                    }
                    target?.cancel()
                }
            }
        }

        func cancel() {
            let existingTimer = lock.withLock { () -> Task<Void, Never>? in
                cancelled = true
                let t = timer
                timer = nil
                return t
            }
            existingTimer?.cancel()
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? HTTPClientError) == .cancelled
    }

    private static func diagnosticsDurationMilliseconds(since start: Date, at end: Date = Date()) -> Int {
        let milliseconds = max(0, end.timeIntervalSince(start) * 1_000)
        return Int(min(milliseconds, Double(Int.max)))
    }

    private static func diagnosticsCode(for status: Int) -> DiagnosticCode {
        switch status {
        case 401, 403: return .unauthorized
        case 408, 504: return .timeout
        case 429: return .rateLimited
        case 400..<500: return .invalidInput
        case 500..<600: return .network
        default: return .unknown
        }
    }

    static func isPromptLengthFailure(code: String, message: String?) -> Bool {
        let haystack = (code + " " + (message ?? "")).lowercased()
        return haystack.contains("1261") || haystack.contains("prompt exceeds max length") || haystack.contains("prompt is too long")
    }

    static func writeFailedEvent(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        code: String,
        message: String
    ) async throws {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream; charset=utf-8")
        try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)))
        var translator = AlphaSSETranslator(model: "unknown")
        translator.fail(errorObject: ["code": code, "message": message])
        let events = translator.drainAll()
        if !events.isEmpty {
            try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: Array(events)))))
        }
        try await outbound.write(.end(nil))
    }

    static func writeHTTPError(
        _ outbound: NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>,
        status: HTTPResponseStatus,
        code: String,
        message: String
    ) async throws {
        let body: [String: Any] = ["error": ["code": code, "message": message]]
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Content-Length", value: String(data.count))
        try await outbound.write(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers)))
        try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: data))))
        try await outbound.write(.end(nil))
    }
}


// MARK: - zstd runtime binding

/// Minimal runtime binding to libzstd for request-body inflation. Resolves the
/// library through dlopen at first use (Homebrew or system paths) so the package
/// carries no hard dependency. Hosts without libzstd fail closed on zstd candidate
/// bodies whenever bridged models are active so bridged routing and body limits
/// cannot be bypassed.
enum ZstdRuntime {
    static func hasValidMagic(_ data: Data) -> Bool {
        data.count > 4 && data.starts(with: [0x28, 0xB5, 0x2F, 0xFD])
    }
    enum DecompressResult: Equatable {
        case decompressed(Data)
        case tooLarge
        case invalidFrame
        case runtimeUnavailable
    }

    private typealias DecompressFn = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafePointer<UInt8>, Int) -> Int
    private typealias FrameSizeFn = @convention(c) (UnsafePointer<UInt8>, Int) -> UInt64
    private typealias IsErrorFn = @convention(c) (Int) -> UInt32
    private typealias ErrorNameFn = @convention(c) (Int) -> UnsafePointer<CChar>?

    private static let contentSizeUnknown: UInt64 = UInt64.max
    private static let contentSizeError: UInt64 = UInt64.max - 1

    private static let lock = NSLock()
    nonisolated(unsafe) private static var decompressFn: DecompressFn?
    nonisolated(unsafe) private static var frameSizeFn: FrameSizeFn?
    nonisolated(unsafe) private static var isErrorFn: IsErrorFn?
    nonisolated(unsafe) private static var errorNameFn: ErrorNameFn?
    nonisolated(unsafe) private static var resolved = false

    private static func resolve() {
        lock.lock()
        defer { lock.unlock() }
        guard !resolved else { return }
        resolved = true
        let candidates = [
            "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib",
            "/opt/homebrew/lib/libzstd.1.dylib",
            "/usr/local/opt/zstd/lib/libzstd.1.dylib",
            "libzstd.1.dylib",
        ]
        for path in candidates {
            guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { continue }
            guard
                let d = dlsym(handle, "ZSTD_decompress"),
                let f = dlsym(handle, "ZSTD_getFrameContentSize"),
                let e = dlsym(handle, "ZSTD_isError")
            else {
                dlclose(handle)
                continue
            }
            decompressFn = unsafeBitCast(d, to: DecompressFn.self)
            frameSizeFn = unsafeBitCast(f, to: FrameSizeFn.self)
            isErrorFn = unsafeBitCast(e, to: IsErrorFn.self)
            if let nameSym = dlsym(handle, "ZSTD_getErrorName") {
                errorNameFn = unsafeBitCast(nameSym, to: ErrorNameFn.self)
            }
            return
        }
    }

    static func decompress(_ data: Data, maxCapacity: Int = AlphaBridge.maxBodyBytes) -> Data? {
        if case let .decompressed(output) = decompressResult(data, maxCapacity: maxCapacity) {
            return output
        }
        return nil
    }

    static func decompressResult(_ data: Data, maxCapacity: Int = AlphaBridge.maxBodyBytes) -> DecompressResult {
        guard hasValidMagic(data) else { return .invalidFrame }
        resolve()
        guard let decompressFn, let frameSizeFn, let isErrorFn else { return .runtimeUnavailable }

        let declared = data.withUnsafeBytes { raw -> UInt64 in
            guard let base = raw.baseAddress else { return contentSizeError }
            return frameSizeFn(base.assumingMemoryBound(to: UInt8.self), data.count)
        }
        if declared == contentSizeError {
            return .invalidFrame
        }
        if declared != contentSizeUnknown && declared > UInt64(max(0, maxCapacity)) {
            return .tooLarge
        }
        var capacity: Int
        if declared == contentSizeUnknown {
            capacity = min(maxCapacity, max(data.count * 8, 1024))
        } else {
            capacity = Int(clamping: declared)
        }
        if capacity <= 0 || capacity > maxCapacity { capacity = maxCapacity }

        while true {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return data.withUnsafeBytes { src -> Int in
                    guard let srcBase = src.baseAddress else { return 0 }
                    return decompressFn(
                        base,
                        capacity,
                        srcBase.assumingMemoryBound(to: UInt8.self),
                        data.count
                    )
                }
            }
            if isErrorFn(written) == 0, written >= 0 {
                output.removeSubrange(written..<output.count)
                return .decompressed(output)
            }
            let errorName = errorNameFn?(written).map { String(cString: $0).lowercased() } ?? ""
            let isDstTooSmall = errorName.contains("destination buffer is too small")
            guard isDstTooSmall || errorName.isEmpty else {
                return .invalidFrame
            }
            if capacity >= maxCapacity {
                return isDstTooSmall ? .tooLarge : .invalidFrame
            }
            capacity = min(maxCapacity, capacity * 2)
        }
    }
}
