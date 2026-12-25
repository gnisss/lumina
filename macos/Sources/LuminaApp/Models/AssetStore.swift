import AppKit
import AVFoundation
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

private actor ThumbnailPermitPool {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
        active += 1
    }

    func release() {
        active = max(0, active - 1)
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        }
    }
}

enum MediaKind: String, Codable, CaseIterable, Sendable {
    case image
    case video
    case animatedImage = "animated_image"
    case other

    var label: String {
        switch self {
        case .image: "图片"
        case .video: "视频"
        case .animatedImage: "动图"
        case .other: "其他"
        }
    }

    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .animatedImage: "sparkles.rectangle.stack"
        case .other: "doc"
        }
    }
}

struct ColorSwatch: Identifiable, Hashable, Sendable {
    let hex: String
    let ratio: Double

    var id: String { "\(hex)-\(Int((ratio * 1000).rounded()))" }

    var percentText: String {
        "\(Int((ratio * 100).rounded()))%"
    }

    var rgb: (r: Int, g: Int, b: Int)? {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        return (Int((value >> 16) & 0xFF), Int((value >> 8) & 0xFF), Int(value & 0xFF))
    }

    var normalizedHex: String {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        return cleaned.count == 6 ? "#\(cleaned)" : hex.uppercased()
    }

    var rgbString: String {
        guard let rgb else { return normalizedHex }
        return "rgb(\(rgb.r), \(rgb.g), \(rgb.b))"
    }

    var hslString: String {
        guard let rgb else { return normalizedHex }
        let r = Double(rgb.r) / 255.0
        let g = Double(rgb.g) / 255.0
        let b = Double(rgb.b) / 255.0
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0
        let s: Double = delta == 0 ? 0 : delta / (1.0 - abs(2.0 * l - 1.0))
        let h: Double
        if delta == 0 {
            h = 0
        } else if maxC == r {
            h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
        } else if maxC == g {
            h = 60.0 * (((b - r) / delta) + 2.0)
        } else {
            h = 60.0 * (((r - g) / delta) + 4.0)
        }
        let deg = Int(((h < 0 ? h + 360.0 : h)).rounded()) % 360
        return "hsl(\(deg), \(Int((s * 100).rounded()))%, \(Int((l * 100).rounded()))%)"
    }

    var swiftUIColor: Color {
        guard let rgb else { return .secondary }
        return Color(red: Double(rgb.r) / 255.0, green: Double(rgb.g) / 255.0, blue: Double(rgb.b) / 255.0)
    }

    func isClose(to otherHex: String) -> Bool {
        let target = ColorSwatch(hex: otherHex, ratio: 0).rgb
        guard let a = rgb, let b = target else { return false }
        let dr = a.r - b.r
        let dg = a.g - b.g
        let db = a.b - b.b
        return dr * dr + dg * dg + db * db <= 48 * 48 * 3
    }
}

enum PaletteCopyFormat: String, CaseIterable, Identifiable, Sendable {
    case summary = "HEX + 占比"
    case hexList = "仅 HEX 列表"
    case rgbList = "RGB + 占比"
    case cssVariables = "CSS Variables"
    case json = "JSON"
    case prompt = "提示词配色"

    var id: String { rawValue }

    func format(_ swatches: [ColorSwatch]) -> String {
        switch self {
        case .summary:
            return swatches.map { "\($0.normalizedHex) (\($0.percentText))" }.joined(separator: " · ")
        case .hexList:
            return swatches.map(\.normalizedHex).joined(separator: ", ")
        case .rgbList:
            return swatches.map { "\($0.rgbString) (\($0.percentText))" }.joined(separator: "\n")
        case .cssVariables:
            let lines = swatches.enumerated().map { idx, s in
                "  --color-\(idx + 1): \(s.normalizedHex); /* \(s.percentText) */"
            }
            return (":root {\n" + lines.joined(separator: "\n") + "\n}")
        case .json:
            let items = swatches.map { s -> String in
                let ratioStr = String(format: "%.4f", s.ratio)
                let rgbStr = s.rgb.map { "[\($0.r),\($0.g),\($0.b)]" } ?? "null"
                return "  {\"hex\":\"\(s.normalizedHex)\",\"ratio\":\(ratioStr),\"rgb\":\(rgbStr)}"
            }
            return "[\n" + items.joined(separator: ",\n") + "\n]"
        case .prompt:
            let list = swatches.map { "\($0.normalizedHex) (\($0.percentText))" }.joined(separator: ", ")
            return "Color palette: \(list)"
        }
    }
}

struct InspirationAsset: Identifiable, Hashable, Sendable {
    let id: String
    var filename: String
    var kind: MediaKind
    var width: Int
    var height: Int
    var durationSeconds: Double?
    var tags: [String]
    var folders: [String]
    var rating: Int
    var notes: String
    var sourceURL: String?
    var pageURL: String?
    var aiCaption: String
    var ocrText = ""
    var colors: [ColorSwatch]
    var localURL: URL?
    var externalPath: String?
    var fileSize: UInt64 = 0
    var addedAt = Date.distantPast
    var modifiedAt = Date.distantPast

    var primaryFolder: String {
        folders.first ?? ""
    }

    var aspectRatio: Double {
        guard height > 0 else { return 1.5 }
        return Double(width) / Double(height)
    }

    var formattedDuration: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds >= 0 else { return nil }
        let total = Int(durationSeconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    init(
        id: String,
        filename: String,
        kind: MediaKind,
        width: Int,
        height: Int,
        durationSeconds: Double?,
        tags: [String],
        folders: [String],
        rating: Int,
        notes: String = "",
        sourceURL: String? = nil,
        pageURL: String? = nil,
        aiCaption: String,
        colors: [ColorSwatch],
        localURL: URL?,
        externalPath: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.kind = kind
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.tags = tags
        self.folders = folders
        self.rating = rating
        self.notes = notes
        self.sourceURL = sourceURL
        self.pageURL = pageURL
        self.aiCaption = aiCaption
        self.colors = colors
        self.localURL = localURL
        self.externalPath = externalPath
    }

    init(server asset: LuminaClient.ServerAsset, libraryRoot: String?) {
        let local: URL? = if let external = asset.externalPath, !external.isEmpty, libraryRoot != nil {
            URL(fileURLWithPath: external)
        } else {
            libraryRoot.map {
                URL(fileURLWithPath: $0, isDirectory: true)
                    .appending(path: "assets/\(asset.id)/\(asset.filename)")
            }
        }
        self.init(
            id: asset.id,
            filename: asset.filename,
            kind: MediaKind(rawValue: asset.kind) ?? .other,
            width: asset.width,
            height: asset.height,
            durationSeconds: asset.durationMs.map { Double($0) / 1000.0 },
            tags: asset.tags,
            folders: asset.folders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            rating: asset.rating,
            notes: asset.notes,
            sourceURL: asset.sourceURL,
            pageURL: asset.pageURL,
            aiCaption: asset.aiCaption,
            colors: asset.colors.map { ColorSwatch(hex: $0.hex, ratio: $0.ratio) },
            localURL: local,
            externalPath: asset.externalPath
        )
        ocrText = asset.ocrText
        fileSize = asset.fileSize
        addedAt = Self.timestamp(asset.addedAt) ?? .distantPast
        modifiedAt = Self.timestamp(asset.modifiedAt) ?? addedAt
    }

    private static func timestamp(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: .iso8601))
    }
}

enum AssetSort: String, CaseIterable {
    case added = "添加时间", modified = "修改时间", name = "名称", rating = "评分", size = "文件大小"

    func precedes(_ a: InspirationAsset, _ b: InspirationAsset) -> Bool {
        switch self {
        case .name: a.filename.localizedStandardCompare(b.filename) == .orderedAscending
        case .added: a.addedAt < b.addedAt
        case .modified: a.modifiedAt < b.modifiedAt
        case .rating: a.rating < b.rating
        case .size: a.fileSize < b.fileSize
        }
    }
}

enum SidebarDestination: Hashable, Sendable {
    case all
    case untagged
    case videos
    case folder(String)
    case tag(String)
}

enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case server = "服务与目录"
    case agent = "Agent 模型"
    case updates = "软件更新"
    var id: String { rawValue }
}

struct AssetFacets {
    var videos = 0
    var untagged = 0
    var folderCounts: [String: Int] = [:]
    var tagCounts: [String: Int] = [:]
    let folders: [String]
    let tags: [String]

    init(_ assets: [InspirationAsset], customFolders: [String]) {
        for name in customFolders where !name.isEmpty { folderCounts[name] = 0 }
        for asset in assets {
            if asset.kind == .video { videos += 1 }
            if asset.tags.isEmpty { untagged += 1 }
            Self.count(asset.folders, in: &folderCounts)
            Self.count(asset.tags, in: &tagCounts)
        }
        folders = folderCounts.keys.sorted()
        tags = tagCounts.keys.sorted()
    }

    private static func count(_ values: [String], in counts: inout [String: Int]) {
        if values.count > 8 {
            for name in Set(values) where !name.isEmpty { counts[name, default: 0] += 1 }
        } else {
            for (i, name) in values.enumerated() where !name.isEmpty && !values[..<i].contains(name) {
                counts[name, default: 0] += 1
            }
        }
    }
}

@MainActor
@Observable
final class AssetStore {
    private static let maxUndoDepth = 50
    private static let portDefaultsKey = "lumina.server.port"
    private static let tokenDefaultsKey = "lumina.server.token"
    private static let cardWidthDefaultsKey = "lumina.grid.cardWidth"

    @ObservationIgnored private var cachedFacets: AssetFacets?
    @ObservationIgnored private var cachedResults: [InspirationAsset]?
    @ObservationIgnored private var searchableText: [String: String] = [:]
    @ObservationIgnored private var videoPreviewURLs: [String: URL] = [:]
    @ObservationIgnored private var reloadID = UUID()
    var assets: [InspirationAsset] = [] {
        didSet {
            cachedFacets = nil
            cachedResults = nil
            searchableText.removeAll(keepingCapacity: true)
        }
    }
    var customFolders: [String] = [] {
        didSet { cachedFacets = nil }
    }
    var pendingDeletion: [String] = []
    var selection: SidebarDestination = .all { didSet { cachedResults = nil } }

    var activeImportFolder: String? {
        guard case .folder(let name) = selection, !name.isEmpty else { return nil }
        return name
    }
    var selectedAssetID: String?
    var selectedAssetIDs: Set<String> = []
    var lastClickedAssetID: String?
    var previewAssetID: String?
    var showNewFolderSheet: Bool = false
    var newFolderAssignAssetIDs: [String] = []
    var renamingFolder: String?
    var cardWidth: Double = 220 {
        didSet {
            let clamped = min(460, max(100, cardWidth))
            if clamped != cardWidth {
                cardWidth = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.cardWidthDefaultsKey)
        }
    }
    /// Actual display aspect ratios (width / height) observed from decoded thumbnails,
    /// overriding missing (0×0) or EXIF-rotated server metadata.
    private(set) var resolvedAspectRatios: [String: Double] = [:]
    var searchQuery: String = "" { didSet { cachedResults = nil } }
    var sortField = AssetSort(rawValue: UserDefaults.standard.string(forKey: "lumina.sort.field") ?? "") ?? .added {
        didSet {
            cachedResults = nil
            UserDefaults.standard.set(sortField.rawValue, forKey: "lumina.sort.field")
            sortAscending = sortField == .name
        }
    }
    var sortAscending = UserDefaults.standard.bool(forKey: "lumina.sort.ascending") {
        didSet {
            cachedResults = nil
            UserDefaults.standard.set(sortAscending, forKey: "lumina.sort.ascending")
        }
    }
    var minRating: Int = 0 { didSet { cachedResults = nil } }
    var colorFilterHex: String? { didSet { cachedResults = nil } }
    private(set) var isTagging = false
    var taggingMessage: String?
    private(set) var failedTagIDs: [String] = []
    var agentButtonTitle: String {
        selectedAssetIDs.count > 1 ? "Agent 建议（\(selectedAssetIDs.count) 项）" : "Agent 建议"
    }
    var isConnected: Bool = false
    var showConnectionSheet: Bool = false
    var settingsTab: SettingsTab = .server
    var activeAgentModel: String = ""
    var statusBanner: String?
    private(set) var importProgress: Double?
    private(set) var importProgressLabel: String?

    var serverPort: Int
    var apiToken: String
    var libraryRoot: String?
    let serverManager = ServerManager()
    let updater = AppUpdater()
    private var migrations = 0

    func openUpdates(check: Bool = false) {
        settingsTab = .updates
        showConnectionSheet = true
        if check { updater.check() }
    }

    func requireIdleForUpdate() async throws {
        if await serverManager.probePort(serverPort) {
            let token = apiToken.isEmpty ? (serverManager.readTokenFromLibrary() ?? "") : apiToken
            let local = LuminaClient(baseURL: URL(string: "http://127.0.0.1:\(serverPort)")!, token: token)
            guard let health = try? await local.health() else {
                throw UpdateError("无法确认本机服务是否空闲，请检查连接后重试。")
            }
            guard (health.activeVideoJobs ?? 0) == 0 else {
                throw UpdateError("后台正在采集视频，请完成后再更新。")
            }
        }
        guard !isTagging, importProgress == nil, migrations == 0 else {
            throw UpdateError("正在处理素材，请完成后再更新。")
        }
    }

    var remote: LibraryConnection? { serverManager.connections.remote }
    var currentConnection: LibraryConnection? { remote ?? serverManager.connections.nas }
    var connectionName: String { currentConnection?.title ?? "本机服务" }
    var connectionStatus: String {
        if let currentConnection { return (isConnected ? "已连接 · " : "未连接 · ") + currentConnection.title }
        return serverManager.state.statusText
    }
    private var canEdit: Bool {
        if isConnected || (libraryRoot == nil && currentConnection == nil) { return true }
        statusBanner = "后台服务未连接，重新连接后才能保存修改"
        return false
    }

    private var didBootstrap = false
    private var undoStack: [[InspirationAsset]] = []
    private let thumbnailCache = NSCache<NSString, NSImage>()
    private let thumbnailPermitPool = ThumbnailPermitPool(limit: 8)
    @ObservationIgnored private var thumbnailTasks: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var autoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastObservedAssetCount: Int?
    @ObservationIgnored private var lastObservedLibrarySignature: String?

    var canUndo: Bool { !isTagging && (isConnected || !undoStack.isEmpty) }

    private var client: LuminaClient? {
        if let remote { return try? remote.remoteClient() }
        guard let url = URL(string: "http://127.0.0.1:\(serverPort)"),
              !apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return LuminaClient(baseURL: url, token: apiToken.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    init() {
        let savedPort = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
        self.serverPort = (1...65535).contains(savedPort) ? savedPort : 41590
        self.apiToken = UserDefaults.standard.string(forKey: Self.tokenDefaultsKey) ?? ""
        let savedWidth = UserDefaults.standard.double(forKey: Self.cardWidthDefaultsKey)
        if savedWidth > 0 {
            self.cardWidth = min(460, max(100, savedWidth))
        }
        self.thumbnailCache.countLimit = 400
        if serverManager.connections.nas != nil { self.apiToken = serverManager.readTokenFromLibrary() ?? "" }
        self.assets = currentConnection == nil ? Self.sampleAssets() : []
        self.selectedAssetID = assets.first?.id
        if let firstID = assets.first?.id {
            self.selectedAssetIDs = [firstID]
            self.lastClickedAssetID = firstID
        }
    }

    @discardableResult
    func saveConnectionSettings(
        port: Int,
        token: String,
        libraryPath: String? = nil,
        cachePath: String? = nil
    ) -> Bool {
        reloadID = UUID()
        let newPort = max(1, min(65535, port))
        var changedServerConfig = (newPort != serverPort)
        serverPort = newPort
        apiToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let libraryPath {
            let trimmed = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != serverManager.libraryPath {
                serverManager.localLibraryPath = trimmed
                changedServerConfig = true
            }
        }
        if let cachePath {
            let trimmed = cachePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != serverManager.cachePath {
                serverManager.localCachePath = trimmed
                changedServerConfig = true
            }
        }
        UserDefaults.standard.set(serverPort, forKey: Self.portDefaultsKey)
        if serverManager.connections.nas == nil { UserDefaults.standard.set(apiToken, forKey: Self.tokenDefaultsKey) }
        thumbnailCache.removeAllObjects()
        resolvedAspectRatios.removeAll()
        return changedServerConfig
    }

    var localToken: String {
        if serverManager.connections.nas == nil { return apiToken }
        return UserDefaults.standard.string(forKey: Self.tokenDefaultsKey) ?? ""
    }

    func removeConnection(_ id: UUID) throws {
        var book = serverManager.connections
        guard id != book.hostedID, id != book.remoteID else { throw ConnectionFailure("请先切换到其他素材库") }
        book.entries.removeAll { $0.id == id }
        try book.save()
        serverManager.connections = book
    }

    func connectRemote(_ entry: LibraryConnection) async throws {
        let target = try entry.remoteClient()
        let requestID = UUID()
        reloadID = requestID
        let snapshot = try await target.loadLibrary()
        guard requestID == reloadID, !Task.isCancelled else { throw CancellationError() }
        var book = serverManager.connections
        book.put(entry)
        book.remoteID = entry.id
        try book.save()
        serverManager.connections = book
        display(snapshot)
    }

    func applyHosted(_ entry: LibraryConnection, port: Int, token: String, library: String, cache: String,
                     restart: Bool = false) async throws {
        let old = serverManager.connections
        let previous = (serverPort, apiToken, serverManager.localLibraryPath, serverManager.localCachePath)
        var next = old
        next.remoteID = nil
        let nas = entry.mode == .nas ? entry : nil
        next.hostedID = nas?.id
        if let nas {
            try await nas.verifyShare()
            let meta = nas.settingsRoot.appending(path: ".lumina")
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let dest = meta.appending(path: "api_token")
            // Keep the browser extension paired, without putting its token on the share.
            if !FileManager.default.fileExists(atPath: dest.path), !localToken.isEmpty {
                guard FileManager.default.createFile(atPath: dest.path, contents: Data(localToken.utf8),
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw ConnectionFailure("无法初始化本机连接凭据")
                }
            }
            next.put(nas)
        }
        try Task.checkCancellation()
        let switched = old.nas != nas
        serverManager.connections = next
        let changed = saveConnectionSettings(
            port: port, token: nas == nil ? token : (serverManager.readTokenFromLibrary() ?? ""),
            libraryPath: nas == nil ? library : nil, cachePath: nas == nil ? cache : nil
        ) || switched
        isConnected = false
        do {
            await runHost(changed: changed, restart: restart)
            guard isConnected else { throw ConnectionFailure(statusBanner ?? "素材库连接失败") }
            if old.remoteID != nil || switched { try next.save() }
        } catch {
            serverManager.connections = old
            saveConnectionSettings(port: previous.0, token: previous.1, libraryPath: previous.2, cachePath: previous.3)
            if changed || restart {
                await runHost(changed: true, restart: true)
            } else {
                await connectAndReload()
            }
            throw error
        }
    }

    private func runHost(changed: Bool, restart: Bool) async {
        if changed && serverManager.launchAgentEnabled {
            await setLaunchAgentEnabled(true)
        } else if restart || (changed && serverManager.state == .runningManaged) {
            await restartServer()
        } else {
            await startServer()
        }
    }

    func bootstrapAndConnect() async {
        if didBootstrap || remote != nil {
            await connectAndReload()
        } else {
            didBootstrap = true
            await startServer()
        }
        startAutoRefresh()
    }

    /// Browser and NAS writers update the HTTP service independently of the
    /// SwiftUI process. Poll the cheap health endpoint and reload only when the
    /// library count changes, making collected assets appear without ⌘R.
    private func startAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.isConnected, let client = self.client else { continue }
                guard !self.isTagging else { continue }
                do {
                    let health = try await client.health()
                    guard !Task.isCancelled else { return }
                    let signatureChanged = health.librarySignature != nil && health.librarySignature != self.lastObservedLibrarySignature
                    if self.lastObservedAssetCount == nil || (self.lastObservedLibrarySignature == nil && health.librarySignature != nil) {
                        self.lastObservedAssetCount = health.totalAssets
                        self.lastObservedLibrarySignature = health.librarySignature
                    } else if signatureChanged || health.totalAssets != self.assets.count {
                        await self.connectAndReload()
                    }
                    self.lastObservedAssetCount = health.totalAssets
                    self.lastObservedLibrarySignature = health.librarySignature
                } catch {
                    // Foreground connection actions own visible error messages.
                    // A transient polling failure must not clear the current grid.
                }
            }
        }
    }

    func startServer() async {
        if await serverManager.ensureRunning(port: serverPort) {
            await connectAndReload()
        } else {
            isConnected = false
            statusBanner = serverManager.state.statusText
        }
    }

    func stopServer() async {
        reloadID = UUID()
        await serverManager.stopAll(port: serverPort)
        if !serverManager.state.isRunning {
            isConnected = false
            statusBanner = "后台服务已停止"
        } else {
            statusBanner = "检测到外部启动的服务仍在运行"
        }
    }

    func restartServer() async {
        let ok = await serverManager.restart(port: serverPort)
        if ok {
            await connectAndReload()
        } else {
            isConnected = false
            statusBanner = serverManager.state.statusText
        }
    }

    func setLaunchAgentEnabled(_ enabled: Bool) async {
        let result = await serverManager.setLaunchAgentEnabled(enabled, port: serverPort)
        switch result {
        case .success:
            statusBanner = enabled
                ? "已开启开机自动启动后台服务（LaunchAgent）"
                : "已关闭开机自动启动"
            if enabled {
                await connectAndReload()
            } else if !serverManager.state.isRunning {
                isConnected = false
            }
        case .failure(let error):
            if !serverManager.state.isRunning { isConnected = false }
            statusBanner = "设置自启动失败：\(error.localizedDescription)"
        }
    }

    func loadAgentConfig() async -> Result<LuminaClient.AgentConfigInfo, Error> {
        guard let client else {
            return .failure(NSError(
                domain: "LuminaAgent",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "请先连接 Lumina 服务"]
            ))
        }
        do {
            let info = try await client.getAgentConfig()
            activeAgentModel = info.model
            return .success(info)
        } catch {
            return .failure(error)
        }
    }

    func fetchAgentModels(
        endpoint: String,
        protocolName: String?,
        apiKey: String?,
        clearAPIKey: Bool
    ) async -> Result<LuminaClient.AgentModelsResult, Error> {
        guard let client else {
            return .failure(NSError(
                domain: "LuminaAgent",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "请先连接 Lumina 服务"]
            ))
        }
        do {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = try await client.fetchAgentModels(
                endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                protocolName: protocolName,
                apiKey: (trimmedKey?.isEmpty == false) ? trimmedKey : nil,
                clearAPIKey: clearAPIKey
            )
            return .success(result)
        } catch {
            return .failure(error)
        }
    }

    func saveAgentConfig(
        endpoint: String,
        model: String,
        protocolName: String?,
        apiKey: String?,
        clearAPIKey: Bool
    ) async -> Result<LuminaClient.AgentConfigInfo, Error> {
        guard let client else {
            return .failure(NSError(
                domain: "LuminaAgent",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "请先连接 Lumina 服务"]
            ))
        }
        do {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            let update = LuminaClient.AgentConfigUpdate(
                endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                model: model.trimmingCharacters(in: .whitespacesAndNewlines),
                protocol: protocolName,
                apiKey: (trimmedKey?.isEmpty == false) ? trimmedKey : nil,
                clearAPIKey: clearAPIKey ? true : nil
            )
            let saved = try await client.updateAgentConfig(update)
            activeAgentModel = saved.model
            statusBanner = "已更新 Agent 模型：\(saved.model)"
            return .success(saved)
        } catch {
            return .failure(error)
        }
    }

    func copyServerToken() {
        let token = remote?.token ?? (apiToken.isEmpty ? (serverManager.readTokenFromLibrary() ?? "") : apiToken)
        guard !token.isEmpty else {
            statusBanner = "未找到 API Token，请先启动后台服务"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        statusBanner = "已复制 API Token"
    }

    func connectAndReload(allowTokenAutoRetry: Bool = true, forceReindex: Bool = false) async {
        if remote == nil, apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let fileToken = serverManager.readTokenFromLibrary() {
            saveConnectionSettings(port: serverPort, token: fileToken)
        }
        guard let client else {
            isConnected = false
            statusBanner = "演示模式：请点击工具栏连接设置填入 API Token"
            return
        }
        let requestID = UUID()
        reloadID = requestID
        do {
            if forceReindex, remote == nil {
                _ = try await client.reindex()
            }
            let result = try await client.loadLibrary()
            guard requestID == reloadID else { return }
            if remote == nil && (serverManager.connections.nas != nil || libraryRoot != nil),
               URL(fileURLWithPath: result.health.libraryRoot).standardizedFileURL.path != URL(fileURLWithPath: serverManager.libraryPath).standardizedFileURL.path {
                throw ConnectionFailure("当前端口上的服务使用了其他素材库，请核对目录和端口")
            }
            display(result)
        } catch LuminaClient.ClientError.badStatus(401, _) where allowTokenAutoRetry && remote == nil {
            guard requestID == reloadID else { return }
            if let fileToken = serverManager.readTokenFromLibrary(), fileToken != apiToken {
                saveConnectionSettings(port: serverPort, token: fileToken)
                await connectAndReload(allowTokenAutoRetry: false, forceReindex: forceReindex)
                return
            }
            isConnected = false
            statusBanner = "API Token 无效，请在连接设置或菜单栏复制当前库的 Token"
        } catch {
            guard requestID == reloadID else { return }
            isConnected = false
            if remote != nil {
                statusBanner = "远程连接失败：\(error.localizedDescription)"
                return
            }
            let running = await serverManager.probePort(serverPort)
            guard requestID == reloadID else { return }
            if !running {
                serverManager.state = .stopped
            }
            statusBanner = "未连接本机服务：\(error.localizedDescription)"
        }
    }

    private func display(_ result: LuminaClient.Snapshot) {
        let health = result.health
        let root = remote.map { "\($0.id)@\($0.address)/\(health.libraryRoot)" } ?? health.libraryRoot
        if libraryRoot != root {
            clearSelection()
            pendingDeletion = []
            taggingMessage = nil
            failedTagIDs = []
            previewAssetID = nil
            undoStack = []
            selection = .all
            thumbnailCache.removeAllObjects()
            resolvedAspectRatios.removeAll()
        }
        libraryRoot = root
        activeAgentModel = health.vlmModel
        if currentConnection == nil && serverManager.localLibraryPath != health.libraryRoot {
            serverManager.localLibraryPath = health.libraryRoot
        }
        if remote == nil && !serverManager.state.isRunning { serverManager.state = .runningExternal }
        let localRoot = remote == nil ? health.libraryRoot : nil
        assets = result.items.map { InspirationAsset(server: $0, libraryRoot: localRoot) }
        lastObservedAssetCount = assets.count
        lastObservedLibrarySignature = health.librarySignature
        customFolders = result.folders.map(\.name)
        reconcileSelection(selectFirst: true)
        isConnected = true
        statusBanner = "已连接\(connectionName) · 共 \(assets.count) 条素材"
    }

    func loadThumbnail(for asset: InspirationAsset) async -> NSImage? {
        let key = asset.id as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        if let pending = thumbnailTasks[asset.id] {
            return await pending.value
        }

        let root = libraryRoot
        let task = Task { [weak self] () -> NSImage? in
            guard let self else { return nil }
            let image = await self.loadThumbnailUncached(for: asset, root: root)
            self.thumbnailTasks.removeValue(forKey: asset.id)
            return image
        }
        thumbnailTasks[asset.id] = task
        return await task.value
    }

    private func loadThumbnailUncached(for asset: InspirationAsset, root: String?) async -> NSImage? {
        let key = asset.id as NSString
        if isConnected, let client {
            await thumbnailPermitPool.acquire()
            let data: Data?
            do {
                data = try await client.mediaData(assetID: asset.id)
            } catch {
                data = nil
            }
            await thumbnailPermitPool.release()

            if let data {
                let image = await Task.detached(priority: .userInitiated) {
                    NSImage(data: data)
                }.value
                if let image {
                    guard root == libraryRoot, !Task.isCancelled else { return nil }
                    thumbnailCache.setObject(image, forKey: key)
                    recordAspectRatio(of: image, for: asset)
                    return image
                }
            }
        }

        // A new Mac starts with an empty local cache. The server normally creates
        // video thumbnails with ffmpeg, but a packaged App may be running on a Mac
        // without Homebrew/ffmpeg. Generate a native AVFoundation frame locally as
        // a fallback so NAS videos still have a usable grid preview.
        if asset.kind == .video, let videoURL = await loadVideoURL(for: asset) {
            let image = await Task.detached(priority: .userInitiated) {
                await Self.videoPreviewImage(at: videoURL, maxPixelSize: 640)
            }.value
            if let image {
                guard root == libraryRoot, !Task.isCancelled else { return nil }
                thumbnailCache.setObject(image, forKey: key)
                recordAspectRatio(of: image, for: asset)
                return image
            }
        }

        guard let localURL = asset.localURL, FileManager.default.fileExists(atPath: localURL.path) else {
            return nil
        }
        let image = await Task.detached(priority: .userInitiated) {
            Self.downsampledImage(at: localURL, maxPixelSize: 640)
        }.value
        if let image {
            guard root == libraryRoot, !Task.isCancelled else { return nil }
            thumbnailCache.setObject(image, forKey: key)
            recordAspectRatio(of: image, for: asset)
        }
        return image
    }

    func effectiveAspectRatio(for asset: InspirationAsset) -> CGFloat {
        if let actual = resolvedAspectRatios[asset.id], actual.isFinite, actual > 0 {
            return CGFloat(actual)
        }
        let metaRatio = asset.aspectRatio
        return CGFloat((metaRatio.isFinite && metaRatio > 0) ? metaRatio : 1.0)
    }

    private func recordAspectRatio(of image: NSImage, for asset: InspirationAsset) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let ratio = Double(size.width / size.height)
        guard ratio.isFinite, ratio > 0 else { return }
        // Don't redistribute the entire grid for subpixel thumbnail rounding.
        if abs(Double(effectiveAspectRatio(for: asset)) - ratio) * size.height < 1 { return }
        resolvedAspectRatios[asset.id] = ratio
    }

    func loadFullImage(for asset: InspirationAsset) async -> NSImage? {
        if asset.kind != .video,
           let localURL = asset.localURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            let full = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOf: localURL)
            }.value
            if let full { return full }
        }
        if asset.kind != .video,
           isConnected,
           let client,
           let data = try? await client.mediaData(assetID: asset.id, original: true),
           let image = NSImage(data: data) {
            return image
        }
        return await loadThumbnail(for: asset)
    }

    func loadVideoURL(for asset: InspirationAsset) async -> URL? {
        guard asset.kind == .video else { return nil }
        if let localURL = asset.localURL, FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }
        if let cached = videoPreviewURLs[asset.id], FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        guard isConnected, let client else { return nil }
        let filenameURL = URL(fileURLWithPath: asset.filename)
        let ext = filenameURL.pathExtension.isEmpty ? "mp4" : filenameURL.pathExtension
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "lumina-video-preview-\(asset.id).\(ext)")
        do {
            _ = try await client.downloadMedia(assetID: asset.id, original: true, to: tempURL)
            videoPreviewURLs[asset.id] = tempURL
            return tempURL
        } catch {
            return nil
        }
    }

    var previewAsset: InspirationAsset? {
        guard let previewAssetID else { return nil }
        return assets.first { $0.id == previewAssetID }
    }

    var selectedAsset: InspirationAsset? {
        assets.first { $0.id == selectedAssetID }
    }

    var facets: AssetFacets {
        // Register observation even on cache hits.
        access(keyPath: \.assets)
        access(keyPath: \.customFolders)
        if let cachedFacets { return cachedFacets }
        let value = AssetFacets(assets, customFolders: customFolders)
        cachedFacets = value
        return value
    }

    var allFolders: [String] { facets.folders }
    var allTags: [String] { facets.tags }

    var filteredAssets: [InspirationAsset] {
        access(keyPath: \.assets)
        access(keyPath: \.selection)
        access(keyPath: \.searchQuery)
        access(keyPath: \.minRating)
        access(keyPath: \.colorFilterHex)
        access(keyPath: \.sortField)
        access(keyPath: \.sortAscending)
        if let cachedResults { return cachedResults }
        if sortField == .added && !sortAscending && selection == .all && searchQuery.isEmpty && minRating == 0 && colorFilterHex == nil {
            return assets
        }
        let terms = searchQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        let selection = self.selection
        let minRating = self.minRating
        let colorFilterHex = self.colorFilterHex
        var result = assets.filter { asset in
            switch selection {
            case .all:
                break
            case .untagged:
                if !asset.tags.isEmpty { return false }
            case .videos:
                if asset.kind != .video { return false }
            case .folder(let folder):
                if !asset.folders.contains(folder) { return false }
            case .tag(let tag):
                if !asset.tags.contains(tag) { return false }
            }

            if asset.rating < minRating { return false }

            if let colorHex = colorFilterHex {
                let matched = asset.colors.contains { $0.ratio >= 0.05 && $0.isClose(to: colorHex) }
                if !matched { return false }
            }

            if !terms.isEmpty {
                let haystack = searchableText[asset.id] ?? [
                    asset.filename,
                    asset.folders.joined(separator: " "),
                    asset.tags.joined(separator: " "),
                    asset.notes,
                    asset.ocrText,
                    asset.aiCaption,
                    asset.sourceURL ?? "",
                    asset.pageURL ?? ""
                ].joined(separator: "\n").lowercased()
                if searchableText[asset.id] == nil { searchableText[asset.id] = haystack }
                if !terms.allSatisfy({ haystack.contains($0) }) { return false }
            }
            return true
        }
        // The server already pages by added_at DESC, and new offline items are prepended.
        let field = sortField, ascending = sortAscending
        if field == .added {
            if ascending { result.reverse() }
        } else {
            result.sort { ascending ? field.precedes($0, $1) : field.precedes($1, $0) }
        }
        cachedResults = result
        return result
    }

    func reconcileSelection(selectFirst: Bool = false) {
        let items = filteredAssets
        let visible = Set(items.map(\.id))
        selectedAssetIDs.formIntersection(visible)
        if let id = selectedAssetID, !selectedAssetIDs.contains(id) { selectedAssetID = nil }
        if selectedAssetID == nil {
            selectedAssetID = items.first { selectedAssetIDs.contains($0.id) }?.id
            if selectFirst, selectedAssetID == nil, let first = items.first { selectAsset(first.id) }
        }
        if let anchor = lastClickedAssetID, !visible.contains(anchor) { lastClickedAssetID = selectedAssetID }
    }

    func requestAgentTagging(ids: [String]? = nil) {
        guard !isTagging else { return }
        guard isConnected, let client else {
            taggingMessage = "请先连接素材库并配置 Agent 模型"
            return
        }
        // Snapshot the selection before any result can change a filter or sort order.
        let chosen = ids.map(Set.init) ?? selectedAssetIDs
        let items = assets.filter { chosen.contains($0.id) }.map { ($0.id, $0.filename) }
        guard !items.isEmpty else { return }
        let root = libraryRoot
        let previous = editTask
        let batch = UUID().uuidString
        isTagging = true
        failedTagIDs = []
        taggingMessage = "正在识别 0/\(items.count)"
        Task { @MainActor [self] in
            defer { isTagging = false }
            await previous?.value
            guard root == libraryRoot, isConnected else { taggingMessage = nil; return }
            var completed = 0, changed = 0
            var firstError: String?
            var queue = items.makeIterator()
            typealias Response = (String, String, Result<LuminaClient.Recognition, Error>)
            await withTaskGroup(of: Response.self) { group in
                func schedule(_ item: (String, String)) {
                    group.addTask {
                        var attempt = 0
                        while true {
                            do {
                                let result = try await client.recognize(assetID: item.0, batchID: batch)
                                return (item.0, item.1, .success(result))
                            } catch {
                                guard attempt < 3, Self.isRetryableAgentError(error) else {
                                    return (item.0, item.1, .failure(error))
                                }
                                attempt += 1
                                // A 409 commonly means an automatic tagger finished
                                // while this request was being analyzed. Re-run the
                                // analysis after a short backoff with a fresh snapshot.
                                try? await Task.sleep(for: .seconds(Double(attempt * 2)))
                            }
                        }
                    }
                }
                for _ in 0..<2 {
                    if let item = queue.next() { schedule(item) }
                }
                for await (id, filename, result) in group {
                    guard root == libraryRoot, isConnected else {
                        group.cancelAll()
                        return
                    }
                    completed += 1
                    switch result {
                    case .success(let response):
                        if response.changed { changed += 1 }
                        let item = InspirationAsset(server: response.asset, libraryRoot: remote == nil ? root : nil)
                        if let current = assets.first(where: { $0.id == id }), item.id == id,
                           item.modifiedAt >= current.modifiedAt {
                            replaceAsset(item)
                        }
                    case .failure(let error):
                        failedTagIDs.append(id)
                        if firstError == nil { firstError = "\(filename) · \(error.localizedDescription)" }
                    }
                    taggingMessage = "正在识别 \(completed)/\(items.count) · 已写入 \(changed) 项"
                    if let item = queue.next() { schedule(item) }
                }
            }
            guard root == libraryRoot else { return }
            guard isConnected else { taggingMessage = "连接中断，重新连接后请核对已写入的素材"; return }
            var message = "已更新 \(changed) 项"
            let unchanged = completed - changed - failedTagIDs.count
            if unchanged > 0 { message += " · 无变化 \(unchanged) 项" }
            if let firstError { message += " · 失败 \(failedTagIDs.count) 项 · \(firstError)" }
            else if changed > 0 { message += " · ⌘⌥Z 撤销" }
            taggingMessage = message
            statusBanner = message
        }
    }

    nonisolated private static func isRetryableAgentError(_ error: Error) -> Bool {
        if let clientError = error as? LuminaClient.ClientError,
           case .badStatus(let code, let detail) = clientError {
            let lower = detail.lowercased()
            if code == 429 && (lower.contains("quota") || lower.contains("billing") || lower.contains("exceeded")) {
                return false
            }
            return code == 0 || code == 408 || code == 409 || code == 425 || code == 429 || (500...599).contains(code)
        }
        if let urlError = error as? URLError {
            return [.timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(urlError.code)
        }
        let message = error.localizedDescription
        return message.contains("识别期间标签、分类或描述已更改")
    }

    func updateRating(for assetID: String, rating: Int) {
        edit(assetID, .init(setRating: max(0, min(5, rating))))
    }

    func addTag(_ rawTag: String, to assetID: String) {
        guard let tag = Self.normalizeTags([rawTag]).first else { return }
        edit(assetID, .init(addTags: [tag]))
    }

    func removeTag(_ tag: String, from assetID: String) {
        edit(assetID, .init(removeTags: [tag]))
    }

    func updateNotes(_ notes: String, for assetID: String) {
        edit(assetID, .init(setNotes: notes), message: "备注已保存")
    }

    // Preserve the ordering of rapid edits and prevent an older response replacing a newer one.
    @ObservationIgnored private var editTask: Task<Void, Never>?

    private func edit(_ id: String, _ patch: LuminaClient.PatchBody, message: String? = nil) {
        guard canEdit else { return }
        if isConnected, let client {
            let previous = editTask
            let root = libraryRoot
            editTask = Task {
                await previous?.value
                guard isConnected, root == libraryRoot else { return }
                do {
                    let updated = try await client.patchAsset(id: id, patch: patch)
                    guard root == libraryRoot else { return }
                    replaceAsset(InspirationAsset(server: updated, libraryRoot: remote == nil ? root : nil))
                    if let message { statusBanner = message }
                } catch {
                    statusBanner = "更新素材失败：\(error.localizedDescription)"
                }
            }
            return
        }
        guard let idx = assets.firstIndex(where: { $0.id == id }) else { return }
        pushUndoSnapshot()
        var asset = assets[idx]
        if let tags = patch.addTags { asset.tags = Self.normalizeTags(asset.tags + tags) }
        if let tags = patch.removeTags { asset.tags.removeAll { tags.contains($0) } }
        if let folders = patch.setFolders { asset.folders = folders }
        if let caption = patch.setAICaption { asset.aiCaption = caption }
        if let rating = patch.setRating { asset.rating = rating }
        if let notes = patch.setNotes { asset.notes = notes }
        assets[idx] = asset
        if let message { statusBanner = message }
    }

    func isAssetSelected(_ id: String) -> Bool {
        selectedAssetIDs.contains(id) || selectedAssetID == id
    }

    func selectAsset(_ id: String, toggle: Bool = false, extendRange: Bool = false) {
        if extendRange, let anchor = lastClickedAssetID {
            let ordered = filteredAssets.map(\.id)
            if let a = ordered.firstIndex(of: anchor), let b = ordered.firstIndex(of: id) {
                let slice = ordered[min(a, b)...max(a, b)]
                selectedAssetIDs.formUnion(slice)
                selectedAssetID = id
                return
            }
        }
        if toggle {
            if selectedAssetIDs.contains(id) {
                selectedAssetIDs.remove(id)
                if selectedAssetID == id {
                    selectedAssetID = selectedAssetIDs.first
                }
            } else {
                selectedAssetIDs.insert(id)
                selectedAssetID = id
                lastClickedAssetID = id
            }
            return
        }
        selectedAssetIDs = [id]
        selectedAssetID = id
        lastClickedAssetID = id
    }

    func selectAllFiltered() {
        let ids = filteredAssets.map(\.id)
        selectedAssetIDs = Set(ids)
        selectedAssetID = ids.first
        lastClickedAssetID = ids.first
    }

    func clearSelection() {
        selectedAssetIDs.removeAll()
        selectedAssetID = nil
        lastClickedAssetID = nil
    }

    func dragIDs(for assetID: String) -> [String] {
        if selectedAssetIDs.contains(assetID), selectedAssetIDs.count > 1 {
            return Array(selectedAssetIDs)
        }
        return [assetID]
    }

    func requestNewFolder(assigningToAssetIDs assetIDs: [String] = []) {
        newFolderAssignAssetIDs = assetIDs
        showNewFolderSheet = true
    }

    func createFolder(_ rawName: String, assigningToAssetIDs ids: [String] = []) {
        changeFolder(from: nil, to: rawName, assigning: ids)
    }

    func renameFolder(_ oldName: String, to newName: String) {
        changeFolder(from: oldName, to: newName)
    }

    func deleteFolder(_ name: String) {
        changeFolder(from: name, to: nil)
    }

    private func changeFolder(from old: String?, to raw: String?, assigning ids: [String] = []) {
        let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEdit, name != old else { return }
        if let name, name.isEmpty || name.contains("/") || name.contains("\\") || name.unicodeScalars.count > 64 {
            statusBanner = "文件夹名称需为 1 到 64 个字符，不能包含 / 或 \\"
            return
        }
        let root = libraryRoot
        Task {
            guard root == libraryRoot else { return }
            do {
                if isConnected, let client {
                    let entries = try await client.changeFolder(from: old, to: name)
                    guard root == libraryRoot else { return }
                    customFolders = entries.map(\.name)
                } else if root == nil && libraryRoot == nil {
                    customFolders.removeAll { $0 == old }
                    if let name, !customFolders.contains(name) { customFolders.append(name) }
                } else { return }

                if let old {
                    var updated = assets
                    for i in updated.indices where updated[i].folders.contains(old) {
                        updated[i].folders = Self.uniqueFolders(updated[i].folders.compactMap { $0 == old ? name : $0 })
                    }
                    assets = updated
                    if selection == .folder(old) { selection = name.map(SidebarDestination.folder) ?? .all }
                    statusBanner = name.map { "已重命名文件夹为「\($0)」" } ?? "已删除分类「\(old)」（素材已保留）"
                } else if let name {
                    statusBanner = "已新建文件夹「\(name)」"
                    if !ids.isEmpty { moveAssets(ids, toFolder: name) }
                }
            } catch {
                statusBanner = "更新文件夹失败：\(error.localizedDescription)"
            }
        }
    }

    func moveAssets(_ assetIDs: [String], toFolder targetFolder: String) {
        let target = targetFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = Set(assetIDs)
        let source: String? = if case .folder(let folder) = selection { folder } else { nil }
        guard canEdit, !ids.isEmpty, !target.isEmpty, target != source else { return }

        var changes: [String: [String]] = [:]
        for item in assets where ids.contains(item.id) {
            let remaining = source.map { src in item.folders.filter { $0 != src } } ?? []
            changes[item.id] = Self.uniqueFolders(remaining + [target])
        }
        guard !changes.isEmpty else { return }
        let root = libraryRoot
        let previous = editTask
        editTask = Task {
            await previous?.value
            guard libraryRoot == root, canEdit else { return }
            var moved = 0
            var failure: String?
            if isConnected, let client {
                var results: [String: InspirationAsset] = [:]
                for (id, folders) in changes {
                    guard root == libraryRoot, isConnected else { break }
                    do {
                        let item = try await client.patchAsset(id: id, patch: .init(setFolders: folders))
                        results[id] = InspirationAsset(server: item, libraryRoot: remote == nil ? root : nil)
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                guard root == libraryRoot else { return }
                assets = assets.map { results[$0.id] ?? $0 }
                moved = results.count
            } else {
                pushUndoSnapshot()
                var updated = assets
                for i in updated.indices {
                    if let folders = changes[updated[i].id] { updated[i].folders = folders; moved += 1 }
                }
                assets = updated
            }
            if moved > 0, !customFolders.contains(target) { customFolders.append(target) }
            statusBanner = "已移动 \(moved)/\(changes.count) 个素材到「\(target)」" + (failure.map { "，失败原因：\($0)" } ?? "")
        }
    }

    func toggleFolder(_ folder: String, forAssetID id: String) {
        guard let asset = assets.first(where: { $0.id == id }) else { return }
        if asset.folders.contains(folder) {
            removeFolder(folder, fromAssetID: id)
        } else {
            edit(id, .init(setFolders: asset.folders + [folder]), message: "已归类到「\(folder)」")
        }
    }

    func removeFolder(_ folder: String, fromAssetID id: String) {
        guard let asset = assets.first(where: { $0.id == id }) else { return }
        edit(id, .init(setFolders: asset.folders.filter { $0 != folder }), message: "已从「\(folder)」移除")
    }

    func deleteAssets(_ ids: [String]) {
        guard canEdit, !ids.isEmpty else { return }
        let targets = Set(ids)
        if isConnected, let client {
            let root = libraryRoot
            Task {
                await editTask?.value
                var deleted = Set<String>()
                var failure: String?
                for id in targets {
                    guard root == libraryRoot, isConnected else { break }
                    do {
                        try await client.deleteAsset(id: id)
                        deleted.insert(id)
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                guard root == libraryRoot else { return }
                removeFromList(deleted)
                statusBanner = "已删除 \(deleted.count)/\(targets.count) 个素材" + (failure.map { "，失败原因：\($0)" } ?? "")
            }
        } else {
            pushUndoSnapshot()
            removeFromList(targets)
            statusBanner = "已删除 \(targets.count) 个素材（演示模式）"
        }
    }

    func migrateAssets(_ ids: [String]) {
        guard canEdit, isConnected, let client else {
            statusBanner = "请先连接本机素材库后迁移"
            return
        }
        var seenIDs = Set<String>()
        let requested = ids.filter { seenIDs.insert($0).inserted }
        let targets = requested.compactMap { id in assets.first(where: { $0.id == id }) }
        let externalTargets = targets.filter { $0.externalPath?.isEmpty == false }
        guard !targets.isEmpty else { return }
        guard !externalTargets.isEmpty else {
            statusBanner = "所选素材已在素材库"
            return
        }
        let root = libraryRoot
        migrations += 1
        Task {
            defer { migrations -= 1 }
            var migrated = 0
            var failures: [String] = []
            for asset in externalTargets {
                guard root == libraryRoot, isConnected else { break }
                let sourceURL = asset.externalPath.flatMap { URL(fileURLWithPath: $0) }
                do {
                    let updated = try await client.migrateAsset(id: asset.id, sourceURL: sourceURL)
                    guard root == libraryRoot else { return }
                    replaceAsset(InspirationAsset(server: updated, libraryRoot: remote == nil ? root : nil))
                    migrated += 1
                    if let sourceURL, FileManager.default.fileExists(atPath: sourceURL.path) {
                        do {
                            try FileManager.default.removeItem(at: sourceURL)
                        } catch {
                            failures.append("\(asset.filename)：原文件未删除（\(error.localizedDescription)）")
                        }
                    }
                } catch {
                    failures.append("\(asset.filename)：\(error.localizedDescription)")
                }
            }
            guard root == libraryRoot else { return }
            let skipped = targets.count - externalTargets.count
            var message = "已迁移 \(migrated) 个素材"
            if skipped > 0 { message += "，\(skipped) 个已在素材库" }
            if !failures.isEmpty { message += "，失败 \(failures.count)：\(failures.joined(separator: "；"))" }
            statusBanner = message
        }
    }

    func migrateAsset(_ id: String) {
        migrateAssets([id])
    }

    private func removeFromList(_ ids: Set<String>) {
        for id in ids {
            thumbnailCache.removeObject(forKey: id as NSString)
            resolvedAspectRatios.removeValue(forKey: id)
        }
        assets.removeAll { ids.contains($0.id) }
        if let previewAssetID, ids.contains(previewAssetID) { self.previewAssetID = nil }
        reconcileSelection(selectFirst: true)
    }

    func undoLastProposal() {
        guard canEdit, !isTagging else { return }
        taggingMessage = nil
        if isConnected, let client {
            let root = libraryRoot
            Task {
                await editTask?.value
                guard root == libraryRoot, isConnected else { return }
                do {
                    if let summary = try await client.undoLast() {
                        await connectAndReload()
                        statusBanner = "已撤销：\(summary)"
                    } else {
                        statusBanner = "没有可撤销的操作"
                    }
                } catch {
                    statusBanner = "撤销失败：\(error.localizedDescription)"
                }
            }
            return
        }
        guard let previous = undoStack.popLast() else { return }
        assets = previous
        statusBanner = "已撤销上一次修改"
    }

    func importLocalFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie]

        guard panel.runModal() == .OK else { return }
        importURLs(panel.urls, folder: activeImportFolder)
    }

    func importURLs(_ urls: [URL], folder: String? = nil, preserveOriginal: Bool = false) {
        guard canEdit else { return }
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return }
        importProgress = 0
        importProgressLabel = "准备导入 \(fileURLs.count) 个素材"
        if isConnected, let client {
            let root = libraryRoot
            Task { @MainActor [self] in
                defer {
                    importProgress = nil
                    importProgressLabel = nil
                }
                var imported = 0
                var lastError: String?
                var lastImport: LuminaClient.ImportEnvelope?
                for (index, url) in fileURLs.enumerated() {
                    if remote == nil {
                        importProgress = (Double(index) + 0.02) / Double(fileURLs.count)
                        importProgressLabel = "正在导入 \(index + 1)/\(fileURLs.count) · \(url.lastPathComponent)"
                    }
                    do {
                        guard root == libraryRoot, isConnected else { return }
                        let result: LuminaClient.ImportEnvelope
                        if remote != nil {
                            result = try await client.upload(url, folder: folder, progress: { [self] value in
                                Task { @MainActor [self] in
                                    updateImportTransferProgress(value, index: index, total: fileURLs.count, filename: url.lastPathComponent)
                                }
                            })
                        } else {
                            result = try await client.importLocal(path: url.path, folder: folder, preserveOriginal: preserveOriginal)
                        }
                        lastImport = result
                        if remote == nil {
                            importProgress = (Double(index) + 0.9) / Double(fileURLs.count)
                            importProgressLabel = "正在完成 \(index + 1)/\(fileURLs.count) · \(url.lastPathComponent)"
                        }
                        if result.status == "duplicate" {
                            lastError = "跳过重复素材：\(url.lastPathComponent)"
                        } else {
                            imported += 1
                        }
                    } catch {
                        lastError = "导入 \(url.lastPathComponent) 失败：\(error.localizedDescription)"
                    }
                    importProgress = Double(index + 1) / Double(fileURLs.count)
                    importProgressLabel = "正在导入 \(index + 1)/\(fileURLs.count)"
                }
                guard root == libraryRoot else { return }
                if let lastImport {
                    let visible = await reloadImportedAsset(lastImport, root: root)
                    if !visible {
                        lastError = (lastError.map { $0 + "，" } ?? "") + "上传完成但列表暂未返回"
                    }
                }
                let summary = "已导入 \(imported) 个素材到\(connectionName)"
                statusBanner = summary + (lastError.map { "，\($0)" } ?? "")
                importProgress = nil
                importProgressLabel = nil
            }
            return
        }

        Task {
            defer {
                importProgress = nil
                importProgressLabel = nil
            }
            for (index, url) in fileURLs.enumerated() {
                let item = await Self.buildLocalPreviewAsset(from: url)
                guard !isConnected, libraryRoot == nil else { return }
                assets.insert(item, at: 0)
                selectAsset(item.id)
                importProgress = Double(index + 1) / Double(fileURLs.count)
                importProgressLabel = "正在准备 \(index + 1)/\(fileURLs.count)"
            }
            statusBanner = "已在演示模式添加 \(fileURLs.count) 个素材（连接本地服务后可持久化与提取主色）"
            importProgress = nil
            importProgressLabel = nil
        }
    }

    func importDroppedURLs(_ urls: [URL], folder: String? = nil) {
        guard canEdit else { return }
        let candidates = urls.filter { !$0.isFileURL && ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        guard !candidates.isEmpty else { return }
        guard isConnected, let client else {
            statusBanner = "请先连接素材库后再从浏览器拖入图片"
            return
        }
        let root = libraryRoot
        importProgress = 0
        importProgressLabel = "准备导入 \(candidates.count) 个浏览器素材"
        Task { @MainActor [self] in
            defer {
                importProgress = nil
                importProgressLabel = nil
            }
            var imported = 0
            var lastError: String?
            var lastImport: LuminaClient.ImportEnvelope?
            for (index, url) in candidates.enumerated() {
                do {
                    guard root == libraryRoot, isConnected else { return }
                    let result = try await client.ingestRemote(mediaURL: url, sourceURL: url, pageURL: url, folder: folder)
                    lastImport = result
                    if result.status == "duplicate" {
                        lastError = "跳过重复素材：\(url.lastPathComponent)"
                    } else {
                        imported += 1
                    }
                } catch {
                    lastError = "导入浏览器图片失败：\(error.localizedDescription)"
                }
                importProgress = Double(index + 1) / Double(candidates.count)
                importProgressLabel = "正在导入 \(index + 1)/\(candidates.count)"
            }
            guard root == libraryRoot else { return }
            if let lastImport {
                let visible = await reloadImportedAsset(lastImport, root: root)
                if !visible { lastError = (lastError.map { $0 + "，" } ?? "") + "上传完成但列表暂未返回" }
            }
            statusBanner = "已从浏览器导入 \(imported) 个素材" + (lastError.map { "，\($0)" } ?? "")
            importProgress = nil
            importProgressLabel = nil
        }
    }

    func importDroppedData(_ data: Data, filename: String, folder: String? = nil) {
        guard canEdit else { return }
        guard isConnected, let client else {
            statusBanner = "请先连接素材库后再从浏览器拖入图片"
            return
        }
        let root = libraryRoot
        let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = trimmedName.isEmpty
            ? "import-\(String(UUID().uuidString.prefix(8)).lowercased()).png" : trimmedName
        importProgress = 0
        importProgressLabel = "正在上传 \(safeName)"
        Task { @MainActor [self] in
            defer {
                importProgress = nil
                importProgressLabel = nil
            }
            do {
                let result = try await client.upload(data: data, filename: safeName, folder: folder, progress: { [self] value in
                    Task { @MainActor [self] in
                        updateImportTransferProgress(value, index: 0, total: 1, filename: safeName)
                    }
                })
                guard root == libraryRoot, !Task.isCancelled else { return }
                let visible = await reloadImportedAsset(result, root: root)
                if result.status == "duplicate" {
                    statusBanner = visible ? "已定位重复素材：\(result.filename)" : "跳过重复素材：\(safeName)"
                } else if visible {
                    statusBanner = "已从浏览器导入 1 个素材：\(result.filename)"
                } else {
                    statusBanner = "上传完成但素材列表暂未返回，请再次刷新"
                }
            } catch {
                statusBanner = "导入浏览器图片失败：\(error.localizedDescription)"
            }
            importProgress = nil
            importProgressLabel = nil
        }
    }

    private func updateImportTransferProgress(_ value: Double, index: Int, total: Int, filename: String) {
        let safeTotal = max(1, total)
        let completed = min(1, max(0, value))
        importProgress = (Double(index) + completed) / Double(safeTotal)
        if completed >= 0.999 {
            importProgressLabel = "已上传，正在入库 · \(filename)"
        } else {
            importProgressLabel = "正在上传 \(index + 1)/\(safeTotal) · \(filename)"
        }
    }

    private func reloadImportedAsset(_ result: LuminaClient.ImportEnvelope, root: String?) async -> Bool {
        let targetID = result.duplicateOf ?? result.id
        for attempt in 0..<3 {
            guard root == libraryRoot else { return false }
            await connectAndReload()
            guard root == libraryRoot else { return false }
            if assets.contains(where: { $0.id == targetID }) {
                selectAsset(targetID)
                return true
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    private func replaceAsset(_ updated: InspirationAsset) {
        if let idx = assets.firstIndex(where: { $0.id == updated.id }) {
            assets[idx] = updated
        }
    }

    private func pushUndoSnapshot() {
        undoStack.append(assets)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
    }

    private static func uniqueFolders(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private static func normalizeTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tags {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            if !cleaned.isEmpty, seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    nonisolated private static func downsampledImage(at url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    nonisolated private static func videoPreviewImage(at url: URL, maxPixelSize: Int) async -> NSImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        let seconds = duration.isFinite && duration > 0 ? min(duration * 0.1, 1.0) : 0.0
        func generate(at time: CMTime) async -> CGImage? {
            await withCheckedContinuation { continuation in
                generator.generateCGImageAsynchronously(for: time) { image, _, _ in
                    continuation.resume(returning: image)
                }
            }
        }

        let firstFrame = await generate(at: CMTime(seconds: seconds, preferredTimescale: 600))
        let image: CGImage?
        if let firstFrame {
            image = firstFrame
        } else if seconds > 0 {
            image = await generate(at: .zero)
        } else {
            image = nil
        }
        guard let image else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    nonisolated private static func buildLocalPreviewAsset(from url: URL) async -> InspirationAsset {
        let ext = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        let isVideo = type?.conforms(to: .movie) == true
        let isGif = ext == "gif" || ext == "apng"

        var width = 0
        var height = 0
        var duration: Double?

        if isVideo {
            let avAsset = AVURLAsset(url: url)
            if let cmDuration = try? await avAsset.load(.duration) {
                let seconds = cmDuration.seconds
                if seconds.isFinite, seconds > 0 { duration = seconds }
            }
            if let track = try? await avAsset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize) {
                width = Int(abs(size.width))
                height = Int(abs(size.height))
            }
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        }

        var item = InspirationAsset(
            id: UUID().uuidString,
            filename: url.lastPathComponent,
            kind: isVideo ? .video : (isGif ? .animatedImage : .image),
            width: width,
            height: height,
            durationSeconds: duration,
            tags: [],
            folders: ["未分类"],
            rating: 0,
            aiCaption: "",
            colors: [],
            localURL: url
        )
        let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        item.fileSize = UInt64(max(0, info?.fileSize ?? 0))
        item.addedAt = .now
        item.modifiedAt = info?.contentModificationDate ?? item.addedAt
        return item
    }

    private static func sampleAssets() -> [InspirationAsset] {
        [
            InspirationAsset(
                id: "01LUMINA001",
                filename: "sample-image.jpg",
                kind: .image,
                width: 3000,
                height: 2000,
                durationSeconds: nil,
                tags: ["海边黄昏", "冷暖对比", "摄影"],
                folders: ["氛围光影"],
                rating: 5,
                aiCaption: "海边黄昏时的蓝调天空与温暖余晖，构图留白克制",
                colors: [
                    ColorSwatch(hex: "#355C7D", ratio: 0.42),
                    ColorSwatch(hex: "#F67280", ratio: 0.21),
                    ColorSwatch(hex: "#2A363B", ratio: 0.19)
                ],
                localURL: nil
            ),
            InspirationAsset(
                id: "01LUMINA002",
                filename: "neon-rain-alley.mov",
                kind: .video,
                width: 3840,
                height: 2160,
                durationSeconds: 78.4,
                tags: ["赛博雨夜", "慢镜头", "调色参考"],
                folders: ["视频运镜"],
                rating: 4,
                aiCaption: "雨夜霓虹街道的低机位缓慢推镜，水面反光层次丰富",
                colors: [
                    ColorSwatch(hex: "#0F2027", ratio: 0.48),
                    ColorSwatch(hex: "#2C5364", ratio: 0.27),
                    ColorSwatch(hex: "#E94560", ratio: 0.14)
                ],
                localURL: nil
            ),
            InspirationAsset(
                id: "01LUMINA003",
                filename: "minimal-glass-chair.png",
                kind: .image,
                width: 2400,
                height: 3000,
                durationSeconds: nil,
                tags: ["极简工业", "材质光影"],
                folders: ["产品设计"],
                rating: 4,
                aiCaption: "自然侧光下的磨砂玻璃座椅，带有细腻焦散阴影",
                colors: [
                    ColorSwatch(hex: "#EAEAEA", ratio: 0.56),
                    ColorSwatch(hex: "#9BB1BC", ratio: 0.24)
                ],
                localURL: nil
            ),
            InspirationAsset(
                id: "01LUMINA004",
                filename: "untitled-capture-09.png",
                kind: .image,
                width: 2560,
                height: 1600,
                durationSeconds: nil,
                tags: [],
                folders: ["未分类"],
                rating: 0,
                aiCaption: "",
                colors: [
                    ColorSwatch(hex: "#6AA68D", ratio: 0.36),
                    ColorSwatch(hex: "#F2E9E4", ratio: 0.31)
                ],
                localURL: nil
            )
        ]
    }
}
