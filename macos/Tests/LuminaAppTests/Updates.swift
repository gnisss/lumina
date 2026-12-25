import CryptoKit
import Foundation
import Testing
@testable import LuminaApp

private let image = GitHubRelease.Asset(name: "Lumina-0.10.0-arm64.dmg", state: "uploaded", size: 20,
                                       digest: "sha256:" + String(repeating: "1", count: 64))
private let signature = GitHubRelease.Asset(name: image.name + ".sig", state: "uploaded", size: 64, digest: nil)

@Test func releaseSelection() throws {
    let release = GitHubRelease(tag_name: "v0.10.0", draft: false, prerelease: false, body: nil, assets: [signature, image])
    #expect(try release.update(from: "0.9.9")?.version == "0.10.0")
    #expect(try release.update(from: "0.10.0") == nil)
    #expect(try release.update(from: "1.0.0") == nil)
    for version in ["", "1..2", "../1.2.3", "0.1.2-rc", "01.2.3", "0.-1.4", "1.2.3.4"] {
        #expect(throws: UpdateError.self) { try GitHubRelease.numbers(version) }
    }
}

@Test func ignoreUnpublishedOrIncompleteReleases() throws {
    for draft in [true, false] {
        let release = GitHubRelease(tag_name: "v0.10.0", draft: draft, prerelease: !draft, body: nil, assets: [image, signature])
        #expect(try release.update(from: "0.2.1") == nil)
    }
    for assets in [[image], [signature], []] {
        let release = GitHubRelease(tag_name: "v0.10.0", draft: false, prerelease: false, body: nil, assets: assets)
        #expect(throws: UpdateError.self) { try release.update(from: "0.2.1") }
    }
}

@Test func verifyPublisherAndFile() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let bytes = Data("test".utf8)
    try bytes.write(to: file)
    let key = Curve25519.Signing.PrivateKey()
    let digest = Data(SHA256.hash(data: bytes))
    let sig = try key.signature(for: digest)
    let asset = GitHubRelease.Asset(name: "test", state: "uploaded", size: bytes.count,
                                    digest: "sha256:" + digest.map { String(format: "%02x", $0) }.joined())
    let pub = key.publicKey.rawRepresentation
    try GitHubRelease.verify(image: file, asset: asset, signature: sig, publicKey: pub)
    #expect(throws: UpdateError.self) {
        try GitHubRelease.verify(image: file, asset: asset, signature: sig,
                                 publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
    }
    try Data("Test".utf8).write(to: file)
    #expect(throws: UpdateError.self) {
        try GitHubRelease.verify(image: file, asset: asset, signature: sig, publicKey: pub)
    }
}

@Test func publicUpdateRequests() {
    let manifest = GitHubSource.request(for: nil)
    #expect(manifest.url?.path == "/gnisss/lumina/releases/latest/download/Lumina-update.json")
    let fallback = GitHubSource.request(for: nil, api: true)
    #expect(fallback.url?.host == "api.github.com")
    for asset in [image, signature] {
        let request = GitHubSource.request(for: asset, version: "0.10.0")
        #expect(request.url?.path == "/gnisss/lumina/releases/download/v0.10.0/" + asset.name)
        for publicRequest in [manifest, fallback, request] {
            #expect(publicRequest.url?.scheme == "https")
            #expect(publicRequest.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }
}
