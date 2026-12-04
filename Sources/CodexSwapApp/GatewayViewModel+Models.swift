import Foundation
import SwapKit

extension GatewayViewModel {
    var gatewayIsServing: Bool {
        configuration.embeddedGatewayEnabled && runtime.phase == .running
    }

    func cancelPendingModelCatalog() {
        modelCatalogGeneration &+= 1
        modelCatalogTask?.cancel()
        modelCatalogTask = nil
        if modelCatalog == .loading { updateModelCatalog(.idle) }
    }

    func refreshModelCatalog() {
        cancelPendingModelCatalog()
        guard gatewayIsServing, !cutoverSettingsLocked else {
            updateModelCatalog(.idle)
            return
        }
        let gen = modelCatalogGeneration
        updateModelCatalog(.loading)
        modelCatalogTask = Task { [weak self, supervisor] in
            defer {
                if let self, self.modelCatalogGeneration == gen {
                    self.modelCatalogTask = nil
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                }
            }
            do {
                let models = try await supervisor.listModels()
                guard let self, self.modelCatalogGeneration == gen else { return }
                if Task.isCancelled {
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                    return
                }
                self.updateModelCatalog(.loaded(models, updatedAt: Date()))
            } catch is CancellationError {
                guard let self, self.modelCatalogGeneration == gen else { return }
                if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
            } catch {
                guard let self, self.modelCatalogGeneration == gen else { return }
                if Task.isCancelled {
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                    return
                }
                let message = (error as? GatewayError)?.localizedDescription
                    ?? "The gateway didn't return its model list."
                self.updateModelCatalog(.failed(message))
            }
        }
    }

    /// Reads the managed client key on demand; callers must not retain it beyond display or copy.
    func clientAPIKey() async throws -> String {
        try await supervisor.clientAccess().apiKey
    }
}
