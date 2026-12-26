import AppKit
import CryptoKit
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
    }

    func release() {
        if waiters.isEmpty { active -= 1 }
        else { waiters.removeFirst().resume() }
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

    typealias RGB = (r: Int, g: Int, b: Int)

    var rgb: RGB? {
        // Library colors are #RRGGBB. Keep accepting the same padded inputs for pasted colors.
        let cleaned = hex.utf8.count == 7 && hex.hasPrefix("#")
            ? hex.dropFirst()
            : hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)[...]
        guard cleaned.utf8.count == 6, cleaned.first?.isHexDigit == true,
              let value = UInt32(cleaned, radix: 16) else { return nil }
        return (Int(value >> 16), Int((value >> 8) & 0xFF), Int(value & 0xFF))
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

    func isClose(to b: RGB) -> Bool {
        guard let a = rgb else { return false }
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
    var favorite = false
    var notes: String
    var sourceURL: String?
    var pageURL: String?
    var aiCaption: String
    var ocrText = ""
    var colors: [ColorSwatch]
    var localURL: URL?
    var externalPath: String?
    var externalOwner: String?
    var contentHash: String?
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
            asset.externalOwner == nil || asset.externalOwner == LuminaClient.deviceID ? URL(fileURLWithPath: external) : nil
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
        favorite = asset.favorite ?? false
        contentHash = asset.contentHash
        externalOwner = asset.externalOwner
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
    case favorites
    case untagged
    case videos
    case folder(String)
    case tag(String)
}

enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case server = "素材库"
    case agent = "Agent 模型"
    case collector = "采集器"
    case updates = "软件更新"
    var id: String { rawValue }
}

struct AssetFacets {
    var videos = 0
    var favorites = 0
    var untagged = 0
    var folderCounts: [String: Int] = [:]
    var tagCounts: [String: Int] = [:]
    let folders: [String]
    let tags: [String]

    init(_ assets: [InspirationAsset], customFolders: [String]) {
        for name in customFolders where !name.isEmpty { folderCounts[name] = 0 }
        for asset in assets {
            if asset.kind == .video { videos += 1 }
            if asset.favorite { favorites += 1 }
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

/// Share the same ID order across the grid, selection and preview. An order
/// never owns the assets, so it cannot retain a second copy of their metadata.
struct AssetOrder {
    let ids: [String]
    private let positions: [String: Int]

    init(_ items: [InspirationAsset]) {
        ids = items.map(\.id)
        var index = [String: Int](minimumCapacity: ids.count)
        for i in ids.indices.reversed() { index[ids[i]] = i }
        positions = index
    }

    subscript(id: String) -> Int? { positions[id] }

    func first(in selection: Set<String>) -> String? {
        if selection.count > ids.count / 8 { return ids.first(where: selection.contains) }
        return selection.lazy.compactMap { positions[$0] }.min().map { ids[$0] }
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
    @ObservationIgnored private var cachedOrder: AssetOrder?
    @ObservationIgnored private var cachedVisibleOrder: AssetOrder?
    @ObservationIgnored private var cachedResults: [InspirationAsset]? {
        didSet { if cachedResults == nil { cachedLayout = nil; cachedVisibleOrder = nil } }
    }
    @ObservationIgnored private var cachedLayout: (width: CGFloat, spacing: CGFloat, columns: [[MasonryEntry]])?
    @ObservationIgnored private var searchableText: [String: String] = [:]
    @ObservationIgnored private var videoPreviewURLs: [String: URL] = [:]
    @ObservationIgnored private var reloadID = UUID()
    var assets: [InspirationAsset] = [] {
        didSet {
            cachedFacets = nil
            cachedOrder = nil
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
    private(set) var dragPrefix = "lumina-assets:\(UUID().uuidString):"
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
    private(set) var resolvedAspectRatios: [String: Double] = [:] {
        didSet { cachedLayout = nil }
    }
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
    private(set) var failedTagIDs: Set<String> = []
    var stopTagging = false
    var agentButtonTitle: String {
        selectedAssetIDs.count > 1 ? "Agent 建议（\(selectedAssetIDs.count) 项）" : "Agent 建议"
    }
    var isConnected: Bool = false {
        didSet { if oldValue && !isConnected { pairing.suspend() } }
    }
    var showConnectionSheet: Bool = false
    var settingsTab: SettingsTab = .server
    var activeAgentModel: String = ""
    var statusBanner: String?
    var showActivity = false
    var showShare = false
    var shareDraft = ""
    var activity: [LibraryActivity] = []
    var notice: LibraryActivity?
    var migrationProgress: Double?
    var migrationLabel: String?
    var taggingProgress: Double?
    var drafts = NoteDrafts()
    var searchFocusRequest = 0

    var hasFilters: Bool { !searchQuery.isEmpty || minRating > 0 || colorFilterHex != nil }

    func resetFilters() {
        searchQuery = ""
        minRating = 0
        colorFilterHex = nil
    }

    func report(_ message: String, errors: [String] = [], keep: Bool = false, assetID: String? = nil,
                retryIDs: Set<String> = []) {
        let event = LibraryActivity(message: message, failures: errors, keep: keep, assetID: assetID, retryIDs: retryIDs)
        activity.insert(event, at: 0)
        if activity.count > 20 { activity.removeLast() }
        statusBanner = message
        notice = event
    }

    @ObservationIgnored private var pendingLink: String?
    @ObservationIgnored private var copyTask: Task<Void, Never>?

    func openAssetLink(_ url: URL) {
        guard let id = AssetLink.id(url) else {
            report("素材链接无效", keep: true)
            return
        }
        pendingLink = id
        if libraryRoot != nil { resolvePendingLink() }
    }

    func resolvePendingLink() {
        guard let id = pendingLink else { return }
        pendingLink = nil
        guard asset(id) != nil else {
            report("当前素材库中未找到该素材，请检查所连接的库。", keep: true)
            return
        }
        reveal(id)
    }

    func copyAssetLinks(_ ids: [String], to board: NSPasteboard = .general) {
        guard let text = AssetLink.text(ids) else { report("请先连接含有这些素材的素材库。"); return }
        copyTask?.cancel()
        board.clearContents()
        report(board.setString(text, forType: .string) ? "已复制 \(ids.count) 个素材链接" : "写入剪贴板失败")
    }

    func copyOriginals(_ ids: [String], to board: NSPasteboard = .general) {
        let items = ids.compactMap { asset($0) }
        guard !items.isEmpty, items.count == ids.count else { report("所选素材已变更，请重新选择。"); return }
        let destination = isConnected ? client : nil
        let revision = board.changeCount, root = libraryRoot
        copyTask?.cancel()
        if items.count > 1 || items.first?.localURL == nil { report("正在准备 \(items.count) 个原件…") }
        copyTask = Task {
            do {
                let prepared = try await AssetClipboard.prepare(items, client: destination)
                guard !Task.isCancelled, root == libraryRoot, board.changeCount == revision else {
                    if let folder = prepared.staging { try? FileManager.default.removeItem(at: folder) }
                    if !Task.isCancelled { report("素材库或剪贴板已更改，请重新复制。") }
                    return
                }
                report(prepared.write(to: board) ? "已复制 \(items.count) 个素材原件" : "写入剪贴板失败")
            } catch {
                if !Task.isCancelled { report("复制原件失败 · " + error.localizedDescription, keep: true) }
            }
        }
    }

    func reveal(_ id: String) {
        guard order[id] != nil else { return }
        if visibleOrder[id] == nil {
            resetFilters()
            if visibleOrder[id] == nil { selection = .all }
        }
        selectAsset(id)
        previewAssetID = id
        notice = nil
        showActivity = false
    }
    private(set) var importProgress: Double?
    private(set) var importProgressLabel: String?

    var serverPort: Int
    var apiToken: String
    var libraryRoot: String?
    let serverManager = ServerManager()
    let updater = AppUpdater()
    let collector = CollectorManager()
    private var migrations = 0
    var isMigrating: Bool { migrations > 0 }
    private(set) var stopAfterCurrent = false
    private(set) var remainingImports = 0

    func stopRemainingImports() {
        stopAfterCurrent = true
        importProgressLabel = "完成当前项后停止"
    }

    private(set) var isRefreshing = false
    @ObservationIgnored private var revision: String?
    @ObservationIgnored private var activeImportID: UUID?
    @ObservationIgnored private var queuedImportID: UUID?
    @ObservationIgnored private var importTask: Task<Void, Never>?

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
    var connectionName: String { currentConnection?.title ?? "本机素材库" }
    let pairing = CollectorPairing()
    private var verifiedRoot: String?

    func registerCollector() async {
        await pairing.register(folder: collector.folder)
        guard isConnected else { pairing.suspend(); return }
        publishCollector()
    }

    private func publishCollector() {
        guard isConnected, let verifiedRoot, let client else { return }
        pairing.publish(client: client, root: verifiedRoot, connection: currentConnection, settings: serverManager.settingsRoot)
    }
    var connectionStatus: String {
        if let currentConnection { return (isConnected ? "已连接 · " : "未连接 · ") + currentConnection.title }
        return serverManager.state.statusText
    }
    private var canEdit: Bool {
        if isConnected || (libraryRoot == nil && currentConnection == nil) { return true }
        report("后台服务未连接，重新连接后才能保存修改", keep: true)
        return false
    }

    private var didBootstrap = false
    private var undoStack: [[InspirationAsset]] = []
    private let thumbnailCache = NSCache<NSString, NSImage>()
    private let thumbnailPermitPool = ThumbnailPermitPool(limit: 8)
    @ObservationIgnored private var thumbnailTasks: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var autoRefreshTask: Task<Void, Never>?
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

    var automaticPort: Bool {
        get { (UserDefaults.standard.object(forKey: "lumina.server.automaticPort") as? Bool) ?? (serverPort == 41590) }
        set { UserDefaults.standard.set(newValue, forKey: "lumina.server.automaticPort") }
    }

    func hostPort(automatic: Bool, custom: String) async throws -> Int {
        let preferred = automatic ? (automaticPort ? serverPort : 41590) : Int(custom.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return try await serverManager.selectedPort(preferred: preferred, automatic: automatic)
    }

    func verifyHostedLibrary() async throws -> String {
        guard remote == nil, let client else { throw ConnectionFailure("请先连接素材库。") }
        return try await client.verify(expectedRoot: serverManager.libraryPath)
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
        guard importProgress == nil, !isTagging, migrations == 0 else { throw ConnectionFailure("请等当前素材任务完成后再切换。") }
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
        let savedLocalKey = UserDefaults.standard.string(forKey: Self.tokenDefaultsKey)
        guard importProgress == nil, !isTagging, migrations == 0 else { throw ConnectionFailure("请等当前素材任务完成后再切换。") }
        var next = old
        next.remoteID = nil
        let nas = entry.mode == .nas ? entry : nil
        next.hostedID = nas?.id
        if let nas {
            try await nas.verifyShare()
            let meta = nas.settingsRoot.appending(path: ".lumina")
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // New shares receive their own machine-local credential from the server.
            next.put(nas)
        }
        try Task.checkCancellation()
        let switched = old.nas != nas
        pairing.suspend()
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
            publishCollector()
        } catch {
            serverManager.connections = old
            saveConnectionSettings(port: previous.0, token: previous.1, libraryPath: previous.2, cachePath: previous.3)
            UserDefaults.standard.set(savedLocalKey, forKey: Self.tokenDefaultsKey)
            if changed || restart {
                await runHost(changed: true, restart: true)
                if old.remoteID != nil && !isConnected { await connectAndReload() }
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

    private var updateReceipt: URL? {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--lumina-update"), args.count > flag + 2,
              let stage = UUID(uuidString: args[flag + 1]), let nonce = UUID(uuidString: args[flag + 2]) else { return nil }
        return Bundle.main.bundleURL.deletingLastPathComponent()
            .appending(path: ".lumina-update-" + stage.uuidString).appending(path: nonce.uuidString)
    }

    func confirmUpdateIfRemote() {
        // An offline remote library is independent of this installation.
        if remote != nil, let receipt = updateReceipt {
            try? Data("ready".utf8).write(to: receipt, options: .atomic)
        }
    }

    func confirmLocalUpdate() async {
        guard let receipt = updateReceipt else { return }
        let info = try? await client?.health()
        let ready = isConnected && info != nil && info?.libraryRoot == libraryRoot
            && info?.version == Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        try? Data((ready ? "ready" : "failed").utf8).write(to: receipt, options: .atomic)
    }

    func bootstrapAndConnect() async {
        if didBootstrap || remote != nil {
            await connectAndReload()
        } else {
            didBootstrap = true
            do {
                let port = try await serverManager.selectedPort(preferred: serverPort, automatic: automaticPort)
                if port != serverPort {
                    let previous = serverPort
                    serverPort = port
                    await runHost(changed: true, restart: false)
                    if isConnected {
                        UserDefaults.standard.set(port, forKey: Self.portDefaultsKey)
                        automaticPort = true
                    } else {
                        serverPort = previous
                    }
                } else {
                    await startServer()
                }
            } catch {
                statusBanner = error.localizedDescription
                isConnected = false
            }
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
                guard !self.isTagging, !self.isRefreshing, self.importProgress == nil else { continue }
                do {
                    try await self.syncChanges(client)
                } catch {
                    // Foreground connection actions own visible error messages.
                    // A transient polling failure must not clear the current grid.
                }
            }
        }
    }

    private func syncChanges(_ client: LuminaClient) async throws {
        let current = reloadID, previous = revision, root = libraryRoot
        let health = try await client.health(since: previous, signature: lastObservedLibrarySignature)
        guard current == reloadID, previous == revision, root == libraryRoot, !Task.isCancelled else { return }
        let targetRoot = remote.map { "\($0.id)@\($0.address)/\(health.libraryRoot)" } ?? health.libraryRoot
        guard targetRoot == root else { await connectAndReload(); return }
        guard health.librarySignature != lastObservedLibrarySignature || health.totalAssets != assets.count
                || health.revision != previous else { return }
        guard let delta = health.delta else { await connectAndReload(); return }
        let local = remote == nil ? health.libraryRoot : nil
        let changed = delta.items.map { InspirationAsset(server: $0, libraryRoot: local) }
        let deleted = Set(delta.removed)
        let replaced = deleted.union(changed.map(\.id))
        if !replaced.isEmpty {
            // The SQL snapshot is already ordered by added_at DESC, id DESC.
            // Sort just the incoming slice, then merge it into the visible data.
            func newer(_ a: InspirationAsset, _ b: InspirationAsset) -> Bool {
                a.addedAt == b.addedAt ? a.id > b.id : a.addedAt > b.addedAt
            }
            var pending = changed.sorted { newer($0, $1) }[...]
            var next: [InspirationAsset] = []
            next.reserveCapacity(assets.count + changed.count)
            for item in assets where !replaced.contains(item.id) {
                while let first = pending.first, newer(first, item) {
                    next.append(pending.removeFirst())
                }
                next.append(item)
            }
            next.append(contentsOf: pending)
            guard next.count == health.totalAssets else { await connectAndReload(); return }
            clearPreviews(deleted)
            forgetTagRetries(deleted)
            assets = next
            if let previewAssetID, deleted.contains(previewAssetID) { self.previewAssetID = nil }
        }
        guard assets.count == health.totalAssets else { await connectAndReload(); return }
        customFolders = delta.folders.map(\.name)
        lastObservedLibrarySignature = health.librarySignature
        revision = health.revision
        reconcileSelection()
    }

    func refreshLibrary(rebuild: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await connectAndReload(forceReindex: rebuild)
        if isConnected { report((rebuild ? "已重建索引" : "已刷新") + " · \(assets.count) 项素材") }
        else { report(statusBanner ?? "刷新失败", keep: true) }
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

    private func withAgentClient<T>(_ call: (LuminaClient) async throws -> T) async -> Result<T, Error> {
        guard let client else {
            return .failure(NSError(domain: "LuminaAgent", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "请先连接 Lumina 服务"]))
        }
        do { return .success(try await call(client)) }
        catch { return .failure(error) }
    }

    func loadAgentConfig() async -> Result<LuminaClient.AgentConfigInfo, Error> {
        await withAgentClient { client in
            let info = try await client.getAgentConfig()
            activeAgentModel = info.model
            return info
        }
    }

    func fetchAgentModels(
        endpoint: String,
        protocolName: String?,
        apiKey: String?,
        clearAPIKey: Bool
    ) async -> Result<LuminaClient.AgentModelsResult, Error> {
        await withAgentClient { client in
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            return try await client.fetchAgentModels(
                endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                protocolName: protocolName,
                apiKey: (trimmedKey?.isEmpty == false) ? trimmedKey : nil,
                clearAPIKey: clearAPIKey
            )
        }
    }

    func saveAgentConfig(
        endpoint: String,
        model: String,
        protocolName: String?,
        apiKey: String?,
        clearAPIKey: Bool
    ) async -> Result<LuminaClient.AgentConfigInfo, Error> {
        await withAgentClient { client in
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
            return saved
        }
    }

    func copyServerToken() {
        let token = remote?.token ?? (apiToken.isEmpty ? (serverManager.readTokenFromLibrary() ?? "") : apiToken)
        guard !token.isEmpty else {
            statusBanner = "请先启动素材库服务以获取连接凭据"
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
            statusBanner = "当前为演示模式，请在设置中选择素材库并连接。"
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
            if remote == nil, !ServerManager.sameDirectory(result.health.libraryRoot, serverManager.libraryPath) {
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
            statusBanner = remote == nil ? "本机凭据已失效，请在素材库设置中重新连接。" : "远程服务拒绝连接，请检查该服务的 API Token。"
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
        verifiedRoot = health.libraryRoot
        let root = remote.map { "\($0.id)@\($0.address)/\(health.libraryRoot)" } ?? health.libraryRoot
        let switched = libraryRoot != root
        if !switched {
            let removed = Set(assets.map(\.id)).subtracting(result.items.map(\.id))
            clearPreviews(removed)
            forgetTagRetries(removed)
            if let previewAssetID, removed.contains(previewAssetID) { self.previewAssetID = nil }
        } else {
            dragPrefix = "lumina-assets:\(UUID().uuidString):"
            activity.removeAll()
            notice = nil
            showActivity = false
            showShare = false
            shareDraft = ""
            drafts = NoteDrafts()
            clearPreviews(Set(assets.map(\.id)))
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

        if remote == nil && !serverManager.state.isRunning { serverManager.state = .runningExternal }
        let localRoot = remote == nil ? health.libraryRoot : nil
        assets = result.items.map { InspirationAsset(server: $0, libraryRoot: localRoot) }
        revision = health.revision
        lastObservedLibrarySignature = health.librarySignature
        customFolders = result.folders.map(\.name)
        reconcileSelection(selectFirst: true)
        isConnected = true
        publishCollector()
        statusBanner = "已连接\(connectionName) · 共 \(assets.count) 条素材"
        if switched {
            do {
                let saved = try AgentRetries(root: root).load()
                failedTagIDs = saved.filter { asset($0) != nil }
                if !failedTagIDs.isEmpty {
                    report("Agent 建议 · 上次有 \(failedTagIDs.count) 项未完成", retryIDs: failedTagIDs)
                }
            } catch { report("上次的重试清单读取失败", keep: true) }
        }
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
            guard !Task.isCancelled else { return nil }
            self.thumbnailTasks.removeValue(forKey: asset.id)
            guard let image, root == self.libraryRoot else { return nil }
            self.thumbnailCache.setObject(image, forKey: key)
            self.recordAspectRatio(of: image, for: asset)
            return image
        }
        thumbnailTasks[asset.id] = task
        return await task.value
    }

    private func loadThumbnailUncached(for asset: InspirationAsset, root: String?) async -> NSImage? {
        if isConnected, let client {
            await thumbnailPermitPool.acquire()
            guard !Task.isCancelled, root == libraryRoot else { await thumbnailPermitPool.release(); return nil }
            let data = try? await client.mediaData(assetID: asset.id)
            await thumbnailPermitPool.release()
            if let data {
                let image = await Task.detached(priority: .userInitiated) { NSImage(data: data) }.value
                if let image { return image }
            }
        }

        // A new Mac starts with an empty local cache. The server normally creates
        // video thumbnails with ffmpeg, but a packaged App may be running on a Mac
        // without Homebrew/ffmpeg. Generate a native AVFoundation frame locally as
        // a fallback so NAS videos still have a usable grid preview.
        guard !Task.isCancelled, root == libraryRoot else { return nil }
        if asset.kind == .video, let videoURL = await loadVideoURL(for: asset) {
            let image = await Task.detached(priority: .userInitiated) {
                await Self.videoPreviewImage(at: videoURL, maxPixelSize: 640)
            }.value
            if let image { return image }
        }

        guard !Task.isCancelled, root == libraryRoot, let localURL = asset.localURL,
              asset.externalPath == nil || asset.externalOwner == LuminaClient.deviceID || !isConnected else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.downsampledImage(at: localURL, maxPixelSize: 640)
        }.value
    }

    struct MasonryEntry: Identifiable {
        let asset: InspirationAsset
        let aspectRatio: CGFloat
        let centerY: CGFloat
        var id: String { asset.id }
    }

    /// Greedy shortest-column placement using each asset's exact display aspect ratio
    /// (zero cropping or distortion at any slider size).
    func distributeMasonry(
        spacing: CGFloat,
        columnCount: Int,
        columnWidth: CGFloat
    ) -> [[MasonryEntry]] {
        let items = filteredAssets
        access(keyPath: \.resolvedAspectRatios)
        if let cache = cachedLayout, cache.width == columnWidth, cache.spacing == spacing, cache.columns.count == columnCount {
            return cache.columns
        }
        var columns = Array(repeating: [MasonryEntry](), count: columnCount)
        var heights = Array(repeating: CGFloat(0), count: columnCount)

        for asset in items {
            let ratio = effectiveAspectRatio(for: asset)
            let cardHeight = max(24, columnWidth / ratio)
            var shortest = 0
            for idx in 1..<columnCount where heights[idx] < heights[shortest] {
                shortest = idx
            }
            columns[shortest].append(MasonryEntry(asset: asset, aspectRatio: ratio, centerY: heights[shortest] + cardHeight / 2))
            heights[shortest] += cardHeight + spacing
        }
        cachedLayout = (columnWidth, spacing, columns)
        return columns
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
           let localURL = asset.localURL, asset.externalPath == nil || asset.externalOwner == LuminaClient.deviceID || !isConnected {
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
        if let localURL = asset.localURL, asset.externalPath == nil || asset.externalOwner == LuminaClient.deviceID || !isConnected,
           await Task.detached(operation: { FileManager.default.fileExists(atPath: localURL.path) }).value {
            return localURL
        }
        if let cached = videoPreviewURLs[asset.id], FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        guard isConnected, let client else { return nil }
        let filenameURL = URL(fileURLWithPath: asset.filename)
        let ext = filenameURL.pathExtension.isEmpty ? "mp4" : filenameURL.pathExtension
        let root = libraryRoot
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "lumina-video-preview-\(UUID().uuidString).\(ext)")
        do {
            _ = try await client.downloadMedia(assetID: asset.id, original: true, to: tempURL)
            guard root == libraryRoot, !Task.isCancelled, order[asset.id] != nil else {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
            if let old = videoPreviewURLs[asset.id] {
                try? FileManager.default.removeItem(at: tempURL)
                return old
            }
            videoPreviewURLs[asset.id] = tempURL
            return tempURL
        } catch {
            return nil
        }
    }

    private var order: AssetOrder {
        access(keyPath: \.assets)
        if let cachedOrder { return cachedOrder }
        let value = AssetOrder(assets)
        cachedOrder = value
        return value
    }

    var visibleOrder: AssetOrder {
        let items = filteredAssets
        if cachedResults == nil { return order }
        if let cachedVisibleOrder { return cachedVisibleOrder }
        let value = AssetOrder(items)
        cachedVisibleOrder = value
        return value
    }

    func asset(_ id: String) -> InspirationAsset? { order[id].map { assets[$0] } }
    var previewAsset: InspirationAsset? { previewAssetID.flatMap { asset($0) } }
    var selectedAsset: InspirationAsset? { selectedAssetID.flatMap { asset($0) } }

    var selectedAssets: [InspirationAsset] { assets(matching: selectedAssetIDs) }

    private func assets(matching ids: Set<String>) -> [InspirationAsset] {
        guard !ids.isEmpty else { return [] }
        if ids.count > assets.count / 8 { return assets.filter { ids.contains($0.id) } }
        let order = order
        return ids.compactMap { order[$0] }.sorted().map { assets[$0] }
    }

    func playlist(for id: String) -> (items: [InspirationAsset], index: Int?) {
        if let index = visibleOrder[id] { return (filteredAssets, index) }
        return (assets, order[id])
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
        let target = colorFilterHex.flatMap { ColorSwatch(hex: $0, ratio: 0).rgb }
        let filterByColor = colorFilterHex != nil
        var result = assets.filter { asset in
            switch selection {
            case .all:
                break
            case .favorites:
                if !asset.favorite { return false }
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

            if filterByColor {
                guard let target, asset.colors.contains(where: { $0.ratio >= 0.05 && $0.isClose(to: target) }) else { return false }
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
        let order = visibleOrder
        selectedAssetIDs = selectedAssetIDs.filter { order[$0] != nil }
        if selectedAssetID.map(selectedAssetIDs.contains) != true {
            selectedAssetID = order.first(in: selectedAssetIDs)
            if selectFirst, selectedAssetID == nil, let first = order.ids.first { selectAsset(first) }
        }
        if let anchor = lastClickedAssetID, order[anchor] == nil { lastClickedAssetID = selectedAssetID }
    }

    private func saveTagRetries() {
        guard let libraryRoot else { return }
        do { try AgentRetries(root: libraryRoot).save(failedTagIDs) }
        catch { report("待重试清单未能保存，退出前请先重试", keep: true) }
    }

    func retryTagging(_ requested: Set<String>) {
        let ids = requested.intersection(failedTagIDs)
        guard !ids.isEmpty, !isTagging else { return }
        requestAgentTagging(ids: Array(ids))
    }

    func requestAgentTagging(ids: [String]? = nil) {
        guard !isTagging else { return }
        guard isConnected, let client, let root = libraryRoot, let verifiedRoot else {
            report("请先连接素材库并配置 Agent 模型", keep: true)
            return
        }
        let chosen = ids.map(Set.init) ?? selectedAssetIDs
        let items = assets(matching: chosen).map {
            AgentBatch.Item(id: $0.id, filename: $0.filename, video: $0.kind == .video)
        }
        guard !items.isEmpty else { return }
        let destination = AgentRetries.key(verifiedRoot)
        let previous = editTask
        let batch = UUID().uuidString
        isTagging = true
        stopTagging = false
        taggingProgress = 0
        if notice?.retryIDs.isEmpty == false { notice = nil }
        taggingMessage = "正在识别 0/\(items.count)"
        Task { @MainActor [self] in
            defer { isTagging = false; stopTagging = false; taggingProgress = nil; taggingMessage = nil }
            await previous?.value
            var completed = 0, changed = 0
            var errors: [String] = []
            var remaining = Set(items.map(\.id))
            var queue = AgentBatch(items)
            typealias Response = (AgentBatch.Item, Result<LuminaClient.Recognition, Error>)
            await withTaskGroup(of: Response.self) { group in
                var running = 0
                while running > 0 || !queue.waiting.isEmpty {
                    guard root == libraryRoot else { group.cancelAll(); return }
                    let stopped = stopTagging || !isConnected || queue.pausedReason != nil
                    while !stopped, running < queue.concurrency, let item = queue.take(at: .now) {
                        running += 1
                        group.addTask {
                            var attempts = 0
                            while true {
                                do {
                                    try Task.checkCancellation()
                                    let result = try await client.recognize(assetID: item.id, batchID: batch,
                                                                            video: item.video, library: destination)
                                    return (item, .success(result))
                                } catch {
                                    guard !item.video, attempts < 2, !Task.isCancelled,
                                          AgentBatch.retryTransport(error) else { return (item, .failure(error)) }
                                    attempts += 1
                                    try? await Task.sleep(for: .seconds(attempts * 2))
                                }
                            }
                        }
                    }
                    if running == 0 {
                        if stopped { break }
                        let now = ContinuousClock.now
                        let delay = now.duration(to: queue.earliestStart)
                        if delay > .zero {
                            let seconds = delay.components.seconds + 1
                            let reason = now < queue.resumeAt ? "模型限流" : "控制请求频率"
                            taggingMessage = "\(reason) · \(seconds) 秒后继续 · 已处理 \(completed)/\(items.count)"
                            try? await Task.sleep(for: min(delay, .seconds(1)))
                        }
                        continue
                    }
                    taggingMessage = stopTagging ? "正在等待已提交的 \(running) 项完成"
                        : "正在识别 \(completed)/\(items.count) · 已写入 \(changed) 项"
                    guard let (item, result) = await group.next(), root == libraryRoot else { return }
                    running -= 1
                    switch result {
                    case .success(let response):
                        if response.changed { changed += 1 }
                        remaining.remove(item.id)
                        if failedTagIDs.remove(item.id) != nil { saveTagRetries() }
                        let updated = InspirationAsset(server: response.asset, libraryRoot: remote == nil ? root : nil)
                        if let current = asset(item.id), updated.id == item.id, updated.modifiedAt >= current.modifiedAt {
                            replaceAsset(updated)
                        }
                    case .failure(let error):
                        if let limit = AgentBatch.Limit.from(error) {
                            queue.throttled(item, by: limit, at: .now)
                            continue
                        }
                        errors.append("\(item.filename) · \(error.localizedDescription)")
                        if asset(item.id) != nil, failedTagIDs.insert(item.id).inserted { saveTagRetries() }
                    }
                    completed += 1
                    taggingProgress = Double(completed) / Double(items.count)
                }
            }
            guard root == libraryRoot else { return }
            remaining = remaining.filter { asset($0) != nil }
            failedTagIDs.formUnion(remaining)
            saveTagRetries()
            var message = "Agent 建议 · 已更新 \(changed) 项"
            let unchanged = completed - changed - errors.count
            if unchanged > 0 { message += " · 无变化 \(unchanged) 项" }
            if !errors.isEmpty { message += " · 失败 \(errors.count) 项" }
            if !queue.waiting.isEmpty {
                let reason = queue.pausedReason ?? (isConnected ? "已停止" : "连接中断")
                message += " · \(reason)，\(queue.waiting.count) 项未完成"
                errors += queue.waiting.map { "\($0.filename) · \(reason)" }
            }
            if remaining.isEmpty && changed > 0 { message += " · ⌘⌥Z 撤销" }
            report(message, errors: errors, retryIDs: remaining)
        }
    }

    func toggleFavorite(_ asset: InspirationAsset) {
        edit(asset.id, .init(setFavorite: !asset.favorite))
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
        edit(assetID, .init(setNotes: notes), message: isConnected ? "备注已保存" : "演示模式 · 备注仅在当前窗口保留")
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
                    if let notes = patch.setNotes { drafts.acknowledge(id, saved: notes) }
                    replaceAsset(InspirationAsset(server: updated, libraryRoot: remote == nil ? root : nil))
                    if let message { report(message) }
                } catch {
                    guard root == libraryRoot else { return }
                    report("更新素材失败 · \(error.localizedDescription)", keep: true, assetID: id)
                }
            }
            return
        }
        guard var asset = asset(id) else { return }
        pushUndoSnapshot()
        if let tags = patch.addTags { asset.tags = Self.normalizeTags(asset.tags + tags) }
        if let tags = patch.removeTags { asset.tags.removeAll { tags.contains($0) } }
        if let folders = patch.setFolders { asset.folders = folders }
        if let caption = patch.setAICaption { asset.aiCaption = caption }
        if let favorite = patch.setFavorite { asset.favorite = favorite }
        if let rating = patch.setRating { asset.rating = rating }
        if let notes = patch.setNotes { asset.notes = notes; drafts.acknowledge(id, saved: notes) }
        replaceAsset(asset)
        if let message { report(message) }
    }

    func isAssetSelected(_ id: String) -> Bool {
        selectedAssetIDs.contains(id) || selectedAssetID == id
    }

    func selectAsset(_ id: String, toggle: Bool = false, extendRange: Bool = false) {
        if extendRange, let anchor = lastClickedAssetID {
            let order = visibleOrder
            if let a = order[anchor], let b = order[id] {
                let slice = order.ids[min(a, b)...max(a, b)]
                if toggle { selectedAssetIDs.formUnion(slice) }
                else { selectedAssetIDs = Set(slice) }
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
        let ids = visibleOrder.ids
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
            let order = visibleOrder
            return selectedAssetIDs.sorted { (order[$0] ?? .max) < (order[$1] ?? .max) }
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
            report("文件夹名称需为 1 到 64 个字符，不能包含 / 或 \\", keep: true)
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
                    report(name.map { "已重命名文件夹为「\($0)」" } ?? "已删除分类「\(old)」（素材已保留）")
                } else if let name {
                    report("已新建文件夹「\(name)」")
                    if !ids.isEmpty { moveAssets(ids, toFolder: name) }
                }
            } catch {
                guard root == libraryRoot else { return }
                report("更新文件夹失败 · \(error.localizedDescription)", keep: true)
            }
        }
    }

    func moveAssets(_ assetIDs: [String], toFolder targetFolder: String) {
        let target = targetFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = Set(assetIDs)
        let source: String? = if case .folder(let folder) = selection { folder } else { nil }
        guard canEdit, !ids.isEmpty, !target.isEmpty, target != source else { return }

        var changes: [String: [String]] = [:]
        for item in assets(matching: ids) {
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
            report("已移动 \(moved)/\(changes.count) 个素材到「\(target)」" + (failure.map { "，失败原因：\($0)" } ?? ""), keep: failure != nil)
        }
    }

    func toggleFolder(_ folder: String, forAssetID id: String) {
        guard let asset = asset(id) else { return }
        if asset.folders.contains(folder) {
            removeFolder(folder, fromAssetID: id)
        } else {
            edit(id, .init(setFolders: asset.folders + [folder]), message: "已归类到「\(folder)」")
        }
    }

    func removeFolder(_ folder: String, fromAssetID id: String) {
        guard let asset = asset(id) else { return }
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
                report("已删除 \(deleted.count)/\(targets.count) 个素材" + (failure.map { "，失败原因：\($0)" } ?? ""), keep: failure != nil)
            }
        } else {
            pushUndoSnapshot()
            removeFromList(targets)
            report("已删除 \(targets.count) 个素材（演示模式）")
        }
    }

    nonisolated private static func retireSource(_ url: URL, expectedHash: String) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var opened = stat(), current = stat()
        guard fstat(file.fileDescriptor, &opened) == 0 else { throw ConnectionFailure("无法确认原件身份") }
        var digest = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { digest.update(data: data) }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expectedHash,
              lstat(url.path, &current) == 0, opened.st_ino == current.st_ino, opened.st_dev == current.st_dev,
              opened.st_size == current.st_size, opened.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec,
              opened.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec else {
            throw ConnectionFailure("原件已被替换")
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func migrateAssets(_ ids: [String]) {
        guard canEdit, isConnected, !isMigrating, let client else { return }
        guard remote == nil else { report("请在原件所在的 Mac 上执行迁移", keep: true); return }
        let chosen = Set(ids)
        let targets = assets(matching: chosen).filter { $0.externalPath != nil }
        guard !targets.isEmpty else { report("所选素材已在素材库"); return }
        let root = libraryRoot
        migrations += 1
        Task {
            defer { migrations -= 1; migrationProgress = nil; migrationLabel = nil }
            var migrated = 0, retained = 0
            var failures: [String] = []
            for (index, asset) in targets.enumerated() {
                guard root == libraryRoot, isConnected else { return }
                migrationProgress = Double(index) / Double(targets.count)
                migrationLabel = "正在迁移 \(index + 1)/\(targets.count) · \(asset.filename)"
                guard let url = asset.localURL, let hash = asset.contentHash, !hash.isEmpty else {
                    failures.append("\(asset.filename) 请在来源设备核对原件")
                    continue
                }
                do {
                    let updated = try await client.migrateAsset(id: asset.id, sourceURL: url, expectedHash: hash)
                    guard root == libraryRoot else { return }
                    replaceAsset(InspirationAsset(server: updated, libraryRoot: root))
                    migrated += 1
                    if asset.externalOwner == LuminaClient.deviceID {
                        do { try await Task.detached { try Self.retireSource(url, expectedHash: hash) }.value }
                        catch { retained += 1 }
                    } else { retained += 1 }
                } catch { failures.append("\(asset.filename) · \(error.localizedDescription)") }
            }
            guard root == libraryRoot else { return }
            var message = "已迁移 \(migrated)/\(targets.count) 项"
            if retained > 0 { message += " · \(retained) 项保留了原件，请核对来源或权限" }
            if let first = failures.first { message += " · 失败 \(failures.count) 项，\(first)" }
            report(message, errors: failures, keep: retained > 0)
        }
    }

    func migrateAsset(_ id: String) {
        migrateAssets([id])
    }

    private func forgetTagRetries(_ deleted: Set<String>) {
        guard !failedTagIDs.isDisjoint(with: deleted) else { return }
        failedTagIDs.subtract(deleted)
        saveTagRetries()
    }

    func clearPreviews(_ ids: Set<String>) {
        for id in ids {
            drafts.remove(id)
            thumbnailTasks.removeValue(forKey: id)?.cancel()
            if let url = videoPreviewURLs.removeValue(forKey: id) { try? FileManager.default.removeItem(at: url) }
            thumbnailCache.removeObject(forKey: id as NSString)
            resolvedAspectRatios.removeValue(forKey: id)
        }
    }

    private func removeFromList(_ ids: Set<String>) {
        clearPreviews(ids)
        forgetTagRetries(ids)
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
                        report("已撤销：\(summary)")
                    } else {
                        report("没有可撤销的操作")
                    }
                } catch {
                    report("撤销失败：\(error.localizedDescription)")
                }
            }
            return
        }
        guard let previous = undoStack.popLast() else { return }
        assets = previous
        report("已撤销上一次修改")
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
        let files = urls.filter(\.isFileURL)
        enqueueImport(count: files.count, folder: folder) { .file(files[$0], preserve: preserveOriginal) }
    }

    func collectShare(autoTag: Bool) {
        let text = shareDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isConnected, !stopAfterCurrent, !text.isEmpty else { return }
        showShare = false
        shareDraft = ""
        enqueueImport(count: 1, folder: activeImportFolder) { _ in .share(text, autoTag: autoTag) }
    }

    func importDrops(_ drops: [MediaDrop], folder: String?) {
        enqueueImport(count: drops.count, folder: folder) { try await drops[$0].resolve() }
    }

    private func enqueueImport(count: Int, folder: String?, source: @escaping @Sendable (Int) async throws -> ImportSource) {
        guard count > 0, canEdit else { return }
        guard !stopAfterCurrent else {
            report("正在停止导入，请在停止后重新拖入", keep: true)
            return
        }
        let root = libraryRoot, previous = importTask
        if previous == nil {
            stopAfterCurrent = false
            remainingImports = 0
            importProgress = 0
            importProgressLabel = "准备导入 \(count) 项"
        }
        remainingImports += count
        let batch = UUID()
        queuedImportID = batch
        importTask = Task {
            await previous?.value
            activeImportID = batch
            defer {
                activeImportID = nil
                if queuedImportID == batch {
                    importTask = nil
                    queuedImportID = nil
                    remainingImports = 0
                    stopAfterCurrent = false
                    importProgress = nil
                    importProgressLabel = nil
                }
            }
            guard root == libraryRoot else { return }
            if stopAfterCurrent {
                if notice == nil { report("已停止导入") }
                return
            }
            let connected = isConnected
            let target = connected ? client : nil
            var imported = 0, duplicates = 0, errors: [String] = []
            var saved: [String] = []
            var lastDuplicate: String?
            for index in 0..<count {
                if stopAfterCurrent { break }
                defer { remainingImports -= 1 }
                guard root == libraryRoot, connected == isConnected else { return }
                importProgress = Double(index) / Double(count)
                var itemName = "第 \(index + 1) 项"
                importProgressLabel = "正在读取 \(index + 1)/\(count)"
                do {
                    let item = try await source(index)
                    guard root == libraryRoot, connected == isConnected else { return }
                    guard let target else {
                        guard case .file(let url, _) = item, !connected, root == nil else { throw ConnectionFailure("请先连接素材库") }
                        let asset = await Self.buildLocalPreviewAsset(from: url)
                        guard !isConnected else { return }
                        assets.insert(asset, at: 0)
                        selectAsset(asset.id)
                        imported += 1
                        continue
                    }
                    let name: String
                    switch item {
                    case .file(let url, _), .link(let url): name = url.lastPathComponent
                    case .bytes(_, let filename): name = filename
                    case .share: name = "分享链接"
                    }
                    if !name.isEmpty { itemName = name }
                    importProgressLabel = "导入 \(index + 1)/\(count) · \(name)"
                    let progress: @Sendable (Double) -> Void = { [self] value in
                        Task { @MainActor in
                            guard self.activeImportID == batch, let current = self.importProgress else { return }
                            let next = (Double(index) + min(0.98, value)) / Double(count)
                            if next > current { self.importProgress = next }
                        }
                    }
                    let results: [LuminaClient.ImportEnvelope]
                    switch item {
                    case .file(let url, let preserve):
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        if remote != nil || !preserve {
                            results = [try await target.upload(url, folder: folder, progress: progress)]
                        } else {
                            results = [try await target.importLocal(path: url.path, folder: folder, preserveOriginal: true)]
                        }
                    case .link(let url):
                        results = [try await target.ingestRemote(mediaURL: url, sourceURL: url, pageURL: url, folder: folder)]
                    case .bytes(let data, let filename):
                        results = [try await target.upload(data: data, filename: filename, folder: folder, progress: progress)]
                    case .share(let text, let autoTag):
                        guard let verifiedRoot else { throw ConnectionFailure("请先连接素材库") }
                        let collector = try ShareCollector(client: target, root: verifiedRoot, folder: folder, autoTag: autoTag)
                        do {
                            let batch = try await collector.collect(text) { label, ratio in
                                self.importProgressLabel = label
                                self.importProgress = ratio
                            } stop: { self.stopAfterCurrent || self.libraryRoot != root }
                            results = batch.saved
                            errors.append(contentsOf: batch.failures)
                            if !batch.failures.isEmpty && shareDraft.isEmpty { shareDraft = text }
                        } catch {
                            if shareDraft.isEmpty { shareDraft = text }
                            throw error
                        }
                    }
                    for result in results {
                        if result.status == "duplicate" {
                            duplicates += 1
                            lastDuplicate = result.duplicateOf ?? result.id
                        } else {
                            imported += 1
                            saved.append(result.id)
                        }
                    }
                } catch { errors.append("\(itemName) · \(error.localizedDescription)") }
                importProgress = Double(index + 1) / Double(count)
            }
            guard root == libraryRoot else { return }
            if let target, imported + duplicates > 0 {
                importProgressLabel = "正在核对入库结果"
                do { try await syncChanges(target) } catch { await connectAndReload() }
                guard root == libraryRoot else { return }
                if saved.contains(where: { order[$0] == nil }) { await connectAndReload() }
                guard root == libraryRoot else { return }
            }
            var message = connected ? "新增 \(imported) 项" : "演示模式 · 预览 \(imported) 项，未保存"
            if let folder, imported > 0, connected { message += " · \(folder)" }
            if stopAfterCurrent && remainingImports > 0 { message += " · 已停止，剩余 \(remainingImports) 项未处理" }
            if duplicates > 0 { message += " · 重复 \(duplicates) 项" }
            if let first = errors.first { message += " · 失败 \(errors.count) 项，\(first)" }
            var hidden: String?
            if let id = saved.last ?? lastDuplicate {
                if visibleOrder[id] != nil { selectAsset(id) }
                else if let item = asset(id) {
                    hidden = id
                    message += " · 当前筛选未显示，所在分类为" + (item.folders.isEmpty ? "未分类" : item.folders.joined(separator: "、"))
                }
                let missing = Set(saved).count { order[$0] == nil }
                if missing > 0 { message += " · \(missing) 项待刷新核对" }
            }
            report(message, errors: errors, keep: hidden != nil || stopAfterCurrent, assetID: hidden ?? saved.last ?? lastDuplicate)
        }
    }

    private func replaceAsset(_ updated: InspirationAsset) {
        let currentOrder = order
        guard let index = currentOrder[updated.id] else { return }
        assets[index] = updated
        // Metadata may change the filtered order, but never the backing ID sequence.
        cachedOrder = currentOrder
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
