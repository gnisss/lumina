import SwiftUI
import AppKit

struct LibrarySettingsView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var entry = LibraryConnection()
    @State private var port = ""
    @State private var token = ""
    @State private var library = ""
    @State private var cache = ""
    @Binding var busy: Bool
    @State private var message: String?
    @State private var failed = false

    private var manager: ServerManager { store.serverManager }
    private var saved: [LibraryConnection] { manager.connections.entries.filter { $0.mode == entry.mode } }
    private var active: Bool { entry.id == manager.connections.hostedID || entry.id == manager.connections.remoteID }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("素材库", selection: Binding(get: { entry.mode }, set: { mode in
                entry = [manager.connections.nas, manager.connections.remote].compactMap { $0 }
                    .first { $0.mode == mode } ?? LibraryConnection(mode: mode)
            })) {
                ForEach(LibraryMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Form {
                if entry.mode != .local {
                    HStack {
                        Picker("已保存连接", selection: Binding<UUID?>(
                            get: { saved.contains(where: { $0.id == entry.id }) ? entry.id : nil },
                            set: { id in entry = saved.first { $0.id == id } ?? LibraryConnection(mode: entry.mode) }
                        )) {
                            Text("新建连接").tag(nil as UUID?)
                            ForEach(saved) { item in Text(item.title).tag(Optional(item.id)) }
                        }
                        if saved.contains(where: { $0.id == entry.id }) && !active {
                            Button("移除连接") {
                                do {
                                    try store.removeConnection(entry.id)
                                    entry = LibraryConnection(mode: entry.mode)
                                } catch { report(error) }
                            }
                            .help("只移除保存的连接，保留原素材库")
                        }
                    }
                    TextField("连接名称", text: $entry.name, prompt: Text("选填"))
                }
                switch entry.mode {
                case .local: localFields
                case .nas: nasFields
                case .remote: remoteFields
                }
                if entry.mode != .remote {
                    TextField("本机端口", text: $port)
                    if store.remote == nil && (entry.mode == .local ? manager.connections.nas == nil : active) {
                        Toggle("开机自动启动后台服务", isOn: Binding(
                            get: { manager.launchAgentEnabled },
                            set: { enabled in
                                Task { await store.setLaunchAgentEnabled(enabled) }
                            }
                        ))
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: 294)

            if let message {
                Text(message).font(.callout).foregroundStyle(failed ? .red : .green)
                    .lineLimit(3).textSelection(.enabled)
            }

            HStack {
                Button(busy ? "处理中…" : "验证连接") { perform(verifyOnly: true) }
                if busy { ProgressView().controlSize(.small) }
                if store.remote == nil && (entry.mode == .local ? manager.connections.nas == nil : entry.mode == .nas && active) {
                    Button(manager.state.isRunning ? "重启服务" : "启动服务") { perform(restart: true) }
                    if manager.state.isRunning {
                        Button("停止服务") { Task { await store.stopServer() } }
                    }
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存并连接") { perform() }
                    .buttonStyle(.glassProminent)
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear {
            port = String(store.serverPort)
            token = store.localToken
            library = manager.localLibraryPath
            cache = manager.localCachePath
            if let current = store.currentConnection { entry = current }
        }
        .onChange(of: entry) { message = nil }
        .onChange(of: [port, token, library, cache]) { message = nil }
    }

    @ViewBuilder private var localFields: some View {
        HStack {
            TextField("素材库目录", text: $library)
            Button("选择…") {
                if let url = pickFolder(library) {
                    if LibraryConnection.isSMB(url.path) {
                        entry = LibraryConnection(mode: .nas, address: LibraryConnection.shareAddress(for: url) ?? "", directory: url.path)
                    } else {
                        library = url.path
                        token = ServerManager.readToken(in: library) ?? ""
                    }
                }
            }
        }
        HStack {
            TextField("缓存目录", text: $cache, prompt: Text("默认（素材库/.lumina）"))
            Button("选择…") { if let url = pickFolder(cache) { cache = url.path } }
            if !cache.isEmpty { Button("默认") { cache = "" } }
        }
        HStack {
            SecureField("API Token", text: $token, prompt: Text("留空自动读取"))
            Button("复制") {
                if !token.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(token, forType: .string)
                    failed = false
                    message = "已复制本机 API Token"
                }
            }
        }
    }

    @ViewBuilder private var nasFields: some View {
        HStack {
            TextField("共享地址", text: Binding(get: { entry.address }, set: { value in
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
            TextField("素材库目录", text: .constant(entry.directory), prompt: Text("选择已挂载的共享文件夹"))
                .disabled(true)
            Button("选择目录…") {
                if let url = pickFolder(entry.directory.isEmpty ? "/Volumes" : entry.directory) {
                    entry.directory = url.resolvingSymlinksInPath().path
                    if let share = LibraryConnection.shareAddress(for: url) { entry.address = share }
                }
            }
        }
        Text("已挂载时可直接选择目录。原图、标签和分类存入共享文件夹，索引和缩略图缓存在这台 Mac。不会自动导入目录中的散图。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var remoteFields: some View {
        TextField("服务地址", text: Binding(get: { entry.address }, set: { value in
            if !entry.token.isEmpty && entry.address != value { entry.token = "" }
            entry.address = value
        }), prompt: Text("https://nas.example.com/lumina"))
        SecureField("API Token", text: $entry.token, prompt: Text("远程 Lumina 服务的 Token"))
        Text("支持局域网 IP、域名、端口和反向代理路径。浏览器插件仍采集到本机托管的素材库。")
            .font(.caption).foregroundStyle(.secondary)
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

    private func perform(verifyOnly: Bool = false, restart: Bool = false) {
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
                    guard let number = Int(port), (1...65535).contains(number) else {
                        throw ConnectionFailure("端口应为 1 到 65535")
                    }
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
                            let key = token.isEmpty ? (ServerManager.readToken(in: library) ?? "") : token
                            guard !key.isEmpty else { throw ConnectionFailure("请填写 API Token 或先启动本机服务") }
                            let client = try LibraryConnection(mode: .remote, address: "http://127.0.0.1:\(number)", token: key).remoteClient()
                            message = try await client.verify(expectedRoot: library)
                            return
                        }
                    }
                    try await store.applyHosted(target, port: number, token: token, library: library, cache: cache, restart: restart)
                }
                if restart { message = store.statusBanner } else { dismiss() }
            } catch { report(error) }
        }
    }
}
