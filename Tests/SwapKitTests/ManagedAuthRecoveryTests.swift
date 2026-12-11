import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
import NIOHTTP1
@testable import SwapKit

private func writeTokens(_ tokens: CodexTokens, to path: URL) throws {
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !fileManager.fileExists(atPath: path.path) {
        guard fileManager.createFile(atPath: path.path, contents: Data()) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
    try CodexAuth.write(tokens, to: path)
}

final class ManagedAuthRecoveryTests: XCTestCase {
    private func jwt(_ label: String, expiry: Date, accountID: String = "managed-account") -> String {
        let payload = try! JSONSerialization.data(withJSONObject: [
            "exp": Int(expiry.timeIntervalSince1970),
            "account_id": accountID,
            "jti": label,
        ])
        let encoded = payload
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(encoded).sig"
    }

    private func tokens(_ label: String, expiry: Date, accountID: String = "managed-account") -> CodexTokens {
        CodexTokens(
            idToken: "id-\(label)",
            accessToken: jwt(label, expiry: expiry, accountID: accountID),
            refreshToken: "refresh-\(label)",
            accountId: accountID
        )
    }

    private func makeStore(root: URL, account: Account) async -> AccountStore {
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(account)
        return store
    }

    func testManagedHydrationRejectsIdentityMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-auth-mismatch-\(UUID().uuidString)")
        let home = root.appendingPathComponent("managed-home", isDirectory: true)
        let initial = tokens("initial", expiry: Date().addingTimeInterval(3_600))
        let mismatched = tokens("mismatch", expiry: Date().addingTimeInterval(7_200), accountID: "other-account")
        try writeTokens(mismatched, to: home.appendingPathComponent("auth.json"))
        let store = await makeStore(root: root, account: Account(
            alias: "managed", accountID: initial.accountId, accessToken: initial.accessToken,
            refreshToken: initial.refreshToken, idToken: initial.idToken, managedHomePath: home.path
        ))
        let hydratedValue = await store.hydrateFromManagedHome("managed")
        let hydrated = try XCTUnwrap(hydratedValue)
        XCTAssertEqual(hydrated.accessToken, initial.accessToken)
        XCTAssertEqual(hydrated.accountID, initial.accountId)
        try? FileManager.default.removeItem(at: root)
    }

    func testCredentialSourceRoundTripsAndManagedHomeTakesPrecedence() throws {
        let nativePath = "/tmp/codexswap-native-\(UUID().uuidString).auth.json"
        let source = AccountCredentialSource(kind: .legacySnapshot, path: nativePath)
        let account = Account(
            alias: "legacy",
            accountID: "source-account",
            accessToken: "opaque-token",
            credentialSource: source
        )
        let encoded = try JSONEncoder.codex.encode(account)
        let decoded = try JSONDecoder.codex.decode(Account.self, from: encoded)
        XCTAssertEqual(decoded.credentialSource, source)
        XCTAssertNil(decoded.managedHomePath)

        let managedHome = "/tmp/codexswap-managed-\(UUID().uuidString)"
        let managed = Account(
            alias: "managed",
            accountID: "managed-account",
            accessToken: "opaque-token",
            managedHomePath: managedHome,
            credentialSource: AccountCredentialSource(kind: .nativeAuth, path: nativePath)
        )
        XCTAssertEqual(managed.credentialSource?.kind, .managedHome)
        XCTAssertEqual(managed.credentialSource?.path, managedHome)
    }

    func testNativeSourceReadThroughUsesExactImportedPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-auth-native-\(UUID().uuidString)")
        let sourcePath = root.appendingPathComponent("imported.auth.json")
        let initial = tokens("native-old", expiry: Date().addingTimeInterval(60))
        let newer = tokens("native-new", expiry: Date().addingTimeInterval(600))
        try writeTokens(newer, to: sourcePath)
        let store = await makeStore(root: root, account: Account(
            alias: "native",
            accountID: initial.accountId,
            accessToken: initial.accessToken,
            refreshToken: initial.refreshToken,
            idToken: initial.idToken,
            credentialSource: AccountCredentialSource(kind: .nativeAuth, path: sourcePath.path)
        ))
        let hydratedValue = await store.hydrateFromManagedHome("native")
        let hydrated = try XCTUnwrap(hydratedValue)
        XCTAssertEqual(hydrated.accessToken, newer.accessToken)
        XCTAssertEqual(hydrated.credentialSource?.kind, .nativeAuth)
        XCTAssertEqual(hydrated.credentialSource?.path, sourcePath.path)
        try? FileManager.default.removeItem(at: root)
    }

    func testManagedHomeReadThroughDoesNotFallBackToAlternateSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-auth-precedence-\(UUID().uuidString)")
        let managedHome = root.appendingPathComponent("managed-home", isDirectory: true)
        let alternatePath = root.appendingPathComponent("native.auth.json")
        let initial = tokens("managed-old", expiry: Date().addingTimeInterval(60))
        let alternate = tokens("native-new", expiry: Date().addingTimeInterval(600))
        try writeTokens(initial, to: managedHome.appendingPathComponent("auth.json"))
        try writeTokens(alternate, to: alternatePath)
        let store = await makeStore(root: root, account: Account(
            alias: "managed",
            accountID: initial.accountId,
            accessToken: initial.accessToken,
            refreshToken: initial.refreshToken,
            idToken: initial.idToken,
            managedHomePath: managedHome.path,
            credentialSource: AccountCredentialSource(kind: .nativeAuth, path: alternatePath.path)
        ))
        let hydratedValue = await store.hydrateFromManagedHome("managed")
        let hydrated = try XCTUnwrap(hydratedValue)
        XCTAssertEqual(hydrated.accessToken, initial.accessToken)
        XCTAssertEqual(hydrated.credentialSource?.kind, .managedHome)
        XCTAssertEqual(hydrated.credentialSource?.path, managedHome.path)
        try? FileManager.default.removeItem(at: root)
    }

    func testUpsertPreservesNeedsLoginUntilUsageVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-auth-import-merge-\(UUID().uuidString)")
        let source = AccountCredentialSource(kind: .nativeAuth, path: root.appendingPathComponent("auth.json").path)
        let initial = tokens("merge-old", expiry: Date().addingTimeInterval(60))
        let newer = tokens("merge-new", expiry: Date().addingTimeInterval(600))
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(
            alias: "imported",
            accountID: initial.accountId,
            accessToken: initial.accessToken,
            refreshToken: initial.refreshToken,
            idToken: initial.idToken,
            needsLogin: true,
            credentialSource: source
        ))
        let recovered = await store.upsert(Account(
            alias: "imported",
            accountID: newer.accountId,
            accessToken: newer.accessToken,
            refreshToken: newer.refreshToken,
            idToken: newer.idToken,
            credentialSource: source
        ))
        XCTAssertTrue(recovered.needsLogin)
        XCTAssertEqual(recovered.accessToken, newer.accessToken)

        await store.markNeedsLoginOnly("imported")
        let identical = await store.upsert(Account(
            alias: "imported",
            accountID: newer.accountId,
            accessToken: newer.accessToken,
            refreshToken: newer.refreshToken,
            idToken: newer.idToken,
            credentialSource: source
        ))
        XCTAssertTrue(identical.needsLogin)
        let stale = await store.upsert(Account(
            alias: "imported",
            accountID: initial.accountId,
            accessToken: initial.accessToken,
            refreshToken: initial.refreshToken,
            idToken: initial.idToken,
            credentialSource: source
        ))
        XCTAssertTrue(stale.needsLogin)
        try? FileManager.default.removeItem(at: root)
    }

    func testAliasCollisionPreservesDistinctImportedIdentities() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-auth-alias-\(UUID().uuidString)")
        let first = tokens("alias-first", expiry: Date().addingTimeInterval(600), accountID: "account-one")
        let second = tokens("alias-second", expiry: Date().addingTimeInterval(600), accountID: "account-two")
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        await store.upsert(Account(alias: "same", accountID: first.accountId, accessToken: first.accessToken))
        let inserted = await store.upsert(Account(
            alias: "same",
            accountID: second.accountId,
            accessToken: second.accessToken,
            credentialSource: AccountCredentialSource(kind: .legacySnapshot, path: root.appendingPathComponent("legacy.auth.json").path)
        ))
        XCTAssertEqual(inserted.alias, "same-2")
        let accounts = await store.all()
        XCTAssertEqual(Set(accounts.map(\.accountID)), Set([first.accountId, second.accountId]))
        XCTAssertEqual(Set(accounts.map(\.alias)), Set(["same", "same-2"]))
        try? FileManager.default.removeItem(at: root)
    }

}
