import SwiftUI

struct LibraryControls: View {
    @Environment(AssetStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            if !store.isConnected || store.minRating > 0 || store.colorFilterHex != nil {
                HStack(spacing: 12) {
                    if !store.isConnected {
                        Button(store.libraryRoot == nil && store.currentConnection == nil ? "演示 · 连接素材库" : "离线 · 重新连接") {
                            store.settingsTab = .server
                            store.showConnectionSheet = true
                        }.foregroundStyle(.orange)
                    }
                    if let hex = store.colorFilterHex {
                        Button { store.colorFilterHex = nil } label: {
                            HStack(spacing: 4) {
                                Circle().fill(ColorSwatch(hex: hex, ratio: 1).swiftUIColor).frame(width: 10, height: 10)
                                Text(hex).monospacedDigit()
                                Image(systemName: "xmark").imageScale(.small)
                            }
                        }.accessibilityLabel("移除颜色筛选 \(hex)")
                    }
                    if store.minRating > 0 {
                        Button("\(store.minRating) 星以上 ×") { store.minRating = 0 }.accessibilityLabel("移除评分筛选")
                    }
                    Spacer(minLength: 0)
                    if store.hasFilters && !store.filteredAssets.isEmpty {
                        Button("清空筛选") { store.resetFilters() }
                            .help("保留当前分类，清空搜索、评分和颜色条件")
                    }
                }
                .buttonStyle(.borderless).font(.callout).lineLimit(1)
                .padding(.horizontal, 14).padding(.bottom, 9)
            }
        }
    }
}

struct FloatingActivity: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if store.hasRunningTask {
                ActivityProgress()
                    .frame(width: 422)
                    .activityGlass()
                    .transition(.opacity)
            }
            if let event = store.notice {
                ActivityNotice(event: event)
                    .id(event.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: store.notice?.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: store.hasRunningTask)
    }
}

private extension View {
    func activityGlass() -> some View {
        padding(.horizontal, 16).padding(.vertical, 12)
            .background(.regularMaterial, in: .rect(cornerRadius: 22))
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
    }
}

private struct ActivityNotice: View {
    @Environment(AssetStore.self) private var store
    @State private var showDetails = false
    let event: LibraryActivity

    var body: some View {
        let pending = event.retryIDs.intersection(store.failedTagIDs)
        let warning = !event.failures.isEmpty || !pending.isEmpty
        HStack(spacing: 12) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(warning ? Color.orange : Color.accentColor)
                .font(.system(size: 17))
            VStack(alignment: .leading, spacing: 7) {
                Text(event.message).lineLimit(3).help(event.message)
                    .fixedSize(horizontal: false, vertical: true)
                if !pending.isEmpty || !event.failures.isEmpty {
                    HStack(spacing: 12) {
                        if !pending.isEmpty {
                            RetryTagsButton(ids: pending)
                        }
                        if !event.failures.isEmpty {
                            Button("失败明细") { showDetails = true }
                                .popover(isPresented: $showDetails, arrowEdge: .top) {
                                    ActivityPanel()
                                }
                        }
                    }
                } else if let id = event.assetID, store.asset(id) != nil {
                    Button("查看素材") { store.reveal(id) }
                }
            }.frame(maxWidth: 420, alignment: .leading)
            Button { store.notice = nil } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24).background(.primary.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("关闭操作结果")
        }
        .fixedSize(horizontal: true, vertical: false)
        .font(.callout).buttonStyle(.borderless).activityGlass()
        .task(id: event.id) {
            guard !event.keep, !warning else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if store.notice?.id == event.id { store.notice = nil }
        }
    }
}

private struct RetryTagsButton: View {
    @Environment(AssetStore.self) private var store
    let ids: Set<String>

    var body: some View {
        Button {
            store.retryTagging(ids)
        } label: {
            Label("重试失败项（\(ids.count)）", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.borderedProminent).controlSize(.small)
        .help("只处理仍未完成的素材，跳过已成功和无变化的素材")
        .disabled(store.isTagging || !store.isConnected)
    }
}

struct LibrarySearchField: View {
    @Environment(AssetStore.self) private var store
    @Binding var query: String
    var inReview = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索素材", text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onChange(of: store.searchFocusRequest) { focused = (store.previewAssetID != nil) == inReview }
                .onExitCommand { if query.isEmpty { focused = false } else { query = "" } }
                .onSubmit {
                    guard let first = store.filteredAssets.first else { return }
                    focused = false
                    store.selectAsset(first.id)
                    store.previewAssetID = first.id
                }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.accessibilityLabel("清空搜索")
            } else if !focused {
                Text("⌘F").font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain).font(.system(size: 14))
        .padding(.horizontal, 14).frame(height: 39)
        .glassEffect(.regular, in: .capsule)
        .overlay {
            if focused {
                Capsule().strokeBorder(Color.blue.opacity(0.5), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .help("搜索名称、标签、描述和备注  ⌘F · 回车预览首项")
    }
}

extension AssetStore {
    var hasRunningTask: Bool { importProgress != nil || isTagging || isMigrating || isRefreshing }
}

private struct ActivityProgress: View {
    @Environment(AssetStore.self) private var store
    var body: some View {
        VStack(spacing: 6) {
            if let value = store.importProgress {
                HStack {
                    row(store.importProgressLabel ?? "准备导入", value)
                    if store.remainingImports > 1 && !store.stopAfterCurrent {
                        Button("停止") { store.stopRemainingImports() }
                            .help("当前项完成后停止，保留已导入的素材")
                    }
                }
            }
            if let value = store.migrationProgress { row(store.migrationLabel ?? "正在迁移", value) }
            if let value = store.taggingProgress {
                HStack {
                    row(store.taggingMessage ?? "正在识别", value)
                    Button(store.stopTagging ? "停止中" : "停止") { store.stopTagging = true }
                        .disabled(store.stopTagging)
                        .help("已提交的请求继续完成，剩余素材保留在重试清单")
                }
            }
            if store.isRefreshing {
                HStack { ProgressView().controlSize(.small); Text("正在刷新素材库"); Spacer() }
            }
        }.font(.callout).buttonStyle(.borderless)
    }

    private func row(_ label: String, _ value: Double) -> some View {
        HStack(spacing: 8) {
            Text(label).lineLimit(1).truncationMode(.middle).help(label)
            Spacer(minLength: 0)
            ProgressView(value: value).frame(width: 86).accessibilityLabel(label)
            Text(value, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit()).frame(width: 38, alignment: .trailing)
        }
    }
}

struct ActivityPanel: View {
    @Environment(AssetStore.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("任务与操作").font(.headline)
                Spacer()
                if !store.activity.isEmpty {
                    Button("清空记录") { store.activity.removeAll(); store.notice = nil }
                        .buttonStyle(.borderless).controlSize(.small)
                }
            }
            if store.hasRunningTask { ActivityProgress() }
            if !store.failedTagIDs.isEmpty && !store.isTagging {
                RetryTagsButton(ids: store.failedTagIDs)
            }
            if store.activity.isEmpty {
                Text(store.hasRunningTask ? "任务完成后可在这里查看结果" : "当前素材库暂无操作记录")
                    .foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(store.activity) { event in
                            Divider()
                            HStack {
                                Text(event.time, style: .time).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if let id = event.assetID, store.asset(id) != nil {
                                    Button("查看素材") { store.reveal(id) }.buttonStyle(.borderless)
                                }
                            }
                            Text(event.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            let pending = event.retryIDs.intersection(store.failedTagIDs)
                            if !pending.isEmpty, pending != store.failedTagIDs {
                                RetryTagsButton(ids: pending)
                            }
                            if !event.failures.isEmpty {
                                DisclosureGroup("失败明细（\(event.failures.count)）") {
                                    ForEach(event.failures.indices, id: \.self) { index in
                                        Text(event.failures[index]).font(.caption).textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                        }
                    }
                }.frame(maxHeight: 290)
            }
        }.padding(16).frame(width: 370)
    }
}

struct NoteEditor: View {
    @Environment(AssetStore.self) private var store
    let asset: InspirationAsset
    @State private var confirmOverwrite = false

    var body: some View {
        let id = asset.id
        let text = store.drafts.text(id, saved: asset.notes)
        let conflict = store.drafts.conflicted(id, saved: asset.notes)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("备注").font(.subheadline.weight(.semibold))
                Spacer()
                if text != asset.notes {
                    Button("还原") { store.drafts.remove(id) }
                        .help("放弃草稿，显示素材库里的备注")
                    Button("保存备注") {
                        if conflict { confirmOverwrite = true }
                        else { store.updateNotes(text, for: id) }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                }
            }.controlSize(.small)
            TextEditor(text: Binding(get: { store.drafts.text(id, saved: asset.notes) },
                                     set: { store.drafts.change(id, saved: asset.notes, text: $0) }))
                .font(.callout).frame(minHeight: 40, maxHeight: 112)
                .scrollContentBackground(.hidden).padding(6)
                .background(.primary.opacity(0.07), in: .rect(cornerRadius: 11))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("添加备注…").font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 11).padding(.vertical, 7).allowsHitTesting(false)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("素材备注")
            if text != asset.notes {
                Text(conflict ? "库中备注有更新，保存前请核对。" : "草稿未保存 · 切换素材会保留，切库或退出会清除")
                    .font(.caption).foregroundStyle(conflict ? Color.orange : Color.secondary)
            }
        }
        .alert("覆盖素材库中更新的备注？", isPresented: $confirmOverwrite) {
            Button("保留草稿", role: .cancel) {}
            Button("覆盖备注", role: .destructive) { store.updateNotes(text, for: id) }
        } message: { Text("库中的备注\n\(asset.notes)") }
    }
}

struct SelectionInspector: View {
    @Environment(AssetStore.self) private var store

    var body: some View {
        let selected = store.selectedAssets
        let externalCount = selected.count { $0.externalPath?.isEmpty == false }
        let videos = selected.count { $0.kind == .video }
        let size = selected.reduce(UInt64(0)) { $0 + $1.fileSize }
        let common = selected.dropFirst().reduce(Set(selected.first?.folders ?? [])) { $0.intersection($1.folders) }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已选择 \(selected.count) 项").font(.system(size: 14, weight: .semibold))
                    Text("\(selected.count - videos) 张图片 · \(videos) 个视频")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                VStack(spacing: 10) {
                    property("合计大小", size == 0 ? "未知" : ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                    property("库内素材", "\(selected.count - externalCount) 项")
                    property("外部引用", "\(externalCount) 项")
                    property("共同分类", common.isEmpty ? "无" : common.sorted().joined(separator: "、"))
                }
                Divider()
                Text("所选素材").font(.subheadline.weight(.semibold))
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(selected.prefix(12)) { asset in
                        Button { store.selectAsset(asset.id) } label: {
                            HStack(spacing: 10) {
                                AssetThumbnailView(asset: asset)
                                    .frame(width: 36, height: 36)
                                    .background(.primary.opacity(0.05))
                                    .clipShape(.rect(cornerRadius: 3))
                                    .accessibilityHidden(true)
                                Text(asset.filename).font(.callout).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .help("单独查看「\(asset.filename)」").buttonStyle(.plain)
                    }
                }
                if selected.count > 12 { Text("另有 \(selected.count - 12) 项").foregroundStyle(.secondary) }
            }.padding(16)
        }
    }

    private func property(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 8)
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }
}

struct ShareImportPanel: View {
    @Environment(AssetStore.self) private var store
    @FocusState private var editing: Bool
    @AppStorage("lumina.share.autoTag") private var autoTag = false

    var body: some View {
        @Bindable var store = store
        let canSubmit = store.isConnected && !store.stopAfterCurrent
            && !store.shareDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("从链接采集").font(.headline)
                Spacer()
                if store.isConnected {
                    Label(store.activeImportFolder ?? "全部素材", systemImage: "folder")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            HStack(spacing: 9) {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField("粘贴分享文案、作品链接或媒体直链", text: $store.shareDraft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...4)
                    .focused($editing)
                    .onKeyPress(.return) {
                        if canSubmit { store.collectShare(autoTag: autoTag) }
                        return .handled
                    }
                if !store.shareDraft.isEmpty {
                    Button { store.shareDraft = ""; editing = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel("清空链接")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(
                editing ? Color.accentColor.opacity(0.65) : .primary.opacity(0.12), lineWidth: editing ? 1.5 : 0.5
            ).allowsHitTesting(false) }
            HStack {
                if store.isConnected {
                    Toggle("采集后自动打标签", isOn: $autoTag).toggleStyle(.checkbox).font(.callout)
                } else {
                    Button("连接素材库…") {
                        store.showShare = false
                        store.settingsTab = .server
                        store.showConnectionSheet = true
                    }.buttonStyle(.borderless)
                }
                Spacer()
                Button("采集") { store.collectShare(autoTag: autoTag) }
                    .buttonStyle(.glassProminent).controlSize(.large)
                    .keyboardShortcut(.defaultAction).disabled(!canSubmit)
            }
        }
        .padding(18).frame(width: 408)
        .onAppear { editing = true }
        .onExitCommand { store.showShare = false }
    }
}
