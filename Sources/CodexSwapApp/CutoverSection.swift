import SwiftUI
import SwapKit

/// Live engine switch state with in-app apply and rollback, so no state is a dead end.
struct CutoverSection: View {
    @ObservedObject var model: GatewayViewModel

    var body: some View {
        Section("Cutover") {
            switch CutoverPresentation.sectionState(
                plan: model.cutoverPlan,
                runningOperation: model.cutoverOperation,
                engine: model.configuration.engine
            ) {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking engine switch status…").foregroundStyle(.secondary)
                }
            case let .ready(counts, blockedReason, lastAttempt):
                Text("Move Codex routing and your accounts into the bundled CLIProxyAPI gateway.")
                    .foregroundStyle(.secondary)
                if let lastAttempt {
                    CutoverNoticeLine(
                        "Last switch was undone: \(lastAttempt.headline) \(lastAttempt.recovery)",
                        systemImage: "arrow.uturn.backward.circle",
                        tint: .orange
                    )
                }
                LabeledContent("Ready to move", value: "\(counts.ready)")
                LabeledContent("Already in gateway", value: "\(counts.alreadyPresent)")
                LabeledContent("Conflicts", value: "\(counts.conflict)")
                LabeledContent("Skipped", value: "\(counts.skipped)")
                if let blockedReason {
                    CutoverNoticeLine(blockedReason, systemImage: "exclamationmark.circle", tint: .orange)
                }
                HStack {
                    Button("Switch to Embedded Engine…") { model.cutoverControls?.apply() }
                        .disabled(blockedReason != nil || model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                }
            case let .unavailable(copy):
                CutoverNoticeLine(copy.headline, systemImage: "exclamationmark.circle", tint: .orange)
                Text(copy.recovery).foregroundStyle(.secondary)
                HStack {
                    Button("Refresh") { model.cutoverControls?.refresh() }
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                }
            case let .running(title, progress):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(title)
                }
                Text(progress).foregroundStyle(.secondary)
                Text(CutoverPresentation.switchingLockReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case let .interruptedApply(copy, progress, details):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(copy.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(copy.message)
                        .foregroundStyle(.primary)
                    Text(progress)
                        .foregroundStyle(.primary)
                    if let details {
                        Text(details)
                            .foregroundStyle(.primary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button(copy.resumeTitle) { model.cutoverControls?.apply() }
                        .disabled(model.cutoverControls == nil)
                    Button(copy.rollbackTitle) { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .interruptedRollback(copy, details):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(copy.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                    }
                    Text(copy.message)
                        .foregroundStyle(.primary)
                    if let details {
                        Text(details)
                            .foregroundStyle(.primary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button(copy.retryTitle) { model.cutoverControls?.rollback(false) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .applied(summary):
                embeddedEngineActiveHeader
                Text(summary).foregroundStyle(.secondary)
                localProxyRestoreBanner
                HStack {
                    Button("Roll Back to Legacy Routing…") { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .appliedWithLocalProxyAdoption(summary, lastAttempt, details):
                embeddedEngineActiveHeader
                Text(summary).foregroundStyle(.secondary)
                localProxyRestoreBanner
                if let lastAttempt {
                    CutoverNoticeLine(
                        "Last local proxy adoption was undone: \(lastAttempt.headline) \(lastAttempt.recovery)",
                        systemImage: "arrow.uturn.backward.circle",
                        tint: .orange
                    )
                }
                if let details {
                    Text(details).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Adopt Bundled Local Proxy…") { model.cutoverControls?.apply() }
                        .disabled(model.cutoverControls == nil)
                    Button("Roll Back to Legacy Routing…") { model.cutoverControls?.rollback(true) }
                        .disabled(model.cutoverControls == nil)
                    Button("Refresh") { model.cutoverControls?.refresh() }
                        .disabled(model.cutoverControls == nil)
                }
            case let .rollbackFailed(copy):
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Rollback didn't finish")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                    }
                    Text(copy.headline)
                        .foregroundStyle(.primary)
                    Text(copy.recovery)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                HStack {
                    Button("Retry Rollback") { model.cutoverControls?.rollback(false) }
                        .disabled(model.cutoverControls == nil)
                    Button("Open Diagnostics") { model.cutoverControls?.openDiagnostics() }
                        .disabled(model.cutoverControls == nil)
                }
            }
            if let plan = model.cutoverPlan {
                DisclosureGroup("Technical details") {
                    Text(CutoverPresentation.technicalDetails(plan))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var embeddedEngineActiveHeader: some View {
        Label {
            Text("Embedded engine active")
                .font(.headline)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var localProxyRestoreBanner: some View {
        if let restoreError = model.localProxyRestoreError {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Bundled local proxy didn't start")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(restoreError.headline)
                        .foregroundStyle(.primary)
                    Text(restoreError.recovery)
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
                HStack {
                    Button(model.retryingLocalProxyRestore ? "Retrying Local Proxy…" : "Retry Local Proxy") {
                        model.cutoverControls?.retryLocalProxyRestore()
                    }
                    .disabled(model.cutoverControls == nil || model.retryingLocalProxyRestore || model.cutoverSettingsLocked)
                    Button("Open Diagnostics") {
                        model.cutoverControls?.openDiagnostics()
                    }
                    .disabled(model.cutoverControls == nil)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
            )
        }
    }
}

private struct CutoverNoticeLine: View {
    let message: String
    let systemImage: String
    let tint: Color

    init(_ message: String, systemImage: String, tint: Color) {
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
