import AppKit
import Testing
@testable import LuminaApp

@Test func assetLinkValidatesAndPreservesOrder() throws {
    let a = "01ARZ3NDEKTSV4RRFFQ69G5FAV", b = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
    let text = try #require(AssetLink.text([b, a]))
    #expect(text == "lumina://asset/\(b)\nlumina://asset/\(a)")
    #expect(AssetLink.id(try #require(URL(string: "lumina://asset/" + a))) == a)
    for raw in ["lumina://asset/../" + a, "lumina://asset/" + a + "?token=foo", "lumina://other/" + a, "file:///tmp/test"] {
        #expect(AssetLink.id(try #require(URL(string: raw))) == nil)
    }
    #expect(AssetLink.text(["../"]) == nil)
}

@MainActor @Test func pasteOriginalsAsFilesAndImage() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let data = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
    func make(_ filename: String, _ kind: MediaKind) throws -> InspirationAsset {
        let url = dir.appending(path: filename)
        try data.write(to: url)
        return InspirationAsset(id: UUID().uuidString, filename: filename, kind: kind, width: 1, height: 1,
            durationSeconds: nil, tags: [], folders: [], rating: 0, aiCaption: "", colors: [], localURL: url)
    }
    let png = try make("图 1.png", .image)
    let video = try make("clip.mov", .video)
    let image = try await AssetClipboard.prepare([png], client: nil)
    #expect(image.write(to: board))
    #expect(board.data(forType: .png) == data)
    func files() -> [URL] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    #expect(files() == [png.localURL!])
    let batch = try await AssetClipboard.prepare([video, png], client: nil)
    #expect(batch.write(to: board))
    #expect(files() == [video.localURL!, png.localURL!])
    try FileManager.default.removeItem(at: video.localURL!)
    await #expect(throws: ConnectionFailure.self) { try await AssetClipboard.prepare([png, video], client: nil) }
    #expect(files().count == 2)
}
