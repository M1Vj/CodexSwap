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
        state = pathlib.Path(os.environ["TEST_PROXY_STATE"])
        assert pathlib.Path.cwd() == state and os.environ["TMPDIR"] == str(state)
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

    func testRestartsStubThenStopsAndClosesThePort() async throws {
        let state = try temporaryState()
        let supervisor = OpenCodeProxySupervisor(dataDirectory: state, launch: stub, initialBackoff: .milliseconds(40))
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
        XCTAssertEqual(phase, .ready)
        XCTAssertEqual(events, [.starting, .retrying, .starting, .ready])
        let attributes = try FileManager.default.attributesOfItem(atPath: state.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try String(contentsOf: state.appendingPathComponent("first-launch"), encoding: .utf8), state.path)
        await supervisor.stop()
        let stopped = await supervisor.phase
        XCTAssertEqual(stopped, .stopped)
        XCTAssertNotEqual(try loopbackSocket(port: port) { fd, address, length in
            Int(Darwin.connect(fd, address, length.pointee))
        }, 0)
    }

    private var stub: OpenCodeProxySupervisor.Launch {
        .init(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", """
        import http.server, json, os, pathlib, sys
        state = pathlib.Path(os.environ["TEST_PROXY_STATE"])
        assert pathlib.Path.cwd() == state
        assert os.environ["TMPDIR"] == str(state)
        marker = state / "first-launch"
        if not marker.exists():
            marker.write_text(str(state))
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
            (state / "instance.json").write_text(json.dumps(dict(
                service=service, pid=os.getpid(), host="127.0.0.1", port=port, requestedPort=port,
                fellBackToEphemeralPort=False)))
            listener.serve_forever()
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
