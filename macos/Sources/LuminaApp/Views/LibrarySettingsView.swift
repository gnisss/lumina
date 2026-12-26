import SwiftUI
import AppKit

struct LibrarySettingsView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var entry = LibraryConnection()
    @State private var port = ""
    @State private var automaticPort = true
    @State private var advanced = false
    @State private var library = ""
    @State private var cache = ""
    @Binding var busy: Bool
    @State private var message: String?
    @State private var failed = false

    private var manager: ServerManager { store.serverManager }
    private var saved: [LibraryConnection] { manager.connections.entries.filter { $0.mode == entry.mode } }
    private var currentMode: LibraryMode { store.currentConnection?.mode ?? .local }
    private var current: Bool {
        guard currentMode == entry.mode else { return false }
        return entry.mode == .local ? library == manager.localLibraryPath : entry == store.currentConnection
    }
    private var protected: Bool { entry.id == manager.connections.hostedID || entry.id == manager.connections.remoteID }
    private var canManage: Bool { current && entry.mode != .remote }
    private var directoryChanged: Bool { library != manager.localLibraryPath }
    private var selectedName: String {
        if let item = store.currentConnection { return item.title }
        return URL(fileURLWithPath: manager.localLibraryPath).lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: store.isConnected ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(store.isConnected ? Color.green : Color.secondary)
                Text(store.isConnected ? "正在使用" : "上次选择").foregroundStyle(.secondary)
                Text(currentMode.rawValue + " · " + selectedName).lineLimit(1).truncationMode(.middle)
            }.font(.callout)
            Picker("存储位置", selection: Binding(get: { entry.mode }, set: { mode in
                guard mode != entry.mode else { return }
                entry = manager.connections.entries.first { $0.mode == mode &&
                    ($0.id == manager.connections.hostedID || $0.id == manager.connections.remoteID) }
                    ?? LibraryConnection(mode: mode)
                advanced = false
                resetDraft()
            })) {
                ForEach(LibraryMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()

            Form {
                Section {
                    if entry.mode != .local { savedConnections }
                    switch entry.mode {
                    case .local: localFields
                    case .nas: nasFields
                    case .remote: remoteFields
                    }
                }
                if entry.mode != .remote {
                    Section {
                        DisclosureGroup("高级设置", isExpanded: $advanced) { advancedFields }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: advanced ? 398 : entry.mode == .local ? 188 : entry.mode == .nas ? 292 : 228)

            if let message {
                Text(message).font(.callout).foregroundStyle(failed ? .red : .green)
                    .lineLimit(3).textSelection(.enabled)
            }
            HStack {
                Button("验证连接") { perform(verifyOnly: true) }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button(current ? "保存并连接" : "使用此素材库") { perform() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear {
            resetDraft()
            if let item = store.currentConnection { entry = item }
        }
        .onChange(of: entry) { message = nil }
        .onChange(of: [port, library, cache]) { message = nil }
        .onChange(of: automaticPort) { message = nil }
    }

    private func resetDraft() {
        automaticPort = store.automaticPort
        port = String(store.serverPort)
        library = manager.localLibraryPath
        cache = manager.localCachePath
        message = nil
    }

    @ViewBuilder private var savedConnections: some View {
        if !saved.isEmpty {
            HStack {
                Picker("已保存", selection: Binding<UUID?>(
                    get: { saved.contains(where: { $0.id == entry.id }) ? entry.id : nil },
                    set: { id in
                        entry = saved.first { $0.id == id } ?? LibraryConnection(mode: entry.mode)
                        resetDraft()
                    }
                )) {
                    Text("新建连接").tag(nil as UUID?)
                    ForEach(saved) { item in
                        Text(item.title + (store.currentConnection?.id == item.id ? "（当前）" : "")).tag(Optional(item.id))
                    }
                }
                if saved.contains(where: { $0.id == entry.id }) && !protected {
                    Button("移除") {
                        do {
                            try store.removeConnection(entry.id)
                            entry = LibraryConnection(mode: entry.mode)
                        } catch { report(error) }
                    }.help("只移除保存的连接，保留原素材库")
                }
            }
        }
        TextField("连接名称", text: $entry.name, prompt: Text("选填"))
    }

    @ViewBuilder private var localFields: some View {
        HStack {
            TextField("素材库目录", text: $library)
            Button("选择…") {
                if let url = pickFolder(library) {
                    if LibraryConnection.isSMB(url.path) {
                        entry = LibraryConnection(mode: .nas, address: LibraryConnection.shareAddress(for: url) ?? "", directory: url.path)
                    } else {
                        library = url.resolvingSymlinksInPath().path
                    }
                }
            }
        }
        Text("素材、分类和标签保存在此 Mac。切换目录会打开另一个素材库，原有素材保留在原处。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var nasFields: some View {
        HStack {
            TextField("共享地址", text: Binding(get: { entry.address }, set: { value in
                guard value != entry.address else { return }
                entry.address = value
                entry.directory = ""
            }), prompt: Text("smb://nas.local/共享名"))
            Button("连接 NAS") {
                do {
                    let url = try LibraryConnection.endpoint(entry.address, smb: true)
                    if !NSWorkspace.shared.open(url) { throw ConnectionFailure("无法打开共享，请检查地址") }
                } catch { report(error) }
            }
        }
        HStack {
            LabeledContent("素材库目录") {
                Text(entry.directory.isEmpty ? "选择已挂载的共享文件夹" : entry.directory)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(entry.directory)
            }
            Button("选择目录…") {
                if let url = pickFolder(entry.directory.isEmpty ? "/Volumes" : entry.directory) {
                    entry.directory = url.resolvingSymlinksInPath().path
                    if let share = LibraryConnection.shareAddress(for: url) { entry.address = share }
                }
            }
        }
        Text("已在 Finder 连接时，直接选择目录即可。原图、分类和标签保存在 NAS，索引和缩略图缓存在此 Mac。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var remoteFields: some View {
        TextField("服务地址", text: Binding(get: { entry.address }, set: { value in
            if entry.address != value { entry.token = "" }
            entry.address = value
        }), prompt: Text("https://nas.example.com/lumina"))
        SecureField("API Token", text: $entry.token, prompt: Text("远程 Lumina 服务提供的凭据"))
        Text("用于另一台设备上运行的 Lumina 服务。只有共享文件夹时，请选「NAS · SMB」。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var advancedFields: some View {
        if entry.mode == .local {
            HStack {
                TextField("缓存目录", text: $cache, prompt: Text("自动 · 素材库内"))
                Button("选择…") { if let url = pickFolder(cache) { cache = url.path } }
                if !cache.isEmpty { Button("默认") { cache = "" } }
            }
        } else {
            LabeledContent("缓存", value: "按 NAS 连接独立保存在此 Mac")
        }
        HStack {
            Toggle("自动选择本机端口", isOn: $automaticPort)
            if automaticPort {
                if canManage { Text(String(store.serverPort)).foregroundStyle(.secondary).monospacedDigit() }
            } else {
                TextField("本机端口", text: $port).labelsHidden().frame(width: 88)
            }
        }
        HStack {
            LabeledContent("服务凭据", value: "自动管理")
            if canManage && store.isConnected {
                Button("复制 API Token") { store.copyServerToken(); failed = false; message = store.statusBanner }
            }
        }
        if canManage {
            Toggle("登录时自动启动后台服务", isOn: Binding(
                get: { manager.launchAgentEnabled },
                set: { enabled in service { await store.setLaunchAgentEnabled(enabled) } }
            ))
            HStack {
                Button("打开缓存") { manager.openCacheInFinder() }
                Spacer()
                Button(manager.state.isRunning ? "重启服务" : "启动服务") {
                    service { await store.restartServer() }
                }
                if manager.state.isRunning {
                    Button("停止服务") { service { await store.stopServer() } }
                }
            }
        }
    }

    private func service(_ body: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            await body()
            failed = !store.isConnected && manager.state != .stopped
            message = store.statusBanner
        }
    }

    private func pickFolder(_ current: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if !current.isEmpty { panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true) }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func report(_ error: Error) {
        failed = true
        message = error is DecodingError ? "返回内容不是有效的 Lumina 数据，请核对服务地址和代理路径" : error.localizedDescription
    }

    private func perform(verifyOnly: Bool = false) {
        guard !busy else { return }
        busy = true
        failed = false
        message = nil
        Task {
            defer { busy = false }
            do {
                var target = entry
                target.name = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if target.mode == .remote {
                    let client = try target.remoteClient()
                    target.address = client.baseURL.absoluteString
                    target.token = client.token
                    if verifyOnly { message = try await client.verify(); return }
                    try await store.connectRemote(target)
                } else {
                    let number = try await store.hostPort(automatic: automaticPort, custom: port)
                    if target.mode == .nas {
                        if !target.address.isEmpty { target.address = try LibraryConnection.endpoint(target.address, smb: true).absoluteString }
                        if verifyOnly {
                            try await target.verifyShare()
                            message = "验证通过 · SMB 共享可读写，文件锁、重命名和删除正常"
                            return
                        }
                    } else {
                        guard library.hasPrefix("/") else { throw ConnectionFailure("请选择本机素材库目录") }
                        let localPath = library
                        if await Task.detached(operation: { LibraryConnection.isSMB(localPath) }).value {
                            throw ConnectionFailure("请在「NAS · SMB」中选择共享目录，索引和凭据会保存在本机")
                        }
                        if verifyOnly {
                            if current, store.isConnected, number == store.serverPort {
                                message = try await store.verifyHostedLibrary()
                            } else {
                                try await Task.detached {
                                    try LibraryConnection.probeDirectory(URL(fileURLWithPath: localPath, isDirectory: true))
                                }.value
                                message = "目录可读写，连接后会自动启动服务。"
                            }
                            return
                        }
                    }
                    let key = directoryChanged ? "" : store.localToken
                    try await store.applyHosted(target, port: number, token: key, library: library, cache: cache)
                    store.automaticPort = automaticPort
                }
                dismiss()
            } catch { report(error) }
        }
    }
}
