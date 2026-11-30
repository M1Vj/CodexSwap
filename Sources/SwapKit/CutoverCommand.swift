import Darwin
import Foundation

/// The running app owns the listener and subprocesses. The CLI submits a short-lived
/// request through an owner-only directory and receives the app's sanitized report.
public struct CutoverCommand: Sendable {
    private struct Request: Codable {
        let operation: CutoverOperation
        let expiresAt: Date
    }

    private let directory: URL
    private let configuration: URL

    public init(supportDirectory: URL = AppPaths.supportDir()) {
        directory = CutoverFiles.directory(in: supportDirectory)
        configuration = supportDirectory.appendingPathComponent("cutover.local.json")
    }

    public static func runIfRequested(_ args: [String]) async -> (text: String, exitCode: Int32)? {
        guard args.starts(with: ["agent", "cutover"]) else { return nil }
        let json = args.contains("--json")
        let words = args.dropFirst(2).filter { $0 != "--json" }
        guard args.count == (json ? 4 : 3), words.count == 1,
              let raw = words.first, let operation = CutoverOperation(rawValue: raw) else {
            let usage = "usage: swapd agent cutover plan|apply|rollback [--json]"
            let result = AgentCLIResult(envelope: .failure(command: "agent cutover", code: "usage", message: usage),
                                        exitCode: .usage)
            return (json ? String(decoding: result.encoded, as: UTF8.self) : usage, Int32(result.exitCode))
        }
        let client = Self()
        let report = await client.submit(operation)
        let success = report.failureCode == nil || (operation == .rollback && report.status == .rolledBack)
        if json {
            let data = (try? AgentCLIJSONValue.fromEncodable(report)) ?? .null
            let command = "agent cutover \(operation.rawValue)"
            let envelope = success ? AgentCLIEnvelope.success(command: command, data: data)
                : AgentCLIEnvelope.failure(command: command, code: report.failureCode ?? "unavailable",
                                           message: "Cutover action requires attention.", data: data)
            let result = AgentCLIResult(envelope: envelope, exitCode: success ? .ok : .unavailable)
            return (String(decoding: result.encoded, as: UTF8.self), Int32(result.exitCode))
        }
        var lines = ["Cutover \(operation.rawValue) — \(report.status.rawValue)"]
        if let failure = report.failureCode { lines.append("Status detail: \(failure)") }
        for step in report.steps { lines.append("\(report.completedSteps.contains(step) ? "✓" : "•") \(step.title)") }
        lines.append("Credentials: \(report.accounts.ready) ready, \(report.accounts.alreadyPresent) already present, \(report.accounts.skipped) skipped, \(report.accounts.conflict) conflicts.")
        if operation == .plan { lines.append(contentsOf: client.localPlanDetails()) }
        lines.append(CutoverPlan.rotationNotice)
        return (lines.joined(separator: "\n"), success ? 0 : 69)
    }

    private func localPlanDetails() -> [String] {
        do {
            let journal = try CutoverJournal.read(in: directory)
            let config = if let journal, journal.status != .rolledBack { journal.configuration }
                         else { try CutoverConfiguration.load(configuration) }
            try config.validate()
            var lines = config.externalServices.map { "\($0.role.rawValue): \($0.label) (\($0.plistPath))" }
            if let path = config.externalGatewayAuthDir { lines.append("External credential directory: \(path)") }
            if let path = config.localProxyStateDirectory { lines.append("Local proxy state directory: \(path)") }
            return lines
        } catch { return [] }
    }

    func submit(_ operation: CutoverOperation, admission: Duration = .seconds(8), timeout: Duration = .seconds(300)) async -> CutoverPlan {
        let id = UUID()
        let request = url("request", id)
        let active = url("active", id)
        let response = url("response", id)
        do {
            try CutoverFiles.prepareDirectory(directory)
            let seconds = Double(admission.components.seconds) + Double(admission.components.attoseconds) / 1e18
            try CutoverFiles.write(Request(operation: operation, expiresAt: Date().addingTimeInterval(seconds)), to: request)
            defer {
                try? FileManager.default.removeItem(at: request)
                try? FileManager.default.removeItem(at: response)
            }
            let start = ContinuousClock.now
            while .now < start + timeout {
                if let data = try CutoverFiles.read(response) {
                    let report = try JSONDecoder().decode(CutoverPlan.self, from: data)
                    guard report.schemaVersion == 1, report.operation == operation else { throw CutoverError.invalidState }
                    return report
                }
                if .now >= start + admission, FileManager.default.fileExists(atPath: request.path) {
                    throw CutoverError.unavailable
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CutoverError.timeout
        } catch {
            let code = FileManager.default.fileExists(atPath: active.path) ? CutoverError.timeout
                : (error as? CutoverError ?? .unavailable)
            return .init(schemaVersion: 1, operation: operation, status: .planned, steps: [], completedSteps: [],
                         accounts: .init(), failureStep: nil, failureCode: code.rawValue)
        }
    }

    public func receive(using handle: @Sendable (CutoverOperation) async -> CutoverPlan) async {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path), (try? CutoverFiles.prepareDirectory(directory)) != nil,
              let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", let separator = name.firstIndex(of: "-"),
                  let id = UUID(uuidString: String(name[name.index(after: separator)...])) else { continue }
            let kind = String(name[..<separator])
            if kind == "active" || kind == "response" {
                if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   modified < Date().addingTimeInterval(-900) { try? manager.removeItem(at: file) }
                continue
            }
            guard kind == "request" else { continue }
            let active = url("active", id)
            guard rename(file.path, active.path) == 0 else { continue }
            defer { try? manager.removeItem(at: active) }
            guard let data = try? CutoverFiles.read(active), let request = try? JSONDecoder().decode(Request.self, from: data),
                  request.expiresAt > Date(), request.expiresAt.timeIntervalSinceNow <= 15 else { continue }
            let report = await handle(request.operation)
            try? CutoverFiles.write(report, to: url("response", id))
        }
    }

    private func url(_ kind: String, _ id: UUID) -> URL {
        directory.appendingPathComponent("\(kind)-\(id.uuidString).json")
    }
}
