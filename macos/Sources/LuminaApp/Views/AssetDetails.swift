import SwiftUI

struct CardAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Work in viewport coordinates, clamping the pointer to the visible part of the card.
struct DetailPlacement {
    enum Side { case left, right, sheet }
    let side: Side
    let frame: CGRect
    let pointer: CGFloat

    init?(tile: CGRect, viewport: CGSize) {
        let bounds = CGRect(origin: .zero, size: viewport).insetBy(dx: 10, dy: 9)
        let visible = tile.intersection(bounds)
        guard !visible.isEmpty, bounds.width > 0, bounds.height > 0 else { return nil }
        let gap: CGFloat = 21
        let left = visible.minX - bounds.minX - gap
        let right = bounds.maxX - visible.maxX - gap
        let width = min(312, max(left, right))
        if width >= 258 {
            side = right >= width ? .right : .left
            let height = min(512, bounds.height)
            let x = side == .right ? visible.maxX + gap : visible.minX - gap - width
            let y = max(bounds.minY, min(visible.midY - height / 2, bounds.maxY - height))
            frame = CGRect(x: x, y: y, width: width, height: height)
            pointer = min(height - 36, max(36, visible.midY - y))
        } else {
            side = .sheet
            let height = min(482, bounds.height * 0.65)
            let w = min(bounds.width, 420)
            frame = CGRect(x: bounds.midX - w / 2,
                           y: visible.midY < bounds.midY ? bounds.maxY - height : bounds.minY,
                           width: w, height: height)
            pointer = 0
        }
    }
}

private struct Callout: Shape {
    let placement: DetailPlacement
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 25
        if placement.side == .sheet {
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        }
        let w = rect.width, h = rect.height, y = placement.pointer
        var p = Path()
        p.move(to: CGPoint(x: radius, y: 0))
        p.addLine(to: CGPoint(x: w - radius, y: 0))
        p.addQuadCurve(to: CGPoint(x: w, y: radius), control: CGPoint(x: w, y: 0))
        p.addLine(to: CGPoint(x: w, y: h - radius))
        p.addQuadCurve(to: CGPoint(x: w - radius, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: radius, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - radius), control: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: y + 16))
        p.addCurve(to: CGPoint(x: -11, y: y), control1: CGPoint(x: 0, y: y + 8), control2: CGPoint(x: -11, y: y + 4))
        p.addCurve(to: CGPoint(x: 0, y: y - 16), control1: CGPoint(x: -11, y: y - 4), control2: CGPoint(x: 0, y: y - 8))
        p.addLine(to: CGPoint(x: 0, y: radius))
        p.addQuadCurve(to: CGPoint(x: radius, y: 0), control: .zero)
        p.closeSubpath()
        if placement.side == .left { p = p.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)) }
        return p.offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

struct FloatingDetails: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let asset: InspirationAsset
    let tile: CGRect
    let viewport: CGSize
    let close: () -> Void

    var body: some View {
        let placement = DetailPlacement(tile: tile, viewport: viewport)
        Group {
            if let placement {
                let shape = Callout(placement: placement)
                let anchor = UnitPoint(x: placement.side == .left ? 1 : placement.side == .right ? 0 : 0.5,
                                       y: placement.pointer / placement.frame.height)
                InspectorView(asset: asset, close: close)
                    .id(asset.id)
                    .frame(width: placement.frame.width, height: placement.frame.height)
                    .clipShape(.rect(cornerRadius: 25))
                    .background {
                        shape.fill(.regularMaterial)
                            .overlay(shape.fill((colorScheme == .dark ? Color.black : .white).opacity(colorScheme == .dark ? 0.17 : 0.42)))
                            .overlay(shape.stroke(.white.opacity(colorScheme == .dark ? 0.21 : 0.64), lineWidth: 0.8))
                            .shadow(color: .black.opacity(0.24), radius: 23, y: 11)
                    }
                    .contentShape(shape)
                    .background(DetailClickRegion(.panel(AnyShape(shape))))
                    .position(x: placement.frame.midX, y: placement.frame.midY)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.9, anchor: anchor).combined(with: .opacity))
            }
        }
        .onChange(of: placement != nil) { if placement == nil { close() } }
    }
}

struct InspectorView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let asset: InspirationAsset
    var close: (() -> Void)?
    @State private var newTagText = ""
    @State private var paletteCopied = false
    @State private var copiedResetTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    heading
                    Divider()
                    metadata
                    if !asset.colors.isEmpty {
                        Divider()
                        palette
                    }
                    Divider()
                    tags
                    Divider()
                    NoteEditor(asset: asset).id(asset.id)
                    if !asset.aiCaption.isEmpty {
                        Divider()
                        Text("描述").font(.subheadline.weight(.semibold))
                        Text(asset.aiCaption).lineSpacing(3).font(.callout).textSelection(.enabled)
                    }
                    if asset.sourceURL != nil || asset.pageURL != nil {
                        Divider()
                        Text("来源").font(.subheadline.weight(.semibold))
                        if let source = asset.sourceURL, !source.isEmpty {
                            sourceLinkRow(title: "原始链接", urlString: source)
                        }
                        if let page = asset.pageURL, !page.isEmpty, page != asset.sourceURL {
                            sourceLinkRow(title: "所在网页", urlString: page)
                        }
                    }
                    if !store.isConnected, let banner = store.statusBanner, banner != store.activity.first?.message {
                        Text(banner).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            .scrollIndicators(.automatic)
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("素材详情")
        .onDisappear { copiedResetTask?.cancel() }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Text(asset.filename).font(.system(size: 17, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(asset.filename)
                Spacer(minLength: 0)
                Button { store.toggleFavorite(asset) } label: {
                    Image(systemName: asset.favorite ? "heart.fill" : "heart")
                        .font(.system(size: 17)).foregroundStyle(asset.favorite ? Color.pink : .primary)
                        .symbolEffect(.bounce, options: .nonRepeating, value: !reduceMotion && asset.favorite)
                        .frame(width: 26, height: 26)
                }.accessibilityLabel(asset.favorite ? "取消收藏" : "收藏")
                if let close {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 26).background(.primary.opacity(0.075), in: Circle())
                    }.accessibilityLabel("关闭详情").help("关闭详情  Esc")
                }
            }.buttonStyle(GlassButtonStyle())
            Menu {
                ForEach(store.allFolders, id: \.self) { folder in
                    Button { store.toggleFolder(folder, forAssetID: asset.id) } label: {
                        if asset.folders.contains(folder) { Label(folder, systemImage: "checkmark") }
                        else { Text(folder) }
                    }
                }
                Divider()
                Button("新建文件夹并移入…") { store.requestNewFolder(assigningToAssetIDs: [asset.id]) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(asset.folders.isEmpty ? "未归类" : asset.folders.joined(separator: "、"))
                        .lineLimit(2).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2)
                }.font(.callout).foregroundStyle(.secondary)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("管理分类").help("添加或移除分类")
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { star in
                    Button {
                        store.updateRating(for: asset.id, rating: asset.rating == star ? 0 : star)
                    } label: {
                        Image(systemName: star <= asset.rating ? "star.fill" : "star")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(star <= asset.rating ? Color.orange : .secondary)
                            .frame(width: 22, height: 23)
                            .symbolEffect(.bounce, options: .nonRepeating, value: !reduceMotion && star <= asset.rating)
                    }
                    .buttonStyle(GlassButtonStyle())
                    .accessibilityLabel("\(star) 星")
                    .help(star == asset.rating ? "清除评分" : "评为 \(star) 星")
                }
            }.padding(.top, 3)
        }
    }

    private var metadata: some View {
        let ext = (asset.filename as NSString).pathExtension.uppercased()
        return VStack(spacing: 7) {
            property("格式", ext.isEmpty ? asset.kind.label : (ext == "JPG" ? "JPEG" : ext))
            if asset.width > 0 && asset.height > 0 { property("尺寸", "\(asset.width) × \(asset.height)") }
            if let duration = asset.formattedDuration { property("时长", duration) }
            if asset.fileSize > 0 {
                property("文件大小", ByteCountFormatter.string(fromByteCount: Int64(clamping: asset.fileSize), countStyle: .file))
            }
        }.font(.system(size: 13).monospacedDigit())
    }

    private func property(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).lineLimit(1).textSelection(.enabled)
        }
    }

    private var palette: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("主色调")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    copyPalette(asset.colors, format: .summary)
                } label: {
                    Text(paletteCopied ? "已复制" : "复制配色").font(.callout)
                }
                .buttonStyle(.borderless)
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

            GeometryReader { proxy in
                let sum = max(0.0001, asset.colors.reduce(0) { $0 + max(0, $1.ratio) })
                let total = max(0, proxy.size.width - CGFloat(asset.colors.count - 1))
                let minimum = min(15, total / CGFloat(asset.colors.count))
                HStack(spacing: 1) {
                    ForEach(asset.colors) { swatch in
                        let extra = total - minimum * CGFloat(asset.colors.count)
                        Rectangle().fill(swatch.swiftUIColor)
                            .frame(width: minimum + extra * max(0, swatch.ratio) / sum)
                            .overlay { Rectangle().strokeBorder(.primary.opacity(0.10), lineWidth: 0.5) }
                                .overlay {
                                    if store.colorFilterHex == swatch.hex {
                                        Rectangle().strokeBorder(.white, lineWidth: 3)
                                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5)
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
                            .help("\(swatch.normalizedHex) · \(swatch.rgbString) · \(swatch.percentText)（点击筛选/右键复制）")
                            .accessibilityLabel("\(swatch.normalizedHex) \(swatch.percentText)")
                    }
                }
                .clipShape(.rect(cornerRadius: 10))
            }.frame(height: 28)
        }
    }

    private var tags: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("标签")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(store.isTagging ? "分析中…" : store.agentButtonTitle) {
                    store.requestAgentTagging(ids: [asset.id])
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(store.isTagging)
                .help("自动增删标签、补充空白描述，保留现有分类")
            }

            if !asset.tags.isEmpty {
                FlowTagsView(tags: asset.tags) { tagToRemove in
                    store.removeTag(tagToRemove, from: asset.id)
                }
            }

            HStack(spacing: 6) {
                TextField("添加标签", text: $newTagText)
                    .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 26)
                        .background(.primary.opacity(0.06), in: Capsule())
                    .onSubmit {
                        store.addTag(newTagText, to: asset.id)
                        newTagText = ""
                    }
                if !newTagText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("添加") {
                        store.addTag(newTagText, to: asset.id)
                        newTagText = ""
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
                Divider()
                HStack(spacing: 10) {
                    Button { store.migrateAsset(asset.id) } label: {
                        Label(asset.externalPath?.isEmpty == false ? "迁移到素材库" : "已在素材库", systemImage: "internaldrive")
                    }
                    .disabled(asset.externalPath?.isEmpty != false || store.isMigrating)
                    .help(asset.externalPath?.isEmpty == false ? "将原位置的素材移动到当前素材库" : "当前素材已在素材库")
                    Spacer(minLength: 0)
                    if let url = asset.localURL {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                            Image(systemName: "folder").frame(width: 24, height: 26)
                        }
                        .accessibilityLabel("在 Finder 中显示").help("在 Finder 中显示")
                    }
                    Button(role: .destructive) { store.pendingDeletion = [asset.id] } label: {
                        Image(systemName: "trash").frame(width: 24, height: 26)
                    }
                    .accessibilityLabel("删除素材").help("删除素材")
                }
                .buttonStyle(.plain).font(.callout)
                .frame(height: 40).padding(.horizontal, 16)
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
        .padding(.vertical, 2)
    }

    private func copyText(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        store.report("已复制 \(label)")
    }

    private func copyPalette(_ swatches: [ColorSwatch], format: PaletteCopyFormat) {
        let text = format.format(swatches)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store.report("已复制配色（\(format.rawValue)）")
        paletteCopied = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled {
                paletteCopied = false
            }
        }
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
    let onRemove: (String) -> Void

    var body: some View {
        WrappingFlowLayout(spacing: 5) {
            ForEach(tags, id: \.self) { tag in
                HStack(spacing: 2) {
                    Text(tag).font(.callout).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 184).fixedSize(horizontal: false, vertical: true)
                        .help(tag)
                    Button { onRemove(tag) } label: {
                        Image(systemName: "xmark").font(.system(size: 9))
                            .frame(width: 16, height: 19).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("移除标签「\(tag)」")
                    .help("移除标签「\(tag)」")
                }
                .padding(.leading, 7).padding(.trailing, 2).padding(.vertical, 3)
                .background(.primary.opacity(0.065), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Observe mouse-down without putting a hit-testing layer over the grid. The
/// original click still reaches the search field, sidebar, card or toolbar.
@MainActor
final class DetailClicks {
    weak var panel: NSView?
    weak var toggle: NSView?
    weak var notice: NSView?
    var panelShape: AnyShape?
    private var monitor: Any?
    private(set) var dismissedID: String?

    func observe(_ shown: Binding<Bool>, store: AssetStore) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self, weak store] event in
            guard let self, let window = self.toggle?.window, event.window === window else { return event }
            self.dismissedID = nil
            guard shown.wrappedValue else { return event }
            @MainActor func contains(_ view: NSView?, shape: AnyShape? = nil) -> Bool {
                guard let view, view.window === window else { return false }
                let point = view.convert(event.locationInWindow, from: nil)
                return shape?.path(in: view.bounds).contains(point) ?? view.bounds.contains(point)
            }
            if event.type == .leftMouseDown, contains(self.toggle) { return event }
            if contains(self.panel, shape: self.panelShape), !contains(self.notice) { return event }
            self.dismissedID = store?.selectedAssetID
            shown.wrappedValue = false
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension EnvironmentValues {
    @Entry var detailClicks: DetailClicks? = nil
}

struct DetailClickRegion: NSViewRepresentable {
    enum Role { case panel(AnyShape), toggle, notice }
    @Environment(\.detailClicks) private var clicks
    let role: Role
    init(_ role: Role) { self.role = role }

    final class Marker: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        switch role {
        case .panel(let shape):
            clicks?.panel = view
            clicks?.panelShape = shape
        case .toggle: clicks?.toggle = view
        case .notice: clicks?.notice = view
        }
    }
}
