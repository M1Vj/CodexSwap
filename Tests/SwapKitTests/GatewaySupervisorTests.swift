import Darwin
import Foundation
import XCTest
@testable import SwapKit

@MainActor
final class GatewaySupervisorTests: XCTestCase {
    nonisolated private static let fakeHash = "$2a$10$" + String(repeating: "a", count: 53)

    func testLegacyExternalSettingsDefaultToDisabledEmbeddedGateway() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("settings.json")
        try Data(#"{"endpoint":"https://former.example","allowsRemote":true,"pollSeconds":45}"#.utf8).write(to: file)
        let store = GatewaySettingsStore(url: file)
        let migrated = try XCTUnwrap(store.load())
        XCTAssertFalse(migrated.embeddedGatewayEnabled)
        XCTAssertEqual(migrated.port, 58_433)
        XCTAssertEqual(migrated.pollSeconds, 45)
        XCTAssertEqual(migrated.connection.endpoint, "http://127.0.0.1:58433")
    }

    func testGeneratedConfigUsesPrivatePathsAndOnlyAHashedKey() async throws {
        let directory = try temporaryDirectory().appendingPathComponent("synthetic auth # group")
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort())
        await supervisor.configure(settings)
        try await eventually { await supervisor.runtime.phase == .running }

        let config = directory.appendingPathComponent("config.yaml")
        let contents = try String(contentsOf: config, encoding: .utf8)
        let generated = try XCTUnwrap(keys.readEmbedded())
        XCTAssertEqual(generated.utf8.count, 64)
        XCTAssertTrue(generated.allSatisfy(\.isHexDigit))
        XCTAssertTrue(contents.contains(#"host: "127.0.0.1""#))
        XCTAssertTrue(contents.contains("port: \(settings.port)"))
        XCTAssertTrue(contents.contains("allow-remote: false"))
        XCTAssertTrue(contents.contains("request-log: false"))
        XCTAssertTrue(contents.contains("usage-statistics-enabled: false"))
        XCTAssertTrue(contents.contains("secret-key: \"\(Self.fakeHash)\""))
        XCTAssertTrue(contents.contains(directory.appendingPathComponent("auth").path))
        XCTAssertEqual(try permissions(config), 0o600)
        XCTAssertEqual(try permissions(directory.appendingPathComponent("auth")), 0o700)
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                XCTAssertFalse(try Data(contentsOf: file).range(of: Data(generated.utf8)) != nil)
            }
        }
    }

    func testCrashBacksOffRestartsAndStopReapsTheChildWhileReusingTheKey() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = try fixtureSupervisor(directory, keys: keys, backoff: .milliseconds(500))
        addTeardownBlock { await supervisor.stop() }
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort())
        await supervisor.configure(settings)
        try await eventually { await supervisor.runtime.phase == .running }
        let first = await supervisor.processIdentifier
        let pid = try XCTUnwrap(first)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        try await eventually { await supervisor.runtime.phase == .crashed }

        let crash = await supervisor.runtime
        XCTAssertNotNil(crash.lastError)
        try await Task.sleep(for: .milliseconds(150))
        let waiting = await supervisor.processIdentifier
        XCTAssertNil(waiting, "A crashed process must back off before relaunching")
        try await eventually { await supervisor.runtime.phase == .running }
        let relaunched = await supervisor.processIdentifier
        XCTAssertNotEqual(relaunched, first)
        XCTAssertEqual(keys.writes, 1)

        await supervisor.stop()
        let stopped = await supervisor.runtime
        XCTAssertEqual(stopped.phase, .stopped)
        XCTAssertEqual(kill(try XCTUnwrap(relaunched), 0), -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: GatewayInstance.file(in: directory).path))

        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .running }
        XCTAssertEqual(keys.writes, 1)
        await supervisor.stop()
    }

    func testMissingExecutableReportsFailureWithoutLaunchingOrGeneratingKey() async throws {
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: directory.appendingPathComponent("missing"),
                                           keys: keys, initialBackoff: .milliseconds(35))
        addTeardownBlock { await supervisor.stop() }
        await supervisor.configure(EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: try freePort()))
        try await eventually { await supervisor.runtime.phase == .crashed }
        let initial = await supervisor.runtime
        try await Task.sleep(for: .milliseconds(120))
        let later = await supervisor.runtime
        let pid = await supervisor.processIdentifier
        XCTAssertEqual(initial, later)
        XCTAssertTrue(later.lastError?.contains("executable is missing") == true)
        XCTAssertNil(pid)
        XCTAssertEqual(keys.writes, 0)
    }

    func testStderrRedactsSplitSecretsAndStaysCapped() throws {
        let logPath = try temporaryDirectory().appendingPathComponent("stderr.log")
        let log = try GatewayProcessLog(url: logPath, secrets: ["planted-secret"], maxBytes: 128)
        log.consume(Data("key planted-".utf8))
        log.consume(Data("secret\nAuthorization: Bearer synthetic-token\n".utf8))
        let sanitized = try String(contentsOf: logPath, encoding: .utf8)
        XCTAssertTrue(sanitized.contains("key [redacted]"))
        XCTAssertTrue(sanitized.contains("Bearer [redacted]"))
        XCTAssertFalse(sanitized.contains("planted-secret"))
        XCTAssertFalse(sanitized.contains("synthetic-token"))
        log.consume(Data(#"{"id_token":"synthetic-id-secret","refresh_token":"synthetic-refresh-secret"}"#.utf8) + Data("\n".utf8))
        log.finish()
        let tokenLine = try String(contentsOf: logPath, encoding: .utf8)
        XCTAssertFalse(tokenLine.contains("synthetic-id-secret"))
        XCTAssertFalse(tokenLine.contains("synthetic-refresh-secret"))
        log.consume(Data(String(repeating: "x", count: 256).utf8))
        log.consume(Data("\n".utf8))
        for _ in 0..<8 { log.consume(Data("another safe diagnostic line\n".utf8)) }
        log.finish()
        XCTAssertLessThanOrEqual(try Data(contentsOf: logPath).count, 128)
        XCTAssertEqual(try permissions(logPath), 0o600)
    }

    func testBuiltGatewayIntegration() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["CODEXSWAP_GATEWAY_TEST_BINARY"] else {
            throw XCTSkip("Build the gateway and set CODEXSWAP_GATEWAY_TEST_BINARY to run the SDK integration.")
        }
        let binary = URL(fileURLWithPath: binaryPath)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary.path))
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: binary, keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port)
        let syntheticCatalog = Data(#"{"models":[{"slug":"synthetic-gateway-model"}]}"#.utf8)
        try await supervisor.writeModelCatalog(syntheticCatalog)
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) { await supervisor.runtime.phase == .running }
        let runtime = await supervisor.runtime
        XCTAssertEqual(runtime.connection.status, .reachable)
        XCTAssertEqual(runtime.connection.accounts, [])
        let version = try XCTUnwrap(runtime.connection.version)
        let key = try XCTUnwrap(keys.readEmbedded())
        let config = try String(contentsOf: directory.appendingPathComponent("config.yaml"), encoding: .utf8)
        XCTAssertFalse(config.contains(key))
        XCTAssertTrue(config.contains("secret-key: \"$2"))
        let pid = await supervisor.processIdentifier

        let curl = Process()
        let response = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["--noproxy", "*", "--silent", "--show-error", "--fail", "--max-time", "3",
                          settings.connection.endpoint + "/backend-api/codex/models"]
        curl.environment = ["HOME": directory.path]
        curl.standardOutput = response
        try curl.run()
        let body = response.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        XCTAssertEqual(curl.terminationStatus, 0)
        XCTAssertEqual(body, syntheticCatalog)
        await supervisor.stop()
        XCTAssertEqual(kill(try XCTUnwrap(pid), 0), -1)
        let unauthenticated = try CLIProxyAPIClient(configuration: settings.connection, managementKey: key)
        let afterStop = await unauthenticated.identifiesEmbeddedInstance(UUID())
        XCTAssertFalse(afterStop)
        print("Gateway integration: 127.0.0.1:\(port), CLIProxyAPI \(version), 0 credentials, catalog matched, child reaped")
    }

    func testGivenIsolatedBuiltGatewayWhenManagingAccountsThenOAuthCancelsAndFileControlsRoundTrip() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["CODEXSWAP_GATEWAY_TEST_BINARY"] else {
            throw XCTSkip("Build the gateway and set CODEXSWAP_GATEWAY_TEST_BINARY to run the SDK integration.")
        }
        guard canBindLoopback(port: 1455) else { throw XCTSkip("Codex’s registered callback port is already in use.") }
        let directory = try temporaryDirectory()
        let keys = TestGatewayKeys()
        let supervisor = GatewaySupervisor(dataDirectory: directory, binary: URL(fileURLWithPath: binaryPath), keys: keys)
        addTeardownBlock { await supervisor.stop() }
        let port = try freePort()
        let settings = EmbeddedGatewaySettings(embeddedGatewayEnabled: true, port: port)
        await supervisor.configure(settings)
        try await eventually(timeout: .seconds(16)) { await supervisor.runtime.phase == .running }
        let pid = await supervisor.processIdentifier
        let management = try await supervisor.accountManagement()

        let codex = try XCTUnwrap(GatewayOAuthProvider.builtIn.first { $0.id == "codex" })
        let session = try await management.startOAuth(codex)
        XCTAssertEqual(session.url.scheme, "https")
        XCTAssertEqual(session.url.host(), "auth.openai.com")
        XCTAssertFalse(session.state.isEmpty)
        XCTAssertFalse(canBindLoopback(port: 1455))
        let pending = try await management.status(session)
        XCTAssertEqual(pending, "wait")
        let cancelled = try await management.cancelOAuth(session)
        XCTAssertTrue(cancelled)
        let cancelledStatus = try await management.status(session)
        XCTAssertEqual(cancelledStatus, "error")
        try await eventually { self.canBindLoopback(port: 1455) }
        print("Gateway G2 integration: Codex HTTPS URL and state validated, pending session cancelled, callback port closed")

        let email = "synthetic-gateway@example.test"
        let authFile = directory.appendingPathComponent("auth/synthetic+gateway.json")
        let credential = Data(#"{"type":"codex","email":"\#(email)","access_token":"fake-access-for-g2","refresh_token":"fake-refresh-for-g2","id_token":"fake-id-for-g2","expired":"2099-01-01T00:00:00Z","last_refresh":"2026-01-01T00:00:00Z"}"#.utf8)
        try credential.write(to: authFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
        try await eventually(timeout: .seconds(8)) {
            await supervisor.refreshAccounts()
            return await supervisor.runtime.connection.accounts.contains { $0.email == email && $0.canManage }
        }
        let accounts = await supervisor.runtime.connection.accounts
        let account = try XCTUnwrap(accounts.first)
        XCTAssertEqual(account.provider, "codex")
        try await management.setDisabled(true, for: account)
        await supervisor.refreshAccounts()
        let disabled = await supervisor.runtime.connection.accounts.first?.disabled
        XCTAssertEqual(disabled, true)
        try await management.setDisabled(false, for: account)
        await supervisor.refreshAccounts()
        let enabled = await supervisor.runtime.connection.accounts.first?.disabled
        XCTAssertEqual(enabled, false)
        try await management.remove(account)
        await supervisor.refreshAccounts()
        let remaining = await supervisor.runtime.connection.accounts
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authFile.path))
        let log = try String(contentsOf: directory.appendingPathComponent("stderr.log"), encoding: .utf8)
        for secret in ["fake-access-for-g2", "fake-refresh-for-g2", "fake-id-for-g2", session.state] {
            XCTAssertFalse(log.contains(secret))
        }
        await supervisor.stop()
        XCTAssertEqual(kill(try XCTUnwrap(pid), 0), -1)
        XCTAssertFalse(canConnectLoopback(port: port))
        XCTAssertTrue(canBindLoopback(port: 1455))
        print("Gateway G2 integration: isolated port \(port), synthetic credential disabled, enabled, and removed; redaction and shutdown checked")
    }

    private func fixtureSupervisor(_ directory: URL, keys: TestGatewayKeys,
                                   backoff: Duration = .milliseconds(100)) throws -> GatewaySupervisor {
        let fixture = directory.deletingLastPathComponent().appendingPathComponent("test-gateway-\(UUID().uuidString)")
        try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: fixture)
        addTeardownBlock { try FileManager.default.removeItem(at: fixture) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        return GatewaySupervisor(dataDirectory: directory, binary: fixture, keys: keys,
                                 hash: { _, _, _ in Self.fakeHash },
                                 probe: { _, _ in GatewaySnapshot(status: .reachable, version: "v8.1.8") },
                                 initialBackoff: backoff)
    }

    private func eventually(timeout: Duration = .seconds(4), condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while .now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw TestError.timedOut
    }

    private func temporaryDirectory() throws -> URL {
        // Foundation's macOS temporaryDirectory can ignore an exported TMPDIR.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func permissions(_ file: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
    }

    private func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                guard Darwin.bind(fd, pointer, length) == 0, getsockname(fd, pointer, &length) == 0 else {
                    throw POSIXError(.EADDRNOTAVAIL)
                }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func canBindLoopback(port: Int) -> Bool {
        loopbackSocket(port: port) { Darwin.bind($0, $1, $2) == 0 }
    }

    private func canConnectLoopback(port: Int) -> Bool {
        loopbackSocket(port: port) { Darwin.connect($0, $1, $2) == 0 }
    }

    private func loopbackSocket(port: Int, operation: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private enum TestError: Error { case timedOut }
}

private final class TestGatewayKeys: EmbeddedGatewayKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private var saveCount = 0

    var writes: Int { lock.withLock { saveCount } }
    func readEmbedded() -> String? { lock.withLock { key } }
    func saveEmbedded(_ key: String) {
        lock.withLock {
            self.key = key
            saveCount += 1
        }
    }
}
