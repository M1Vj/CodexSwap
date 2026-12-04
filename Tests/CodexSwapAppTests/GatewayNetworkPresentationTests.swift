import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class GatewayNetworkPresentationTests: XCTestCase {
    func testGivenSupportedProxySchemesWhenValidatedThenNormalizedURLIsAccepted() {
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL("http://proxy.local:8080"), .valid("http://proxy.local:8080"))
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL("HTTPS://Proxy.Local:443"), .valid("https://proxy.local:443"))
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL("socks5://127.0.0.1:1080"), .valid("socks5://127.0.0.1:1080"))
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL("  socks5h://10.0.0.2:1080/ \n"), .valid("socks5h://10.0.0.2:1080"))
    }

    func testGivenEmptyProxyWhenValidatedThenItClearsTheProxy() {
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL(""), .valid(""))
        XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL("   "), .valid(""))
    }

    func testGivenUnsafeOrUnsupportedProxyWhenValidatedThenTheSameInlineErrorIsShown() {
        let rejected = [
            "ftp://proxy.local:21",
            "http://user:secret@proxy.local:8080",
            "http://token@proxy.local",
            "proxy.local:8080",
            "http://proxy.local:8080/path",
            "http://proxy.local:8080?x=1",
            "http://proxy local:8080",
            "http://proxy.local:70000",
            "http://-bad.local",
            "socks5://" + String(repeating: "a", count: 600),
        ]
        for raw in rejected {
            XCTAssertEqual(GatewayNetworkPresentation.validateProxyURL(raw),
                           .invalid(GatewayNetworkPresentation.proxyURLError), raw)
        }
        XCTAssertEqual(GatewayNetworkPresentation.proxyURLError,
                       "Enter an http, https, socks5, or socks5h URL without embedded credentials.")
    }

    func testGivenProxyWhenLabeledThenEmptyReadsAsDirectConnection() {
        XCTAssertEqual(GatewayNetworkPresentation.proxyLabel(""), "Direct connection")
        XCTAssertEqual(GatewayNetworkPresentation.proxyLabel("socks5://127.0.0.1:1080"), "socks5://127.0.0.1:1080")
    }

    func testGivenSecondValuesWhenFormattedThenZeroReadsAsDisabled() {
        XCTAssertEqual(GatewayPolicyFormat.secondsLabel(0), "Disabled")
        XCTAssertEqual(GatewayPolicyFormat.secondsLabel(0, zero: "No wait"), "No wait")
        XCTAssertEqual(GatewayPolicyFormat.secondsLabel(15), "15s")
        XCTAssertEqual(GatewayPolicyFormat.secondsLabel(120), "2 min")
        XCTAssertEqual(GatewayPolicyFormat.duration(75), "1 min 15s")
    }

    func testGivenSecondStepperValuesWhenSteppedThenTheySnapToFiveAndClamp() {
        XCTAssertEqual(GatewayNetworkPresentation.steppedSeconds(37), 35)
        XCTAssertEqual(GatewayNetworkPresentation.steppedSeconds(-5), 0)
        XCTAssertEqual(GatewayNetworkPresentation.steppedSeconds(500), 120)
        XCTAssertEqual(GatewayPolicyFormat.stepped(7, step: 1, in: 0...5), 5)
    }

    func testGivenByteCountsWhenFormattedThenUnitsAreExactAndCompact() {
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(0), "0 B")
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(256), "256 B")
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(1024), "1 KB")
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(1500), "1500 B")
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(65_536), "64 KB")
        XCTAssertEqual(GatewayPolicyFormat.bytesLabel(1_048_576), "1 MB")
    }

    func testGivenCompressionPresetsWhenListedThenTheyAreInRangeAndIncludeTheDefault() {
        let presets = GatewayNetworkPresentation.compressionMinBytesPresets
        XCTAssertEqual(presets.map(\.title), ["256 B", "1 KB", "4 KB", "16 KB", "64 KB"])
        XCTAssertTrue(presets.contains { $0.value == GatewayNetworkOptions().responseCompressionMinBytes })
        XCTAssertTrue(presets.allSatisfy { GatewayNetworkOptions.responseCompressionMinBytesRange.contains($0.value) })
    }

    func testGivenCustomCompressionSizeWhenParsedThenRangeIsEnforced() {
        XCTAssertEqual(GatewayNetworkPresentation.parseCompressionMinBytes("0"), .valid(0))
        XCTAssertEqual(GatewayNetworkPresentation.parseCompressionMinBytes("2048"), .valid(2048))
        XCTAssertEqual(GatewayNetworkPresentation.parseCompressionMinBytes("1048576"), .valid(1_048_576))
        for bad in ["1048577", "-1", "", "1k"] {
            XCTAssertEqual(GatewayNetworkPresentation.parseCompressionMinBytes(bad),
                           .invalid(GatewayNetworkPresentation.compressionMinBytesError), bad)
        }
    }

    func testGivenKeepaliveStateWhenCheckingHeartbeatThenItNeedsSSEKeepalive() {
        XCTAssertFalse(GatewayNetworkPresentation.heartbeatAvailable(GatewayNetworkOptions()))
        XCTAssertTrue(GatewayNetworkPresentation.heartbeatAvailable(GatewayNetworkOptions(streamKeepaliveSeconds: 15)))
        XCTAssertFalse(GatewayNetworkPresentation.heartbeatNeedsKeepaliveCaption.isEmpty)
    }

    func testGivenBootstrapRetriesWhenLabeledThenPluralizationIsCorrect() {
        XCTAssertEqual(GatewayNetworkPresentation.bootstrapRetriesLabel(0), "No retries")
        XCTAssertEqual(GatewayNetworkPresentation.bootstrapRetriesLabel(1), "1 retry")
        XCTAssertEqual(GatewayNetworkPresentation.bootstrapRetriesLabel(5), "5 retries")
    }

    func testGivenNetworkOptionsWhenSummarizedThenProxyKeepaliveAndCompressionAreReflected() {
        XCTAssertEqual(GatewayNetworkPresentation.summary(GatewayNetworkOptions()),
                       "Direct connection · SSE keep-alive off · compression ≥ 1 KB")
        let custom = GatewayNetworkOptions(
            proxyURL: "socks5://127.0.0.1:1080", streamKeepaliveSeconds: 30, responseCompressionEnabled: false
        )
        XCTAssertEqual(GatewayNetworkPresentation.summary(custom), "Proxy · SSE keep-alive 30s · compression off")
        let inMemory = GatewayNetworkOptions(kvStoreDisabled: true)
        XCTAssertEqual(
            GatewayNetworkPresentation.summary(inMemory),
            "Direct connection · SSE keep-alive off · compression ≥ 1 KB · in-memory KV"
        )
        XCTAssertFalse(GatewayNetworkPresentation.kvStoreDisabledTitle.isEmpty)
        XCTAssertFalse(GatewayNetworkPresentation.kvStoreDisabledHelp.isEmpty)
        XCTAssertTrue(GatewayNetworkPresentation.compressionMinBytesNonStreamingCaption.contains("non-streaming"))
    }

    func testGivenNetworkOptionsWhenCheckingDefaultsThenEveryFieldCounts() {
        XCTAssertTrue(GatewayNetworkPresentation.isDefault(GatewayNetworkOptions()))
        let changed: [GatewayNetworkOptions] = [
            GatewayNetworkOptions(proxyURL: "http://proxy.local:8080"),
            GatewayNetworkOptions(tlsHandshakeTimeoutSeconds: 10),
            GatewayNetworkOptions(passthroughHeaders: true),
            GatewayNetworkOptions(nonstreamKeepaliveInterval: 5),
            GatewayNetworkOptions(streamKeepaliveSeconds: 5),
            GatewayNetworkOptions(streamBootstrapRetries: 1),
            GatewayNetworkOptions(sendKeepaliveBeforeFirstToken: true),
            GatewayNetworkOptions(responseCompressionEnabled: false),
            GatewayNetworkOptions(responseCompressionMinBytes: 256),
            GatewayNetworkOptions(kvStoreDisabled: true),
        ]
        for options in changed { XCTAssertFalse(GatewayNetworkPresentation.isDefault(options)) }
        XCTAssertTrue(GatewayNetworkPresentation.isDefault(GatewayNetworkOptions(proxyURL: "http://user:pw@x")))
    }

    func testGivenPollIntervalWhenFormattedAndSteppedThenItStaysInsideTheHealthRange() {
        XCTAssertEqual(GatewayPolicyFormat.pollLabel(30), "Every 30s")
        XCTAssertEqual(GatewayPolicyFormat.pollLabel(300), "Every 5 min")
        XCTAssertEqual(GatewayPolicyFormat.steppedPoll(1), 15)
        XCTAssertEqual(GatewayPolicyFormat.steppedPoll(44), 30)
        XCTAssertEqual(GatewayPolicyFormat.steppedPoll(999), 300)
    }
}
