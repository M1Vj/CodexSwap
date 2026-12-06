import Foundation
import XCTest
@testable import SwapKit

private actor StandaloneRefreshStub {
    private let outcome: Result<CodexTokens, Error>
    private let delayNanoseconds: UInt64
    private var calls = 0

    init(outcome: Result<CodexTokens, Error>, delayNanoseconds: UInt64 = 0) {
        self.outcome = outcome
        self.delayNanoseconds = delayNanoseconds
    }

    func refresh(_ token: String) async throws -> CodexTokens {
        XCTAssertFalse(token.isEmpty)
        calls += 1
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        return try outcome.get()
    }

    func callCount() -> Int { calls }
}

private actor ExecutorProgressProbe {
    private var marks = 0

    func mark() { marks += 1 }
    func value() -> Int { marks }
}

private actor StandaloneCancellationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor StandaloneOverlapGate {
    private var held: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false

    func hold() async {
        entered = true
        if released { return }
        await withCheckedContinuation { held = $0 }
    }

    func release() {
        released = true
        held?.resume()
        held = nil
    }
}

private final class StandaloneHTTPRefreshGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    func hold() {
        condition.lock()
        entered = true
        while !released { condition.wait() }
        condition.unlock()
    }

    func isEntered() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

final class StandaloneCredentialRenewalTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots.removeAll()
        super.tearDown()
    }

    func testExpiredOwnedCredentialRotatesAndPreservesUnknownAuthFields() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }

        let result = await renewal.renew(fixture.account, store: fixture.store)

        guard case .renewed(let account) = result else { return XCTFail("expected renewal, got \(result)") }
        XCTAssertEqual(account.accessToken, fresh.accessToken)
        XCTAssertEqual(account.refreshToken, fresh.refreshToken)
        XCTAssertFalse(account.needsLogin)
        let callCount = await stub.callCount()
        XCTAssertEqual(callCount, 1)
        let document = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.authURL)) as? [String: Any]
        )
        XCTAssertEqual(document["future_root_field"] as? String, "preserved")
        let tokenDocument = try XCTUnwrap(document["tokens"] as? [String: Any])
        XCTAssertEqual(tokenDocument["future_token_field"] as? String, "preserved")
        XCTAssertEqual(tokenDocument["refresh_token"] as? String, fresh.refreshToken)
    }

    func testConcurrentRenewalsRedeemOneRefreshTokenGeneration() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let refreshGate = StandaloneOverlapGate()
        let lockWait = ExecutorProgressProbe()
        let first = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            await refreshGate.hold()
            return try await stub.refresh(token)
        }
        let second = StandaloneCredentialRenewal(
            supportDirectory: fixture.support,
            onLockContention: { await lockWait.mark() }
        ) { token in
            try await stub.refresh(token)
        }

        async let firstResult = first.renew(fixture.account, store: fixture.store)
        let clock = ContinuousClock()
        let refreshDeadline = clock.now.advanced(by: .seconds(5))
        while !(await refreshGate.entered), clock.now < refreshDeadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        guard await refreshGate.entered else {
            await refreshGate.release()
            _ = await firstResult
            return XCTFail("First renewal did not reach the synthetic refresh")
        }
        async let secondResult = second.renew(fixture.account, store: fixture.store)
        let contentionDeadline = clock.now.advanced(by: .seconds(5))
        while await lockWait.value() == 0, clock.now < contentionDeadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let observedContention = await lockWait.value()
        await refreshGate.release()
        let results = await [firstResult, secondResult]
        XCTAssertEqual(observedContention, 1, "Second renewal must contend before releasing the first")

        // Report categories only; a renewed result can contain credential data.
        let categories = results.map { result -> String in
            switch result {
            case .renewed: return "renewed"
            case .notOwned: return "notOwned"
            case .unavailable: return "unavailable"
            case .invalidated: return "invalidated"
            }
        }
        XCTAssertEqual(categories, ["renewed", "renewed"], "Both callers must observe renewal")
        let callCount = await stub.callCount()
        let stored = await fixture.store.account("standalone")
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(stored?.refreshToken, fresh.refreshToken)
    }

    func testSequentialRenewalsDoNotSignalLockContention() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let lockWait = ExecutorProgressProbe()
        let renewal = StandaloneCredentialRenewal(
            supportDirectory: fixture.support,
            onLockContention: { await lockWait.mark() }
        ) { token in
            try await stub.refresh(token)
        }

        let first = await renewal.renew(fixture.account, store: fixture.store)
        let second = await renewal.renew(fixture.account, store: fixture.store)
        guard case .renewed = first, case .renewed = second else {
            return XCTFail("Both sequential calls must observe renewal")
        }
        let observedContention = await lockWait.value()
        let callCount = await stub.callCount()
        XCTAssertEqual(observedContention, 0)
        XCTAssertEqual(callCount, 1)
    }

    func testContendedAsyncLockAcquisitionKeepsExecutorProgress() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let holder = try StandaloneHomesLock.acquire(supportDirectory: fixture.support)
        defer { holder.release() }
        let probe = ExecutorProgressProbe()
        let waiterCount = max(32, ProcessInfo.processInfo.activeProcessorCount * 4)
        let waiters = (0..<waiterCount).map { _ in
            Task {
                await probe.mark()
                do {
                    let lock = try await StandaloneHomesLock.acquireAsync(
                        supportDirectory: fixture.support,
                        timeout: 10
                    )
                    lock.release()
                } catch {}
            }
        }

        let readyDeadline = Date().addingTimeInterval(5)
        while await probe.value() < waiterCount, Date() < readyDeadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let readyCount = await probe.value()
        XCTAssertEqual(readyCount, waiterCount)

        let progressStartedAt = Date()
        let progress = Task {
            await probe.mark()
            return true
        }
        let progressed = await progress.value
        XCTAssertTrue(progressed)
        XCTAssertLessThan(Date().timeIntervalSince(progressStartedAt), 2.0)

        for waiter in waiters { waiter.cancel() }
        for waiter in waiters { await waiter.value }
    }

    func testContendedAsyncLockCancellationReturnsWithoutWaitingForTimeout() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let holder = try StandaloneHomesLock.acquire(supportDirectory: fixture.support)
        let waiter = Task {
            try await StandaloneHomesLock.acquireAsync(
                supportDirectory: fixture.support,
                timeout: 35
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let canceledAt = Date()
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(canceledAt), 2.5)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        holder.release()
    }

    func testAppEngineRenewsNeedsLoginStandaloneBeforeExternalRecovery() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let usage = AppEngineRecoveryUsageStub()
        let route = TokenRefreshURLProtocol.register { _ in
            let response = [
                "access_token": fresh.accessToken,
                "refresh_token": fresh.refreshToken,
                "id_token": fresh.idToken,
            ]
            return (200, try! JSONSerialization.data(withJSONObject: response))
        }
        defer { route.invalidate() }
        let refresher = TokenRefresher(
            session: route.session,
            url: route.url
        )
        let settings = SettingsStore(url: fixture.support.appendingPathComponent("settings.json"))
        let engine = AppEngine(
            store: fixture.store,
            settingsStore: settings,
            usage: usage,
            refresher: refresher,
            supportDir: fixture.support
        )

        await engine.recoverBlockedAuthentication()

        let recovered = await fixture.store.account("standalone")
        XCTAssertEqual(recovered?.accessToken, fresh.accessToken)
        XCTAssertFalse(recovered?.needsLogin ?? true)
        let usageCalls = await usage.callCount()
        XCTAssertEqual(usageCalls, 0)
    }

    func testExternalNativeCredentialIsNeverRedeemed() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let outside = fixture.support.deletingLastPathComponent().appendingPathComponent("external-auth-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: fixture.authURL, to: outside)
        roots.append(outside)
        var account = fixture.account
        account.credentialSource = AccountCredentialSource(kind: .nativeAuth, path: outside.path)
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }

        let result = await renewal.renew(account, store: fixture.store)

        XCTAssertEqual(result, .notOwned)
        let callCount = await stub.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testInvalidatedRefreshIsReportedWithoutReplacingSource() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let before = try Data(contentsOf: fixture.authURL)
        let stub = StandaloneRefreshStub(outcome: .failure(RefreshError.sessionInvalidated))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }

        let result = await renewal.renew(fixture.account, store: fixture.store)

        XCTAssertEqual(result, .invalidated)
        XCTAssertEqual(try Data(contentsOf: fixture.authURL), before)
        let callCount = await stub.callCount()
        XCTAssertEqual(callCount, 1)
    }

    func testCallerCancellationDuringRefreshPersistsAndCommitsRotatedTokens() async throws {
        let fixture = try await makeFixture(label: "R1", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("R2", expiry: Date().addingTimeInterval(86_400))
        let gate = StandaloneCancellationGate()
        let calls = ExecutorProgressProbe()
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { _ in
            await calls.mark()
            await gate.hold()
            try Task.checkCancellation()
            return fresh
        }
        let task = Task { await renewal.renew(fixture.account, store: fixture.store, force: true) }
        let deadline = Date().addingTimeInterval(5)
        while !(await gate.entered), Date() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        await gate.release()
        let result = await task.value
        guard case .renewed(let renewed) = result else { return XCTFail("rotation must survive caller cancellation") }
        XCTAssertEqual(renewed.tokens, fresh)
        XCTAssertEqual(try CodexAuth.read(fixture.authURL).tokens, fresh)
        let stored = await fixture.store.account(fixture.account.alias)
        XCTAssertEqual(stored?.tokens, fresh)
        XCTAssertFalse(stored?.needsLogin ?? true)
        let reloadedStore = AccountStore(url: fixture.support.appendingPathComponent("accounts.json"), ambientNativeAccountProvider: { nil })
        let reloaded = await reloadedStore.account(fixture.account.alias)
        XCTAssertEqual(reloaded?.tokens, fresh)
        let attempts = await calls.value()
        XCTAssertEqual(attempts, 1)
    }

    func testCallerCancellationAfterHTTPRequestIsSentPreservesRotatedTokens() async throws {
        let fixture = try await makeFixture(label: "HTTP-R1", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("HTTP-R2", expiry: Date().addingTimeInterval(86_400))
        let gate = StandaloneHTTPRefreshGate()
        let route = TokenRefreshURLProtocol.register { _ in
            gate.hold()
            let response = ["access_token": fresh.accessToken, "refresh_token": fresh.refreshToken, "id_token": fresh.idToken]
            return (200, try! JSONSerialization.data(withJSONObject: response))
        }
        defer {
            gate.release()
            route.invalidate()
        }
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support, refresher: TokenRefresher(
            session: route.session, url: route.url
        ))
        let task = Task { await renewal.renew(fixture.account, store: fixture.store, force: true) }
        let deadline = Date().addingTimeInterval(5)
        while !gate.isEntered(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(gate.isEntered(), "the HTTP refresh request must have been sent before cancellation")
        task.cancel()
        gate.release()
        let result = await task.value
        guard case .renewed(let renewed) = result else { return XCTFail("the sent HTTP request must finish and preserve rotation") }
        XCTAssertEqual(renewed.tokens, fresh)
        XCTAssertEqual(try CodexAuth.read(fixture.authURL).tokens, fresh)
        let reloadedStore = AccountStore(url: fixture.support.appendingPathComponent("accounts.json"), ambientNativeAccountProvider: { nil })
        let committed = await reloadedStore.account(fixture.account.alias)
        XCTAssertEqual(committed?.tokens, fresh)
    }

    func testProactiveTickRenewsIdleStandaloneTwentyHoursBeforeExpiry() async throws {
        let fixture = try await makeFixture(label: "idle", expiry: Date().addingTimeInterval(20 * 3_600))
        let fresh = tokens("rotated-idle", expiry: Date().addingTimeInterval(3 * 86_400))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }
        let coordinator = CredentialRenewalCoordinator(store: fixture.store, standaloneRenewal: renewal) { _ in
            XCTFail("standalone must not launch the owner CLI")
            return false
        }
        let engine = AppEngine(
            store: fixture.store,
            settingsStore: SettingsStore(url: fixture.support.appendingPathComponent("settings.json")),
            usage: AppEngineRecoveryUsageStub(),
            configManager: CodexConfigManager(codexHome: fixture.support, supportDir: fixture.support),
            taskStore: TaskStore(url: fixture.support.appendingPathComponent("tasks.json")),
            taskRunning: TaskRunner(),
            autoLog: AutomationLog(url: fixture.support.appendingPathComponent("automation.log")),
            supportDir: fixture.support,
            networkCheck: { true },
            credentialRenewalCoordinator: coordinator
        )

        await engine.proactiveCredentialRenewalTick()

        let calls = await stub.callCount()
        let stored = await fixture.store.account(fixture.account.alias)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(stored?.accessToken, fresh.accessToken)
        XCTAssertEqual(stored?.refreshToken, fresh.refreshToken)
        XCTAssertEqual(try CodexAuth.read(fixture.authURL).tokens, fresh)
    }

    func testRejectedReusedRefreshAdoptsNewerSourceWithoutRetry() async throws {
        let fixture = try await makeFixture(label: "reused", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("owner-rotated", expiry: Date().addingTimeInterval(86_400))
        let calls = ExecutorProgressProbe()
        let authURL = fixture.authURL
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { _ in
            await calls.mark()
            try CodexAuth.write(fresh, to: authURL)
            let error = Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)
            XCTAssertEqual(TokenRefresher.errorCode(error), "refresh_token_reused")
            throw RefreshError.sessionInvalidated
        }

        let result = await renewal.renew(fixture.account, store: fixture.store)

        guard case .renewed(let renewed) = result else { return XCTFail("expected newer source adoption") }
        XCTAssertEqual(renewed.tokens, fresh)
        let count = await calls.value()
        XCTAssertEqual(count, 1)
    }

    func testExclusiveCutoverLockReturnsUnavailableInsteadOfNotOwned() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }
        let cutoverDirectory = CutoverFiles.directory(in: fixture.support)

        do {
            let exclusiveLock = try CutoverLock(directory: cutoverDirectory, exclusive: true)
            let busyResult = await renewal.renew(fixture.account, store: fixture.store)
            withExtendedLifetime(exclusiveLock) {}
            XCTAssertEqual(busyResult, .unavailable)
            let callsWhileLocked = await stub.callCount()
            XCTAssertEqual(callsWhileLocked, 0)
        }

        let afterRelease = await renewal.renew(fixture.account, store: fixture.store)
        guard case .renewed(let renewed) = afterRelease else {
            return XCTFail("expected renewal after exclusive cutover lock release, got \(afterRelease)")
        }
        XCTAssertEqual(renewed.accessToken, fresh.accessToken)
        let totalCalls = await stub.callCount()
        XCTAssertEqual(totalCalls, 1)
    }

    func testCorruptCutoverJournalReturnsUnavailableAndReleasesSharedLock() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }
        let coordinator = CredentialRenewalCoordinator(store: fixture.store, standaloneRenewal: renewal) { _ in
            XCTFail("standalone must not launch the owner CLI")
            return false
        }
        let cutoverDirectory = CutoverFiles.directory(in: fixture.support)
        try CutoverFiles.prepareDirectory(cutoverDirectory)
        let journalURL = CutoverJournal.url(in: cutoverDirectory)
        try Data("{corrupt-journal".utf8).write(to: journalURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)

        let standaloneResult = await renewal.renew(fixture.account, store: fixture.store)
        XCTAssertEqual(standaloneResult, .unavailable)
        let callsAfterStandalone = await stub.callCount()
        XCTAssertEqual(callsAfterStandalone, 0)
        do {
            let exclusiveAfterStandalone = try CutoverLock(directory: cutoverDirectory, exclusive: true)
            withExtendedLifetime(exclusiveAfterStandalone) {}
        }

        let coordinatorResult = await coordinator.renew(fixture.account, force: true)
        XCTAssertEqual(coordinatorResult, .unavailable)
        let callsAfterCoordinator = await stub.callCount()
        XCTAssertEqual(callsAfterCoordinator, 0)
        let cooldownAfterCorruptJournal = await coordinator.failureCooldownCount
        XCTAssertEqual(cooldownAfterCorruptJournal, 0)
        do {
            let exclusiveAfterCoordinator = try CutoverLock(directory: cutoverDirectory, exclusive: true)
            withExtendedLifetime(exclusiveAfterCoordinator) {}
        }

        try FileManager.default.removeItem(at: journalURL)
        let recovered = await coordinator.renew(fixture.account, force: true)
        guard case .renewed(let renewed) = recovered else {
            return XCTFail("expected renewal once corrupt journal is removed, got \(recovered)")
        }
        XCTAssertEqual(renewed.accessToken, fresh.accessToken)
        let totalCalls = await stub.callCount()
        XCTAssertEqual(totalCalls, 1)
    }

    func testCoordinatorBusyCutoverLockReturnsUnavailableWithoutCooldownFailure() async throws {
        let fixture = try await makeFixture(label: "old", expiry: Date().addingTimeInterval(-60))
        let fresh = tokens("fresh", expiry: Date().addingTimeInterval(3_600))
        let stub = StandaloneRefreshStub(outcome: .success(fresh))
        let renewal = StandaloneCredentialRenewal(supportDirectory: fixture.support) { token in
            try await stub.refresh(token)
        }
        let coordinator = CredentialRenewalCoordinator(store: fixture.store, standaloneRenewal: renewal) { _ in
            XCTFail("standalone must not launch the owner CLI")
            return false
        }
        let cutoverDirectory = CutoverFiles.directory(in: fixture.support)

        do {
            let exclusiveLock = try CutoverLock(directory: cutoverDirectory, exclusive: true)
            let busyResult = await coordinator.renew(fixture.account, force: true)
            withExtendedLifetime(exclusiveLock) {}
            XCTAssertEqual(busyResult, .unavailable)
            let callsWhileLocked = await stub.callCount()
            XCTAssertEqual(callsWhileLocked, 0)
            let cooldownWhileLocked = await coordinator.failureCooldownCount
            XCTAssertEqual(cooldownWhileLocked, 0)
        }

        let afterRelease = await coordinator.renew(fixture.account, force: true)
        guard case .renewed(let renewed) = afterRelease else {
            return XCTFail("expected immediate renewal after exclusive cutover lock release, got \(afterRelease)")
        }
        XCTAssertEqual(renewed.accessToken, fresh.accessToken)
        let totalCalls = await stub.callCount()
        XCTAssertEqual(totalCalls, 1)
        let cooldownAfterRelease = await coordinator.failureCooldownCount
        XCTAssertEqual(cooldownAfterRelease, 0)
    }

    private func makeFixture(label: String, expiry: Date) async throws -> (
        support: URL,
        authURL: URL,
        account: Account,
        store: AccountStore
    ) {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("standalone-renewal-\(UUID().uuidString)", isDirectory: true)
        roots.append(support)
        let homes = support.appendingPathComponent(CodexLoginLauncher.standaloneHomesDirectoryName, isDirectory: true)
        let home = homes.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: homes.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        let marker = home.appendingPathComponent(CodexLoginLauncher.successMarkerName)
        try Data("completed\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        let authURL = home.appendingPathComponent("auth.json")
        let original = tokens(label, expiry: expiry)
        let document: [String: Any] = [
            "auth_mode": "chatgpt",
            "future_root_field": "preserved",
            "tokens": [
                "id_token": original.idToken,
                "access_token": original.accessToken,
                "refresh_token": original.refreshToken,
                "account_id": original.accountId,
                "future_token_field": "preserved",
            ],
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: authURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
        let account = Account(
            alias: "standalone",
            accountID: original.accountId,
            accessToken: original.accessToken,
            refreshToken: original.refreshToken,
            idToken: original.idToken,
            needsLogin: true,
            credentialSource: AccountCredentialSource(kind: .standaloneHome, path: authURL.path)
        )
        let store = AccountStore(url: support.appendingPathComponent("accounts.json"))
        await store.upsert(account)
        return (support, authURL, account, store)
    }

    private func tokens(_ label: String, expiry: Date, accountID: String = "standalone-account") -> CodexTokens {
        let payload = try! JSONSerialization.data(withJSONObject: [
            "account_id": accountID,
            "exp": Int(expiry.timeIntervalSince1970),
            "jti": label,
        ])
        let encoded = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return CodexTokens(
            idToken: "id-\(label)",
            accessToken: "e30.\(encoded).sig",
            refreshToken: "refresh-\(label)",
            accountId: accountID
        )
    }
}

private actor AppEngineRecoveryUsageStub: UsageFetching {
    private var calls = 0

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        calls += 1
        return [UsageWindow(label: "5h", usedPercent: 1, windowSeconds: 18_000, resetAt: nil)]
    }

    func callCount() -> Int { calls }
}

private final class TokenRefreshURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)

    final class Route: @unchecked Sendable {
        let id: String
        let url: URL
        let session: URLSession

        fileprivate init(id: String, url: URL, session: URLSession) {
            self.id = id
            self.url = url
            self.session = session
        }

        func invalidate() {
            TokenRefreshURLProtocol.removeHandler(for: id)
            session.invalidateAndCancel()
        }

        deinit {
            TokenRefreshURLProtocol.removeHandler(for: id)
            session.invalidateAndCancel()
        }
    }

    private static let routeHeader = "X-CodexSwap-Test-Route"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(_ handler: @escaping Handler) -> Route {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TokenRefreshURLProtocol.self]
        configuration.httpAdditionalHeaders = [routeHeader: id]
        let session = URLSession(configuration: configuration)
        let url = URL(string: "https://auth.openai.test/oauth/token/\(id)")!
        return Route(id: id, url: url, session: session)
    }

    private static func removeHandler(for id: String) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    private static func handler(for request: URLRequest) -> Handler? {
        let key = request.value(forHTTPHeaderField: routeHeader) ?? request.url?.lastPathComponent
        guard let key else { return nil }
        return lock.withLock { handlers[key] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class TokenRefresherRequestTests: XCTestCase {
    func testRefreshMatchesOfficialCodexRequestAndPersistsRotatedToken() async throws {
        let accessToken = jwt(expiry: Date().addingTimeInterval(3_600))
        let route = TokenRefreshURLProtocol.register { request in
            let body = Self.requestBody(request)
            let json = try! XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(json["client_id"], TokenRefresher.clientID)
            XCTAssertEqual(json["grant_type"], "refresh_token")
            XCTAssertEqual(json["refresh_token"], "old-refresh")
            XCTAssertNil(json["scope"])
            let response = [
                "access_token": accessToken,
                "refresh_token": "rotated-refresh",
                "id_token": "rotated-id",
            ]
            return (200, try! JSONSerialization.data(withJSONObject: response))
        }
        defer { route.invalidate() }
        let refresher = TokenRefresher(
            session: route.session,
            url: route.url
        )

        let tokens = try await refresher.refresh(refreshToken: "old-refresh")

        XCTAssertEqual(tokens.refreshToken, "rotated-refresh")
        XCTAssertEqual(tokens.accountId, "standalone-account")
    }

    func testInvalidGrantIsClassifiedAsSessionInvalidated() async {
        let route = TokenRefreshURLProtocol.register { _ in
            (400, Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        defer { route.invalidate() }
        let refresher = TokenRefresher(
            session: route.session,
            url: route.url
        )

        do {
            _ = try await refresher.refresh(refreshToken: "old-refresh")
            XCTFail("expected invalidated refresh")
        } catch let error as RefreshError {
            XCTAssertEqual(error, .sessionInvalidated)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    private func jwt(expiry: Date) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: [
            "account_id": "standalone-account",
            "exp": Int(expiry.timeIntervalSince1970),
        ])
        let encoded = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(encoded).sig"
    }

    private static func requestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
