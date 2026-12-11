import Foundation
import XCTest
import NIOCore
import NIOHTTP1
import NIOPosix
@testable import SwapKit

final class ProxyUsageEmissionTests: XCTestCase {
    private let payload = #"{"model":"gpt-4o","usage":{"input_tokens":100,"output_tokens":25,"input_tokens_details":{"cached_tokens":20,"cache_write_tokens":5}}}"#

    private func samples(from chunks: [String]) -> [ProxyUsageSample] {
        var scanner = SSEUsageScanner()
        var samples = [ProxyUsageSample]()
        for chunk in chunks {
            scanner.feed(ByteBuffer(string: chunk))
            if let sample = scanner.consume() { samples.append(sample) }
        }
        if let sample = scanner.finish() { samples.append(sample) }
        XCTAssertNil(scanner.finish(), "Finishing the same response again must not emit usage")
        return samples
    }

    func testCompactJSONWithNewlineEmitsUsageExactlyOnce() throws {
        // Given compact JSON whose newline lets the stream loop consume usage,
        // when the response finishes, then accumulated account tokens stay unchanged.
        let samples = samples(from: [payload + "\n"])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.reduce(0) { $0 + $1.inputTokens }, 100)
        XCTAssertEqual(samples.reduce(0) { $0 + $1.outputTokens }, 25)
        let sample = try XCTUnwrap(samples.first)
        XCTAssertEqual(sample.cachedInputTokens, 20)
        XCTAssertEqual(sample.cacheWriteInputTokens, 5)
        XCTAssertEqual(sample.cachedInputPresence, .present)
        XCTAssertEqual(sample.cacheWriteInputPresence, .present)
    }

    func testTailAndPrettyJSONFormatsEmitUsageExactlyOnce() throws {
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let pretty = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
        for body in [payload, "data: " + payload, "data: " + payload + "\n\n", pretty, pretty + "\n"] {
            // Given arbitrarily split response bytes, when consumed and finished,
            // then both newline and tail/fallback paths yield one intact sample.
            let samples = samples(from: body.utf8.map { String(UnicodeScalar($0)) })
            XCTAssertEqual(samples.count, 1)
            XCTAssertEqual(samples.first?.inputTokens, 100)
            XCTAssertEqual(samples.first?.outputTokens, 25)
            XCTAssertEqual(samples.first?.cachedInputTokens, 20)
            XCTAssertEqual(samples.first?.cacheWriteInputTokens, 5)
        }
    }

    func testConsumedCompletionDoesNotAllowLaterCompletionToEmitAgain() {
        // Given usage already consumed from one completion, when a later chunk
        // repeats that completion, then this response still contributes once.
        let samples = samples(from: ["data: " + payload + "\n", "data: " + payload + "\n"])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.reduce(0) { $0 + $1.inputTokens }, 100)
        XCTAssertEqual(samples.reduce(0) { $0 + $1.outputTokens }, 25)
    }

    func testRawJSONFallbackPreservesAbsentAndExplicitZeroCachePresence() throws {
        for (details, presence) in [("", TokenFieldPresence.absent), (",\"input_tokens_details\":{\"cached_tokens\":0,\"cache_write_tokens\":0}", .present)] {
            let body = "{\n\"model\":\"gpt-4o\",\n\"usage\":{\"input_tokens\":100,\"output_tokens\":25\(details)}\n}"
            let samples = samples(from: [body])
            XCTAssertEqual(samples.count, 1)
            let sample = try XCTUnwrap(samples.first)
            XCTAssertEqual(sample.cachedInputTokens, 0)
            XCTAssertEqual(sample.cacheWriteInputTokens, 0)
            XCTAssertEqual(sample.cachedInputPresence, presence)
            XCTAssertEqual(sample.cacheWriteInputPresence, presence)
        }
    }
}
