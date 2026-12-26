import AppKit
import Testing
import UniformTypeIdentifiers
@testable import LuminaApp

private func drop(_ type: UTType, _ data: Data) -> MediaDrop {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { complete in
        complete(data, nil)
        return nil
    }
    return MediaDrop(provider: provider)
}

@Test func urlIsNotAnImage() async throws {
    let address = "https://example.org/asset.jpg"
    for type in [UTType.url, .utf8PlainText] {
        let item = try await drop(type, Data(address.utf8)).resolve()
        guard case .link(let url) = item else { Issue.record("URL 被误当作文件"); return }
        #expect(url.absoluteString == address)
    }
    await #expect(throws: ConnectionFailure.self) { try await drop(.data, Data("plain".utf8)).resolve() }
}

@Test func browserBytesAndLocalFiles() async throws {
    let file = URL(fileURLWithPath: "/tmp/media name.png")
    guard case .file(let url, let preserve) = try await drop(.fileURL, file.dataRepresentation).resolve() else {
        Issue.record("文件 URL 丢失"); return
    }
    #expect(preserve && url == file)
    let png = Data([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])
    guard case .bytes(let bytes, let name) = try await drop(.data, png).resolve() else {
        Issue.record("图片数据丢失"); return
    }
    #expect(bytes == png && name.hasSuffix(".png"))
}

@Test func internalDragAndBrowserLinksCanBothAdvertiseURLs() async throws {
    let prefix = "lumina-assets:session:"
    let group = MediaDrop(provider: NSItemProvider(object: (prefix + "one,two") as NSString))
    #expect(group.mayBeSelection)
    #expect(await group.selectionIDs(prefix: prefix) == ["one", "two"])
    #expect(await group.selectionIDs(prefix: "lumina-assets:other:") == nil)
    let address = "https://example.org/test.png"
    let external = MediaDrop(provider: NSItemProvider(object: address as NSString))
    #expect(await external.selectionIDs(prefix: prefix) == nil)
    guard case .link(let url) = try await external.resolve() else {
        Issue.record("浏览器链接未识别"); return
    }
    #expect(url.absoluteString == address)
}
