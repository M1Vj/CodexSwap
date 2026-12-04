import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class OpenCodeProxySupervisorTests: XCTestCase, @unchecked Sendable {
    func testStartRequiresOptInAndMatchingCutover() async throws {
        let state = try temporaryState()
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: nil)
        let settings = OpenCodeProxySettings(bundledOpenCodeProxyEnabled: true, port: 49_123)
        let valid = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true,
                                                          dataDirectory: state, port: settings.port)
        do {
            try await supervisor.start(.init(), cutover: valid)
            XCTFail("Default configuration enabled the proxy")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .disabled) }
        let invalidCutovers: [OpenCodeProxySupervisor.CutoverContext?] = [
            nil,
            .init(liveInstanceStopped: false, dataDirectory: state, port: settings.port),
            .init(liveInstanceStopped: true, dataDirectory: state.deletingLastPathComponent(), port: settings.port),
            .init(liveInstanceStopped: true, dataDirectory: state, port: settings.port + 1),
        ]
        for mismatch in invalidCutovers {
            do {
                try await supervisor.start(settings, cutover: mismatch)
                XCTFail("Start accepted an incomplete cutover")
            } catch { XCTAssertEqual(error as? OpenCodeProxyError, .cutoverRequired) }
        }
        do {
            try await supervisor.start(settings, cutover: valid)
            XCTFail("Start accepted a missing local proxy bundle")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .launcherUnavailable) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
    }

    func testProductionStartRefusesOccupiedPort() async throws {
        let state = try temporaryState()
        let (socket, port) = try boundSocket()
        defer { close(socket) }
        XCTAssertEqual(listen(socket, 1), 0)
        let launch = try productionLaunch(state: state, port: port, program: "raise SystemExit(1)")
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: launch)
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        do {
            try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true), cutover: cutover)
            await supervisor.stop()
            XCTFail("Production start accepted an occupied port")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .portUnavailable) }
        let phase = await supervisor.phase
        XCTAssertEqual(phase, .stopped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
    }

    func testProductionChildCreatesOwnerOnlyFilesAndDirectories() async throws {
        let state = try temporaryState()
        let port = try freeLoopbackPort()
        let launch = try productionLaunch(state: state, port: port, program: """
        import os, pathlib, sys
        state = pathlib.Path(os.environ["TEST_PROXY_STATE"]).resolve(strict=True)
        assert pathlib.Path.cwd().resolve(strict=True) == state
        assert pathlib.Path(os.environ["TMPDIR"]).resolve(strict=True) == state
        assert len(sys.argv) == 1 and "CODEXSWAP_PROXY_TEST_PORT" not in os.environ
        (state / "records").mkdir(exist_ok=True)
        (state / "records" / "capture").write_text("fixture")
        """)
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: launch)
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true), cutover: cutover)
        addTeardownBlock { await supervisor.stop() }
        let directory = state.appendingPathComponent("records")
        let capture = directory.appendingPathComponent("capture")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: capture.path) && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard FileManager.default.fileExists(atPath: capture.path) else {
            return XCTFail("The production fixture did not write its capture within 5 seconds")
        }
        await supervisor.stop()
        for path in [state.path, directory.path] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o700)
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: capture.path)[.posixPermissions] as? Int, 0o600)
    }

    func testStartRejectsSymlinkDestination() async throws {
        let state = try temporaryState()
        try FileManager.default.createSymbolicLink(at: state, withDestinationURL: state.deletingLastPathComponent())
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: stub)
        let port = try freeLoopbackPort()
        do {
            try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true, port: port),
                                       cutover: .init(liveInstanceStopped: true, dataDirectory: state, port: port))
            XCTFail("Start accepted a symlink destination")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .unsafeDataDirectory) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.appendingPathComponent("status.json").path))
    }

    func testStartRejectsUserOwnedIntermediateLinkButAllowsRootOwnedSystemLink() async throws {
        let base = try temporaryState()
        let real = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let throughUserLink = link.appendingPathComponent("state", isDirectory: true)
        let port = try freeLoopbackPort()
        do {
            try await OpenCodeProxySupervisor(dataDirectory: throughUserLink, launch: stub)
                .start(.init(bundledOpenCodeProxyEnabled: true, port: port),
                       cutover: .init(liveInstanceStopped: true, dataDirectory: throughUserLink, port: port))
            XCTFail("Start accepted a user-owned link in the path")
        } catch { XCTAssertEqual(error as? OpenCodeProxyError, .unsafeDataDirectory) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: real.appendingPathComponent("state").path))

        var info = stat()
        guard lstat("/tmp", &info) == 0, info.st_mode & S_IFMT == S_IFLNK, info.st_uid == 0 else {
            throw XCTSkip("/tmp is not a root-owned link on this host")
        }
        let throughSystemLink = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("codexswap-proxy-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: throughSystemLink) }
        let supervisor = OpenCodeProxySupervisor(dataDirectory: throughSystemLink, launch: stub)
        try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true, port: port),
                                   cutover: .init(liveInstanceStopped: true, dataDirectory: throughSystemLink, port: port))
        await supervisor.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: throughSystemLink.path))
    }

    func testRestartsStubThenStopsAndClosesThePort() async throws {
        let state = try temporaryState()
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: stub,
                                                 initialBackoff: .milliseconds(40),
                                                 terminationGrace: .milliseconds(200))
        let port = try freeLoopbackPort()
        let settings = OpenCodeProxySettings(bundledOpenCodeProxyEnabled: true, port: port)
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        try await supervisor.start(settings, cutover: cutover)
        addTeardownBlock { await supervisor.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await supervisor.phase != .ready && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let phase = await supervisor.phase
        let events = await supervisor.recentEvents
        guard phase == .ready else { return XCTFail("Fixture not ready within 5 seconds: \(events)") }
        XCTAssertEqual(events, [.starting, .retrying, .starting, .ready])
        let attributes = try FileManager.default.attributesOfItem(atPath: state.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try String(contentsOf: state.appendingPathComponent("first-launch"), encoding: .utf8), state.path)
        let shutdownStart = ContinuousClock.now
        await supervisor.stop()
        XCTAssertLessThan(shutdownStart.duration(to: .now), .seconds(5))
        let stopped = await supervisor.phase
        XCTAssertEqual(stopped, .stopped)
        XCTAssertNotEqual(try loopbackSocket(port: port) { fd, address, length in
            Int(Darwin.connect(fd, address, length.pointee))
        }, 0)
    }

    func testStopReapsGrandchildProcessGroupHoldingPort() async throws {
        let state = try temporaryState()
        let port = try freeLoopbackPort()
        let grandchildLaunch = OpenCodeProxySupervisor.Launch(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", """
            import http.server, json, os, pathlib, signal, subprocess, sys, time
            state = pathlib.Path(os.environ["TEST_PROXY_STATE"]).resolve(strict=True)
            assert os.getpgrp() == os.getpid(), "child must lead its own process group"
            port = int(os.environ["CODEXSWAP_PROXY_TEST_PORT"])
            grandchild_code = '''
            import http.server, json, os, pathlib, signal, sys, time
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            port = int(sys.argv[1])
            state = pathlib.Path(sys.argv[2])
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
            '''
            proc = subprocess.Popen([sys.executable, "-c", grandchild_code, str(port), str(state)])
            (state / "instance.json").write_text(json.dumps(dict(
                service="fixture-proxy", pid=os.getpid(), host="127.0.0.1", port=port,
                requestedPort=port, fellBackToEphemeralPort=False)))
            while proc.poll() is None:
                time.sleep(0.1)
            """],
            stateDirectoryEnvironment: "TEST_PROXY_STATE",
            statusFile: "instance.json",
            service: "fixture-proxy"
        )
        let supervisor = OpenCodeProxySupervisor(
            dataDirectory: state,
            launch: grandchildLaunch,
            initialBackoff: .milliseconds(40),
            terminationGrace: .milliseconds(200)
        )
        let settings = OpenCodeProxySettings(bundledOpenCodeProxyEnabled: true, port: port)
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        try await supervisor.start(settings, cutover: cutover)
        addTeardownBlock { await supervisor.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await supervisor.phase != .ready && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let phase = await supervisor.phase
        guard phase == .ready else { return XCTFail("Grandchild fixture did not reach ready") }
        let grandchildPIDText = try String(contentsOf: state.appendingPathComponent("grandchild.pid"), encoding: .utf8)
        let grandchildPID = try XCTUnwrap(pid_t(grandchildPIDText.trimmingCharacters(in: .whitespacesAndNewlines)))
        await supervisor.stop()
        let finalPhase = await supervisor.phase
        XCTAssertEqual(finalPhase, .stopped)
        XCTAssertEqual(Darwin.kill(grandchildPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertNoThrow(try OpenCodeProxySupervisor.requireAvailablePort(port))
    }

    func testSpawnIncludesStandardToolPathsAndLogsSanitizedStderrOnFailure() async throws {
        let state = try temporaryState()
        let port = try freeLoopbackPort()
        let diagLog = DiagnosticsLog(url: state.deletingLastPathComponent().appendingPathComponent("diagnostics.jsonl"))
        let launch = OpenCodeProxySupervisor.Launch(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", """
            import http.server, json, os, pathlib, sys, time
            path_entries = os.environ.get("PATH", "").split(":")
            assert "/opt/homebrew/bin" in path_entries, path_entries
            assert "/usr/local/bin" in path_entries, path_entries
            state = pathlib.Path(os.environ["TEST_PROXY_STATE"]).resolve(strict=True)
            marker = state / "first-crash"
            if not marker.exists():
                marker.write_text("crashed")
                print(f"proxy boot failed at {state} Bearer top-secret-token-xyz eyJaaa.bbb.ccc user@example.test", file=sys.stderr)
                raise SystemExit(23)
            port = int(os.environ["CODEXSWAP_PROXY_TEST_PORT"])
            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(dict(service="fixture-proxy", port=port,
                                                     readiness=dict(ready=True))).encode())
            with http.server.HTTPServer(("127.0.0.1", port), Handler) as listener:
                (state / "instance.json").write_text(json.dumps(dict(
                    service="fixture-proxy", pid=os.getpid(), host="127.0.0.1", port=port,
                    requestedPort=port, fellBackToEphemeralPort=False)))
                listener.timeout = 0.25
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    listener.handle_request()
            """],
            stateDirectoryEnvironment: "TEST_PROXY_STATE",
            statusFile: "instance.json",
            service: "fixture-proxy"
        )
        let supervisor = OpenCodeProxySupervisor(
            dataDirectory: state,
            launch: launch,
            initialBackoff: .milliseconds(40),
            terminationGrace: .milliseconds(200),
            diagnosticsLog: diagLog
        )
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true, port: port), cutover: cutover)
        addTeardownBlock { await supervisor.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await supervisor.phase != .ready && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let phase = await supervisor.phase
        XCTAssertEqual(phase, .ready)
        let rawTail = await supervisor.lastFailureStderrTail
        let tail = try XCTUnwrap(rawTail)
        XCTAssertTrue(tail.contains("proxy boot failed"))
        XCTAssertFalse(tail.contains("top-secret-token-xyz"))
        XCTAssertFalse(tail.contains("eyJaaa.bbb.ccc"))
        XCTAssertFalse(tail.contains("user@example.test"))
        XCTAssertFalse(tail.contains(state.path))

        let stderrLog = state.appendingPathComponent("stderr.log")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: stderrLog.path)[.posixPermissions] as? Int, 0o600)
        let logged = try String(contentsOf: stderrLog, encoding: .utf8)
        XCTAssertTrue(logged.contains("proxy boot failed"))
        XCTAssertFalse(logged.contains("top-secret-token-xyz"))
        XCTAssertFalse(logged.contains("eyJaaa.bbb.ccc"))
        XCTAssertFalse(logged.contains("user@example.test"))

        let records = diagLog.snapshot().records.filter { $0.component == .proxy && $0.operation == .lifecycle }
        XCTAssertTrue(records.contains { $0.outcome == .failed && $0.level == .error })
        XCTAssertTrue(records.contains { $0.outcome == .succeeded })
        await supervisor.stop()
    }

    func testSanitizeStderrTailRedactsClientSecretAndStandaloneCookie() {
        let raw = """
        boot failed client_secret=super-client-secret-1 client-secret: super-client-secret-2
        "client_secret": "super-client-secret-3" client token=client-tok-4
        cookie=sess-cookie-5 Cookie: sid=cookie-val-6 Set-Cookie: auth=cookie-val-7
        safe-diagnostic-marker
        """
        let sanitized = OpenCodeProxySupervisor.sanitizeStderrTail(raw)
        for secret in [
            "super-client-secret-1", "super-client-secret-2", "super-client-secret-3",
            "client-tok-4", "sess-cookie-5", "cookie-val-6", "cookie-val-7",
        ] {
            XCTAssertFalse(sanitized.contains(secret), "Secret leaked: \(secret)")
        }
        XCTAssertTrue(sanitized.contains("[redacted]"))
        XCTAssertTrue(sanitized.contains("safe-diagnostic-marker"))
    }

    func testTruncatedStderrDropsPartialLeadingLineToPreventUnredactedSecretTail() throws {
        // 1) Ring-buffer truncation mid-line drops up through the first newline while keeping subsequent safe lines.
        let pipeWithNewline = Pipe()
        let captureWithNewline = SanitizedStderrCapture(
            readHandle: pipeWithNewline.fileHandleForReading,
            redactedPaths: []
        )
        let partialSecretLine = "Bearer " + String(repeating: "a", count: 5_000) + "TRUNCATED_SECRET_TOKEN_12345\n"
        let trailingSafe = String(repeating: "y", count: 3_140) + "\nfinal-safe-diagnostic\n"
        let payload = Data((partialSecretLine + trailingSafe).utf8)
        XCTAssertGreaterThan(payload.count, 8_192)
        try pipeWithNewline.fileHandleForWriting.write(contentsOf: payload)
        try pipeWithNewline.fileHandleForWriting.close()
        let tail = captureWithNewline.finish()
        XCTAssertFalse(tail.contains("TRUNCATED_SECRET_TOKEN_12345"))
        XCTAssertTrue(tail.contains("final-safe-diagnostic"))

        // 2) Truncated single line without any newline drops completely so no leading secret survives.
        let pipeNoNewline = Pipe()
        let captureNoNewline = SanitizedStderrCapture(
            readHandle: pipeNoNewline.fileHandleForReading,
            redactedPaths: []
        )
        let giantLine = Data(("client_secret=" + String(repeating: "S", count: 9_000)).utf8)
        try pipeNoNewline.fileHandleForWriting.write(contentsOf: giantLine)
        try pipeNoNewline.fileHandleForWriting.close()
        XCTAssertEqual(captureNoNewline.finish(), "")
    }

    func testManagedChildPinsZombieLeaderUntilGroupTeardownAndFinalizeReap() async throws {
        let state = try temporaryState()
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pidFile = state.appendingPathComponent("grandchild.pid")

        var actions: posix_spawn_file_actions_t?
        XCTAssertEqual(posix_spawn_file_actions_init(&actions), 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attrs: posix_spawnattr_t?
        XCTAssertEqual(posix_spawnattr_init(&attrs), 0)
        defer { posix_spawnattr_destroy(&attrs) }
        XCTAssertEqual(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP)), 0)
        XCTAssertEqual(posix_spawnattr_setpgroup(&attrs, 0), 0)

        let script = "/bin/sleep 30 & echo $! > '\(pidFile.path)'; exit 0"
        let rawArgs = ["/bin/sh", "-c", script]
        var cArgs: [UnsafeMutablePointer<CChar>?] = rawArgs.map { strdup($0) } + [nil]
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        var leaderPID: pid_t = 0
        let status = cArgs.withUnsafeMutableBufferPointer { buf in
            posix_spawn(&leaderPID, "/bin/sh", &actions, &attrs, buf.baseAddress, nil)
        }
        XCTAssertEqual(status, 0)
        XCTAssertGreaterThan(leaderPID, 0)

        let child = ManagedChild(pid: leaderPID)
        defer {
            child.signalGroup(SIGKILL)
            _ = child.finalizeReap()
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while (child.isRunning || !FileManager.default.fileExists(atPath: pidFile.path)) && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(child.isRunning)
        let grandchildPIDText = try String(contentsOf: pidFile, encoding: .utf8)
        let grandchildPID = try XCTUnwrap(pid_t(grandchildPIDText.trimmingCharacters(in: .whitespacesAndNewlines)))

        // Leader must remain unreaped (pinned zombie) while non-leader group member is alive.
        var peekBefore = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(leaderPID), &peekBefore, WEXITED | WNOHANG | WNOWAIT), 0)
        XCTAssertEqual(peekBefore.si_pid, leaderPID)
        XCTAssertTrue(child.groupHasLiveProcesses)

        // Terminate the process group while the leader PID/PGID is still pinned.
        child.signalGroup(SIGKILL)
        let killDeadline = ContinuousClock.now + .seconds(5)
        while child.groupHasLiveProcesses && .now < killDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(child.groupHasLiveProcesses)
        XCTAssertEqual(Darwin.kill(grandchildPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)

        // Leader is still pinned until finalizeReap() runs.
        var peekAfterKill = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(leaderPID), &peekAfterKill, WEXITED | WNOHANG | WNOWAIT), 0)
        XCTAssertEqual(peekAfterKill.si_pid, leaderPID)

        XCTAssertTrue(child.finalizeReap())
        var waitStatus: Int32 = 0
        XCTAssertEqual(waitpid(leaderPID, &waitStatus, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
        XCTAssertFalse(child.isRunning)
        XCTAssertFalse(child.groupHasLiveProcesses)
    }

    func testSupervisorReapsGrandchildWhenLeaderExitsImmediately() async throws {
        let state = try temporaryState()
        let port = try freeLoopbackPort()
        let diagLog = DiagnosticsLog(url: state.deletingLastPathComponent().appendingPathComponent("diagnostics.jsonl"))
        let launch = OpenCodeProxySupervisor.Launch(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", """
            import http.server, json, os, pathlib, subprocess, sys, time
            state = pathlib.Path(os.environ["TEST_PROXY_STATE"]).resolve(strict=True)
            marker = state / "leader-exited-first"
            if not marker.exists():
                marker.write_text("1")
                gc = '''
            import os, pathlib, signal, sys, time
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))
            time.sleep(30)
            '''
                subprocess.Popen([sys.executable, "-c", gc, str(state / "orphan-grandchild.pid")])
                deadline = time.monotonic() + 3
                while not (state / "orphan-grandchild.pid").exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                raise SystemExit(0)
            port = int(os.environ["CODEXSWAP_PROXY_TEST_PORT"])
            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(dict(service="fixture-proxy", port=port,
                                                     readiness=dict(ready=True))).encode())
            with http.server.HTTPServer(("127.0.0.1", port), Handler) as listener:
                (state / "instance.json").write_text(json.dumps(dict(
                    service="fixture-proxy", pid=os.getpid(), host="127.0.0.1", port=port,
                    requestedPort=port, fellBackToEphemeralPort=False)))
                listener.timeout = 0.2
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    listener.handle_request()
            """],
            stateDirectoryEnvironment: "TEST_PROXY_STATE",
            statusFile: "instance.json",
            service: "fixture-proxy"
        )
        let supervisor = OpenCodeProxySupervisor(
            dataDirectory: state,
            launch: launch,
            initialBackoff: .milliseconds(40),
            terminationGrace: .milliseconds(150),
            diagnosticsLog: diagLog
        )
        let cutover = OpenCodeProxySupervisor.CutoverContext(liveInstanceStopped: true, dataDirectory: state, port: port)
        try await supervisor.start(.init(bundledOpenCodeProxyEnabled: true, port: port), cutover: cutover)
        addTeardownBlock { await supervisor.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await supervisor.phase != .ready && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let phase = await supervisor.phase
        XCTAssertEqual(phase, .ready)
        let grandchildPIDText = try String(contentsOf: state.appendingPathComponent("orphan-grandchild.pid"), encoding: .utf8)
        let grandchildPID = try XCTUnwrap(pid_t(grandchildPIDText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(Darwin.kill(grandchildPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        await supervisor.stop()
        let stoppedPhase = await supervisor.phase
        XCTAssertEqual(stoppedPhase, .stopped)
    }

    func testGroupInspectionErrorFailsClosedUnlessESRCH() async throws {
        let stride = Int32(MemoryLayout<pid_t>.stride)
        let pgid: pid_t = 42_424

        // Estimate query error fails closed for non-ESRCH errors (both -1 and Darwin 0+errno), and treats ESRCH/0 as empty.
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: -1, error: EPERM)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: -1, error: ENOMEM)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: -1, error: ESRCH)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: 0, error: EPERM)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: 0, error: ENOMEM)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: 0, error: ESRCH)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, _ in
            .init(bytes: 0, error: 0)
        })

        // Buffer listing error fails closed for non-ESRCH errors (both -1 and Darwin 0+errno), and treats ESRCH/0 as empty.
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: -1, error: EPERM)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: -1, error: EIO)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: -1, error: ESRCH)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: 0, error: EPERM)
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: 0, error: ENOMEM)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: 0, error: ESRCH)
        })

        // Empty group and leader-only group return false; live non-leader returns true.
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 4) : .init(bytes: 0)
        })
        XCTAssertFalse(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride) : .init(bytes: stride, pids: [pgid])
        })
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            capacity == nil ? .init(bytes: stride * 2) : .init(bytes: stride * 2, pids: [pgid, pgid + 1])
        })

        // Saturated buffers across all retries fail closed instead of assuming an empty group.
        XCTAssertTrue(ManagedChild.hasLiveNonLeaderGroupMembers(pgid: pgid) { _, capacity in
            guard let capacity else { return .init(bytes: stride * 64) }
            return .init(bytes: Int32(capacity) * stride, pids: Array(repeating: pgid, count: capacity))
        })

        // Live ManagedChild + reap() never reports clean shutdown when group inspection errors.
        var actions: posix_spawn_file_actions_t?
        XCTAssertEqual(posix_spawn_file_actions_init(&actions), 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attrs: posix_spawnattr_t?
        XCTAssertEqual(posix_spawnattr_init(&attrs), 0)
        defer { posix_spawnattr_destroy(&attrs) }
        XCTAssertEqual(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP)), 0)
        XCTAssertEqual(posix_spawnattr_setpgroup(&attrs, 0), 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        var leaderPID: pid_t = 0
        let spawnStatus = cArgs.withUnsafeMutableBufferPointer { buf in
            posix_spawn(&leaderPID, "/usr/bin/true", &actions, &attrs, buf.baseAddress, nil)
        }
        XCTAssertEqual(spawnStatus, 0)
        XCTAssertGreaterThan(leaderPID, 0)

        let child = ManagedChild(pid: leaderPID) { _, _ in
            .init(bytes: 0, error: EPERM)
        }
        defer { _ = child.finalizeReap() }

        let deadline = ContinuousClock.now + .seconds(5)
        while child.isRunning && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(child.isRunning)
        XCTAssertTrue(child.groupHasLiveProcesses)

        let reaped = await OpenCodeProxySupervisor.reap(
            child,
            grace: .milliseconds(30),
            killGrace: .milliseconds(30)
        )
        XCTAssertFalse(reaped)

        var peek = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(leaderPID), &peek, WEXITED | WNOHANG | WNOWAIT), 0)
        XCTAssertEqual(peek.si_pid, leaderPID)

        XCTAssertTrue(child.finalizeReap())
        XCTAssertFalse(child.groupHasLiveProcesses)
    }

    private var stub: OpenCodeProxySupervisor.Launch {
        .init(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", """
        import http.server, json, os, pathlib, signal, sys, time
        state_path = os.environ["TEST_PROXY_STATE"]
        state = pathlib.Path(state_path).resolve(strict=True)
        assert pathlib.Path.cwd().resolve(strict=True) == state
        assert pathlib.Path(os.environ["TMPDIR"]).resolve(strict=True) == state
        marker = state / "first-launch"
        if not marker.exists():
            marker.write_text(state_path)
            print("synthetic credential-like log", file=sys.stderr)
            raise SystemExit(17)
        port = int(os.environ["CODEXSWAP_PROXY_TEST_PORT"])
        service = "fixture-proxy"
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                assert self.path == "/health"
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(dict(service=service, port=port,
                                                 readiness=dict(ready=True))).encode())
        with http.server.HTTPServer(("127.0.0.1", port), Handler) as listener:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            (state / "instance.json").write_text(json.dumps(dict(
                service=service, pid=os.getpid(), host="127.0.0.1", port=port, requestedPort=port,
                fellBackToEphemeralPort=False)))
            listener.timeout = 0.25
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                listener.handle_request()
        """], stateDirectoryEnvironment: "TEST_PROXY_STATE", statusFile: "instance.json", service: "fixture-proxy")
    }

    private func productionLaunch(state: URL, port: Int, program: String) throws -> OpenCodeProxySupervisor.Launch {
        let resources = state.deletingLastPathComponent()
        XCTAssertNil(OpenCodeProxySupervisor.Launch.bundled(in: resources))
        let payload = resources.appendingPathComponent("opencode-proxy")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try program.write(to: payload.appendingPathComponent("proxy.py"), atomically: true, encoding: .utf8)
        let manifest = try JSONSerialization.data(withJSONObject: [
            "executable": "/usr/bin/python3", "entryPoint": "proxy.py", "port": port,
            "stateDirectoryEnvironment": "TEST_PROXY_STATE", "statusFile": "instance.json", "service": "fixture-proxy",
        ])
        try manifest.write(to: resources.appendingPathComponent("opencode-proxy.json"))
        return try XCTUnwrap(OpenCodeProxySupervisor.Launch.bundled(in: resources))
    }

    private func temporaryState() throws -> URL {
        let temporary = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let directory = temporary.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("state", isDirectory: true)
    }

    private func freeLoopbackPort() throws -> Int {
        let (fd, port) = try boundSocket()
        close(fd)
        return port
    }

    private func boundSocket() throws -> (Int32, Int) {
        for _ in 0..<20 {
            let port = Int.random(in: 49_152...54_999)
            let fd = try loopbackSocket(port: port) { socket, address, length in
                Darwin.bind(socket, address, length.pointee) == 0 ? Int(dup(socket)) : -1
            }
            if fd >= 0 { return (Int32(fd), port) }
        }
        throw POSIXError(.EADDRNOTAVAIL)
    }

    private func loopbackSocket(port: Int, operation: (Int32, UnsafeMutablePointer<sockaddr>,
                                                       UnsafeMutablePointer<socklen_t>) throws -> Int) throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try operation(fd, $0, &length) }
        }
    }
}
