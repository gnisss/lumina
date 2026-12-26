import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct MainSplitView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sidebar = true
    @State private var details = false
    @State private var clicks = DetailClicks()
    @AppStorage("lumina.appearance.library") private var theme = "system"
    @AppStorage("lumina.appearance.review") private var reviewTheme = "dark"
    @Namespace private var hero

    private var appearance: ColorScheme? {
        switch store.previewAssetID == nil ? theme : reviewTheme {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(sidebar: $sidebar, details: $details, appearance: $theme)
            UpdateBanner()
            LibraryControls()
            AssetGridCanvasView(details: $details, hero: hero)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.selectedAssetIDs.count > 1 {
                MultiSelectActionBar()
                    .padding(.horizontal, 20).padding(.vertical, 9)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    var body: some View {
        @Bindable var bindableStore = store
        GeometryReader { proxy in
            ZStack {
                WorkspaceBackground(sidebar: sidebar)
                HStack(spacing: 0) {
                    if sidebar {
                        GlassSidebar(visible: $sidebar)
                            .frame(width: min(270, max(214, proxy.size.width * 0.178)))
                            .padding(.vertical, 8).padding(.leading, 8)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    workspace
                }
                .allowsHitTesting(store.previewAsset == nil)
                .accessibilityHidden(store.previewAsset != nil)
                .animation(reduceMotion ? nil : .spring(duration: 0.37, bounce: 0.08), value: sidebar)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.selectedAssetIDs.count > 1)
                if let asset = store.previewAsset {
                    AssetLightboxOverlay(asset: asset, appearance: $reviewTheme, hero: hero)
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
            .overlay(alignment: .bottom) {
                FloatingActivity()
                    .background(DetailClickRegion(.notice))
                    .padding(.bottom, store.previewAssetID != nil ? 102 : store.selectedAssetIDs.count > 1 ? 76 : 22)
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.055), value: store.previewAssetID != nil)
        }
        .environment(\.detailClicks, clicks)
        .onAppear { clicks.observe($details, store: store) }
        .onDisappear { clicks.stop() }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Color.clear.frame(width: 1, height: 36).allowsHitTesting(false).accessibilityHidden(true)
            }.sharedBackgroundVisibility(.hidden)
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .containerBackground(.thinMaterial, for: .window)
        .ignoresSafeArea()
        .preferredColorScheme(appearance)
        .onChange(of: store.selection) { details = false }
        .onChange(of: store.searchQuery) { details = false }
        .onChange(of: store.searchFocusRequest) { details = false }
        .onChange(of: store.previewAssetID) { details = false }
        .onChange(of: store.selectedAssetIDs.count) { if store.selectedAssetIDs.count != 1 { details = false } }
        .onChange(of: store.showConnectionSheet) { if store.showConnectionSheet { details = false } }
        .onChange(of: sidebar) { details = false }
        .onChange(of: store.libraryRoot) { details = false }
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
            Text(store.isConnected ? "库内原件和素材记录将永久删除。外部引用只移除记录，原位置的文件会保留。" : "演示模式下仅从当前列表移除。")
        }
    }
}

private struct AssetGridCanvasView: View {
    @Environment(AssetStore.self) private var store
    @Binding var details: Bool
    @Environment(\.detailClicks) private var clicks
    let hero: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @FocusState private var gridFocused: Bool
    @State private var cardFrames: [String: CGRect] = [:]
    @State private var marqueeStart: CGPoint?
    @State private var marqueeCurrent: CGPoint?
    @State private var marqueeBaseSelection: Set<String> = []

    private let spacing: CGFloat = 12
    private let horizontalPadding: CGFloat = 21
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
        let groupPayload = selected.count > 1 ? store.dragPrefix + selected.joined(separator: ",") : ""
        Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Text(store.hasFilters ? "没有匹配的素材" : "暂无素材").font(.headline)
                    if store.hasFilters {
                        Button("清空筛选") { store.resetFilters() }
                    } else if store.selection != .all && store.activeImportFolder == nil {
                        Button("浏览全部灵感") { store.selection = .all }
                    } else {
                        Text(store.activeImportFolder.map { "拖入图片或视频，归入「\($0)」" } ?? "从 Finder 或浏览器拖入图片、视频")
                            .foregroundStyle(.secondary).lineLimit(2)
                        Button("导入素材…") { store.importLocalFiles() }
                    }
                }
                .multilineTextAlignment(.center).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let usableWidth = max(80, proxy.size.width - horizontalPadding * 2)
                    let columnCount = max(1, Int(((usableWidth + spacing) / (store.cardWidth + spacing)).rounded()))
                    let columnWidth = max(80, (usableWidth - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount))
                    let distributed = store.distributeMasonry(spacing: spacing, columnCount: columnCount, columnWidth: columnWidth)

                    ScrollViewReader { reader in
                        ScrollView {
                            ZStack(alignment: .topLeading) {
                                HStack(alignment: .top, spacing: spacing) {
                                    ForEach(0..<columnCount, id: \.self) { colIndex in
                                        LazyVStack(spacing: spacing) {
                                            ForEach(distributed[colIndex]) { entry in
                                                let grouped = selected.count > 1 && selected.contains(entry.id)
                                                let dragPayload = grouped ? groupPayload : store.dragPrefix + entry.id
                                                AssetCardView(
                                                    asset: entry.asset,
                                                    isSelected: store.isAssetSelected(entry.asset.id),
                                                    showCheckmark: store.selectedAssetIDs.count > 1 && store.isAssetSelected(entry.asset.id),
                                                    aspectRatio: entry.aspectRatio, hero: hero
                                                )
                                                .id(entry.id)
                                                .accessibilityElement(children: .ignore)
                                                .accessibilityLabel(entry.asset.filename)
                                                .accessibilityAddTraits(grouped || store.selectedAssetID == entry.id ? .isSelected : [])
                                                .accessibilityAction { store.selectAsset(entry.id); details = true }
                                                .accessibilityAction(named: "进入审片") { store.selectAsset(entry.id); store.previewAssetID = entry.id }
                                                .anchorPreference(key: CardAnchor.self, value: .bounds) {
                                                    store.selectedAssetID == entry.id ? $0 : nil
                                                }
                                                .onGeometryChange(for: CGRect.self) { geo in
                                                    geo.frame(in: .named(canvasCoordSpace))
                                                } action: { newFrame in
                                                    cardFrames[entry.asset.id] = newFrame
                                                }
                                                .gesture(cardClick(entry.id))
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
                                .padding(.top, 7)
                                .padding(.bottom, 22)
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
                                gridFocused = true
                                if !NSEvent.modifierFlags.contains(.command) && !NSEvent.modifierFlags.contains(.shift) {
                                    details = false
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
                                            guard !cardFrames.values.contains(where: { $0.contains(value.startLocation) }) else { return }
                                            gridFocused = true
                                            details = false
                                            marqueeStart = value.startLocation
                                            let flags = NSEvent.modifierFlags
                                            marqueeBaseSelection = (flags.contains(.command) || flags.contains(.shift))
                                                ? store.selectedAssetIDs
                                                : []
                                        }
                                        marqueeCurrent = value.location
                                        updateMarqueeSelection()
                                    }
                                    .onEnded { _ in
                                        marqueeStart = nil
                                        marqueeCurrent = nil
                                        marqueeBaseSelection = []
                                    }
                            )
                        }
                        .scrollEdgeEffectStyle(.soft, for: .top)
                        .focusable().focusEffectDisabled().focused($gridFocused)
                        .onKeyPress(phases: [.down, .repeat]) { key in
                            guard store.previewAssetID == nil, key.modifiers.intersection([.command, .option, .control]).isEmpty else { return .ignored }
                            switch key.key {
                            case .space, .return:
                                guard key.phase == .down, let id = store.selectedAssetID else { return .ignored }
                                store.previewAssetID = id
                            case .escape:
                                if details { details = false } else { store.clearSelection() }
                            case .leftArrow, .rightArrow, .upArrow, .downArrow:
                                guard let target = neighbor(key.key, in: distributed) else { return .handled }
                                store.selectAsset(target, extendRange: key.modifiers.contains(.shift))
                                reader.scrollTo(target)
                            default: return .ignored
                            }
                            return .handled
                        }
                        .onChange(of: details) {
                            if details, let id = store.selectedAssetID { reader.scrollTo(id) }
                        }
                        .onChange(of: store.selection) {
                            if let first = store.visibleOrder.ids.first { reader.scrollTo(first, anchor: .top) }
                        }
                        .onChange(of: store.notice?.id, initial: true) {
                            if let id = store.notice?.assetID, id == store.selectedAssetID, store.previewAssetID == nil {
                                reader.scrollTo(id)
                            }
                        }
                        .onChange(of: store.previewAssetID) { old, current in
                            if old != nil, current == nil, let selected = store.selectedAssetID {
                                gridFocused = true
                                reader.scrollTo(selected)
                            }
                        }
                    }
                }
            }
        }
        .overlayPreferenceValue(CardAnchor.self) { anchor in
            GeometryReader { proxy in
                if details && store.previewAssetID == nil {
                    if selected.count > 1 {
                        SelectionInspector()
                            .overlay(alignment: .topTrailing) { closeButton }
                            .frame(width: 318, height: max(1, min(488, proxy.size.height - 24)))
                            .glassEffect(.regular, in: .rect(cornerRadius: 26))
                            .background(DetailClickRegion(.panel(AnyShape(RoundedRectangle(cornerRadius: 26)))))
                            .shadow(color: .black.opacity(0.2), radius: 22, y: 10)
                            .padding(12).frame(maxWidth: .infinity, alignment: .trailing)
                    } else if let anchor, let asset = store.selectedAsset {
                        FloatingDetails(asset: asset, tile: proxy[anchor], viewport: proxy.size) {
                            details = false
                            gridFocused = true
                        }
                    }
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.09), value: details)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: store.selectedAssetID)
        }
        .onExitCommand {
            guard store.previewAssetID == nil else { return }
            if details { details = false; gridFocused = true } else { store.clearSelection() }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(12)
                    .overlay {
                        Label(store.activeImportFolder.map { "松开以归入「\($0)」" } ?? "松开以导入素材库",
                              systemImage: "square.and.arrow.down")
                            .font(.headline).lineLimit(2).padding(14)
                            .background(.regularMaterial, in: .rect(cornerRadius: 6)).padding(20)
                    }
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: store.visibleOrder.ids) {
            store.reconcileSelection()
            let order = store.visibleOrder
            cardFrames = cardFrames.filter { order[$0.key] != nil }
        }
        // Browsers expose different representations for the same drag. Declare
        // each supported public type so macOS offers the drop destination for
        // URL-only, file, image-data and plain-text drags alike.
        .contentShape(Rectangle())
        .onDrop(
            of: MediaDrop.acceptedTypes,
            isTargeted: $isDropTargeted
        ) { providers in
            store.receiveDrops(providers, folder: store.activeImportFolder)
        }
    }

    // Resolve modifiers as part of the gesture, before waiting to disambiguate a double click.
    private func cardClick(_ id: String) -> some Gesture {
        let toggle = TapGesture().modifiers(.command)
        let range = TapGesture().modifiers(.shift)
        let addRange = TapGesture().modifiers([.shift, .command])
        let multiple = addRange.exclusively(before: toggle.exclusively(before: range))
        let single = TapGesture(count: 2).exclusively(before: TapGesture())
        return multiple.exclusively(before: single).onEnded { click in
            gridFocused = true
            switch click {
            case .first(let modifier):
                details = false
                switch modifier {
                case .first: store.selectAsset(id, toggle: true, extendRange: true)
                case .second(.first): store.selectAsset(id, toggle: true)
                case .second(.second): store.selectAsset(id, extendRange: true)
                }
            case .second(.first):
                store.selectAsset(id)
                store.previewAssetID = id
            case .second(.second):
                store.selectAsset(id)
                details = clicks?.dismissedID != id
            }
        }
    }

    private var closeButton: some View {
        GlassIcon(name: "xmark.circle.fill", label: "关闭详情") { details = false }.padding(9)
    }

    @ViewBuilder
    private func cardContextMenu(for asset: InspirationAsset) -> some View {
        let targets = store.dragIDs(for: asset.id)
        let count = targets.count > 1 ? "（\(targets.count) 项）" : ""
        Button("复制素材" + count, systemImage: "doc.on.doc") { store.copyOriginals(targets) }
        Button("复制素材链接" + count, systemImage: "link") { store.copyAssetLinks(targets) }
        Divider()
        Button(asset.favorite ? "取消收藏" : "收藏") { store.toggleFavorite(asset) }
        Button("查看详情") { store.selectAsset(asset.id); details = true }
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

    // In a waterfall layout, adjacent items in sort order can be several
    // columns apart. Move across to the closest center in the next column.
    private func neighbor(_ key: KeyEquivalent, in columns: [[AssetStore.MasonryEntry]]) -> String? {
        guard let id = store.selectedAssetID else { return columns.first?.first?.id }
        let step = key == .upArrow || key == .leftArrow ? -1 : 1
        for (index, column) in columns.enumerated() {
            guard let row = column.firstIndex(where: { $0.id == id }) else { continue }
            if key == .upArrow || key == .downArrow {
                return column.indices.contains(row + step) ? column[row + step].id : nil
            }
            guard columns.indices.contains(index + step) else { return nil }
            let y = column[row].centerY
            return columns[index + step].min { abs($0.centerY - y) < abs($1.centerY - y) }?.id
        }
        return nil
    }

    private func updateMarqueeSelection() {
        guard let rect = marqueeRect else { return }
        let order = store.visibleOrder
        var hits = marqueeBaseSelection
        for (id, frame) in cardFrames where rect.intersects(frame) && order[id] != nil {
            hits.insert(id)
        }
        store.selectedAssetIDs = hits
        if store.selectedAssetID.map(hits.contains) != true {
            store.selectedAssetID = order.first(in: hits)
        }
        store.lastClickedAssetID = store.selectedAssetID
    }

}

private struct AssetCardView: View {
    let asset: InspirationAsset
    let isSelected: Bool
    @Environment(AssetStore.self) private var store
    let showCheckmark: Bool
    let aspectRatio: CGFloat
    let hero: Namespace.ID
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                AssetThumbnailView(asset: asset)
                    .scaleEffect(hover && !reduceMotion ? 1.035 : 1)
            }
            .overlay(alignment: .bottom) {
                if hover {
                    HStack {
                        Text(asset.filename).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 3)
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }.foregroundStyle(.white)
                        .padding(.horizontal, 13).padding(.bottom, 11).padding(.top, 30)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom))
                        .transition(.opacity)
                }
            }
            .clipShape(.rect(cornerRadius: 19, style: .continuous))
            .matchedGeometryEffect(id: store.previewAssetID == asset.id ? "hidden-" + asset.id : asset.id, in: hero)
            .overlay {
                RoundedRectangle(cornerRadius: 19).strokeBorder(.primary.opacity(0.075), lineWidth: 0.5)
                if isSelected {
                    RoundedRectangle(cornerRadius: 22).inset(by: -3)
                        .stroke(Color.blue, lineWidth: 2.5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if asset.favorite {
                    Image(systemName: "heart.fill").font(.system(size: 16)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.36), radius: 4, y: 1).padding(13)
                }
            }
            .onHover { hover = $0 }
            .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: hover)
            .overlay(alignment: .topLeading) {
                if showCheckmark {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !hover, let duration = asset.formattedDuration {
                    Text(duration).font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.68), in: .rect(cornerRadius: 3))
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
            .help("\(asset.filename) · 单击详情，双击审片")
    }
}

struct AssetThumbnailView: View {
    @Environment(AssetStore.self) private var store
    let asset: InspirationAsset
    var fill = false
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
            } else {
                Rectangle()
                    .fill((asset.colors.first?.swiftUIColor ?? Color.secondary).opacity(0.13))
                    .overlay {
                        Image(systemName: asset.kind.symbol)
                            .font(.title3).foregroundStyle(.secondary)
                    }
            }
        }
        .task(id: "\(asset.id)-\(store.isConnected)-\(store.libraryRoot ?? "")") {
            image = nil
            let loaded = await store.loadThumbnail(for: asset)
            guard !Task.isCancelled else { return }
            image = loaded
        }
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
                Text("设置")
                    .font(.title3.weight(.semibold))
                Spacer()
                if store.settingsTab != .server {
                    Text(store.connectionStatus).lineLimit(1)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
            } else if store.settingsTab == .collector {
                CollectorSettingsView()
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
            Text("图片发送预览图，视频发送完整原件（含音轨）。模型还会收到已有标签和库内常用标签。请选择支持视频输入的模型和接口。")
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
                .buttonStyle(.borderedProminent)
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

private struct MultiSelectActionBar: View {
    @Environment(AssetStore.self) private var store

    var body: some View {
        let ids = Array(store.selectedAssetIDs)
        ViewThatFits(in: .horizontal) {
            actions(ids).fixedSize()
            actions(ids).labelStyle(.iconOnly).fixedSize()
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 10)
        .glassEffect(.regular, in: .capsule)
    }

    private func actions(_ ids: [String]) -> some View {
        HStack(spacing: 12) {
            Text("已选 \(ids.count) 项").font(.callout.monospacedDigit())

            Divider().frame(height: 16)

            Button {
                store.requestAgentTagging(ids: ids)
            } label: {
                Label("Agent 建议", systemImage: "tag").font(.callout)
            }
            .buttonStyle(.borderless)
            .disabled(store.isTagging)
            .help("为选中的 \(ids.count) 项增删标签、补充空白描述，保留现有分类")

            Button {
                store.migrateAssets(ids)
            } label: {
                Label("迁移到素材库", systemImage: "internaldrive").font(.callout)
            }
            .buttonStyle(.borderless)
            .disabled(store.isMigrating)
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
            .help("移动所选素材到文件夹")

            Button(role: .destructive) {
                store.pendingDeletion = ids
            } label: {
                Label("删除", systemImage: "trash")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .help("删除所选素材")

            Button("取消") {
                store.clearSelection()
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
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
        .background(.regularMaterial, in: .rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.18), lineWidth: 1)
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
                .buttonStyle(.borderedProminent)
                .disabled(invalid)
            }
        }
        .padding(22)
        .frame(width: 360)
    }
}
