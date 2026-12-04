import AppKit
import XCTest
@testable import CodexSwapApp

@MainActor
final class SecretPasteboardTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private let secret = "fixture-not-a-real-key"

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("codexswap.tests.\(UUID().uuidString)"))
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        pasteboard = nil
    }

    func testGivenSecretWhenCopiedThenItIsMarkedConcealed() throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .seconds(60))
        let owned = try XCTUnwrap(board.copy(secret))
        XCTAssertEqual(owned, pasteboard.changeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), secret)
        XCTAssertTrue(pasteboard.types?.contains(SecretPasteboard.concealedType) == true)
        XCTAssertEqual(SecretPasteboard.concealedType.rawValue, "org.nspasteboard.ConcealedType")
        board.cancelPendingClear()
    }

    func testGivenUnchangedPasteboardWhenClearingThenTheSecretIsRemoved() throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .seconds(60))
        let owned = try XCTUnwrap(board.copy(secret))
        XCTAssertTrue(board.clearIfUnchanged(since: owned))
        XCTAssertNil(pasteboard.string(forType: .string))
        board.cancelPendingClear()
    }

    func testGivenUserCopiedSomethingElseWhenClearingThenTheirContentIsKept() throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .seconds(60))
        let owned = try XCTUnwrap(board.copy(secret))
        pasteboard.clearContents()
        pasteboard.setString("user content", forType: .string)
        XCTAssertFalse(board.clearIfUnchanged(since: owned))
        XCTAssertEqual(pasteboard.string(forType: .string), "user content")
        board.cancelPendingClear()
    }

    func testGivenClearDelayWhenItElapsesThenTheSecretIsClearedAutomatically() async throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .milliseconds(50))
        XCTAssertNotNil(board.copy(secret))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testGivenReplacedContentWhenClearDelayElapsesThenReplacementSurvives() async throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .milliseconds(50))
        XCTAssertNotNil(board.copy(secret))
        pasteboard.clearContents()
        pasteboard.setString("user content", forType: .string)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(pasteboard.string(forType: .string), "user content")
    }

    func testGivenCancelledClearWhenDelayElapsesThenSecretRemainsUntilReplaced() async throws {
        let board = SecretPasteboard(pasteboard: pasteboard, clearDelay: .milliseconds(50))
        XCTAssertNotNil(board.copy(secret))
        board.cancelPendingClear()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(pasteboard.string(forType: .string), secret)
    }

    func testGivenDefaultsWhenCreatedThenClipboardClearsAfterSixtySeconds() {
        XCTAssertEqual(SecretPasteboard.defaultClearDelay, .seconds(60))
    }
}
