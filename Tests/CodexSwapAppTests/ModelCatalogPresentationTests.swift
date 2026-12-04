import Foundation
@testable import SwapKit
import XCTest
@testable import CodexSwapApp

final class ModelCatalogPresentationTests: XCTestCase {
    private let models = [
        GatewayModelDescriptor(id: "gpt-10", ownedBy: "openai"),
        GatewayModelDescriptor(id: "gpt-5", ownedBy: "OpenAI"),
        GatewayModelDescriptor(id: "claude-sonnet", ownedBy: "anthropic"),
        GatewayModelDescriptor(id: "mystery", ownedBy: nil),
        GatewayModelDescriptor(id: "blank", ownedBy: "  "),
        GatewayModelDescriptor(id: "gpt-5", ownedBy: "openai"),
    ]

    func testGivenCatalogWhenGroupingThenOwnersAreSortedWithOtherLastAndDuplicatesDropped() {
        let groups = ModelCatalogPresentation.groups(models)
        XCTAssertEqual(groups.map(\.title), ["Claude", "OpenAI", "Other"])
        XCTAssertEqual(groups.first { $0.owner == "openai" }?.models.map(\.id), ["gpt-5", "gpt-10"])
        XCTAssertEqual(groups.last?.models.map(\.id), ["blank", "mystery"])
        XCTAssertEqual(groups.reduce(0) { $0 + $1.models.count }, 5)
    }

    func testGivenSearchAndOwnerFilterWhenGroupingThenOnlyMatchesRemain() {
        XCTAssertEqual(ModelCatalogPresentation.groups(models, search: "SONNET").flatMap { $0.models.map(\.id) },
                       ["claude-sonnet"])
        XCTAssertEqual(ModelCatalogPresentation.groups(models, search: "openai").flatMap { $0.models.map(\.id) },
                       ["gpt-5", "gpt-10"])
        XCTAssertEqual(ModelCatalogPresentation.groups(models, owner: "other").flatMap { $0.models.map(\.id) },
                       ["blank", "mystery"])
        XCTAssertTrue(ModelCatalogPresentation.groups(models, search: "nothing-matches").isEmpty)
    }

    func testGivenCatalogWhenListingOwnersThenFilterMenuMatchesGroups() {
        XCTAssertEqual(ModelCatalogPresentation.owners(in: models), ["anthropic", "openai", "other"])
        XCTAssertEqual(ModelCatalogPresentation.ownerTitle("codex"), "Codex")
        XCTAssertEqual(ModelCatalogPresentation.ownerTitle("google"), "Google")
    }

    func testGivenCountsWhenFormattingHeaderThenFilteredCountsShowTotal() {
        XCTAssertEqual(ModelCatalogPresentation.countText(total: 5, visible: 5), "5 models")
        XCTAssertEqual(ModelCatalogPresentation.countText(total: 1, visible: 1), "1 model")
        XCTAssertEqual(ModelCatalogPresentation.countText(total: 5, visible: 2), "2 of 5 models")
    }

    func testGivenRefreshTimeWhenFormattingFreshnessThenRelativeTextIsShown() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(ModelCatalogPresentation.updatedText(now.addingTimeInterval(-10), now: now), "Updated just now")
        XCTAssertEqual(ModelCatalogPresentation.updatedText(now.addingTimeInterval(-120), now: now), "Updated 2m ago")
        XCTAssertEqual(ModelCatalogPresentation.updatedText(now.addingTimeInterval(-7_200), now: now), "Updated 2h ago")
        XCTAssertEqual(ModelCatalogPresentation.updatedText(now.addingTimeInterval(60), now: now), "Updated just now")
    }

    func testGivenCopiedModelWhenAnnouncingThenVoiceOverHearsTheID() {
        XCTAssertEqual(ModelCatalogPresentation.copyAnnouncement("gpt-5"), "Copied model ID gpt-5")
    }

    func testGivenLoadStatesWhenComparedThenEqualityDistinguishesThem() {
        let date = Date(timeIntervalSince1970: 1)
        XCTAssertEqual(ModelCatalogLoadState.loaded(models, updatedAt: date), .loaded(models, updatedAt: date))
        XCTAssertNotEqual(ModelCatalogLoadState.idle, .loading)
        XCTAssertNotEqual(ModelCatalogLoadState.failed("a"), .failed("b"))
    }

    @MainActor
    func testGivenStoppedGatewayWhenRefreshingCatalogThenStateStaysIdle() {
        let model = GatewayViewModel(runtime: GatewayRuntime(.stopped))
        XCTAssertFalse(model.gatewayIsServing)
        model.refreshModelCatalog()
        XCTAssertEqual(model.modelCatalog, .idle)
    }
}
