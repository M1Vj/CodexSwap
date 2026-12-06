import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class ClientConnectionPresentationTests: XCTestCase {
    private let fixtureKey = String(repeating: "ab", count: 32)

    func testGivenGatewayPortWhenListingEndpointsThenLoopbackURLsMatchEachProtocol() {
        let endpoints = ClientConnectionPresentation.endpoints(port: 58_433, codexProxyURL: nil)
        XCTAssertEqual(endpoints.map(\.id), ["openai", "anthropic", "gemini", "codex"])
        XCTAssertEqual(endpoints.map(\.url), [
            "http://127.0.0.1:58433/v1",
            "http://127.0.0.1:58433",
            "http://127.0.0.1:58433/v1beta",
            "http://127.0.0.1:58432/backend-api/codex",
        ])
    }

    func testGivenRunningLocalProxyWhenListingEndpointsThenCodexFrontDoorUsesItsAddress() throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:59000"))
        XCTAssertEqual(ClientConnectionPresentation.codexFrontDoor(proxyURL: proxy),
                       "http://127.0.0.1:59000/backend-api/codex")
        XCTAssertEqual(ClientConnectionPresentation.codexFrontDoor(proxyURL: URL(string: "http://127.0.0.1")),
                       "http://127.0.0.1:58432/backend-api/codex")
    }

    func testGivenSupervisorClientAccessWhenListingEndpointsThenURLsAgreeWithIt() {
        let access = GatewayClientAccess(
            baseURL: "http://127.0.0.1:60001",
            openAIBaseURL: "http://127.0.0.1:60001/v1",
            anthropicBaseURL: "http://127.0.0.1:60001",
            geminiBaseURL: "http://127.0.0.1:60001/v1beta",
            apiKey: fixtureKey
        )
        let urls = ClientConnectionPresentation.endpoints(access: access, codexProxyURL: nil).map(\.url)
        XCTAssertEqual(Array(urls.prefix(3)), [access.openAIBaseURL, access.anthropicBaseURL, access.geminiBaseURL])
    }

    func testGivenClientAccessWhenDescribedThenTheKeyIsRedacted() {
        let access = GatewayClientAccess(
            baseURL: "http://127.0.0.1:1", openAIBaseURL: "", anthropicBaseURL: "", geminiBaseURL: "", apiKey: fixtureKey
        )
        XCTAssertFalse(String(describing: access).contains(fixtureKey))
        XCTAssertFalse(String(reflecting: access).contains(fixtureKey))
        var dumped = ""
        dump(access, to: &dumped)
        XCTAssertFalse(dumped.contains(fixtureKey))
    }

    func testGivenQuickSetupSnippetsWhenRenderedThenTheyReadTheKeyFromTheEnvironmentOnly() throws {
        let snippets = ClientConnectionPresentation.snippets(port: 58_433)
        XCTAssertEqual(snippets.map(\.id), ["claude-code", "codex", "opencode", "openai-sdk", "curl"])
        let hexKey = try NSRegularExpression(pattern: "[0-9a-fA-F]{32,}")
        for snippet in snippets {
            XCTAssertTrue(snippet.body.contains("CODEXSWAP_API_KEY"), snippet.id)
            XCTAssertTrue(snippet.body.contains("127.0.0.1:58433"), snippet.id)
            XCTAssertFalse(snippet.body.contains(fixtureKey), snippet.id)
            let range = NSRange(snippet.body.startIndex..., in: snippet.body)
            XCTAssertNil(hexKey.firstMatch(in: snippet.body, range: range), snippet.id)
        }
        XCTAssertTrue(snippets.first { $0.id == "curl" }?.body.contains("Bearer $CODEXSWAP_API_KEY") == true)
        XCTAssertTrue(snippets.first { $0.id == "claude-code" }?.body.contains("\"$CODEXSWAP_API_KEY\"") == true)
    }

    func testGivenModelChoiceWhenRenderingSnippetsThenPlaceholderIsUsedOnlyWithoutAModel() {
        XCTAssertTrue(ClientConnectionPresentation.snippets(port: 1).allSatisfy { $0.body.contains("<model-id>") || $0.id == "curl" })
        XCTAssertTrue(ClientConnectionPresentation.snippets(port: 1, model: "").contains { $0.body.contains("<model-id>") })
        let named = ClientConnectionPresentation.snippets(port: 1, model: "gpt-5")
        XCTAssertFalse(named.contains { $0.body.contains("<model-id>") })
        XCTAssertTrue(named.first { $0.id == "codex" }?.body.contains("model = \"gpt-5\"") == true)
        XCTAssertTrue(named.first { $0.id == "claude-code" }?.body.contains("claude --model \"gpt-5\"") == true)
    }

    func testGivenSafeAndUnsafeModelIDsWhenValidatingAndRenderingSnippetsThenUnsafeValuesFallBackToPlaceholder() {
        let valid = [
            "gpt-5",
            "claude-opus-4-6",
            "openai/gpt-5.2:latest",
            "gemini_2.5-pro",
            String(repeating: "a", count: 160),
        ]
        for id in valid {
            XCTAssertTrue(ClientConnectionPresentation.isSafeSnippetModelID(id), id)
            let snippets = ClientConnectionPresentation.snippets(port: 58_433, model: id)
            XCTAssertTrue(snippets.first { $0.id == "claude-code" }?.body.contains("claude --model \"\(id)\"") == true, id)
            XCTAssertTrue(snippets.first { $0.id == "codex" }?.body.contains("model = \"\(id)\"") == true, id)
        }

        let unsafe = [
            "",
            ".leading-dot",
            "-leading-dash",
            "$(evil)",
            "gpt-5$(evil)",
            "gpt-5\" ; id",
            "gpt-5' ; id",
            "gpt-5\\n",
            "gpt-5\nid",
            "gpt-5\n",
            "gpt-5\r",
            "gpt-5\u{07}",
            "gpt-5;rm -rf /",
            "gpt-5|cat",
            "gpt-5&bg",
            "claude-opus-4-6(high)",
            "gpt 5",
            String(repeating: "a", count: 161),
        ]
        for id in unsafe {
            XCTAssertFalse(ClientConnectionPresentation.isSafeSnippetModelID(id), id)
            let snippets = ClientConnectionPresentation.snippets(port: 58_433, model: id)
            for snippet in snippets where snippet.id != "curl" {
                XCTAssertTrue(snippet.body.contains("<model-id>"), "\(snippet.id) for \(id)")
                if !id.isEmpty {
                    XCTAssertFalse(snippet.body.contains(id), "\(snippet.id) leaked \(id)")
                }
            }
            XCTAssertTrue(snippets.first { $0.id == "claude-code" }?.body.contains("claude --model \"<model-id>\"") == true, id)
        }
    }

    func testGivenKeyVisibilityWhenDisplayingThenKeyIsMaskedUnlessRevealed() {
        XCTAssertEqual(ClientConnectionPresentation.displayedKey(fixtureKey, isRevealed: false), "••••••••••••")
        XCTAssertEqual(ClientConnectionPresentation.displayedKey(nil, isRevealed: true), "••••••••••••")
        XCTAssertEqual(ClientConnectionPresentation.displayedKey("", isRevealed: true), "••••••••••••")
        XCTAssertEqual(ClientConnectionPresentation.displayedKey(fixtureKey, isRevealed: true), fixtureKey)
        XCTAssertEqual(ClientConnectionPresentation.revealButtonTitle(isRevealed: false), "Reveal")
        XCTAssertEqual(ClientConnectionPresentation.revealButtonTitle(isRevealed: true), "Hide")
        XCTAssertEqual(ClientConnectionPresentation.revealDuration, .seconds(30))
    }

    func testGivenEnvironmentHintWhenShownThenItNamesTheVariableWithoutAValue() {
        XCTAssertTrue(ClientConnectionPresentation.environmentHint.contains("CODEXSWAP_API_KEY"))
        XCTAssertFalse(ClientConnectionPresentation.environmentHint.contains(fixtureKey))
    }

    func testGivenProxyURLWhenFormattingQuotaHubURLThenLoopbackAndIPv6HostsFormatCleanly() throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:59000"))
        XCTAssertEqual(ClientConnectionPresentation.quotaHubURL(proxyURL: proxy), "http://127.0.0.1:59000")
        let ipv6Proxy = try XCTUnwrap(URL(string: "http://[::1]:58432"))
        XCTAssertEqual(ClientConnectionPresentation.quotaHubURL(proxyURL: ipv6Proxy), "http://[::1]:58432")
        XCTAssertEqual(ClientConnectionPresentation.codexFrontDoor(proxyURL: ipv6Proxy), "http://[::1]:58432/backend-api/codex")
        XCTAssertEqual(ClientConnectionPresentation.quotaHubURL(proxyURL: nil), "http://127.0.0.1:58432")
        XCTAssertEqual(ClientConnectionPresentation.quotaHubURL(proxyURL: URL(string: "http://127.0.0.1")), "http://127.0.0.1:58432")
        XCTAssertFalse(ClientConnectionPresentation.quotaHubSetupHint.contains(fixtureKey))
        XCTAssertTrue(ClientConnectionPresentation.quotaHubSetupHint.contains("CLIProxyAPI"))
    }

    func testGivenKeyErrorsAndAccessibilityValuesWhenFormattedThenQuotaHubWordingAndHiddenValueMatch() {
        XCTAssertEqual(ClientConnectionPresentation.accessibilityKeyValue(nil, isRevealed: true), "Hidden")
        XCTAssertEqual(ClientConnectionPresentation.accessibilityKeyValue("", isRevealed: true), "Hidden")
        XCTAssertEqual(ClientConnectionPresentation.accessibilityKeyValue(fixtureKey, isRevealed: false), "Hidden")
        XCTAssertEqual(ClientConnectionPresentation.accessibilityKeyValue(fixtureKey, isRevealed: true), fixtureKey)

        XCTAssertEqual(
            ClientConnectionPresentation.keyErrorMessage(GatewayError.keychainUnavailable, isQuotaHub: true),
            "The Quota Hub key could not be accessed in Keychain."
        )
        XCTAssertNotEqual(
            ClientConnectionPresentation.keyErrorMessage(GatewayError.keychainUnavailable, isQuotaHub: true),
            ClientConnectionPresentation.keyErrorMessage(GatewayError.keychainUnavailable, isQuotaHub: false)
        )
    }

    @MainActor
    func testGivenQuotaHubKeyActionWhenRequestedThenGatewayViewModelReturnsActionResult() async throws {
        let expected = fixtureKey
        let model = GatewayViewModel(
            runtime: GatewayRuntime(),
            actions: GatewayViewModelActions(quotaHubKey: { expected })
        )
        let resolved = try await model.quotaHubKey()
        XCTAssertEqual(resolved, expected)
    }

    @MainActor
    func testGivenSecretKeyRowControllersWhenMaskingOnResignActiveOrHideThenInFlightCopySurvivesAndSiblingsStayIsolated() async throws {
        let key = fixtureKey
        let announcements = LockedArray<String>()
        let clientController = SecretKeyRowController(
            accessibilityName: "Client API key",
            isQuotaHub: false,
            revealDuration: .milliseconds(40),
            announce: { announcements.append($0) }
        )
        let hubController = SecretKeyRowController(
            accessibilityName: "Quota Hub key",
            isQuotaHub: true,
            revealDuration: .milliseconds(40),
            announce: { announcements.append($0) }
        )

        // Reveal both keys independently, then Hide only client key: hub stays revealed.
        clientController.toggleReveal { key }
        hubController.toggleReveal { key }
        while !clientController.isRevealed || !hubController.isRevealed {
            await Task.yield()
        }
        clientController.mask()
        XCTAssertFalse(clientController.isRevealed)
        XCTAssertTrue(hubController.isRevealed)

        // Auto-remask hides hub key and posts announcement.
        while hubController.isRevealed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(announcements.values().contains("Quota Hub key hidden"))

        // Copy client key first so its `.copied` status is active.
        clientController.copy(
            fetch: { key },
            writePasteboard: { _ in true }
        )
        while clientController.status != .copied {
            await Task.yield()
        }

        // Start hub key copy that suspends (simulating macOS Keychain modal triggering didResignActive -> mask()).
        let copyEntered = TestGate()
        let copyRelease = TestGate()
        var copiedValues: [String] = []
        hubController.copy(
            fetch: {
                await copyEntered.open()
                await copyRelease.wait()
                return key
            },
            writePasteboard: { value in
                copiedValues.append(value)
                return true
            },
            onCopied: { clientController.clearCopiedStatus() }
        )
        await copyEntered.wait()

        // Resigning active masks revealed keys only and must NOT cancel in-flight copy!
        clientController.mask()
        hubController.mask()
        await copyRelease.open()

        while hubController.status != .copied {
            await Task.yield()
        }
        XCTAssertEqual(copiedValues, [key])
        XCTAssertNil(clientController.status, "Copying sibling key must clear the previous Copied banner")
        XCTAssertTrue(announcements.values().contains("Quota Hub key copied"))

        // cancelAll() (onDisappear) MUST cancel an in-flight copy before clipboard write.
        let disappearEntered = TestGate()
        let disappearRelease = TestGate()
        let disappearFinished = TestGate()
        var cancelledWrite = false
        hubController.copy(
            fetch: {
                await disappearEntered.open()
                await disappearRelease.wait()
                await disappearFinished.open()
                return key
            },
            writePasteboard: { _ in
                cancelledWrite = true
                return true
            }
        )
        await disappearEntered.wait()
        hubController.cancelAll()
        await disappearRelease.open()
        await disappearFinished.wait()
        await Task.yield()
        XCTAssertFalse(cancelledWrite)
    }
}

private final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    func values() -> [T] { lock.withLock { items } }
}

private actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
