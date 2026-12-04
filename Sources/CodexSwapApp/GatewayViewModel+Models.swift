import Foundation
import SwapKit

extension GatewayViewModel {
    var gatewayIsServing: Bool {
        configuration.embeddedGatewayEnabled && runtime.phase == .running
    }

    func refreshModelCatalog() {
        modelCatalogTask?.cancel()
        guard gatewayIsServing, !cutoverSettingsLocked else {
            modelCatalogTask = nil
            updateModelCatalog(.idle)
            return
        }
        updateModelCatalog(.loading)
        modelCatalogTask = Task { [weak self, supervisor] in
            do {
                let models = try await supervisor.listModels()
                guard !Task.isCancelled else { return }
                self?.updateModelCatalog(.loaded(models, updatedAt: Date()))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? GatewayError)?.localizedDescription
                    ?? "The gateway didn't return its model list."
                self?.updateModelCatalog(.failed(message))
            }
            self?.modelCatalogTask = nil
        }
    }

    /// Reads the managed client key on demand; callers must not retain it beyond display or copy.
    func clientAPIKey() async throws -> String {
        try await supervisor.clientAccess().apiKey
    }
}
