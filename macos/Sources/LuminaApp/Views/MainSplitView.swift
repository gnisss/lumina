import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct MainSplitView: View {
    @Environment(AssetStore.self) private var store
    @State private var showInspector = true

    var body: some View {
        @Bindable var bindableStore = store

        NavigationSplitView {
            SidebarView(selection: $bindableStore.selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
        } detail: {
            ZStack(alignment: .bottom) {
                AssetGridCanvasView()

                VStack(spacing: 10) {
                    if let progress = store.importProgress, let label = store.importProgressLabel {
                        HStack(spacing: 10) {
                            if progress > 0.001 {
                                ProgressView(value: progress)
                                    .frame(width: 150)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(width: 150)
                            }
                            Text(label)
                                .font(.callout)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                    }
                    if let message = store.taggingMessage {
                        HStack(spacing: 10) {
                            if store.isTagging { ProgressView().controlSize(.small) }
                            Text(message).font(.callout).lineLimit(2).help(message)
                            if !store.isTagging {
                                if !store.failedTagIDs.isEmpty {
                                    Button("重试失败项") { store.requestAgentTagging(ids: store.failedTagIDs) }
                                        .buttonStyle(.borderless)
                                }
                                Button { store.taggingMessage = nil } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("关闭识别结果")
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                    }
                    if store.selectedAssetIDs.count > 1 {
                        MultiSelectActionBar()
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    FloatingSearchBar(query: $bindableStore.searchQuery)
                }
                .padding(.bottom, 20)
                .padding(.horizontal, 24)
                .animation(.easeOut(duration: 0.16), value: store.selectedAssetIDs.count > 1)
            }
            .safeAreaInset(edge: .top, spacing: 0) { UpdateBanner() }
            .inspector(isPresented: $showInspector) {
                InspectorView()
                    .inspectorColumnWidth(min: 270, ideal: 300, max: 360)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 5) {
                    Image(systemName: "square.grid.3x3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $bindableStore.cardWidth, in: 100...460)
                        .controlSize(.small)
                        .frame(width: 96)
                        .accessibilityLabel("缩略图大小")
                    Image(systemName: "square.grid.2x2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
                .help("调整缩略图显示大小")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Picker("排序依据", selection: $bindableStore.sortField) {
                        ForEach(AssetSort.allCases, id: \.self) { field in
                            Text(field.rawValue).tag(field)
                        }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Picker("排序方向", selection: $bindableStore.sortAscending) {
                        Text("升序").tag(true)
                        Text("降序").tag(false)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                }
                .help("排序 · \(store.sortField.rawValue) · \(store.sortAscending ? "升序" : "降序")")

                Menu {
                    Picker("最低评分", selection: $bindableStore.minRating) {
                        Text("全部评分").tag(0)
                        ForEach(1...5, id: \.self) { star in
                            Text("至少 \(star) 星").tag(star)
                        }
                    }
                } label: {
                    Label(
                        store.minRating > 0 ? "\(store.minRating)★+" : "筛选",
                        systemImage: store.minRating > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                    )
                }

                Button {
                    Task { await store.connectAndReload() }
                } label: {
                    Label("刷新素材库", systemImage: "arrow.clockwise")
                }
                .help("重新读取素材库")
                .disabled(!store.isConnected && store.remote == nil)

                Button {
                    if store.settingsTab == .updates { store.settingsTab = .server }
                    store.showConnectionSheet = true
                } label: {
                    Label(
                        store.isConnected ? "已连接" : "连接设置",
                        systemImage: store.isConnected ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
                    )
                }
                .help(store.isConnected ? "已连接\(store.connectionName) · 连接设置" : "配置素材库连接")

                Button {
                    store.importLocalFiles()
                } label: {
                    Label("导入素材", systemImage: "plus")
                }

                if !store.selectedAssetIDs.isEmpty {
                    Button {
                        store.requestAgentTagging()
                    } label: {
                        Label(store.agentButtonTitle, systemImage: "sparkles")
                    }
                    .help(store.agentButtonTitle + " · 自动增删标签、填写描述和匹配已有分类")
                    .disabled(store.isTagging)
                }

                Button {
                    showInspector.toggle()
                } label: {
                    Label("检查器", systemImage: "sidebar.right")
                }
            }
        }
        .sheet(isPresented: $bindableStore.showConnectionSheet) {
            ServerConnectionSheet()
        }
        .sheet(isPresented: $bindableStore.showNewFolderSheet) {
            FolderNameSheet(
                title: store.newFolderAssignAssetIDs.isEmpty ? "新建文件夹" : "新建文件夹并移入素材",
                initialName: "",
                confirmLabel: "创建"
            ) { name in
                let targets = store.newFolderAssignAssetIDs
                store.newFolderAssignAssetIDs = []
                store.createFolder(name, assigningToAssetIDs: targets)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { store.renamingFolder != nil },
                set: { if !$0 { store.renamingFolder = nil } }
            )
        ) {
            if let folder = store.renamingFolder {
                FolderNameSheet(
                    title: "重命名文件夹",
                    initialName: folder,
                    confirmLabel: "保存"
                ) { newName in
                    store.renamingFolder = nil
                    store.renameFolder(folder, to: newName)
                }
            }
        }
        .confirmationDialog(
            "确认删除选中的 \(store.pendingDeletion.count) 个素材？",
            isPresented: Binding(
                get: { !store.pendingDeletion.isEmpty },
                set: { if !$0 { store.pendingDeletion = [] } }
            ),
            titleVisibility: .visible,
            presenting: store.pendingDeletion
        ) { targets in
            Button("删除素材", role: .destructive) { store.deleteAssets(targets) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text(store.isConnected ? "将从「\(store.connectionName)」永久移除原文件及元数据。" : "演示模式下仅从当前列表移除。")
        }
        .overlay {
            if let asset = store.previewAsset {
                AssetLightboxOverlay(asset: asset)
                    .transition(.opacity)
                    .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: store.previewAssetID)
    }
}

private struct SidebarView: View {
    @Environment(AssetStore.self) private var store
    @Binding var selection: SidebarDestination
    @State private var dropTargetFolder: String?
    @State private var deletingFolder: String?

    var body: some View {
        let counts = store.facets
        List(selection: $selection) {
            Section("素材库") {
                Label("全部灵感", systemImage: "square.grid.2x2")
                    .symbolRenderingMode(.hierarchical)
                    .badge(store.assets.count)
                    .tag(SidebarDestination.all)

                Label("待整理（无标签）", systemImage: "tray")
                    .symbolRenderingMode(.hierarchical)
                    .badge(counts.untagged)
                    .tag(SidebarDestination.untagged)

                Label("视频素材", systemImage: "film")
                    .symbolRenderingMode(.hierarchical)
                    .badge(counts.videos)
                    .tag(SidebarDestination.videos)
            }

            Section {
                if store.allFolders.isEmpty {
                    Button {
                        store.requestNewFolder()
                    } label: {
                        Label("新建文件夹...", systemImage: "folder.badge.plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(store.allFolders, id: \.self) { folder in
                        Label(folder, systemImage: "folder")
                            .badge(counts.folderCounts[folder, default: 0])
                            .padding(.vertical, 2)
                            .padding(.horizontal, 4)
                            .background {
                                if dropTargetFolder == folder {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.22))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                        }
                                }
                            }
                            .tag(SidebarDestination.folder(folder))
                            .contextMenu {
                                Button("重命名文件夹...") {
                                    store.renamingFolder = folder
                                }
                                Divider()
                                Button("删除文件夹", role: .destructive) {
                                    deletingFolder = folder
                                }
                            }
                            .onDrop(
                                of: [.plainText],
                                isTargeted: Binding(
                                    get: { dropTargetFolder == folder },
                                    set: { isTargeted in
                                        if isTargeted {
                                            dropTargetFolder = folder
                                        } else if dropTargetFolder == folder {
                                            dropTargetFolder = nil
                                        }
                                    }
                                )
                            ) { providers in
                                handleAssetDrop(providers, into: folder)
                            }
                    }
                }
            } header: {
                HStack(spacing: 4) {
                    Text("文件夹")
                    Spacer()
                    Button {
                        store.requestNewFolder()
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .symbolRenderingMode(.hierarchical)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 12)
                    .help("新建文件夹 (⌘⇧N)")
                    .accessibilityLabel("新建文件夹")
                }
            }

            if !store.allTags.isEmpty {
                Section("标签") {
                    ForEach(store.allTags, id: \.self) { tag in
                        Label(tag, systemImage: "tag")
                            .badge(counts.tagCounts[tag, default: 0])
                            .tag(SidebarDestination.tag(tag))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            if case .folder(let name) = selection { deletingFolder = name }
        }
        .alert(
            "删除文件夹「\(deletingFolder ?? "")」？",
            isPresented: Binding(
                get: { deletingFolder != nil },
                set: { if !$0 { deletingFolder = nil } }
            ),
            presenting: deletingFolder
        ) { name in
            Button("删除分类（保留素材）", role: .destructive) { store.deleteFolder(name) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("仅移除此分类，保留素材原文件、其他分类、标签和备注。")
        }
        .onChange(of: store.libraryRoot) { deletingFolder = nil }
    }

    private func handleAssetDrop(_ providers: [NSItemProvider], into folder: String) -> Bool {
        let store = self.store
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let raw: String?
                if let str = item as? String {
                    raw = str
                } else if let nsStr = item as? NSString {
                    raw = nsStr as String
                } else if let data = item as? Data {
                    raw = String(data: data, encoding: .utf8)
                } else {
                    raw = nil
                }
                guard let raw, let ids = Self.parseDraggedAssetIDs(raw), !ids.isEmpty else { return }
                Task { @MainActor in
                    store.moveAssets(ids, toFolder: folder)
                }
            }
        }
        return accepted
    }

    nonisolated private static func parseDraggedAssetIDs(_ raw: String) -> [String]? {
        let prefix = "lumina-assets:"
        guard raw.hasPrefix(prefix) else { return nil }
        let ids = raw
            .dropFirst(prefix.count)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ids.isEmpty ? nil : ids
    }
}

private struct AssetGridCanvasView: View {
    @Environment(AssetStore.self) private var store
    @State private var isDropTargeted = false
    @State private var cardFrames: [String: CGRect] = [:]
    @State private var marqueeStart: CGPoint?
    @State private var marqueeCurrent: CGPoint?
    @State private var marqueeBaseSelection: Set<String> = []

    private let spacing: CGFloat = 12
    private let horizontalPadding: CGFloat = 16
    private let canvasCoordSpace = "masonry-canvas"

    private var marqueeRect: CGRect? {
        guard let start = marqueeStart, let current = marqueeCurrent else { return nil }
        return CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    var body: some View {
        let items = store.filteredAssets
        let selected = store.selectedAssetIDs
        let groupPayload = selected.count > 1 ? "lumina-assets:" + selected.joined(separator: ",") : ""
        Group {
            if items.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的素材", systemImage: "magnifyingglass")
                } description: {
                    Text("可以调整筛选条件、清空搜索词，或直接将图片/视频拖入窗口导入。")
                } actions: {
                    Button("清空筛选") {
                        store.searchQuery = ""
                        store.minRating = 0
                        store.colorFilterHex = nil
                        store.selection = .all
                    }
                    .buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let usableWidth = max(store.cardWidth, proxy.size.width - horizontalPadding * 2)
                    let columnCount = max(1, Int((usableWidth + spacing) / (store.cardWidth + spacing)))
                    let columnWidth = max(80, (usableWidth - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount))
                    let distributed = distributeMasonry(items: items, columnCount: columnCount, columnWidth: columnWidth)

                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            HStack(alignment: .top, spacing: spacing) {
                                ForEach(0..<columnCount, id: \.self) { colIndex in
                                    LazyVStack(spacing: spacing) {
                                        ForEach(distributed[colIndex]) { entry in
                                            let grouped = selected.count > 1 && selected.contains(entry.id)
                                            let dragPayload = grouped ? groupPayload : "lumina-assets:" + entry.id
                                            AssetCardView(
                                                asset: entry.asset,
                                                isSelected: store.isAssetSelected(entry.asset.id),
                                                showCheckmark: store.selectedAssetIDs.count > 1 && store.isAssetSelected(entry.asset.id),
                                                aspectRatio: entry.aspectRatio
                                            )
                                            .onGeometryChange(for: CGRect.self) { geo in
                                                geo.frame(in: .named(canvasCoordSpace))
                                            } action: { newFrame in
                                                cardFrames[entry.asset.id] = newFrame
                                            }
                                            .onTapGesture(count: 2) {
                                                store.selectAsset(entry.asset.id)
                                                store.previewAssetID = entry.asset.id
                                            }
                                            .onTapGesture {
                                                let flags = NSEvent.modifierFlags
                                                store.selectAsset(
                                                    entry.asset.id,
                                                    toggle: flags.contains(.command),
                                                    extendRange: flags.contains(.shift)
                                                )
                                            }
                                            .draggable(dragPayload) {
                                                DragAssetsPreview(
                                                    count: grouped ? selected.count : 1,
                                                    filename: entry.asset.filename
                                                )
                                            }
                                            .contextMenu {
                                                cardContextMenu(for: entry.asset)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, horizontalPadding)
                            .padding(.top, 12)
                            .padding(.bottom, store.selectedAssetIDs.count > 1 ? 148 : 92)
                            .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)

                            if let rect = marqueeRect {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.16))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1)
                                    }
                                    .frame(width: rect.width, height: rect.height)
                                    .offset(x: rect.minX, y: rect.minY)
                                    .allowsHitTesting(false)
                            }
                        }
                        .coordinateSpace(name: canvasCoordSpace)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !NSEvent.modifierFlags.contains(.command) && !NSEvent.modifierFlags.contains(.shift) {
                                store.clearSelection()
                            }
                        }
                        // Keep the marquee gesture cooperative with the system
                        // drag-and-drop recognizer. A regular gesture here can
                        // consume an external Finder/browser drag before the
                        // enclosing drop destination gets the drop.
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .named(canvasCoordSpace))
                                .onChanged { value in
                                    if marqueeStart == nil {
                                        marqueeStart = value.startLocation
                                        let flags = NSEvent.modifierFlags
                                        marqueeBaseSelection = (flags.contains(.command) || flags.contains(.shift))
                                            ? store.selectedAssetIDs
                                            : []
                                    }
                                    marqueeCurrent = value.location
                                    updateMarqueeSelection(visibleIDs: items.map(\.id))
                                }
                                .onEnded { _ in
                                    marqueeStart = nil
                                    marqueeCurrent = nil
                                    marqueeBaseSelection = []
                                }
                        )
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: items.map(\.id)) { _, ids in
            store.reconcileSelection()
            let visible = Set(ids)
            cardFrames = cardFrames.filter { visible.contains($0.key) }
        }
        // Browsers expose different representations for the same drag. Declare
        // each supported public type so macOS offers the drop destination for
        // URL-only, file, image-data and plain-text drags alike.
        .contentShape(Rectangle())
        .onDrop(
            of: [
                UTType.fileURL,
                UTType.url,
                UTType.image,
                UTType.movie,
                UTType.data,
                UTType.plainText,
                UTType.utf8PlainText
            ],
            isTargeted: $isDropTargeted
        ) { providers in
            handleFileDrop(providers)
        }
    }

    private struct MasonryEntry: Identifiable {
        let asset: InspirationAsset
        let aspectRatio: CGFloat
        var id: String { asset.id }
    }

    /// Greedy shortest-column placement using each asset's exact display aspect ratio
    /// (zero cropping or distortion at any slider size).
    private func distributeMasonry(
        items: [InspirationAsset],
        columnCount: Int,
        columnWidth: CGFloat
    ) -> [[MasonryEntry]] {
        var columns = Array(repeating: [MasonryEntry](), count: columnCount)
        var heights = Array(repeating: CGFloat(0), count: columnCount)

        for asset in items {
            let ratio = store.effectiveAspectRatio(for: asset)
            let cardHeight = max(24, columnWidth / ratio)
            var shortest = 0
            for idx in 1..<columnCount where heights[idx] < heights[shortest] {
                shortest = idx
            }
            columns[shortest].append(MasonryEntry(asset: asset, aspectRatio: ratio))
            heights[shortest] += cardHeight + spacing
        }
        return columns
    }

    @ViewBuilder
    private func cardContextMenu(for asset: InspirationAsset) -> some View {
        let targets = store.dragIDs(for: asset.id)
        Button("查看大图") {
            store.selectAsset(asset.id)
            store.previewAssetID = asset.id
        }

        Menu(targets.count > 1 ? "移动选中的 \(targets.count) 项到文件夹" : "移动到文件夹") {
            ForEach(store.allFolders, id: \.self) { folder in
                Button {
                    store.moveAssets(targets, toFolder: folder)
                } label: {
                    Label(folder, systemImage: "folder")
                }
            }
            if !store.allFolders.isEmpty {
                Divider()
            }
            Button {
                store.requestNewFolder(assigningToAssetIDs: targets)
            } label: {
                Label("新建文件夹并移入...", systemImage: "folder.badge.plus")
            }
        }

        if targets.count == 1 {
            Menu("同时归类到文件夹") {
                ForEach(store.allFolders, id: \.self) { folder in
                    Button {
                        store.toggleFolder(folder, forAssetID: asset.id)
                    } label: {
                        if asset.folders.contains(folder) {
                            Label(folder, systemImage: "checkmark")
                        } else {
                            Text(folder)
                        }
                    }
                }
            }
        }

        Button(targets.count > 1 ? "Agent 建议（\(targets.count) 项）" : "Agent 建议") {
            store.requestAgentTagging(ids: targets)
        }
        .disabled(store.isTagging)

        if let url = asset.localURL, FileManager.default.fileExists(atPath: url.path) {
            Button("在 Finder 显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }

        Divider()

        Button(targets.count > 1 ? "删除选中的 \(targets.count) 项" : "删除素材", role: .destructive) {
            store.pendingDeletion = targets
        }
    }

    private func updateMarqueeSelection(visibleIDs: [String]) {
        guard let rect = marqueeRect else { return }
        var hits = marqueeBaseSelection
        for id in visibleIDs {
            if let frame = cardFrames[id], rect.intersects(frame) {
                hits.insert(id)
            }
        }
        store.selectedAssetIDs = hits
        if let current = store.selectedAssetID, !hits.contains(current) {
            store.selectedAssetID = visibleIDs.first { hits.contains($0) }
        } else if store.selectedAssetID == nil {
            store.selectedAssetID = visibleIDs.first { hits.contains($0) }
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let store = self.store
        let supportedTypes = [
            UTType.fileURL.identifier,
            UTType.url.identifier,
            UTType.image.identifier,
            UTType.movie.identifier,
            UTType.data.identifier,
            UTType.plainText.identifier,
            UTType.utf8PlainText.identifier
        ]
        let acceptedProviders = providers.filter { provider in
            supportedTypes.contains { provider.hasItemConformingToTypeIdentifier($0) }
        }
        guard !acceptedProviders.isEmpty else { return false }

        for provider in acceptedProviders {
            Self.loadDropProvider(DropProvider(value: provider), into: store, folder: store.activeImportFolder)
        }
        return true
    }

    /// Read one provider with a deterministic fallback chain. Browser drags
    /// frequently advertise image bytes and a page URL together. The byte
    /// representation can be unavailable for a protected or lazy-loaded image,
    /// so a failed byte read must continue to the URL representation.
    private struct DropProvider: @unchecked Sendable {
        let value: NSItemProvider
    }

    private nonisolated static func loadDropProvider(_ wrapped: DropProvider, into store: AssetStore, folder: String?) {
        let provider = wrapped.value
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = urlFromDropItem(item) {
                    submitDropURL(url, to: store, folder: folder)
                    return
                }
                loadDropDataOrURL(wrapped, into: store, folder: folder)
            }
            return
        }
        loadDropDataOrURL(wrapped, into: store, folder: folder)
    }

    private nonisolated static func loadDropDataOrURL(_ wrapped: DropProvider, into store: AssetStore, folder: String?) {
        let provider = wrapped.value
        let dataTypes = [
            UTType.png,
            UTType.jpeg,
            UTType.heic,
            UTType.gif,
            UTType.webP,
            UTType.image,
            UTType.movie,
            UTType.data
        ].filter { provider.hasItemConformingToTypeIdentifier($0.identifier) }

        loadDropData(wrapped, types: dataTypes, index: 0, into: store, folder: folder)
    }

    private nonisolated static func loadDropData(
        _ wrapped: DropProvider,
        types: [UTType],
        index: Int,
        into store: AssetStore,
        folder: String?
    ) {
        guard index < types.count else {
            loadDropURLOrText(wrapped, into: store, folder: folder)
            return
        }
        let type = types[index]
        let provider = wrapped.value
        let suggestedName = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
            guard let data, !data.isEmpty else {
                loadDropData(wrapped, types: types, index: index + 1, into: store, folder: folder)
                return
            }
            if let suggestedName, !suggestedName.isEmpty, !isGenericDropName(suggestedName) {
                submitDropData(data, type: type, suggestedName: suggestedName, into: store, folder: folder)
            } else if wrapped.value.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                wrapped.value.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    let urlName = urlFromDropItem(item)?.lastPathComponent
                    submitDropData(data, type: type, suggestedName: urlName, into: store, folder: folder)
                }
            } else {
                submitDropData(data, type: type, suggestedName: nil, into: store, folder: folder)
            }
        }
    }

    private nonisolated static func loadDropURLOrText(_ wrapped: DropProvider, into store: AssetStore, folder: String?) {
        let provider = wrapped.value
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = urlFromDropItem(item) {
                    submitDropURL(url, to: store, folder: folder)
                    return
                }
                loadDropText(wrapped, into: store, folder: folder)
            }
            return
        }
        loadDropText(wrapped, into: store, folder: folder)
    }

    private nonisolated static func loadDropText(_ wrapped: DropProvider, into store: AssetStore, folder: String?) {
        let provider = wrapped.value
        let textType = [UTType.utf8PlainText, UTType.plainText].first {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }
        guard let textType else { return }
        provider.loadItem(forTypeIdentifier: textType.identifier, options: nil) { item, _ in
            guard let raw = stringFromDropItem(item),
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            submitDropURL(url, to: store, folder: folder)
        }
    }

    private nonisolated static func urlFromDropItem(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let nsURL = item as? NSURL { return nsURL as URL }
        if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
        if let raw = item as? String {
            if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
            return URL(string: raw)
        }
        if let raw = item as? NSString {
            let value = raw as String
            if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
            return URL(string: value)
        }
        return nil
    }

    private nonisolated static func stringFromDropItem(_ item: NSSecureCoding?) -> String? {
        if let value = item as? String { return value }
        if let value = item as? NSString { return value as String }
        if let data = item as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }

    private nonisolated static func submitDropURL(_ url: URL, to store: AssetStore, folder: String?) {
        Task { @MainActor in
            if url.isFileURL {
                store.importURLs([url], folder: folder, preserveOriginal: true)
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                store.importDroppedURLs([url], folder: folder)
            }
        }
    }

    private nonisolated static func isGenericDropName(_ name: String) -> Bool {
        let base = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent.lowercased()
        return base == "dropped-image" || base == "dropped-video" || base == "image" || base == "video"
    }

    private nonisolated static func submitDropData(
        _ data: Data,
        type: UTType,
        suggestedName: String?,
        into store: AssetStore,
        folder: String?
    ) {
        let filename = dropFilename(data: data, type: type, suggestedName: suggestedName)
        Task { @MainActor in
            store.importDroppedData(data, filename: filename, folder: folder)
        }
    }

    private nonisolated static func dropFilename(data: Data, type: UTType, suggestedName: String?) -> String {
        let detectedExtension = detectedDropExtension(data)
        let extensionName = detectedExtension ?? type.preferredFilenameExtension ?? dropExtension(for: type)
        if let suggestedName {
            let name = URL(fileURLWithPath: suggestedName).deletingPathExtension().lastPathComponent
            if !name.isEmpty { return "\(name).\(extensionName)" }
        }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        return "import-\(suffix).\(extensionName)"
    }

    private nonisolated static func detectedDropExtension(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        if bytes.count >= 12, bytes[4...7] == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(bytes: bytes[8...11], encoding: .ascii)?.lowercased() ?? ""
            if brand.contains("avif") { return "avif" }
            if brand.contains("heic") || brand.contains("heix") || brand.contains("mif1") { return "heic" }
            if brand.contains("qt") { return "mov" }
            return "mp4"
        }
        if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "webm" }
        return nil
    }

    private nonisolated static func dropExtension(for type: UTType) -> String {
        if type.conforms(to: .jpeg) { return "jpg" }
        if type.conforms(to: .gif) { return "gif" }
        if type.conforms(to: .heic) { return "heic" }
        if type.conforms(to: .webP) { return "webp" }
        if type.conforms(to: .movie) { return "mov" }
        return "png"
    }
}

private struct AssetCardView: View {
    let asset: InspirationAsset
    let isSelected: Bool
    let showCheckmark: Bool
    let aspectRatio: CGFloat

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                AssetThumbnailView(asset: asset)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                        lineWidth: isSelected ? 2.5 : 1
                    )
            }
            .overlay(alignment: .topLeading) {
                if showCheckmark {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let durationText = asset.formattedDuration {
                    Text(durationText)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: .capsule)
                        .padding(8)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityLabel(asset.filename)
            .help(asset.filename)
    }
}

private struct AssetThumbnailView: View {
    @Environment(AssetStore.self) private var store
    let asset: InspirationAsset
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                let gradientColors = asset.colors.isEmpty
                    ? [Color.secondary.opacity(0.25), Color.secondary.opacity(0.1)]
                    : asset.colors.map(\.swiftUIColor)
                LinearGradient(
                    colors: gradientColors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(alignment: .center) {
                    Image(systemName: asset.kind.symbol)
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .task(id: "\(asset.id)-\(store.isConnected)-\(store.libraryRoot ?? "")") {
            let loaded = await store.loadThumbnail(for: asset)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

private struct FloatingSearchBar: View {
    @Environment(AssetStore.self) private var store
    @Binding var query: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle.magnifyingglass")
                .foregroundStyle(.secondary)

            if let hex = store.colorFilterHex {
                Button {
                    store.colorFilterHex = nil
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(ColorSwatch(hex: hex, ratio: 1).swiftUIColor)
                            .frame(width: 10, height: 10)
                        Text(hex)
                            .font(.caption2.monospaced())
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            TextField("用自然语言描述画面、风格、配色或标签...", text: $query)
                .textFieldStyle(.plain)
                .font(.body)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: 560)
        .glassEffect(.regular.interactive(), in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
    }
}

private struct InspectorView: View {
    @Environment(AssetStore.self) private var store
    @State private var newTagText = ""
    @State private var draftNotes = ""
    @State private var paletteCopied = false
    @State private var copiedResetTask: Task<Void, Never>?

    var body: some View {
        if let asset = store.selectedAsset {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(asset.filename)
                            .font(.headline)
                            .textSelection(.enabled)
                        Text(metaSubtitle(for: asset))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // Rating
                    if store.selectedAssetIDs.count > 1 {
                        HStack(spacing: 6) {
                            Image(systemName: "square.stack.3d.up")
                                .foregroundStyle(Color.accentColor)
                            Text("已多选 \(store.selectedAssetIDs.count) 项，可拖到左侧文件夹批量移动")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    // Folders
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("所属文件夹")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Menu {
                                ForEach(store.allFolders, id: \.self) { folder in
                                    Button {
                                        store.toggleFolder(folder, forAssetID: asset.id)
                                    } label: {
                                        if asset.folders.contains(folder) {
                                            Label(folder, systemImage: "checkmark")
                                        } else {
                                            Text(folder)
                                        }
                                    }
                                }
                                if !store.allFolders.isEmpty {
                                    Divider()
                                }
                                Button {
                                    store.requestNewFolder(assigningToAssetIDs: [asset.id])
                                } label: {
                                    Label("新建文件夹并移入...", systemImage: "folder.badge.plus")
                                }
                            } label: {
                                Label("分类", systemImage: "folder.badge.plus")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .menuIndicator(.hidden)
                        }

                        if asset.folders.isEmpty {
                            Text("未归类，可点击右上角「分类」或拖入左侧文件夹。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            WrappingFlowLayout(spacing: 6) {
                                ForEach(asset.folders, id: \.self) { folder in
                                    HStack(spacing: 4) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                        Text(folder)
                                            .font(.caption)
                                            .lineLimit(1)
                                        Button {
                                            store.removeFolder(folder, fromAssetID: asset.id)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(.quaternary, in: Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Rating
                    HStack(spacing: 6) {
                        Text("评分")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                store.updateRating(for: asset.id, rating: asset.rating == star ? 0 : star)
                            } label: {
                                Image(systemName: star <= asset.rating ? "star.fill" : "star")
                                    .foregroundStyle(star <= asset.rating ? .orange : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Dominant Colors
                    if !asset.colors.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text("画面主色调")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Button {
                                    copyPalette(asset.colors, format: .summary)
                                } label: {
                                    Label(
                                        paletteCopied ? "已复制" : "复制配色",
                                        systemImage: paletteCopied ? "checkmark" : "doc.on.doc"
                                    )
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .help("一键复制全部主色调参数（HEX + 占比）")

                                Menu {
                                    ForEach(PaletteCopyFormat.allCases) { format in
                                        Button(format.rawValue) {
                                            copyPalette(asset.colors, format: format)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .frame(width: 20, height: 20)
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .frame(width: 22)
                                .help("选择配色复制格式（HEX / RGB / CSS / JSON / 提示词）")
                                .accessibilityLabel("选择配色复制格式")
                            }

                            HStack(spacing: 8) {
                                ForEach(asset.colors) { swatch in
                                    VStack(spacing: 4) {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(swatch.swiftUIColor)
                                            .frame(height: 26)
                                            .overlay {
                                                if store.colorFilterHex == swatch.hex {
                                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                        .strokeBorder(Color.accentColor, lineWidth: 2)
                                                }
                                            }
                                            .onTapGesture {
                                                store.colorFilterHex = (store.colorFilterHex == swatch.hex) ? nil : swatch.hex
                                            }
                                            .contextMenu {
                                                Button("复制 HEX \(swatch.normalizedHex)") {
                                                    copyText(swatch.normalizedHex, label: swatch.normalizedHex)
                                                }
                                                Button("复制 RGB \(swatch.rgbString)") {
                                                    copyText(swatch.rgbString, label: swatch.rgbString)
                                                }
                                                Button("复制 HSL \(swatch.hslString)") {
                                                    copyText(swatch.hslString, label: swatch.hslString)
                                                }
                                                Divider()
                                                Button("复制整套配色参数") {
                                                    copyPalette(asset.colors, format: .summary)
                                                }
                                            }
                                        Text(swatch.percentText)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .help("\(swatch.normalizedHex) · \(swatch.rgbString) · \(swatch.percentText)（点击筛选/右键复制）")
                                }
                            }
                        }
                    }

                    // Tags
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("标签")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button(store.isTagging ? "分析中…" : store.agentButtonTitle) {
                                store.requestAgentTagging()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(store.isTagging)
                        }

                        if asset.tags.isEmpty {
                            Text("暂无标签，可点击右上角由 Agent 分析生成。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            FlowTagsView(tags: asset.tags) { tagToRemove in
                                store.removeTag(tagToRemove, from: asset.id)
                            }
                        }

                        HStack(spacing: 6) {
                            TextField("添加标签后回车...", text: $newTagText)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    store.addTag(newTagText, to: asset.id)
                                    newTagText = ""
                                }
                            Button("添加") {
                                store.addTag(newTagText, to: asset.id)
                                newTagText = ""
                            }
                            .controlSize(.small)
                            .disabled(newTagText.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }

                    // AI Caption
                    VStack(alignment: .leading, spacing: 6) {
                        Text("画面语义描述")
                            .font(.subheadline.weight(.semibold))
                        Text(asset.aiCaption.isEmpty ? "尚未生成画面描述" : asset.aiCaption)
                            .font(.callout)
                            .foregroundStyle(asset.aiCaption.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                    }

                    // Source & clipped page links (for web-collected assets)
                    if asset.sourceURL != nil || asset.pageURL != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("来源链接")
                                .font(.subheadline.weight(.semibold))

                            if let source = asset.sourceURL, !source.isEmpty {
                                sourceLinkRow(title: "素材直链/原帖", urlString: source)
                            }
                            if let page = asset.pageURL, !page.isEmpty, page != asset.sourceURL {
                                sourceLinkRow(title: "采集时页面", urlString: page)
                            }
                        }
                    }

                    // Notes
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("备注")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if draftNotes != asset.notes {
                                Button("保存备注") {
                                    store.updateNotes(draftNotes, for: asset.id)
                                }
                                .controlSize(.small)
                            }
                        }
                        TextEditor(text: $draftNotes)
                            .font(.callout)
                            .frame(minHeight: 72, maxHeight: 140)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    // Actions
                    HStack(spacing: 8) {
                        if let url = asset.localURL, FileManager.default.fileExists(atPath: url.path) {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } label: {
                                Label("在 Finder 显示", systemImage: "folder")
                            }
                            .controlSize(.small)
                        }
                        Button {
                            store.migrateAsset(asset.id)
                        } label: {
                            Label(asset.externalPath?.isEmpty == false ? "迁移到素材库" : "已在素材库", systemImage: "internaldrive")
                        }
                        .controlSize(.small)
                        .disabled(asset.externalPath?.isEmpty != false)
                        .help(asset.externalPath?.isEmpty == false ? "将原位置的素材移动到当前素材库" : "当前素材已在素材库")
                        Spacer()
                        Button(role: .destructive) {
                            store.pendingDeletion = [asset.id]
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .controlSize(.small)
                    }

                    if let banner = store.statusBanner {
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                }
                .padding(16)
            }
            .onAppear { draftNotes = asset.notes }
            .onChange(of: asset.id) { _, _ in draftNotes = asset.notes }
            .onChange(of: asset.notes) { previous, newValue in
                if draftNotes == previous { draftNotes = newValue }
            }
        } else {
            ContentUnavailableView("选择素材查看详情", systemImage: "photo.on.rectangle.angled")
        }
    }

    @ViewBuilder
    private func sourceLinkRow(title: String, urlString: String) -> some View {
        let hostLabel = URL(string: urlString)?.host ?? urlString
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(hostLabel)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.accentColor)
            }
            Spacer()
            if let url = URL(string: urlString), url.scheme == "http" || url.scheme == "https" {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("在浏览器打开：\(urlString)")
                .accessibilityLabel("在浏览器打开\(title)")
            }
            Button {
                copyText(urlString, label: "\(title)")
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("复制链接：\(urlString)")
            .accessibilityLabel("复制\(title)")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func copyText(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        store.statusBanner = "已复制 \(label)"
    }

    private func copyPalette(_ swatches: [ColorSwatch], format: PaletteCopyFormat) {
        let text = format.format(swatches)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store.statusBanner = "已复制配色（\(format.rawValue)）"
        paletteCopied = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled {
                paletteCopied = false
            }
        }
    }

    private func metaSubtitle(for asset: InspirationAsset) -> String {
        var parts = [asset.kind.label]
        if asset.width > 0 && asset.height > 0 {
            parts.append("\(asset.width)×\(asset.height)")
        }
        if let duration = asset.formattedDuration {
            parts.append(duration)
        }
        if !asset.primaryFolder.isEmpty {
            parts.append(asset.primaryFolder)
        }
        return parts.joined(separator: " · ")
    }
}

private struct WrappingFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct FlowTagsView: View {
    let tags: [String]
    var onRemove: ((String) -> Void)?

    var body: some View {
        WrappingFlowLayout(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                HStack(spacing: 4) {
                    Text("#\(tag)")
                        .font(.caption)
                        .lineLimit(1)
                    if let onRemove {
                        Button {
                            onRemove(tag)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.quaternary, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ServerConnectionSheet: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var changingConnection = false

    // Agent tab state
    @State private var agentProtocol = "openai"
    @State private var agentEndpoint = ""
    @State private var agentAPIKey = ""
    @State private var agentHasSavedKey = false
    @State private var agentMaskedKey = ""
    @State private var agentClearKey = false
    @State private var agentModel = ""
    @State private var fetchedModels: [String] = []
    @State private var isFetchingModels = false
    @State private var isSavingAgent = false
    @State private var agentFeedback: String?
    @State private var agentFeedbackIsError = false

    var body: some View {
        @Bindable var bindableStore = store

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Lumina 设置")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text(store.connectionStatus).lineLimit(1)
                    .font(.caption)
                    .foregroundStyle(store.isConnected ? .green : .secondary)
            }

            Picker("", selection: $bindableStore.settingsTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .disabled(changingConnection || isFetchingModels || isSavingAgent)

            if store.settingsTab == .server {
                LibrarySettingsView(busy: $changingConnection)
            } else if store.settingsTab == .updates {
                SoftwareUpdateView()
            } else {
                agentSettingsContent
            }
        }
        .padding(22)
        .frame(width: 580)
        .onAppear {
            if store.settingsTab == .agent { Task { await loadAgentConfigIntoForm() } }
        }
        .onChange(of: store.settingsTab) { _, newTab in
            if newTab == .agent && agentEndpoint.isEmpty {
                Task { await loadAgentConfigIntoForm() }
            }
        }
    }

    private var agentSettingsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("模型会收到预览图、本图标签和库内常用标签。手动建议还会附上可选分类名称。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                Picker("接口协议", selection: $agentProtocol) {
                    Text("OpenAI 兼容").tag("openai")
                    Text("Gemini").tag("gemini")
                }

                TextField(
                    "接口 URL",
                    text: $agentEndpoint,
                    prompt: Text(agentProtocol == "gemini" ? "https://generativelanguage.googleapis.com/v1beta" : "https://api.openai.com/v1")
                )

                HStack(spacing: 8) {
                    SecureField(
                        "API Key",
                        text: $agentAPIKey,
                        prompt: Text(
                            agentClearKey
                                ? "保存后将清除已存 Key"
                                : (agentHasSavedKey ? "已保存 \(agentMaskedKey)，留空保持不变" : "按服务商要求填写")
                        )
                    )
                    if agentHasSavedKey && !agentClearKey {
                        Button("清除") {
                            agentClearKey = true
                            agentAPIKey = ""
                        }
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        Task { await fetchModels() }
                    } label: {
                        HStack(spacing: 6) {
                            if isFetchingModels {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(isFetchingModels ? "正在获取..." : "获取模型列表")
                        }
                    }
                    .disabled(isFetchingModels || agentEndpoint.trimmingCharacters(in: .whitespaces).isEmpty)

                    Button("验证连接") { Task { await fetchModels(verifyOnly: true) } }
                        .disabled(agentEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("检查模型列表接口与凭据，不提交素材或生成请求")
                }
                Group {
                    if let agentFeedback {
                        Text(agentFeedback)
                            .font(.caption)
                            .foregroundStyle(agentFeedbackIsError ? .red : .green)
                            .lineLimit(2)
                    }
                }

                if !fetchedModels.isEmpty {
                    Picker("选择模型", selection: $agentModel) {
                        if !agentModel.isEmpty && !fetchedModels.contains(agentModel) {
                            Text("\(agentModel)（当前）").tag(agentModel)
                        }
                        ForEach(fetchedModels, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                }

                TextField("模型名称", text: $agentModel, prompt: Text("获取列表或输入支持图片的模型 ID"))
            }
            .formStyle(.grouped)
            .disabled(isSavingAgent || isFetchingModels)
            .onChange(of: agentProtocol) { fetchedModels = []; agentFeedback = nil }
            .onChange(of: agentAPIKey) {
                if !agentAPIKey.isEmpty { agentClearKey = false }
                fetchedModels = []
                if !agentAPIKey.isEmpty { agentFeedback = nil }
            }
            .onChange(of: agentClearKey) { if agentClearKey { fetchedModels = []; agentFeedback = nil } }
            .onChange(of: agentEndpoint) { fetchedModels = []; agentFeedback = nil }
            .onChange(of: agentModel) { if agentFeedback?.hasPrefix("模型列表接口") == true { agentFeedback = nil } }

            HStack {
                Button("取消", role: .cancel) { dismiss() }
                Spacer()
                Button(isSavingAgent ? "保存中..." : "保存 Agent 配置") {
                    Task { await saveAgent() }
                }
                .buttonStyle(.glassProminent)
                .disabled(
                    isSavingAgent || isFetchingModels
                        || agentEndpoint.trimmingCharacters(in: .whitespaces).isEmpty
                        || agentModel.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
        }
    }

    private func loadAgentConfigIntoForm() async {
        guard store.isConnected else { return }
        switch await store.loadAgentConfig() {
        case .success(let info):
            agentEndpoint = info.endpoint
            agentModel = info.model
            agentProtocol = info.`protocol`
            agentHasSavedKey = info.hasAPIKey
            agentMaskedKey = info.apiKeyMasked
            agentClearKey = false
        case .failure(let error):
            agentFeedback = error.localizedDescription
            agentFeedbackIsError = true
        }
    }

    private func fetchModels(verifyOnly: Bool = false) async {
        isFetchingModels = true
        agentFeedback = nil
        defer { isFetchingModels = false }
        switch await store.fetchAgentModels(endpoint: agentEndpoint, protocolName: agentProtocol, apiKey: agentAPIKey, clearAPIKey: agentClearKey) {
        case .success(let res):
            if verifyOnly {
                let match = res.models.contains(agentModel) || res.models.contains(String(agentModel.dropFirst("models/".count))) && agentModel.hasPrefix("models/")
                agentFeedback = "模型列表接口已连通 · " + (agentModel.isEmpty ? "\(res.count) 个模型" : (match ? "已找到所选模型" : "列表中未找到所选模型"))
                agentFeedbackIsError = !agentModel.isEmpty && !match
                return
            }
            fetchedModels = res.models
            agentProtocol = res.`protocol`
            if !res.models.isEmpty && (agentModel.isEmpty || !res.models.contains(agentModel)) {
                agentModel = res.models[0]
            }
            agentFeedback = "已获取 \(res.count) 个模型"
            agentFeedbackIsError = false
        case .failure(let error):
            agentFeedback = error.localizedDescription
            agentFeedbackIsError = true
        }
    }

    private func saveAgent() async {
        isSavingAgent = true
        agentFeedback = nil
        defer { isSavingAgent = false }
        switch await store.saveAgentConfig(
            endpoint: agentEndpoint,
            model: agentModel,
            protocolName: agentProtocol,
            apiKey: agentAPIKey,
            clearAPIKey: agentClearKey
        ) {
        case .success(let saved):
            agentEndpoint = saved.endpoint
            agentModel = saved.model
            agentProtocol = saved.`protocol`
            agentHasSavedKey = saved.hasAPIKey
            agentMaskedKey = saved.apiKeyMasked
            agentAPIKey = ""
            agentClearKey = false
            agentFeedback = "已保存并热生效（\(saved.model)）"
            agentFeedbackIsError = false
        case .failure(let error):
            agentFeedback = error.localizedDescription
            agentFeedbackIsError = true
        }
    }


}

private struct AssetLightboxOverlay: View {
    @Environment(AssetStore.self) private var store
    let asset: InspirationAsset

    @State private var fullImage: NSImage?
    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var magnifyBaseScale: CGFloat?
    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize = .zero

    private let minZoom: CGFloat = 0.5
    private let maxZoom: CGFloat = 8.0

    private var playlist: [InspirationAsset] {
        let filtered = store.filteredAssets
        return filtered.contains(where: { $0.id == asset.id }) ? filtered : store.assets
    }

    private var currentIndex: Int? {
        playlist.firstIndex(where: { $0.id == asset.id })
    }

    private var canGoPrevious: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0
    }

    private var canGoNext: Bool {
        guard let idx = currentIndex else { return false }
        return idx + 1 < playlist.count
    }

    var body: some View {
        ZStack {
            // Opaque backdrop prevents macOS NavigationSplitView sidebar/inspector bleed-through.
            Color(red: 0.05, green: 0.05, blue: 0.06)
                .ignoresSafeArea()
                .onTapGesture {
                    close()
                }

            // Zoomable image surface kept between top and bottom chrome so labels always stay readable.
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(asset.filename)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                    }

                    Spacer()

                    if let source = asset.sourceURL ?? asset.pageURL,
                       let url = URL(string: source),
                       url.scheme == "http" || url.scheme == "https" {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label("来源网页", systemImage: "safari")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help(source)
                    }

                    if asset.kind == .video, let url = asset.localURL, FileManager.default.fileExists(atPath: url.path) {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label("用默认播放器打开", systemImage: "play.fill")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }

                    Button {
                        close()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.glass)
                    .help("关闭预览 (Esc)")
                    .accessibilityLabel("关闭预览")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                GeometryReader { proxy in
                    ZStack {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { close() }

                        if asset.kind == .video {
                            if let player {
                                LuminaAVPlayerView(player: player)
                                    .frame(
                                        maxWidth: max(1, proxy.size.width - 48),
                                        maxHeight: max(1, proxy.size.height - 24)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .onAppear { player.play() }
                                    .onDisappear { player.pause() }
                            } else if isLoading {
                                ProgressView()
                                    .controlSize(.large)
                                    .tint(.white)
                            } else {
                                ContentUnavailableView("无法播放视频", systemImage: asset.kind.symbol)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        } else if let fullImage {
                            Image(nsImage: fullImage)
                                .resizable()
                                .scaledToFit()
                                .frame(
                                    maxWidth: max(1, proxy.size.width - 48),
                                    maxHeight: max(1, proxy.size.height - 24)
                                )
                                .scaleEffect(zoomScale)
                                .offset(panOffset)
                                .shadow(color: .black.opacity(0.45), radius: 28, y: 10)
                                .gesture(
                                    DragGesture()
                                        .onChanged { value in
                                            guard zoomScale > 1.0 else { return }
                                            panOffset = CGSize(
                                                width: dragBaseOffset.width + value.translation.width,
                                                height: dragBaseOffset.height + value.translation.height
                                            )
                                        }
                                        .onEnded { _ in
                                            dragBaseOffset = panOffset
                                        }
                                )
                                .simultaneousGesture(
                                    MagnifyGesture()
                                        .onChanged { value in
                                            let base = magnifyBaseScale ?? zoomScale
                                            if magnifyBaseScale == nil { magnifyBaseScale = base }
                                            applyZoom(base * value.magnification)
                                        }
                                        .onEnded { _ in
                                            magnifyBaseScale = nil
                                        }
                                )
                                .onTapGesture(count: 2) {
                                    withAnimation(.spring(duration: 0.24)) {
                                        if zoomScale > 1.05 {
                                            resetZoom()
                                        } else {
                                            applyZoom(2.0)
                                        }
                                    }
                                }
                        } else if isLoading {
                            ProgressView()
                                .controlSize(.large)
                                .tint(.white)
                        } else {
                            ContentUnavailableView("无法加载图片预览", systemImage: asset.kind.symbol)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .clipped()

                // Bottom Liquid Glass zoom & navigation capsule.
                HStack(spacing: 10) {
                    Button {
                        navigate(offset: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canGoPrevious)
                    .accessibilityLabel("上一张")

                    Divider().frame(height: 16)

                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            applyZoom(zoomScale / 1.25)
                        }
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("缩小")

                    Slider(
                        value: Binding(
                            get: { Double(zoomScale) },
                            set: { applyZoom(CGFloat($0)) }
                        ),
                        in: Double(minZoom)...Double(maxZoom)
                    )
                    .controlSize(.small)
                    .frame(width: 110)
                    .accessibilityLabel("缩放比例")

                    Text("\(Int((zoomScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .frame(width: 44, alignment: .trailing)

                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            applyZoom(zoomScale * 1.25)
                        }
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("放大")

                    Button("适应") {
                        withAnimation(.spring(duration: 0.22)) {
                            resetZoom()
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .disabled(abs(zoomScale - 1.0) < 0.01 && panOffset == .zero)

                    Divider().frame(height: 16)

                    Button {
                        navigate(offset: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canGoNext)
                    .accessibilityLabel("下一张")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.top, 10)

                Text(asset.kind == .video
                    ? "播放控制 · ←/→ 切换 · Esc 关闭"
                    : "滚轮缩放 · 拖动平移 · 双击切换 2× · ←/→ 切换 · Esc 关闭")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.top, 8)
                    .padding(.bottom, 12)
            }
        }
        .background {
            LightboxEventMonitor(
                onScrollWheel: { deltaY, isPrecise in
                    let clampedDelta = isPrecise ? max(-30, min(30, deltaY)) : max(-5, min(5, deltaY))
                    let sensitivity: CGFloat = isPrecise ? 0.008 : 0.05
                    let factor = exp(clampedDelta * sensitivity)
                    applyZoom(zoomScale * factor)
                },
                onKeyDown: { keyCode, characters in
                    switch keyCode {
                    case 53: // Escape
                        close()
                        return true
                    case 123: // Left arrow
                        navigate(offset: -1)
                        return true
                    case 124: // Right arrow
                        navigate(offset: 1)
                        return true
                    default:
                        switch characters {
                        case "+", "=":
                            withAnimation(.easeOut(duration: 0.14)) { applyZoom(zoomScale * 1.25) }
                            return true
                        case "-", "_":
                            withAnimation(.easeOut(duration: 0.14)) { applyZoom(zoomScale / 1.25) }
                            return true
                        case "0":
                            withAnimation(.spring(duration: 0.22)) { resetZoom() }
                            return true
                        default:
                            return false
                        }
                    }
                }
            )
        }
        .task(id: asset.id) {
            isLoading = true
            fullImage = nil
            player?.pause()
            player = nil
            resetZoom()
            if asset.kind == .video {
                let videoURL = await store.loadVideoURL(for: asset)
                guard !Task.isCancelled else { return }
                if let videoURL {
                    let newPlayer = AVPlayer(url: videoURL)
                    player = newPlayer
                    newPlayer.play()
                }
                isLoading = false
            } else {
                let loaded = await store.loadFullImage(for: asset)
                guard !Task.isCancelled else { return }
                fullImage = loaded
                isLoading = false
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private var subtitleText: String {
        var parts: [String] = []
        if asset.width > 0 && asset.height > 0 {
            parts.append("\(asset.width)×\(asset.height)")
        }
        if let duration = asset.formattedDuration {
            parts.append(duration)
        }
        if let idx = currentIndex {
            parts.append("\(idx + 1) / \(playlist.count)")
        }
        return parts.joined(separator: " · ")
    }

    private func applyZoom(_ newScale: CGFloat) {
        let clamped = min(maxZoom, max(minZoom, newScale))
        zoomScale = clamped
        if clamped <= 1.0 {
            panOffset = .zero
            dragBaseOffset = .zero
        }
    }

    private func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        dragBaseOffset = .zero
    }

    private func navigate(offset: Int) {
        guard let idx = currentIndex else { return }
        let next = idx + offset
        guard playlist.indices.contains(next) else { return }
        let target = playlist[next]
        store.selectAsset(target.id)
        store.previewAssetID = target.id
    }

    private func close() {
        store.previewAssetID = nil
    }
}

private struct LuminaAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// Captures scroll-wheel zooming and lightbox keyboard shortcuts inside the current window
/// without stealing hit-testing from the SwiftUI gestures underneath.
private struct LightboxEventMonitor: NSViewRepresentable {
    var onScrollWheel: (CGFloat, Bool) -> Void
    var onKeyDown: (UInt16, String?) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onScrollWheel: onScrollWheel, onKeyDown: onKeyDown)
    }

    func makeNSView(context: Context) -> PassthroughView {
        let view = PassthroughView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: PassthroughView, context: Context) {
        context.coordinator.onScrollWheel = onScrollWheel
        context.coordinator.onKeyDown = onKeyDown
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: PassthroughView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        var onScrollWheel: (CGFloat, Bool) -> Void
        var onKeyDown: (UInt16, String?) -> Bool
        private weak var hostView: NSView?
        private var monitor: Any?

        init(
            onScrollWheel: @escaping (CGFloat, Bool) -> Void,
            onKeyDown: @escaping (UInt16, String?) -> Bool
        ) {
            self.onScrollWheel = onScrollWheel
            self.onKeyDown = onKeyDown
        }

        func attach(to view: NSView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
                guard let self, let window = self.hostView?.window, event.window === window else {
                    return event
                }
                if event.type == .scrollWheel {
                    let delta = event.scrollingDeltaY
                    if abs(delta) > 0.001 {
                        self.onScrollWheel(delta, event.hasPreciseScrollingDeltas)
                    }
                    return nil
                }
                if event.type == .keyDown {
                    let mods = event.modifierFlags.intersection([.command, .control, .option])
                    if mods.isEmpty && self.onKeyDown(event.keyCode, event.charactersIgnoringModifiers) {
                        return nil
                    }
                }
                return event
            }
        }

        func detach() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

private struct MultiSelectActionBar: View {
    @Environment(AssetStore.self) private var store

    var body: some View {
        let ids = Array(store.selectedAssetIDs)
        HStack(spacing: 12) {
            Label("已选 \(ids.count) 项", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.accentColor)

            Divider().frame(height: 16)

            Button {
                store.requestAgentTagging(ids: ids)
            } label: {
                Label("Agent 建议", systemImage: "sparkles").font(.callout)
            }
            .buttonStyle(.borderless)
            .disabled(store.isTagging)
            .help("为选中的 \(ids.count) 项分别识别并直接写入")

            Button {
                store.migrateAssets(ids)
            } label: {
                Label("迁移到素材库", systemImage: "internaldrive").font(.callout)
            }
            .buttonStyle(.borderless)
            .help("将选中素材中的外部文件迁移到当前素材库")

            Menu {
                ForEach(store.allFolders, id: \.self) { folder in
                    Button {
                        store.moveAssets(ids, toFolder: folder)
                    } label: {
                        Label(folder, systemImage: "folder")
                    }
                }
                if !store.allFolders.isEmpty {
                    Divider()
                }
                Button {
                    store.requestNewFolder(assigningToAssetIDs: ids)
                } label: {
                    Label("新建文件夹并移入...", systemImage: "folder.badge.plus")
                }
            } label: {
                Label("移动到", systemImage: "folder")
                    .font(.callout)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button(role: .destructive) {
                store.pendingDeletion = ids
            } label: {
                Label("删除", systemImage: "trash")
                    .font(.callout)
            }
            .buttonStyle(.borderless)

            Button("取消") {
                store.clearSelection()
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
    }
}

private struct DragAssetsPreview: View {
    let count: Int
    let filename: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: count > 1 ? "square.stack.3d.up.fill" : "photo.fill")
                .foregroundStyle(Color.accentColor)
            Text(count > 1 ? "移动 \(count) 个素材" : filename)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
        }
    }
}

private struct FolderNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let confirmLabel: String
    let onConfirm: (String) -> Void
    @State private var name: String

    init(title: String, initialName: String, confirmLabel: String, onConfirm: @escaping (String) -> Void) {
        self.title = title
        self.confirmLabel = confirmLabel
        self.onConfirm = onConfirm
        self._name = State(initialValue: initialName)
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = trimmed.isEmpty || trimmed.contains("/") || trimmed.contains("\\")
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title3.weight(.semibold))

            TextField("文件夹名称（如：海报设计、光影参考）", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if !invalid {
                        onConfirm(trimmed)
                        dismiss()
                    }
                }

            if trimmed.contains("/") || trimmed.contains("\\") {
                Text("文件夹名称不能包含 / 或 \\")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("取消", role: .cancel) { dismiss() }
                Spacer()
                Button(confirmLabel) {
                    onConfirm(trimmed)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(invalid)
            }
        }
        .padding(22)
        .frame(width: 360)
    }
}
