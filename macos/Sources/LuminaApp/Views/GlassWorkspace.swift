import SwiftUI

struct WorkspaceBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let sidebar: Bool

    var body: some View {
        let dark = scheme == .dark
        let paper = dark ? Color(red: 0.098, green: 0.102, blue: 0.116) : Color(red: 0.982, green: 0.986, blue: 0.995)
        let tint = dark ? Color(red: 0.10, green: 0.13, blue: 0.20) : Color(red: 0.88, green: 0.93, blue: 1)
        if !sidebar || opaque {
            paper
        } else {
            LinearGradient(stops: [
                .init(color: tint.opacity(0.21), location: 0),
                .init(color: tint.opacity(0.4), location: 0.13),
                .init(color: paper.opacity(0.96), location: 0.23),
                .init(color: paper, location: 0.52)
            ], startPoint: .leading, endPoint: .trailing)
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.blue.opacity(0.16), .pink.opacity(0.12), .indigo.opacity(0.19), .cyan.opacity(0.11)],
                               startPoint: .top, endPoint: .bottom)
                    .mask(LinearGradient(colors: [.black, .black.opacity(0.6), .clear],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: 320).allowsHitTesting(false)
            }
        }
    }
}

struct GlassButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.91 : 1)
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.2), value: configuration.isPressed)
    }
}

struct GlassIcon: View {
    let name: String
    let label: String
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 16, weight: .medium))
                .foregroundStyle(active ? Color.blue : .primary)
                .frame(width: 35, height: 33)
                .background(.primary.opacity(hovering || active ? 0.075 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(GlassButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(label).help(label)
    }
}

extension View {
    func glassGroup() -> some View {
        self.padding(.horizontal, 4).frame(height: 39)
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.055), radius: 7, y: 4)
    }
}

struct WorkspaceHeader: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var sidebar: Bool
    @Binding var details: Bool
    @Binding var appearance: String
    var zoom: (() -> Void)?
    var close: (() -> Void)?
    @State private var showSize = false

    private var review: Bool { close != nil }

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 11) {
            if review {
                folderMenu
            } else {
                if !sidebar {
                    GlassIcon(name: "sidebar.left", label: "显示侧栏") { sidebar = true }
                        .glassGroup()
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.selection.title).font(.system(size: 20, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(store.selection.title)
                    Text("\(store.filteredAssets.count) 项素材")
                        .monospacedDigit().foregroundStyle(.secondary).font(.callout).fixedSize()
                }
            }
            Spacer(minLength: 0).frame(minWidth: 0)
                .contentShape(Rectangle()).gesture(WindowDragGesture())
            if !review {
                HStack(spacing: 1) {
                    GlassIcon(name: "plus", label: "导入素材") { store.importLocalFiles() }
                    GlassIcon(name: "link", label: "从分享链接采集  ⌘L", active: store.showShare) {
                        store.showShare.toggle()
                    }
                    .popover(isPresented: $store.showShare, arrowEdge: .bottom) { ShareImportPanel() }
                    GlassIcon(name: "arrow.clockwise", label: "刷新素材库") {
                        Task { await store.refreshLibrary() }
                    }
                    .disabled(store.isRefreshing)
                    .contextMenu {
                        if store.remote == nil {
                            Button("重新扫描并重建索引") { Task { await store.refreshLibrary(rebuild: true) } }
                        }
                    }
                    GlassIcon(name: store.hasRunningTask ? "clock.arrow.circlepath" : "checklist", label: "任务与操作") {
                        store.showActivity.toggle()
                    }
                    .overlay(alignment: .topTrailing) {
                        if !store.isTagging && !store.failedTagIDs.isEmpty {
                            Circle().fill(.orange).frame(width: 8, height: 8)
                                .padding(3).allowsHitTesting(false)
                        }
                    }
                    .popover(isPresented: $store.showActivity, arrowEdge: .bottom) { ActivityPanel() }
                }.glassGroup()
            }
            HStack(spacing: 1) {
                if let zoom {
                    GlassIcon(name: "viewfinder", label: "放大或适应", action: zoom)
                } else {
                    GlassIcon(name: "square.grid.2x2", label: "缩略图大小", active: showSize) { showSize.toggle() }
                        .popover(isPresented: $showSize) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("缩略图大小").font(.headline)
                                HStack {
                                    Image(systemName: "square.grid.3x3")
                                    Slider(value: $store.cardWidth, in: 100...460).frame(width: 160)
                                        .accessibilityLabel("缩略图大小")
                                    Image(systemName: "square.grid.2x2")
                                }
                            }.padding(18)
                        }
                }
                sortMenu
            }.glassGroup()
            HStack(spacing: 1) {
                GlassIcon(name: colorScheme == .dark ? "sun.max" : "moon", label: "切换明暗") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.26)) {
                        appearance = colorScheme == .dark ? "light" : "dark"
                    }
                }
                .contextMenu {
                    Button("跟随系统") { appearance = "system" }
                    Button("浅色") { appearance = "light" }
                    Button("深色") { appearance = "dark" }
                }
                GlassIcon(name: "info.circle", label: details ? "隐藏详情" : "显示详情", active: details) {
                    if !details && !review && store.selectedAssetID == nil, let first = store.filteredAssets.first {
                        store.selectAsset(first.id)
                    }
                    details.toggle()
                }
                .background { if !review { DetailClickRegion(.toggle) } }
                .disabled(!review && store.filteredAssets.isEmpty)
            }.glassGroup()
            LibrarySearchField(query: $store.searchQuery, inReview: review)
                .frame(minWidth: 118, idealWidth: 215, maxWidth: 243)
            if let close {
                GlassIcon(name: "xmark", label: "关闭预览", action: close).glassGroup()
            }
        }
        .padding(.leading, review || !sidebar ? 100 : 24).padding(.trailing, 22)
        .frame(height: review ? 74 : 78)
        .background { Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()) }
    }

    private var sortMenu: some View {
        @Bindable var store = store
        return Menu {
            Picker("排序依据", selection: $store.sortField) {
                ForEach(AssetSort.allCases, id: \.self) { field in Text(field.rawValue).tag(field) }
            }.pickerStyle(.inline)
            Divider()
            Picker("排序方向", selection: $store.sortAscending) {
                Text("升序").tag(true)
                Text("降序").tag(false)
            }.pickerStyle(.inline)
            if !review {
                Divider()
                Menu("最低评分") {
                    Picker("最低评分", selection: $store.minRating) {
                        Text("全部评分").tag(0)
                        ForEach(1...5, id: \.self) { Text("至少 \($0) 星").tag($0) }
                    }.pickerStyle(.inline)
                }
                if !sidebar {
                    Button("连接设置…") { store.settingsTab = .server; store.showConnectionSheet = true }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(store.minRating > 0 ? Color.blue : .primary)
                .frame(width: 35, height: 33).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("排序和筛选")
        .help("排序和筛选 · \(store.sortField.rawValue) · \(store.sortAscending ? "升序" : "降序")")
    }

    private var folderMenu: some View {
        Menu {
            ForEach([SidebarDestination.all, .favorites, .untagged, .videos] + store.allFolders.map(SidebarDestination.folder), id: \.self) { destination in
                Button {
                    store.resetFilters()
                    store.selection = destination
                } label: { Label(destination.title, systemImage: destination.symbol) }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                Text(store.selection.title).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                Image(systemName: "chevron.down").font(.caption)
            }.padding(.horizontal, 11).frame(minWidth: 134, maxWidth: 190)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).glassGroup()
    }
}

struct GlassSidebar: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Binding var visible: Bool
    @State private var dropTargetFolder: String?
    @State private var deletingFolder: String?
    @State private var foldersOpen = true
    @State private var tagsOpen = true
    @Namespace private var selectionAnimation
    @FocusState private var focused: Bool

    var body: some View {
        let counts = store.facets
        VStack(spacing: 0) {
            HStack {
                Spacer()
                GlassIcon(name: "sidebar.left", label: "收起侧栏") { visible = false }
            }.padding(.trailing, 12).frame(height: 60)
                .background { Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()) }
            ScrollView {
                LazyVStack(spacing: 2) {
                    row(.all, store.assets.count)
                    row(.favorites, counts.favorites)
                    row(.untagged, counts.untagged)
                    row(.videos, counts.videos)
                    section("文件夹", isOpen: $foldersOpen, add: true)
                    if foldersOpen {
                        ForEach(store.allFolders, id: \.self) { folder in
                            row(.folder(folder), counts.folderCounts[folder] ?? 0)
                                .contextMenu {
                                    Button("重命名文件夹…") { store.renamingFolder = folder }
                                    Divider()
                                    Button("删除文件夹", role: .destructive) { deletingFolder = folder }
                                }
                                .onDrop(of: MediaDrop.acceptedTypes, isTargeted: Binding(
                                    get: { dropTargetFolder == folder },
                                    set: { if $0 { dropTargetFolder = folder } else if dropTargetFolder == folder { dropTargetFolder = nil } }
                                )) { store.receiveDrops($0, folder: folder, allowMove: true) }
                        }
                    }
                    if !store.allTags.isEmpty {
                        section("标签", isOpen: $tagsOpen)
                        if tagsOpen {
                            ForEach(store.allTags, id: \.self) { tag in
                                row(.tag(tag), counts.tagCounts[tag] ?? 0)
                            }
                        }
                    }
                }.padding(.horizontal, 10).padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .focusable().focusEffectDisabled().focused($focused)
            .onDeleteCommand {
                if case .folder(let name) = store.selection { deletingFolder = name }
            }
            Divider().padding(.horizontal, 14)
            Button {
                store.settingsTab = .server
                store.showConnectionSheet = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive").font(.system(size: 16))
                    Text("Lumina").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Circle().fill(store.isConnected ? .green : .orange).frame(width: 9, height: 9)
                }.padding(.horizontal, 23).frame(height: 56).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(store.isConnected ? "已连接" : "连接设置")
            .help("\(store.connectionStatus) · 设置")
        }
        .background {
            if !opaque {
                let dark = scheme == .dark
                let rim = RoundedRectangle(cornerRadius: 26, style: .continuous)
                rim.fill(LinearGradient(colors: [Color.white.opacity(dark ? 0.08 : 0.29),
                                                   Color.white.opacity(0.015), Color.white.opacity(dark ? 0.03 : 0.19)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(rim.strokeBorder(Color.white.opacity(dark ? 0.17 : 0.58), lineWidth: 0.9))
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .shadow(color: .black.opacity(0.09), radius: 14, y: 7)
        .alert("删除文件夹「\(deletingFolder ?? "")」？", isPresented: Binding(
            get: { deletingFolder != nil }, set: { if !$0 { deletingFolder = nil } }
        ), presenting: deletingFolder) { name in
            Button("删除分类（保留素材）", role: .destructive) { store.deleteFolder(name) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("仅移除此分类，保留素材原文件、其他分类、标签和备注。")
        }
        .onChange(of: store.libraryRoot) { deletingFolder = nil }
    }

    private func section(_ title: String, isOpen: Binding<Bool>, add: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { isOpen.wrappedValue.toggle() } } label: {
                HStack {
                    Text(title)
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isOpen.wrappedValue ? 0 : -90))
                }.contentShape(Rectangle())
            }
            if add {
                Button { store.requestNewFolder() } label: {
                    Image(systemName: "plus").frame(width: 20, height: 22)
                }.accessibilityLabel("新建文件夹").help("新建文件夹  ⇧⌘N")
            }
        }.font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            .buttonStyle(.plain).padding(.horizontal, 13).frame(height: 26).padding(.top, 18)
    }

    private func row(_ item: SidebarDestination, _ count: Int) -> some View {
        let selected = store.selection == item
        let targeted = dropTargetFolder.map { item == .folder($0) } == true
        return Button {
            focused = true
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) {
                store.selection = item
                store.searchQuery = ""
                store.clearSelection()
            }
        } label: {
            HStack(spacing: 11) {
                if case .tag(let tag) = item {
                    let colors: [Color] = [.cyan, .orange, .pink, .purple, .teal, .indigo, .mint]
                    Circle().fill(colors[tag.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }])
                        .frame(width: 11, height: 11).frame(width: 19)
                } else {
                    Image(systemName: item.symbol).font(.system(size: 16))
                        .foregroundStyle(selected ? .white : Color.blue).frame(width: 19)
                }
                Text(item.title).font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("\(count)").font(.system(size: 12).monospacedDigit()).opacity(0.72)
            }
            .padding(.horizontal, 13).frame(height: 37)
            .foregroundStyle(selected ? Color.white : .primary)
            .background {
                if selected {
                    Capsule().fill(Color(red: 0.01, green: 0.48, blue: 1))
                        .matchedGeometryEffect(id: "current", in: selectionAnimation)
                }
                if targeted { Capsule().strokeBorder(Color.blue, lineWidth: 2) }
            }
            .contentShape(Capsule())
        }.buttonStyle(SidebarRowStyle()).help(item.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarRowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.1 : hover ? 0.055 : 0), in: Capsule())
            .onHover { hover = $0 }
    }
}
