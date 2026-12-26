import Foundation

private final class DirectRequest: NSObject, URLSessionTaskDelegate {
    private let progressHandler: (@Sendable (Double) -> Void)?

    init(progress: (@Sendable (Double) -> Void)? = nil) {
        progressHandler = progress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        progressHandler?(min(1, max(0, Double(totalBytesSent) / Double(totalBytesExpectedToSend))))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LuminaClient: Sendable {
    private static let session = URLSession(configuration: .ephemeral, delegate: DirectRequest(), delegateQueue: nil)
    let baseURL: URL
    let token: String

    struct Delta: Decodable, Sendable {
        let items: [ServerAsset]
        let removed: [String]
        let folders: [FolderEntry]
    }

    struct ServerHealth: Decodable, Sendable {
        let ok: Bool
        let service: String
        let version: String
        let activeVideoJobs: Int?
        let totalAssets: Int
        let libraryRoot: String
        let cacheDir: String?
        let vlmModel: String
        let librarySignature: String?
        let revision: String?
        let delta: Delta?

        enum CodingKeys: String, CodingKey {
            case ok, service, revision, delta
            case version
            case activeVideoJobs = "active_video_jobs"
            case totalAssets = "total_assets"
            case libraryRoot = "library_root"
            case cacheDir = "cache_dir"
            case vlmModel = "vlm_model"
            case librarySignature = "library_signature"
        }
    }

    struct SearchEnvelope: Decodable, Sendable {
        let count: Int
        let items: [ServerAsset]
    }

    struct ReindexEnvelope: Decodable, Sendable {
        let indexed: Int
    }

    struct ServerSwatch: Decodable, Sendable {
        let hex: String
        let ratio: Double
    }

    struct ServerAsset: Decodable, Sendable {
        let id: String
        let filename: String
        let ext: String
        let kind: String
        let width: Int
        let height: Int
        let fileSize: UInt64
        let contentHash: String?
        let externalPath: String?
        let externalOwner: String?
        let addedAt: String?
        let modifiedAt: String?
        let durationMs: UInt64?
        let fps: Double?
        let tags: [String]
        let folders: [String]
        let rating: Int
        let favorite: Bool?
        let notes: String
        let sourceURL: String?
        let pageURL: String?
        let ocrText: String
        let aiCaption: String
        let colors: [ServerSwatch]

        enum CodingKeys: String, CodingKey {
            case id, filename, ext, kind, width, height, fps, tags, folders, rating, favorite, notes, colors
            case addedAt = "added_at"
            case modifiedAt = "modified_at"
            case fileSize = "file_size"
            case contentHash = "content_hash"
            case externalPath = "external_path"
            case externalOwner = "external_owner"
            case durationMs = "duration_ms"
            case sourceURL = "source_url"
            case pageURL = "page_url"
            case ocrText = "ocr_text"
            case aiCaption = "ai_caption"
        }
    }

    struct PatchBody: Encodable, Sendable {
        var addTags: [String]?
        var removeTags: [String]?
        var setFolders: [String]?
        var addExistingFolder: String?
        var setAICaption: String?
        var setNotes: String?
        var setRating: Int?
        var setFavorite: Bool?

        enum CodingKeys: String, CodingKey {
            case addTags = "add_tags"
            case removeTags = "remove_tags"
            case setFolders = "set_folders"
            case addExistingFolder = "add_existing_folder"
            case setAICaption = "set_ai_caption"
            case setNotes = "set_notes"
            case setRating = "set_rating"
            case setFavorite = "set_favorite"
        }
    }

    struct PatchEnvelope: Decodable, Sendable {
        let asset: ServerAsset
    }

    struct Recognition: Decodable, Sendable {
        let asset: ServerAsset
        let changed: Bool
    }

    struct ImportEnvelope: Decodable, Sendable {
        let id: String
        let filename: String
        let status: String
        let duplicateOf: String?

        enum CodingKeys: String, CodingKey {
            case id, filename, status
            case duplicateOf = "duplicate_of"
        }
    }

    struct UndoEnvelope: Decodable, Sendable {
        let undone: String?
    }

    struct FolderEntry: Decodable, Sendable {
        let name: String
        let count: Int
    }

    struct FoldersEnvelope: Decodable, Sendable {
        let folders: [FolderEntry]
    }

    struct AgentConfigInfo: Decodable, Sendable {
        let endpoint: String
        let model: String
        let `protocol`: String
        let timeoutSecs: UInt64
        let hasAPIKey: Bool
        let apiKeyMasked: String
        let chatEndpoint: String
        let modelsEndpoint: String

        enum CodingKeys: String, CodingKey {
            case endpoint, model, `protocol`
            case timeoutSecs = "timeout_secs"
            case hasAPIKey = "has_api_key"
            case apiKeyMasked = "api_key_masked"
            case chatEndpoint = "chat_endpoint"
            case modelsEndpoint = "models_endpoint"
        }
    }

    struct AgentConfigUpdate: Encodable, Sendable {
        var endpoint: String
        var model: String
        var `protocol`: String?
        var apiKey: String?
        var clearAPIKey: Bool?

        enum CodingKeys: String, CodingKey {
            case endpoint, model, `protocol`
            case apiKey = "api_key"
            case clearAPIKey = "clear_api_key"
        }
    }

    struct AgentModelsQuery: Encodable, Sendable {
        var endpoint: String?
        var `protocol`: String?
        var apiKey: String?
        var clearAPIKey: Bool

        enum CodingKeys: String, CodingKey {
            case endpoint, `protocol`
            case clearAPIKey = "clear_api_key"
            case apiKey = "api_key"
        }
    }

    struct AgentModelsResult: Decodable, Sendable {
        let count: Int
        let models: [String]
        let `protocol`: String
        let modelsEndpoint: String

        enum CodingKeys: String, CodingKey {
            case count, models, `protocol`
            case modelsEndpoint = "models_endpoint"
        }
    }

    enum ClientError: LocalizedError, Sendable {
        case badStatus(Int, String)
        case invalidURL

        var errorDescription: String? {
            switch self {
            case .badStatus(401, _): "API Token 无效，请在连接设置中填写正确的 Token"
            case .badStatus(300...399, _): "服务返回重定向，请填写最终访问地址"
            case .badStatus(403, _): "访问被拒绝，请检查权限"
            case .badStatus(404, _): "接口不存在，请核对服务地址和代理路径"
            case .badStatus(let code, let body): body.isEmpty ? "HTTP \(code)" : body
            case .invalidURL: "服务地址无效"
            }
        }
    }

    func health(since: String? = nil, signature: String? = nil) async throws -> ServerHealth {
        let query = since.map { [URLQueryItem(name: "since", value: $0), URLQueryItem(name: "signature", value: signature)] } ?? []
        let health: ServerHealth = try await request(path: "api/v1/health", queryItems: query, method: "GET")
        guard health.ok, health.service == "lumina-server" else {
            throw ClientError.badStatus(0, "目标不是可用的 Lumina 服务")
        }
        return health
    }

    func reindex() async throws -> Int {
        let result: ReindexEnvelope = try await request(path: "api/v1/reindex", method: "POST")
        return result.indexed
    }

    func verify(expectedRoot: String? = nil) async throws -> String {
        let start = Date()
        let info = try await health()
        if let expectedRoot, !ServerManager.sameDirectory(expectedRoot, info.libraryRoot) {
            throw ConnectionFailure("正在运行的服务使用了其他目录，当前选择尚未生效")
        }
        async let folders = listFolders()
        let _: SearchEnvelope = try await request(path: "api/v1/search",
            queryItems: [URLQueryItem(name: "limit", value: "1")], method: "GET")
        let count = try await folders.count
        return "验证通过 · \(info.totalAssets) 条素材 · \(count) 个分类 · \(Int(-start.timeIntervalSinceNow * 1000)) ms"
    }

    struct Snapshot: Sendable {
        let health: ServerHealth
        let items: [ServerAsset]
        let folders: [FolderEntry]
    }

    func loadLibrary() async throws -> Snapshot {
        let info = try await health()
        async let folders = listFolders()
        return try await Snapshot(health: info, items: search(), folders: folders)
    }

    func upload(
        _ file: URL, folder: String? = nil, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ImportEnvelope {
        try await upload(.file(file), filename: file.lastPathComponent, folder: folder, progress: progress)
    }

    func upload(
        data: Data, filename: String, folder: String? = nil, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ImportEnvelope {
        try await upload(.bytes(data), filename: filename, folder: folder, progress: progress)
    }

    private enum UploadSource { case file(URL), bytes(Data) }

    private func upload(
        _ source: UploadSource, filename: String, folder: String?, progress: (@Sendable (Double) -> Void)?
    ) async throws -> ImportEnvelope {
        var queryItems = [URLQueryItem(name: "filename", value: filename)]
        if let folder, !folder.isEmpty { queryItems.append(URLQueryItem(name: "folder", value: folder)) }
        var req = try makeRequest(path: "api/v1/upload", queryItems: queryItems, method: "POST")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let delegate = DirectRequest(progress: progress)
        let (data, response) = switch source {
        case .file(let file): try await Self.session.upload(for: req, fromFile: file, delegate: delegate)
        case .bytes(let bytes): try await Self.session.upload(for: req, from: bytes, delegate: delegate)
        }
        try validate(response: response, data: data)
        return try JSONDecoder().decode(ImportEnvelope.self, from: data)
    }

    struct SharedClip: Codable, Sendable {
        let media_url: String
        let candidate_urls: [String]
        let type: String?
    }

    struct VideoStatus: Decodable, Sendable {
        let stage: String
        let bytes: Int64?
        let total: Int64?
        let data: ImportEnvelope?
        let error: String?
    }

    func startVideo(url: String, folder: String?, autoTag: Bool, library: String) async throws -> String {
        struct Body: Encodable {
            let url: String
            let folder: String?
            let auto_tag: Bool
        }
        struct Job: Decodable { let id: String }
        let body = try JSONEncoder().encode(Body(url: url, folder: folder, auto_tag: autoTag))
        let job: Job = try await request(path: "api/v1/videos", method: "POST", body: body,
                                         timeout: 25, library: library)
        guard job.id.range(of: "^[0-9A-Z]{26}$", options: .regularExpression) != nil else {
            throw ConnectionFailure("视频任务编号无效")
        }
        return job.id
    }

    func videoStatus(_ id: String, library: String) async throws -> VideoStatus {
        try await request(path: "api/v1/videos/\(id)", method: "GET", library: library)
    }

    func ingestRemote(mediaURL: URL, sourceURL: URL? = nil, pageURL: URL? = nil, folder: String? = nil,
                      candidates: [String]? = nil, site: String? = nil, autoTag: Bool? = nil,
                      library: String? = nil) async throws -> ImportEnvelope {
        struct IngestBody: Encodable {
            let media_url: String
            let source_url: String?
            let page_url: String?
            let folder: String?
            let candidate_urls: [String]?
            let site: String?
            let auto_tag: Bool?
        }
        let body = try JSONEncoder().encode(IngestBody(
            media_url: mediaURL.absoluteString, source_url: sourceURL?.absoluteString,
            page_url: pageURL?.absoluteString, folder: folder?.isEmpty == false ? folder : nil,
            candidate_urls: candidates, site: site, auto_tag: autoTag
        ))
        return try await request(path: "api/v1/ingest", method: "POST", body: body, library: library)
    }

    func search() async throws -> [ServerAsset] {
        let pageSize = 1000
        var assets: [ServerAsset] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page: SearchEnvelope = try await request(
                path: "api/v1/search",
                queryItems: [
                    URLQueryItem(name: "limit", value: String(pageSize)),
                    URLQueryItem(name: "offset", value: String(offset))
                ],
                method: "GET"
            )
            let previousCount = assets.count
            for item in page.items where seen.insert(item.id).inserted {
                assets.append(item)
            }
            if page.items.count < pageSize { return assets }
            guard assets.count > previousCount else { throw ClientError.badStatus(0, "素材分页未推进") }
            offset += page.items.count
        }
    }

    static let deviceID: String = {
        let key = "lumina.external.device"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    func importLocal(path: String, folder: String? = nil, preserveOriginal: Bool = false) async throws -> ImportEnvelope {
        struct LocalImportBody: Encodable {
            let path: String
            let folder: String?
            let preserveOriginal: Bool
            let externalOwner: String?
            enum CodingKeys: String, CodingKey {
                case path, folder
                case preserveOriginal = "preserve_original"
                case externalOwner = "external_owner"
            }
        }
        let data = try JSONEncoder().encode(LocalImportBody(
            path: path, folder: folder?.isEmpty == false ? folder : nil, preserveOriginal: preserveOriginal,
            externalOwner: preserveOriginal ? Self.deviceID : nil
        ))
        return try await request(path: "api/v1/import", method: "POST", body: data)
    }

    func migrateAsset(id: String, sourceURL: URL, expectedHash: String) async throws -> ServerAsset {
        struct Receipt: Decodable {
            let asset: ServerAsset
            let migrated: Bool
            let verified_hash: String?
        }
        var req = try makeRequest(path: "api/v1/assets/\(id)/migrate",
                                  queryItems: [URLQueryItem(name: "owner", value: Self.deviceID)], method: "POST")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.session.upload(for: req, fromFile: sourceURL)
        try validate(response: response, data: data)
        let result = try JSONDecoder().decode(Receipt.self, from: data)
        guard result.migrated, result.asset.id == id, result.asset.externalPath == nil,
              result.verified_hash == expectedHash, result.asset.contentHash == expectedHash else {
            throw ConnectionFailure("未收到匹配的迁移校验结果，已保留原件，请刷新并核对服务版本")
        }
        return result.asset
    }

    func patchAsset(id: String, patch: PatchBody) async throws -> ServerAsset {
        let data = try JSONEncoder().encode(patch)
        let envelope: PatchEnvelope = try await request(
            path: "api/v1/assets/\(id)",
            method: "PATCH",
            body: data
        )
        if let favorite = patch.setFavorite, (envelope.asset.favorite ?? false) != favorite {
            throw ConnectionFailure("当前素材库服务不支持收藏，请更新服务端")
        }
        return envelope.asset
    }

    func deleteAsset(id: String) async throws {
        let req = try makeRequest(path: "api/v1/assets/\(id)", method: "DELETE")
        let (data, response) = try await Self.session.data(for: req)
        try validate(response: response, data: data)
    }

    func recognize(assetID: String, batchID: String, video: Bool = false) async throws -> Recognition {
        try await request(path: "api/v1/assets/\(assetID)/agent-tag", method: "POST",
                          body: JSONEncoder().encode(["batch_id": batchID]), timeout: video ? 1800 : nil)
    }

    func undoLast() async throws -> String? {
        let envelope: UndoEnvelope = try await request(path: "api/v1/undo", method: "POST")
        return envelope.undone
    }

    func listFolders() async throws -> [FolderEntry] {
        let envelope: FoldersEnvelope = try await request(path: "api/v1/folders", method: "GET")
        return envelope.folders
    }

    func changeFolder(from old: String?, to new: String?) async throws -> [FolderEntry] {
        let (suffix, fields): (String, [String: String]) = switch (old, new) {
        case let (old?, new?): ("/rename", ["old_name": old, "new_name": new])
        case let (old?, nil): ("/delete", ["name": old])
        case let (nil, new?): ("", ["name": new])
        default: ("", [:])
        }
        let envelope: FoldersEnvelope = try await request(
            path: "api/v1/folders" + suffix, method: "POST", body: JSONEncoder().encode(fields)
        )
        return envelope.folders
    }

    func getAgentConfig() async throws -> AgentConfigInfo {
        try await request(path: "api/v1/agent/config", method: "GET")
    }

    func updateAgentConfig(_ update: AgentConfigUpdate) async throws -> AgentConfigInfo {
        let data = try JSONEncoder().encode(update)
        return try await request(path: "api/v1/agent/config", method: "POST", body: data)
    }

    func fetchAgentModels(endpoint: String?, protocolName: String?, apiKey: String?, clearAPIKey: Bool) async throws -> AgentModelsResult {
        let body = AgentModelsQuery(endpoint: endpoint, protocol: protocolName, apiKey: apiKey, clearAPIKey: clearAPIKey)
        let data = try JSONEncoder().encode(body)
        return try await request(path: "api/v1/agent/models", method: "POST", body: data)
    }

    func mediaData(assetID: String, original: Bool = false) async throws -> Data {
        let route = original ? "file" : "thumbnail"
        let req = try makeRequest(path: "api/v1/assets/\(assetID)/\(route)", method: "GET")
        let (data, response) = try await Self.session.data(for: req)
        try validate(response: response, data: data)
        return data
    }

    func downloadMedia(assetID: String, original: Bool = false, to destination: URL) async throws -> URL {
        let route = original ? "file" : "thumbnail"
        let req = try makeRequest(path: "api/v1/assets/\(assetID)/\(route)", method: "GET")
        let (temporary, response) = try await Self.session.download(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.badStatus(0, "无效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let data = try? Data(contentsOf: temporary)
            try validate(response: response, data: data ?? Data())
            throw ClientError.badStatus(http.statusCode, "下载失败")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    private func makeRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        body: Data? = nil
    ) throws -> URLRequest {
        let endpoint = baseURL.appending(path: path)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
            // Form-style query decoders treat an unescaped plus sign as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else {
            throw ClientError.invalidURL
        }
        let timeout: TimeInterval = switch path {
        case "api/v1/reindex", "api/v1/ingest", "api/v1/upload", "api/v1/import", "api/v1/folders/delete", "api/v1/folders/rename": 600
        case let route where route.hasSuffix("/migrate"): 600
        case let route where route.hasSuffix("/file") || route.hasSuffix("/thumbnail"): 120
        case "api/v1/agent/models": 25
        case let route where route.hasSuffix("/agent-tag"): 400
        default: 15
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return req
    }

    private func request<T: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        library: String? = nil
    ) async throws -> T {
        var req = try makeRequest(path: path, queryItems: queryItems, method: method, body: body)
        if let timeout { req.timeoutInterval = timeout }
        if let library { req.setValue(library, forHTTPHeaderField: "X-Lumina-Library") }
        let (data, response) = try await Self.session.data(for: req)
        try validate(response: response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.badStatus(0, "无效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw ClientError.badStatus(http.statusCode, message)
        }
    }
}
