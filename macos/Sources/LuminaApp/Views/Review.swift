import AppKit
import AVKit
import SwiftUI

struct AssetLightboxOverlay: View {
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

    private var playlist: (items: [InspirationAsset], index: Int?) { store.playlist(for: asset.id) }
    private var currentIndex: Int? { playlist.index }

    private var canGoPrevious: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0
    }

    private var canGoNext: Bool {
        guard let idx = currentIndex else { return false }
        return idx + 1 < playlist.items.count
    }

    @Binding var appearance: String
    let hero: Namespace.ID
    @State private var inspector = true
    @State private var forward = true
    @State private var currentMediaID: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(sidebar: .constant(false), details: $inspector, appearance: $appearance,
                            zoom: toggleZoom, close: close)
            if store.filteredAssets.isEmpty {
                VStack(spacing: 12) {
                    Text("没有匹配的素材").font(.title3)
                    Button("返回全部素材") { store.resetFilters(); store.selection = .all }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 13) {
                    VStack(spacing: 12) {
                        HStack(spacing: 16) {
                            GlassIcon(name: "chevron.left", label: "上一张") { navigate(offset: -1) }
                                .glassGroup().disabled(!canGoPrevious)
                            stage
                            GlassIcon(name: "chevron.right", label: "下一张") { navigate(offset: 1) }
                                .glassGroup().disabled(!canGoNext)
                        }.padding(.horizontal, 9)
                        infoLine
                        ReviewStrip(items: playlist.items, current: asset.id, select: select)
                            .padding(.horizontal, 28)
                    }
                    if inspector {
                        InspectorView(asset: asset).id(asset.id)
                            .frame(width: 308)
                            .glassEffect(.regular, in: .rect(cornerRadius: 26))
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
                .animation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.05), value: inspector)
            }
        }
        .background {
            let dark = scheme == .dark
            (dark ? Color(red: 0.075, green: 0.085, blue: 0.105) : Color(white: 0.965))
                .overlay {
                    if !opaque && !store.filteredAssets.isEmpty {
                        AssetThumbnailView(asset: asset, fill: true)
                            .saturation(1.35).scaleEffect(1.2).blur(radius: 54, opaque: true)
                            .opacity(dark ? 0.34 : 0.28)
                    }
                }.clipped().allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onChange(of: store.visibleOrder.ids) {
            guard store.previewAssetID != nil, store.visibleOrder[asset.id] == nil else { return }
            if let first = store.filteredAssets.first { select(first.id) }
            else { player?.pause() }
        }
        .onChange(of: store.filteredAssets.isEmpty) {
            if store.filteredAssets.isEmpty { player?.pause() }
        }
        .task(id: asset.id) {
            isLoading = true
            fullImage = nil
            player?.pause()
            player = nil
            resetZoom()
            currentMediaID = asset.id
            if asset.kind == .video {
                let videoURL = await store.loadVideoURL(for: asset)
                guard !Task.isCancelled else { return }
                if let videoURL {
                    player = AVPlayer(url: videoURL)
                }
            } else {
                let loaded = await store.loadFullImage(for: asset)
                guard !Task.isCancelled else { return }
                fullImage = loaded
            }
            isLoading = false
        }
        .onDisappear { player?.pause(); player = nil }
        .onExitCommand { close() }
    }

    private var infoLine: some View {
        HStack(spacing: 13) {
            if let idx = currentIndex {
                Text(String(format: "%02d / %02d", idx + 1, playlist.items.count))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Text(asset.filename).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(asset.filename)
            if let source = asset.sourceURL ?? asset.pageURL,
               let url = URL(string: source), url.scheme == "http" || url.scheme == "https" {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }
                    .accessibilityLabel("来源网页").help(source)
            }
            if asset.kind == .video {
                Text(asset.formattedDuration ?? "视频").monospacedDigit().foregroundStyle(.secondary)
                if let url = asset.localURL {
                    Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "play.rectangle") }
                        .accessibilityLabel("用默认播放器打开").help("用默认播放器打开")
                }
            } else {
                Button { applyZoom(zoomScale / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("缩小")
                Slider(value: Binding(get: { Double(zoomScale) }, set: { applyZoom(CGFloat($0)) }),
                       in: Double(minZoom)...Double(maxZoom))
                    .controlSize(.small).frame(width: 84).accessibilityLabel("缩放比例")
                Button { applyZoom(zoomScale * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("放大")
                Button("\(Int((zoomScale * 100).rounded()))%") { resetZoom() }
                    .monospacedDigit().help("适应窗口").accessibilityLabel("适应")
            }
        }
        .padding(.horizontal, 28).frame(height: 25).buttonStyle(.plain).font(.callout)
    }

    private func toggleZoom() {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.24)) {
            if asset.kind == .video { inspector.toggle() }
            else if zoomScale > 1.05 { resetZoom() }
            else { applyZoom(2) }
        }
    }

    private var stage: some View {
        GeometryReader { proxy in
            ZStack {
                Color.clear.contentShape(Rectangle()).onTapGesture { close() }
                Group {
                    if currentMediaID != asset.id || isLoading {
                        AssetThumbnailView(asset: asset)
                            .clipShape(.rect(cornerRadius: 21))
                    } else if asset.kind == .video {
                        if let player {
                            LuminaAVPlayerView(player: player)
                                .clipShape(.rect(cornerRadius: 21))
                                .onAppear { player.play() }.onDisappear { player.pause() }
                        } else {
                            ContentUnavailableView("无法播放视频", systemImage: asset.kind.symbol)
                        }
                    } else if let fullImage {
                        Image(nsImage: fullImage)
                            .resizable().scaledToFit()
                            .clipShape(.rect(cornerRadius: 21))
                            .scaleEffect(zoomScale).offset(panOffset)
                            .shadow(color: .black.opacity(0.24), radius: 22, y: 10)
                            .gesture(DragGesture().onChanged { value in
                                guard zoomScale > 1 else { return }
                                panOffset = CGSize(width: dragBaseOffset.width + value.translation.width,
                                                   height: dragBaseOffset.height + value.translation.height)
                            }.onEnded { _ in dragBaseOffset = panOffset })
                            .simultaneousGesture(MagnifyGesture().onChanged { value in
                                if magnifyBaseScale == nil { magnifyBaseScale = zoomScale }
                                applyZoom((magnifyBaseScale ?? 1) * value.magnification)
                            }.onEnded { _ in magnifyBaseScale = nil })
                            .onTapGesture(count: 2, perform: toggleZoom)
                    } else {
                        ContentUnavailableView("无法加载图片预览", systemImage: asset.kind.symbol)
                    }
                }
                .frame(maxWidth: proxy.size.width, maxHeight: proxy.size.height)
                .matchedGeometryEffect(id: asset.id, in: hero)
                .id(asset.id)
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .offset(x: forward ? 24 : -24).combined(with: .opacity),
                    removal: .offset(x: forward ? -22 : 22).combined(with: .opacity)))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: asset.id)
        }
        .clipped()
        .background {
            LightboxEventMonitor(
                onScrollWheel: { deltaY, isPrecise in
                    guard asset.kind != .video else { return }
                    let clampedDelta = isPrecise ? max(-30, min(30, deltaY)) : max(-5, min(5, deltaY))
                    let sensitivity: CGFloat = isPrecise ? 0.008 : 0.05
                    let factor = exp(clampedDelta * sensitivity)
                    applyZoom(zoomScale * factor)
                },
                onKeyDown: { keyCode, characters in
                    switch keyCode {
                    case 49:
                        if asset.kind != .video { close() }
                        else if let player { if player.rate == 0 { player.play() } else { player.pause() } }
                        return true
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
                        guard asset.kind != .video else { return false }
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
        guard playlist.items.indices.contains(next) else { return }
        select(playlist.items[next].id)
    }

    private func select(_ id: String) {
        forward = (store.visibleOrder[id] ?? 0) > (currentIndex ?? 0)
        store.selectAsset(id)
        store.previewAssetID = id
    }

    private func close() {
        store.previewAssetID = nil
    }
}

private struct ReviewStrip: View {
    let items: [InspirationAsset]
    let current: String
    let select: (String) -> Void
    @Namespace private var cursor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(items) { item in
                        Button { select(item.id) } label: {
                            AssetThumbnailView(asset: item, fill: true)
                                .frame(width: 76, height: 61)
                                .clipShape(.rect(cornerRadius: 13))
                                .opacity(current == item.id ? 1 : 0.84)
                                .overlay {
                                    if current == item.id {
                                        RoundedRectangle(cornerRadius: 16).inset(by: -3)
                                            .stroke(.primary, lineWidth: 2)
                                            .matchedGeometryEffect(id: "ring", in: cursor)
                                    }
                                }
                        }
                        .buttonStyle(GlassButtonStyle()).id(item.id)
                        .accessibilityLabel("审片 · \(item.filename)")
                        .accessibilityAddTraits(current == item.id ? .isSelected : [])
                        .help(item.filename)
                    }
                }.padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            .frame(height: 85).clipShape(.rect(cornerRadius: 24))
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .onAppear { reader.scrollTo(current, anchor: .center) }
            .onChange(of: current) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.32)) { reader.scrollTo(current, anchor: .center) }
            }
        }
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
                    guard let host = self.hostView, host.bounds.contains(host.convert(event.locationInWindow, from: nil)) else { return event }
                    let delta = event.scrollingDeltaY
                    if abs(delta) > 0.001 {
                        self.onScrollWheel(delta, event.hasPreciseScrollingDeltas)
                    }
                    return nil
                }
                if event.type == .keyDown {
                    if window.firstResponder is NSTextView || window.attachedSheet != nil { return event }
                    if event.isARepeat && event.keyCode == 49 { return nil }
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
