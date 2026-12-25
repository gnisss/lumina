import CryptoKit
import Foundation

// Run once on the release Mac with --init. Never put the private key in the project.
let directory = URL.homeDirectory.appending(path: "Library/Application Support/LuminaRelease")
let keyURL = directory.appending(path: "update.key")
let files = FileManager.default
let argument = CommandLine.arguments.dropFirst().first ?? ""
if argument == "--init" {
    try files.createDirectory(at: directory, withIntermediateDirectories: true,
                              attributes: [.posixPermissions: 0o700])
    if !files.fileExists(atPath: keyURL.path) {
        let key = Curve25519.Signing.PrivateKey()
        try key.rawRepresentation.write(to: keyURL, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    }
}
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: keyURL))
let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
if argument == "--init" {
    print(publicKey)
} else {
    guard argument.hasSuffix(".dmg"), CommandLine.arguments.last == publicKey else {
        print("发布密钥与 Lumina 内置公钥不匹配")
        exit(1)
    }
    let dmg = URL(fileURLWithPath: argument)
    let digest = SHA256.hash(data: try Data(contentsOf: dmg, options: .mappedIfSafe))
    let signature = try key.signature(for: Data(digest))
    try signature.write(to: dmg.appendingPathExtension("sig"), options: .atomic)
}
