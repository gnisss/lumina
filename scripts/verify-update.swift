import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else { exit(2) }
let key = try String(contentsOfFile: "macos/Resources/UpdatePublicKey.txt", encoding: .utf8)
guard let raw = Data(base64Encoded: key.trimmingCharacters(in: .whitespacesAndNewlines)) else { exit(2) }
let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
let digest = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe))
let signature = try Data(contentsOf: URL(fileURLWithPath: args[2]))
guard publicKey.isValidSignature(signature, for: Data(digest)) else {
    print("更新签名不匹配，已停止发布。")
    exit(1)
}
