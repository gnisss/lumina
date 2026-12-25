import CryptoKit
import Foundation
import Security

struct UpdateError: LocalizedError {
    let errorDescription: String?
    let missingManifest: Bool
    init(_ message: String, missingManifest: Bool = false) {
        errorDescription = message
        self.missingManifest = missingManifest
    }
}

struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let state: String
        let size: Int
        let digest: String?
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let body: String?
    let assets: [Asset]

    struct Update: Sendable {
        let version: String
        let notes: String
        let image: Asset
        let signature: Asset
    }

    static func numbers(_ version: String) throws -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in Int(part).map { $0 >= 0 && String($0) == part } == true }) else {
            throw UpdateError("无法识别版本号。")
        }
        return parts.compactMap { Int($0) }
    }

    func update(from installed: String) throws -> Update? {
        guard !draft, !prerelease else { return nil }
        let version = String(tag_name.dropFirst(tag_name.hasPrefix("v") ? 1 : 0))
        guard try Self.numbers(installed).lexicographicallyPrecedes(Self.numbers(version)) else { return nil }
        let filename = "Lumina-\(version)-arm64.dmg"
        let ready = assets.filter { $0.state == "uploaded" }
        guard let image = ready.first(where: { $0.name == filename }),
              (1...1_073_741_824).contains(image.size),
              image.digest?.hasPrefix("sha256:") == true, image.digest?.count == 71,
              let sig = ready.first(where: { $0.name == filename + ".sig" }), sig.size == 64 else {
            throw UpdateError("发现 \(version)，安装包或签名尚未就绪，稍后将重新检查。")
        }
        return Update(version: version, notes: String((body ?? "").prefix(5000)), image: image, signature: sig)
    }

    static func verify(image: URL, asset: Asset, signature: Data, publicKey: Data) throws {
        let data = try Data(contentsOf: image, options: .mappedIfSafe)
        let hash = Data(SHA256.hash(data: data))
        guard data.count == asset.size, "sha256:" + hash.map({ String(format: "%02x", $0) }).joined() == asset.digest,
              try Curve25519.Signing.PublicKey(rawRepresentation: publicKey).isValidSignature(signature, for: hash)
        else { throw UpdateError("安装包校验失败，已停止更新。") }
    }
}

// Only an explicit user action may delete a credential saved by 0.2.1–0.2.4.
enum LegacyUpdateCredential {
    static func remove() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.lumina.app.updates",
            kSecAttrAccount as String: "github.com/gnisss/lumina"
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw UpdateError("无法从本机钥匙串移除旧版 GitHub 令牌。")
        }
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let progress: @Sendable (Double) -> Void
    let size: Int
    init(size: Int, progress: @escaping @Sendable (Double) -> Void) {
        self.size = size
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https", let host = url.host,
              host.hasSuffix(".githubusercontent.com") ||
              (host == "github.com" && url.path.hasPrefix("/gnisss/lumina/releases/download/"))
        else { completionHandler(nil); return }
        // GitHub redirects release assets to its CDN using a signed URL.
        completionHandler(URLRequest(url: url))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > size { downloadTask.cancel() }
        if size > 1_000_000 { progress(min(1, Double(totalBytesWritten) / Double(size))) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

struct GitHubSource: Sendable {
    private static let releases = "https://github.com/gnisss/lumina/releases/"
    static func request(for asset: GitHubRelease.Asset?, version: String = "", api: Bool = false) -> URLRequest {
        let url: String
        if let asset {
            // Both fields have already passed the strict version and filename checks in update(from:).
            url = releases + "download/v\(version)/\(asset.name)"
        } else if api {
            url = "https://api.github.com/repos/gnisss/lumina/releases/latest"
        } else {
            url = releases + "latest/download/Lumina-update.json"
        }
        return URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData)
    }

    func latest() async throws -> GitHubRelease {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        // A shared connection can exhaust the anonymous REST quota. Use the
        // release attachment first, falling back for older releases without it.
        do { try await download(Self.request(for: nil), to: file) }
        catch let error as UpdateError where error.missingManifest {
            try await download(Self.request(for: nil, api: true), to: file)
        }
        return try JSONDecoder().decode(GitHubRelease.self, from: Data(contentsOf: file))
    }

    func fetch(_ asset: GitHubRelease.Asset, version: String, to file: URL,
               progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await download(Self.request(for: asset, version: version), to: file,
                           expectedSize: asset.size, progress: progress)
    }

    private func download(_ request: URLRequest, to file: URL, expectedSize: Int? = nil,
                          progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let limit = expectedSize ?? 2_000_000
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = expectedSize == nil ? 30 : 1800
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        // Request a fresh signed link after a dropped CDN connection.
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let delegate = DownloadDelegate(size: limit, progress: progress)
                let (temp, response) = try await session.download(for: request, delegate: delegate)
                guard let http = response as? HTTPURLResponse else {
                    throw UpdateError("未收到有效的更新响应。")
                }
                switch http.statusCode {
                case 200: break
                case 404 where request.url?.lastPathComponent == "Lumina-update.json":
                    throw UpdateError("公开更新清单尚未发布。", missingManifest: true)
                case 429,
                     403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0":
                    throw UpdateError("GitHub 请求次数已达上限，请稍后再试。")
                default:
                    throw UpdateError("无法获取更新（HTTP \(http.statusCode)），请稍后再试。")
                }
                try FileManager.default.moveItem(at: temp, to: file)
                break
            } catch let error as URLError where expectedSize != nil && attempt < 2
                && [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(error.code) {
                try Task.checkCancellation()
                progress(0)
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= limit, expectedSize == nil || bytes == limit else {
            throw UpdateError("GitHub 返回的文件不完整，请重新检查更新。")
        }
    }
}
