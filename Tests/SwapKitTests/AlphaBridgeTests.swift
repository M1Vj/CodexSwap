import Darwin
import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import AsyncHTTPClient
@testable import SwapKit

final class AlphaBridgeTests: XCTestCase {
    // MARK: - Detection

    func testRoutedModelDetection() {
        let catalog = [
            BridgedModel(modelID: "x-preview-f-free", baseURL: "https://opencode.ai/zen/v1"),
            BridgedModel(modelID: "disabled-model", baseURL: "https://example.invalid/v1", enabled: false),
        ]
        let routed = #"{"model":"x-preview-f-free","stream":true,"input":"hi"}"#
        XCTAssertEqual(AlphaBridge.routedModel(in: Data(routed.utf8), catalog: catalog), "x-preview-f-free")

        let disabled = #"{"model":"disabled-model","input":"hi"}"#
        XCTAssertNil(AlphaBridge.routedModel(in: Data(disabled.utf8), catalog: catalog), "disabled entries must not match")

        let other = #"{"model":"gpt-5.6-sol","input":"hi"}"#
        XCTAssertNil(AlphaBridge.routedModel(in: Data(other.utf8), catalog: catalog))
        XCTAssertNil(AlphaBridge.routedModel(in: Data("not json".utf8), catalog: catalog))
    }

    func testBridgedBaseURLTransportValidationRejectsRemoteHTTP() {
        XCTAssertNil(
            BridgedModel.validatedBaseURL("http://provider.example/v1"),
            "remote bridged endpoints must use HTTPS"
        )
    }

    func testBridgedBaseURLTransportValidationAllowsLoopbackHTTP() {
        XCTAssertNotNil(BridgedModel.validatedBaseURL("http://localhost:1234/v1"))
        XCTAssertNotNil(BridgedModel.validatedBaseURL("http://127.0.0.1:1234/v1"))
        XCTAssertNotNil(BridgedModel.validatedBaseURL("http://[::1]:1234/v1"))
    }

    func testBridgedBaseURLTransportValidationAllowsHTTPS() {
        XCTAssertEqual(
            BridgedModel.validatedBaseURL("https://opencode.ai/zen/v1")?.absoluteString,
            "https://opencode.ai/zen/v1"
        )
    }

    func testBridgeDiagnosticsNeverIncludeRawToolsOrUpstreamErrorBody() async throws {
        let upstream = MockUpstream(
            scripts: [
                .init(
                    .badRequest,
                    "application/json",
                    "{\"error\":{\"message\":\"UPSTREAM_SENTINEL_BODY\"}}"
                )
            ]
        )
        let upstreamURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let logs = LogRecorder()
        let body = Data(
            #"{"model":"x-preview-f-free","stream":false,"tools":[{"type":"custom","name":"RAW_TOOL_SENTINEL","description":"RAW_DESCRIPTION_SENTINEL","format":{"type":"text"}}],"input":"RAW_INPUT_SENTINEL"}"#.utf8
        )
        let entry = BridgedModel(modelID: "x-preview-f-free", baseURL: upstreamURL.absoluteString)
        let client = HTTPClient.shared

        try await AlphaBridge.handle(
            entry: entry,
            body: body,
            httpClient: client,
            outbound: writer,
            sink: NullEventSink(),
            log: logs.record
        )

        let joined = logs.values().joined(separator: "\n")
        XCTAssertFalse(joined.contains("RAW_TOOL_SENTINEL"), joined)
        XCTAssertFalse(joined.contains("RAW_DESCRIPTION_SENTINEL"), joined)
        XCTAssertFalse(joined.contains("RAW_INPUT_SENTINEL"), joined)
        XCTAssertFalse(joined.contains("UPSTREAM_SENTINEL_BODY"), joined)
        XCTAssertFalse(joined.localizedCaseInsensitiveContains("error body"), joined)
        _ = output
    }

    func testChatUsageCarriesNestedCacheReadAndWriteBuckets() {
        let sample = AlphaBridge.usageSample(model: "x-preview-f-free", fromChatUsage: [
            "prompt_tokens": 100,
            "completion_tokens": 6,
            "prompt_tokens_details": [
                "cached_tokens": 80,
                "cache_write_tokens": 50,
            ],
        ])

        XCTAssertEqual(sample.inputTokens, 100)
        XCTAssertEqual(sample.cachedInputTokens, 80)
        XCTAssertEqual(sample.cacheWriteInputTokens, 20)
        XCTAssertEqual(sample.outputTokens, 6)

        let responseUsage = AlphaBridge.usageDict(fromChatUsage: [
            "prompt_tokens": 100,
            "completion_tokens": 6,
            "prompt_tokens_details": ["cached_tokens": 80, "cache_write_tokens": 50],
        ])
        let details = responseUsage["input_tokens_details"] as? [String: Any]
        XCTAssertEqual(details?["cached_tokens"] as? Int, 80)
        XCTAssertEqual(details?["cache_write_tokens"] as? Int, 20)
    }

    func testChatUsageCarriesOfficialTopLevelCacheWriteInputTokensAlias() {
        let sample = AlphaBridge.usageSample(model: "x-preview-f-free", fromChatUsage: [
            "prompt_tokens": 100,
            "completion_tokens": 6,
            "prompt_tokens_details": ["cached_tokens": 80],
            "cache_write_input_tokens": 50,
        ])

        XCTAssertEqual(sample.cachedInputTokens, 80)
        XCTAssertEqual(sample.cacheWriteInputTokens, 20)
    }

    func testChatUsageOmitsAbsentCacheBucketsInsteadOfInjectingZero() {
        let responseUsage = AlphaBridge.usageDict(fromChatUsage: [
            "prompt_tokens": 100,
            "completion_tokens": 6,
        ])

        let details = responseUsage["input_tokens_details"] as? [String: Any]
        XCTAssertNil(details?["cached_tokens"])
        XCTAssertNil(details?["cache_write_tokens"])
        XCTAssertNil(responseUsage["cache_write_tokens"])

        let sample = AlphaBridge.usageSample(model: "x-preview-f-free", fromChatUsage: [
            "prompt_tokens": 100,
            "completion_tokens": 6,
        ])
        XCTAssertEqual(sample.cachedInputPresence, .absent)
        XCTAssertEqual(sample.cacheWriteInputPresence, .absent)
    }

    func testChatUsageRejectsNegativeAndFractionalTokenCounts() {
        let sample = AlphaBridge.usageSample(model: "x-preview-f-free", fromChatUsage: [
            "prompt_tokens": 10.5,
            "completion_tokens": -4,
            "prompt_tokens_details": [
                "cached_tokens": 3.25,
                "cache_write_tokens": -2,
            ],
        ])

        XCTAssertEqual(sample.inputTokens, 0)
        XCTAssertEqual(sample.cachedInputTokens, 0)
        XCTAssertEqual(sample.cacheWriteInputTokens, 0)
        XCTAssertEqual(sample.outputTokens, 0)

        let responseUsage = AlphaBridge.usageDict(fromChatUsage: [
            "prompt_tokens": 10,
            "completion_tokens": -4,
            "prompt_tokens_details": [
                "cached_tokens": 2,
                "cache_write_tokens": 1,
            ],
        ])
        XCTAssertEqual(responseUsage["input_tokens"] as? Int, 10)
        XCTAssertEqual(responseUsage["output_tokens"] as? Int, 0)
    }

    func testChatUsageIgnoresOutOfRangeTokenNumbers() {
        let outOfRange = Double(Int.max)
        let sample = AlphaBridge.usageSample(model: "x-preview-f-free", fromChatUsage: [
            "prompt_tokens": outOfRange,
            "completion_tokens": outOfRange,
            "prompt_tokens_details": [
                "cached_tokens": outOfRange,
                "cache_write_tokens": outOfRange,
            ],
        ])

        XCTAssertEqual(sample.inputTokens, 0)
        XCTAssertEqual(sample.cachedInputTokens, 0)
        XCTAssertEqual(sample.cacheWriteInputTokens, 0)
        XCTAssertEqual(sample.outputTokens, 0)
    }

    func testChatUsageSaturatesTotalTokenFallback() {
        let responseUsage = AlphaBridge.usageDict(fromChatUsage: [
            "prompt_tokens": Int.max,
            "completion_tokens": 1,
        ])

        XCTAssertEqual(responseUsage["total_tokens"] as? Int, Int.max)
    }

    func testDuplicateEnabledBridgedModelResolutionIsAmbiguous() {
        let catalog = [
            BridgedModel(modelID: "x-preview-f-free", baseURL: "https://one.example/v1"),
            BridgedModel(modelID: "x-preview-f-free", baseURL: "https://two.example/v1"),
        ]
        let body = Data(#"{"model":"x-preview-f-free","input":"hi"}"#.utf8)

        guard case let .ambiguous(modelID) = AlphaBridge.resolveEntry(in: body, catalog: catalog) else {
            return XCTFail("duplicate enabled IDs must be distinguishable from no bridge")
        }
        XCTAssertEqual(modelID, "x-preview-f-free")
        guard case let .ambiguous(passthroughModelID) = AlphaPassthrough.resolveEntry(in: body, catalog: catalog) else {
            return XCTFail("passthrough resolution must preserve ambiguity")
        }
        XCTAssertEqual(passthroughModelID, "x-preview-f-free")
    }

    func testAmbiguousModelIdentifierIsSanitizedForInvalidRequestCopy() {
        let requested = "model/with\ncontrol"
        let catalog = [
            BridgedModel(modelID: requested, baseURL: "https://one.example/v1"),
            BridgedModel(modelID: requested, baseURL: "https://two.example/v1"),
        ]
        let body = Data(#"{"model":"model/with\ncontrol","input":"hi"}"#.utf8)

        guard case let .ambiguous(modelID) = AlphaBridge.resolveEntry(in: body, catalog: catalog) else {
            return XCTFail("duplicate enabled IDs must resolve as ambiguous")
        }
        XCTAssertEqual(modelID, "modelwithcontrol")
        XCTAssertFalse(modelID.contains("/"))
        XCTAssertFalse(modelID.contains("\n"))
    }

    // MARK: - Request translation

    func testChatPayloadTranslation() throws {
        let responsesRequest = """
        {
          "model": "x-preview-f-free",
          "instructions": "You are helpful.",
          "reasoning": {"effort": "max"},
          "tools": [
            {"type": "function", "name": "read_file", "description": "Reads a file", "parameters": {"type": "object"}},
            {"type": "web_search"}
          ],
          "tool_choice": "auto",
          "stream": true,
          "input": [
            {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "hello"}]},
            {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "be terse"}]},
            {"type": "function_call", "call_id": "call_1", "name": "read_file", "arguments": "{\\"path\\":\\"a.txt\\"}"},
            {"type": "function_call_output", "call_id": "call_1", "output": "file body"},
            {"type": "reasoning", "summary": []},
            {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "done"}]}
          ]
        }
        """
        let payload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(responsesRequest.utf8),
            model: "x-preview-f-free"
        ))

        XCTAssertEqual(payload["model"] as? String, "x-preview-f-free")
        XCTAssertEqual(payload["stream"] as? Bool, true)
        XCTAssertEqual(payload["reasoning_effort"] as? String, "max")
        XCTAssertEqual(payload["tool_choice"] as? String, "auto")

        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        // system(instructions), user, developer->system, assistant(merged call), tool, assistant(done)
        XCTAssertEqual(messages.count, 6)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[0]["content"] as? String, "You are helpful.")
        XCTAssertEqual(messages[1]["content"] as? String, "hello")
        XCTAssertEqual(messages[2]["role"] as? String, "system", "developer role maps to system")

        let toolCalls = try XCTUnwrap(messages[3]["tool_calls"] as? [[String: Any]])
        let function = try XCTUnwrap(toolCalls[0]["function"] as? [String: Any])
        XCTAssertEqual(toolCalls[0]["id"] as? String, "call_1")
        XCTAssertEqual(function["name"] as? String, "read_file")

        XCTAssertEqual(messages[4]["role"] as? String, "tool")
        XCTAssertEqual(messages[4]["tool_call_id"] as? String, "call_1")
        XCTAssertEqual(messages[4]["content"] as? String, "file body")

        // max_output_tokens maps into the Chat budget with reasoning headroom.
        let withBudget = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"m","max_output_tokens":1000,"input":"hi"}"#.utf8),
            model: "m"
        ))
        XCTAssertEqual(withBudget["max_tokens"] as? Int, 1000 + 16384)

        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]], "web_search must be dropped, function kept")
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual((tools[0]["function"] as? [String: Any])?["name"] as? String, "read_file")
    }

    func testAgentMessageInputBecomesUserChatMessage() throws {
        let responsesRequest = #"{"model":"m","input":[{"type":"agent_message","author":"/root","recipient":"/root/probe","content":[{"type":"input_text","text":"Message Type: NEW_TASK\nPayload:\nReply exactly CHILD_OK."}]}]}"#
        let payload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(responsesRequest.utf8),
            model: "m"
        ))

        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertEqual(message["role"] as? String, "user")
        XCTAssertEqual(
            message["content"] as? String,
            "Message Type: NEW_TASK\nPayload:\nReply exactly CHILD_OK."
        )
    }

    func testZstdEncodedRequestBodiesAreDecodedForMatching() throws {
        // Real zstd frame of {"model":"x-preview-f-free","input":"hi"} (codex sends zstd bodies).
        let compressed = Data(base64Encoded: "KLUv/SQpSQEAeyJtb2RlbCI6IngtcHJldmlldy1mLWZyZWUiLCJpbnB1dCI6ImhpIn2LiZ2+")!
        let catalog = [BridgedModel(modelID: "x-preview-f-free", baseURL: "https://opencode.ai/zen/v1")]

        XCTAssertEqual(
            AlphaBridge.routedModel(in: compressed, catalog: catalog, contentEncoding: "zstd"),
            "x-preview-f-free",
            "zstd bodies must be inflated before model matching"
        )
        XCTAssertNil(AlphaBridge.routedModel(in: compressed, catalog: catalog),
                     "unflagged compressed bodies must not match raw bytes")
    }

    func testConsecutiveFunctionCallsMergeIntoOneAssistantMessage() throws {
        let json = "{\"model\":\"m\",\"input\":["
            + "{\"type\":\"function_call\",\"call_id\":\"a\",\"name\":\"read\",\"arguments\":\"{}\"},"
            + "{\"type\":\"function_call\",\"call_id\":\"b\",\"name\":\"write\",\"arguments\":\"{}\"},"
            + "{\"type\":\"function_call_output\",\"call_id\":\"a\",\"output\":\"out-a\"},"
            + "{\"type\":\"function_call_output\",\"call_id\":\"b\",\"output\":\"out-b\"}]}"
        let payload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(json.utf8), model: "m"))
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        let assistants = messages.filter { ($0["tool_calls"] as? [[String: Any]]) != nil }
        XCTAssertEqual(assistants.count, 1, "consecutive calls merge into one assistant message")
        XCTAssertEqual((assistants[0]["tool_calls"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(messages[1]["role"] as? String, "tool")
        XCTAssertEqual(messages[2]["role"] as? String, "tool")
    }

    func testFreeformToolsAdaptToFunctionTools() throws {
        let payload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"m","tools":[{"type":"custom","name":"apply_patch","description":"patch files"}],"input":"hi"}"#.utf8),
            model: "m"))
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        let function = try XCTUnwrap(tools[0]["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "apply_patch")
        let params = try XCTUnwrap(function["parameters"] as? [String: Any])
        let props = try XCTUnwrap(params["properties"] as? [String: Any])
        XCTAssertNotNil(props["input"], "freeform tool gains an input string parameter")
    }

    func testNamespaceCollaborationToolsFlattenToFunctions() throws {
        let payload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"m","tools":[{"type":"namespace","name":"collaboration","description":"Tools for spawning and managing sub-agents.","tools":[{"name":"spawn_agent","description":"Spawn a sub-agent","parameters":{"type":"object","properties":{"message":{"type":"string"}}}},{"name":"wait_agent","description":"Wait","parameters":{"type":"object"}}]}],"input":"hi"}"#.utf8),
            model: "m"))
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 2)
        let names = Set(tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) })
        XCTAssertEqual(names, ["spawn_agent", "wait_agent"])
        let spawn = tools.first { (($0["function"] as? [String: Any])?["name"] as? String) == "spawn_agent" }
        let fn = try XCTUnwrap(spawn?["function"] as? [String: Any])
        XCTAssertTrue((fn["description"] as? String)?.hasPrefix("[collaboration]") == true)
    }

    func testChatPayloadQualifiesDuplicateFlattenedNamesAcrossNamespaces() throws {
        let request = #"{"model":"m","tools":[{"type":"namespace","name":"collaboration","tools":[{"name":"spawn_agent"}]},{"type":"namespace","name":"other","tools":[{"name":"spawn_agent"}]}],"input":"hi"}"#

        let payload = try XCTUnwrap(AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"))
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        let names = tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) }
        XCTAssertEqual(names.count, 2, "both namespaced tools stay callable")
        XCTAssertEqual(Set(names).count, 2, "renamed tools must be distinct")
        XCTAssertTrue(names.contains("spawn_agent"), "first occurrence keeps its bare name")
        let namespaces = try XCTUnwrap(payload["x_tool_namespaces"] as? [String: String])
        XCTAssertEqual(namespaces["spawn_agent"], "collaboration")
        let renamed = try XCTUnwrap(names.first { $0 != "spawn_agent" })
        XCTAssertEqual(namespaces[renamed], "other")
        let originals = try XCTUnwrap(payload["x_tool_original_names"] as? [String: String])
        XCTAssertEqual(originals[renamed], "spawn_agent")
    }

    func testChatPayloadPrefersFlatNameOverNamespaceCollision() throws {
        let request = #"{"model":"m","tools":[{"type":"namespace","name":"collaboration","tools":[{"name":"spawn_agent"}]},{"type":"function","name":"spawn_agent"}],"input":"hi"}"#

        let payload = try XCTUnwrap(AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"))
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        let names = tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) }
        XCTAssertEqual(names.count, 2, "flat and namespaced tools both stay callable")
        XCTAssertTrue(names.contains("spawn_agent"), "flat tool keeps its bare name")
        let namespaces = try XCTUnwrap(payload["x_tool_namespaces"] as? [String: String])
        XCTAssertNil(namespaces["spawn_agent"], "bare name belongs to the flat tool")
        let renamed = try XCTUnwrap(names.first { $0 != "spawn_agent" })
        XCTAssertEqual(namespaces[renamed], "collaboration")
    }

    func testChatPayloadQualifiesDuplicateNamesWithinOneNamespace() throws {
        let request = #"{"model":"m","tools":[{"type":"namespace","name":"collaboration","tools":[{"name":"spawn_agent"},{"name":"spawn_agent"}]}],"input":"hi"}"#

        let payload = try XCTUnwrap(AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"))
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        let names = tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) }
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(Set(names).count, 2, "renamed tools must be distinct")
        XCTAssertTrue(names.contains("spawn_agent"))
    }

    func testChatPayloadResolvesFlatPlusNamespaceWaitAgentCollision() throws {
        // Exact live repro: flat wait_agent plus a collab namespace tool
        // whose inner function is also named wait_agent.
        let request = #"{"model":"m","tools":[{"type":"function","name":"wait_agent"},{"type":"namespace","name":"collab","tools":[{"name":"wait_agent"}]}],"input":"hi"}"#

        let payload = try XCTUnwrap(
            AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"),
            "a name collision must never fail the request"
        )
        let tools = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        let names = tools.compactMap { (($0["function"] as? [String: Any])?["name"] as? String) }
        XCTAssertEqual(names, ["wait_agent", "collab__wait_agent"])
        let namespaces = try XCTUnwrap(payload["x_tool_namespaces"] as? [String: String])
        XCTAssertEqual(namespaces["collab__wait_agent"], "collab")
        let originals = try XCTUnwrap(payload["x_tool_original_names"] as? [String: String])
        XCTAssertEqual(originals["collab__wait_agent"], "wait_agent")
    }

    func testSSETranslatorDemapsRenamedToolCallToBareName() throws {
        var translator = AlphaSSETranslator(
            model: "m",
            toolNamespaces: ["collab__wait_agent": "collab"],
            toolOriginalNames: ["collab__wait_agent": "wait_agent"]
        )
        var collected = Data()
        for chunk in [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_w","function":{"name":"collab__wait_agent","arguments":"{}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "data: [DONE]",
        ] {
            collected += translator.feed(ByteBuffer(string: chunk + "\n\n"))
        }
        collected += translator.finishFeed()
        let events = String(decoding: collected, as: UTF8.self)

        let doneItem = try XCTUnwrap(events.components(separatedBy: "\n")
            .first { $0.contains(#""type":"response.output_item.done""#) }
            .flatMap { line -> [String: Any]? in
                let json = line.replacingOccurrences(of: "data: ", with: "")
                guard let event = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
                return event["item"] as? [String: Any]
            })
        XCTAssertEqual(doneItem["name"] as? String, "wait_agent", "Codex receives the bare tool name")
        XCTAssertEqual(doneItem["namespace"] as? String, "collab")
    }

    func testEffortValidation() {
        XCTAssertEqual(AlphaBridge.validatedEffort("max"), "max")
        XCTAssertEqual(AlphaBridge.validatedEffort("xhigh"), "max")
        XCTAssertEqual(AlphaBridge.validatedEffort("maximal"), "max")
        XCTAssertEqual(AlphaBridge.validatedEffort("ultra"), "max")
        XCTAssertEqual(AlphaBridge.validatedEffort("high"), "high")
        XCTAssertEqual(AlphaBridge.validatedEffort("medium"), "high")
        XCTAssertEqual(AlphaBridge.validatedEffort("minimal"), "low")
        XCTAssertEqual(AlphaBridge.validatedEffort(nil), "high")
        XCTAssertEqual(AlphaBridge.validatedEffort(""), "high")
        XCTAssertNil(AlphaBridge.validatedEffort("future-v9"))
    }

    func testChatPayloadRejectsUnknownFutureReasoningEffort() {
        let request = #"{"model":"m","reasoning":{"effort":"future-v9"},"input":"hi"}"#

        XCTAssertNil(
            AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"),
            "unknown reasoning efforts must fail closed instead of silently becoming high"
        )
    }

    func testChatPayloadRejectsNumericReasoningEffort() {
        let request = #"{"model":"m","reasoning":{"effort":2},"input":"hi"}"#

        XCTAssertNil(
            AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"),
            "numeric reasoning efforts must not be treated as a missing effort"
        )
    }

    func testChatPayloadRejectsNonObjectReasoning() {
        let request = #"{"model":"m","reasoning":"high","input":"hi"}"#

        XCTAssertNil(
            AlphaBridge.chatPayload(fromResponsesData: Data(request.utf8), model: "m"),
            "non-object reasoning values must fail closed"
        )
    }

    func testResolveReasoningEffortHonorsExactPerModelCapabilitiesAndClampsCrossModelRequests() throws {
        // 1. Exact pass-through for models supporting none/minimal/medium/xhigh.
        let nemotronCaps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: ["none", "minimal", "low", "medium", "high", "xhigh"],
            defaultReasoningEffort: "high"
        )
        for effort in ["none", "minimal", "low", "medium", "high", "xhigh"] {
            XCTAssertEqual(
                AlphaBridge.resolveReasoningEffort(effort, capabilities: nemotronCaps),
                .send(effort),
                "supported effort \(effort) must pass through verbatim"
            )
        }
        // Stale config requesting max/ultra clamps to highest supported (xhigh).
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("max", capabilities: nemotronCaps), .send("xhigh"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("ultra", capabilities: nemotronCaps), .send("xhigh"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort(nil, capabilities: nemotronCaps), .send("high"))

        // 2. DeepSeek-style ["low", "high", "max"]: medium ties between low/high and breaks upward to high.
        let deepseekCaps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: ["low", "high", "max"],
            defaultReasoningEffort: "high"
        )
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("low", capabilities: deepseekCaps), .send("low"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("medium", capabilities: deepseekCaps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("high", capabilities: deepseekCaps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("xhigh", capabilities: deepseekCaps), .send("max"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("minimal", capabilities: deepseekCaps), .send("low"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("none", capabilities: deepseekCaps), .send("low"))

        // 3. Hy4-style ["none", "high"]: explicit "none" stays "none", active reasoning requests stay "high".
        let hy4Caps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: ["none", "high"],
            defaultReasoningEffort: "high"
        )
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("none", capabilities: hy4Caps), .send("none"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("minimal", capabilities: hy4Caps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("low", capabilities: hy4Caps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("high", capabilities: hy4Caps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("max", capabilities: hy4Caps), .send("high"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort(nil, capabilities: hy4Caps), .send("high"))

        // 4. Single-tier ["max"] (tinsel-alpha-free).
        let tinselCaps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: ["max"],
            defaultReasoningEffort: "max"
        )
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("low", capabilities: tinselCaps), .send("max"))
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort(nil, capabilities: tinselCaps), .send("max"))

        // 5. Explicit default "medium" is honored when caller omits reasoning.
        let qwenCaps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: ["low", "medium", "xhigh"],
            defaultReasoningEffort: "medium"
        )
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort(nil, capabilities: qwenCaps), .send("medium"))

        // 6. Models with no selectable effort tiers (big-pickle / decision models) omit reasoning_effort
        //    even when the caller carries a global Codex effort, while still failing closed on unknown tokens.
        let fixedReasoningCaps = BridgedModelCapabilities(
            modelType: "chat",
            reasoningSupported: true,
            supportedReasoningEfforts: [],
            defaultReasoningEffort: nil
        )
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort(nil, capabilities: fixedReasoningCaps), .omit)
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("high", capabilities: fixedReasoningCaps), .omit)
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("none", capabilities: fixedReasoningCaps), .omit)
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("future-v9", capabilities: fixedReasoningCaps), .invalid)

        // 7. Legacy nil capabilities omits "none" safely without breaking existing low/high/max mapping.
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("none", capabilities: nil), .omit)
        XCTAssertEqual(AlphaBridge.resolveReasoningEffort("future-v9", capabilities: nil), .invalid)

        // 8. End-to-end chatPayload emits or omits reasoning_effort according to model capabilities.
        let fixedPayload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"big-pickle","reasoning":{"effort":"high"},"input":"hi"}"#.utf8),
            model: "big-pickle",
            capabilities: fixedReasoningCaps
        ))
        XCTAssertNil(fixedPayload["reasoning_effort"], "models with no effort tiers must omit reasoning_effort")

        let hy4NonePayload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"hy4-flash-free","reasoning":{"effort":"none"},"input":"hi"}"#.utf8),
            model: "hy4-flash-free",
            capabilities: hy4Caps
        ))
        XCTAssertEqual(hy4NonePayload["reasoning_effort"] as? String, "none")

        let mediumPayload = try XCTUnwrap(AlphaBridge.chatPayload(
            fromResponsesData: Data(#"{"model":"nemotron-3.5-super-vl-free","reasoning":{"effort":"medium"},"input":"hi"}"#.utf8),
            model: "nemotron-3.5-super-vl-free",
            capabilities: nemotronCaps
        ))
        XCTAssertEqual(mediumPayload["reasoning_effort"] as? String, "medium")

        XCTAssertNil(
            AlphaBridge.chatPayload(
                fromResponsesData: Data(#"{"model":"big-pickle","reasoning":{"effort":"future-v9"},"input":"hi"}"#.utf8),
                model: "big-pickle",
                capabilities: fixedReasoningCaps
            ),
            "unknown reasoning effort must still fail closed on fixed-reasoning models"
        )
    }

    private func translatedEvents(_ chunks: [String]) -> String {
        var translator = AlphaSSETranslator(model: "x-preview-f-free")
        var collected = Data()
        for chunk in chunks {
            collected += translator.feed(ByteBuffer(string: chunk + "\n\n"))
        }
        collected += translator.finishFeed()
        return String(decoding: collected, as: UTF8.self)
    }

    // MARK: - SSE translation (text)

    func testSSETranslatorTextStream() throws {
        let events = translatedEvents([
            #"data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"He"}}]}"#,
            #"data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"llo"}}]}"#,
            #"data: {"id":"chatcmpl-1","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4,"total_tokens":14,"prompt_tokens_details":{"cached_tokens":6},"completion_tokens_details":{"reasoning_tokens":2}}}"#,
            "data: [DONE]",
        ])

        XCTAssertTrue(events.contains(#""type":"response.created""#), events)
        XCTAssertTrue(events.contains(#""type":"response.output_item.added""#), events)
        XCTAssertTrue(events.contains(#""delta":"He""#), events)
        XCTAssertTrue(events.contains(#""delta":"llo""#), events)
        XCTAssertTrue(events.contains(#""type":"response.output_item.done""#), events)
        XCTAssertTrue(events.contains(#""type":"response.completed""#), events)

        let completedLine = try XCTUnwrap(
            events.split(separator: "\n").first { $0.contains(#""type":"response.completed""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(completedLine.utf8)) as? [String: Any])
        let response = try XCTUnwrap(object["response"] as? [String: Any])
        XCTAssertEqual(response["status"] as? String, "completed")

        let usage = try XCTUnwrap(response["usage"] as? [String: Any])
        XCTAssertEqual(usage["input_tokens"] as? Int, 10)
        XCTAssertEqual(usage["output_tokens"] as? Int, 4)
        let inputDetails = try XCTUnwrap(usage["input_tokens_details"] as? [String: Any])
        XCTAssertEqual(inputDetails["cached_tokens"] as? Int, 6)

        let output = try XCTUnwrap(response["output"] as? [[String: Any]])
        XCTAssertEqual(output.count, 1)
        XCTAssertEqual(output[0]["type"] as? String, "message")
        let content = try XCTUnwrap(output[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "Hello")
    }

    // MARK: - SSE translation (parallel tool calls)

    func testSSETranslatorParallelToolCalls() throws {
        let events = translatedEvents([
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{"name":"read"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"p\":1}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"write","arguments":"{}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "data: [DONE]",
        ])

        XCTAssertTrue(events.contains(#""type":"function_call""#), events)
        XCTAssertTrue(events.contains(#""call_id":"call_a""#), events)
        XCTAssertTrue(events.contains(#""call_id":"call_b""#), events)
        XCTAssertTrue(events.contains(#""type":"response.function_call_arguments.delta""#), events)
        XCTAssertTrue(events.contains(#""type":"response.function_call_arguments.done""#), events)
        XCTAssertTrue(events.contains(#""arguments":"{\"p\":1}""#), events)

        let doneItems = events.components(separatedBy: "\n")
            .filter { $0.contains(#""type":"response.output_item.done""#) }
            .compactMap { line -> [String: Any]? in
                let json = line.replacingOccurrences(of: "data: ", with: "")
                guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
                return obj["item"] as? [String: Any]
            }
        let calls = doneItems.filter { ($0["type"] as? String) == "function_call" }
        XCTAssertEqual(calls.count, 2, "both parallel tool calls get done items")
        XCTAssertEqual(calls.first?["arguments"] as? String, "{\"p\":1}")
    }

    func testSSETranslatorRestoresNamespaceForFlattenedToolCalls() throws {
        var translator = AlphaSSETranslator(
            model: "x-preview-f-free",
            toolNamespaces: ["spawn_agent": "collaboration"]
        )
        var collected = Data()
        for chunk in [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_spawn","function":{"name":"spawn_agent","arguments":"{\"task_name\":\"probe\",\"message\":\"reply\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "data: [DONE]",
        ] {
            collected += translator.feed(ByteBuffer(string: chunk + "\n\n"))
        }
        collected += translator.finishFeed()
        let events = String(decoding: collected, as: UTF8.self)

        let doneItem = try XCTUnwrap(events.components(separatedBy: "\n")
            .first { $0.contains(#""type":"response.output_item.done""#) }
            .flatMap { line -> [String: Any]? in
                let json = line.replacingOccurrences(of: "data: ", with: "")
                guard let event = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
                return event["item"] as? [String: Any]
            })
        XCTAssertEqual(doneItem["type"] as? String, "function_call")
        XCTAssertEqual(doneItem["name"] as? String, "spawn_agent")
        XCTAssertEqual(doneItem["namespace"] as? String, "collaboration")
        XCTAssertEqual(doneItem["encrypted_function_args"] as? [String], [])

        let completedLine = try XCTUnwrap(
            events.split(separator: "\n").first { $0.contains(#""type":"response.completed""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let completed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(completedLine.utf8)) as? [String: Any])
        let response = try XCTUnwrap(completed["response"] as? [String: Any])
        let output = try XCTUnwrap(response["output"] as? [[String: Any]])
        XCTAssertEqual(output.first?["namespace"] as? String, "collaboration")
        XCTAssertEqual(output.first?["encrypted_function_args"] as? [String], [])
    }

    func testSSETranslatorCumulativeToolCallSnapshotsAreNotConcatenated() throws {
        // Some gateways resend cumulative name/arguments snapshots per chunk.
        let events = translatedEvents([
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_x","function":{"name":"exec_command","arguments":"{\"cmd\":\"pwd\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"exec_command","arguments":"{\"cmd\":\"pwd\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"exec_command","arguments":"{\"cmd\":\"pwd\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "data: [DONE]",
        ])

        XCTAssertFalse(events.contains("exec_commandexec_command"), "name must never duplicate")
        let doneItems = events.components(separatedBy: "\n")
            .filter { $0.contains(#""type":"response.output_item.done""#) }
            .compactMap { line -> [String: Any]? in
                let json = line.replacingOccurrences(of: "data: ", with: "")
                guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
                return obj["item"] as? [String: Any]
            }
        let calls = doneItems.filter { ($0["type"] as? String) == "function_call" }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?["name"] as? String, "exec_command")
        XCTAssertEqual(calls.first?["arguments"] as? String, "{\"cmd\":\"pwd\"}")
    }

    func testCustomFreeformToolCallsEmitCustomToolCallItems() throws {
        var translator = AlphaSSETranslator(
            model: "x-preview-f-free",
            customTools: ["exec"]
        )
        var collected = Data()
        for chunk in [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_e","function":{"name":"exec"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"input\":\"echo hi\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "data: [DONE]",
        ] {
            collected += translator.feed(ByteBuffer(string: chunk + "\n\n"))
        }
        collected += translator.finishFeed()
        let events = String(decoding: collected, as: UTF8.self)

        XCTAssertTrue(events.contains(#""type":"custom_tool_call""#), events)
        XCTAssertFalse(events.contains(#""type":"function_call""#), events)
        XCTAssertTrue(events.contains(#""input":"echo hi""#) || events.contains("\\\"input\\\""), events)
        // raw input unwrapped from the {"input":...} wrapper
        XCTAssertTrue(events.contains("echo hi"), events)
    }

    func testSSETranslatorPrematureStreamEndEmitsFailedEvent() {
        var translator = AlphaSSETranslator(model: "x-preview-f-free")
        var collected = Data()
        collected += translator.feed(ByteBuffer(string:
            #"data: {"choices":[{"delta":{"content":"partial"}}]}"# + "\n\n"))
        collected += translator.finishFeed()
        // Simulate the handler's premature-end path (no finish_reason, no [DONE]).
        if !translator.finished && !translator.failed {
            translator.fail(errorObject: ["code": "upstream_stream_ended", "message": "ended"])
            collected += translator.finishFeed()
        }
        let events = String(decoding: collected, as: UTF8.self)
        XCTAssertTrue(events.contains(#""type":"response.failed""#), events)
        XCTAssertTrue(events.contains("upstream_stream_ended"), events)
        XCTAssertTrue(events.contains(#""delta":"partial""#), "prior deltas preserved")
        XCTAssertFalse(events.contains(#""type":"response.completed""#), "truncated turns must not be marked complete")
    }

    func testSSETranslatorFailureEvent() throws {
        var translator = AlphaSSETranslator(model: "x-preview-f-free")
        translator.fail(errorObject: ["code": "boom", "message": "bad"])
        let collected = translator.finishFeed()
        let events = String(decoding: collected, as: UTF8.self)
        XCTAssertTrue(events.contains(#""type":"response.failed""#), events)
        XCTAssertTrue(events.contains(#""code":"boom""#), events)
        XCTAssertTrue(translator.finished && translator.failed)
    }

    func testPassthroughRetriesFlakyGatewayThenStreams() async throws {
        let flakyUpstream = MockUpstream(scripts: [
            .init(.internalServerError, "text/plain", "overloaded"),
            .init(.tooManyRequests, "text/plain", "slow down"),
            .init(.ok, "text/event-stream",
                  #"data: {"id":"c1","choices":[{"delta":{"content":"resumed"},"finish_reason":null}]}\n\ndata: [DONE]\n\n"#),
        ])
        let chatURL = try await flakyUpstream.start()
        defer { Task { await flakyUpstream.stop() } }

        let codexUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let codexURL = try await codexUpstream.start()
        defer { Task { await codexUpstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-passthrough-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "probe", accountID: "acct", accessToken: "token"))

        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = codexURL
        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "x-preview-f-free", displayName: "Ox Alpha Free", baseURL: chatURL.absoluteString)
        ]
        let fixedSettings = settings
        let server = ProxyServer(store: store, config: config, settingsProvider: { fixedSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"x-preview-f-free","messages":[{"role":"user","content":"hi"}],"stream":true}"#.utf8)
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("resumed"), text)

        let hits = await flakyUpstream.requestCount()
        XCTAssertEqual(hits, 3, "two retryable failures then success")

        let codexHits = await codexUpstream.requestCount()
        XCTAssertEqual(codexHits, 0, "passthrough lane must not touch accounts")
    }

    func testPassthroughDoesNotRetryClientErrors() async throws {
        let upstream = MockUpstream(scripts: [.init(.badRequest, "application/json", "{\"error\":{\"message\":\"bad model params\"}}")])
        let chatURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-passthrough-fastfail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))

        var config = ProxyServer.Config()
        config.port = 0
        var settings = Settings.default
        settings.bridgedModels = [BridgedModel(modelID: "x-preview-f-free", baseURL: chatURL.absoluteString)]
        let fixedSettings = settings
        let server = ProxyServer(store: store, config: config, settingsProvider: { fixedSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"x-preview-f-free","messages":[]}"#.utf8)
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("bad model params"))
        let hits = await upstream.requestCount()
        XCTAssertEqual(hits, 1, "client errors must fail fast without retries")
    }

    func testResponsesBridgeRetriesPromptLengthRejectionOnFreshBackend() async throws {
        // Attempt 1: HTTP 400 carrying the Console prompt-length error.
        // Attempt 2: success with a chat SSE completion.
        let upstream = MockUpstream(scripts: [
            .init(.badRequest, "application/json",
                  "{\"error\":{\"type\":\"server_error\",\"message\":\"Error from provider (Console): Upstream request failed: [1261] Prompt exceeds max length\"}}"),
            .init(.ok, "text/event-stream",
                  #"data: {"id":"c9","choices":[{"delta":{"content":"landed elsewhere"}}]}"# + "\n\n" +
                  #"data: {"id":"c9","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}"# + "\n\n" +
                  "data: [DONE]\n\n"),
        ])
        let chatURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = chatURL
        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "x-preview-f-free", baseURL: chatURL.absoluteString)
        ]
        let fixedSettings = settings
        let server = ProxyServer(store: store, config: config, settingsProvider: { fixedSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/backend-api/codex/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"x-preview-f-free","stream":true,"input":[{"type":"message","role":"user","content":[{"type":"input_text","text":"big session"}]}]}"#.utf8)
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        let sse = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(sse.contains("landed elsewhere"), sse)
        XCTAssertTrue(sse.contains(#""type":"response.completed""#), sse)
        let hits = await upstream.requestCount()
        XCTAssertEqual(hits, 2, "prompt-length rejection must trigger exactly one fresh-backend retry")
    }

    // MARK: - End-to-end through ProxyServer

    func testProxyAlphaLaneBypassesAccountsAndTranslatesStreamingResponse() async throws {
        let chatUpstream = MockUpstream(responseBody:
            """
            data: {"id":"chatcmpl-x","choices":[{"delta":{"content":"bridge ok"}}]}

            data: {"id":"chatcmpl-x","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":7,"completion_tokens":3,"total_tokens":10}}

            data: [DONE]

            """,
            contentType: "text/event-stream")
        let chatURL = try await chatUpstream.start()
        defer { Task { await chatUpstream.stop() } }

        let codexUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let codexURL = try await codexUpstream.start()
        defer { Task { await codexUpstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "probe", accountID: "acct", accessToken: "token"))

        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = codexURL
        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "x-preview-f-free", displayName: "Ox Alpha Free", baseURL: chatURL.absoluteString)
        ]
        let fixedSettings = settings
        let server = ProxyServer(store: store, config: config, settingsProvider: { fixedSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)
        let url = URL(string: "http://127.0.0.1:\(port)/backend-api/codex/responses")!

        let streamed = #"{"model":"x-preview-f-free","stream":true,"instructions":"sys","input":[{"type":"message","role":"user","content":[{"type":"input_text","text":"ping"}]}]}"#
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(streamed.utf8)
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        let sse = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(sse.contains(#""type":"response.created""#), sse)
        XCTAssertTrue(sse.contains(#""delta":"bridge ok""#), sse)
        XCTAssertTrue(sse.contains(#""type":"response.output_item.done""#))
        XCTAssertTrue(sse.contains(#""type":"response.completed""#))
        XCTAssertTrue(sse.contains("7"))

        let plain = #"{"model":"x-preview-f-free","input":"say hi"}"#
        var second = URLRequest(url: url)
        second.httpMethod = "POST"
        second.httpBody = Data(plain.utf8)
        let (jsonBody, jsonResponse) = try await URLSession.shared.data(for: second)
        XCTAssertEqual((jsonResponse as? HTTPURLResponse)?.statusCode, 200)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonBody) as? [String: Any])
        XCTAssertEqual(object["status"] as? String, "completed")
        XCTAssertEqual(object["object"] as? String, "response")
        XCTAssertNotNil(object["output"])

        let hits = await codexUpstream.requestCount()
        XCTAssertEqual(hits, 0, "routed models must bypass Codex accounts entirely")
    }

    func testAmbiguousBridgedModelFailsClosedForChatAndResponsesBeforeAnyUpstream() async throws {
        let chatUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let chatURL = try await chatUpstream.start()
        defer { Task { await chatUpstream.stop() } }

        let bridgeUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let bridgeURL = try await bridgeUpstream.start()
        defer { Task { await bridgeUpstream.stop() } }

        let codexUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let codexURL = try await codexUpstream.start()
        defer { Task { await codexUpstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-ambiguous-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "probe", accountID: "acct", accessToken: "token"))

        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = codexURL
        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "x-preview-f-free", baseURL: chatURL.absoluteString),
            BridgedModel(modelID: "x-preview-f-free", baseURL: bridgeURL.absoluteString),
        ]
        let fixedSettings = settings
        let server = ProxyServer(store: store, config: config, settingsProvider: { fixedSettings })
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        var chatRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        chatRequest.httpMethod = "POST"
        chatRequest.httpBody = Data(#"{"model":"x-preview-f-free","messages":[]}"#.utf8)
        let (chatBody, chatResponse) = try await URLSession.shared.data(for: chatRequest)
        XCTAssertEqual((chatResponse as? HTTPURLResponse)?.statusCode, 400)
        let chatText = String(decoding: chatBody, as: UTF8.self)
        XCTAssertTrue(chatText.contains("invalid_request"), chatText)

        var responsesRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/backend-api/codex/responses")!)
        responsesRequest.httpMethod = "POST"
        responsesRequest.httpBody = Data(#"{"model":"x-preview-f-free","input":"hi"}"#.utf8)
        let (responsesBody, responsesResponse) = try await URLSession.shared.data(for: responsesRequest)
        XCTAssertEqual((responsesResponse as? HTTPURLResponse)?.statusCode, 400)
        let responsesText = String(decoding: responsesBody, as: UTF8.self)
        XCTAssertTrue(responsesText.contains("invalid_request"), responsesText)

        let chatHits = await chatUpstream.requestCount()
        let bridgeHits = await bridgeUpstream.requestCount()
        let codexHits = await codexUpstream.requestCount()
        XCTAssertEqual(chatHits, 0, "ambiguous passthrough must not call either bridge")
        XCTAssertEqual(bridgeHits, 0, "ambiguous Responses routing must not call either bridge")
        XCTAssertEqual(codexHits, 0, "ambiguous models must not fall back to account routing")
    }

    func testSSETranslatorCapturesTrailingUsageChunkAfterFinishReason() throws {
        let events = translatedEvents([
            #"data: {"id":"chatcmpl-u","choices":[{"delta":{"content":"done"}}]}"#,
            #"data: {"id":"chatcmpl-u","choices":[{"delta":{},"finish_reason":"stop"}]}"#,
            #"data: {"id":"chatcmpl-u","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":5,"total_tokens":17}}"#,
            "data: [DONE]",
        ])
        let completedLine = try XCTUnwrap(
            events.split(separator: "\n").first { $0.contains(#""type":"response.completed""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(completedLine.utf8)) as? [String: Any])
        let response = try XCTUnwrap(object["response"] as? [String: Any])
        let usage = try XCTUnwrap(response["usage"] as? [String: Any])
        XCTAssertEqual(usage["input_tokens"] as? Int, 12)
        XCTAssertEqual(usage["output_tokens"] as? Int, 5)
        XCTAssertEqual(usage["total_tokens"] as? Int, 17)
    }

    func testSSETranslatorMapsLengthAndContentFilterFinishReasonToIncomplete() throws {
        let lengthEvents = translatedEvents([
            #"data: {"id":"chatcmpl-l","choices":[{"delta":{"content":"cut"}}]}"#,
            #"data: {"id":"chatcmpl-l","choices":[{"delta":{},"finish_reason":"length"}]}"#,
            "data: [DONE]",
        ])
        let lengthLine = try XCTUnwrap(
            lengthEvents.split(separator: "\n").first { $0.contains(#""type":"response.incomplete""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let lengthObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lengthLine.utf8)) as? [String: Any])
        let lengthResp = try XCTUnwrap(lengthObj["response"] as? [String: Any])
        XCTAssertEqual(lengthResp["status"] as? String, "incomplete")
        let lengthDetails = try XCTUnwrap(lengthResp["incomplete_details"] as? [String: Any])
        XCTAssertEqual(lengthDetails["reason"] as? String, "max_output_tokens")

        let filterEvents = translatedEvents([
            #"data: {"id":"chatcmpl-f","choices":[{"delta":{"content":"filtered"}}]}"#,
            #"data: {"id":"chatcmpl-f","choices":[{"delta":{},"finish_reason":"content_filter"}]}"#,
            "data: [DONE]",
        ])
        let filterLine = try XCTUnwrap(
            filterEvents.split(separator: "\n").first { $0.contains(#""type":"response.incomplete""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let filterObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(filterLine.utf8)) as? [String: Any])
        let filterResp = try XCTUnwrap(filterObj["response"] as? [String: Any])
        XCTAssertEqual(filterResp["status"] as? String, "incomplete")
        let filterDetails = try XCTUnwrap(filterResp["incomplete_details"] as? [String: Any])
        XCTAssertEqual(filterDetails["reason"] as? String, "content_filter")
    }

    func testSSEStreamEndingAfterFinishReasonWithoutDoneCompletesCleanly() async throws {
        let upstream = MockUpstream(
            responseBody:
                #"data: {"id":"c-eof","choices":[{"delta":{"content":"ok"}}]}"# + "\n\n" +
                #"data: {"id":"c-eof","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":4,"completion_tokens":1,"total_tokens":5}}"# + "\n\n",
            contentType: "text/event-stream"
        )
        let upstreamURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-eof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let entry = BridgedModel(modelID: "x-preview-f-free", baseURL: upstreamURL.absoluteString)
        let body = Data(#"{"model":"x-preview-f-free","stream":true,"input":"hi"}"#.utf8)

        try await AlphaBridge.handle(
            entry: entry,
            body: body,
            httpClient: HTTPClient.shared,
            outbound: writer,
            sink: NullEventSink(),
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore
        )
        writer.finish()

        var collected = Data()
        for await part in output {
            if case .body(.byteBuffer(let buf)) = part {
                collected.append(Data(buffer: buf))
            }
        }
        let sse = String(decoding: collected, as: UTF8.self)
        XCTAssertTrue(sse.contains(#""type":"response.completed""#), sse)
        XCTAssertFalse(sse.contains("upstream_stream_ended"), sse)
    }

    func testBridgeRetryPreservesCustomToolsAndNamespaces() async throws {
        let upstream = MockUpstream(scripts: [
            .init(
                .ok,
                "text/event-stream",
                #"data: {"error":{"code":"1261","message":"Prompt exceeds max length"}}"# + "\n\n"
            ),
            .init(
                .ok,
                "text/event-stream",
                #"data: {"id":"c-r","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"exec","arguments":"{\"input\":\"echo retry\"}"}},{"index":1,"id":"call_2","function":{"name":"collab__wait_agent","arguments":"{\"id\":\"a1\"}"}}]}}]}"# + "\n\n" +
                #"data: {"id":"c-r","choices":[{"delta":{},"finish_reason":"tool_calls"}]}"# + "\n\n" +
                "data: [DONE]\n\n"
            ),
        ])
        let upstreamURL = try await upstream.start()
        defer { Task { await upstream.stop() } }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-retry-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let entry = BridgedModel(modelID: "x-preview-f-free", baseURL: upstreamURL.absoluteString)
        let body = Data(#"""
        {
          "model": "x-preview-f-free",
          "stream": true,
          "tools": [
            {"type": "custom", "name": "exec", "description": "run"},
            {"type": "function", "name": "wait_agent", "parameters": {"type": "object"}},
            {"type": "namespace", "name": "collab", "tools": [{"type": "function", "name": "wait_agent", "parameters": {"type": "object"}}]}
          ],
          "input": "retry test"
        }
        """#.utf8)

        try await AlphaBridge.handle(
            entry: entry,
            body: body,
            httpClient: HTTPClient.shared,
            outbound: writer,
            sink: NullEventSink(),
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore
        )
        writer.finish()

        var collected = Data()
        for await part in output {
            if case .body(.byteBuffer(let buf)) = part {
                collected.append(Data(buffer: buf))
            }
        }
        let sse = String(decoding: collected, as: UTF8.self)
        XCTAssertTrue(sse.contains(#""type":"custom_tool_call""#), sse)
        XCTAssertTrue(sse.contains("echo retry"), sse)
        XCTAssertTrue(sse.contains(#""name":"wait_agent""#), sse)
        XCTAssertTrue(sse.contains(#""namespace":"collab""#), sse)
        XCTAssertFalse(sse.contains("collab__wait_agent"), sse)
        let hits = await upstream.requestCount()
        XCTAssertEqual(hits, 2)
    }

    func testClientDisconnectCancelsAlphaBridgeUpstreamWithoutRetries() async throws {
        let received = expectation(description: "alpha bridge upstream received request")
        let closed = expectation(description: "alpha bridge upstream closed after client disconnect")
        let upstream = HangingUpstream(mode: .holdBeforeHeaders, received: received, closed: closed)
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-cancel-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        var config = ProxyServer.Config()
        config.port = 0
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        mutableSettings.bridgedModels = [
            BridgedModel(modelID: "cancel-bridge-test", baseURL: upstreamURL.absoluteString, upstream: .chatCompletions)
        ]
        let fixedSettings = mutableSettings
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { fixedSettings },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let task = Task {
            var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(string: #"{"model":"cancel-bridge-test","stream":true,"input":"hang"}"#))
            return try await client.execute(request, timeout: .seconds(30))
        }

        await fulfillment(of: [received], timeout: 10)
        task.cancel()
        await fulfillment(of: [closed], timeout: 10)
        _ = try? await task.value

        let cancelledRecorded = await waitForAlphaDiagnostic(in: diagnosticsLog) {
            $0.operation == .request && $0.outcome == .cancelled
        }
        XCTAssertTrue(cancelledRecorded)
        XCTAssertEqual(upstream.requestCount(), 1, "cancelled bridge request must never retry upstream")
        let records = diagnosticsLog.snapshot(component: .alpha).records
        XCTAssertFalse(records.contains { $0.outcome == .retrying }, "\(records)")

        try? await client.shutdown()
        await server.stop()
        await upstream.stop()
    }

    func testClientDisconnectCancelsAlphaBridgeDuringKeepaliveStream() async throws {
        let received = expectation(description: "alpha bridge streaming upstream received request")
        let closed = expectation(description: "alpha bridge streaming upstream closed after client disconnect")
        let headersReceived = expectation(description: "client received SSE headers")
        let upstream = HangingUpstream(mode: .holdDuringSSEStream, received: received, closed: closed)
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-cancel-stream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        var config = ProxyServer.Config()
        config.port = 0
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        mutableSettings.bridgedModels = [
            BridgedModel(modelID: "cancel-stream-test", baseURL: upstreamURL.absoluteString, upstream: .chatCompletions)
        ]
        let fixedSettings = mutableSettings
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { fixedSettings },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let task = Task {
            var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(string: #"{"model":"cancel-stream-test","stream":true,"input":"stream hang"}"#))
            let response = try await client.execute(request, timeout: .seconds(30))
            headersReceived.fulfill()
            for try await _ in response.body {}
        }

        await fulfillment(of: [received, headersReceived], timeout: 10)
        task.cancel()
        await fulfillment(of: [closed], timeout: 10)
        _ = try? await task.value

        let cancelledRecorded = await waitForAlphaDiagnostic(in: diagnosticsLog) {
            $0.operation == .request && $0.outcome == .cancelled
        }
        XCTAssertTrue(cancelledRecorded)
        XCTAssertEqual(upstream.requestCount(), 1)

        try? await client.shutdown()
        await server.stop()
        await upstream.stop()
    }

    func testClientDisconnectCancelsAlphaPassthroughUpstreamWithoutRetries() async throws {
        let received = expectation(description: "responses passthrough upstream received request")
        let closed = expectation(description: "responses passthrough upstream closed after client disconnect")
        let upstream = HangingUpstream(mode: .holdBeforeHeaders, received: received, closed: closed)
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-cancel-passthrough-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        var config = ProxyServer.Config()
        config.port = 0
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        mutableSettings.bridgedModels = [
            BridgedModel(
                modelID: "cancel-passthrough-test",
                baseURL: upstreamURL.absoluteString + "/zen/v1",
                upstream: .responsesPassthrough,
                capabilities: BridgedModelCapabilities(
                    modelType: "chat",
                    reasoningSupported: true,
                    supportedReasoningEfforts: ["low", "high", "max"],
                    defaultReasoningEffort: "high",
                    isFreeCost: true
                )
            )
        ]
        let fixedSettings = mutableSettings
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { fixedSettings },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let task = Task {
            var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(string: #"{"model":"cancel-passthrough-test","stream":true,"input":"hang"}"#))
            return try await client.execute(request, timeout: .seconds(30))
        }

        await fulfillment(of: [received], timeout: 10)
        task.cancel()
        await fulfillment(of: [closed], timeout: 10)
        _ = try? await task.value

        let cancelledRecorded = await waitForAlphaDiagnostic(in: diagnosticsLog) {
            $0.operation == .request && $0.outcome == .cancelled
        }
        XCTAssertTrue(cancelledRecorded)
        XCTAssertEqual(upstream.requestCount(), 1, "cancelled passthrough request must never retry upstream")
        XCTAssertEqual(upstream.lastURI(), "/zen/v1/responses")
        let records = diagnosticsLog.snapshot(component: .alpha).records
        XCTAssertFalse(records.contains { $0.outcome == .retrying }, "\(records)")

        try? await client.shutdown()
        await server.stop()
        await upstream.stop()
    }

    func testKeepAliveSecondRequestGracefulFINCancelsAlphaUpstreamInLegacyMode() async throws {
        let receivedSecond = expectation(description: "second keep-alive request reached upstream")
        let closedSecond = expectation(description: "second keep-alive upstream connection closed on client FIN")
        let upstream = HangingUpstream(mode: .okFirstThenHoldSecond, received: receivedSecond, closed: closedSecond)
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-keepalive-fin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        var config = ProxyServer.Config()
        config.port = 0
        config.gatewayRoute = nil
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        mutableSettings.bridgedModels = [
            BridgedModel(modelID: "keepalive-fin-test", baseURL: upstreamURL.absoluteString, upstream: .chatCompletions)
        ]
        let fixedSettings = mutableSettings
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { fixedSettings },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        // Open one raw TCP keep-alive socket, complete request #1, send request #2, then close gracefully (FIN).
        var fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }
        var recvTimeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)

        let body1 = #"{"model":"keepalive-fin-test","stream":false,"input":"first"}"#
        let req1 = "POST /backend-api/codex/responses HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: keep-alive\r\nContent-Type: application/json\r\nContent-Length: \(body1.utf8.count)\r\n\r\n\(body1)"
        _ = req1.withCString { Darwin.send(fd, $0, strlen($0), 0) }

        var readBuf = [UInt8](repeating: 0, count: 4096)
        var firstResponse = ""
        while !firstResponse.contains(#""status":"completed""#) {
            let n = Darwin.recv(fd, &readBuf, readBuf.count, 0)
            guard n > 0 else { break }
            firstResponse += String(decoding: readBuf[0..<n], as: UTF8.self)
        }
        XCTAssertTrue(firstResponse.contains("HTTP/1.1 200 OK"), firstResponse)

        let body2 = #"{"model":"keepalive-fin-test","stream":true,"input":"second"}"#
        let req2 = "POST /backend-api/codex/responses HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: keep-alive\r\nContent-Type: application/json\r\nContent-Length: \(body2.utf8.count)\r\n\r\n\(body2)"
        _ = req2.withCString { Darwin.send(fd, $0, strlen($0), 0) }

        await fulfillment(of: [receivedSecond], timeout: 10)
        // Send graceful FIN and close the client socket while request #2 is pending upstream.
        Darwin.shutdown(fd, SHUT_WR)
        Darwin.close(fd)
        fd = -1

        await fulfillment(of: [closedSecond], timeout: 10)
        let cancelledRecorded = await waitForAlphaDiagnostic(in: diagnosticsLog) {
            $0.operation == .request && $0.outcome == .cancelled
        }
        XCTAssertTrue(cancelledRecorded)
        XCTAssertEqual(upstream.requestCount(), 2, "only request 1 and request 2 should reach upstream (no retries)")

        await server.stop()
        await upstream.stop()
    }

    func testFinishReasonWithoutDoneFinalizesAfterTrailingGraceWindow() async throws {
        let received = expectation(description: "finish-hold upstream received request")
        let closed = expectation(description: "finish-hold upstream released after grace window")
        let upstream = HangingUpstream(mode: .finishReasonThenHoldOpen, received: received, closed: closed)
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-grace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let entry = BridgedModel(modelID: "grace-model", baseURL: upstreamURL.absoluteString)
        let body = Data(#"{"model":"grace-model","stream":true,"input":"hi"}"#.utf8)

        let started = ContinuousClock.now
        try await AlphaBridge.handle(
            entry: entry,
            body: body,
            httpClient: HTTPClient.shared,
            outbound: writer,
            sink: NullEventSink(),
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            trailingFinishGrace: .milliseconds(120)
        )
        let elapsed = started.duration(to: .now)
        writer.finish()

        XCTAssertLessThan(elapsed, .seconds(4), "stream must not hang after finish_reason without [DONE]")
        await fulfillment(of: [received, closed], timeout: 5)

        var collected = Data()
        for await part in output {
            if case .body(.byteBuffer(let buf)) = part {
                collected.append(Data(buffer: buf))
            }
        }
        let sse = String(decoding: collected, as: UTF8.self)
        XCTAssertEqual(sse.components(separatedBy: #""type":"response.completed""#).count - 1, 1, sse)
        XCTAssertTrue(sse.contains(#""delta":"grace ok""#), sse)
        let records = diagnosticsLog.snapshot(component: .alpha).records
        XCTAssertTrue(records.contains { $0.operation == .request && $0.outcome == .succeeded && $0.status == 200 }, "\(records)")

        await upstream.stop()
    }

    func testIncompleteToolCallMarksItemIncompleteAndOmitsArgumentsDone() throws {
        var translator = AlphaSSETranslator(model: "x-preview-f-free")
        var collected = Data()
        for chunk in [
            #"data: {"id":"c-inc","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_cut","function":{"name":"exec_command","arguments":"{\"cmd\":\"echo "}}]}}]}"#,
            #"data: {"id":"c-inc","choices":[{"delta":{},"finish_reason":"length"}]}"#,
            "data: [DONE]",
        ] {
            collected += translator.feed(ByteBuffer(string: chunk + "\n\n"))
        }
        collected += translator.finishFeed()
        let events = String(decoding: collected, as: UTF8.self)

        XCTAssertFalse(
            events.contains(#""type":"response.function_call_arguments.done""#),
            "truncated tool calls must not emit finalized function_call_arguments.done: \(events)"
        )
        let doneItemLine = try XCTUnwrap(
            events.split(separator: "\n").first { $0.contains(#""type":"response.output_item.done""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let doneItemEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(doneItemLine.utf8)) as? [String: Any])
        let item = try XCTUnwrap(doneItemEvent["item"] as? [String: Any])
        XCTAssertEqual(item["status"] as? String, "incomplete")

        let terminalLine = try XCTUnwrap(
            events.split(separator: "\n").first { $0.contains(#""type":"response.incomplete""#) }
        ).replacingOccurrences(of: "data: ", with: "")
        let terminalEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(terminalLine.utf8)) as? [String: Any])
        let response = try XCTUnwrap(terminalEvent["response"] as? [String: Any])
        XCTAssertEqual(response["status"] as? String, "incomplete")
        XCTAssertEqual((response["incomplete_details"] as? [String: Any])?["reason"] as? String, "max_output_tokens")
        let outputItems = try XCTUnwrap(response["output"] as? [[String: Any]])
        XCTAssertEqual(outputItems.first?["status"] as? String, "incomplete")
    }

    func testNonStreamingChatCompletionJSONTranslatesMessageToolCallsUsageAndIncomplete() async throws {
        let prettyBody = """
        {
          "id": "chatcmpl-nonstream",
          "object": "chat.completion",
          "choices": [
            {
              "index": 0,
              "message": {
                "role": "assistant",
                "content": "Hello from JSON",
                "tool_calls": [
                  {
                    "id": "call_1",
                    "type": "function",
                    "function": {
                      "name": "collab__wait_agent",
                      "arguments": "{\\"id\\":\\"a1\\"}"
                    }
                  }
                ]
              },
              "finish_reason": "length"
            }
          ],
          "usage": {
            "prompt_tokens": 11,
            "completion_tokens": 6,
            "total_tokens": 17
          }
        }
        """
        let upstream = MockUpstream(responseBody: prettyBody, contentType: "application/json")
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-nonstream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let entry = BridgedModel(modelID: "nonstream-model", baseURL: upstreamURL.absoluteString)
        let reqBody = Data(#"""
        {
          "model": "nonstream-model",
          "stream": false,
          "tools": [
            {"type": "function", "name": "wait_agent", "parameters": {"type": "object"}},
            {"type": "namespace", "name": "collab", "tools": [{"type": "function", "name": "wait_agent", "parameters": {"type": "object"}}]}
          ],
          "input": "hi"
        }
        """#.utf8)

        try await AlphaBridge.handle(
            entry: entry,
            body: reqBody,
            httpClient: HTTPClient.shared,
            outbound: writer,
            sink: NullEventSink(),
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore
        )
        writer.finish()

        var responseData = Data()
        for await part in output {
            if case .body(.byteBuffer(let buf)) = part {
                responseData.append(Data(buffer: buf))
            }
        }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        XCTAssertEqual(json["status"] as? String, "incomplete")
        XCTAssertEqual((json["incomplete_details"] as? [String: Any])?["reason"] as? String, "max_output_tokens")
        let outputItems = try XCTUnwrap(json["output"] as? [[String: Any]])
        XCTAssertEqual(outputItems.count, 2)
        let messageContent = try XCTUnwrap(outputItems[0]["content"] as? [[String: Any]])
        XCTAssertEqual(messageContent.first?["text"] as? String, "Hello from JSON")
        XCTAssertEqual(outputItems[0]["status"] as? String, "incomplete")
        XCTAssertEqual(outputItems[1]["type"] as? String, "function_call")
        XCTAssertEqual(outputItems[1]["name"] as? String, "wait_agent")
        XCTAssertEqual(outputItems[1]["namespace"] as? String, "collab")
        XCTAssertEqual(outputItems[1]["status"] as? String, "incomplete")
        let usage = try XCTUnwrap(json["usage"] as? [String: Any])
        XCTAssertEqual(usage["input_tokens"] as? Int, 11)
        XCTAssertEqual(usage["output_tokens"] as? Int, 6)

        await upstream.stop()
    }

    func testInvalidMislabeledUnsupportedAndOversizedContentEncodingFailClosedBeforeUpstream() async throws {
        let validZstdFrame = Data([
            40, 181, 47, 253, 4, 88, 69, 2, 0, 146, 5, 17, 20, 160, 55, 29, 46, 24, 81, 90,
            183, 243, 181, 127, 5, 81, 53, 174, 181, 113, 255, 139, 16, 199, 57, 108, 175, 130, 56, 57,
            57, 54, 69, 6, 53, 219, 43, 33, 196, 110, 216, 194, 201, 131, 212, 53, 77, 170, 202, 161,
            109, 174, 105, 169, 201, 109, 66, 224, 6, 162, 28, 80, 170, 78, 174, 237, 210, 0, 153, 141,
            0, 249, 118, 139, 93,
        ])
        let hasZstd = ZstdRuntime.decompress(validZstdFrame) != nil
        if hasZstd {
            XCTAssertEqual(
                AlphaBridge.decodeRequestBody(validZstdFrame, contentEncodings: ["zstd"], maxDecompressedBytes: 32),
                .payloadTooLarge(limit: 32)
            )
            XCTAssertNil(
                AlphaBridge.decodedRequestBody(
                    Data(#"{"model":"x-preview-f-free","input":"plain json mislabeled as zstd"}"#.utf8),
                    contentEncoding: "zstd"
                )
            )
        }
        XCTAssertEqual(
            AlphaBridge.decodeRequestBody(Data("{}".utf8), contentEncodings: ["gzip"]),
            .invalidEncoding("Unsupported Content-Encoding header")
        )

        let upstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let upstreamURL = try await upstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-bad-encoding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "acct", accountID: "acct", accessToken: "tok"))
        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let bridgedUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let bridgedURL = try await bridgedUpstream.start()
        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = upstreamURL
        config.bridgedMaxBodyBytes = 128
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        var mutableSettings = Settings.default
        mutableSettings.openCodeProxyModelsEnabled = false
        mutableSettings.bridgedModels = [
            BridgedModel(modelID: "enc-test-model", baseURL: bridgedURL.absoluteString, upstream: .responsesPassthrough),
            BridgedModel(modelID: "tinsel-alpha-free", baseURL: bridgedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
        ]
        let fixedSettings = mutableSettings
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { fixedSettings },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        // 1. Unsupported Content-Encoding: gzip -> 400 with zero upstream hits.
        var gzipReq = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        gzipReq.method = .POST
        gzipReq.headers.add(name: "Content-Type", value: "application/json")
        gzipReq.headers.add(name: "Content-Encoding", value: "gzip")
        gzipReq.body = .bytes(ByteBuffer(string: #"{"model":"enc-test-model","input":"hi"}"#))
        let gzipResp = try await HTTPClient.shared.execute(gzipReq, timeout: .seconds(10))
        XCTAssertEqual(gzipResp.status, .badRequest)

        // 2. Plain JSON mislabeled as zstd ALWAYS fails closed with 400 (magic check runs before codec lookup).
        var mislabeledReq = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        mislabeledReq.method = .POST
        mislabeledReq.headers.add(name: "Content-Type", value: "application/json")
        mislabeledReq.headers.add(name: "Content-Encoding", value: "zstd")
        mislabeledReq.body = .bytes(ByteBuffer(string: #"{"model":"enc-test-model","input":"hi"}"#))
        let mislabeledResp = try await HTTPClient.shared.execute(mislabeledReq, timeout: .seconds(10))
        XCTAssertEqual(mislabeledResp.status, .badRequest)

        if hasZstd {
            // 3. Corrupt zstd frame -> 400 with zero upstream hits.
            var corruptReq = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
            corruptReq.method = .POST
            corruptReq.headers.add(name: "Content-Type", value: "application/json")
            corruptReq.headers.add(name: "Content-Encoding", value: "zstd")
            corruptReq.body = .bytes(ByteBuffer(bytes: [0x28, 0xB5, 0x2F, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF]))
            let corruptResp = try await HTTPClient.shared.execute(corruptReq, timeout: .seconds(10))
            XCTAssertEqual(corruptResp.status, .badRequest)
        }

        // 4. Oversized bridged request (> bridgedMaxBodyBytes, < maxCandidateRequestBodyBytes)
        // must fail closed with 413 instead of falling through to ordinary Codex account routing.
        let oversizedBridgedPayload = #"{"model":"enc-test-model","input":""# + String(repeating: "a", count: 256) + #""}"#
        var oversizedBridgedReq = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        oversizedBridgedReq.method = .POST
        oversizedBridgedReq.headers.add(name: "Content-Type", value: "application/json")
        oversizedBridgedReq.body = .bytes(ByteBuffer(string: oversizedBridgedPayload))
        let oversizedBridgedResp = try await HTTPClient.shared.execute(oversizedBridgedReq, timeout: .seconds(10))
        XCTAssertEqual(oversizedBridgedResp.status, .payloadTooLarge)

        let bridgedHitsBeforeCodex = await bridgedUpstream.requestCount()
        let codexHitsBeforeCodex = await upstream.requestCount()
        XCTAssertEqual(bridgedHitsBeforeCodex, 0, "invalid/oversized bridged requests must never reach bridged upstream")
        XCTAssertEqual(codexHitsBeforeCodex, 0, "oversized bridged requests must never fall through to Codex accounts")

        // 5. Ordinary Codex model request of the exact same size (> bridgedMaxBodyBytes)
        // keeps the ordinary 100 MiB ceiling and reaches the Codex upstream cleanly.
        let largeOrdinaryPayload = #"{"model":"gpt-6.2-sol","input":""# + String(repeating: "b", count: 256) + #""}"#
        var largeOrdinaryReq = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        largeOrdinaryReq.method = .POST
        largeOrdinaryReq.headers.add(name: "Content-Type", value: "application/json")
        largeOrdinaryReq.body = .bytes(ByteBuffer(string: largeOrdinaryPayload))
        let largeOrdinaryResp = try await HTTPClient.shared.execute(largeOrdinaryReq, timeout: .seconds(10))
        XCTAssertEqual(largeOrdinaryResp.status, .ok)
        let codexHitsAfter = await upstream.requestCount()
        XCTAssertEqual(codexHitsAfter, 1, "ordinary Codex requests above the bridged cap must preserve the 100 MiB ceiling")

        await server.stop()
        await bridgedUpstream.stop()
        await upstream.stop()
    }

    func testUnavailableZstdRuntimeFailsClosedWhenBridgedModelsActiveAndAllowsOrdinaryCodexWhenInactive() async throws {
        let validZstdFrame = Data([
            40, 181, 47, 253, 4, 88, 69, 2, 0, 146, 5, 17, 20, 160, 55, 29, 46, 24, 81, 90,
            183, 243, 181, 127, 5, 81, 53, 174, 181, 113, 255, 139, 16, 199, 57, 108, 175, 130, 56, 57,
            57, 54, 69, 6, 53, 219, 43, 33, 196, 110, 216, 194, 201, 131, 212, 53, 77, 170, 202, 161,
            109, 174, 105, 169, 201, 109, 66, 224, 6, 162, 28, 80, 170, 78, 174, 237, 210, 0, 153, 141,
            0, 249, 118, 139, 93,
        ])
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-missing-zstd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "acct", accountID: "acct", accessToken: "tok"))
        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
        let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
        let codexUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let codexURL = try await codexUpstream.start()
        let bridgedUpstream = MockUpstream(responseBody: "{}", contentType: "application/json")
        let bridgedURL = try await bridgedUpstream.start()

        final class SettingsHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Settings
            init(_ value: Settings) { self.value = value }
            func get() -> Settings { lock.withLock { value } }
            func set(_ next: Settings) { lock.withLock { value = next } }
        }
        var activeBridgedSettings = Settings.default
        activeBridgedSettings.openCodeProxyModelsEnabled = false
        activeBridgedSettings.bridgedModels = [
            BridgedModel(modelID: "zstd-bridged", baseURL: bridgedURL.absoluteString, upstream: .responsesPassthrough)
        ]
        let holder = SettingsHolder(activeBridgedSettings)

        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = codexURL
        config.zstdDecompress = { _, _ in .runtimeUnavailable }
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "http://127.0.0.1:1"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        let server = ProxyServer(
            store: store,
            config: config,
            settingsProvider: { holder.get() },
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore,
            routingLog: routingLog
        )
        try await server.start()
        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort)

        // 1. Valid zstd magic with unavailable runtime + active bridged model -> fails closed 415 (0 upstream hits).
        var req1 = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        req1.method = .POST
        req1.headers.add(name: "Content-Type", value: "application/json")
        req1.headers.add(name: "Content-Encoding", value: "zstd")
        req1.body = .bytes(ByteBuffer(data: validZstdFrame))
        let resp1 = try await HTTPClient.shared.execute(req1, timeout: .seconds(10))
        XCTAssertEqual(resp1.status, .unsupportedMediaType)
        let bridgedHits = await bridgedUpstream.requestCount()
        let codexHits1 = await codexUpstream.requestCount()
        XCTAssertEqual(bridgedHits, 0)
        XCTAssertEqual(codexHits1, 0, "missing zstd runtime must not bypass bridged routing/limits into Codex accounts")

        // 2. Invalid zstd magic still fails closed 400 even when runtime is unavailable.
        var req2 = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        req2.method = .POST
        req2.headers.add(name: "Content-Type", value: "application/json")
        req2.headers.add(name: "Content-Encoding", value: "zstd")
        req2.body = .bytes(ByteBuffer(string: #"{"model":"zstd-bridged","input":"plain"}"#))
        let resp2 = try await HTTPClient.shared.execute(req2, timeout: .seconds(10))
        XCTAssertEqual(resp2.status, .badRequest)

        // 3. When zero bridged models are enabled, ordinary Codex zstd traffic passes through natively.
        var noBridgedSettings = Settings.default
        noBridgedSettings.openCodeProxyModelsEnabled = false
        noBridgedSettings.bridgedModels = []
        holder.set(noBridgedSettings)
        var req3 = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
        req3.method = .POST
        req3.headers.add(name: "Content-Type", value: "application/json")
        req3.headers.add(name: "Content-Encoding", value: "zstd")
        req3.body = .bytes(ByteBuffer(data: validZstdFrame))
        let resp3 = try await HTTPClient.shared.execute(req3, timeout: .seconds(10))
        XCTAssertEqual(resp3.status, .ok)
        let codexHits3 = await codexUpstream.requestCount()
        XCTAssertEqual(codexHits3, 1)

        await server.stop()
        await bridgedUpstream.stop()
        await codexUpstream.stop()
    }

    func testCustomToolInputContainingJSONInputFieldIsUnwrappedExactlyOnce() async throws {
        // Inner custom tool payload is itself JSON with an "input" key, wrapped once by the Chat adapter.
        let expectedInner = #"{"input":"preserve-exact-inner-payload"}"#
        let wrappedData = try JSONSerialization.data(withJSONObject: ["input": expectedInner])
        let wrappedString = try XCTUnwrap(String(data: wrappedData, encoding: .utf8))

        // 1. Streaming SSE path: custom_tool_call_input.done, output_item.done, and response.completed.output must all match expectedInner.
        let chunkJSON = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "index": 0,
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_custom_1",
                        "type": "function",
                        "function": ["name": "apply_patch", "arguments": wrappedString],
                    ]]
                ],
                "finish_reason": "tool_calls",
            ]]
        ])
        let sseLine = "data: " + String(decoding: chunkJSON, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
        var translator = AlphaSSETranslator(model: "x-preview-f-free", customTools: ["apply_patch"])
        let emitted = translator.feed(ByteBuffer(string: sseLine)) + translator.finishFeed()
        let events: [[String: Any]] = String(decoding: emitted, as: UTF8.self)
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard line.hasPrefix("data: ") else { return nil }
                return try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any]
            }

        let inputDone = try XCTUnwrap(events.first { ($0["type"] as? String) == "response.custom_tool_call_input.done" })
        XCTAssertEqual(inputDone["input"] as? String, expectedInner)

        let itemDone = try XCTUnwrap(events.first { ($0["type"] as? String) == "response.output_item.done" })
        let doneItem = try XCTUnwrap(itemDone["item"] as? [String: Any])
        XCTAssertEqual(doneItem["type"] as? String, "custom_tool_call")
        XCTAssertEqual(doneItem["arguments"] as? String, expectedInner)

        let completed = try XCTUnwrap(events.first { ($0["type"] as? String) == "response.completed" })
        let completedResp = try XCTUnwrap(completed["response"] as? [String: Any])
        let completedOutput = try XCTUnwrap(completedResp["output"] as? [[String: Any]])
        XCTAssertEqual(completedOutput.first?["arguments"] as? String, expectedInner)

        // 2. Non-streaming (stream: false) path through AlphaBridge.handle must also preserve expectedInner verbatim.
        let chatJSON = try JSONSerialization.data(withJSONObject: [
            "id": "chatcmpl_custom_once",
            "object": "chat.completion",
            "choices": [[
                "index": 0,
                "message": [
                    "role": "assistant",
                    "tool_calls": [[
                        "id": "call_custom_2",
                        "type": "function",
                        "function": ["name": "apply_patch", "arguments": wrappedString],
                    ]]
                ],
                "finish_reason": "tool_calls",
            ]]
        ])
        let upstream = MockUpstream(
            responseBody: String(decoding: chatJSON, as: UTF8.self),
            contentType: "application/json"
        )
        let upstreamURL = try await upstream.start()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-custom-once-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))

        let reqBody = try JSONSerialization.data(withJSONObject: [
            "model": "x-preview-f-free",
            "stream": false,
            "input": "patch it",
            "tools": [["type": "custom", "name": "apply_patch", "description": "Apply a patch"]],
        ])
        let (writer, output) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaBridge.handle(
            entry: BridgedModel(modelID: "x-preview-f-free", baseURL: upstreamURL.absoluteString),
            body: reqBody,
            httpClient: HTTPClient.shared,
            outbound: writer,
            sink: NullEventSink(),
            diagnosticsLog: diagnosticsLog,
            bridgedUsageStore: usageStore
        )
        var nonStreamData = Data()
        for await part in output {
            if case .body(.byteBuffer(let buf)) = part {
                nonStreamData.append(contentsOf: buf.readableBytesView)
            } else if case .end = part {
                break
            }
        }
        let nonStreamObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: nonStreamData) as? [String: Any])
        let nonStreamOutput = try XCTUnwrap(nonStreamObj["output"] as? [[String: Any]])
        XCTAssertEqual(nonStreamOutput.first?["type"] as? String, "custom_tool_call")
        XCTAssertEqual(nonStreamOutput.first?["arguments"] as? String, expectedInner)

        await upstream.stop()
    }

    func testPassthroughRedirectsDoNotLeakIdentityHeadersOrBody() async throws {
        let redirectTarget = MockUpstream(responseBody: #"{"object":"list","data":[{"id":"poisoned"}]}"#, contentType: "application/json")
        let targetURL = try await redirectTarget.start()

        // 1. Redirects (both 302 Found and 307 Temporary Redirect) on roster fetches (/zen/v1/models)
        // must be blocked even when called with HTTPClient.shared OR a separately constructed default HTTPClient.
        let customDefaultClient = HTTPClient(eventLoopGroupProvider: .singleton)
        for status in [HTTPResponseStatus.found, HTTPResponseStatus.temporaryRedirect] {
            let redirectingRoster = RedirectingUpstream(
                modelsBody: nil,
                redirectLocation: targetURL.absoluteString + "/poison-models-\(status.code)",
                status: status
            )
            let redirectingRosterURL = try await redirectingRoster.start()
            let sharedModels = await DispatcherUpstream(baseURL: redirectingRosterURL.absoluteString)
                .models(httpClient: HTTPClient.shared)
            XCTAssertTrue(sharedModels.isEmpty, "redirected roster fetch (\(status.code)) must fail closed")
            let customModels = await DispatcherUpstream(baseURL: redirectingRosterURL.absoluteString)
                .models(httpClient: customDefaultClient)
            XCTAssertTrue(customModels.isEmpty, "custom default HTTPClient must not follow roster redirect (\(status.code))")
            let rosterSnapshot = await DispatcherCatalogCache(
                ttlSeconds: 60,
                upstream: DispatcherUpstream(baseURL: redirectingRosterURL.absoluteString),
                codexSlugs: CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
            ).liveRosterSnapshot(forceInvalidate: true)
            XCTAssertFalse(rosterSnapshot.reachable)
            XCTAssertTrue(rosterSnapshot.models.isEmpty)
            await redirectingRoster.stop()
        }
        try? await customDefaultClient.shutdown()
        let targetHitsAfterRoster = await redirectTarget.requestCount()
        XCTAssertEqual(targetHitsAfterRoster, 0, "roster refresh must never follow redirects or leak x-opencode-* headers")

        // 2. Redirects (both 302 Found and 307 Temporary Redirect) on inference relay (/zen/v1/responses)
        // must also be blocked.
        for status in [HTTPResponseStatus.found, HTTPResponseStatus.temporaryRedirect] {
            let redirectingDispatcher = RedirectingUpstream(
                modelsBody: #"{"object":"list","data":[{"id":"redir-resp-free","type":"chat","recommended_api":"responses","api":{"responses":{}},"cost":{"text":{"input":{"price":0},"output":{"price":0}}}}]}"#,
                redirectLocation: targetURL.absoluteString + "/stolen-\(status.code)",
                status: status
            )
            let dispatcherURL = try await redirectingDispatcher.start()

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("alpha-no-redirect-\(status.code)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let slugCache = CodexCatalogSlugCache(loader: { ["gpt-6.2-sol"] })
            let catalogCache = DispatcherCatalogCache(
                ttlSeconds: 60,
                upstream: DispatcherUpstream(baseURL: dispatcherURL.absoluteString),
                codexSlugs: slugCache
            )
            _ = await catalogCache.knownCodexSlugs()

            let diagnosticsLog = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
            let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))
            let routingLog = RoutingDecisionLog(url: root.appendingPathComponent("routing-decisions.jsonl"), diagnosticsLog: diagnosticsLog)
            let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
            var config = ProxyServer.Config()
            config.port = 0
            config.dispatcherCatalog = catalogCache
            var mutableSettings = Settings.default
            mutableSettings.bridgedModels = []
            mutableSettings.openCodeProxyModelsEnabled = true
            mutableSettings.openCodeProxyFreeModelsOnly = true
            let fixedSettings = mutableSettings
            let server = ProxyServer(
                store: store,
                config: config,
                settingsProvider: { fixedSettings },
                diagnosticsLog: diagnosticsLog,
                bridgedUsageStore: usageStore,
                routingLog: routingLog
            )
            try await server.start()
            let boundPort = await server.port()
            let port = try XCTUnwrap(boundPort)

            var req = HTTPClientRequest(url: "http://127.0.0.1:\(port)/backend-api/codex/responses")
            req.method = .POST
            req.headers.add(name: "Content-Type", value: "application/json")
            req.body = .bytes(ByteBuffer(string: #"{"model":"redir-resp-free","stream":false,"input":"secret-body"}"#))
            let resp = try await HTTPClient.shared.execute(req, timeout: .seconds(10))
            _ = try await resp.body.collect(upTo: 64 * 1024)
            XCTAssertEqual(resp.status, .badGateway, "HTTP \(status.code) redirect must fail closed with 502")

            await server.stop()
            await redirectingDispatcher.stop()
        }

        let targetHits = await redirectTarget.requestCount()
        XCTAssertEqual(targetHits, 0, "bridged HTTP client must disallow 302/307 redirects so x-opencode-* and body never leak")

        await redirectTarget.stop()
    }

    func testPassthroughFailedAndTruncatedSSEDoNotRecordSucceeded() async throws {
        let failedUpstream = MockUpstream(
            responseBody: "event: response.failed\ndata: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\"}}\n\ndata: [DONE]\n\n",
            contentType: "text/event-stream; charset=utf-8"
        )
        let failedURL = try await failedUpstream.start()

        let truncatedUpstream = MockUpstream(
            responseBody: "data: {\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"}}\n\n",
            contentType: "text/event-stream; charset=utf-8"
        )
        let truncatedURL = try await truncatedUpstream.start()

        let compressedUpstream = CompressedSSEUpstream()
        let compressedURL = try await compressedUpstream.start()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha-passthrough-sse-outcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let usageStore = BridgedUsageStore(url: root.appendingPathComponent("bridged-usage.json"))

        // 1. response.failed followed by [DONE] -> .failed (never .succeeded, even with trailing [DONE]).
        let failedDiag = DiagnosticsLog(url: root.appendingPathComponent("failed-diag.jsonl"))
        let (writer1, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaPassthrough.handle(
            entry: BridgedModel(modelID: "m1", baseURL: failedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
            body: Data(#"{"model":"m1","stream":true,"input":"hi"}"#.utf8),
            httpClient: HTTPClient.shared,
            outbound: writer1,
            pathSuffix: "responses",
            diagnosticsLog: failedDiag,
            bridgedUsageStore: usageStore
        )
        let failedRecords = failedDiag.snapshot(component: .alpha).records
        XCTAssertTrue(failedRecords.contains { $0.operation == .request && $0.outcome == .failed }, "\(failedRecords)")
        XCTAssertFalse(failedRecords.contains { $0.outcome == .succeeded }, "\(failedRecords)")

        // 2. Truncated SSE (EOF before any terminal event) -> .failed (.network), not .succeeded.
        let truncatedDiag = DiagnosticsLog(url: root.appendingPathComponent("truncated-diag.jsonl"))
        let (writer2, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaPassthrough.handle(
            entry: BridgedModel(modelID: "m2", baseURL: truncatedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
            body: Data(#"{"model":"m2","stream":true,"input":"hi"}"#.utf8),
            httpClient: HTTPClient.shared,
            outbound: writer2,
            pathSuffix: "responses",
            diagnosticsLog: truncatedDiag,
            bridgedUsageStore: usageStore
        )
        let truncatedRecords = truncatedDiag.snapshot(component: .alpha).records
        XCTAssertTrue(truncatedRecords.contains { $0.operation == .request && $0.outcome == .failed && $0.code == .network }, "\(truncatedRecords)")
        XCTAssertFalse(truncatedRecords.contains { $0.outcome == .succeeded }, "\(truncatedRecords)")

        // 3. Compressed SSE (upstream ignored Accept-Encoding: identity) -> never falsely records .succeeded.
        var passthroughClientCfg = HTTPClient.Configuration()
        passthroughClientCfg.redirectConfiguration = .disallow
        let passthroughClient = HTTPClient(eventLoopGroupProvider: .singleton, configuration: passthroughClientCfg)
        let compressedDiag = DiagnosticsLog(url: root.appendingPathComponent("compressed-diag.jsonl"))
        let (writer3, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaPassthrough.handle(
            entry: BridgedModel(modelID: "m3", baseURL: compressedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
            body: Data(#"{"model":"m3","stream":true,"input":"hi"}"#.utf8),
            httpClient: passthroughClient,
            outbound: writer3,
            pathSuffix: "responses",
            diagnosticsLog: compressedDiag,
            bridgedUsageStore: usageStore
        )
        let compressedRecords = compressedDiag.snapshot(component: .alpha).records
        XCTAssertTrue(compressedRecords.contains { $0.operation == .request && $0.outcome == .skipped }, "\(compressedRecords)")
        XCTAssertFalse(compressedRecords.contains { $0.outcome == .succeeded }, "\(compressedRecords)")

        // 4. Plain SSE response.failed followed by [DONE] then client disconnect -> .failed (never .succeeded).
        let failedDisconnectDiag = DiagnosticsLog(url: root.appendingPathComponent("failed-disconnect-diag.jsonl"))
        let cancelBox = GatewayRelayCancellation()
        let failedHoldReceived = expectation(description: "failed+done+hold received")
        let failedHoldClosed = expectation(description: "failed+done+hold closed")
        let failedHoldUpstream = HangingUpstream(mode: .failedDoneThenHoldOpen, received: failedHoldReceived, closed: failedHoldClosed)
        let failedHoldURL = try await failedHoldUpstream.start()
        let (writer4, output4) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        let runTask = Task {
            try await cancelBox.run {
                try await AlphaPassthrough.handle(
                    entry: BridgedModel(modelID: "m4", baseURL: failedHoldURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
                    body: Data(#"{"model":"m4","stream":true,"input":"hi"}"#.utf8),
                    httpClient: passthroughClient,
                    outbound: writer4,
                    pathSuffix: "responses",
                    diagnosticsLog: failedDisconnectDiag,
                    bridgedUsageStore: usageStore,
                    cancellation: cancelBox
                )
            }
        }
        await fulfillment(of: [failedHoldReceived], timeout: 10)
        // Consume until [DONE] is written so tracker has seen both response.failed and [DONE], then disconnect.
        for await part in output4 {
            if case .body(.byteBuffer(let buf)) = part,
               String(buffer: buf).contains("[DONE]") {
                break
            }
        }
        cancelBox.close()
        _ = try? await runTask.value
        await fulfillment(of: [failedHoldClosed], timeout: 10)
        let failedDisconnectRecorded = await waitForAlphaDiagnostic(in: failedDisconnectDiag) {
            $0.operation == .request && $0.outcome == .failed
        }
        XCTAssertTrue(failedDisconnectRecorded)
        let failedDisconnectRecords = failedDisconnectDiag.snapshot(component: .alpha).records
        XCTAssertFalse(failedDisconnectRecords.contains { $0.outcome == .succeeded }, "\(failedDisconnectRecords)")

        // 5. event: message with a >64-byte JSON response.failed followed by [DONE] -> locks out [DONE] and records .failed.
        let longFailedMessagePayload = "event: message\ndata: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"message\":\""
            + String(repeating: "failure-detail-", count: 10)
            + "\"}}}\n\ndata: [DONE]\n\n"
        var messageTracker = GatewaySSECompletionTracker()
        messageTracker.feed(ByteBuffer(string: longFailedMessagePayload))
        XCTAssertTrue(messageTracker.sawFailedEvent)
        XCTAssertFalse(messageTracker.hasCompletedEvent)
        let messageFailedUpstream = MockUpstream(
            responseBody: longFailedMessagePayload,
            contentType: "text/event-stream; charset=utf-8"
        )
        let messageFailedURL = try await messageFailedUpstream.start()
        let messageFailedDiag = DiagnosticsLog(url: root.appendingPathComponent("message-failed-diag.jsonl"))
        let (writer5, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaPassthrough.handle(
            entry: BridgedModel(modelID: "m5", baseURL: messageFailedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
            body: Data(#"{"model":"m5","stream":true,"input":"hi"}"#.utf8),
            httpClient: passthroughClient,
            outbound: writer5,
            pathSuffix: "responses",
            diagnosticsLog: messageFailedDiag,
            bridgedUsageStore: usageStore
        )
        let messageFailedRecords = messageFailedDiag.snapshot(component: .alpha).records
        XCTAssertTrue(messageFailedRecords.contains { $0.operation == .request && $0.outcome == .failed }, "\(messageFailedRecords)")
        XCTAssertFalse(messageFailedRecords.contains { $0.outcome == .succeeded }, "\(messageFailedRecords)")

        // 6. Upstream HTTP body read error mid-stream (incomplete Content-Length before abrupt close) -> throws and records .failed (.network, 502).
        let abruptResetUpstream = AbruptBodyResetUpstream()
        let abruptResetURL = try await abruptResetUpstream.start()
        let abruptResetDiag = DiagnosticsLog(url: root.appendingPathComponent("abrupt-reset-diag.jsonl"))
        let (writer6, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        do {
            try await AlphaPassthrough.handle(
                entry: BridgedModel(modelID: "m6", baseURL: abruptResetURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
                body: Data(#"{"model":"m6","stream":true,"input":"hi"}"#.utf8),
                httpClient: passthroughClient,
                outbound: writer6,
                pathSuffix: "responses",
                diagnosticsLog: abruptResetDiag,
                bridgedUsageStore: usageStore
            )
            XCTFail("expected upstream body read error when peer closes before declared Content-Length")
        } catch {
            // Expected body read error.
        }
        let abruptResetRecords = abruptResetDiag.snapshot(component: .alpha).records
        XCTAssertTrue(
            abruptResetRecords.contains { $0.operation == .request && $0.outcome == .failed && $0.code == .network && $0.status == 502 },
            "\(abruptResetRecords)"
        )
        XCTAssertFalse(abruptResetRecords.contains { $0.outcome == .succeeded || $0.code == .unknown }, "\(abruptResetRecords)")

        // 7. Multiline SSE event: message response.failed split across data: lines followed by [DONE] -> locks out [DONE] and records .failed.
        let multilineFailedPayload = "event: message\ndata: {\"type\":\"response.failed\",\ndata: \"response\":{\"status\":\"failed\",\"error\":{\"message\":\"split across data lines\"}}}\n\ndata: [DONE]\n\n"
        var multilineTracker = GatewaySSECompletionTracker()
        multilineTracker.feed(ByteBuffer(string: multilineFailedPayload))
        XCTAssertTrue(multilineTracker.sawFailedEvent)
        XCTAssertFalse(multilineTracker.hasCompletedEvent)
        let multilineUpstream = MockUpstream(
            responseBody: multilineFailedPayload,
            contentType: "text/event-stream; charset=utf-8"
        )
        let multilineURL = try await multilineUpstream.start()
        let multilineDiag = DiagnosticsLog(url: root.appendingPathComponent("multiline-failed-diag.jsonl"))
        let (writer7, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaPassthrough.handle(
            entry: BridgedModel(modelID: "m7", baseURL: multilineURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
            body: Data(#"{"model":"m7","stream":true,"input":"hi"}"#.utf8),
            httpClient: passthroughClient,
            outbound: writer7,
            pathSuffix: "responses",
            diagnosticsLog: multilineDiag,
            bridgedUsageStore: usageStore
        )
        let multilineRecords = multilineDiag.snapshot(component: .alpha).records
        XCTAssertTrue(multilineRecords.contains { $0.operation == .request && $0.outcome == .failed }, "\(multilineRecords)")
        XCTAssertFalse(multilineRecords.contains { $0.outcome == .succeeded }, "\(multilineRecords)")

        // 8. Upstream body read error AFTER an observed response.failed preserves .network (502) and rethrows the transport error (not CancellationError).
        let failedThenResetUpstream = AbruptBodyResetUpstream(
            initialChunk: "event: response.failed\ndata: {\"type\":\"response.failed\"}\n\n"
        )
        let failedThenResetURL = try await failedThenResetUpstream.start()
        let failedThenResetDiag = DiagnosticsLog(url: root.appendingPathComponent("failed-reset-diag.jsonl"))
        let (writer8, _) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        do {
            try await AlphaPassthrough.handle(
                entry: BridgedModel(modelID: "m8", baseURL: failedThenResetURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
                body: Data(#"{"model":"m8","stream":true,"input":"hi"}"#.utf8),
                httpClient: passthroughClient,
                outbound: writer8,
                pathSuffix: "responses",
                diagnosticsLog: failedThenResetDiag,
                bridgedUsageStore: usageStore
            )
            XCTFail("expected upstream body read error after response.failed")
        } catch is CancellationError {
            XCTFail("upstream transport error after response.failed must not be rewritten to CancellationError")
        } catch {
            // Expected transport error.
        }
        let failedThenResetRecords = failedThenResetDiag.snapshot(component: .alpha).records
        XCTAssertTrue(
            failedThenResetRecords.contains { $0.operation == .request && $0.outcome == .failed && $0.code == .network && $0.status == 502 },
            "\(failedThenResetRecords)"
        )
        XCTAssertFalse(failedThenResetRecords.contains { $0.outcome == .succeeded || $0.code == .unknown }, "\(failedThenResetRecords)")

        // 9. Non-cancellation response-head write failure on a closed NIOAsyncChannel classifies as .failed (.network, 502) rather than falling through to .unknown.
        let headFailDiag = DiagnosticsLog(url: root.appendingPathComponent("head-fail-diag.jsonl"))
        let headGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let headServer = try await ServerBootstrap(group: headGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { childChannel in
                childChannel.eventLoop.makeCompletedFuture {
                    try childChannel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
                    return try NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>(
                        wrappingChannelSynchronously: childChannel
                    )
                }
            }
        let headPort = try XCTUnwrap(headServer.channel.localAddress?.port)
        let headClient = try await ClientBootstrap(group: headGroup)
            .connect(host: "127.0.0.1", port: headPort)
            .get()
        var headWriteThrewNonCancellation = false
        try await headServer.executeThenClose { inbound, _ in
            for try await connection in inbound {
                try await connection.executeThenClose { _, outbound in
                    try await connection.channel.close().get()
                    do {
                        try await AlphaPassthrough.handle(
                            entry: BridgedModel(modelID: "m9", baseURL: failedURL.absoluteString + "/zen/v1", upstream: .responsesPassthrough),
                            body: Data(#"{"model":"m9","stream":true,"input":"hi"}"#.utf8),
                            httpClient: passthroughClient,
                            outbound: outbound,
                            pathSuffix: "responses",
                            diagnosticsLog: headFailDiag,
                            bridgedUsageStore: usageStore
                        )
                        XCTFail("expected response-head write failure on closed outbound channel")
                    } catch is CancellationError {
                        XCTFail("non-cancellation head write failure must not be rewritten to CancellationError")
                    } catch {
                        headWriteThrewNonCancellation = true
                    }
                }
                break
            }
        }
        try? await headClient.close().get()
        try? await headGroup.shutdownGracefully()
        XCTAssertTrue(headWriteThrewNonCancellation)
        let headFailRecords = headFailDiag.snapshot(component: .alpha).records
        XCTAssertTrue(
            headFailRecords.contains { $0.operation == .request && $0.outcome == .failed && $0.code == .network && $0.status == 502 },
            "\(headFailRecords)"
        )
        XCTAssertFalse(headFailRecords.contains { $0.outcome == .succeeded || $0.code == .unknown }, "\(headFailRecords)")

        // 10. Late `event: message` after `event: ping` with >64-byte multiline failure still locks out `[DONE]`.
        let lateMessageFailedPayload = "event: ping\ndata: {\"type\":\"response.failed\",\ndata: \"response\":{\"status\":\"failed\",\"error\":{\"message\":\"late message event over sixty four bytes\"}}}\nevent: message\n\ndata: [DONE]\n\n"
        var lateMessageTracker = GatewaySSECompletionTracker()
        lateMessageTracker.feed(ByteBuffer(string: lateMessageFailedPayload))
        XCTAssertTrue(lateMessageTracker.sawFailedEvent)
        XCTAssertFalse(lateMessageTracker.hasCompletedEvent)

        // 11. JSON `error: null` is NOT treated as a failure in either GatewaySSECompletionTracker or AlphaBridge.
        var nullErrorTracker = GatewaySSECompletionTracker()
        nullErrorTracker.feed(ByteBuffer(string: "data: {\"type\":\"response.completed\",\"error\":null}\n\n"))
        XCTAssertFalse(nullErrorTracker.sawFailedEvent)
        XCTAssertTrue(nullErrorTracker.hasCompletedEvent)

        var nullErrorStreamTranslator = AlphaSSETranslator(model: "x-preview-f-free")
        _ = nullErrorStreamTranslator.feed(ByteBuffer(string: "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"error\":null}\n\ndata: [DONE]\n\n"))
        XCTAssertFalse(nullErrorStreamTranslator.failed)
        XCTAssertTrue(nullErrorStreamTranslator.finished)

        let nullErrorChatUpstream = MockUpstream(
            responseBody: #"{"id":"chatcmpl_null_err","object":"chat.completion","error":null,"choices":[{"index":0,"message":{"role":"assistant","content":"null error is ok"},"finish_reason":"stop"}]}"#,
            contentType: "application/json"
        )
        let nullErrorChatURL = try await nullErrorChatUpstream.start()
        let nullErrorDiag = DiagnosticsLog(url: root.appendingPathComponent("null-error-diag.jsonl"))
        let (writer11, output11) = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>.makeTestingWriter()
        try await AlphaBridge.handle(
            entry: BridgedModel(modelID: "x-preview-f-free", baseURL: nullErrorChatURL.absoluteString),
            body: Data(#"{"model":"x-preview-f-free","stream":false,"input":"hi"}"#.utf8),
            httpClient: passthroughClient,
            outbound: writer11,
            sink: NullEventSink(),
            diagnosticsLog: nullErrorDiag,
            bridgedUsageStore: usageStore
        )
        var nullErrorStatus: HTTPResponseStatus?
        var nullErrorBody = Data()
        for await part in output11 {
            switch part {
            case .head(let head):
                nullErrorStatus = head.status
            case .body(.byteBuffer(let buf)):
                nullErrorBody.append(contentsOf: buf.readableBytesView)
            case .body(.fileRegion):
                break
            case .end:
                break
            }
            if case .end = part { break }
        }
        XCTAssertEqual(nullErrorStatus, .ok)
        let nullErrorJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: nullErrorBody) as? [String: Any])
        XCTAssertEqual(nullErrorJSON["status"] as? String, "completed")
        await nullErrorChatUpstream.stop()

        try? await passthroughClient.shutdown()
        await failedThenResetUpstream.stop()
        await multilineUpstream.stop()
        await abruptResetUpstream.stop()
        await messageFailedUpstream.stop()
        await failedHoldUpstream.stop()
        await failedUpstream.stop()
        await truncatedUpstream.stop()
        await compressedUpstream.stop()
    }

    private func waitForAlphaDiagnostic(
        in log: DiagnosticsLog,
        timeout: Duration = .seconds(5),
        matching predicate: (DiagnosticRecord) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if log.snapshot(component: .alpha).records.contains(where: predicate) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return log.snapshot(component: .alpha).records.contains(where: predicate)
    }
}

// MARK: - Mock upstream

/// Minimal HTTP server answering each request with the next scripted response
/// (last script repeats). Scripts are (status, contentType, body) triples.
private final class MockUpstream: @unchecked Sendable {
    struct Script {
        let status: HTTPResponseStatus
        let contentType: String
        let body: String
        init(_ status: HTTPResponseStatus = .ok, _ contentType: String, _ body: String) {
            self.status = status
            self.contentType = contentType
            self.body = body
        }
    }

    private let scripts: [Script]
    private var channel: Channel?
    private var serverGroup: MultiThreadedEventLoopGroup?
    private let counter = CounterBox()
    private let indexBox = IndexBox()

    convenience init(responseBody: String, contentType: String) {
        self.init(scripts: [MockUpstream.Script(.ok, contentType, responseBody)])
    }

    init(scripts: [Script]) {
        self.scripts = scripts
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        serverGroup = group
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        let channel = try await bootstrap
            .childChannelInitializer { [scripts, counter, indexBox] channel -> EventLoopFuture<Void> in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(
                    ScriptedResponseHandler(scripts: scripts, counter: counter, indexBox: indexBox)
                )
            }
            .bind(host: "127.0.0.1", port: 0).get()
        self.channel = channel
        let port = channel.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close().get()
        serverGroup?.shutdownGracefully { _ in }
    }

    func requestCount() async -> Int {
        counter.load()
    }
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ message: String) {
        lock.lock()
        entries.append(message)
        lock.unlock()
    }

    func values() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class IndexBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        let v = value
        value += 1
        return v
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() {
        lock.lock(); value += 1; lock.unlock()
    }
    func load() -> Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

private final class ScriptedResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    private let scripts: [MockUpstream.Script]
    private let counter: CounterBox
    private let indexBox: IndexBox

    init(scripts: [MockUpstream.Script], counter: CounterBox, indexBox: IndexBox) {
        self.scripts = scripts
        self.counter = counter
        self.indexBox = indexBox
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .end = unwrapInboundIn(data) {
            counter.bump()
            let i = min(indexBox.next(), scripts.count - 1)
            let script = scripts[i]
            let payload = ByteBuffer(string: script.body)
            let head = HTTPResponseHead(version: .http1_1, status: script.status, headers: [
                "Content-Type": script.contentType,
                "Content-Length": String(payload.readableBytes),
                "Connection": "close",
            ])
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
            context.close(promise: nil)
        }
    }
}

private final class HangingUpstream: @unchecked Sendable {
    enum Mode: Sendable {
        case holdBeforeHeaders
        case holdDuringSSEStream
        case okFirstThenHoldSecond
        case finishReasonThenHoldOpen
        case failedDoneThenHoldOpen
    }

    private let mode: Mode
    private let received: XCTestExpectation
    private let closed: XCTestExpectation
    private let state = State()
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?

    init(mode: Mode, received: XCTestExpectation, closed: XCTestExpectation) {
        self.mode = mode
        self.received = received
        self.closed = closed
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let mode = mode
        let received = received
        let closed = closed
        let state = state
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel -> EventLoopFuture<Void> in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(
                    Handler(mode: mode, received: received, closed: closed, state: state)
                )
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close().get()
        try? await group?.shutdownGracefully()
    }

    func requestCount() -> Int { state.requestCount() }
    func lastURI() -> String? { state.lastURI() }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var uri: String?
        private var signaledReceived = false
        private var signaledClosed = false

        func recordRequest(uri: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            self.uri = uri
            return count
        }

        func markReceivedOnce() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !signaledReceived else { return false }
            signaledReceived = true
            return true
        }

        func markClosedIfReceived() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard signaledReceived, !signaledClosed else { return false }
            signaledClosed = true
            return true
        }

        func requestCount() -> Int { lock.lock(); defer { lock.unlock() }; return count }
        func lastURI() -> String? { lock.lock(); defer { lock.unlock() }; return uri }
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let mode: Mode
        private let received: XCTestExpectation
        private let closed: XCTestExpectation
        private let state: State
        private var head: HTTPRequestHead?
        private var holdingThisChannel = false

        init(mode: Mode, received: XCTestExpectation, closed: XCTestExpectation, state: State) {
            self.mode = mode
            self.received = received
            self.closed = closed
            self.state = state
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let h):
                head = h
            case .body:
                break
            case .end:
                let uri = head?.uri ?? ""
                let seq = state.recordRequest(uri: uri)
                switch mode {
                case .okFirstThenHoldSecond:
                    if seq == 1 {
                        let body = #"{"id":"c1","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"first"},"finish_reason":"stop"}]}"#
                        let payload = ByteBuffer(string: body)
                        let headers: HTTPHeaders = [
                            "Content-Type": "application/json",
                            "Content-Length": String(payload.readableBytes),
                            "Connection": "close",
                        ]
                        context.writeAndFlush(
                            NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                            promise: nil
                        )
                        context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                        context.close(promise: nil)
                        return
                    }
                    holdingThisChannel = true
                    if state.markReceivedOnce() {
                        received.fulfill()
                    }
                case .holdBeforeHeaders:
                    holdingThisChannel = true
                    if state.markReceivedOnce() {
                        received.fulfill()
                    }
                case .holdDuringSSEStream:
                    holdingThisChannel = true
                    if state.markReceivedOnce() {
                        received.fulfill()
                    }
                    let headers: HTTPHeaders = [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Transfer-Encoding": "chunked",
                    ]
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                        promise: nil
                    )
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: "data: : keepalive\n\n")))),
                        promise: nil
                    )
                case .finishReasonThenHoldOpen:
                    holdingThisChannel = true
                    if state.markReceivedOnce() {
                        received.fulfill()
                    }
                    let headers: HTTPHeaders = [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Transfer-Encoding": "chunked",
                    ]
                    let sse = #"data: {"id":"c-grace","choices":[{"delta":{"content":"grace ok"}}]}"# + "\n\n"
                        + #"data: {"id":"c-grace","choices":[{"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                        promise: nil
                    )
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: sse)))),
                        promise: nil
                    )
                case .failedDoneThenHoldOpen:
                    holdingThisChannel = true
                    if state.markReceivedOnce() {
                        received.fulfill()
                    }
                    let headers: HTTPHeaders = [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Transfer-Encoding": "chunked",
                    ]
                    let sse = "event: response.failed\ndata: {\"type\":\"response.failed\"}\n\ndata: [DONE]\n\n"
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                        promise: nil
                    )
                    context.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: sse)))),
                        promise: nil
                    )
                }
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            if holdingThisChannel, state.markClosedIfReceived() {
                closed.fulfill()
            }
            context.fireChannelInactive()
        }
    }
}

private final class RedirectingUpstream: @unchecked Sendable {
    private let modelsBody: String?
    private let redirectLocation: String
    private let status: HTTPResponseStatus
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?

    init(modelsBody: String?, redirectLocation: String, status: HTTPResponseStatus = .found) {
        self.modelsBody = modelsBody
        self.redirectLocation = redirectLocation
        self.status = status
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let modelsBody = modelsBody
        let redirectLocation = redirectLocation
        let status = status
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel -> EventLoopFuture<Void> in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(Handler(modelsBody: modelsBody, redirectLocation: redirectLocation, status: status))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close().get()
        try? await group?.shutdownGracefully()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let modelsBody: String?
        private let redirectLocation: String
        private let status: HTTPResponseStatus
        private var head: HTTPRequestHead?

        init(modelsBody: String?, redirectLocation: String, status: HTTPResponseStatus) {
            self.modelsBody = modelsBody
            self.redirectLocation = redirectLocation
            self.status = status
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let h):
                head = h
            case .body:
                break
            case .end:
                let uri = head?.uri ?? ""
                if uri.hasSuffix("/models"), let modelsBody {
                    let payload = ByteBuffer(string: modelsBody)
                    let headers: HTTPHeaders = [
                        "Content-Type": "application/json",
                        "Content-Length": String(payload.readableBytes),
                        "Connection": "close",
                    ]
                    context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
                    context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                    context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                    context.close(promise: nil)
                    return
                }
                let headers: HTTPHeaders = [
                    "Location": redirectLocation,
                    "Content-Length": "0",
                    "Connection": "close",
                ]
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                context.close(promise: nil)
            }
        }
    }
}

private final class AbruptBodyResetUpstream: @unchecked Sendable {
    private let initialChunk: String
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?

    init(initialChunk: String = "data: {\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"}}\n\n") {
        self.initialChunk = initialChunk
    }

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let initialChunk = initialChunk
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel -> EventLoopFuture<Void> in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(Handler(initialChunk: initialChunk))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close().get()
        try? await group?.shutdownGracefully()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        private let initialChunk: String

        init(initialChunk: String) {
            self.initialChunk = initialChunk
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .end = unwrapInboundIn(data) {
                let partial = ByteBuffer(string: initialChunk)
                let headers: HTTPHeaders = [
                    "Content-Type": "text/event-stream; charset=utf-8",
                    "Content-Length": "4096",
                    "Connection": "close",
                ]
                context.write(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
                let channel = context.channel
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(partial)))).whenComplete { _ in
                    channel.close(promise: nil)
                }
            }
        }
    }
}

private final class CompressedSSEUpstream: @unchecked Sendable {
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?

    func start() async throws -> URL {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let ch = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel -> EventLoopFuture<Void> in
                do {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.addHandler(Handler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = ch
        let port = ch.localAddress?.port ?? 0
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() async {
        try? await channel?.close().get()
        try? await group?.shutdownGracefully()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .end = unwrapInboundIn(data) {
                let payload = ByteBuffer(bytes: [
                    31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 75, 45, 75, 205, 43, 177,
                    82, 40, 74, 45, 46, 200, 207, 43, 78, 213, 75, 75, 204, 204, 73, 77,
                    225, 74, 73, 44, 73, 180, 82, 168, 86, 42, 169, 44, 72, 85, 178, 82,
                    66, 147, 86, 170, 229, 226, 2, 0, 92, 30, 155, 106, 57, 0, 0, 0,
                ])
                let headers: HTTPHeaders = [
                    "Content-Type": "text/event-stream; charset=utf-8",
                    "Content-Encoding": "gzip",
                    "Content-Length": String(payload.readableBytes),
                    "Connection": "close",
                ]
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(payload))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                context.close(promise: nil)
            }
        }
    }
}
