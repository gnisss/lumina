import AppKit
import Darwin
import Foundation
import Observation

/// Manages the local `lumina-server --http` background process and an optional
/// user LaunchAgent (`~/Library/LaunchAgents/com.lumina.server.plist`) so Chrome
/// extension clipping keeps working even when the main Lumina window is closed.
@MainActor
@Observable
final class ServerManager {
    static let launchAgentLabel = "com.lumina.server"
    private static let libraryPathDefaultsKey = "lumina.server.libraryPath"
    private static let cachePathDefaultsKey = "lumina.server.cachePath"
    private static let binaryPathDefaultsKey = "lumina.server.binaryPath"

    enum ServiceState: Equatable, Sendable {
        case stopped
        case starting
        case runningManaged
        case runningExternal
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .runningManaged, .runningExternal: true
            default: false
            }
        }

        var statusText: String {
            switch self {
            case .stopped: "后台服务已停止"
            case .starting: "正在启动后台服务..."
            case .runningManaged: "后台服务运行中"
            case .runningExternal: "已连接外部服务"
            case .failed(let msg): "服务异常：\(msg)"
            }
        }
    }

    var state: ServiceState = .stopped
    var connections = ConnectionBook()
    var libraryPath: String { connections.nas?.directory ?? localLibraryPath }
    var cachePath: String { connections.nas?.cache ?? localCachePath }
    var localLibraryPath: String {
        didSet {
            UserDefaults.standard.set(localLibraryPath, forKey: Self.libraryPathDefaultsKey)
        }
    }
    /// Empty means the default `<libraryPath>/.lumina` directory.
    var localCachePath: String {
        didSet {
            UserDefaults.standard.set(localCachePath, forKey: Self.cachePathDefaultsKey)
        }
    }
    var launchAgentEnabled: Bool = false

    private var managedProcess: Process?
    private var logHandle: FileHandle?

    var effectiveCachePath: String {
        let trimmed = cachePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return URL(fileURLWithPath: libraryPath, isDirectory: true)
            .appending(path: ".lumina").path
    }

    var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents/\(Self.launchAgentLabel).plist")
    }

    var serverLogURL: URL {
        if launchAgentEnabled {
            return URL.homeDirectory.appending(path: "Library/Logs/Lumina/launchd.log")
        }
        return URL(fileURLWithPath: effectiveCachePath, isDirectory: true).appending(path: "server.log")
    }

    var settingsRoot: URL {
        connections.nas?.settingsRoot ?? URL(fileURLWithPath: libraryPath, isDirectory: true)
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.libraryPathDefaultsKey),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.localLibraryPath = saved
        } else if let repoRoot = Self.detectRepoRoot() {
            self.localLibraryPath = repoRoot.appending(path: "library").path
        } else {
            self.localLibraryPath = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Pictures/LuminaLibrary").path
        }
        self.localCachePath = UserDefaults.standard.string(forKey: Self.cachePathDefaultsKey) ?? ""
        self.launchAgentEnabled = FileManager.default.fileExists(atPath: launchAgentPlistURL.path)
        do { connections = try ConnectionBook.load() }
        catch { state = .failed("读取连接配置失败：\(error.localizedDescription)") }
    }

    func resolveServerBinary() -> URL? {
        let fm = FileManager.default
        if let custom = UserDefaults.standard.string(forKey: Self.binaryPathDefaultsKey),
           !custom.isEmpty,
           fm.isExecutableFile(atPath: custom) {
            return URL(fileURLWithPath: custom)
        }

        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let bundled = execDir.appending(path: "lumina-server")
            if fm.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }

        if let repoRoot = Self.detectRepoRoot() {
            for relative in ["target/release/lumina-server", "target/debug/lumina-server"] {
                let candidate = repoRoot.appending(path: relative)
                if fm.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    func readTokenFromLibrary() -> String? {
        Self.readToken(in: settingsRoot.path)
    }

    static func readToken(in libraryPath: String) -> String? {
        let url = URL(fileURLWithPath: libraryPath, isDirectory: true)
            .appending(path: ".lumina/api_token")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Check the local Lumina endpoint without disclosing its token.
    func probePort(_ port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/v1/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 1.5)
        req.httpMethod = "GET"
        do {
            let (body, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, http.url == url else { return false }
            if http.statusCode == 401 {
                return String(decoding: body, as: UTF8.self).contains("Invalid or missing Bearer token")
            }
            if http.statusCode == 200 {
                let info = try JSONDecoder().decode(LuminaClient.ServerHealth.self, from: body)
                return info.ok && info.service == "lumina-server"
            }
            return false
        } catch {
            return false
        }
    }

    /// Ensures a local `lumina-server --http` instance is running on `port`.
    /// Returns `true` if the port is reachable afterward.
    @discardableResult
    func ensureRunning(port: Int) async -> Bool {
        if let nas = connections.nas {
            do { try await Task.detached { try nas.checkMount() }.value }
            catch { state = .failed(error.localizedDescription); return false }
        }
        if await probePort(port) {
            state = (managedProcess?.isRunning == true) ? .runningManaged : .runningExternal
            return true
        }

        if launchAgentEnabled {
            // launchd may already be scanning a NAS after login or an app update.
            // Replacing that job before its socket opens restarts the entire scan.
            if let binary = resolveServerBinary(),
               let data = try? Data(contentsOf: launchAgentPlistURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               plist["ProgramArguments"] as? [String] == [binary.path] + serverArguments(port: port),
               runCommand("/bin/launchctl", ["print", "gui/\(getuid())/\(Self.launchAgentLabel)"]) == 0 {
                state = .starting
                if await waitForService(port, managed: false) { return true }
                guard !Task.isCancelled, launchAgentEnabled, state != .stopped else { return false }
            }
            switch await setLaunchAgentEnabled(true, port: port) {
            case .success: return true
            case .failure(let error):
                // A LaunchAgent can hang while opening an external cache volume
                // even though the same binary works as an app-managed child.
                // Remove the failed launchd instance for this session and fall
                // through to the direct process path so the app remains usable.
                try? bootoutLaunchAgent()
                launchAgentEnabled = false
                state = .starting
                _ = error
            }
        }
        guard let binary = resolveServerBinary() else {
            state = .failed("未找到 lumina-server，请先运行 make rust-release")
            return false
        }

        state = .starting
        let cacheDir = URL(fileURLWithPath: effectiveCachePath, isDirectory: true)
        let metaDir = settingsRoot.appending(path: ".lumina", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let logPath = serverLogURL.path
            if !FileManager.default.fileExists(atPath: logPath) {
                FileManager.default.createFile(atPath: logPath, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: serverLogURL)
            try handle.seekToEnd()

            let process = Process()
            process.executableURL = binary
            process.arguments = serverArguments(port: port)
            process.currentDirectoryURL = settingsRoot
            process.standardOutput = handle
            process.standardError = handle
            process.terminationHandler = { [weak self] proc in
                Task { @MainActor [weak self] in
                    guard let self, self.managedProcess === proc else { return }
                    self.managedProcess = nil
                    self.closeLogHandle()
                    if proc.terminationStatus == 0 || proc.terminationReason == .uncaughtSignal {
                        if self.state == .runningManaged || self.state == .starting {
                            self.state = .stopped
                        }
                    } else {
                        self.state = .failed("退出码 \(proc.terminationStatus)")
                    }
                }
            }

            try process.run()
            self.managedProcess = process
            self.logHandle = handle
        } catch {
            state = .failed(error.localizedDescription)
            return false
        }

        return await waitForService(port, managed: true)
    }

    private func waitForService(_ port: Int, managed: Bool) async -> Bool {
        let attempts = connections.nas == nil ? 100 : 1200
        for _ in 0..<attempts {
            if managed && managedProcess?.isRunning != true {
                state = .failed("服务启动后提前退出，请查看 server.log")
                return false
            }
            if await probePort(port) {
                state = managed ? .runningManaged : .runningExternal
                return true
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        state = .failed("等待端口 \(port) 响应超时")
        return false
    }

    func stopManagedProcess() {
        guard let process = managedProcess else {
            if state == .runningManaged {
                state = .stopped
            }
            return
        }
        managedProcess = nil
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(1.5)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
        closeLogHandle()
        state = .stopped
    }

    func stopAll(port: Int) async {
        stopManagedProcess()
        if launchAgentEnabled {
            do { try bootoutLaunchAgent() }
            catch {
                state = .failed(error.localizedDescription)
                return
            }
        }
        state = await probePort(port) ? .runningExternal : .stopped
    }

    func restart(port: Int) async -> Bool {
        if launchAgentEnabled {
            let domain = "gui/\(getuid())/\(Self.launchAgentLabel)"
            if runCommand("/bin/launchctl", ["kickstart", "-k", domain]) != 0 {
                return await ensureRunning(port: port)
            }
            return await waitForService(port, managed: false)
        }
        stopManagedProcess()
        try? await Task.sleep(for: .milliseconds(300))
        return await ensureRunning(port: port)
    }

    func setLaunchAgentEnabled(_ enabled: Bool, port: Int) async -> Result<Void, Error> {
        let fm = FileManager.default
        if !enabled {
            do {
                try bootoutLaunchAgent()
                if fm.fileExists(atPath: launchAgentPlistURL.path) {
                    try fm.removeItem(at: launchAgentPlistURL)
                }
                launchAgentEnabled = false
                if !(await probePort(port)) {
                    state = .stopped
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        }

        guard let binary = resolveServerBinary() else {
            return .failure(NSError(
                domain: "LuminaServer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未找到 lumina-server 可执行文件，请先运行 make rust-release"]
            ))
        }

        do {
            // Free the port if this app spawned a direct child before handing control to launchd.
            if managedProcess != nil {
                stopManagedProcess()
                try? await Task.sleep(for: .milliseconds(350))
            }

            if let nas = connections.nas { try await Task.detached { try nas.checkMount() }.value }
            let log = URL.homeDirectory.appending(path: "Library/Logs/Lumina/launchd.log")
            try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            let metaDir = settingsRoot.appending(path: ".lumina", directoryHint: .isDirectory)
            let cacheDir = URL(fileURLWithPath: effectiveCachePath, isDirectory: true)
            try fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: launchAgentPlistURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let plist: [String: Any] = [
                "Label": Self.launchAgentLabel,
                "ProgramArguments": [binary.path] + serverArguments(port: port),
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false],
                "WorkingDirectory": settingsRoot.path,
                "StandardOutPath": log.path,
                "StandardErrorPath": log.path
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: launchAgentPlistURL, options: .atomic)

            // Replace any previously loaded definition cleanly.
            try bootoutLaunchAgent()
            let domain = "gui/\(getuid())"
            let args = ["bootstrap", domain, launchAgentPlistURL.path]
            var status = runCommand("/bin/launchctl", args)
            // bootout may return while launchd is still retiring the old job.
            for _ in 0..<8 {
                if status == 0 { break }
                try await Task.sleep(for: .milliseconds(300))
                status = runCommand("/bin/launchctl", args)
            }
            guard status == 0 else {
                throw NSError(
                    domain: "LuminaServer",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap 失败（退出码 \(status)）"]
                )
            }
            launchAgentEnabled = true
            guard await waitForService(port, managed: false) else {
                throw NSError(domain: "LuminaServer", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: state.statusText])
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func openLibraryInFinder() {
        let url = URL(fileURLWithPath: libraryPath, isDirectory: true)
        if connections.nas == nil { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        NSWorkspace.shared.open(url)
    }

    func openCacheInFinder() {
        let url = URL(fileURLWithPath: effectiveCachePath, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func serverArguments(port: Int) -> [String] {
        var args = ["--http", "--port", String(port), "--library", libraryPath]
        if let nas = connections.nas { args += ["--nas-settings-root", nas.settingsRoot.path] }
        let trimmedCache = cachePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCache.isEmpty {
            args.append(contentsOf: ["--cache-dir", trimmedCache])
        }
        return args
    }

    func openServerLog() {
        if FileManager.default.fileExists(atPath: serverLogURL.path) {
            NSWorkspace.shared.open(serverLogURL)
        }
    }

    private func bootoutLaunchAgent() throws {
        let target = "gui/\(getuid())/\(Self.launchAgentLabel)"
        let code = runCommand("/bin/launchctl", ["bootout", target])
        if code != 0 && runCommand("/bin/launchctl", ["print", target]) == 0 {
            throw NSError(domain: "LuminaServer", code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "停止后台服务失败（退出码 \(code)）"])
        }
    }

    private func runCommand(_ launchPath: String, _ args: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        } catch {
            return -1
        }
    }

    private func closeLogHandle() {
        try? logHandle?.close()
        logHandle = nil
    }

    /// Walks upward from the executable (and cwd) looking for a Lumina workspace containing `Cargo.toml` + `crates/lumina-server`.
    private static func detectRepoRoot() -> URL? {
        let fm = FileManager.default
        var seeds: [URL] = []
        if let execURL = Bundle.main.executableURL {
            seeds.append(execURL.deletingLastPathComponent())
        }
        seeds.append(URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true))

        for seed in seeds {
            var dir = seed.standardizedFileURL
            for _ in 0..<8 {
                let marker = dir.appending(path: "crates/lumina-server/Cargo.toml")
                if fm.fileExists(atPath: marker.path) {
                    return dir
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }
}

extension ServerManager {
    nonisolated static func sameDirectory(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let left = URL(fileURLWithPath: lhs, isDirectory: true)
        let right = URL(fileURLWithPath: rhs, isDirectory: true)
        return left.standardizedFileURL.path == right.standardizedFileURL.path ||
            left.resolvingSymlinksInPath().path == right.resolvingSymlinksInPath().path
    }

    // Ask the kernel for a loopback port. A nil result means the requested port
    // cannot be bound. Do not send a credential while identifying the listener.
    nonisolated static func availablePort(_ requested: Int) -> Int? {
        guard let port = UInt16(exactly: requested) else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // Match the HTTP listener when a just-closed socket is still in TIME_WAIT.
        // A live listener on this port must continue to block the probe.
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        return ok ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }

    func selectedPort(preferred: Int, automatic: Bool) async throws -> Int {
        guard (1...65535).contains(preferred) else { throw ConnectionFailure("请使用 1 到 65535 之间的端口。") }
        for attempt in 0..<3 {
            if let port = Self.availablePort(preferred) { return port }
            if await probePort(preferred) { return preferred }
            // A retiring listener may close between bind and the health request.
            if attempt < 2 { try await Task.sleep(for: .milliseconds(150)) }
        }
        if automatic, let spare = Self.availablePort(0) { return spare }
        throw ConnectionFailure("端口已被其他程序占用，请选择自动分配或换一个端口。")
    }
}
