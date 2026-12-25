import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the menu-bar icon and background server alive after closing the window.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct LuminaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = AssetStore()

    var body: some Scene {
        Window("Lumina", id: "main") {
            MainSplitView()
                .environment(store)
                .frame(minWidth: 1024, minHeight: 680)
                .task {
                    appDelegate.onTerminate = { [store] in
                        store.serverManager.stopManagedProcess()
                    }
                    store.updater.start()
                    await store.bootstrapAndConnect()
                }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                UpdateMenuButton().environment(store)
            }
            CommandGroup(after: .newItem) {
                Button("导入素材...") {
                    store.importLocalFiles()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("新建文件夹...") {
                    store.requestNewFolder()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("全选当前素材") {
                    store.selectAllFiltered()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Button("刷新素材库") {
                    Task { await store.connectAndReload() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            // Keep standard Cmd+Z for TextField/TextEditor editing intact.
            CommandGroup(after: .undoRedo) {
                Button("撤销上次 Agent 修改") {
                    store.undoLastProposal()
                }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(!store.canUndo)
            }
        }

        MenuBarExtra(
            "Lumina",
            systemImage: store.isConnected || store.serverManager.state.isRunning
                ? "photo.stack.fill"
                : "photo.stack"
        ) {
            MenuBarContentView()
                .environment(store)
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuBarContentView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let state = store.serverManager.state
        let statusLine = store.isConnected
            ? "● \(store.connectionStatus) · \(store.assets.count) 条素材"
            : "○ \(store.connectionStatus)"

        Text(statusLine)

        Divider()

        Button("打开 Lumina 主窗口") {
            openWindow(id: "main")
            NSApp.activate()
        }

        Button("刷新素材库") {
            Task { await store.connectAndReload() }
        }
        .disabled(store.remote == nil && !state.isRunning && !store.isConnected)

        Divider()

        if store.remote == nil {
            if state.isRunning {
                Button("重启后台服务") {
                    Task { await store.restartServer() }
                }
                Button("停止后台服务") {
                    Task { await store.stopServer() }
                }
            } else {
                Button("启动后台服务") {
                    Task { await store.startServer() }
                }
            }

            Toggle(
                "开机自动启动后台服务",
                isOn: Binding(
                    get: { store.serverManager.launchAgentEnabled },
                    set: { enabled in
                        Task { await store.setLaunchAgentEnabled(enabled) }
                    }
                )
            )

            Divider()
        }

        Button("复制 API Token") {
            store.copyServerToken()
        }

        UpdateMenuButton()

        Button("Agent 模型设置...") {
            store.settingsTab = .agent
            store.showConnectionSheet = true
            openWindow(id: "main")
            NSApp.activate()
        }

        if store.remote == nil {
            Button("在 Finder 打开素材库") {
                store.serverManager.openLibraryInFinder()
            }

            Button("在 Finder 打开缓存目录") {
                store.serverManager.openCacheInFinder()
            }

            Button("查看服务日志") {
                store.serverManager.openServerLog()
            }

            Divider()
        }

        Button("退出 Lumina") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

private struct UpdateMenuButton: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(store.updater.available.map { "查看更新 \($0.version)…" } ?? "检查更新…") {
            openWindow(id: "main")
            NSApp.activate()
            store.openUpdates(check: store.updater.available == nil)
        }
    }
}
