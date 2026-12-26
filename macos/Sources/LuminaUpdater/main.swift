import AppKit
import Darwin

// Launch from the installed bundle. Only exchange a sibling staged by Lumina;
// never accept arbitrary app, executable or service paths as arguments.
let args = CommandLine.arguments
guard args.count == 3, let pid = pid_t(args[1]), pid > 1, let id = UUID(uuidString: args[2]),
      let binary = Bundle.main.executableURL else { exit(2) }
let app = binary.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let stage = app.deletingLastPathComponent().appending(path: ".lumina-update-" + id.uuidString)
let candidate = stage.appending(path: "Lumina.app")
let files = FileManager.default
guard app.pathExtension == "app",
      [stage, candidate].allSatisfy({ (try? files.attributesOfItem(atPath: $0.path)[.type]) as? FileAttributeType == .typeDirectory }),
      files.fileExists(atPath: candidate.appending(path: "Contents/Info.plist").path) else { exit(2) }

func launchctl(_ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

let service = "com.lumina.server"
let domain = "gui/\(getuid())"
let plist = URL.homeDirectory.appending(path: "Library/LaunchAgents/\(service).plist")
func restartBundledService() -> Bool {
    guard let data = try? Data(contentsOf: plist),
          let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let command = (dict["ProgramArguments"] as? [String])?.first,
          command == app.appending(path: "Contents/MacOS/lumina-server").path else { return true }
    let label = "\(domain)/\(service)"
    if launchctl(["print", label]) && !launchctl(["bootout", label]) { return false }
    return launchctl(["bootstrap", domain, plist.path])
}

func swap() -> Bool {
    renamex_np(app.path, candidate.path, UInt32(RENAME_SWAP)) == 0
}

@MainActor func launch(checkStartup: Bool = false) async -> Bool {
    let nonce = UUID().uuidString
    let receipt = stage.appending(path: nonce)
    let config = NSWorkspace.OpenConfiguration()
    if checkStartup { config.arguments = ["--lumina-update", id.uuidString, nonce] }
    config.createsNewApplicationInstance = true
    config.promptsUserIfNeeded = false
    guard let running = try? await NSWorkspace.shared.openApplication(at: app, configuration: config) else { return false }
    guard checkStartup else { return !running.isTerminated }
    for _ in 0..<720 {
        if running.isTerminated { return false }
        if let answer = try? String(contentsOf: receipt, encoding: .utf8) {
            if answer == "ready" {
                try? await Task.sleep(for: .seconds(3))
                return !running.isTerminated
            }
            break
        }
        try? await Task.sleep(for: .milliseconds(250))
    }
    running.terminate()
    for _ in 0..<100 {
        if running.isTerminated { return false }
        try? await Task.sleep(for: .milliseconds(100))
    }
    NSWorkspace.shared.activateFileViewerSelecting([candidate])
    failure("新版未完成启动验证，且尚未退出。原版本已保留在打开的目录中。")
}

@MainActor func failure(_ message: String) -> Never {
    let alert = NSAlert()
    alert.messageText = "Lumina 更新未完成"
    alert.informativeText = message
    alert.runModal()
    exit(1)
}

for _ in 0..<300 {
    if kill(pid, 0) != 0 { break }
    try? await Task.sleep(for: .milliseconds(100))
}
guard kill(pid, 0) != 0 else {
    try? files.removeItem(at: stage)
    failure("应用尚未退出，请稍后再试。")
}
guard swap() else {
    try? files.removeItem(at: stage)
    _ = await launch()
    failure("无法替换应用，已保留原版本。请检查应用程序目录权限。")
}
if restartBundledService(), await launch(checkStartup: true) {
    try? files.removeItem(at: stage)
    exit(0)
}
guard swap() else {
    NSWorkspace.shared.activateFileViewerSelecting([candidate])
    failure("新版未能启动，请从已打开的目录恢复原版本。")
}
let restarted = restartBundledService()
try? files.removeItem(at: stage)
let reopened = await launch()
failure(restarted && reopened ? "新版未通过启动验证，已恢复原版本。" : "已还原应用文件，请手动检查原版本与后台服务。")
