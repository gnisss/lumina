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

@Test func throttlingStopsTheWholeQueueAndResumesOneRequestAtATime() throws {
    var queue = AgentBatch(["a", "b", "c"].map { .init(id: $0, filename: $0, video: false) })
    let now = ContinuousClock.now
    let aValue = queue.take(at: now)
    let a = try #require(aValue)
    let bValue = queue.take(at: now)
    let b = try #require(bValue)
    let limit = try #require(AgentBatch.Limit.from(LuminaClient.ClientError.badStatus(
        429, #"{"retry_after_secs":8,"requests_per_minute":15,"message":"稍后重试"}"#)))
    queue.throttled(a, by: limit, at: now)
    queue.throttled(b, by: limit, at: now + .seconds(1))
    #expect(queue.concurrency == 1)
    #expect(queue.take(at: now + .seconds(9)) == nil)
    let retryValue = queue.take(at: now + .seconds(10))
    let retry = try #require(retryValue)
    #expect(retry.id == "b")
    #expect(queue.take(at: now + .seconds(12)) == nil)
    #expect(queue.take(at: now + .seconds(15))?.id == "a")
    #expect(queue.take(at: now + .seconds(20))?.id == "c")
    #expect(queue.waiting.isEmpty)
}

@Test func exhaustedQuotaRetainsUnsentItemsAndNeverReplaysVideoAutomatically() throws {
    let hard = try #require(AgentBatch.Limit.from(LuminaClient.ClientError.badStatus(
        429, #"{"retry_after_secs":null,"message":"额度不足"}"#)))
    for video in [true, false] {
        var queue = AgentBatch([.init(id: "first", filename: "a", video: video),
                                .init(id: "next", filename: "b", video: false)])
        let itemValue = queue.take(at: .now)
        let item = try #require(itemValue)
        queue.throttled(item, by: video ? .init(retry_after_secs: 3, requests_per_minute: 10, message: "限流") : hard, at: .now)
        #expect(queue.take(at: .now + .seconds(900)) == nil)
        #expect(queue.waiting.map(\.id) == ["next", "first"])
    }
}

@Test func retryRecordsAreIsolatedAndRemoveSuccessesAcrossLaunches() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let records = AgentRetries(root: "library-a", directory: dir)
    let other = AgentRetries(root: "library-b", directory: dir)
    try records.save(["a", "b"])
    try other.save(["b", "c"])
    try records.save(try records.load().subtracting(["a"]))
    #expect(try AgentRetries(root: "library-a", directory: dir).load() == ["b"])
    try records.save([])
    #expect(try records.load().isEmpty)
    #expect(try other.load() == ["b", "c"])
}
