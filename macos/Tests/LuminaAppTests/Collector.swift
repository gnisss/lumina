import Foundation
import Testing
@testable import LuminaApp

@Test func collectorInstallAndUpgrade() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: tmp) }
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../../browser-extension").standardizedFileURL
    let package = try CollectorPackage(source)
    let target = tmp.appending(path: "Lumina Collector", directoryHint: .isDirectory)
    #expect(try package.install(at: target, previous: nil, create: true))
    #expect(try !package.install(at: target, previous: package.digest))
    func setVersion(_ version: String) throws {
        let manifest = target.appending(path: "manifest.json")
        var contents = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        contents["version"] = version
        try JSONSerialization.data(withJSONObject: contents).write(to: manifest)
    }
    try setVersion("0.1.0")
    #expect(try package.install(at: target, previous: nil))
    #expect(try CollectorPackage(target).digest == package.digest)
    #expect(try fm.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix(".lumina-original-") }.count == 1)
    try setVersion("0.2.0")
    let old = try CollectorPackage(target)
    #expect(try package.install(at: target, previous: old.digest))
    #expect(try CollectorPackage(target).digest == package.digest)
    try setVersion("99.0.0")
    #expect(throws: ConnectionFailure.self) { try package.install(at: target, previous: nil) }
    try setVersion("0.2.0")
    try Data("custom".utf8).write(to: target.appending(path: "popup/popup.js"))
    #expect(throws: ConnectionFailure.self) { try package.install(at: target, previous: old.digest) }
    try Data().write(to: target.appending(path: "personal.txt"))
    #expect(throws: ConnectionFailure.self) { try package.install(at: target, previous: nil) }
    #expect(fm.fileExists(atPath: target.appending(path: "personal.txt").path))
    let link = tmp.appending(path: "link")
    try fm.createSymbolicLink(at: link, withDestinationURL: target)
    #expect(throws: ConnectionFailure.self) { try package.install(at: link, previous: nil) }
}
