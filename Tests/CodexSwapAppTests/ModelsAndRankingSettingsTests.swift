import XCTest
import SwapKit
@testable import CodexSwapApp

final class ModelsAndRankingSettingsTests: XCTestCase {
    func testModelsSettingsTabsExcludeSubagentsAndReplaceBridgedWithOpenCodeProxy() {
        XCTAssertEqual(ModelsSettingsTab.allCases, [.catalog, .aliases, .connect, .openCodeProxy])
        XCTAssertEqual(ModelsSettingsTab.allCases.map(\.title), ["Catalog", "Aliases", "Connect", "OpenCode Proxy"])
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "bridged"), .openCodeProxy)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "subagents"), .catalog)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "unknown"), .catalog)
        XCTAssertEqual(ModelsSettingsTab.resolve(storedRawValue: "openCodeProxy"), .openCodeProxy)
    }

    func testOpenCodeProxySettingsPresentationFiltersAndSummarizesAccurately() {
        let discovered = [
            BridgedModel(modelID: "deepseek-v4.1-flash-free", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "big-pickle", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "claude-opus-5", baseURL: "http://127.0.0.1:18080/zen/v1"),
            BridgedModel(modelID: "text-embedding-3-small", baseURL: "http://127.0.0.1:18080/zen/v1"),
        ]

        XCTAssertTrue(
            OpenCodeProxySettingsPresentation.exposedModels(
                discovered: discovered,
                enabled: false,
                freeModelsOnly: false,
                excludedModels: []
            ).isEmpty
        )

        let freeOnly = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: []
        )
        XCTAssertEqual(freeOnly.map(\.modelID), ["deepseek-v4.1-flash-free", "big-pickle"])

        let excluded = OpenCodeProxySettingsPresentation.exposedModels(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: ["BIG-PICKLE"]
        )
        XCTAssertEqual(excluded.map(\.modelID), ["deepseek-v4.1-flash-free"])

        XCTAssertEqual(
            OpenCodeProxySettingsPresentation.statusSummary(reachable: false, discoveredCount: 0, exposedCount: 0),
            "Offline — local OpenCode Proxy is not listening"
        )
        XCTAssertEqual(
            OpenCodeProxySettingsPresentation.statusSummary(reachable: true, discoveredCount: 4, exposedCount: 2),
            "Reachable · 4 discovered · 2 exposed to Codex"
        )

        let rows = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: true,
            excludedModels: ["big-pickle"],
            search: ""
        )
        XCTAssertEqual(rows.map(\.modelID), ["big-pickle", "claude-opus-5", "deepseek-v4.1-flash-free", "text-embedding-3-small"])
        XCTAssertEqual(rows[0].isExcluded, true)
        XCTAssertEqual(rows[0].isExposed, false)
        XCTAssertEqual(rows[1].isBlockedByFreeOnly, true)
        XCTAssertEqual(rows[1].isExposed, false)
        XCTAssertEqual(rows[2].isFreeChat, true)
        XCTAssertEqual(rows[2].isExposed, true)
        XCTAssertEqual(rows[3].isNonChat, true)
        XCTAssertEqual(rows[3].isExposed, false)

        let filteredSearch = OpenCodeProxySettingsPresentation.visibleRows(
            discovered: discovered,
            enabled: true,
            freeModelsOnly: false,
            excludedModels: [],
            search: "embed"
        )
        XCTAssertEqual(filteredSearch.map(\.modelID), ["text-embedding-3-small"])
    }
}
