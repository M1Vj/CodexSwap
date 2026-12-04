import Foundation
import SwapKit

extension GatewayViewModel {
    /// Gateway policy stays editable after cutover; active, interrupted, or failed engine switches lock it.
    var canEditRouting: Bool {
        GatewayRoutingPresentation.canEditRouting(
            settingsLocked: cutoverSettingsLocked,
            cutoverOperation: cutoverOperation
        )
    }

    func updateRouting(_ change: (inout GatewayRoutingOptions) -> Void) {
        updatePolicy {
            change(&$0.routing)
            $0.routing = $0.routing.normalized()
        }
    }

    func updateNetwork(_ change: (inout GatewayNetworkOptions) -> Void) {
        updatePolicy {
            change(&$0.network)
            $0.network = $0.network.normalized()
        }
    }

    func updateProviders(_ change: (inout GatewayProviderOptions) -> Void) {
        updatePolicy {
            change(&$0.providers)
            $0.providers = $0.providers.normalized()
        }
    }

    func updateModelRules(_ change: (inout GatewayModelRulesOptions) -> Void) {
        updatePolicy {
            change(&$0.modelRules)
            $0.modelRules = $0.modelRules.normalized()
        }
    }

    func setPollSeconds(_ seconds: Int) {
        let range = GatewayConfiguration.pollRange
        updatePolicy { $0.pollSeconds = min(max(range.lowerBound, seconds), range.upperBound) }
    }

    func restoreDefaultRouting() {
        updateRouting { $0 = GatewayRoutingOptions() }
    }

    func restoreDefaultNetwork() {
        updateNetwork { $0 = GatewayNetworkOptions() }
    }

    func restoreDefaultProviders() {
        updateProviders { $0 = GatewayProviderOptions() }
    }

    func restoreDefaultProviders(_ section: GatewayProviderSection) {
        updateProviders { section.restoreDefaults(&$0) }
    }

    func clearModelRules() {
        updateModelRules { $0 = GatewayModelRulesOptions() }
    }

    func cancelPendingRoutingSave() {
        guard routingSaveTask != nil else { return }
        routingSaveTask?.cancel()
        routingSaveTask = nil
        if routingSaveStatus == .pending { updateRoutingSaveStatus(.idle) }
    }

    /// Synchronously persists any pending debounced policy edits on quit without restarting the gateway.
    func flushPendingPolicyOnQuit() {
        guard routingSaveTask != nil else { return }
        routingSaveTask?.cancel()
        routingSaveTask = nil
        guard canEditRouting else { return }
        let draft = configuration
        do {
            var stored = try settings.load() ?? draft
            stored.routing = draft.routing
            stored.network = draft.network
            stored.providers = draft.providers
            stored.modelRules = draft.modelRules
            stored.pollSeconds = draft.pollSeconds
            try settings.save(stored)
        } catch {
            // Best-effort flush during app termination; never block quit or invoke apply().
        }
    }

    /// Persists every policy section (routing, network, providers, model rules, health polling) on top
    /// of the latest stored settings so a save never overwrites the enable flag, port, or engine another
    /// owner wrote, then reconfigures the gateway.
    func saveRouting() {
        routingSaveTask = nil
        guard canEditRouting else {
            updateRoutingSaveStatus(.failed(cutoverLockReason ?? CutoverPresentation.switchingLockReason))
            return
        }
        let draft = configuration
        do {
            var stored = try settings.load() ?? draft
            stored.routing = draft.routing
            stored.network = draft.network
            stored.providers = draft.providers
            stored.modelRules = draft.modelRules
            stored.pollSeconds = draft.pollSeconds
            try settings.save(stored)
            adoptConfiguration(stored)
            if !cutoverSettingsLocked, stored.embeddedGatewayEnabled {
                apply()
                updateRoutingSaveStatus(.applied)
            } else {
                updateRoutingSaveStatus(.savedPendingRestart)
            }
        } catch {
            updateRoutingSaveStatus(.failed(GatewayError.settingsUnavailable.localizedDescription))
        }
    }

    /// Every policy editor funnels through here: edits land in `configuration` on the main actor
    /// immediately, so rapid edits to different sections compose before the single debounced flush.
    private func updatePolicy(_ change: (inout EmbeddedGatewaySettings) -> Void) {
        guard canEditRouting else { return }
        var draft = configuration
        change(&draft)
        guard draft != configuration else { return }
        adoptConfiguration(draft)
        scheduleRoutingSave()
    }

    private func scheduleRoutingSave() {
        routingSaveTask?.cancel()
        updateRoutingSaveStatus(.pending)
        routingSaveTask = Task { [weak self] in
            try? await Task.sleep(for: GatewayRoutingPresentation.saveDebounce)
            guard !Task.isCancelled else { return }
            self?.saveRouting()
        }
    }
}
