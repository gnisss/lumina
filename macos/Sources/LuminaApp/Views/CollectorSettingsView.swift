import SwiftUI
import AppKit

struct CollectorSettingsView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?

    private var manager: CollectorManager { store.collector }
    private static let version = CollectorPackage.bundled.flatMap { try? CollectorPackage($0).version }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Lumina 采集器", systemImage: "puzzlepiece.extension").font(.headline)
                if let version = Self.version { Text(version).foregroundStyle(.secondary) }
                Spacer()
                if manager.busy { ProgressView().controlSize(.small) }
            }
            if let folder = manager.folder {
                Text("此目录随 App 自动更新。请保持开发者模式开启，看到新版提示时，在浏览器插件里点「更新采集器」。")
                HStack {
                    Button(folder.lastPathComponent, systemImage: "folder") { reveal(folder) }
                        .lineLimit(1).help(folder.path)
                    Spacer()
                    Button("停止同步") {
                        do {
                            try store.pairing.allowReadOnlyFolder(folder)
                            message = "已停止更新，保留现有版本的配对权限。"
                        } catch { message = "已停止更新。当前目录无法配对，可使用固定连接。" }
                        manager.stopSync()
                        Task { await store.registerCollector() }
                    }
                    Button("立即同步") { sync() }.buttonStyle(.borderedProminent)
                }
            } else {
                Text("首次安装时，打开浏览器的扩展管理页，开启并保留开发者模式。将 Finder 选中的文件夹拖入该页，或点「加载已解压的扩展程序」选择它。")
                Button("显示内置采集器", systemImage: "folder") {
                    sync(select: CollectorPackage.standard, create: true)
                }.buttonStyle(.borderedProminent)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已从 ZIP 安装").fontWeight(.medium)
                    Text("选择浏览器加载的原文件夹一次，后续随 App 同步。保留原连接和分类设置。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("更新已有插件…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.message = "选择原采集器文件夹。只更新该目录中的插件，后续版本将自动同步至此。"
                    panel.prompt = "更新并同步"
                    if panel.runModal() == .OK, let url = panel.url { sync(select: url) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Label(store.pairing.ready ? "可配对 · " + store.connectionName : "跟随 App 切换素材库",
                      systemImage: store.pairing.ready ? "link" : "puzzlepiece.extension")
                    .fontWeight(.medium).lineLimit(1)
                Text("在浏览器采集器中点「与 Lumina 配对」。切换素材库后，下一次采集会自动使用新库。")
                    .font(.callout).foregroundStyle(.secondary)
                if let error = store.pairing.error { Text(error).foregroundStyle(.red).font(.callout) }
                DisclosureGroup("更多连接方式") {
                    HStack {
                        Button("授权现有采集器目录…") { authorize() }
                        Button("复制手动连接", action: copyConnection).disabled(!store.isConnected)
                    }.padding(.top, 5)
                }
            }
            if let error = manager.error, message == nil {
                Text(error).foregroundStyle(.red).font(.callout)
            } else if let message {
                Text(message).foregroundStyle(.secondary).font(.callout)
            }
            HStack { Spacer(); Button("完成", role: .cancel) { dismiss() } }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(manager.busy)
    }

    private func authorize() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "选择浏览器实际加载的采集器目录。只校验并允许该版本配对，不会改动文件。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.pairing.allowReadOnlyFolder(url)
            Task {
                await store.registerCollector()
                message = store.pairing.ready ? "目录已授权，请在浏览器中配对。" : nil
            }
        } catch { message = error.localizedDescription }
    }

    private func reveal(_ folder: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    private func sync(select: URL? = nil, create: Bool = false) {
        Task {
            message = nil
            let updated = await manager.sync(select: select, create: create)
            await store.registerCollector()
            guard manager.error == nil, let folder = manager.folder else { return }
            if create {
                reveal(folder)
                message = "将选中的文件夹拖入扩展管理页。请勿移动此目录。"
            } else {
                message = updated ? "文件已更新。请在浏览器点「更新采集器」，旧版没有此按钮时，在扩展管理页点一次「重新加载」。" : "当前目录已是最新版。"
            }
        }
    }

    private func copyConnection() {
        let token = store.remote?.token ?? store.apiToken
        let address = store.remote?.address ?? "http://127.0.0.1:\(store.serverPort)"
        guard !token.isEmpty, let url = try? LibraryConnection.endpoint(address),
              let data = try? JSONEncoder().encode(["baseUrl": url.absoluteString, "token": token]) else {
            message = "未找到连接，请先检查素材库服务。"
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.setString("lumina-connection:" + data.base64EncodedString(), forType: .string)
        let revision = board.changeCount
        message = "已复制含 Token 的连接信息，请在 60 秒内粘贴到采集器。"
        Task {
            try? await Task.sleep(for: .seconds(60))
            if board.changeCount == revision { board.clearContents() }
        }
    }
}
