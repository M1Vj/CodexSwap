import Foundation
import SwapKit

extension GatewayViewModel {
    /// Routing policy stays editable after cutover; active, interrupted, or failed engine switches lock it.
    var canEditRouting: Bool {
        GatewayRoutingPresentation.canEditRouting(
            settingsLocked: cutoverSettingsLocked,
            cutoverOperation: cutoverOperation
        )
    }

    func updateRouting(_ change: (inout GatewayRoutingOptions) -> Void) {
        guard canEditRouting else { return }
        var routing = configuration.routing
        change(&routing)
        routing = routing.normalized()
        guard routing != configuration.routing else { return }
        var draft = configuration
        draft.routing = routing
        adoptConfiguration(draft)
        scheduleRoutingSave()
    }

    func restoreDefaultRouting() {
        updateRouting { $0 = GatewayRoutingOptions() }
    }

    func cancelPendingRoutingSave() {
        guard routingSaveTask != nil else { return }
        routingSaveTask?.cancel()
        routingSaveTask = nil
        if routingSaveStatus == .pending { updateRoutingSaveStatus(.idle) }
    }

    /// Persists the routing draft on top of the latest stored settings so a save never
    /// overwrites engine or endpoint fields another owner wrote, then reconfigures the gateway.
    func saveRouting() {
        routingSaveTask = nil
        guard canEditRouting else {
            updateRoutingSaveStatus(.failed(cutoverLockReason ?? CutoverPresentation.switchingLockReason))
            return
        }
        let routing = configuration.routing
        do {
            var stored = try settings.load() ?? configuration
            stored.routing = routing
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
