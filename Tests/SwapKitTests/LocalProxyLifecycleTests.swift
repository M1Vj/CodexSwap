import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class LocalProxyLifecycleTests: XCTestCase, @unchecked Sendable {
    func testAppliedJournalRestoresAdoptedStateAndShutdownReapsProcessGroup() async throws {
        let root = try temporaryDirectory()
        let state = root.appendingPathComponent("previous-owner-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        let marker = state.appendingPathComponent("existing-record")
        try Data("preserve".utf8).write(to: marker)
        let port = try unusedPort()
        try writeJournal(in: root, status: .applied, port: port, state: state)
        let owners = PriorOwners()
        let lifecycle = LocalProxyLifecycle(
            supportDirectory: root, launch: fixtureLaunch(port: port),
            priorOwnerIsStopped: { label in await owners.check(label) }, readinessTimeout: .seconds(5)
        )
        addTeardownBlock { await lifecycle.shutdownLocalProxyForTermination() }

        XCTAssertEqual(lifecycle.legacyJournalStatus, .applied)
        XCTAssertTrue(lifecycle.allowsGatewayStartup())
        try await lifecycle.restoreAppliedLocalProxy()
        try await lifecycle.restoreAppliedLocalProxy()
        let checked = await owners.labels
        XCTAssertEqual(checked, ["fixture-proxy", "fixture-monitor", "fixture-proxy", "fixture-monitor"])
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "preserve")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("OpenCodeProxy").path))
        let pidFile = state.appendingPathComponent("grandchild.pid")
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(pid, 0), 0)

        async let first: Void = lifecycle.shutdownLocalProxy()
        async let second: Void = lifecycle.shutdownLocalProxy()
        _ = await (first, second)
        let pidCheck = Darwin.kill(pid, 0)
        let pidError = errno
        XCTAssertEqual(pidCheck, -1)
        XCTAssertEqual(pidError, ESRCH)
        XCTAssertNoThrow(try OpenCodeProxySupervisor.requireAvailablePort(port))

        try await lifecycle.restoreAppliedLocalProxy()
        await lifecycle.shutdownLocalProxyForTermination()
        XCTAssertNoThrow(try OpenCodeProxySupervisor.requireAvailablePort(port))
        do {
            try await lifecycle.restoreAppliedLocalProxy()
            XCTFail("Restore was admitted after termination")
        } catch is CancellationError {
        }
    }

    func testAppliedJournalRejectsOccupiedPortWithoutCreatingState() async throws {
        let root = try temporaryDirectory()
        let (fd, port) = try boundPort()
        defer { close(fd) }
        XCTAssertEqual(listen(fd, 1), 0)
        try writeJournal(in: root, status: .applied, port: port)
        let lifecycle = LocalProxyLifecycle(supportDirectory: root, launch: fixtureLaunch(port: port),
                                            priorOwnerIsStopped: { _ in true }, readinessTimeout: .zero)
        do {
            try await lifecycle.restoreAppliedLocalProxy()
            XCTFail("Restore accepted an occupied port")
        } catch {
            XCTAssertEqual(error as? OpenCodeProxyError, .portUnavailable)
        }
        await lifecycle.shutdownLocalProxy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("OpenCodeProxy").path))
    }

    func testAppliedJournalChecksBothPriorOwnersBeforeStarting() async throws {
        let root = try temporaryDirectory()
        let port = try unusedPort()
        try writeJournal(in: root, status: .applied, port: port)
        let lifecycle = LocalProxyLifecycle(
            supportDirectory: root, launch: fixtureLaunch(port: port),
            priorOwnerIsStopped: { $0 == "fixture-proxy" }, readinessTimeout: .seconds(1)
        )
        addTeardownBlock { await lifecycle.shutdownLocalProxy() }
        do {
            try await lifecycle.restoreAppliedLocalProxy()
            XCTFail("Restore accepted a running prior monitor")
        } catch {
            XCTAssertEqual(error as? LocalProxyLifecycleError, .priorOwnerUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("OpenCodeProxy").path))
    }

    func testGatewayStartupFailsClosedForInterruptedFailedOrUnreadableJournals() async throws {
        let root = try temporaryDirectory()
        let lifecycle = LocalProxyLifecycle(supportDirectory: root, launch: nil)
        XCTAssertEqual(lifecycle.legacyJournalStatus, .absent)
        XCTAssertTrue(lifecycle.allowsGatewayStartup())

        let blocked: [LocalProxyLifecycle.LegacyJournalStatus] = [.applying, .rollingBack, .rollbackFailed]
        for status in blocked {
            try writeJournal(in: root, status: status)
            XCTAssertEqual(lifecycle.legacyJournalStatus, status)
            XCTAssertFalse(lifecycle.allowsGatewayStartup(), status.rawValue)
            do {
                try await lifecycle.restoreAppliedLocalProxy()
                XCTFail("Restore accepted \(status.rawValue)")
            } catch {
                XCTAssertEqual(error as? LocalProxyLifecycleError, .journalRequiresRecovery)
            }
        }

        let file = try writeJournal(in: root, status: .rolledBack)
        XCTAssertTrue(lifecycle.allowsGatewayStartup())
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(lifecycle.legacyJournalStatus, .unreadable)
        XCTAssertFalse(lifecycle.allowsGatewayStartup())
        do {
            try await lifecycle.restoreAppliedLocalProxy()
            XCTFail("Restore accepted malformed JSON")
        } catch {
            XCTAssertEqual(error as? LocalProxyLifecycleError, .journalUnavailable)
        }

        try writeJournal(in: root, status: .applied)
        XCTAssertTrue(lifecycle.allowsGatewayStartup())
        let snapshot = try Data(contentsOf: file)
        var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        journal["phase2Baseline"] = ["proxyPort": 58432]
        try JSONSerialization.data(withJSONObject: journal).write(to: file)
        XCTAssertEqual(lifecycle.legacyJournalStatus, .unreadable)
        XCTAssertFalse(lifecycle.allowsGatewayStartup())

        try snapshot.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(lifecycle.legacyJournalStatus, .unreadable)
        XCTAssertFalse(lifecycle.allowsGatewayStartup())
    }

    func testTerminalJournalsRequireV1Fields() throws {
        let root = try temporaryDirectory()
        let lifecycle = LocalProxyLifecycle(supportDirectory: root, launch: nil)
        for status in [LocalProxyLifecycle.LegacyJournalStatus.applied, .rolledBack] {
            let file = try writeJournal(in: root, status: status)
            XCTAssertTrue(lifecycle.allowsGatewayStartup())
            let snapshot = try Data(contentsOf: file)
            let original = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
            for field in ["schemaVersion", "id", "status", "configuration", "originalGateway", "proxyPort",
                          "loadedServices", "imports", "accounts", "completed", "importWriteStarted", "credentialsPublished"] {
                var invalid = original
                invalid.removeValue(forKey: field)
                try JSONSerialization.data(withJSONObject: invalid).write(to: file)
                XCTAssertEqual(lifecycle.legacyJournalStatus, .unreadable, "\(status.rawValue): missing \(field)")
                XCTAssertFalse(lifecycle.allowsGatewayStartup(), "\(status.rawValue): missing \(field)")
            }
        }
    }

    func testRolledBackJournalRequiresAllStepsToBeUndone() throws {
        let root = try temporaryDirectory()
        let lifecycle = LocalProxyLifecycle(supportDirectory: root, launch: nil)
        let file = try writeJournal(in: root, status: .rolledBack)
        XCTAssertTrue(lifecycle.allowsGatewayStartup())
        let snapshot = try Data(contentsOf: file)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        let unfinished: [[String: Any]] = [["completed": ["preflight"]], ["pending": "preflight"]]
        for change in unfinished {
            let invalid = original.merging(change) { _, unfinished in unfinished }
            try JSONSerialization.data(withJSONObject: invalid).write(to: file)
            XCTAssertEqual(lifecycle.legacyJournalStatus, .unreadable)
            XCTAssertFalse(lifecycle.allowsGatewayStartup())
        }
    }

    func testAdoptedStateDirectoryRequiresSafeOwnershipAndPermissions() throws {
        let root = try temporaryDirectory()
        let state = root.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        XCTAssertNoThrow(try OpenCodeProxySupervisor.validateExistingStateDirectory(state))
        let link = root.appendingPathComponent("owned-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: state)
        if getuid() != 0 {
            XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(link))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: state.path)
        XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(state))
        XCTAssertThrowsError(try OpenCodeProxySupervisor.validateExistingStateDirectory(root.appendingPathComponent("missing")))
    }

    func testDefaultStateDirectoryRejectsAdoptedDirectoryPermissions() async throws {
        let root = try temporaryDirectory()
        let state = root.appendingPathComponent("OpenCodeProxy", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        let port = try unusedPort()
        try writeJournal(in: root, status: .applied, port: port)
        let lifecycle = LocalProxyLifecycle(supportDirectory: root, launch: fixtureLaunch(port: port),
                                            priorOwnerIsStopped: { _ in true }, readinessTimeout: .seconds(1))
        addTeardownBlock { await lifecycle.shutdownLocalProxy() }
        do {
            try await lifecycle.restoreAppliedLocalProxy()
            XCTFail("Restore treated default state as an authorized override")
        } catch {
            XCTAssertEqual(error as? OpenCodeProxyError, .unsafeDataDirectory)
        }
    }

    @discardableResult
    private func writeJournal(in root: URL, status: LocalProxyLifecycle.LegacyJournalStatus,
                              port: Int? = nil, state: URL? = nil) throws -> URL {
        let directory = root.appendingPathComponent("Cutover", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("journal.json")
        let services: [[String: Any]] = [
            ["label": "fixture-gateway", "role": "external-gateway", "plistPath": "/fixtures/gateway.plist", "port": 8_317],
            ["label": "fixture-proxy", "role": "local-proxy", "plistPath": "/fixtures/proxy.plist"],
            ["label": "fixture-monitor", "role": "local-proxy-monitor", "plistPath": "/fixtures/monitor.plist"],
        ]
        var configuration: [String: Any] = ["externalServices": services]
        configuration["localProxyStateDirectory"] = state?.path
        var completed = status == .rolledBack ? [] : ["preflight", "gatewayAccounts", "retireExternalGateway", "engine"]
        if status == .applied {
            if port != nil { completed.append("localProxy") }
            completed.append("finalize")
        }
        let originalGateway: [String: Any] = [
            "engine": "legacy", "embeddedGatewayEnabled": false, "port": 58_433, "pollSeconds": 30,
        ]
        var journal: [String: Any] = [
            "schemaVersion": 1, "id": UUID().uuidString, "status": status.rawValue,
            "configuration": configuration, "completed": completed, "imports": [],
            "originalGateway": originalGateway,
            "proxyPort": 58432, "loadedServices": ["fixture-proxy", "fixture-monitor"],
            "disabledServices": [], "stoppedServices": [],
            "accounts": ["ready": 0, "alreadyPresent": 0, "skipped": 0, "conflict": 0],
            "importWriteStarted": true, "credentialsPublished": true,
        ]
        journal["localProxyPort"] = port
        if status == .applying { journal["pending"] = "finalize" }
        try JSONSerialization.data(withJSONObject: journal).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func unusedPort() throws -> Int {
        let (fd, port) = try boundPort()
        close(fd)
        return port
    }

    private func boundPort() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        do {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            try withUnsafeMutablePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    guard Darwin.bind(fd, socketAddress, size) == 0,
                          getsockname(fd, socketAddress, &size) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
                }
            }
            return (fd, Int(UInt16(bigEndian: address.sin_port)))
        } catch {
            close(fd)
            throw error
        }
    }

    private func fixtureLaunch(port: Int) -> OpenCodeProxySupervisor.Launch {
        .init(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", """
            import http.server, json, os, pathlib, sys, time
            port = int(sys.argv[1])
            state = pathlib.Path(os.environ["FIXTURE_STATE"])
            leader = os.getpid()
            assert os.getpgrp() == leader
            worker = os.fork()
            if worker:
                (state / "instance.json").write_text(json.dumps(dict(
                    service="fixture-proxy", pid=leader, host="127.0.0.1", port=port,
                    requestedPort=port, fellBackToEphemeralPort=False)))
                os.waitpid(worker, 0)
                sys.exit(0)
            (state / "grandchild.pid").write_text(str(os.getpid()))
            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(dict(service="fixture-proxy", port=port,
                                                     readiness=dict(ready=True))).encode())
            with http.server.HTTPServer(("127.0.0.1", port), Handler) as listener:
                listener.timeout = 0.2
                deadline = time.monotonic() + 30
                while time.monotonic() < deadline:
                    listener.handle_request()
            """, String(port)],
            stateDirectoryEnvironment: "FIXTURE_STATE", statusFile: "instance.json",
            service: "fixture-proxy", productionPort: port
        )
    }

    private actor PriorOwners {
        private(set) var labels: [String] = []
        func check(_ label: String) -> Bool {
            labels.append(label)
            return true
        }
    }
}
