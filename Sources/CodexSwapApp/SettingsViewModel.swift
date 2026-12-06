import AppKit
import Combine
import SwapKit

@MainActor
struct SettingsActions {
    let setRouting: (Bool) -> Void
    let repairRouting: () -> Void
    let setLaunchAtLogin: (Bool) -> Void
    let setStrategy: (RotationStrategy) -> Void
    let switchAccount: (String) -> Void
    let restoreAccount: (String) -> Void
    let setPriority: (String, Int) -> Void
    let reorderRank: (String, Int) -> Void
    let applyRanking: ([String]) -> Void
    let setAccountRouting: (String, Bool) -> Void
    /// Persists user-owned per-account quota caps. The default keeps existing
    /// action construction source-compatible until the app delegate wires its
    /// AccountStore/AppEngine bridge.
    var setUsageLimitSettings: (String, AccountUsageLimitSettings) -> Void = { _, _ in }
    let setAutomaticResetProtection: (String, Bool) -> Void
    let useResetCredit: (String, Date?) -> Void
    let archiveAccount: (String) -> Void
    let removeAccount: (String) -> Void
    let importAccounts: () -> Void
    let openCodexBar: () -> Void
    let addStandaloneAccount: () -> Void
    let setAutomaticWarmup: (Bool) -> Void
    let setAutomaticReset: (Bool) -> Void
    var setAutomaticExpiryReset: (Bool) -> Void = { _ in }
    let setInteractiveExhaustionPolicy: (QuotaExhaustionPolicy) -> Void
    let setTaskBoardExhaustionPolicy: (QuotaExhaustionPolicy) -> Void
    let setWarmupExcludedAccounts: ([String]) -> Void
    let warmAllAccounts: () -> Void
    let setNotifyOnRotate: (Bool) -> Void
    let setNotifyOnExhausted: (Bool) -> Void
    let setNotifyOnWindowReset: (Bool) -> Void
    let setNotifyOnNeedsLogin: (Bool) -> Void
    let setSmartSwitch: (Bool) -> Void
    let setMetadataTelemetry: (Bool) -> Void
    let setAutomationEnabled: (Bool) -> Void
    let setAutomationAccounts: ([String]) -> Void
    let setNotifyOnTaskEvents: (Bool) -> Void
    let setAutomationConsumeBankedWindow: (Bool) -> Void
    let setAutomationMaxConcurrent: (Int) -> Void
    let refreshAlphaDelegationMCP: () -> Void
    let copyAlphaDelegationMCPSetup: () -> Void
    let installShim: () -> Void
    let uninstallShim: () -> Void
}

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published private(set) var snapshot: EngineSnapshot
    @Published private(set) var settings: Settings
    @Published private(set) var shimInstalled: Bool
    @Published private(set) var alphaDelegationMCPPresentation: AlphaDelegationMCPPresentationState
    @Published var message: String?
    @Published var requestedPane: SettingsPane?

    let actions: SettingsActions

    init(snapshot: EngineSnapshot, settings: Settings, actions: SettingsActions) {
        self.snapshot = snapshot
        self.settings = settings
        self.actions = actions
        self.shimInstalled = ShimManager().isInstalled()
        self.alphaDelegationMCPPresentation = AlphaDelegationMCPPresentationState()
        self.requestedPane = nil
    }

    var presentation: SettingsPresentation { SettingsPresentation(snapshot: snapshot) }

    var codexBarInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.steipete.codexbar") != nil
    }

    func update(snapshot: EngineSnapshot, settings: Settings) {
        self.snapshot = snapshot
        self.settings = settings
        self.shimInstalled = ShimManager().isInstalled()
    }

    func showMessage(_ value: String) {
        message = value
    }

    /// Sends a validated, typed cap update to the app layer.
    ///
    /// Parsing remains in `AccountUsageLimitPresentation` so text-field errors
    /// can be rendered without mutating persisted settings. Callers should only
    /// invoke this method after both draft percentages have validated.
    func setUsageLimitSettings(_ alias: String, settings: AccountUsageLimitSettings) {
        actions.setUsageLimitSettings(alias, settings)
    }

    // MARK: - Alpha review delegation

    @discardableResult
    func beginAlphaDelegationMCPRefresh() -> UInt? {
        var next = alphaDelegationMCPPresentation
        let generation = next.beginRefresh()
        alphaDelegationMCPPresentation = next
        return generation
    }

    @discardableResult
    func applyAlphaDelegationMCPStatus(
        _ status: AlphaDelegationMCPStatus,
        generation: UInt
    ) -> Bool {
        var next = alphaDelegationMCPPresentation
        guard next.apply(status: status, generation: generation) else { return false }
        alphaDelegationMCPPresentation = next
        return true
    }

}
