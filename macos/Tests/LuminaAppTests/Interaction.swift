import Foundation
import Testing
@testable import LuminaApp

@Test func delayedNoteSaveKeepsNewerTyping() {
    var drafts = NoteDrafts()
    drafts.change("a", saved: "原文", text: "已提交")
    drafts.change("a", saved: "原文", text: "继续输入")
    drafts.acknowledge("a", saved: "已提交")
    #expect(drafts.text("a", saved: "已提交") == "继续输入")
    #expect(!drafts.conflicted("a", saved: "已提交"))
    #expect(drafts.conflicted("a", saved: "另一台设备更新"))
    drafts.acknowledge("a", saved: "继续输入")
    #expect(drafts.text("a", saved: "新的同步内容") == "新的同步内容")
}

@Test func selectionUsesVisibleOrderAndIgnoresMissingIDs() {
    let items = (0..<32).map { i in
        InspirationAsset(id: "\(i)", filename: "\(i).jpg", kind: .image, width: 1, height: 1,
                         durationSeconds: nil, tags: [], folders: [], rating: 0, aiCaption: "", colors: [], localURL: nil)
    }
    let order = AssetOrder(items)
    let reversed = AssetOrder(items.reversed())
    #expect(order.first(in: ["missing", "25", "3"]) == "3")
    #expect(reversed.first(in: ["missing", "25", "3"]) == "25")
    #expect(reversed["25"] == 6)
    #expect(reversed.first(in: Set(items.map(\.id))) == "31")
    #expect(order.first(in: ["missing"]) == nil)
}

@Test func colorFilterAcceptsPaddedHexAndPreservesDistanceThreshold() {
    let swatch = ColorSwatch(hex: "#333333", ratio: 0.05)
    #expect(swatch.isClose(to: (99, 99, 99)))
    #expect(!swatch.isClose(to: (100, 99, 99)))
    #expect(ColorSwatch(hex: "  #33BB33 ", ratio: 1).rgb?.g == 187)
    #expect(ColorSwatch(hex: "#+33333", ratio: 1).rgb == nil)
}

@Test func detailPlacementTracksVisibleCardAndKeepsPanelInBounds() throws {
    let viewport = CGSize(width: 1000, height: 610)
    for x in [20, 358, 720] {
        for y in [-135, 0, 400, 560] {
            let tile = CGRect(x: x, y: y, width: 260, height: 210)
            let result = try #require(DetailPlacement(tile: tile, viewport: viewport))
            #expect(CGRect(origin: .zero, size: viewport).contains(result.frame))
            #expect(!result.frame.intersects(tile))
            #expect(result.pointer >= 36 && result.pointer <= result.frame.height - 36)
        }
    }
    #expect(DetailPlacement(tile: CGRect(x: 40, y: -400, width: 320, height: 290), viewport: viewport) == nil)
    let sheet = try #require(DetailPlacement(tile: CGRect(x: 190, y: 40, width: 390, height: 320),
                                             viewport: CGSize(width: 760, height: 560)))
    #expect(sheet.side == .sheet)
    #expect(sheet.frame.maxY <= 560)
}

@Test func favoriteCountsAreIndependentOfRatingAndTags() {
    var item = InspirationAsset(id: "1", filename: "fixture", kind: .image, width: 1, height: 1,
                                durationSeconds: nil, tags: [], folders: [], rating: 5, aiCaption: "", colors: [], localURL: nil)
    #expect(AssetFacets([item], customFolders: []).favorites == 0)
    item.favorite = true
    item.rating = 0
    let facets = AssetFacets([item], customFolders: [])
    #expect(facets.favorites == 1 && facets.untagged == 1 && facets.folders.isEmpty)
}
