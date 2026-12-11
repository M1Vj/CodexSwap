import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
import NIOHTTP1
@testable import SwapKit

final class SettingsTests: XCTestCase {
    func testNewAutomationSettingsDecodeWithSafeDefaults() throws {
        let settings = try JSONDecoder().decode(Settings.self, from: Data("{}".utf8))

        XCTAssertFalse(settings.routeCodexAutomatically)
        XCTAssertFalse(settings.automaticallyWarmAccounts)
        XCTAssertFalse(Settings.default.warmDisabledRoutingAccounts)
        XCTAssertFalse(settings.warmDisabledRoutingAccounts)
        XCTAssertEqual(settings.warmupExcludedAccounts, [])
        XCTAssertFalse(settings.automaticallyResetExhaustedAccounts)
        XCTAssertEqual(settings.interactiveExhaustionPolicy, .resetCurrentFirst)
        XCTAssertEqual(settings.taskBoardExhaustionPolicy, .stopAndNotify)
        XCTAssertEqual(settings.autoResetProtectedAccounts, [])
        XCTAssertEqual(settings.proxyPort, Settings.defaultProxyPort)
        XCTAssertEqual(settings.proxyPort, 58_432)
    }

    func testQuotaExhaustionPoliciesDecodeInvalidValuesTolerantlyAndRoundTripIndependently() throws {
        let invalid = try JSONDecoder().decode(
            Settings.self,
            from: Data(#"{"interactiveExhaustionPolicy":"invalid","taskBoardExhaustionPolicy":"switchFirst"}"#.utf8)
        )

        XCTAssertEqual(invalid.interactiveExhaustionPolicy, .resetCurrentFirst)
        XCTAssertEqual(invalid.taskBoardExhaustionPolicy, .switchFirst)

        var settings = Settings.default
        settings.interactiveExhaustionPolicy = .stopAndNotify
        settings.taskBoardExhaustionPolicy = .resetCurrentFirst
        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))

        XCTAssertEqual(decoded.interactiveExhaustionPolicy, .stopAndNotify)
        XCTAssertEqual(decoded.taskBoardExhaustionPolicy, .resetCurrentFirst)
    }

    func testInvalidTaskBoardPolicyFallsBackWithoutDiscardingValidInteractivePolicy() throws {
        let decoded = try JSONDecoder().decode(
            Settings.self,
            from: Data(#"{"interactiveExhaustionPolicy":"switchFirst","taskBoardExhaustionPolicy":"invalid"}"#.utf8)
        )

        XCTAssertEqual(decoded.interactiveExhaustionPolicy, .switchFirst)
        XCTAssertEqual(decoded.taskBoardExhaustionPolicy, .stopAndNotify)
    }

    func testQuotaExhaustionPolicyTypeMismatchesThrow() {
        XCTAssertThrowsError(try JSONDecoder().decode(
            Settings.self,
            from: Data(#"{"interactiveExhaustionPolicy":true}"#.utf8)
        ))
        XCTAssertThrowsError(try JSONDecoder().decode(
            Settings.self,
            from: Data(#"{"taskBoardExhaustionPolicy":{"value":"switchFirst"}}"#.utf8)
        ))
    }

    func testAutomaticQuotaResetSettingsRoundTripThroughSettingsJSON() throws {
        var settings = Settings.default
        settings.automaticallyResetExhaustedAccounts = true
        settings.autoResetProtectedAccounts = ["protected-b", "protected-a"]

        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))

        XCTAssertTrue(decoded.automaticallyResetExhaustedAccounts)
        XCTAssertEqual(decoded.autoResetProtectedAccounts, ["protected-b", "protected-a"])
    }

    func testWarmupSettingsRoundTripThroughSettingsJSON() throws {
        var settings = Settings.default
        settings.warmDisabledRoutingAccounts = true
        settings.warmupExcludedAccounts = ["protected-b", "protected-a"]

        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))

        XCTAssertTrue(decoded.warmDisabledRoutingAccounts)
        XCTAssertEqual(decoded.warmupExcludedAccounts, ["protected-b", "protected-a"])
    }

    func testInvalidPersistedProxyPortFallsBackToSafeDefault() throws {
        let zero = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxyPort":0}"#.utf8))
        let tooHigh = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxyPort":70000}"#.utf8))

        XCTAssertEqual(zero.proxyPort, Settings.defaultProxyPort)
        XCTAssertEqual(tooHigh.proxyPort, Settings.defaultProxyPort)
    }

    func testPersistedBridgedModelsRejectRemoteHTTPButKeepLoopbackHTTPAndHTTPS() throws {
        var settings = Settings.default
        settings.bridgedModels = [
            BridgedModel(modelID: "remote-http", baseURL: "http://provider.example/v1"),
            BridgedModel(modelID: "loopback-http", baseURL: "http://127.0.0.1:1234/v1"),
            BridgedModel(modelID: "secure-https", baseURL: "https://provider.example/v1"),
        ]

        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))

        XCTAssertEqual(
            decoded.bridgedModels.map(\.modelID),
            ["loopback-http", "secure-https"],
            "persisted settings must use the shared bridged endpoint transport rule"
        )
    }

    func testDefaultBridgedEndpointRemainsOpenCodeHTTPS() {
        XCTAssertEqual(Settings.default.bridgedModels.first?.baseURL, "https://opencode.ai/zen/v1")
    }
}

final class CodexConfigManagerTests: XCTestCase {
    private enum ForcedIOError: Error { case failure }

    private final class StageRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stages: [CodexConfigMutationStage] = []

        func record(_ stage: CodexConfigMutationStage) {
            lock.lock()
            stages.append(stage)
            lock.unlock()
        }

        func contains(_ stage: CodexConfigMutationStage) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return stages.contains(stage)
        }
    }

    private final class ErrorRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Error] = []

        func record(_ error: Error) {
            lock.lock()
            errors.append(error)
            lock.unlock()
        }

        var isEmpty: Bool {
            lock.lock()
            defer { lock.unlock() }
            return errors.isEmpty
        }
    }

    private final class StateRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var value: CodexRoutingState?
        func record(_ state: CodexRoutingState) { lock.lock(); value = state; lock.unlock() }
        var state: CodexRoutingState? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func fixture() throws -> (home: URL, support: URL, config: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("config-manager-\(UUID().uuidString)")
        let home = root.appendingPathComponent("codex")
        let support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (home, support, home.appendingPathComponent("config.toml"))
    }

    private func rootAssignmentCount(_ key: String, in content: String) -> Int {
        var count = 0
        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { break }
            if trimmed.hasPrefix(key), trimmed.dropFirst(key.count).contains("=") { count += 1 }
        }
        return count
    }

    func testEnableConfigWriteFailureRestoresConfigAndPriorManifest() throws {
        let f = try fixture()
        let originalConfig = Data("model = \"gpt-5.6\"\n".utf8)
        let originalManifest = Data("prior-manifest".utf8)
        try originalConfig.write(to: f.config)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.config.path)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        try originalManifest.write(to: manifestURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifestURL.path)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .writeConfig { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
        XCTAssertEqual(try Data(contentsOf: f.config), originalConfig)
        XCTAssertEqual(try Data(contentsOf: manifestURL), originalManifest)
        let configMode = try FileManager.default.attributesOfItem(atPath: f.config.path)[.posixPermissions] as! NSNumber
        let manifestMode = try FileManager.default.attributesOfItem(atPath: manifestURL.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(configMode.intValue, 0o640)
        XCTAssertEqual(manifestMode.intValue, 0o644)
    }

    func testRepairConfigWriteFailureRestoresConfigAndManifest() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let setup = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        try Data("model_provider = \"previous\"\n".utf8).write(to: f.config)
        try setup.enable(proxyURL: proxy)
        var damaged = try String(contentsOf: f.config, encoding: .utf8)
        damaged = damaged.replacingOccurrences(of: "model_provider = \"openai\"", with: "model_provider = \"damaged\"")
        try Data(damaged.utf8).write(to: f.config)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let originalConfig = try Data(contentsOf: f.config)
        let originalManifest = try Data(contentsOf: manifestURL)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .writeConfig { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.repair(proxyURL: proxy))
        XCTAssertEqual(try Data(contentsOf: f.config), originalConfig)
        XCTAssertEqual(try Data(contentsOf: manifestURL), originalManifest)
    }

    func testEnableFromNoFilesConfigWriteFailureRestoresBothFilesToNonexistence() throws {
        let f = try fixture()
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .writeConfig { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.config.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testDisableMissingOriginalConfigRemovalFailureLeavesTransactionUntouched() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try CodexConfigManager(codexHome: f.home, supportDir: f.support).enable(proxyURL: proxy)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let originalConfig = try Data(contentsOf: f.config)
        let originalManifest = try Data(contentsOf: manifestURL)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .removeConfig { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.disable())
        XCTAssertEqual(try Data(contentsOf: f.config), originalConfig)
        XCTAssertEqual(try Data(contentsOf: manifestURL), originalManifest)
    }

    func testDisableManifestRemovalFailureRollsBackConfigAndManifest() throws {
        let f = try fixture()
        let original = Data("model = \"gpt-5.6\"\n".utf8)
        try original.write(to: f.config)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try CodexConfigManager(codexHome: f.home, supportDir: f.support).enable(proxyURL: proxy)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let enabledConfig = try Data(contentsOf: f.config)
        let enabledManifest = try Data(contentsOf: manifestURL)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .removeManifest { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.disable())
        XCTAssertEqual(try Data(contentsOf: f.config), enabledConfig)
        XCTAssertEqual(try Data(contentsOf: manifestURL), enabledManifest)
    }

    func testRollbackFailureReturnsDistinctTransactionRecoveryError() throws {
        let f = try fixture()
        try Data("model = \"gpt-5.6\"\n".utf8).write(to: f.config)
        let recorder = StageRecorder()
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            recorder.record(stage)
            if stage == .writeConfig || stage == .rollbackManifest { throw ForcedIOError.failure }
        }

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!)) { error in
            guard case CodexConfigManagerError.transactionRecoveryFailed(let context) = error else {
                return XCTFail("Expected distinct transaction recovery error, got \(error)")
            }
            XCTAssertTrue(context.contains("manifest"))
            XCTAssertFalse(context.contains("gpt-5.6"))
        }
        XCTAssertTrue(recorder.contains(.rollbackConfig))
    }

    func testExternalManifestEditIsPreservedDuringRollback() throws {
        let f = try fixture()
        try Data("model = \"gpt-5.6\"\n".utf8).write(to: f.config)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let external = Data("external-writer".utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .afterWriteManifestData {
                try external.write(to: manifestURL)
                throw ForcedIOError.failure
            }
        }

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!)) { error in
            guard case CodexConfigManagerError.transactionRecoveryFailed(let context) = error else {
                return XCTFail("Expected recovery conflict, got \(error)")
            }
            XCTAssertTrue(context.contains("manifest"))
        }
        XCTAssertEqual(try Data(contentsOf: manifestURL), external)
        XCTAssertEqual(try Data(contentsOf: f.config), Data("model = \"gpt-5.6\"\n".utf8))
    }

    func testExternalConfigEditBeforeTransactionSnapshotIsPreserved() throws {
        let f = try fixture()
        let original = Data("model = \"gpt-5.6\"\n".utf8)
        let external = Data("model = \"external\"\n".utf8)
        try original.write(to: f.config)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .beforeTransactionSnapshot { try external.write(to: f.config) }
        }

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!)) { error in
            XCTAssertTrue(error.localizedDescription.contains("config:preimage"))
        }
        XCTAssertEqual(try Data(contentsOf: f.config), external)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testPostDataPermissionFailuresRestoreBytesModesAndExistence() throws {
        for failingStage in [CodexConfigMutationStage.afterWriteManifestData, .afterWriteConfigData] {
            let f = try fixture()
            let original = Data("model = \"gpt-5.6\"\n".utf8)
            try original.write(to: f.config)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.config.path)
            let manifestURL = f.support.appendingPathComponent("routing-restore.json")
            let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
                if stage == failingStage { throw ForcedIOError.failure }
            }

            XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
            XCTAssertEqual(try Data(contentsOf: f.config), original)
            let mode = try FileManager.default.attributesOfItem(atPath: f.config.path)[.posixPermissions] as! NSNumber
            XCTAssertEqual(mode.intValue, 0o640)
            XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
        }
    }

    func testConcurrentManagersSerializeWholeMutationWorkflow() throws {
        let f = try fixture()
        let firstEntered = expectation(description: "first entered workflow")
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let first = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .workflowEntered {
                firstEntered.fulfill()
                _ = releaseFirst.wait(timeout: .now() + 5)
            }
        }
        let second = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .workflowEntered { secondEntered.signal() }
        }
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let firstDone = expectation(description: "first done")
        let secondDone = expectation(description: "second done")
        let errors = ErrorRecorder()
        DispatchQueue.global().async {
            defer { firstDone.fulfill() }
            do { try first.enable(proxyURL: proxy) } catch { errors.record(error) }
        }
        wait(for: [firstEntered], timeout: 2)
        DispatchQueue.global().async {
            defer { secondDone.fulfill() }
            do { try second.enable(proxyURL: proxy) } catch { errors.record(error) }
        }
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 0.1), .timedOut)
        releaseFirst.signal()
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 5), .success)
        wait(for: [firstDone, secondDone], timeout: 5)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(try second.state(proxyURL: proxy), .enabled)
    }

    func testManagersSharingConfigButDifferentSupportDirectoriesSerialize() throws {
        let f = try fixture()
        let entered = expectation(description: "first entered")
        let release = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let first = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .workflowEntered { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        }
        let secondSupport = f.support.deletingLastPathComponent().appendingPathComponent("other-support")
        let second = CodexConfigManager(codexHome: f.home, supportDir: secondSupport) { stage in
            if stage == .workflowEntered { secondEntered.signal() }
        }
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let done = expectation(description: "both done"); done.expectedFulfillmentCount = 2
        let errors = ErrorRecorder()
        DispatchQueue.global().async { defer { done.fulfill() }; do { try first.enable(proxyURL: proxy) } catch { errors.record(error) } }
        wait(for: [entered], timeout: 2)
        DispatchQueue.global().async { defer { done.fulfill() }; do { try second.enable(proxyURL: proxy) } catch { errors.record(error) } }
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 0.1), .timedOut)
        release.signal()
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 5), .success)
        wait(for: [done], timeout: 5)
        // The second manager may correctly reject the first manager's manifest as foreign;
        // this test's contract is that it cannot enter until the shared config lock is released.
    }

    func testStateWaitsForTransactionAndNeverObservesTransientManifestOnlyState() throws {
        let f = try fixture()
        let manifestWritten = expectation(description: "manifest written")
        let release = DispatchSemaphore(value: 0)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support) { stage in
            if stage == .afterWriteManifestData { manifestWritten.fulfill(); _ = release.wait(timeout: .now() + 5) }
        }
        let reader = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let enabled = expectation(description: "enable done")
        let errors = ErrorRecorder()
        DispatchQueue.global().async { defer { enabled.fulfill() }; do { try manager.enable(proxyURL: proxy) } catch { errors.record(error) } }
        wait(for: [manifestWritten], timeout: 2)
        let stateDone = DispatchSemaphore(value: 0)
        let states = StateRecorder()
        DispatchQueue.global().async {
            do { states.record(try reader.state(proxyURL: proxy)) } catch { errors.record(error) }
            stateDone.signal()
        }
        XCTAssertEqual(stateDone.wait(timeout: .now() + 0.1), .timedOut)
        release.signal()
        XCTAssertEqual(stateDone.wait(timeout: .now() + 5), .success)
        wait(for: [enabled], timeout: 5)
        XCTAssertEqual(states.state, .enabled)
        XCTAssertTrue(errors.isEmpty)
    }

    func testEnableAndDisableRestoresExistingConfigByteForByte() throws {
        let f = try fixture()
        let original = """
        model = "gpt-5.6"
        chatgpt_base_url = "https://example.invalid/backend-api"
        openai_base_url = "https://api.example.invalid/v1"
        model_provider = "previous"

        [model_providers.codexswap]
        name = "Previous"
        base_url = "https://example.invalid/codex"

        [projects."/tmp/example"]
        trust_level = "trusted"
        """
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        XCTAssertEqual(try manager.state(proxyURL: proxy), .enabled)
        let enabled = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertTrue(enabled.contains("# BEGIN CODEXSWAP MANAGED ROUTING"))
        XCTAssertTrue(enabled.contains("openai_base_url = \"http://127.0.0.1:58432/backend-api/codex\""))
        XCTAssertTrue(enabled.contains("model_provider = \"openai\""))
        XCTAssertFalse(enabled.contains("[model_providers.codexswap]"))
        XCTAssertLessThan(enabled.range(of: "# BEGIN CODEXSWAP")!.lowerBound, enabled.range(of: "model = \"gpt-5.6\"")!.lowerBound)
        XCTAssertTrue(enabled.contains("chatgpt_base_url = \"https://example.invalid/backend-api\""))
        XCTAssertFalse(enabled.contains("chatgpt_base_url = \"http://127.0.0.1:58432/backend-api\""))
        XCTAssertFalse(enabled.contains("openai_base_url = \"https://api.example.invalid/v1\""))
        XCTAssertFalse(enabled.contains("model_provider = \"previous\""))
        XCTAssertFalse(enabled.contains("name = \"Previous\""))
        let manifestMode = try FileManager.default.attributesOfItem(atPath: f.support.appendingPathComponent("routing-restore.json").path)[.posixPermissions] as! NSNumber
        let backup = try FileManager.default.contentsOfDirectory(at: f.support.appendingPathComponent("config-backups"), includingPropertiesForKeys: nil).first!
        let backupMode = try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(manifestMode.intValue, 0o600)
        XCTAssertEqual(backupMode.intValue, 0o600)

        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
        XCTAssertEqual(try manager.state(proxyURL: proxy), .disabled)
    }

    func testDisablePreservesUnrelatedEditsMadeWhileEnabled() throws {
        let f = try fixture()
        let original = "model_provider = \"previous\"\nmodel = \"gpt-5.6\"\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try manager.enable(proxyURL: proxy)

        var changed = try String(contentsOf: f.config, encoding: .utf8)
        changed = "analytics = { enabled = false }\n" + changed
        try changed.write(to: f.config, atomically: true, encoding: .utf8)

        try manager.disable()
        let restored = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertTrue(restored.contains("analytics = { enabled = false }"))
        XCTAssertTrue(restored.contains("model_provider = \"previous\""))
        XCTAssertFalse(restored.contains("BEGIN CODEXSWAP"))
    }

    func testMissingOriginalConfigIsRemovedAfterDisable() throws {
        let f = try fixture()
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.config.path))
        let configMode = try FileManager.default.attributesOfItem(atPath: f.config.path)[.posixPermissions] as! NSNumber
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let manifestMode = try FileManager.default.attributesOfItem(atPath: manifestURL.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(configMode.intValue, 0o600)
        XCTAssertEqual(manifestMode.intValue, 0o600)
        try manager.disable()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.config.path))
    }

    func testEditedManagedBlockReportsNeedsRepair() throws {
        let f = try fixture()
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try manager.enable(proxyURL: proxy)
        var text = try String(contentsOf: f.config, encoding: .utf8)
        text = text.replacingOccurrences(of: "model_provider = \"openai\"", with: "model_provider = \"other\"")
        try text.write(to: f.config, atomically: true, encoding: .utf8)

        guard case .needsRepair = try manager.state(proxyURL: proxy) else {
            return XCTFail("Expected needsRepair")
        }
        XCTAssertThrowsError(try manager.disable())
    }

    func testRepairReinstallsManagedValuesAndKeepsRestorePoint() throws {
        let f = try fixture()
        let original = "model_provider = \"previous\"\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try manager.enable(proxyURL: proxy)
        var text = try String(contentsOf: f.config, encoding: .utf8)
        text = text.replacingOccurrences(of: "model_provider = \"openai\"", with: "model_provider = \"other\"")
        try text.write(to: f.config, atomically: true, encoding: .utf8)

        try manager.repair(proxyURL: proxy)
        XCTAssertEqual(try manager.state(proxyURL: proxy), .enabled)
        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testExistingSingleLineProviderConfigIsDisplacedAndRestored() throws {
        let f = try fixture()
        let original = "model_providers.codexswap = { name = \"custom\" }\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        XCTAssertEqual(try manager.state(proxyURL: proxy), .enabled)
        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testExistingModelProvidersTableRemainsValidAndIsRestored() throws {
        let f = try fixture()
        let original = """
        [model_providers]
        custom = { name = "Custom", base_url = "https://example.invalid" }
        """
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        let enabled = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertFalse(enabled.contains("[model_providers.codexswap]"))
        XCTAssertFalse(enabled.contains("model_providers.codexswap ="))
        XCTAssertTrue(enabled.contains("[model_providers]"))
        XCTAssertTrue(enabled.contains("custom = {"))

        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testQuotedOwnedRootKeyIsConservativelyRefusedWithoutRewriting() throws {
        let f = try fixture()
        let original = "\"openai_base_url\" = \"https://user.example/v1\"\nmodel = \"gpt-5.6\"\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.support.appendingPathComponent("routing-restore.json").path))
    }

    func testEscapedQuotedRootKeyIsConservativelyRefusedWithoutRewriting() throws {
        let f = try fixture()
        let original = #""openai_base_\u0075rl" = "https://user.example/v1""# + "\nmodel = \"gpt-5.6\"\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.support.appendingPathComponent("routing-restore.json").path))
    }

    func testTableHeaderWithTrailingCommentKeepsTableLocalOwnedLookingAssignment() throws {
        let f = try fixture()
        let original = """
        model = "gpt-5.6"

        [custom.routing] # user table
        openai_base_url = "https://table-local.example/v1"
        """
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        let enabled = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertTrue(enabled.contains("openai_base_url = \"https://table-local.example/v1\""))
        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testUnsupportedQuotedTableHeaderIsConservativelyRefusedWithoutRewriting() throws {
        let f = try fixture()
        let original = """
        model = "gpt-5.6"

        ["custom]routing"] # user table
        openai_base_url = "https://table-local.example/v1"
        """
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.support.appendingPathComponent("routing-restore.json").path))
    }

    func testAssignmentLookingLinesInsideMultilineStringsAreConservativelyRefused() throws {
        for original in [
            "notes = \"\"\"\nopenai_base_url = \\\"not-an-assignment\\\"\n\"\"\"\n",
            "notes = '''\nmodel_provider = \"not-an-assignment\"\n'''\n",
        ] {
            let f = try fixture()
            try original.write(to: f.config, atomically: true, encoding: .utf8)
            let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

            XCTAssertThrowsError(try manager.enable(proxyURL: URL(string: "http://127.0.0.1:58432")!))
            XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.support.appendingPathComponent("routing-restore.json").path))
        }
    }

    func testUserTopLevelKeysAreNeverReparentedUnderManagedTables() throws {
        let f = try fixture()
        let original = """
        model = "gpt-5.6"
        approval_policy = "on-request"

        [mcp_servers.example]
        command = "example"
        """
        try original.write(to: f.config, atomically: true, encoding: .utf8)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        try manager.enable(proxyURL: proxy)
        let enabled = try String(contentsOf: f.config, encoding: .utf8)

        // The prepended routing region must contain no table header, or every user top-level
        // key that follows it would be reparented into that table.
        let begin = enabled.range(of: "# BEGIN CODEXSWAP MANAGED ROUTING")!
        let end = enabled.range(of: "# END CODEXSWAP MANAGED ROUTING")!
        let routingRegion = enabled[begin.lowerBound..<end.upperBound]
        XCTAssertFalse(routingRegion.contains("["))

        XCTAssertTrue(routingRegion.contains("openai_base_url"))
        XCTAssertTrue(routingRegion.contains("model_provider = \"openai\""))
        XCTAssertFalse(enabled.contains("[model_providers.codexswap]"))
        XCTAssertTrue(enabled.contains("[mcp_servers.example]"))

        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testLegacySingleBlockLayoutIsMigratedAutomatically() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let legacyBlock = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:58432/backend-api"
        model_provider = "codexswap"

        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:58432/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED ROUTING
        """
        let legacyEnabled = legacyBlock + "\n\nmodel = \"gpt-5.6\"\n"
        try legacyEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let legacyManifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": "model = \"gpt-5.6\"\n",
            "displacedContent": "",
            "enabledContent": legacyEnabled,
            "managedBlock": legacyBlock,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: legacyManifest)
        try manifestData.write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        guard case .needsRepair = try manager.state(proxyURL: proxy) else {
            return XCTFail("Expected legacy layout to need repair")
        }
        XCTAssertTrue(try manager.migrateLegacyBackendRouting(proxyURL: proxy))
        XCTAssertEqual(try manager.state(proxyURL: proxy), .enabled)
        let repaired = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertTrue(repaired.contains("openai_base_url = \"http://127.0.0.1:58432/backend-api/codex\""))
        XCTAssertTrue(repaired.contains("model_provider = \"openai\""))
        XCTAssertFalse(repaired.contains("[model_providers.codexswap]"))

        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), "model = \"gpt-5.6\"\n")
    }

    func testLegacyBackendWideRouteMigratesToModelOnlyAndStillRestores() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let original = "chatgpt_base_url = \"https://example.invalid/backend-api\"\nmodel = \"gpt-5.6\"\n"
        let legacyRouting = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:58432/backend-api"
        model_provider = "codexswap"
        # END CODEXSWAP MANAGED ROUTING
        """
        let provider = """
        # BEGIN CODEXSWAP MANAGED PROVIDER
        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:58432/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED PROVIDER
        """
        let legacyEnabled = legacyRouting + "\n\nmodel = \"gpt-5.6\"\n\n" + provider + "\n"
        try legacyEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": original,
            "displacedContent": "chatgpt_base_url = \"https://example.invalid/backend-api\"",
            "enabledContent": legacyEnabled,
            "managedBlock": legacyRouting,
            "managedProviderBlock": provider,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        guard case .needsRepair = try manager.state(proxyURL: proxy) else {
            return XCTFail("Expected backend-wide routing to require migration")
        }
        XCTAssertTrue(try manager.migrateLegacyBackendRouting(proxyURL: proxy))
        XCTAssertEqual(try manager.state(proxyURL: proxy), .enabled)
        let migrated = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertFalse(migrated.contains("chatgpt_base_url = \"http://127.0.0.1:58432/backend-api\""))
        XCTAssertTrue(migrated.contains("chatgpt_base_url = \"https://example.invalid/backend-api\""))
        XCTAssertTrue(migrated.contains("openai_base_url = \"http://127.0.0.1:58432/backend-api/codex\""))
        XCTAssertTrue(migrated.contains("model_provider = \"openai\""))
        XCTAssertFalse(migrated.contains("[model_providers.codexswap]"))

        try manager.disable()
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
    }

    func testLegacyMigrationPreservesUnrelatedEditsWhenRoutingIsLaterDisabled() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let original = "model = \"gpt-5.6\"\n"
        let legacyRouting = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:58432/backend-api"
        model_provider = "codexswap"
        # END CODEXSWAP MANAGED ROUTING
        """
        let provider = """
        # BEGIN CODEXSWAP MANAGED PROVIDER
        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:58432/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED PROVIDER
        """
        let oldEnabled = legacyRouting + "\n\nmodel = \"gpt-5.6\"\n\n" + provider + "\n"
        let editedEnabled = legacyRouting
            + "\n\nmodel = \"gpt-5.6\"\nmodel_reasoning_effort = \"high\"\n\n"
            + provider + "\n"
        try editedEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": original,
            "displacedContent": "",
            "enabledContent": oldEnabled,
            "managedBlock": legacyRouting,
            "managedProviderBlock": provider,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertTrue(try manager.migrateLegacyBackendRouting(proxyURL: proxy))
        try manager.disable()

        let restored = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertTrue(restored.contains("model = \"gpt-5.6\""))
        XCTAssertTrue(restored.contains("model_reasoning_effort = \"high\""))
        XCTAssertFalse(restored.contains("BEGIN CODEXSWAP"))
    }

    func testLegacySplitMigrationAcceptsOldLoopbackPortAndRestoresLatestUserRootValuesOnce() throws {
        let f = try fixture()
        let currentProxy = URL(string: "http://127.0.0.1:58432")!
        let legacyRouting = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:49152/backend-api"
        model_provider = "codexswap"
        # END CODEXSWAP MANAGED ROUTING
        """
        let legacyProvider = """
        # BEGIN CODEXSWAP MANAGED PROVIDER
        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:49152/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED PROVIDER
        """
        let original = "openai_base_url = \"https://user.example/v1\"\nmodel_provider = \"original-user\"\nmodel = \"gpt-5.6\"\n"
        let legacyEnabled = legacyRouting
            + "\n\nopenai_base_url = \"https://user.example/v1\"\nmodel = \"gpt-5.6\"\n\n"
            + legacyProvider + "\n"
        let editedEnabled = legacyRouting
            + "\n\nopenai_base_url = \"https://user.example/v1\"\nmodel = \"gpt-5.6\"\nmodel_provider = \"latest-user\"\n\n"
            + legacyProvider + "\n"
        try editedEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": original,
            "displacedContent": "model_provider = \"original-user\"",
            "enabledContent": legacyEnabled,
            "managedBlock": legacyRouting,
            "managedProviderBlock": legacyProvider,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertTrue(try manager.migrateLegacyBackendRouting(proxyURL: currentProxy))
        let migrated = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertEqual(rootAssignmentCount("openai_base_url", in: migrated), 1)
        XCTAssertEqual(rootAssignmentCount("model_provider", in: migrated), 1)
        XCTAssertTrue(migrated.contains("openai_base_url = \"http://127.0.0.1:58432/backend-api/codex\""))
        XCTAssertTrue(migrated.contains("model_provider = \"openai\""))
        XCTAssertTrue(migrated.contains("model = \"gpt-5.6\""))

        try manager.disable()
        let restored = try String(contentsOf: f.config, encoding: .utf8)
        XCTAssertEqual(rootAssignmentCount("openai_base_url", in: restored), 1)
        XCTAssertEqual(rootAssignmentCount("model_provider", in: restored), 1)
        XCTAssertTrue(restored.contains("openai_base_url = \"https://user.example/v1\""))
        XCTAssertTrue(restored.contains("model_provider = \"latest-user\""))
    }

    func testLegacySingleMigrationAcceptsOldLoopbackPort() throws {
        let f = try fixture()
        let currentProxy = URL(string: "http://127.0.0.1:58432")!
        let legacyBlock = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://localhost:49152/backend-api"
        model_provider = "codexswap"

        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://localhost:49152/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED ROUTING
        """
        let legacyEnabled = legacyBlock + "\n\nmodel = \"gpt-5.6\"\n"
        try legacyEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": "model = \"gpt-5.6\"\n",
            "displacedContent": "",
            "enabledContent": legacyEnabled,
            "managedBlock": legacyBlock,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertTrue(try manager.migrateLegacyBackendRouting(proxyURL: currentProxy))
        XCTAssertEqual(try manager.state(proxyURL: currentProxy), .enabled)
    }

    func testLegacySingleMigrationRefusesHybridExtraProviderRegionByteForByte() throws {
        let f = try fixture()
        let currentProxy = URL(string: "http://127.0.0.1:58432")!
        let legacyBlock = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:49152/backend-api"
        model_provider = "codexswap"

        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:49152/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED ROUTING
        """
        let extraProvider = """
        # BEGIN CODEXSWAP MANAGED PROVIDER
        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://127.0.0.1:49152/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED PROVIDER
        """
        let content = legacyBlock + "\n\nmodel = \"gpt-5.6\"\n\n" + extraProvider + "\n"
        try content.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": "model = \"gpt-5.6\"\n",
            "displacedContent": "",
            "enabledContent": legacyBlock + "\n\nmodel = \"gpt-5.6\"\n",
            "managedBlock": legacyBlock,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        try manifestData.write(to: manifestURL)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertFalse(try manager.migrateLegacyBackendRouting(proxyURL: currentProxy))
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), content)
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestData)
    }

    func testLegacyMigrationRefusesNonLoopbackHistoricalEndpoint() throws {
        let f = try fixture()
        let currentProxy = URL(string: "http://127.0.0.1:58432")!
        let legacyRouting = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://proxy.example:49152/backend-api"
        model_provider = "codexswap"
        # END CODEXSWAP MANAGED ROUTING
        """
        let legacyProvider = """
        # BEGIN CODEXSWAP MANAGED PROVIDER
        [model_providers.codexswap]
        name = "CodexSwap"
        base_url = "http://proxy.example:49152/backend-api/codex"
        wire_api = "responses"
        requires_openai_auth = true
        # END CODEXSWAP MANAGED PROVIDER
        """
        let legacyEnabled = legacyRouting + "\n\n" + legacyProvider + "\n"
        try legacyEnabled.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": "",
            "displacedContent": "",
            "enabledContent": legacyEnabled,
            "managedBlock": legacyRouting,
            "managedProviderBlock": legacyProvider,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: f.support.appendingPathComponent("routing-restore.json"))
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertFalse(try manager.migrateLegacyBackendRouting(proxyURL: currentProxy))
    }

    func testLegacyMigrationRefusesLoopbackEndpointWithUserinfoOrMissingPort() throws {
        for legacyRoot in [
            "http://user@127.0.0.1:49152",
            "http://127.0.0.1",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
        ] {
            let f = try fixture()
            let currentProxy = URL(string: "http://127.0.0.1:58432")!
            let legacyRouting = """
            # BEGIN CODEXSWAP MANAGED ROUTING
            chatgpt_base_url = "\(legacyRoot)/backend-api"
            model_provider = "codexswap"
            # END CODEXSWAP MANAGED ROUTING
            """
            let legacyProvider = """
            # BEGIN CODEXSWAP MANAGED PROVIDER
            [model_providers.codexswap]
            name = "CodexSwap"
            base_url = "\(legacyRoot)/backend-api/codex"
            wire_api = "responses"
            requires_openai_auth = true
            # END CODEXSWAP MANAGED PROVIDER
            """
            let legacyEnabled = legacyRouting + "\n\n" + legacyProvider + "\n"
            try legacyEnabled.write(to: f.config, atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
            let manifest: [String: Any] = [
                "originalExisted": true,
                "originalContent": "",
                "displacedContent": "",
                "enabledContent": legacyEnabled,
                "managedBlock": legacyRouting,
                "managedProviderBlock": legacyProvider,
            ]
            try JSONSerialization.data(withJSONObject: manifest)
                .write(to: f.support.appendingPathComponent("routing-restore.json"))
            let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

            XCTAssertFalse(
                try manager.migrateLegacyBackendRouting(proxyURL: currentProxy),
                "Expected legacy endpoint \(legacyRoot) to be refused"
            )
        }
    }

    func testLegacyMigrationRefusesArbitraryManagedEdits() throws {
        let f = try fixture()
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let legacyBlock = """
        # BEGIN CODEXSWAP MANAGED ROUTING
        chatgpt_base_url = "http://127.0.0.1:58432/backend-api"
        model_provider = "codexswap"
        # END CODEXSWAP MANAGED ROUTING
        """
        let alteredBlock = legacyBlock.replacingOccurrences(of: "model_provider = \"codexswap\"", with: "model_provider = \"other\"")
        XCTAssertNotEqual(alteredBlock, legacyBlock)
        let content = alteredBlock + "\n\nmodel = \"gpt-5.6\"\n"
        try content.write(to: f.config, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.support, withIntermediateDirectories: true)
        let manifestURL = f.support.appendingPathComponent("routing-restore.json")
        let manifest: [String: Any] = [
            "originalExisted": true,
            "originalContent": "model = \"gpt-5.6\"\n",
            "displacedContent": "",
            "enabledContent": legacyBlock + "\n\nmodel = \"gpt-5.6\"\n",
            "managedBlock": legacyBlock,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        try manifestData.write(to: manifestURL)
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)

        XCTAssertFalse(try manager.migrateLegacyBackendRouting(proxyURL: proxy))
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), content)
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestData)
    }

    func testExactManagedBlockWithoutRestoreManifestNeedsRepair() throws {
        let f = try fixture()
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try manager.enable(proxyURL: proxy)
        try FileManager.default.removeItem(at: f.support.appendingPathComponent("routing-restore.json"))

        guard case .needsRepair(let detail) = try manager.state(proxyURL: proxy) else {
            return XCTFail("Expected missing manifest to need repair")
        }
        XCTAssertTrue(detail.contains("manifest"))
        XCTAssertThrowsError(try manager.disable())
    }

    func testUnreadableRestoreManifestNeverReportsRoutingHealthy() throws {
        let f = try fixture()
        let manager = CodexConfigManager(codexHome: f.home, supportDir: f.support)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        try manager.enable(proxyURL: proxy)
        try Data("not-json".utf8).write(to: f.support.appendingPathComponent("routing-restore.json"))

        guard case .needsRepair(let detail) = try manager.state(proxyURL: proxy) else {
            return XCTFail("Expected an unreadable manifest to require repair")
        }
        XCTAssertTrue(detail.contains("unreadable"))
        XCTAssertThrowsError(try manager.disable())
    }
}

final class RoutingEngineTests: XCTestCase {
    private func fixture() throws -> (engine: AppEngine, settings: SettingsStore, config: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("routing-engine-\(UUID().uuidString)")
        let codexHome = root.appendingPathComponent("codex")
        let support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let settings = SettingsStore(url: support.appendingPathComponent("settings.json"))
        let store = AccountStore(url: support.appendingPathComponent("accounts.json"))
        let manager = CodexConfigManager(codexHome: codexHome, supportDir: support)
        return (
            AppEngine(store: store, settingsStore: settings, configManager: manager),
            settings,
            codexHome.appendingPathComponent("config.toml")
        )
    }

    func testEnableAndDisableRoutingPersistsIntentAndRestoresConfig() async throws {
        let f = try fixture()
        let original = "model = \"gpt-5.6\"\n"
        try original.write(to: f.config, atomically: true, encoding: .utf8)

        try await f.engine.setAutomaticRouting(true, proxyURL: URL(string: "http://127.0.0.1:58432")!)
        let enabledSettings = await f.settings.get()
        let enabledSnapshot = await f.engine.snapshot()
        XCTAssertTrue(enabledSettings.routeCodexAutomatically)
        XCTAssertEqual(enabledSnapshot.routingState, .enabled)

        try await f.engine.setAutomaticRouting(false)
        let disabledSettings = await f.settings.get()
        let disabledSnapshot = await f.engine.snapshot()
        XCTAssertFalse(disabledSettings.routeCodexAutomatically)
        XCTAssertEqual(try String(contentsOf: f.config, encoding: .utf8), original)
        XCTAssertEqual(disabledSnapshot.routingState, .disabled)
    }

    func testExternalManagedBlockEditReportsRepairState() async throws {
        let f = try fixture()
        try await f.engine.setAutomaticRouting(true, proxyURL: URL(string: "http://127.0.0.1:58432")!)
        var text = try String(contentsOf: f.config, encoding: .utf8)
        let enabledText = text
        text = text.replacingOccurrences(of: "model_provider = \"openai\"", with: "model_provider = \"other\"")
        XCTAssertNotEqual(text, enabledText)
        try text.write(to: f.config, atomically: true, encoding: .utf8)

        let snapshot = await f.engine.snapshot()
        guard case .needsRepair = snapshot.routingState else {
            return XCTFail("Expected needsRepair")
        }

        try await f.engine.repairAutomaticRouting(proxyURL: URL(string: "http://127.0.0.1:58432")!)
        let repaired = await f.engine.snapshot()
        XCTAssertEqual(repaired.routingState, .enabled)
    }

    func testEnableRoutingWithoutRunningProxyDoesNotChangeConfig() async throws {
        let f = try fixture()

        do {
            try await f.engine.setAutomaticRouting(true)
            XCTFail("Expected routing enable to fail without a running proxy")
        } catch {
            // Expected.
        }
        let settings = await f.settings.get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.config.path))
        XCTAssertFalse(settings.routeCodexAutomatically)
    }
}

final class WarmupProxyTests: XCTestCase {
    private func account(_ alias: String) -> Account {
        Account(alias: alias, accountID: "id-\(alias)", accessToken: "token-\(alias)")
    }

    func testUpstreamHeadersStripWarmupSelectorAndReplaceCredentials() {
        var headers = HTTPHeaders()
        headers.add(name: ProxyRequestMode.warmupHeader, value: "b")
        headers.add(name: "Authorization", value: "Bearer disposable")
        let account = self.account("b")

        let sanitized = proxyUpstreamHeaders(headers, account: account)

        XCTAssertNil(sanitized.first(name: ProxyRequestMode.warmupHeader))
        XCTAssertEqual(sanitized.first(name: "Authorization"), "Bearer token-b")
        XCTAssertEqual(sanitized.first(name: "ChatGPT-Account-Id"), "id-b")
    }

    func testWarmupSelectorIsOnlyHonoredForLoopbackResponsePosts() {
        var headers = HTTPHeaders()
        headers.add(name: ProxyRequestMode.warmupHeader, value: "b")

        XCTAssertEqual(proxyRequestMode(headers: headers, method: .POST, path: "/backend-api/codex/responses", loopbackOnly: true), .warmup(alias: "b"))
        XCTAssertEqual(proxyRequestMode(headers: headers, method: .GET, path: "/backend-api/wham/usage", loopbackOnly: true), .normal)
        XCTAssertEqual(proxyRequestMode(headers: headers, method: .POST, path: "/backend-api/codex/responses", loopbackOnly: false), .normal)
    }

    private func jwt(expiringIn seconds: TimeInterval) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: ["exp": Int(Date().addingTimeInterval(seconds).timeIntervalSince1970)])
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(payload).sig"
    }

    func testMarkLimitedDoesNotRotateActiveAccount() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-limit-\(UUID().uuidString).json")
        let store = AccountStore(url: url)
        await store.upsert(account("a"))
        await store.upsert(account("b"))
        _ = await store.setActive("a")
        let reset = Date().addingTimeInterval(3600)

        await store.markLimited("b", limit: "5h", resetAt: reset, fallbackCooldown: 18_000)
        let active = await store.activeAlias()
        let limited = await store.account("b")

        XCTAssertEqual(active, "a")
        XCTAssertEqual(limited?.disabledUntil["5h"], reset)
    }
}

private actor InvocationCounter {
    private var count = 0

    func increment() { count += 1 }
    func value() -> Int { count }
}

final class WebSocketPrewarmProxyTests: XCTestCase {
    func testClassifierOnlyMatchesWebSocketResponseGets() {
        var websocketHeaders = HTTPHeaders()
        websocketHeaders.add(name: "Upgrade", value: "h2c, WebSocket")

        XCTAssertTrue(isWebSocketPrewarmRequest(
            headers: websocketHeaders,
            method: .GET,
            path: "/backend-api/codex/responses?session=test"
        ))
        XCTAssertTrue(isWebSocketPrewarmRequest(
            headers: websocketHeaders,
            method: .GET,
            path: "/v1/responses"
        ))
        XCTAssertFalse(isWebSocketPrewarmRequest(
            headers: websocketHeaders,
            method: .POST,
            path: "/backend-api/codex/responses"
        ))
        XCTAssertFalse(isWebSocketPrewarmRequest(
            headers: websocketHeaders,
            method: .GET,
            path: "/backend-api/codex/models"
        ))
        XCTAssertFalse(isWebSocketPrewarmRequest(
            headers: HTTPHeaders(),
            method: .GET,
            path: "/backend-api/codex/responses"
        ))

        var otherUpgradeHeaders = HTTPHeaders()
        otherUpgradeHeaders.add(name: "Upgrade", value: "h2c")
        XCTAssertFalse(isWebSocketPrewarmRequest(
            headers: otherUpgradeHeaders,
            method: .GET,
            path: "/backend-api/codex/responses"
        ))
    }

    func testWebSocketPrewarmReturns426BeforeSettingsRoutingOrAccountSelection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("websocket-prewarm-proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsCalls = InvocationCounter()
        let routingCalls = InvocationCounter()
        var config = ProxyServer.Config()
        config.port = 0
        config.upstream = URL(string: "http://127.0.0.1:9")!
        let server = ProxyServer(
            config: config,
            settingsProvider: {
                await settingsCalls.increment()
                return .default
            },
            routingEnabledProvider: {
                await routingCalls.increment()
                return false
            }
        )

        try await server.start()
        do {
            let boundPort = await server.port()
            let port = try XCTUnwrap(boundPort)
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/backend-api/codex/responses?session=test")!)
            request.httpMethod = "GET"
            request.timeoutInterval = 2
            request.setValue("Upgrade", forHTTPHeaderField: "Connection")
            request.setValue("websocket", forHTTPHeaderField: "Upgrade")

            let (_, response) = try await URLSession.shared.data(for: request)
            let settingsCallCount = await settingsCalls.value()
            let routingCallCount = await routingCalls.value()

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 426)
            XCTAssertEqual(settingsCallCount, 0)
            XCTAssertEqual(routingCallCount, 0)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

private actor FakeWarmupRunner: WarmupCommandRunning {
    private var aliases: [String] = []
    private let failing: Set<String>

    init(failing: Set<String> = []) { self.failing = failing }

    func run(alias: String, proxyURL: URL) async throws {
        aliases.append(alias)
        if failing.contains(alias) { throw WarmupCommandError.failed("Bearer secret-token") }
    }

    func calls() -> [String] { aliases }
}

private actor BlockingWarmupRunner: WarmupCommandRunning {
    private var continuation: CheckedContinuation<Void, Never>?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var started = false

    func run(alias: String, proxyURL: URL) async throws {
        started = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
    }

    func hasStarted() -> Bool { started }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

private actor FirstBlockingWarmupRunner: WarmupCommandRunning {
    private var continuation: CheckedContinuation<Void, Never>?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var aliases: [String] = []
    private var blockedFirst = false

    func run(alias: String, proxyURL: URL) async throws {
        aliases.append(alias)
        guard !blockedFirst else { return }
        blockedFirst = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        if blockedFirst { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }

    func calls() -> [String] { aliases }
}

private actor FakeUsageFetcher: UsageFetching {
    private var accountIDs: [String] = []

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        accountIDs.append(accountID)
        return [
            UsageWindow(label: "5h", usedPercent: 1, windowSeconds: 18_000, resetAt: Date().addingTimeInterval(18_000)),
            UsageWindow(label: "Weekly", usedPercent: 1, windowSeconds: 604_800, resetAt: Date().addingTimeInterval(604_800)),
        ]
    }

    func calls() -> [String] { accountIDs }
}

private actor ScriptedUsageFetcher: UsageFetching {
    private let windowsByAccountID: [String: [UsageWindow]]
    private var accountIDs: [String] = []

    init(windowsByAccountID: [String: [UsageWindow]]) {
        self.windowsByAccountID = windowsByAccountID
    }

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        accountIDs.append(accountID)
        return windowsByAccountID[accountID] ?? []
    }

    func calls() -> [String] { accountIDs }
}

final class QuotaWarmupServiceTests: XCTestCase {
    private func account(_ alias: String, now: Date, needsLogin: Bool = false) -> Account {
        Account(
            alias: alias,
            accountID: "id-\(alias)",
            accessToken: "token",
            needsLogin: needsLogin,
            usage: [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: now.addingTimeInterval(18_000))]
        )
    }

    func testWarmupRecordDecodesBeforeObservationFieldsWereAdded() throws {
        let data = #"{"succeededAt":"2027-01-15T13:00:00Z","primaryResetAt":"2027-01-15T18:00:00Z","secondaryResetAt":null,"retryAfter":null}"#.data(using: .utf8)!

        let record = try JSONDecoder.codex.decode(WarmupRecord.self, from: data)

        XCTAssertNil(record.observedPrimaryResetAt)
        XCTAssertNil(record.observedAt)
        XCTAssertEqual(record.stableObservationCount, 0)
        XCTAssertEqual(record.outcome, .unknown)
        XCTAssertNil(record.attemptedAt)
    }

    func testRunsEligibleAccountsSequentiallyAndDeduplicatesCurrentCycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-service-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let runner = FakeWarmupRunner()
        let service = QuotaWarmupService(runner: runner, ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = [account("a", now: now), account("b", now: now, needsLogin: true)]
        let proxy = URL(string: "http://127.0.0.1:58432")!

        let first = await service.run(accounts: accounts, proxyURL: proxy, now: now)
        let second = await service.run(accounts: accounts, proxyURL: proxy, now: now.addingTimeInterval(60))
        let forced = await service.run(accounts: [accounts[0]], proxyURL: proxy, force: true, now: now.addingTimeInterval(120))
        let calls = await runner.calls()

        XCTAssertEqual(first.warmed, [])
        XCTAssertEqual(first.attempted, ["a"])
        XCTAssertEqual(first.skipped["b"], "needs login")
        XCTAssertEqual(second.skipped["a"], "already warmed for this cycle")
        XCTAssertEqual(forced.warmed, [])
        XCTAssertEqual(forced.attempted, ["a"])
        XCTAssertEqual(calls, ["a", "a"])
    }

    func testWarmupUsesSharedInterprocessLockAcrossServiceActors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-process-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let lockURL = root.appendingPathComponent("warmup.lock")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let account = account("a", now: now)
        let firstRunner = BlockingWarmupRunner()
        let first = QuotaWarmupService(
            runner: firstRunner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("first.json")),
            lockURL: lockURL
        )
        let secondRunner = FakeWarmupRunner()
        let second = QuotaWarmupService(
            runner: secondRunner,
            ledger: WarmupLedgerStore(url: root.appendingPathComponent("second.json")),
            lockURL: lockURL
        )
        let proxy = URL(string: "http://127.0.0.1:58432")!

        let firstTask = Task { await first.run(accounts: [account], proxyURL: proxy, now: now) }
        await firstRunner.waitUntilStarted()
        let firstStarted = await firstRunner.hasStarted()
        XCTAssertTrue(firstStarted)

        let overlapping = await second.run(accounts: [account], proxyURL: proxy, now: now)
        XCTAssertEqual(overlapping.skipped["all"], "warm-up already running")
        let secondCalls = await secondRunner.calls()
        XCTAssertEqual(secondCalls, [])

        await firstRunner.finish()
        _ = await firstTask.value
    }

    func testRunsAgainAfterRecordedPrimaryResetAndRedactsFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-reset-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let runner = FakeWarmupRunner(failing: ["bad"])
        let service = QuotaWarmupService(runner: runner, ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let a = account("a", now: now)

        _ = await service.run(accounts: [a], proxyURL: proxy, now: now)
        let afterReset = await service.run(accounts: [a, account("bad", now: now)], proxyURL: proxy, now: now.addingTimeInterval(18_001))
        let immediateRepeat = await service.run(accounts: [a], proxyURL: proxy, now: now.addingTimeInterval(18_002))

        XCTAssertEqual(afterReset.warmed, [])
        XCTAssertEqual(afterReset.attempted, ["a", "bad"])
        XCTAssertNotNil(afterReset.failed["bad"])
        XCTAssertFalse(afterReset.failed["bad"]!.contains("secret-token"))
        XCTAssertEqual(immediateRepeat.skipped["a"], "already warmed for this cycle")
    }

    func testWeeklyOnlyUsageSchedulesNextWarmAtWeeklyReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-weekly-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let runner = FakeWarmupRunner()
        let service = QuotaWarmupService(runner: runner, ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weeklyReset = now.addingTimeInterval(518_400)
        let account = Account(
            alias: "a",
            accountID: "id-a",
            accessToken: "token",
            usage: [UsageWindow(label: "Weekly", usedPercent: 3, windowSeconds: 604_800, resetAt: weeklyReset)]
        )
        let proxy = URL(string: "http://127.0.0.1:58432")!

        let first = await service.run(accounts: [account], proxyURL: proxy, now: now)
        // With no short window to restart, a 5h cadence would only burn weekly quota.
        let afterFiveHours = await service.run(accounts: [account], proxyURL: proxy, now: now.addingTimeInterval(18_001))
        let dueBeforeWeeklyReset = await service.hasDueAccount(in: [account], now: now.addingTimeInterval(18_001))
        let atWeeklyReset = await service.run(accounts: [account], proxyURL: proxy, now: weeklyReset)

        XCTAssertEqual(first.warmed, [])
        XCTAssertEqual(first.attempted, ["a"])
        XCTAssertEqual(afterFiveHours.skipped["a"], "already warmed for this cycle")
        XCTAssertFalse(dueBeforeWeeklyReset)
        XCTAssertEqual(atWeeklyReset.warmed, [])
        XCTAssertEqual(atWeeklyReset.attempted, ["a"])
    }

    func testUpdateObservedUsageAdoptsWeeklyResetWhenShortWindowAbsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-observe-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weeklyReset = now.addingTimeInterval(518_400)
        let bare = Account(alias: "a", accountID: "id-a", accessToken: "token")
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [bare], proxyURL: proxy, now: now)
        var observed = bare
        observed.usage = [UsageWindow(label: "Weekly", usedPercent: 3, windowSeconds: 604_800, resetAt: weeklyReset)]
        await service.updateObservedUsage(for: [observed], now: now.addingTimeInterval(5))

        let record = await ledger.record(for: "a")
        XCTAssertEqual(record?.primaryResetAt, weeklyReset)
        XCTAssertEqual(record?.secondaryResetAt, weeklyReset)
    }

    func testFutureResetWithNonzeroUsageVerifiesStaleCycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-verified-nonzero-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let now = stale.addingTimeInterval(18_001)
        let reset = now.addingTimeInterval(9_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: now)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 4, windowSeconds: 18_000, resetAt: reset)]

        let dueBeforeObservation = await service.hasDueAccount(in: [observed], now: now)
        XCTAssertTrue(dueBeforeObservation)
        await service.updateObservedUsage(for: [observed], now: now)

        let dueAfterObservation = await service.hasDueAccount(in: [observed], now: now)
        XCTAssertFalse(dueAfterObservation)
        let record = await ledger.record(for: "a")
        XCTAssertEqual(record?.primaryResetAt, reset)
        XCTAssertEqual(record?.observedPrimaryResetAt, reset)
        XCTAssertEqual(record?.stableObservationCount, 1)
        XCTAssertEqual(record?.outcome, .verified)
        XCTAssertEqual(record?.observedAt, now)
    }

    func testTwoMatchingZeroPercentObservationsVerifyStaleCycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-verified-zero-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let firstPoll = stale.addingTimeInterval(18_001)
        let secondPoll = firstPoll.addingTimeInterval(60)
        let reset = secondPoll.addingTimeInterval(9_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: firstPoll)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: firstPoll)

        let dueAfterFirstObservation = await service.hasDueAccount(in: [observed], now: firstPoll)
        XCTAssertTrue(dueAfterFirstObservation)

        await service.updateObservedUsage(for: [observed], now: secondPoll)

        let dueAfterSecondObservation = await service.hasDueAccount(in: [observed], now: secondPoll)
        XCTAssertFalse(dueAfterSecondObservation)
        let thirdPoll = secondPoll.addingTimeInterval(60)
        let fourthPoll = thirdPoll.addingTimeInterval(60)
        await service.updateObservedUsage(for: [observed], now: thirdPoll)
        await service.updateObservedUsage(for: [observed], now: fourthPoll)
        let record = await ledger.record(for: "a")
        XCTAssertEqual(record?.primaryResetAt, reset)
        XCTAssertEqual(record?.observedPrimaryResetAt, reset)
        XCTAssertEqual(record?.stableObservationCount, 2)
        XCTAssertEqual(record?.outcome, .verified)
        XCTAssertEqual(record?.observedAt, fourthPoll)
    }

    func testMovingZeroPercentFutureResetRemainsPendingAndDue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-pending-moving-reset-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let firstPoll = stale.addingTimeInterval(18_001)
        let secondPoll = firstPoll.addingTimeInterval(60)
        let firstReset = firstPoll.addingTimeInterval(9_000)
        let movingReset = firstReset.addingTimeInterval(60)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: firstPoll)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: firstReset)]
        await service.updateObservedUsage(for: [observed], now: firstPoll)
        let dueAfterFirstObservation = await service.hasDueAccount(in: [observed], now: firstPoll)
        XCTAssertTrue(dueAfterFirstObservation)

        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: movingReset)]
        await service.updateObservedUsage(for: [observed], now: secondPoll)

        let dueAfterMovingObservation = await service.hasDueAccount(in: [observed], now: secondPoll)
        XCTAssertTrue(dueAfterMovingObservation)
        let record = await ledger.record(for: "a")
        XCTAssertEqual(record?.primaryResetAt, stale.addingTimeInterval(18_000))
        XCTAssertEqual(record?.observedPrimaryResetAt, movingReset)
        XCTAssertEqual(record?.stableObservationCount, 1)
        XCTAssertEqual(record?.outcome, .pending)
        XCTAssertEqual(record?.observedAt, secondPoll)
    }

    func testMissingShortResetBreaksZeroObservationStability() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-pending-missing-reset-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let firstPoll = stale.addingTimeInterval(18_001)
        let missingResetPoll = firstPoll.addingTimeInterval(60)
        let finalPoll = missingResetPoll.addingTimeInterval(60)
        let reset = finalPoll.addingTimeInterval(9_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: firstPoll)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: firstPoll)

        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)]
        await service.updateObservedUsage(for: [observed], now: missingResetPoll)

        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: finalPoll)

        let dueAfterMissingReset = await service.hasDueAccount(in: [observed], now: finalPoll)
        let record = await ledger.record(for: "a")
        XCTAssertTrue(dueAfterMissingReset)
        XCTAssertEqual(record?.observedPrimaryResetAt, reset)
        XCTAssertEqual(record?.stableObservationCount, 1)
        XCTAssertEqual(record?.outcome, .pending)
    }

    func testAbsentShortWindowBreaksZeroObservationStabilityAndKeepsWeeklySchedule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-pending-absent-short-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let firstPoll = stale.addingTimeInterval(18_001)
        let absentPoll = firstPoll.addingTimeInterval(60)
        let finalPoll = absentPoll.addingTimeInterval(60)
        let reset = finalPoll.addingTimeInterval(9_000)
        let weeklyReset = absentPoll.addingTimeInterval(500_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: firstPoll)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: firstPoll)

        observed.usage = [UsageWindow(label: "Weekly", usedPercent: 0, windowSeconds: 604_800, resetAt: weeklyReset)]
        await service.updateObservedUsage(for: [observed], now: absentPoll)
        let absentRecord = await ledger.record(for: "a")
        XCTAssertEqual(absentRecord?.primaryResetAt, weeklyReset)

        observed.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: finalPoll)

        let dueAfterAbsentWindow = await service.hasDueAccount(in: [observed], now: finalPoll)
        let record = await ledger.record(for: "a")
        XCTAssertTrue(dueAfterAbsentWindow)
        XCTAssertEqual(record?.observedPrimaryResetAt, reset)
        XCTAssertEqual(record?.stableObservationCount, 1)
        XCTAssertEqual(record?.outcome, .pending)
    }

    func testEmptyUsageAfterVerifiedResetClearsLineageAndIsDue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-pending-empty-usage-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let stale = Date(timeIntervalSince1970: 1_800_000_000)
        let verifiedPoll = stale.addingTimeInterval(18_001)
        let emptyPoll = verifiedPoll.addingTimeInterval(60)
        let reset = verifiedPoll.addingTimeInterval(9_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!

        _ = await service.run(accounts: [account("a", now: stale)], proxyURL: proxy, now: stale)
        var observed = account("a", now: verifiedPoll)
        observed.usage = [UsageWindow(label: "5h", usedPercent: 1, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: verifiedPoll)
        let verifiedRecord = await ledger.record(for: "a")
        XCTAssertEqual(verifiedRecord?.outcome, .verified)

        observed.usage = []
        await service.updateObservedUsage(for: [observed], now: emptyPoll)

        let dueAfterEmptyUsage = await service.hasDueAccount(in: [observed], now: emptyPoll)
        let record = await ledger.record(for: "a")
        XCTAssertTrue(dueAfterEmptyUsage)
        XCTAssertNil(record?.observedPrimaryResetAt)
        XCTAssertEqual(record?.stableObservationCount, 0)
        XCTAssertEqual(record?.primaryResetAt, emptyPoll)
        XCTAssertEqual(record?.outcome, .pending)
    }

    func testEmptyUsagePreservesWeeklyOnlyDeadlineUntilWeeklyReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-weekly-empty-usage-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let runner = FakeWarmupRunner()
        let service = QuotaWarmupService(runner: runner, ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weeklyReset = now.addingTimeInterval(604_800)
        let weeklyUsage = [
            UsageWindow(label: "Weekly", usedPercent: 3, windowSeconds: 604_800, resetAt: weeklyReset)
        ]
        let account = Account(alias: "a", accountID: "id-a", accessToken: "token", usage: weeklyUsage)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        await ledger.setRecord(
            WarmupRecord(
                succeededAt: now.addingTimeInterval(-100),
                primaryResetAt: weeklyReset,
                secondaryResetAt: weeklyReset,
                outcome: .pending,
                attemptedAt: now.addingTimeInterval(-100)
            ),
            for: "a"
        )

        var emptyUsage = account
        emptyUsage.usage = []
        await service.updateObservedUsage(for: [emptyUsage], now: now)

        let beforeReset = await service.run(accounts: [account], proxyURL: proxy, now: now)
        let runnerCallsBeforeReset = await runner.calls()
        let dueBeforeReset = await service.hasDueAccount(in: [account], now: now)
        let dueAtWeeklyReset = await service.hasDueAccount(in: [account], now: weeklyReset)
        let record = await ledger.record(for: "a")

        XCTAssertEqual(account.usage, weeklyUsage)
        XCTAssertEqual(beforeReset.attempted, [])
        XCTAssertEqual(runnerCallsBeforeReset, [])
        XCTAssertFalse(dueBeforeReset)
        XCTAssertTrue(dueAtWeeklyReset)
        XCTAssertEqual(record?.primaryResetAt, weeklyReset)
        XCTAssertEqual(record?.secondaryResetAt, weeklyReset)
    }

    func testWarmupRecordClampsStableObservationCountInConstructorAndDecoder() throws {
        let negative = WarmupRecord(
            succeededAt: Date(timeIntervalSince1970: 1_800_000_000),
            primaryResetAt: nil,
            secondaryResetAt: nil,
            stableObservationCount: -1
        )
        let huge = WarmupRecord(
            succeededAt: Date(timeIntervalSince1970: 1_800_000_000),
            primaryResetAt: nil,
            secondaryResetAt: nil,
            stableObservationCount: Int.max
        )
        let negativeData = #"{"succeededAt":"2027-01-15T13:00:00Z","stableObservationCount":-1}"#.data(using: .utf8)!
        let hugeData = #"{"succeededAt":"2027-01-15T13:00:00Z","stableObservationCount":9223372036854775807}"#.data(using: .utf8)!

        let decodedNegative = try JSONDecoder.codex.decode(WarmupRecord.self, from: negativeData)
        let decodedHuge = try JSONDecoder.codex.decode(WarmupRecord.self, from: hugeData)

        XCTAssertEqual(negative.stableObservationCount, 0)
        XCTAssertEqual(huge.stableObservationCount, 2)
        XCTAssertEqual(decodedNegative.stableObservationCount, 0)
        XCTAssertEqual(decodedHuge.stableObservationCount, 2)
    }

    func testFailedAutomaticWarmupBacksOffBeforeRetrying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-backoff-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let runner = FakeWarmupRunner(failing: ["bad"])
        let service = QuotaWarmupService(runner: runner, ledger: ledger, failureRetrySeconds: 300)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let accounts = [account("bad", now: now)]

        _ = await service.run(accounts: accounts, proxyURL: proxy, now: now)

        let dueBeforeBackoff = await service.hasDueAccount(in: accounts, now: now.addingTimeInterval(299))
        let dueAfterBackoff = await service.hasDueAccount(in: accounts, now: now.addingTimeInterval(300))
        XCTAssertFalse(dueBeforeBackoff)
        XCTAssertTrue(dueAfterBackoff)
    }

    func testSuccessfulAttemptWithoutFreshResetIsUnknownAndBacksOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-attempt-unknown-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let bare = Account(alias: "a", accountID: "id-a", accessToken: "token")

        let summary = await service.run(accounts: [bare], proxyURL: proxy, now: now)
        let record = await ledger.record(for: "a")

        XCTAssertEqual(summary.warmed, [])
        XCTAssertEqual(summary.attempted, ["a"])
        XCTAssertEqual(record?.outcome, .unknown)
        XCTAssertEqual(record?.attemptedAt, now)
        XCTAssertNotNil(record?.retryAfter)
        let dueBeforeBackoff = await service.hasDueAccount(in: [bare], now: now.addingTimeInterval(1_799))
        XCTAssertFalse(dueBeforeBackoff)

        var missing = bare
        missing.usage = [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)]
        let afterBackoff = now.addingTimeInterval(1_801)
        await service.updateObservedUsage(for: [missing], now: afterBackoff)
        let pendingRecord = await ledger.record(for: "a")

        XCTAssertEqual(pendingRecord?.outcome, .pending)
        let dueAfterBackoff = await service.hasDueAccount(in: [missing], now: afterBackoff)
        XCTAssertTrue(dueAfterBackoff)
    }

    func testFailedAttemptCanBeVerifiedByFreshUsageAndClearsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("warmup-attempt-failure-\(UUID().uuidString)")
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(failing: ["bad"]), ledger: ledger)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let proxy = URL(string: "http://127.0.0.1:58432")!
        let bare = Account(alias: "bad", accountID: "id-bad", accessToken: "token")

        let summary = await service.run(accounts: [bare], proxyURL: proxy, now: now)
        XCTAssertEqual(summary.warmed, [])
        XCTAssertEqual(summary.attempted, ["bad"])
        let attemptRecord = await ledger.record(for: "bad")
        XCTAssertNotNil(attemptRecord?.retryAfter)

        let reset = now.addingTimeInterval(9_000)
        var observed = bare
        observed.usage = [UsageWindow(label: "5h", usedPercent: 4, windowSeconds: 18_000, resetAt: reset)]
        await service.updateObservedUsage(for: [observed], now: now.addingTimeInterval(1))
        let record = await ledger.record(for: "bad")

        XCTAssertEqual(record?.outcome, .verified)
        XCTAssertNil(record?.retryAfter)
        let dueAfterVerification = await service.hasDueAccount(in: [observed], now: now.addingTimeInterval(1))
        XCTAssertFalse(dueAfterVerification)
    }

    func testLegacyWarmupSummaryJSONDecodesWithoutAttemptedField() throws {
        let data = #"{"startedAt":"2027-01-15T13:00:00Z","finishedAt":"2027-01-15T13:01:00Z","warmed":["a"],"skipped":{},"failed":{}}"#.data(using: .utf8)!

        let summary = try JSONDecoder.codex.decode(WarmupSummary.self, from: data)

        XCTAssertEqual(summary.warmed, ["a"])
        XCTAssertEqual(summary.attempted, [])
        XCTAssertEqual(summary.statusText, "1 warmed · 0 attempted · 0 skipped · 0 failed")
    }

    func testFastWarmupProcessCannotMissTermination() async throws {
        let runner = ProcessWarmupRunner(binary: "/usr/bin/true", timeoutSeconds: 1)
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            try await runner.run(alias: "fast", proxyURL: URL(string: "http://127.0.0.1:58432")!)
        }

        XCTAssertLessThan(elapsed, .milliseconds(500))
    }

    func testWarmupProcessNormalCompletionUsesCapturedTerminationStatus() async throws {
        let process = WarmupProcessSpy(behavior: .completes, status: 0)
        let runner = ProcessWarmupRunner(
            binary: "/ignored-for-spy",
            timeout: .seconds(1),
            processFactory: { process }
        )

        try await runner.run(alias: "complete-spy", proxyURL: URL(string: "http://127.0.0.1:58432")!)

        XCTAssertEqual(process.terminationStatusReadCount, 1)
        XCTAssertEqual(process.terminateCallCount, 0)
    }

    func testWarmupProcessTimeoutDoesNotTouchProcessAfterTerminationWait() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("warmup-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("sleep.sh")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        do {
            try await ProcessWarmupRunner(binary: script.path, timeoutSeconds: 1)
                .run(alias: "timeout", proxyURL: URL(string: "http://127.0.0.1:58432")!)
            XCTFail("Expected warm-up timeout")
        } catch let error as WarmupCommandError {
            guard case .timedOut = error else {
                return XCTFail("Expected warm-up timeout, got \(error)")
            }
        }
    }

    func testWarmupProcessCancellationTerminatesIdempotently() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("warmup-cancellation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("sleep.sh")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let task = Task {
            try await ProcessWarmupRunner(binary: script.path, timeoutSeconds: 30)
                .run(alias: "cancel", proxyURL: URL(string: "http://127.0.0.1:58432")!)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation remains distinguishable from command failure.
        }
    }

    func testWarmupProcessCapturesStatusOnlyFromTerminationHandlerOnTimeout() async throws {
        let process = WarmupProcessSpy(behavior: .blocks, status: 17)
        let runner = ProcessWarmupRunner(
            binary: "/ignored-for-spy",
            timeout: .milliseconds(20),
            processFactory: { process }
        )

        do {
            try await runner.run(alias: "timeout-spy", proxyURL: URL(string: "http://127.0.0.1:58432")!)
            XCTFail("Expected warm-up timeout")
        } catch let error as WarmupCommandError {
            guard case .timedOut = error else {
                return XCTFail("Expected warm-up timeout, got \(error)")
            }
        }

        XCTAssertEqual(process.terminationStatusReadCount, 1)
        XCTAssertEqual(process.terminateCallCount, 1)
    }

    func testWarmupProcessCancellationDoesNotReadStatusFromCancelledWaiter() async throws {
        let process = WarmupProcessSpy(behavior: .blocks, status: 23)
        let runner = ProcessWarmupRunner(
            binary: "/ignored-for-spy",
            timeout: .seconds(5),
            processFactory: { process }
        )
        let task = Task {
            try await runner.run(alias: "cancel-spy", proxyURL: URL(string: "http://127.0.0.1:58432")!)
        }

        while !process.hasStarted() {
            try await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation remains distinguishable from command failure.
        }

        XCTAssertEqual(process.terminationStatusReadCount, 1)
        XCTAssertEqual(process.terminateCallCount, 1)
    }
}

private final class WarmupProcessSpy: Process, @unchecked Sendable {
    enum Behavior {
        case blocks
        case completes
    }

    private let lock = NSLock()
    private let behavior: Behavior
    private let status: Int32
    private var runningState = false
    private var started = false
    private var terminationStatusReads = 0
    private var terminateCalls = 0
    private var configuredTerminationHandler: (@Sendable (Process) -> Void)?

    init(behavior: Behavior, status: Int32) {
        self.behavior = behavior
        self.status = status
    }

    // Process' concrete implementation rejects configuration when subclassed; the
    // spy only models lifecycle and termination, so swallow runner configuration.
    override var executableURL: URL? {
        get { nil }
        set {}
    }

    override var arguments: [String]? {
        get { nil }
        set {}
    }

    override var currentDirectoryURL: URL? {
        get { nil }
        set {}
    }

    override var standardOutput: Any? {
        get { nil }
        set {}
    }

    override var standardError: Any? {
        get { nil }
        set {}
    }

    override var environment: [String: String]? {
        get { nil }
        set {}
    }

    override var terminationHandler: (@Sendable (Process) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return configuredTerminationHandler
        }
        set {
            lock.lock()
            configuredTerminationHandler = newValue
            lock.unlock()
        }
    }

    override var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningState
    }

    override var terminationStatus: Int32 {
        lock.lock()
        terminationStatusReads += 1
        lock.unlock()
        return status
    }

    override func run() throws {
        lock.lock()
        started = true
        runningState = true
        let completes: Bool
        switch behavior {
        case .blocks:
            completes = false
        case .completes:
            completes = true
        }
        if completes {
            runningState = false
        }
        lock.unlock()
        let handler = completes ? terminationHandler : nil
        handler?(self)
    }

    override func terminate() {
        lock.lock()
        terminateCalls += 1
        let shouldNotify = runningState
        runningState = false
        let handler = shouldNotify ? configuredTerminationHandler : nil
        lock.unlock()
        handler?(self)
    }

    func hasStarted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    var terminationStatusReadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return terminationStatusReads
    }

    var terminateCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return terminateCalls
    }
}

final class WarmupEngineTests: XCTestCase {
    func testTargetedProxyWarmupOptInDoesNotAffectInteractiveRouting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))

        let paused = Account(alias: "paused", accountID: "paused-id", accessToken: "fixture-paused", routingEnabled: false)
        let archived = Account(alias: "archived", accessToken: paused.accessToken, routingEnabled: false, archivedAt: Date())
        let capped = Account(
            alias: "capped", accessToken: paused.accessToken,
            usage: [UsageWindow(label: "5h", usedPercent: 100, windowSeconds: 18_000, resetAt: nil)],
            routingEnabled: false, usageLimitSettings: AccountUsageLimitSettings(enabled: true)
        )
        XCTAssertTrue(capped.isUsageLimitReached)
        let emptyToken = Account(alias: "empty-token", accessToken: "", routingEnabled: false)
        let expiredClaims = Data(#"{"exp":1}"#.utf8).base64EncodedString()
        let expiredToken = Account(alias: "expired-token", accessToken: "e30.\(expiredClaims).sig", routingEnabled: false)
        XCTAssertTrue(expiredToken.isAccessTokenExpired())
        let accountsByAlias = Dictionary(uniqueKeysWithValues: [paused, archived, capped, emptyToken, expiredToken].map {
            ($0.alias, $0)
        })

        let (baseURL, upstreamRequests) = try await startWarmupProxy(in: root, settingsStore: settingsStore) {
            accountsByAlias[$0]
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let warmup = warmupRequest(at: baseURL, alias: paused.alias)
        var interactive = warmup
        interactive.setValue(nil, forHTTPHeaderField: ProxyRequestMode.warmupHeader)
        interactive.setValue(nil, forHTTPHeaderField: "Authorization")

        func assertWarmupRejected(_ request: URLRequest, _ scenario: String) async throws {
            let (_, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503, scenario)
            XCTAssertEqual(upstreamRequests.hits, 0, scenario)
        }

        try await assertWarmupRejected(warmup, "Paused account with opt-in disabled")

        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        for (field, value) in [("id/alias", paused.id), ("accountID", paused.accountID)] {
            _ = try await settingsStore.updatePersisting { $0.warmupExcludedAccounts = [value] }
            try await assertWarmupRejected(warmup, "Paused account excluded by \(field)")
        }
        _ = try await settingsStore.updatePersisting { $0.warmupExcludedAccounts = [] }

        for account in [archived, capped, emptyToken, expiredToken] {
            var rejected = warmup
            rejected.setValue(account.alias, forHTTPHeaderField: ProxyRequestMode.warmupHeader)
            try await assertWarmupRejected(rejected, account.alias)
        }

        var invalidAuthorization = warmup
        invalidAuthorization.setValue("Bearer wrong-loopback-token", forHTTPHeaderField: "Authorization")
        try await assertWarmupRejected(invalidAuthorization, "Invalid loopback authorization")

        var alternatePath = warmup
        alternatePath.url = baseURL.appendingPathComponent("v1/responses")
        try await assertWarmupRejected(alternatePath, "Alternate responses path")

        let (_, blockedInteractive) = try await session.data(for: interactive)
        XCTAssertEqual((blockedInteractive as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)

        let (_, forwardedWarmup) = try await session.data(for: warmup)
        XCTAssertEqual((forwardedWarmup as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(upstreamRequests.hits, 1)

        _ = try await settingsStore.updatePersisting { $0.routeCodexAutomatically = true }
        let (_, gatewayInteractive) = try await session.data(for: interactive)
        XCTAssertEqual((gatewayInteractive as? HTTPURLResponse)?.statusCode, 202)
        XCTAssertEqual(upstreamRequests.hits, 2)
    }

    func testGatewayRosterWarmupRejectsStoredArchiveAndUsageCap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }

        let archivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let cap = AccountUsageLimitSettings(enabled: true, fiveHourPercent: 50)
        let storedUsage = [UsageWindow(label: "5h", usedPercent: 50, windowSeconds: 18_000, resetAt: nil)]
        let archived = Account(
            alias: "archived-legacy", accountID: "workspace-archived", routingEnabled: false,
            archivedAt: archivedAt
        )
        let capped = Account(
            alias: "capped", accountID: "workspace-capped", usage: storedUsage,
            routingEnabled: false, usageLimitSettings: cap
        )
        await store.upsert(archived)
        await store.upsert(capped)
        try writeGatewayTestCredential(in: root, name: "archived", accountID: archived.accountID, disabled: true)
        try writeGatewayTestCredential(in: root, name: "capped", accountID: capped.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let accounts = await roster.all()
        let archivedProjection = try XCTUnwrap(accounts.first { $0.accountID == archived.accountID })
        let cappedProjection = try XCTUnwrap(accounts.first { $0.accountID == capped.accountID })
        XCTAssertEqual(archivedProjection.alias, "archived")
        XCTAssertEqual(archivedProjection.archivedAt, archivedAt)
        XCTAssertEqual(cappedProjection.usageLimitSettings, cap)
        XCTAssertTrue(cappedProjection.usage.isEmpty)
        XCTAssertTrue(cappedProjection.isUsageLimitReached)

        let (baseURL, upstreamRequests) = try await startWarmupProxy(in: root, settingsStore: settingsStore) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for account in [archivedProjection, cappedProjection] {
            XCTAssertFalse(account.routingEnabled)
            let lookup = await roster.account(account.alias)
            let resolved = try XCTUnwrap(lookup)
            XCTAssertEqual(resolved.archivedAt, account.archivedAt)
            XCTAssertEqual(resolved.usageLimitSettings, account.usageLimitSettings)
            XCTAssertEqual(resolved.isUsageLimitReached, account.isUsageLimitReached)
            let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: account.alias))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503, account.alias)
            XCTAssertEqual(upstreamRequests.hits, 0, account.alias)
        }

        let liveUsage = [UsageWindow(label: "5h", usedPercent: 49, windowSeconds: 18_000, resetAt: nil)]
        let refreshed = await roster.refreshUsage(using: GatewayWarmupUsage(windows: liveUsage))
        XCTAssertEqual(refreshed.first { $0.accountID == archived.accountID }?.archivedAt, archivedAt)
        let refreshedCap = try XCTUnwrap(refreshed.first { $0.accountID == capped.accountID })
        XCTAssertEqual(refreshedCap.usageLimitSettings, cap)
        XCTAssertEqual(refreshedCap.usage, liveUsage)
        XCTAssertFalse(refreshedCap.isUsageLimitReached)
    }

    func testGatewayWarmupRejectsWeeklyCapAfterPartialUsageRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let weekly = UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800,
                                 resetAt: now.addingTimeInterval(3_600))
        let expiredFiveHour = UsageWindow(label: "5h", usedPercent: 100, windowSeconds: 18_000,
                                           resetAt: now.addingTimeInterval(-3_600))
        let capped = Account(
            alias: "capped", accountID: "workspace-weekly-cap", usage: [expiredFiveHour, weekly],
            routingEnabled: false, usageLimitSettings: AccountUsageLimitSettings(enabled: true, weeklyPercent: 75)
        )
        await store.upsert(capped)
        try writeGatewayTestCredential(in: root, name: "capped", accountID: capped.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)

        let initialRoster = await roster.all()
        let initial = try XCTUnwrap(initialRoster.first)
        XCTAssertTrue(initial.usage.isEmpty)
        XCTAssertEqual(initial.usageLimitReachedWindows, [.weekly])

        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (initial.accessToken, capped.accountID)
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = warmupRequest(at: baseURL, alias: initial.alias)
        let (_, beforeRefresh) = try await session.data(for: request)
        XCTAssertEqual((beforeRefresh as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)

        let fiveHour = UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)
        let refreshed = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [fiveHour]))
        let refreshedAccount = try XCTUnwrap(refreshed.first)
        XCTAssertEqual(refreshedAccount.usage, [fiveHour])
        XCTAssertTrue(refreshedAccount.isUsageLimitReached)

        let projectedRoster = await roster.all()
        let projected = try XCTUnwrap(projectedRoster.first)
        XCTAssertEqual(projected.usage, [fiveHour])
        XCTAssertTrue(projected.isUsageLimitReached)

        let (_, afterRefresh) = try await session.data(for: request)
        XCTAssertEqual((afterRefresh as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)
    }

    func testGatewayWarmupRetainsGatewayWeeklyCapAcrossSuccessivePolls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        let stored = Account(
            alias: "capped", accountID: "workspace-gateway-weekly-cap", routingEnabled: false,
            usageLimitSettings: AccountUsageLimitSettings(enabled: true, weeklyPercent: 75)
        )
        await store.upsert(stored)
        try writeGatewayTestCredential(in: root, name: "capped", accountID: stored.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)

        let fiveHour = UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)
        let weekly = UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800,
                                 resetAt: Date().addingTimeInterval(3_600))
        let full = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [fiveHour, weekly]))
        let fullAccount = try XCTUnwrap(full.first)
        XCTAssertEqual(fullAccount.usage, [fiveHour, weekly])
        XCTAssertTrue(fullAccount.isUsageLimitReached)

        let partial = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [fiveHour]))
        let currentRoster = await roster.all()
        let warmupLookup = await roster.account(fullAccount.alias)
        for account in [partial.first, currentRoster.first, warmupLookup] {
            let projected = try XCTUnwrap(account)
            XCTAssertEqual(projected.usage, [fiveHour])
            XCTAssertEqual(projected.usageLimitReachedWindows, [.weekly])
        }

        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (fullAccount.accessToken, stored.accountID)
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: fullAccount.alias))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)

        let belowCap = UsageWindow(label: "Weekly", usedPercent: 20, windowSeconds: 604_800, resetAt: weekly.resetAt)
        let cleared = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [belowCap]))
        XCTAssertFalse(try XCTUnwrap(cleared.first).isUsageLimitReached)
        let partialAfterClear = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [fiveHour]))
        XCTAssertFalse(try XCTUnwrap(partialAfterClear.first).isUsageLimitReached)
    }

    func testGatewayWarmupRetainsNewerWeeklyCapWhenOlderQuotaFetchCompletesLast() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        let stored = Account(
            alias: "capped", accountID: "workspace-overlapping-quota", routingEnabled: false,
            usageLimitSettings: AccountUsageLimitSettings(enabled: true, weeklyPercent: 75)
        )
        await store.upsert(stored)
        try writeGatewayTestCredential(in: root, name: stored.alias, accountID: stored.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)

        let fiveHour = UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)
        let resetAt = Date().addingTimeInterval(3_600)
        let belowCap = UsageWindow(label: "Weekly", usedPercent: 20, windowSeconds: 604_800, resetAt: resetAt)
        let capped = UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800, resetAt: resetAt)
        let currentUsage = [fiveHour, capped]
        let gate = WarmupLookupGate()
        let olderUsage = GatedGatewayWarmupUsage(windows: [fiveHour, belowCap], gate: gate)
        let older = Task { await roster.refreshUsage(using: olderUsage) }
        addTeardownBlock {
            await gate.release()
            _ = await older.value
        }

        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.isWaiting), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.isWaiting else { return XCTFail("Older quota fetch did not reach the gate") }

        let newer = await roster.refreshUsage(using: GatewayWarmupUsage(windows: currentUsage))
        await gate.release()
        let olderResult = await older.value
        let currentRoster = await roster.all()
        for account in [newer.first, olderResult.first, currentRoster.first] {
            let projected = try XCTUnwrap(account)
            XCTAssertEqual(projected.usage, currentUsage)
            XCTAssertEqual(projected.usageLimitReachedWindows, [.weekly])
        }

        let target = try XCTUnwrap(newer.first)
        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (target.accessToken, stored.accountID)
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: target.alias))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)
    }

    func testGatewayWarmupRetainsWeeklyCapFromOlderFetchWhenNewerPollOmitsWeekly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }

        let fiveHour = UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)
        let resetAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 3_600)
        let belowCap = UsageWindow(label: "Weekly", usedPercent: 20, windowSeconds: 604_800, resetAt: resetAt)
        let capped = UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800, resetAt: resetAt)
        let stored = Account(
            alias: "capped", accountID: "workspace-out-of-order-partial-quota", usage: [belowCap],
            routingEnabled: false, usageLimitSettings: AccountUsageLimitSettings(enabled: true, weeklyPercent: 75)
        )
        await store.upsert(stored)
        try writeGatewayTestCredential(in: root, name: stored.alias, accountID: stored.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)

        let gate = WarmupLookupGate()
        let olderUsage = GatedGatewayWarmupUsage(windows: [fiveHour, capped], gate: gate)
        let older = Task { await roster.refreshUsage(using: olderUsage) }
        addTeardownBlock {
            await gate.release()
            _ = await older.value
        }

        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.isWaiting), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.isWaiting else { return XCTFail("Older quota fetch did not reach the gate") }

        let newer = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [fiveHour]))
        let newerAccount = try XCTUnwrap(newer.first)
        XCTAssertEqual(newerAccount.usage, [fiveHour])
        XCTAssertEqual(newerAccount.retainedCapUsage, [fiveHour, belowCap])
        XCTAssertFalse(newerAccount.isUsageLimitReached)

        await gate.release()
        let olderResult = await older.value
        let current = await roster.account(newerAccount.alias)
        let target = try XCTUnwrap(current)
        for account in [try XCTUnwrap(olderResult.first), target] {
            XCTAssertEqual(account.usage, [fiveHour])
            XCTAssertTrue(account.isUsageLimitReached)
        }

        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (target.accessToken, stored.accountID)
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: target.alias))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)
    }

    func testGatewayWarmupRetainsNewerWeeklyCapAfterQuotaResetReconciliation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        let stored = Account(
            alias: "capped", accountID: "workspace-reset-reconciliation", routingEnabled: false,
            usageLimitSettings: AccountUsageLimitSettings(enabled: true, weeklyPercent: 75)
        )
        await store.upsert(stored)
        try writeGatewayTestCredential(in: root, name: stored.alias, accountID: stored.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let initialRoster = await roster.all()
        let target = try XCTUnwrap(initialRoster.first)

        let now = Date()
        let resetAt = now.addingTimeInterval(3_600)
        let belowCap = UsageWindow(label: "Weekly", usedPercent: 20, windowSeconds: 604_800, resetAt: resetAt)
        let capped = UsageWindow(label: "Weekly", usedPercent: 75, windowSeconds: 604_800, resetAt: resetAt)
        let pendingURL = root.appendingPathComponent("pending/reset.json")
        let credit = ResetCredit(id: "weekly", resetType: "weekly", status: "available", grantedAt: now, expiresAt: resetAt)
        let resetService = CoordinatorQuotaService(
            snapshots: [
                ResetCreditSnapshot(availableCount: 1, credits: [credit], fetchedAt: now),
                ResetCreditSnapshot(availableCount: 0, credits: [], fetchedAt: now),
            ],
            consumeErrors: [QuotaResetClientError.transport(.timeout)], creditErrors: [],
            consumeDelayNanoseconds: 0, blockConsume: false, pendingURL: pendingURL
        )
        let gate = WarmupLookupGate()
        let coordinator = QuotaResetCoordinator(
            accountStore: store, settings: { await settingsStore.get() }, resetService: resetService,
            usageService: GatedGatewayWarmupUsage(windows: [belowCap], gate: gate),
            pendingRecordURL: pendingURL, clock: { now }, gatewayAccounts: roster
        )
        let reconciliation = Task { await coordinator.reset(alias: target.alias, trigger: .manual) }
        addTeardownBlock {
            await gate.release()
            _ = await reconciliation.value
        }

        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.isWaiting), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.isWaiting else { return XCTFail("Quota reset reconciliation did not reach the usage fetch") }

        let newer = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [capped]))
        XCTAssertEqual(newer.first?.usageLimitReachedWindows, [.weekly])
        await gate.release()
        let outcome = await reconciliation.value
        XCTAssertEqual(outcome, .alreadyRedeemed)
        let current = await roster.account(target.alias)
        XCTAssertEqual(current?.usage, [capped])
        XCTAssertEqual(current?.usageLimitReachedWindows, [.weekly])

        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (target.accessToken, stored.accountID)
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: target.alias))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)
    }

    func testGatewayWarmupWeeklyOnlyPollDoesNotObserveStoredFiveHourUsage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let fiveHour = UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000,
                                   resetAt: now.addingTimeInterval(3_600))
        let weekly = UsageWindow(label: "Weekly", usedPercent: 10, windowSeconds: 604_800,
                                 resetAt: now.addingTimeInterval(604_800))
        let stored = Account(
            alias: "paused", accountID: "workspace-weekly-only", usage: [fiveHour],
            routingEnabled: false, usageLimitSettings: AccountUsageLimitSettings(enabled: true)
        )
        await store.upsert(stored)
        try writeGatewayTestCredential(in: root, name: "paused", accountID: stored.accountID, disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)

        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let service = QuotaWarmupService(runner: FakeWarmupRunner(), ledger: ledger)
        await ledger.setRecord(WarmupRecord(
            succeededAt: now, primaryResetAt: nil, secondaryResetAt: nil, outcome: .pending, attemptedAt: now
        ), for: stored.alias)

        for offset in [0.0, 1.0] {
            let refreshed = await roster.refreshUsage(using: GatewayWarmupUsage(windows: [weekly]))
            let account = try XCTUnwrap(refreshed.first)
            XCTAssertEqual(account.id, stored.alias)
            XCTAssertEqual(account.usage, [weekly])
            XCTAssertFalse(QuotaWarmupService.usageAllowsWarmup(account))
            await service.observeUsage(for: account, now: now.addingTimeInterval(offset))
            let record = await ledger.record(for: account.id)
            let updated = try XCTUnwrap(record)
            XCTAssertEqual(updated.outcome, .pending)
            XCTAssertNil(updated.observedPrimaryResetAt)
            XCTAssertEqual(updated.stableObservationCount, 0)
            XCTAssertEqual(updated.primaryResetAt, weekly.resetAt)
        }
    }

    func testGatewayWarmupAllowsPausedWorkspaceSharingAnArchivedAccountOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }

        let archived = Account(
            alias: "archived", accountID: "ws-a", credentialAccountID: "owner-shared",
            usage: [UsageWindow(label: "Weekly", usedPercent: 100, windowSeconds: 604_800, resetAt: nil)],
            routingEnabled: false, archivedAt: Date(), usageLimitSettings: AccountUsageLimitSettings(enabled: true)
        )
        await store.upsert(archived)
        try writeGatewayTestCredential(in: root, name: "paused", accountID: "ws-b",
                                       credentialOwner: "owner-shared", disabled: true)
        let roster = GatewayCodexAccounts(supportDirectory: root, legacyStore: store)
        let accounts = await roster.all()
        let projected = try XCTUnwrap(accounts.first { $0.accountID == "ws-b" })
        XCTAssertEqual(projected.credentialAccountID, "owner-shared")
        XCTAssertFalse(projected.routingEnabled)
        XCTAssertNil(projected.archivedAt)
        XCTAssertEqual(projected.usageLimitSettings, .disabled)
        XCTAssertTrue(projected.usage.isEmpty)
        XCTAssertFalse(projected.isUsageLimitReached)
        let settings = await settingsStore.get()
        XCTAssertTrue(AppEngine.quotaWarmupEligible(projected, settings: settings))

        let (baseURL, upstreamRequests) = try await startWarmupProxy(
            in: root, settingsStore: settingsStore, warmupTarget: (projected.accessToken, "ws-b")
        ) {
            await roster.account($0)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: warmupRequest(at: baseURL, alias: projected.alias))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(upstreamRequests.hits, 1)
    }

    func testGatewayWarmupRejectsExclusionSavedWhileLookupIsPending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        let paused = Account(alias: "paused", accountID: "paused-id", accessToken: "fixture-paused", routingEnabled: false)
        let gate = WarmupLookupGate()
        let (baseURL, upstreamRequests) = try await startWarmupProxy(in: root, settingsStore: settingsStore) { alias in
            guard alias == paused.alias else { return nil }
            await gate.wait()
            return paused
        }
        addTeardownBlock { await gate.release() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = warmupRequest(at: baseURL, alias: paused.alias)
        let pending = Task { try await session.data(for: request) }
        defer { pending.cancel() }

        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.isWaiting), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.isWaiting else {
            return XCTFail("Warm-up request did not reach account lookup")
        }
        _ = try await settingsStore.updatePersisting { $0.warmupExcludedAccounts = [paused.alias] }
        await gate.release()
        let (_, response) = try await pending.value
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(upstreamRequests.hits, 0)
    }

    private func startWarmupProxy(
        in root: URL,
        settingsStore: SettingsStore,
        warmupTarget: (token: String, accountID: String) = ("fixture-paused", "paused-id"),
        lookup: @escaping @Sendable (String) async -> Account?
    ) async throws -> (URL, WarmupProxyTestUpstream.RequestCounter) {
        let upstreamRequests = WarmupProxyTestUpstream.RequestCounter()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock { try await group.shutdownGracefully() }
        let upstream = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(
                        WarmupProxyTestUpstream(requests: upstreamRequests, warmupTarget: warmupTarget)
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        addTeardownBlock { try await upstream.close() }
        let upstreamPort = try XCTUnwrap(upstream.localAddress?.port)

        var config = ProxyServer.Config()
        config.upstream = URL(string: "http://127.0.0.1:\(upstreamPort)")!
        config.gatewayRoute = { .gateway(.init(port: upstreamPort, clientAPIKey: "fixture-gateway")) }
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "invalid"),
            codexSlugs: CodexCatalogSlugCache(loader: { ["synthetic-native"] })
        )
        let diagnostics = DiagnosticsLog(url: root.appendingPathComponent("diagnostics.jsonl"))
        let proxy = ProxyServer(
            config: config,
            settingsProvider: { await settingsStore.get() },
            routingEnabledProvider: { await settingsStore.get().routeCodexAutomatically },
            diagnosticsLog: diagnostics,
            routingLog: RoutingDecisionLog(url: root.appendingPathComponent("routing.jsonl"), diagnosticsLog: diagnostics),
            gatewayWarmupAccount: lookup
        )
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let proxyURL = await proxy.proxyURL()
        return (try XCTUnwrap(proxyURL), upstreamRequests)
    }

    private func warmupRequest(at baseURL: URL, alias: String) -> URLRequest {
        let url = baseURL.appendingPathComponent("backend-api/codex/responses")
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"synthetic-native","input":"test"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(alias, forHTTPHeaderField: ProxyRequestMode.warmupHeader)
        request.setValue("Bearer local-loopback-only", forHTTPHeaderField: "Authorization")
        return request
    }

    func testManualAndAutomaticWarmupRequireOptInForDisabledGatewayAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        let settingsStore = SettingsStore(url: root.appendingPathComponent("settings.json"))
        try writeGatewayTestCredential(in: root, name: "paused", accountID: "ws-opaque-paused", disabled: true)
        try writeGatewayTestCredential(in: root, name: "enabled", accountID: "ws-opaque-enabled")
        let runner = FakeWarmupRunner()
        let ledger = WarmupLedgerStore(url: root.appendingPathComponent("warmup.json"))
        let usage = ScriptedUsageFetcher(windowsByAccountID: [
            "ws-opaque-paused": [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)],
            "ws-opaque-enabled": [UsageWindow(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)],
        ])
        let engine = AppEngine(
            store: store, settingsStore: settingsStore,
            usage: usage, warmupService: QuotaWarmupService(
                runner: runner, ledger: ledger, lockURL: root.appendingPathComponent("warmup.lock"), networkCheck: { true }
            ),
            supportDir: root, networkCheck: { true }
        )

        let proxyURL = URL(string: "http://127.0.0.1:58432")!
        let summary = await engine.warmAllAccountsNow(proxyURL: proxyURL)
        let calls = await runner.calls()
        let snapshot = await engine.snapshot()
        let persisted = await ledger.lastSummary()

        XCTAssertEqual(calls, ["enabled"])
        XCTAssertEqual(summary.attempted, ["enabled"])
        XCTAssertEqual(summary.skipped["paused"], "routing disabled")
        XCTAssertTrue(summary.warmed.isEmpty, "A successful command alone does not verify warm-up")
        XCTAssertEqual(snapshot.warmupSummary, summary)
        XCTAssertEqual(persisted, summary)
        XCTAssertFalse(snapshot.warmupInProgress)

        _ = try await settingsStore.updatePersisting { $0.automaticallyWarmAccounts = true }
        let defaultAutomatic = await engine.automaticWarmupTick(proxyURL: proxyURL)
        XCTAssertNil(defaultAutomatic)

        _ = try await settingsStore.updatePersisting { $0.warmDisabledRoutingAccounts = true }
        let optedInAutomatic = await engine.automaticWarmupTick(proxyURL: proxyURL)
        XCTAssertEqual(optedInAutomatic?.attempted, ["paused"])
        let optedInManual = await engine.warmAllAccountsNow(proxyURL: proxyURL)
        XCTAssertEqual(Set(optedInManual.attempted), ["enabled", "paused"])
        XCTAssertNil(optedInManual.skipped["paused"])
    }

    func testWarmupOptInPreservesExclusionsArchiveAndUsageCap() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let paused = Account(alias: "paused", accountID: "paused-id", accessToken: "fixture", routingEnabled: false)
        var archived = paused
        archived.archivedAt = now
        var capped = paused
        capped.usageLimitSettings = AccountUsageLimitSettings(enabled: true, fiveHourPercent: 50)
        capped.usage = [UsageWindow(label: "5h", usedPercent: 50, windowSeconds: 18_000, resetAt: nil)]
        var settings = Settings.default
        settings.warmDisabledRoutingAccounts = true

        XCTAssertTrue(capped.isUsageLimitReached)
        for account in [archived, capped] {
            XCTAssertFalse(AppEngine.quotaWarmupEligible(account, settings: settings))
            XCTAssertFalse(AppEngine.autoWarmupEligible(account, settings: settings))
        }
        XCTAssertEqual(AppEngine.warmupSkipReason(archived, settings: settings, now: now), "archived")
        XCTAssertEqual(AppEngine.warmupSkipReason(capped, settings: settings, now: now), "account usage cap reached")

        for reference in [paused.alias, paused.accountID] {
            settings.warmupExcludedAccounts = [reference]
            XCTAssertFalse(AppEngine.quotaWarmupEligible(paused, settings: settings))
            XCTAssertFalse(AppEngine.autoWarmupEligible(paused, settings: settings))
            XCTAssertEqual(AppEngine.warmupSkipReason(paused, settings: settings, now: now), "warm-up excluded")
        }
    }

    func testAutomaticWarmupPreferencePersistsIndependently() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = SettingsStore(url: root.appendingPathComponent("settings.json"))
        let engine = AppEngine(store: AccountStore(url: root.appendingPathComponent("accounts.json")),
                               settingsStore: settings, supportDir: root)

        await engine.setAutomaticWarmup(true)
        let enabled = await settings.get()
        await engine.setAutomaticWarmup(false)
        let disabled = await settings.get()

        XCTAssertTrue(enabled.automaticallyWarmAccounts)
        XCTAssertFalse(disabled.automaticallyWarmAccounts)
    }

    func testOverlappingGatewayWarmupDoesNotClearActiveProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeGatewayTestCredential(in: root, name: "fixture", accountID: "fixture-id")
        let runner = BlockingWarmupRunner()
        let warmup = QuotaWarmupService(
            runner: runner, ledger: WarmupLedgerStore(url: root.appendingPathComponent("warmup.json")),
            lockURL: root.appendingPathComponent("warmup.lock")
        )
        let engine = AppEngine(
            store: AccountStore(url: root.appendingPathComponent("accounts.json")),
            settingsStore: SettingsStore(url: root.appendingPathComponent("settings.json")),
            usage: GatewayWarmupUsage(windows: [.init(label: "5h", usedPercent: 0, windowSeconds: 18_000, resetAt: nil)]),
            warmupService: warmup, supportDir: root, networkCheck: { true }
        )
        let proxy = URL(string: "http://127.0.0.1:58432")!

        let first = Task { await engine.warmAllAccountsNow(proxyURL: proxy) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await runner.hasStarted()), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await runner.hasStarted() else {
            first.cancel()
            await runner.finish()
            _ = await first.value
            return XCTFail("Gateway warm-up did not reach the runner")
        }

        let overlapping = await engine.warmAllAccountsNow(proxyURL: proxy)
        let duringOverlap = await engine.snapshot()
        XCTAssertEqual(overlapping.skipped["all"], "warm-up already running")
        XCTAssertTrue(duringOverlap.warmupInProgress)

        await runner.finish()
        _ = await first.value
        let afterCompletion = await engine.snapshot()
        XCTAssertFalse(afterCompletion.warmupInProgress)
    }
}

private struct GatedGatewayWarmupUsage: UsageFetching {
    let windows: [UsageWindow]
    let gate: WarmupLookupGate

    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        await gate.wait()
        return windows
    }
}

private actor WarmupLookupGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    var isWaiting: Bool { continuation != nil }

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class WarmupProxyTestUpstream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    final class RequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var hits: Int { lock.withLock { count } }

        func recordHit() {
            lock.withLock { count += 1 }
        }
    }

    private let requests: RequestCounter
    private let warmupTarget: (token: String, accountID: String)
    private var status = HTTPResponseStatus.unauthorized

    init(requests: RequestCounter, warmupTarget: (token: String, accountID: String)) {
        self.requests = requests
        self.warmupTarget = warmupTarget
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            requests.recordHit()
            switch head.headers.first(name: "Authorization") {
            case "Bearer \(warmupTarget.token)" where head.headers.first(name: "ChatGPT-Account-Id") == warmupTarget.accountID:
                status = .ok
            case "Bearer fixture-gateway" where head.headers.first(name: "ChatGPT-Account-Id") == nil:
                status = .accepted
            default:
                status = .unauthorized
            }
        case .body:
            break
        case .end:
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: HTTPHeaders([("Content-Length", "0")]))
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}

final class JWTTests: XCTestCase {
    private func makeToken(claims: [String: Any]) -> String {
        let header = Data("{}".utf8).base64EncodedString()
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        let b64 = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(header).\(b64).sig"
    }

    func testExpiryHandlesStringClaim() {
        let future = Date().addingTimeInterval(3600)
        let token = makeToken(claims: ["exp": String(Int(future.timeIntervalSince1970))])
        XCTAssertNotNil(JWT.expiry(token))
        XCTAssertFalse(JWT.isStale(token))
    }

    func testExpiryHandlesNumericClaim() {
        let past = Date().addingTimeInterval(-10)
        let token = makeToken(claims: ["exp": Int(past.timeIntervalSince1970)])
        XCTAssertTrue(JWT.isStale(token))
    }

    func testIdentityFromProfileClaim() {
        let token = makeToken(claims: [
            "https://api.openai.com/profile": ["email": "user@example.com"],
            "https://api.openai.com/auth": ["chatgpt_account_id": "acc-123", "chatgpt_plan_type": "plus"],
        ])
        let id = JWT.identity(fromAccessToken: token)
        XCTAssertEqual(id.email, "user@example.com")
        XCTAssertEqual(id.accountID, "acc-123")
        XCTAssertEqual(id.planType, "plus")
    }

    func testMissingExpIsStale() {
        XCTAssertTrue(JWT.isStale("not.a.jwt"))
        XCTAssertTrue(JWT.isStale(""))
    }
}

final class UsageParseTests: XCTestCase {
    func testParsePrimarySecondary() {
        let json = """
        {"rate_limit":{"primary_window":{"used_percent":31,"limit_window_seconds":18000,"reset_at":1783000000},
        "secondary_window":{"used_percent":91,"limit_window_seconds":604800,"reset_at":1784000000}}}
        """
        let windows = UsageClient.parse(Data(json.utf8))
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].label, "5h")
        XCTAssertEqual(windows[0].usedPercent, 31)
        XCTAssertEqual(windows[1].label, "Weekly")
        XCTAssertEqual(windows[1].usedPercent, 91)
        XCTAssertNotNil(windows[0].resetAt)
    }

    func testParseEmpty() {
        XCTAssertTrue(UsageClient.parse(Data("{}".utf8)).isEmpty)
    }

    func testFetchRejectsMalformedHTTP200Payloads() async {
        for body in ["{}", #"{"rate_limit":{}}"#, #"{"rate_limit":{"primary_window":null,"secondary_window":null}}"#] {
            QuotaResetURLProtocol.respond(status: 200, body: body)
            let client = UsageClient(
                session: QuotaResetURLProtocol.session(),
                url: QuotaResetClient.defaultCreditsEndpoint
            )

            do {
                _ = try await client.fetch(accessToken: "token", accountID: "account")
                XCTFail("Expected malformed response for HTTP 200 payload")
            } catch let error as UsageClient.UsageError {
                if case .malformed = error {
                    // Expected.
                } else {
                    XCTFail("Expected malformed response, got \(error)")
                }
            } catch {
                XCTFail("Unexpected error: \(type(of: error))")
            }
        }
    }

    func testParseWeeklyOnlyPrimarySlotWithNullSecondary() {
        // Shape observed while the 5h limit is suspended: the weekly window moves into the
        // primary slot and secondary_window is null.
        let json = """
        {"rate_limit":{"allowed":true,"limit_reached":false,
        "primary_window":{"used_percent":3,"limit_window_seconds":604800,"reset_after_seconds":599100,"reset_at":1784495815},
        "secondary_window":null}}
        """
        let windows = UsageClient.parse(Data(json.utf8))
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].label, "Weekly")
        XCTAssertEqual(windows[0].windowSeconds, 604_800)
        XCTAssertEqual(windows[0].usedPercent, 3)
        XCTAssertEqual(windows[0].resetAt, Date(timeIntervalSince1970: 1_784_495_815))
    }

    func testWindowLabels() {
        XCTAssertEqual(UsageWindow.label(forWindowSeconds: 18000), "5h")
        XCTAssertEqual(UsageWindow.label(forWindowSeconds: 604800), "Weekly")
        XCTAssertEqual(UsageWindow.label(forWindowSeconds: 259200), "3d")
    }
}

final class UsageClientRequestContractTests: XCTestCase {
    override func tearDown() {
        QuotaResetURLProtocol.handler = nil
        QuotaResetURLProtocol.failure = nil
        QuotaResetURLProtocol.requestCount = 0
        super.tearDown()
    }

    func testFetchBuildsFreshRequestContract() async throws {
        QuotaResetURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url, UsageClient.endpoint)
            XCTAssertEqual(request.timeoutInterval, 20)
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "account")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), UsageClient.userAgent)
            return (200, Data(#"{"rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1783000000}}}"#.utf8))
        }

        let client = UsageClient(session: QuotaResetURLProtocol.session(), url: UsageClient.endpoint)
        let windows = try await client.fetch(accessToken: "token", accountID: "account")

        XCTAssertEqual(windows.map(\.usedPercent), [12])
    }

    func testOwnedSessionUsesEphemeralNoCacheStorage() {
        let configuration = UsageClient().configurationForTesting

        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCredentialStorage)
    }

    func testOwnedSessionRejectsRedirectsBeforeCredentialsCanBeForwarded() throws {
        let delegate = UsageRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: UsageClient.endpoint)
        defer {
            task.cancel()
            session.invalidateAndCancel()
        }
        let redirectResponse = try XCTUnwrap(HTTPURLResponse(
            url: UsageClient.endpoint,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "/redirected"]
        ))
        let redirectTargets = [
            "https://chatgpt.com/backend-api/wham/usage?redirected=true",
            "https://example.test/usage",
            "http://chatgpt.com/backend-api/wham/usage",
        ]

        for target in redirectTargets {
            var request = URLRequest(url: try XCTUnwrap(URL(string: target)))
            request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            var completionInvocationCount = 0
            var completionRequest: URLRequest?
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: request,
                completionHandler: {
                    completionInvocationCount += 1
                    completionRequest = $0
                }
            )
            XCTAssertEqual(completionInvocationCount, 1, "Redirect completion must be invoked exactly once for \(target)")
            XCTAssertNil(completionRequest, "Redirect must be rejected before a credential-bearing follow-up to \(target)")
        }
    }

    func testDefaultClientInvalidatesSessionAndReleasesOwnerWhenClientLeavesScope() {
        let sessionInvalidated = expectation(description: "owned URLSession invalidated")
        let sessionOwnerReleased = expectation(description: "owned URLSession owner released")

        do {
            let client = UsageClient(
                ownedSessionDidBecomeInvalid: { sessionInvalidated.fulfill() },
                ownedSessionOwnerDidDeinit: { sessionOwnerReleased.fulfill() }
            )
            withExtendedLifetime(client) {}
        }

        wait(for: [sessionInvalidated, sessionOwnerReleased], timeout: 1)
    }
}

final class RotationTests: XCTestCase {
    private func tempStore(_ accounts: [Account], strategy: RotationStrategy = .priority) async -> AccountStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cs-test-\(UUID().uuidString).json")
        let store = AccountStore(url: url, strategy: strategy)
        for a in accounts { await store.upsert(a) }
        return store
    }

    private func acct(_ alias: String, priority: Int = 0, token: String = "t", cooldown: Date? = nil, needsLogin: Bool = false) -> Account {
        var a = Account(alias: alias, accountID: alias, accessToken: token, priority: priority, needsLogin: needsLogin)
        if let cooldown { a.disabledUntil["codex"] = cooldown }
        return a
    }

    func testPriorityPicksHighest() async {
        let store = await tempStore([acct("low", priority: 1), acct("high", priority: 10)])
        // Raw construction values no longer decide order; the ranking does.
        await store.applyRanking(["high", "low"])
        let current = await store.current()
        XCTAssertEqual(current?.alias, "high")
    }

    func testRoutingDisabledAccountIsIneligibleAndCannotBeMadeActive() async {
        var paused = acct("paused", priority: 10)
        paused.routingEnabled = false
        let store = await tempStore([paused, acct("enabled", priority: 1)])

        let current = await store.current()
        let attempted = await store.setActive("paused")
        let activeAlias = await store.activeAlias()
        XCTAssertEqual(current?.alias, "enabled")
        XCTAssertNil(attempted)
        XCTAssertEqual(activeAlias, "enabled")
    }

    func testUpsertPreservesExistingRoutingPause() async {
        var paused = acct("paused")
        paused.routingEnabled = false
        let store = await tempStore([paused])

        let imported = await store.upsert(acct("paused", token: "new-token"))

        XCTAssertFalse(imported.routingEnabled)
        XCTAssertEqual(imported.accessToken, "new-token")
    }

    func testRoutingPausePersistsWithoutChangingAccountData() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cs-routing-\(UUID().uuidString).json")
        let store = AccountStore(url: url)
        let original = Account(alias: "paused", email: "a@example.com", accountID: "account", accessToken: "access", refreshToken: "refresh", idToken: "id", priority: 7, managedHomePath: "/managed")
        await store.upsert(original)
        await store.setRoutingEnabled("paused", enabled: false)

        let reloaded = await AccountStore(url: url).account("paused")
        XCTAssertEqual(reloaded?.routingEnabled, false)
        XCTAssertEqual(reloaded?.tokens, original.tokens)
        // Ranks are dense after reload; the pause (not the numeric value) is the invariant here.
        XCTAssertEqual(reloaded?.priority, 1)
        XCTAssertEqual(reloaded?.managedHomePath, "/managed")
    }

    func testLegacyAccountJSONDefaultsRoutingEnabledToTrue() throws {
        let json = #"{"alias":"legacy","email":"","accountID":"legacy","accessToken":"t","refreshToken":"","idToken":"","priority":0,"disabledUntil":{},"needsLogin":false,"usage":[]}"#.data(using: .utf8)!
        let account = try JSONDecoder.codex.decode(Account.self, from: json)
        XCTAssertTrue(account.routingEnabled)
    }

    func testRoutingPauseExcludesWarmup() {
        let paused = Account(alias: "paused", accountID: "paused", accessToken: "t", routingEnabled: false)
        XCTAssertFalse(AppEngine.quotaWarmupEligible(paused, settings: .default))
    }

    func testSkipsCooledDownAndNeedsLogin() async {
        let future = Date().addingTimeInterval(3600)
        let store = await tempStore([
            acct("a", priority: 10, cooldown: future),
            acct("b", priority: 5, needsLogin: true),
            acct("c", priority: 1),
        ])
        let current = await store.current()
        XCTAssertEqual(current?.alias, "c")
    }

    func testRotateFromDisablesAndAdvances() async {
        let store = await tempStore([acct("a", priority: 10), acct("b", priority: 5)])
        let reset = Date().addingTimeInterval(3600)
        let result = await store.rotateFrom("a", limit: "5h", resetAt: reset, fallbackCooldown: 18000)
        XCTAssertTrue(result.rotated)
        XCTAssertEqual(result.next?.alias, "b")
        let a = await store.account("a")
        XCTAssertEqual(a?.disabledUntil["5h"], reset)
    }

    func testRotateExhaustedReturnsNotRotated() async {
        let store = await tempStore([acct("solo", priority: 1)])
        let result = await store.rotateFrom("solo", limit: "5h", resetAt: nil, fallbackCooldown: 18000)
        XCTAssertFalse(result.rotated)
        XCTAssertNil(result.next)
    }

    func testRoundRobinCyclesLeastRecentlyUsed() async {
        let store = await tempStore([acct("a"), acct("b"), acct("c")], strategy: .roundRobin)
        let first = await store.current()
        let r1 = await store.rotateFrom(first!.alias, limit: "5h", resetAt: Date().addingTimeInterval(3600), fallbackCooldown: 18000)
        let r2 = await store.rotateFrom(r1.next!.alias, limit: "5h", resetAt: Date().addingTimeInterval(3600), fallbackCooldown: 18000)
        let used = Set([first!.alias, r1.next!.alias, r2.next!.alias])
        XCTAssertEqual(used.count, 3)
    }

    func testSetActiveClearsCooldown() async {
        let store = await tempStore([acct("a", priority: 1, cooldown: Date().addingTimeInterval(3600))])
        let a = await store.setActive("a")
        XCTAssertTrue(a?.disabledUntil.isEmpty ?? false)
        let active = await store.activeAlias()
        XCTAssertEqual(active, "a")
    }

    func testAdvanceRoundRobinCyclesAllAccounts() async {
        let store = await tempStore([acct("a"), acct("b"), acct("c")], strategy: .roundRobin)
        var visited: [String] = []
        let first = await store.current()
        visited.append(first!.alias)
        for _ in 0..<5 {
            let next = await store.advanceRoundRobin()
            visited.append(next!.alias)
        }
        XCTAssertEqual(Set(visited), ["a", "b", "c"])
        for i in 1..<visited.count { XCTAssertNotEqual(visited[i], visited[i - 1]) }
    }

    func testAdvanceRoundRobinSkipsCooledDown() async {
        let store = await tempStore([
            acct("a"),
            acct("b", cooldown: Date().addingTimeInterval(3600)),
            acct("c"),
        ], strategy: .roundRobin)
        _ = await store.current()
        var seen = Set<String>()
        for _ in 0..<4 { if let n = await store.advanceRoundRobin() { seen.insert(n.alias) } }
        XCTAssertFalse(seen.contains("b"))
        XCTAssertTrue(seen.isSubset(of: ["a", "c"]))
    }
}

final class AccountOwnershipTests: XCTestCase {
    func testManagedHomeDeterminesCodexBarOwnership() {
        let managed = Account(alias: "managed", accountID: "managed", accessToken: "token", managedHomePath: "/tmp/codexbar-home")
        let standalone = Account(alias: "standalone", accountID: "standalone", accessToken: "token")

        XCTAssertEqual(AccountOwnership.classify(account: managed), .codexBarManaged)
        XCTAssertEqual(AccountOwnership.classify(account: standalone), .standalone)
    }
}

final class SettingsPresentationTests: XCTestCase {
    func testRoutingPausePresentationUsesExactActionsAndRejectsMakeActive() {
        XCTAssertEqual(AccountRoutingPresentation.status(routingEnabled: false), "Routing Disabled")
        XCTAssertEqual(AccountRoutingPresentation.action(routingEnabled: false), "Enable Routing")
        XCTAssertEqual(AccountRoutingPresentation.action(routingEnabled: true), "Disable Routing")
        XCTAssertFalse(AccountRoutingPresentation.canMakeActive(routingEnabled: false))
    }

    func testAccountRowsExposeOwnershipActiveStateAndUsage() {
        let managed = Account(
            alias: "managed",
            email: "managed@example.com",
            accountID: "managed",
            accessToken: "token",
            priority: 10,
            usage: [UsageWindow(label: "5h", usedPercent: 23, windowSeconds: 18_000, resetAt: nil)],
            managedHomePath: "/tmp/codexbar-home"
        )
        let standalone = Account(alias: "standalone", accountID: "standalone", accessToken: "token", needsLogin: true)
        let snapshot = EngineSnapshot(
            accounts: [standalone, managed],
            activeAlias: "managed",
            proxyURL: URL(string: "http://127.0.0.1:58432"),
            strategy: .priority,
            routingState: .enabled
        )

        let presentation = SettingsPresentation(snapshot: snapshot)

        XCTAssertEqual(presentation.proxyAddress, "127.0.0.1:58432")
        XCTAssertEqual(presentation.accounts.map(\.alias), ["managed", "standalone"])
        XCTAssertEqual(presentation.accounts[0].ownership, .codexBarManaged)
        XCTAssertFalse(presentation.accounts[0].canRemoveStandalone)
        XCTAssertTrue(presentation.accounts[0].isActive)
        XCTAssertEqual(presentation.accounts[0].usageSummary, "5h 23%")
        XCTAssertTrue(presentation.accounts[1].needsLogin)
        XCTAssertFalse(presentation.accounts[1].canRemoveStandalone)
    }

    func testAccountRowOffersRemovalOnlyForCodexSwapOwnedStandaloneSource() {
        let support = URL(fileURLWithPath: "/private/tmp/codexswap-settings", isDirectory: true)
        let home = support
            .appendingPathComponent(CodexLoginLauncher.standaloneHomesDirectoryName, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let account = Account(
            alias: "standalone",
            accountID: "standalone",
            accessToken: "token",
            credentialSource: AccountCredentialSource(
                kind: .standaloneHome,
                path: home.appendingPathComponent("auth.json").path
            )
        )
        let snapshot = EngineSnapshot(
            accounts: [account],
            activeAlias: nil,
            proxyURL: nil,
            strategy: .priority
        )

        let presentation = SettingsPresentation(snapshot: snapshot, supportDirectory: support)

        XCTAssertTrue(presentation.accounts[0].canRemoveStandalone)
    }

    func testArchivedAccountsAreExcludedFromActiveRanking() {
        let active = Account(alias: "active", accountID: "active", accessToken: "token", priority: 5)
        let archived = Account(
            alias: "archived",
            accountID: "archived",
            accessToken: "token",
            priority: 10,
            archivedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let snapshot = EngineSnapshot(
            accounts: [archived, active],
            activeAlias: "active",
            proxyURL: nil,
            strategy: .priority,
            routingState: .enabled
        )

        let presentation = SettingsPresentation(snapshot: snapshot)

        XCTAssertEqual(presentation.accounts.map(\.alias), ["active"])
        XCTAssertEqual(presentation.accounts.map(\.rank), [1])
        XCTAssertEqual(presentation.accounts.map(\.rankCount), [1])
        XCTAssertEqual(presentation.archivedAccounts.map(\.alias), ["archived"])
        XCTAssertEqual(presentation.archivedAccounts.map(\.rank), [0])
        XCTAssertEqual(presentation.archivedAccounts.map(\.rankCount), [0])
    }

    func testResetCreditStatesExposeOnlyActionableStatusAndExpiry() {
        let account = Account(alias: "primary", accountID: "private-account-id", accessToken: "private-token")
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = EngineSnapshot(accounts: [account], activeAlias: "primary", proxyURL: nil, strategy: .priority, routingState: .enabled)

        let available = SettingsPresentation(
            snapshot: snapshot,
            resetCreditStatuses: ["primary": .available(count: 2, earliestExpiry: expiry)]
        )

        XCTAssertEqual(available.accounts[0].resetCreditStatus, .available(count: 2, earliestExpiry: expiry))
        XCTAssertFalse(String(describing: available.accounts[0].resetCreditStatus).contains("private-account-id"))
        XCTAssertFalse(String(describing: available.accounts[0].resetCreditStatus).contains("private-token"))
    }

    func testResetCreditLoadingNoCreditUnavailableAndNetworkFailureRemainDistinct() {
        let account = Account(alias: "primary", accountID: "account", accessToken: "token")
        let snapshot = EngineSnapshot(accounts: [account], activeAlias: nil, proxyURL: nil, strategy: .priority, routingState: .enabled)

        for status in [
            AccountResetCreditStatus.loading,
            .noCredit,
            .unavailable,
            .networkFailure,
        ] {
            let presentation = SettingsPresentation(snapshot: snapshot, resetCreditStatuses: ["primary": status])
            XCTAssertEqual(presentation.accounts[0].resetCreditStatus, status)
        }
    }
}

final class SettingsInformationArchitectureTests: XCTestCase {
    func testPanesAppearInApprovedOrderWithExactTitles() {
        XCTAssertEqual(
            SettingsInformationArchitecture.panes.map(\.title),
            ["General", "Accounts", "Quota & Resets", "Task Board", "Advanced"]
        )
    }

    func testAccountRowsCarryRankAndLiveUsageWindows() {
        var account = Account(alias: "a", accountID: "a", accessToken: "t", priority: 5)
        account.usage = [UsageWindow(label: "5h", usedPercent: 40, windowSeconds: 18_000, resetAt: nil)]
        let snapshot = EngineSnapshot(
            accounts: [account],
            activeAlias: nil,
            proxyURL: nil,
            strategy: .priority,
            drainingAliases: ["a"]
        )
        let presentation = SettingsPresentation(snapshot: snapshot)
        XCTAssertEqual(presentation.accounts.count, 1)
        XCTAssertEqual(presentation.accounts[0].rank, 1)
        XCTAssertEqual(presentation.accounts[0].rankCount, 1)
        XCTAssertEqual(presentation.accounts[0].usageWindows, account.usage)
        XCTAssertTrue(presentation.accounts[0].isDraining)
    }

    func testEachSettingBelongsToExactlyOneApprovedPane() {
        XCTAssertEqual(SettingsInformationArchitecture.general, [.routing, .launchAtLogin])
        XCTAssertEqual(SettingsInformationArchitecture.accounts, [.identityAndOwnership, .activeAccount, .accountRouting, .priority, .resetCreditStatus, .manualReset, .automaticResetProtection])
        XCTAssertEqual(SettingsInformationArchitecture.quotaAndResets, [.quotaRefreshStatus, .creditAvailability, .automaticReset, .interactiveExhaustionPolicy, .notifications])
        XCTAssertEqual(SettingsInformationArchitecture.taskBoard, [.automation, .allowedAccounts, .concurrency, .bankedWindow, .taskBoardExhaustionPolicy])
        XCTAssertEqual(SettingsInformationArchitecture.advanced, [.proxyDiagnostics, .terminalShim])
    }

    func testAccountPriorityRangeIncludesEveryValueFromZeroThroughTen() {
        XCTAssertEqual(Array(AccountPriority.allowedValues), Array(0...10))
    }
}

final class AccountPriorityValidationTests: XCTestCase {
    func testPriorityUpdatesStaySaneAndRankingStaysDense() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("priority-update-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AccountStore(url: url)
        await store.upsert(Account(alias: "alpha", accessToken: "token", priority: 5))

        await store.setPriority("alpha", priority: -4)
        let lowPriority = await store.account("alpha")?.priority
        XCTAssertEqual(lowPriority, 1)
        await store.setPriority("alpha", priority: 99)
        let highPriority = await store.account("alpha")?.priority
        XCTAssertEqual(highPriority, 1)
    }

    func testImportedAndPersistedPrioritiesRenumberToDenseRanks() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("priority-import-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let persisted = #"{"schemaVersion":1,"accounts":[{"alias":"low","email":"","accountID":"low","accessToken":"token","refreshToken":"","idToken":"","priority":-3,"disabledUntil":{},"needsLogin":false,"usage":[]},{"alias":"high","email":"","accountID":"high","accessToken":"token","refreshToken":"","idToken":"","priority":40,"disabledUntil":{},"needsLogin":false,"usage":[]}]}"#
        try Data(persisted.utf8).write(to: url)

        let store = AccountStore(url: url)
        let lowPriority = await store.account("low")?.priority
        let highPriority = await store.account("high")?.priority
        XCTAssertEqual(lowPriority, 1)
        XCTAssertEqual(highPriority, 2)

        let imported = await store.upsert(Account(alias: "new", accountID: "new", accessToken: "token", priority: 80))
        // Newcomers land at the bottom of the ranking regardless of raw value.
        XCTAssertEqual(imported.priority, 1)
        let all = await store.all()
        XCTAssertTrue(all.allSatisfy { $0.priority >= 1 })
        XCTAssertEqual(Set(all.map(\.priority)).count, all.count, "ranks must be unique")
    }
}

final class ShimManagerTests: XCTestCase {
    func testGeneratedShimRoutesOnlyModelTraffic() {
        let script = RuntimeHandoff.shimScript()

        XCTAssertFalse(script.contains("chatgpt_base_url"))
        XCTAssertTrue(script.contains("model_provider=\"openai\""))
        XCTAssertTrue(script.contains("openai_base_url=\\\"$CODEXBASE\\\""))
        XCTAssertFalse(script.contains("model_providers.codexswap"))
        XCTAssertTrue(script.contains("CODEXBASE=\"$BASE/codex\""))
    }

    func testInstallAndStartupMigrationUpgradeExactLegacyShim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codexswap-shim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bin/codexswap")
        let legacyShim = #"""
        #!/usr/bin/env bash
        # codexswap — routes the Codex CLI through the running CodexSwap proxy.
        set -euo pipefail
        URL_FILE="$HOME/Library/Application Support/CodexSwap/proxy.url"
        REAL_CODEX="${CODEXSWAP_CODEX_BIN:-}"
        if [ -z "$REAL_CODEX" ]; then
          for c in "$HOME/.local/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex; do
            [ -x "$c" ] && REAL_CODEX="$c" && break
          done
        fi
        [ -x "$REAL_CODEX" ] || { echo "codexswap: codex binary not found" >&2; exit 127; }
        if [ ! -f "$URL_FILE" ]; then
          echo "codexswap: CodexSwap app not running (no proxy). Launch it first." >&2
          exec "$REAL_CODEX" "$@"
        fi
        URL="$(cat "$URL_FILE")"
        BASE="$URL/backend-api"
        CODEXBASE="$BASE/codex"
        PROVIDER='model_providers.codexswap={ name="CodexSwap", base_url="'"$CODEXBASE"'", wire_api="responses", requires_openai_auth=true }'
        CFG=(-c "chatgpt_base_url=\"$BASE\"" -c "$PROVIDER" -c 'model_provider="codexswap"')
        if [ "$#" -gt 0 ] && [ "${1#-}" = "$1" ]; then
          SUB="$1"; shift
          exec "$REAL_CODEX" "$SUB" "${CFG[@]}" "$@"
        fi
        exec "$REAL_CODEX" "${CFG[@]}" "$@"
        """#
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try legacyShim.write(to: url, atomically: true, encoding: .utf8)
        let manager = ShimManager(url: url)

        XCTAssertTrue(manager.isInstalled())
        try manager.install()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), RuntimeHandoff.shimScript())

        try legacyShim.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(try manager.migrateLegacyShimIfNeeded())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), RuntimeHandoff.shimScript())
        XCTAssertFalse(try manager.migrateLegacyShimIfNeeded())
    }

    func testInstallAndUninstallOwnShim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codexswap-shim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bin/codexswap")
        let manager = ShimManager(url: url)

        XCTAssertFalse(manager.isInstalled())
        try manager.install()
        XCTAssertTrue(manager.isInstalled())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), RuntimeHandoff.shimScript())
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)

        try manager.uninstall()
        XCTAssertFalse(manager.isInstalled())
    }

    func testUninstallDoesNotRemoveParentDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codexswap-shim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bin/codexswap")
        let manager = ShimManager(url: url)
        try manager.install()
        let sibling = url.deletingLastPathComponent().appendingPathComponent("other-tool")
        try "keep".write(to: sibling, atomically: true, encoding: .utf8)

        try manager.uninstall()

        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }

    func testUninstallRefusesForeignFileAtShimPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codexswap-shim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bin/codexswap")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\necho foreign\n".write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ShimManager(url: url).uninstall())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testInstallRefusesToOverwriteForeignFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codexswap-shim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bin/codexswap")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let foreign = "#!/bin/sh\necho foreign\n"
        try foreign.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ShimManager(url: url).install())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), foreign)
    }
}

final class CodexBarTests: XCTestCase {
    func testManagedAccountsParse() throws {
        let json = """
        {"version":"3","accounts":[
          {"email":"a@x.com","providerAccountID":"acc-a","managedHomePath":"/tmp/home-a"},
          {"email":"b@x.com","workspaceAccountID":"acc-b","managedHomePath":"/tmp/home-b"},
          {"email":"c@x.com"}
        ]}
        """
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try json.write(to: dir.appendingPathComponent("managed-codex-accounts.json"), atomically: true, encoding: .utf8)

        // Parse via a temp override of the file location using JSONSerialization directly.
        let data = Data(json.utf8)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let accounts = obj["accounts"] as! [[String: Any]]
        XCTAssertEqual(accounts.count, 3)
        XCTAssertEqual(accounts[0]["managedHomePath"] as? String, "/tmp/home-a")
        XCTAssertNil(accounts[2]["managedHomePath"])
    }

    func testReconcileDropsRemovedManagedButKeepsLocal() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cs-\(UUID().uuidString).json")
        let store = AccountStore(url: url)
        await store.upsert(Account(alias: "keep", accountID: "acc-keep", accessToken: "t", managedHomePath: "/tmp/h1"))
        await store.upsert(Account(alias: "gone", accountID: "acc-gone", accessToken: "t", managedHomePath: "/tmp/h2"))
        await store.upsert(Account(alias: "local", accountID: "acc-local", accessToken: "t")) // no managed home
        let removed = await store.reconcileManaged(present: ["acc-keep"])
        XCTAssertEqual(removed, ["gone"])
        let aliases = Set(await store.all().map { $0.alias })
        XCTAssertEqual(aliases, ["keep", "local"])
    }

    func testUpsertPreservesManagedHome() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cs-\(UUID().uuidString).json")
        let store = AccountStore(url: url)
        var a = Account(alias: "x", accountID: "acc-x", accessToken: "t", managedHomePath: "/tmp/home-x")
        await store.upsert(a)
        // Re-import the same account with no managed home must not erase the link.
        a.managedHomePath = nil
        await store.upsert(a)
        let got = await store.account("x")
        XCTAssertEqual(got?.managedHomePath, "/tmp/home-x")
    }
}

final class LauncherTests: XCTestCase {
    func testConfigArgsFollowSubcommand() {
        let url = URL(string: "http://127.0.0.1:5000")!
        let args = CodexLauncher.launchArgs(proxyURL: url, userArgs: ["exec", "--skip-git-repo-check", "hello"])
        XCTAssertEqual(args.first, "exec")
        XCTAssertTrue(args.contains("model_provider=\"openai\""))
        // config overrides must come before the trailing user flags/prompt
        let providerIdx = args.firstIndex(of: "model_provider=\"openai\"")!
        let promptIdx = args.firstIndex(of: "hello")!
        XCTAssertLessThan(providerIdx, promptIdx)
    }

    func testConfigArgsRouteOnlyModelTraffic() {
        let url = URL(string: "http://127.0.0.1:5000")!
        let args = CodexLauncher.configArgs(proxyURL: url)
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("chatgpt_base_url=") }))
        XCTAssertTrue(args.contains("openai_base_url=\"http://127.0.0.1:5000/backend-api/codex\""))
        XCTAssertTrue(args.contains("model_provider=\"openai\""))
        XCTAssertFalse(args.contains(where: { $0.contains("model_providers.codexswap") }))
    }

    func testWarmupArgsUseEphemeralReadOnlyTargetedProvider() {
        let args = CodexLauncher.warmupArgs(proxyURL: URL(string: "http://127.0.0.1:58432")!, alias: "account-a")
        let joined = args.joined(separator: " ")

        XCTAssertEqual(args.first, "exec")
        XCTAssertTrue(joined.contains("--ephemeral"))
        XCTAssertTrue(joined.contains("read-only"))
        XCTAssertTrue(joined.contains(ProxyRequestMode.warmupHeader))
        XCTAssertTrue(joined.contains("account-a"))
        XCTAssertTrue(joined.contains("CODEXSWAP_WARMUP_TOKEN"))
    }

    func testWarmupArgsEscapeAliasBeforeEmbeddingInToml() {
        let args = CodexLauncher.warmupArgs(
            proxyURL: URL(string: "http://127.0.0.1:58432")!,
            alias: "account\"\nmodel_provider=\"evil"
        )
        let provider = args.first(where: { $0.contains("model_providers.codexswap-warmup") })!

        XCTAssertFalse(provider.contains("\n"))
        XCTAssertTrue(provider.contains("account\\\"\\nmodel_provider=\\\"evil"))
    }
}

final class QuotaResetClientTests: XCTestCase {
    override func tearDown() {
        QuotaResetURLProtocol.handler = nil
        QuotaResetURLProtocol.failure = nil
        QuotaResetURLProtocol.requestCount = 0
        super.tearDown()
    }

    func testCreditsParsesDatesUnknownFieldsAndSelectsEarliestAvailableDeterministically() async throws {
        let payload = #"{"available_count":4,"total_earned_count":9,"unknown":"ignored","credits":[{"id":"later","reset_type":"weekly","status":"available","granted_at":"2026-07-17T01:02:03Z","expires_at":"2026-08-01T00:00:00Z","extra":1},{"id":"nil-expiry","reset_type":"weekly","status":"available","granted_at":"2026-07-17T01:02:03.456Z"},{"id":"b","reset_type":"weekly","status":"available","granted_at":"2026-07-17T01:02:03Z","expires_at":"2026-07-20T00:00:00.000Z"},{"id":"a","reset_type":"weekly","status":"available","granted_at":"2026-07-17T01:02:03Z","expires_at":"2026-07-20T00:00:00Z"},{"id":"used","reset_type":"weekly","status":"redeemed","granted_at":"2026-07-17T01:02:03Z","expires_at":"2026-07-18T00:00:00Z"}]}"#
        QuotaResetURLProtocol.respond(status: 200, body: payload)

        let snapshot = try await makeClient().credits(accessToken: "secret", accountID: "account")

        XCTAssertEqual(snapshot.availableCount, 4)
        XCTAssertEqual(snapshot.totalEarnedCount, 9)
        XCTAssertEqual(snapshot.credits.count, 5)
        XCTAssertEqual(snapshot.credits[1].grantedAt.timeIntervalSince(snapshot.credits[0].grantedAt), 0.456, accuracy: 0.001)
        XCTAssertNil(snapshot.credits[1].expiresAt)
        XCTAssertTrue(snapshot.credits[0].isAvailable)
        XCTAssertFalse(snapshot.credits[4].isAvailable)
        XCTAssertEqual(snapshot.earliestAvailable?.id, "a")
    }

    func testCreditsBuildsSafeGETRequestAndOmitsEmptyAccountID() async throws {
        QuotaResetURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url, QuotaResetClient.defaultCreditsEndpoint)
            XCTAssertEqual(request.timeoutInterval, 15)
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "OpenAI-Beta"), "codex-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), "CodexSwap")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            XCTAssertNil(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"))
            XCTAssertNotNil(request.value(forHTTPHeaderField: "User-Agent"))
            return (200, Data(#"{"available_count":0,"credits":[]}"#.utf8))
        }
        _ = try await makeClient().credits(accessToken: "token", accountID: "")
    }

    func testConsumeBuildsPOSTWithHeadersAndExactBody() async throws {
        QuotaResetURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url, QuotaResetClient.defaultConsumeEndpoint)
            XCTAssertEqual(request.timeoutInterval, 15)
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "OpenAI-Beta"), "codex-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), "CodexSwap")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let json = try! JSONSerialization.jsonObject(with: Self.requestBody(request)) as! [String: String]
            XCTAssertEqual(json, ["redeem_request_id": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "credit_id": "credit"])
            return (200, Data(#"{"code":"reset","windows_reset":2}"#.utf8))
        }

        let redemptionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let result = try await makeClient().consume(accessToken: "token", accountID: "acct", creditID: "credit", redemptionID: redemptionID)
        XCTAssertEqual(result.outcome, .reset)
        XCTAssertEqual(result.windowsReset, 2)
    }

    func testConsumeParsesAllOutcomes() async throws {
        for (code, expected) in [("reset", ResetConsumeOutcome.reset), ("nothing_to_reset", .nothingToReset), ("no_credit", .noCredit), ("already_redeemed", .alreadyRedeemed)] {
            QuotaResetURLProtocol.respond(status: 200, body: "{\"code\":\"\(code)\"}")
            let result = try await makeClient().consume(accessToken: "t", accountID: "a", creditID: "c", redemptionID: UUID())
            XCTAssertEqual(result.outcome, expected)
            XCTAssertEqual(result.windowsReset, 0)
        }
    }

    func testUnauthorizedAndHTTPErrorAreSanitized() async {
        QuotaResetURLProtocol.respond(status: 401, body: "token account credit private")
        await assertError(.unauthorized) { try await self.makeClient().credits(accessToken: "token", accountID: "account") }
        QuotaResetURLProtocol.respond(status: 503, body: "token account credit private")
        await assertError(.httpStatus(503)) { try await self.makeClient().consume(accessToken: "token", accountID: "account", creditID: "credit", redemptionID: UUID()) }
    }

    func testRejectsInvalidCredentialsBeforeNetworkAndAllowsMissingAccountID() async throws {
        QuotaResetURLProtocol.requestCount = 0
        await assertError(.invalidRequest) { try await self.makeClient().credits(accessToken: "  \n", accountID: "account") }
        await assertError(.invalidRequest) { try await self.makeClient().consume(accessToken: "token", accountID: "", creditID: " \t", redemptionID: UUID()) }
        XCTAssertEqual(QuotaResetURLProtocol.requestCount, 0)

        QuotaResetURLProtocol.respond(status: 200, body: #"{"available_count":0,"credits":[]}"#)
        _ = try await makeClient().credits(accessToken: "token", accountID: "  ")
        XCTAssertEqual(QuotaResetURLProtocol.requestCount, 1)
    }

    func testTransportErrorsAreSanitizedAndDistinctFromMalformedPayloads() async {
        QuotaResetURLProtocol.failure = URLError(.timedOut)
        await assertError(.transport(.timeout)) { try await self.makeClient().credits(accessToken: "token", accountID: "account") }
        QuotaResetURLProtocol.failure = URLError(.notConnectedToInternet)
        await assertError(.transport(.network)) { try await self.makeClient().credits(accessToken: "token", accountID: "account") }
        QuotaResetURLProtocol.failure = nil
        QuotaResetURLProtocol.respond(status: 200, body: #"{"code":"unknown"}"#)
        await assertError(.malformedResponse) { try await self.makeClient().consume(accessToken: "token", accountID: "account", creditID: "credit", redemptionID: UUID()) }
        QuotaResetURLProtocol.respond(status: 200, body: #"{"code":"reset","windows_reset":"two"}"#)
        await assertError(.malformedResponse) { try await self.makeClient().consume(accessToken: "token", accountID: "account", creditID: "credit", redemptionID: UUID()) }
    }

    func testRejectsNegativeCountsAndDoesNotInventAvailableCredits() async throws {
        for body in [#"{"available_count":-1,"credits":[]}"#, #"{"available_count":0,"total_earned_count":-1,"credits":[]}"#] {
            QuotaResetURLProtocol.respond(status: 200, body: body)
            await assertError(.malformedResponse) { try await self.makeClient().credits(accessToken: "token", accountID: "account") }
        }
        QuotaResetURLProtocol.respond(status: 200, body: #"{"available_count":5,"credits":[{"id":"only","reset_type":"weekly","status":"available","granted_at":"2026-07-17T00:00:00Z"}]}"#)
        let snapshot = try await makeClient().credits(accessToken: "token", accountID: "account")
        XCTAssertEqual(snapshot.availableCount, 1)
    }

    func testFetchedAtFallsWithinRequestBounds() async throws {
        QuotaResetURLProtocol.respond(status: 200, body: #"{"available_count":0,"credits":[]}"#)
        let before = Date()
        let snapshot = try await makeClient().credits(accessToken: "token", accountID: "account")
        let after = Date()
        XCTAssertGreaterThanOrEqual(snapshot.fetchedAt, before)
        XCTAssertLessThanOrEqual(snapshot.fetchedAt, after)
    }

    func testRejectsCrossOriginTransportResponse() async {
        QuotaResetURLProtocol.requestCount = 0
        let client = QuotaResetClient(
            dataLoader: { request in
                let response = HTTPURLResponse(url: URL(string: "https://example.test/credits")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"available_count":0,"credits":[]}"#.utf8), response)
            }
        )

        await assertError(.invalidRequest) {
            try await client.credits(accessToken: "token", accountID: "account")
        }
        XCTAssertEqual(QuotaResetURLProtocol.requestCount, 0)
    }

    func testCancellationRemainsStructuredCancellation() async {
        let cancellationErrorClient = makeClient(dataLoader: { _ in throw CancellationError() })
        let cancelledURLErrorClient = makeClient(dataLoader: { _ in throw URLError(.cancelled) })
        for client in [cancellationErrorClient, cancelledURLErrorClient] {
            do {
                _ = try await client.credits(accessToken: "token", accountID: "account")
                XCTFail("Expected cancellation")
            } catch is CancellationError {
                // Expected: callers can preserve task cancellation semantics.
            } catch {
                XCTFail("Expected CancellationError, got \(type(of: error))")
            }
        }
    }

    func testMalformedRequiredCreditFieldsAndDatesAreRejectedWithoutSensitiveData() async {
        for body in [#"{"available_count":1,"credits":[{"reset_type":"weekly","status":"available","granted_at":"2026-01-01T00:00:00Z"}]}"#,
                     #"{"available_count":1,"credits":[{"id":"secret-credit","reset_type":"weekly","status":"available","granted_at":"not-a-date"}]}"#] {
            QuotaResetURLProtocol.respond(status: 200, body: body)
            await assertError(.malformedResponse) { try await self.makeClient().credits(accessToken: "secret-token", accountID: "secret-account") }
        }
    }

    private func makeClient() -> QuotaResetClient {
        QuotaResetClient(session: QuotaResetURLProtocol.session())
    }

    private func makeClient(
        dataLoader: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) -> QuotaResetClient {
        QuotaResetClient(
            dataLoader: dataLoader
        )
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

    private func assertError<T: Sendable>(_ expected: QuotaResetClientError, operation: () async throws -> T) async {
        do { _ = try await operation(); XCTFail("Expected error") }
        catch let error as QuotaResetClientError {
            XCTAssertEqual(error, expected)
            XCTAssertFalse(String(describing: error).contains("secret"))
        } catch { XCTFail("Unexpected error: \(type(of: error))") }
    }
}

private final class QuotaResetURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = State()
    static var handler: ((URLRequest) -> (Int, Data))? {
        get { state.withLock { state.handler } }
        set { state.withLock { state.handler = newValue } }
    }
    static var failure: Error? {
        get { state.withLock { state.failure } }
        set { state.withLock { state.failure = newValue } }
    }
    static var requestCount: Int {
        get { state.withLock { state.requestCount } }
        set { state.withLock { state.requestCount = newValue } }
    }
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuotaResetURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    static func respond(status: Int, body: String) { handler = { _ in (status, Data(body.utf8)) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (handler, failure) = Self.state.beginRequest()
        if let failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        guard let handler else { return }
        let (status, data) = handler(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        var handler: ((URLRequest) -> (Int, Data))?
        var failure: Error?
        var requestCount = 0

        func withLock<T>(_ operation: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return operation()
        }

        func beginRequest() -> (((URLRequest) -> (Int, Data))?, Error?) {
            withLock {
                requestCount += 1
                return (handler, failure)
            }
        }
    }
}

final class QuotaResetCoordinatorTests: XCTestCase {
    func testConcurrentSameAliasResetsCoalesceIntoOneOperation() async throws {
        let fixture = try await CoordinatorFixture(blockConsume: true)
        let first = Task { await fixture.coordinator.reset(alias: "alpha", trigger: .manual) }
        await fixture.service.waitUntilConsumeStarted()
        let second = Task { await fixture.coordinator.reset(alias: "alpha", trigger: .manual) }
        await Task.yield()
        await fixture.service.releaseConsume()
        let results = await [first.value, second.value]
        XCTAssertEqual(results, [.reset(windowsReset: 1), .reset(windowsReset: 1)])
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.filter { $0.kind == "credits" }.count, 2)
        XCTAssertEqual(calls.filter { $0.kind == "consume" }.count, 1)
    }

    func testAutomaticCallerCannotPiggybackOnConcurrentManualReset() async throws {
        let fixture = try await CoordinatorFixture(settings: .default, consumeDelayNanoseconds: 100_000_000)
        async let manual = fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        try await Task.sleep(nanoseconds: 10_000_000)
        let automatic = await fixture.coordinator.reset(alias: "alpha", trigger: .automatic)
        XCTAssertEqual(automatic, .automaticDisabled)
        let manualResult = await manual
        XCTAssertEqual(manualResult, .reset(windowsReset: 1))
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.filter { $0.kind == "consume" }.count, 1)
    }

    func testCancelledCoalescedCallerDoesNotCancelOperationOrLeakInFlightEntry() async throws {
        let fixture = try await CoordinatorFixture(blockConsume: true)
        let cancelledCaller = Task { await fixture.coordinator.reset(alias: "alpha", trigger: .manual) }
        await fixture.service.waitUntilConsumeStarted()
        cancelledCaller.cancel()
        let survivingCaller = Task { await fixture.coordinator.reset(alias: "alpha", trigger: .manual) }
        await Task.yield()
        await fixture.service.releaseConsume()
        let cancelledResult = await cancelledCaller.value
        let survivingResult = await survivingCaller.value
        XCTAssertEqual(cancelledResult, .reset(windowsReset: 1))
        XCTAssertEqual(survivingResult, .reset(windowsReset: 1))
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.filter { $0.kind == "consume" }.count, 1)
    }

    func testRefreshCreditsFiltersAliasesAndExposesSnapshotsAndStatuses() async throws {
        let fixture = try await CoordinatorFixture()
        await fixture.store.upsert(.init(alias: "beta", accountID: "beta-account", accessToken: fixture.freshToken))
        await fixture.coordinator.refreshCredits(aliases: ["beta"])
        let snapshots = await fixture.coordinator.cachedCreditSnapshots()
        let statuses = await fixture.coordinator.cachedStatuses()
        XCTAssertEqual(Set(snapshots.keys), ["beta"])
        XCTAssertEqual(statuses, ["beta": .ready])
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.accountID, "beta-account")
    }

    func testTerminalRefreshFailureAndStillAvailableCreditPreservePendingIdentity() async throws {
        let failedRefresh = try await CoordinatorFixture(creditErrors: [nil, QuotaResetClientError.transport(.network)])
        let firstResult = await failedRefresh.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(firstResult, .reset(windowsReset: 1))
        let firstRaw = try Data(contentsOf: failedRefresh.pendingURL)
        let secondResult = await failedRefresh.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(secondResult, .alreadyRedeemed)
        let failedCalls = await failedRefresh.service.calls.filter { $0.kind == "consume" }
        XCTAssertEqual(failedCalls.count, 1)
        XCTAssertFalse(firstRaw.isEmpty)

        let stillAvailable = try await CoordinatorFixture(terminalStillAvailable: true)
        let availableResult = await stillAvailable.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(availableResult, .reset(windowsReset: 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stillAvailable.pendingURL.path))
    }

    func testValidInsecurePendingStateIsHardenedBeforeConsume() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.network)])
        _ = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        let raw = try Data(contentsOf: fixture.pendingURL)
        let parent = fixture.pendingURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.pendingURL.path)
        let replacement = fixture.makeCoordinator()
        XCTAssertEqual(try Data(contentsOf: fixture.pendingURL), raw)
        let parentMode = try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as! NSNumber
        let fileMode = try FileManager.default.attributesOfItem(atPath: fixture.pendingURL.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(parentMode.intValue, 0o700)
        XCTAssertEqual(fileMode.intValue, 0o600)
        _ = replacement
    }

    func testResetUsesFreshHydratedCredentialsSelectsEarliestAndPersistsBeforeConsume() async throws {
        let fixture = try await CoordinatorFixture()
        let result = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(result, .reset(windowsReset: 1))
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.map(\.kind), ["credits", "consume", "credits"])
        XCTAssertEqual(calls.first?.token, fixture.freshToken)
        XCTAssertEqual(calls.first?.accountID, "fresh-account")
        XCTAssertEqual(calls[1].creditID, "early")
        XCTAssertTrue(calls[1].pendingExisted)
        let usageCalls = await fixture.usage.calls
        XCTAssertEqual(usageCalls.count, 1)
        let storedAccount = await fixture.store.account("alpha")
        XCTAssertEqual(storedAccount?.usage.first?.usedPercent, 12)
    }

    func testAutomaticGatesButManualBypassesProtection() async throws {
        let off = try await CoordinatorFixture(settings: .default)
        let offResult = await off.coordinator.reset(alias: "alpha", trigger: .automatic)
        XCTAssertEqual(offResult, .automaticDisabled)
        let offCalls = await off.service.calls
        XCTAssertEqual(offCalls.count, 0)
        var protected = Settings.default
        protected.automaticallyResetExhaustedAccounts = true
        protected.autoResetProtectedAccounts = [" ALPHA "]
        let fixture = try await CoordinatorFixture(settings: protected)
        let protectedResult = await fixture.coordinator.reset(alias: "alpha", trigger: .automatic)
        XCTAssertEqual(protectedResult, .protectedAccount)
        let protectedCalls = await fixture.service.calls
        XCTAssertEqual(protectedCalls.count, 0)
        let manualResult = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(manualResult, .reset(windowsReset: 1))
        let manualCalls = await fixture.service.calls
        XCTAssertEqual(manualCalls.filter { $0.kind == "consume" }.count, 1)
    }

    func testAmbiguousFailureAndCancellationReusePendingIdentityOneAttemptPerCall() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout), CancellationError()], terminalStillAvailable: true)
        let ambiguous = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(ambiguous, .ambiguousFailure)
        let first = await fixture.service.calls.first { $0.kind == "consume" }
        let cancelled = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(cancelled, .cancelled)
        let consumes = await fixture.service.calls.filter { $0.kind == "consume" }
        XCTAssertEqual(consumes.count, 2)
        XCTAssertEqual(consumes[0].creditID, consumes[1].creditID)
        XCTAssertEqual(consumes[0].redemptionID, consumes[1].redemptionID)
        XCTAssertEqual(first?.redemptionID, fixture.uuid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pendingURL.path))
    }

    func testAmbiguousConsumeImmediatelyReconcilesCreditsAndUsage() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout)], terminalStillAvailable: true)
        let result = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(result, .ambiguousFailure)
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.map(\.kind), ["credits", "consume", "credits"])
        let usageCalls = await fixture.usage.calls
        XCTAssertEqual(usageCalls.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pendingURL.path))
    }

    func testRecoveredPendingReconcilesBeforeRetryingConsume() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout)], creditErrors: [nil, QuotaResetClientError.transport(.network)])
        _ = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        let originalConsume = (await fixture.service.calls).first { $0.kind == "consume" }!
        await fixture.service.configure(snapshots: [fixture.terminalSnapshot], creditErrors: [], consumeErrors: [])
        let stale = fixture.makeCoordinator()
        let staleResult = await stale.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(staleResult, .alreadyRedeemed)
        let staleCalls = await fixture.service.calls
        XCTAssertEqual(staleCalls.filter { $0.kind == "consume" }.count, 1)

        let availableFixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout)], creditErrors: [nil, QuotaResetClientError.transport(.network)])
        _ = await availableFixture.coordinator.reset(alias: "alpha", trigger: .manual)
        let prior = (await availableFixture.service.calls).first { $0.kind == "consume" }!
        await availableFixture.service.configure(snapshots: [availableFixture.freshSnapshot, availableFixture.terminalSnapshot], creditErrors: [], consumeErrors: [])
        let recovered = availableFixture.makeCoordinator()
        let recoveredResult = await recovered.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(recoveredResult, .reset(windowsReset: 1))
        let recoveredConsume = (await availableFixture.service.calls).filter { $0.kind == "consume" }.last!
        XCTAssertEqual(recoveredConsume.redemptionID, prior.redemptionID)
        XCTAssertEqual(originalConsume.creditID, "early")
    }

    func testRecoveredPendingFailedReconciliationPreservesAndDoesNotConsume() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout)], creditErrors: [nil, QuotaResetClientError.transport(.network)])
        _ = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        let raw = try Data(contentsOf: fixture.pendingURL)
        let consumesBefore = (await fixture.service.calls).filter { $0.kind == "consume" }.count
        await fixture.service.configure(snapshots: [fixture.freshSnapshot], creditErrors: [QuotaResetClientError.transport(.network)], consumeErrors: [])
        let recovered = fixture.makeCoordinator()
        let failedResult = await recovered.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(failedResult, .ambiguousFailure)
        let failedCalls = await fixture.service.calls
        XCTAssertEqual(failedCalls.filter { $0.kind == "consume" }.count, consumesBefore)
        XCTAssertEqual(try Data(contentsOf: fixture.pendingURL), raw)
    }

    func testPendingPathsRejectSymlinkParentFileAndHardlinkWithoutMutatingTargets() async throws {
        for kind in ["parent-symlink", "file-symlink", "hardlink"] {
            let fixture = try await CoordinatorFixture()
            let parent = fixture.pendingURL.deletingLastPathComponent()
            let target = fixture.root.appendingPathComponent("target-\(kind)")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if kind == "parent-symlink" {
                try? FileManager.default.removeItem(at: parent)
                try Data("sentinel".utf8).write(to: target)
                try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: target.deletingLastPathComponent())
            } else {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try Data("sentinel".utf8).write(to: target)
                if kind == "file-symlink" { try FileManager.default.createSymbolicLink(at: fixture.pendingURL, withDestinationURL: target) }
                else { try FileManager.default.linkItem(at: target, to: fixture.pendingURL) }
            }
            let before = try Data(contentsOf: target)
            let result = await fixture.makeCoordinator().reset(alias: "alpha", trigger: .manual)
            XCTAssertEqual(result, .failed)
            XCTAssertEqual(try Data(contentsOf: target), before)
            let pathCalls = await fixture.service.calls
            XCTAssertEqual(pathCalls.filter { $0.kind == "consume" }.count, 0)
        }
    }

    func testDirectorySwapAfterDescriptorAcquisitionCannotRedirectPendingWrite() async throws {
        let fixture = try await CoordinatorFixture()
        let swap = CoordinatorDirectorySwap(parent: fixture.pendingURL.deletingLastPathComponent())
        let coordinator = fixture.makeCoordinator(filesystemTransactionHook: { swap.perform() })
        let result = await coordinator.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(try String(contentsOf: swap.sentinelURL), "replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.pendingURL.path))
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.filter { $0.kind == "consume" }.count, 0)
    }

    func testFailedTransactionalClearRetainsPendingIdentity() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.timeout)], creditErrors: [nil, QuotaResetClientError.transport(.network)])
        _ = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        await fixture.service.configure(snapshots: [fixture.terminalSnapshot], creditErrors: [], consumeErrors: [])
        let recovered = fixture.makeCoordinator(allowPersistence: { !($0) })
        let clearResult = await recovered.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(clearResult, .alreadyRedeemed)
        let raw = try String(contentsOf: fixture.pendingURL)
        XCTAssertTrue(raw.contains(fixture.uuid.uuidString))
    }

    func testPendingFileIsPrivateContainsNoCredentialsAndMalformedStateIsRejected() async throws {
        let fixture = try await CoordinatorFixture(consumeErrors: [QuotaResetClientError.transport(.network)])
        _ = await fixture.coordinator.reset(alias: "alpha", trigger: .manual)
        let raw = try String(contentsOf: fixture.pendingURL, encoding: .utf8)
        XCTAssertFalse(raw.contains(fixture.freshToken))
        XCTAssertFalse(raw.contains("fresh-account"))
        let attrs = try FileManager.default.attributesOfItem(atPath: fixture.pendingURL.path)
        XCTAssertEqual((attrs[FileAttributeKey.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try Data("secret-token malformed".utf8).write(to: fixture.pendingURL)
        let replacement = fixture.makeCoordinator()
        let replacementResult = await replacement.reset(alias: "alpha", trigger: .manual)
        XCTAssertEqual(replacementResult, .reset(windowsReset: 1))
    }
}

private struct CoordinatorCall: Sendable {
    let kind: String; let token: String; let accountID: String; let creditID: String?; let redemptionID: UUID?; let pendingExisted: Bool
}

private actor CoordinatorQuotaService: QuotaResetServing {
    var calls: [CoordinatorCall] = []
    var snapshots: [ResetCreditSnapshot]
    var consumeErrors: [Error]
    var creditErrors: [Error?]
    let consumeDelayNanoseconds: UInt64
    let blockConsume: Bool
    var consumeStarted = false
    var consumeStartWaiters: [CheckedContinuation<Void, Never>] = []
    var consumeRelease: CheckedContinuation<Void, Never>?
    let pendingURL: URL
    init(snapshots: [ResetCreditSnapshot], consumeErrors: [Error], creditErrors: [Error?], consumeDelayNanoseconds: UInt64, blockConsume: Bool, pendingURL: URL) { self.snapshots = snapshots; self.consumeErrors = consumeErrors; self.creditErrors = creditErrors; self.consumeDelayNanoseconds = consumeDelayNanoseconds; self.blockConsume = blockConsume; self.pendingURL = pendingURL }
    func credits(accessToken: String, accountID: String) async throws -> ResetCreditSnapshot {
        calls.append(.init(kind: "credits", token: accessToken, accountID: accountID, creditID: nil, redemptionID: nil, pendingExisted: false))
        if !creditErrors.isEmpty, let error = creditErrors.removeFirst() { throw error }
        return snapshots.count > 1 ? snapshots.removeFirst() : snapshots[0]
    }
    func consume(accessToken: String, accountID: String, creditID: String, redemptionID: UUID) async throws -> ResetConsumeResult {
        calls.append(.init(kind: "consume", token: accessToken, accountID: accountID, creditID: creditID, redemptionID: redemptionID, pendingExisted: FileManager.default.fileExists(atPath: pendingURL.path)))
        consumeStarted = true
        consumeStartWaiters.forEach { $0.resume() }
        consumeStartWaiters.removeAll()
        if blockConsume { await withCheckedContinuation { consumeRelease = $0 } }
        if consumeDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: consumeDelayNanoseconds) }
        if !consumeErrors.isEmpty { throw consumeErrors.removeFirst() }
        return .init(outcome: .reset, windowsReset: 1)
    }
    func waitUntilConsumeStarted() async {
        if consumeStarted { return }
        await withCheckedContinuation { consumeStartWaiters.append($0) }
    }
    func releaseConsume() { consumeRelease?.resume(); consumeRelease = nil }
    func configure(snapshots: [ResetCreditSnapshot], creditErrors: [Error?], consumeErrors: [Error]) {
        self.snapshots = snapshots; self.creditErrors = creditErrors; self.consumeErrors = consumeErrors
    }
}

private actor CoordinatorUsageService: UsageFetching {
    var calls: [(String, String)] = []
    func fetch(accessToken: String, accountID: String) async throws -> [UsageWindow] {
        calls.append((accessToken, accountID)); return [.init(label: "5h", usedPercent: 12, windowSeconds: 18_000, resetAt: nil)]
    }
}

private final class CoordinatorFixture: @unchecked Sendable {
    let root: URL, pendingURL: URL, store: AccountStore, service: CoordinatorQuotaService, usage = CoordinatorUsageService()
    let settings: Settings, uuid = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!, freshToken: String
    let freshSnapshot: ResetCreditSnapshot, terminalSnapshot: ResetCreditSnapshot
    lazy var coordinator = makeCoordinator()
    init(settings: Settings? = nil, consumeErrors: [Error] = [], creditErrors: [Error?] = [], consumeDelayNanoseconds: UInt64 = 0, blockConsume: Bool = false, terminalStillAvailable: Bool = false) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        pendingURL = root.appendingPathComponent("pending/reset.json")
        freshToken = Self.jwt(exp: 4_102_444_800)
        store = AccountStore(url: root.appendingPathComponent("accounts.json"))
        self.settings = settings ?? { var s = Settings.default; s.automaticallyResetExhaustedAccounts = true; return s }()
        let home = root.appendingPathComponent("managed", isDirectory: true)
        try CodexAuth.write(.init(idToken: "id", accessToken: freshToken, refreshToken: "refresh", accountId: "fresh-account"), to: home.appendingPathComponent("auth.json"))
        await store.upsert(.init(alias: "alpha", accountID: "fresh-account", accessToken: "old", managedHomePath: home.path))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let late = ResetCredit(id: "late", resetType: "weekly", status: "available", grantedAt: now, expiresAt: now.addingTimeInterval(200))
        let early = ResetCredit(id: "early", resetType: "weekly", status: "available", grantedAt: now, expiresAt: now.addingTimeInterval(100))
        freshSnapshot = ResetCreditSnapshot(availableCount: 2, credits: [late, early], fetchedAt: now)
        terminalSnapshot = ResetCreditSnapshot(availableCount: 1, credits: [late], fetchedAt: now)
        let terminal = terminalStillAvailable ? freshSnapshot : terminalSnapshot
        service = CoordinatorQuotaService(snapshots: [freshSnapshot, terminal], consumeErrors: consumeErrors, creditErrors: creditErrors, consumeDelayNanoseconds: consumeDelayNanoseconds, blockConsume: blockConsume, pendingURL: pendingURL)
    }
    func makeCoordinator(allowPersistence: @escaping @Sendable (Bool) -> Bool = { _ in true }, filesystemTransactionHook: @escaping @Sendable () -> Void = {}) -> QuotaResetCoordinator {
        QuotaResetCoordinator(accountStore: store, settings: { self.settings }, resetService: service, usageService: usage, pendingRecordURL: pendingURL, clock: { Date(timeIntervalSince1970: 1_700_000_000) }, uuid: { self.uuid }, allowPersistence: allowPersistence, filesystemTransactionHook: filesystemTransactionHook)
    }
    private static func jwt(exp: Int) -> String {
        let payload = Data("{\"exp\":\(exp)}".utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "x.\(payload).x"
    }
}

private final class CoordinatorDirectorySwap: @unchecked Sendable {
    let parent: URL, detached: URL, sentinelURL: URL
    private let lock = NSLock(); private var performed = false
    init(parent: URL) {
        self.parent = parent
        detached = parent.deletingLastPathComponent().appendingPathComponent("detached-\(UUID().uuidString)")
        sentinelURL = parent.appendingPathComponent("sentinel")
    }
    func perform() {
        lock.lock(); defer { lock.unlock() }
        guard !performed else { return }; performed = true
        try! FileManager.default.moveItem(at: parent, to: detached)
        try! FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try! "replacement".write(to: sentinelURL, atomically: true, encoding: .utf8)
    }
}
