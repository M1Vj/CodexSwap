import Darwin
import Foundation
import XCTest
@testable import SwapKit

final class OwnerCLICredentialRefresherTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let home = root.appendingPathComponent("empty-home")
            if let groupText = try? String(contentsOf: home.appendingPathComponent("pgid"), encoding: .utf8),
               let leaderText = try? String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8),
               let group = Int32(groupText), group > 0, groupText == leaderText {
                _ = Darwin.killpg(group, SIGKILL)
            }
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testClientSendsInitializeInitializedAndRefreshAccountReadInOrder() async throws {
        let fixture = try makeServer(mode: "success")
        let binary = fixture.binary.path
        let refresher = OwnerCLICredentialRefresher(binary: { binary }, timeout: 5)

        let refreshed = await refresher.refresh(home: fixture.home)

        XCTAssertTrue(refreshed)
        let record = try await record(fixture.home)
        XCTAssertEqual(record["home"] as? String, fixture.home.path)
        XCTAssertEqual(record["args"] as? [String], ["app-server"])
        let path = try XCTUnwrap(record["path"] as? String)
        XCTAssertTrue(path.split(separator: ":").contains(Substring(fixture.binary.deletingLastPathComponent().path)))
        let messages = try XCTUnwrap(record["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["method"] as? String }, ["initialize", "initialized", "account/read"])
        let params = try XCTUnwrap(messages[0]["params"] as? [String: Any])
        let clientInfo = try XCTUnwrap(params["clientInfo"] as? [String: Any])
        XCTAssertEqual(clientInfo["name"] as? String, "codexswap")
        XCTAssertFalse((clientInfo["version"] as? String ?? "").isEmpty)
        let readParams = try XCTUnwrap(messages[2]["params"] as? [String: Any])
        XCTAssertEqual(readParams["refreshToken"] as? Bool, true)
        try await waitForMarker("exited", home: fixture.home)
    }

    func testClientTimeoutKillsServerThatNeverAnswersAndIgnoresTerminate() async throws {
        let fixture = try makeServer(mode: "hang")
        let binary = fixture.binary.path
        let refresher = OwnerCLICredentialRefresher(binary: { binary }, timeout: 1.5)
        let start = Date()

        let refreshed = await refresher.refresh(home: fixture.home)

        XCTAssertFalse(refreshed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        try await waitForMarker("pid", home: fixture.home)
        let pidText = try String(contentsOf: fixture.home.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try XCTUnwrap(Int32(pidText))
        try await assertProcessGone(pid)
    }

    func testClientRejectsNonzeroExitRPCErrorAndExcessiveOutput() async throws {
        for mode in ["nonzero", "error", "overflow", "signed-out"] {
            let fixture = try makeServer(mode: mode)
            let binary = fixture.binary.path
            let result = await OwnerCLICredentialRefresher(binary: { binary }, timeout: 5).refresh(home: fixture.home)
            XCTAssertFalse(result, mode)
        }
    }

    func testClientRejectsSignalTerminatedServerAfterSuccessResponse() async throws {
        for mode in ["sigkill", "sigterm"] {
            let fixture = try makeServer(mode: mode)
            let binary = fixture.binary.path
            let result = await OwnerCLICredentialRefresher(binary: { binary }, timeout: 5).refresh(home: fixture.home)
            XCTAssertFalse(result, mode)
            _ = try await record(fixture.home)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("exited").path),
                "\(mode) must die by signal rather than exiting cleanly"
            )
            try await waitForMarker("pid", home: fixture.home)
            let pidText = try String(contentsOf: fixture.home.appendingPathComponent("pid"), encoding: .utf8)
            let pid = try XCTUnwrap(Int32(pidText))
            try await assertProcessGone(pid)
        }
    }

    func testClientWaitsForSlowCleanExitAndRejectsSlowNonzeroExit() async throws {
        let cleanFixture = try makeServer(mode: "slow-success")
        let cleanBinary = cleanFixture.binary.path
        let cleanResult = await OwnerCLICredentialRefresher(binary: { cleanBinary }, timeout: 5).refresh(home: cleanFixture.home)
        XCTAssertTrue(cleanResult)
        try await waitForMarker("exited", home: cleanFixture.home)

        let failFixture = try makeServer(mode: "slow-nonzero")
        let failBinary = failFixture.binary.path
        let failResult = await OwnerCLICredentialRefresher(binary: { failBinary }, timeout: 5).refresh(home: failFixture.home)
        XCTAssertFalse(failResult)
    }

    func testClientRejectsAndKillsServerThatHangsAfterSuccessResponse() async throws {
        let fixture = try makeServer(mode: "hang-after-response")
        let binary = fixture.binary.path
        let refresher = OwnerCLICredentialRefresher(binary: { binary }, timeout: 2)

        let refreshed = await refresher.refresh(home: fixture.home)

        XCTAssertFalse(refreshed)
        try await waitForMarker("after-response", home: fixture.home)
        try await waitForMarker("pid", home: fixture.home)
        let pidText = try String(contentsOf: fixture.home.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try XCTUnwrap(Int32(pidText))
        try await assertProcessGone(pid)
    }

    func testClientCancellationPreservesStartedRefreshUntilCompletion() async throws {
        try await assertCancellationPreservesStartedRefresh(processTree: false)
    }

    func testNonExecLauncherCleansWholeGroupOnSuccessFailureAndTimeout() async throws {
        for mode in ["success", "error", "hang"] {
            let fixture = try makeServer(mode: mode, processTree: true)
            let binary = fixture.binary.path
            let result = await OwnerCLICredentialRefresher(binary: { binary }, timeout: mode == "hang" ? 1.5 : 5).refresh(home: fixture.home)
            XCTAssertEqual(result, mode == "success", mode)
            if mode == "success" { try await waitForMarker("launcher-exited", home: fixture.home) }
            try await assertGroupGone(home: fixture.home)
        }
    }

    func testNonExecLauncherCancellationPreservesRefreshThenCleansWholeGroup() async throws {
        try await assertCancellationPreservesStartedRefresh(processTree: true)
    }

    func testLeaderRemainsUnreapedDuringGroupTeardownAndIsReapedAfterward() async throws {
        let fixture = try makeServer(mode: "success", processTree: true)
        let recorder = GroupSignalRecorder()
        let session = OwnerCLIRefreshSession(
            binary: fixture.binary.path,
            home: fixture.home,
            timeout: 5,
            onGroupSignal: { leaderPID, signal in
                var info = siginfo_t()
                let peekResult = waitid(P_PID, id_t(leaderPID), &info, WEXITED | WNOHANG | WNOWAIT)
                recorder.record(
                    leaderPID: leaderPID,
                    signal: signal,
                    peekResult: peekResult,
                    peekPID: info.si_pid,
                    peekCode: info.si_code,
                    peekStatus: info.si_status
                )
            }
        )

        let refreshed = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: session.run())
            }
        }

        XCTAssertTrue(refreshed)
        try await waitForMarker("launcher-exited", home: fixture.home)

        let events = recorder.events()
        XCTAssertEqual(events.map(\.signal), [SIGTERM, SIGKILL])
        let leaderPID = try XCTUnwrap(Int32(try String(contentsOf: fixture.home.appendingPathComponent("pid"), encoding: .utf8)))
        for event in events {
            XCTAssertEqual(event.leaderPID, leaderPID)
            XCTAssertEqual(event.peekResult, 0, "leader must remain unreaped while signaling process group with \(event.signal)")
            XCTAssertEqual(event.peekPID, leaderPID, "waitid(WNOWAIT) must still observe the exited leader during group teardown")
            XCTAssertEqual(event.peekCode, CLD_EXITED)
            XCTAssertEqual(event.peekStatus, 0)
        }

        var waitStatus: Int32 = 0
        XCTAssertEqual(waitpid(leaderPID, &waitStatus, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)

        session.stop()
        XCTAssertEqual(recorder.events().count, events.count, "stop() must never invoke killpg after leader reap")

        try await assertGroupGone(home: fixture.home)
    }

    private func assertCancellationPreservesStartedRefresh(processTree: Bool) async throws {
        let fixture = try makeServer(mode: "gated", processTree: processTree)
        let binary = fixture.binary.path
        let task = Task { await OwnerCLICredentialRefresher(binary: { binary }, timeout: 5).refresh(home: fixture.home) }
        try await waitForMarker("refresh-started", home: fixture.home)
        task.cancel()
        try await Task.sleep(for: .milliseconds(100))
        let pid = try XCTUnwrap(Int32(try String(contentsOf: fixture.home.appendingPathComponent("pid"), encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(pid, 0), 0, "the CLI must remain alive until the gated refresh completes")
        try Data("release".utf8).write(to: fixture.home.appendingPathComponent("release-refresh"), options: .atomic)
        let result = await task.value
        XCTAssertTrue(result)
        try await waitForMarker("refresh-completed", home: fixture.home)
        if processTree { try await assertGroupGone(home: fixture.home) }
        else { try await assertProcessGone(pid) }
    }

    private func waitForMarker(_ name: String, home: URL) async throws {
        let path = home.appendingPathComponent(name).path
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "missing fixture marker: \(name)")
    }

    private func assertProcessGone(_ pid: Int32) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if Darwin.kill(pid, 0) == -1, errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = Darwin.kill(pid, 0)
        let error = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(error, ESRCH)
    }

    private func assertGroupGone(home: URL) async throws {
        try await waitForMarker("pgid", home: home)
        try await waitForMarker("child-ready", home: home)
        let pgid = try XCTUnwrap(Int32(try String(contentsOf: home.appendingPathComponent("pgid"), encoding: .utf8)))
        try await waitForMarker("pid", home: home)
        let pid = try XCTUnwrap(Int32(try String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8)))
        XCTAssertEqual(pgid, pid, "launcher must lead its own process group")
        try await assertProcessGone(-pgid)
    }

    private func record(_ home: URL) async throws -> [String: Any] {
        try await waitForMarker("protocol.json", home: home)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent("protocol.json"))) as? [String: Any])
    }

    private func makeServer(mode: String, processTree: Bool = false) throws -> (home: URL, binary: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owner-cli-test-\(UUID().uuidString)")
        roots.append(root)
        let home = root.appendingPathComponent("empty-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let binary = root.appendingPathComponent("fake-codex")
        if mode == "hang" {
            let hangScript: String
            if processTree {
                hangScript = #"""
                #!/bin/sh
                trap '' TERM
                printf '%s' "$$" > "$CODEX_HOME/pid.tmp" && /bin/mv "$CODEX_HOME/pid.tmp" "$CODEX_HOME/pid"
                pgid=$(/bin/ps -o pgid= -p "$$" | /usr/bin/tr -d ' \n')
                printf '%s' "$pgid" > "$CODEX_HOME/pgid.tmp" && /bin/mv "$CODEX_HOME/pgid.tmp" "$CODEX_HOME/pgid"
                (
                    trap '' TERM
                    exec </dev/null
                    printf ready > "$CODEX_HOME/child-ready.tmp" && /bin/mv "$CODEX_HOME/child-ready.tmp" "$CODEX_HOME/child-ready"
                    while :; do /bin/sleep 1; done
                ) &
                while [ ! -f "$CODEX_HOME/child-ready" ]; do /bin/sleep 0.01; done
                while :; do /bin/sleep 1; done
                """#
            } else {
                hangScript = #"""
                #!/bin/sh
                trap '' TERM
                printf '%s' "$$" > "$CODEX_HOME/pid.tmp" && /bin/mv "$CODEX_HOME/pid.tmp" "$CODEX_HOME/pid"
                while :; do /bin/sleep 1; done
                """#
            }
            try Data(hangScript.utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            return (home, binary)
        }
        var script = #"""
        #!/bin/sh
        printf '%s' "$$" > "$CODEX_HOME/pid.tmp" && /bin/mv "$CODEX_HOME/pid.tmp" "$CODEX_HOME/pid"
        exec /usr/bin/python3 -c '
        import json, os, signal, sys, time
        mode = "MODE"
        home = os.environ["CODEX_HOME"]
        def write_marker(name, content):
            path = os.path.join(home, name)
            tmp = f"{path}.{os.getpid()}.tmp"
            with open(tmp, "w") as f:
                f.write(content)
                f.flush()
            os.replace(tmp, path)
        if TREE:
            write_marker("pgid", str(os.getpgrp()))
            child = os.fork()
            if child == 0:
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                os.close(0)
                write_marker("child-ready", "ready")
                while True:
                    time.sleep(1)
            while not os.path.exists(os.path.join(home, "child-ready")):
                time.sleep(0.001)
        if mode == "hang-after-response":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        messages = []
        def emit(message):
            print(json.dumps(message), flush=True)
        first = json.loads(sys.stdin.readline())
        messages.append(first)
        if mode == "overflow":
            print("x" * 1048577, flush=True)
            sys.exit(0)
        emit({"id": first["id"], "result": {"userAgent": "fixture"}})
        messages.append(json.loads(sys.stdin.readline()))
        read = json.loads(sys.stdin.readline())
        messages.append(read)
        write_marker("protocol.json", json.dumps({"home": home, "path": os.environ["PATH"], "args": sys.argv[1:], "messages": messages}))
        if mode == "gated":
            write_marker("refresh-started", "started")
            while not os.path.exists(os.path.join(home, "release-refresh")):
                time.sleep(0.001)
            write_marker("refresh-completed", "completed")
        emit({"method": "account/updated", "params": {}})
        if mode == "error":
            emit({"id": read["id"], "error": {"code": -32603, "message": "fixture failure"}})
        elif mode == "signed-out":
            emit({"id": read["id"], "result": {"account": None, "requiresOpenaiAuth": True}})
        else:
            emit({"id": read["id"], "result": {"account": {"type": "chatgpt", "email": None, "planType": "plus"}, "requiresOpenaiAuth": True}})
        if mode == "nonzero":
            sys.exit(7)
        for line in sys.stdin:
            pass
        if mode == "sigkill":
            os.kill(os.getpid(), signal.SIGKILL)
        if mode == "sigterm":
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            os.kill(os.getpid(), signal.SIGTERM)
        if mode == "slow-nonzero":
            time.sleep(0.35)
            sys.exit(7)
        if mode == "slow-success":
            time.sleep(0.35)
        if mode == "hang-after-response":
            write_marker("after-response", "hanging")
            while True:
                time.sleep(1)
        write_marker("exited", "clean")
        ' "$@"
        """#.replacingOccurrences(of: "MODE", with: mode)
            .replacingOccurrences(of: "TREE", with: processTree ? "True" : "False")
        if processTree {
            script = script.replacingOccurrences(of: "exec /usr/bin/python3", with: "/usr/bin/python3")
                .replacingOccurrences(of: "' \"$@\"", with: "' \"$@\" <&0 &\nwait \"$!\"\nprintf exited > \"$CODEX_HOME/launcher-exited.tmp\" && /bin/mv \"$CODEX_HOME/launcher-exited.tmp\" \"$CODEX_HOME/launcher-exited\"")
        }
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return (home, binary)
    }
}

private final class GroupSignalRecorder: @unchecked Sendable {
    struct Event: Sendable {
        let leaderPID: pid_t
        let signal: Int32
        let peekResult: Int32
        let peekPID: pid_t
        let peekCode: Int32
        let peekStatus: Int32
    }

    private let lock = NSLock()
    private var recorded: [Event] = []

    func record(
        leaderPID: pid_t,
        signal: Int32,
        peekResult: Int32,
        peekPID: pid_t,
        peekCode: Int32,
        peekStatus: Int32
    ) {
        lock.withLock {
            recorded.append(Event(
                leaderPID: leaderPID,
                signal: signal,
                peekResult: peekResult,
                peekPID: peekPID,
                peekCode: peekCode,
                peekStatus: peekStatus
            ))
        }
    }

    func events() -> [Event] {
        lock.withLock { recorded }
    }
}
