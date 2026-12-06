import SwiftUI
import SwapKit

/// Live token usage for OpenCode Proxy and bridged models. These lanes consume no Codex quota;
/// totals come from the proxy's own accounting, and estimated cost appears once
/// a model's optional per-million pricing is filled in.
enum BridgedUsagePresentation {
    static func pricing(for settings: SwapKit.Settings) -> [String: BridgedUsageStore.Pricing] {
        settings.bridgedModels.reduce(into: [:]) { prices, model in
            prices[model.modelID] = BridgedUsageStore.Pricing(
                inputPerMillion: model.inputPricePerMillion,
                cachedInputPerMillion: model.cachedInputPricePerMillion,
                cacheWriteInputPerMillion: model.cacheWriteInputPricePerMillion,
                outputPerMillion: model.outputPricePerMillion
            )
        }
    }

    static func cacheText(for entry: BridgedUsageStore.Entry) -> String {
        let cached = TokenMetricPresentation.text(
            value: entry.cachedInputTokens,
            completeness: entry.cachedInputCompleteness
        )
        let writes = TokenMetricPresentation.text(
            value: entry.cacheWriteInputTokens,
            completeness: entry.cacheWriteInputCompleteness
        )
        return "cached \(cached) · write \(writes)"
    }
}

struct BridgedUsageRefreshState: Sendable, Equatable {
    private(set) var revision: UInt = 0
    private(set) var loadGeneration: UInt = 0

    @discardableResult
    mutating func applyPersistenceResult(_ persisted: Bool) -> UInt {
        guard persisted else { return revision }
        revision &+= 1
        return revision
    }

    @discardableResult
    mutating func beginLoad() -> UInt {
        loadGeneration &+= 1
        return loadGeneration
    }

    func acceptsLoad(_ token: UInt) -> Bool {
        loadGeneration == token
    }
}

struct BridgedUsageSection: View {
    let pricingRevision: UInt
    var title: String = "OpenCode Proxy Usage"
    var emptyMessage: String = "No OpenCode Proxy traffic recorded yet."
    @State private var snapshot: BridgedUsageStore.Snapshot?
    @State private var refresh = BridgedUsageRefreshState()

    var body: some View {
        SettingsSection(title: title) {
            if let snapshot, !(snapshot.todayRows.isEmpty && snapshot.allTimeRows.isEmpty) {
                usageTable(snapshot)
                HStack {
                    Button("Reset Counters", role: .destructive) {
                        Task {
                            await BridgedUsageStore.shared.reset()
                            await reload()
                        }
                    }
                    Spacer()
                }
            } else {
                Text(emptyMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .task { await reload() }
        .onChange(of: pricingRevision) { _, _ in
            Task { await reload() }
        }
    }

    private func usageTable(_ snapshot: BridgedUsageStore.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !snapshot.todayRows.isEmpty {
                Text("Today").font(.headline)
                ForEach(snapshot.todayRows) { row in
                    rowLine(row)
                }
            }
            if !snapshot.allTimeRows.isEmpty {
                Text("All Time").font(.headline).padding(.top, 4)
                ForEach(snapshot.allTimeRows) { row in
                    rowLine(row)
                }
            }
        }
    }

    private func rowLine(_ row: BridgedUsageStore.Snapshot.Row) -> some View {
        let e = row.entry
        return HStack {
            Text(row.modelID).font(.system(.callout, design: .monospaced))
            Spacer()
            Text("\(e.requests) req · in \(Self.grouped(e.inputTokens)) · \(BridgedUsagePresentation.cacheText(for: e)) · out \(Self.grouped(e.outputTokens))")
                .font(.callout)
            if row.estimatedCost > 0 {
                Text(String(format: "$%.4f", row.estimatedCost))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if row.pricingAvailable {
                Text("free")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("unpriced")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }


        static func grouped(_ value: Int) -> String {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            return formatter.string(from: NSNumber(value: value)) ?? String(value)
        }

    private func reload() async {
        let token = refresh.beginLoad()
        let settings = await SettingsStoreBridge.bridgedModelsPersistence.current()
        let priceMap = BridgedUsagePresentation.pricing(for: settings)
        let nextSnapshot = await BridgedUsageStore.shared.snapshot(prices: priceMap)
        guard refresh.acceptsLoad(token) else { return }
        snapshot = nextSnapshot
    }
}
