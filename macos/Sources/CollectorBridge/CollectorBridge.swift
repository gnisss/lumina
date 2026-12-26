import CryptoKit
import Foundation

/// Only a verified destination and the allowed extension origins are persisted.
/// The browser receives the current credential via its native messaging pipe.
public struct CollectorBridge: Codable, Equatable, Sendable {
    public static let name = "com.lumina.collector"
    public static let support = URL.applicationSupportDirectory.appending(path: "Lumina")
    public static let file = support.appending(path: "CollectorTarget.json")
    public let origins: [String]
    public let baseUrl: String
    public let libraryID: String
    public let rootHash: String
    public let label: String
    public let mode: String
    let connection: UUID?
    let credentialPath: String?

    public static func origin(_ folder: URL) -> String {
        let hash = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8))
        let id = hash.prefix(16).flatMap { [97 + ($0 >> 4), 97 + ($0 & 15)] }
        return "chrome-extension://" + String(decoding: id, as: UTF8.self) + "/"
    }

    public init(origins: [String], baseUrl: String, root: String, mode: String,
                label: String, connection: UUID?, credentialPath: String?) {
        self.origins = origins.sorted()
        self.baseUrl = baseUrl
        self.mode = mode
        self.label = label
        self.connection = connection
        self.credentialPath = credentialPath
        self.rootHash = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        let identity = (credentialPath == nil ? baseUrl : mode) + "|" + root
        self.libraryID = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    public static func persist(_ bytes: Data, at url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? Data(contentsOf: url)) == bytes,
           (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) == 0o600 { return }
        let tmp = dir.appending(path: UUID().uuidString)
        guard fm.createFile(atPath: tmp.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(tmp.path, url.path) != 0 {
            try? fm.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private struct Book: Decodable {
        struct Entry: Decodable { let id: UUID; let address, token: String }
        let hostedID, remoteID: UUID?
        let entries: [Entry]
    }

    public func response(origin: String, request: Data, support: URL = Self.support) throws -> [String:String] {
        guard origins.contains(origin),
              try JSONDecoder().decode([String:String].self, from: request) == ["action":"current"] else {
            throw CocoaError(.fileReadNoPermission)
        }
        let bookURL = support.appending(path: "connections.json")
        let book = FileManager.default.fileExists(atPath: bookURL.path)
            ? try JSONDecoder().decode(Book.self, from: Data(contentsOf: bookURL)) : nil
        let key: String
        if let credentialPath {
            guard book?.remoteID == nil, book?.hostedID == connection,
                  URL(string: baseUrl)?.host == "127.0.0.1" else { throw CocoaError(.fileReadCorruptFile) }
            if connection == nil, let local = UserDefaults(suiteName: "com.lumina.app")?.string(forKey: "lumina.server.token"),
               !local.isEmpty {
                key = local
            } else {
                key = try String(contentsOf: URL(filePath: credentialPath).appending(path: ".lumina/api_token"), encoding: .utf8)
            }
        } else {
            guard let connection, book?.remoteID == connection,
                  let entry = book?.entries.first(where: { $0.id == connection && $0.address == baseUrl })
            else { throw CocoaError(.fileReadCorruptFile) }
            key = entry.token
        }
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return ["baseUrl":baseUrl, "token":token, "label":label, "mode":mode, "rootHash":rootHash, "libraryID":libraryID]
    }
}
