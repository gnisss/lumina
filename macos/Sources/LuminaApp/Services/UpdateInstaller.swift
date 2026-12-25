import Foundation

enum UpdateInstaller {
    static func prepare(_ update: GitHubRelease.Update, source: GitHubSource, app: URL,
                        report: @escaping @Sendable (String, Double?) -> Void) async throws -> URL {
        let fm = FileManager.default
        let parent = app.deletingLastPathComponent()
        guard app.pathExtension == "app", fm.isWritableFile(atPath: parent.path),
              fm.isWritableFile(atPath: app.path) else {
            throw UpdateError("请将 Lumina 移至可写的「应用程序」目录后再更新。")
        }
        let temp = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let dmg = temp.appending(path: update.image.name)
        let signature = temp.appending(path: "image.sig")
        try await source.fetch(update.signature, version: update.version, to: signature)
        try await source.fetch(update.image, version: update.version, to: dmg) { value in report("正在下载更新", value) }
        try Task.checkCancellation()
        report("正在验证安装包和发布签名…", nil)
        let key = try String(contentsOf: app.appending(path: "Contents/Resources/UpdatePublicKey.txt"), encoding: .utf8)
        guard let publicKey = Data(base64Encoded: key.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw UpdateError("缺少有效的更新公钥。")
        }
        try GitHubRelease.verify(image: dmg, asset: update.image, signature: Data(contentsOf: signature), publicKey: publicKey)
        try Task.checkCancellation()
        report("正在准备安装…", nil)
        return try stage(dmg: dmg, version: update.version, parent: parent)
    }

    static func stage(dmg: URL, version: String, parent: URL) throws -> URL {
        let fm = FileManager.default
        let mount = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let stage = parent.appending(path: ".lumina-update-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, dmg.path])
            defer {
                do { try run("/usr/bin/hdiutil", ["detach", mount.path]) }
                catch { try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
            }
            let candidate = stage.appending(path: "Lumina.app")
            try run("/usr/bin/ditto", [mount.appending(path: "Lumina.app").path, candidate.path])
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidate.path])
            let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: candidate.appending(path: "Contents/Info.plist")), format: nil) as? [String: Any]
            guard info?["CFBundleIdentifier"] as? String == "com.lumina.app",
                  info?["CFBundleShortVersionString"] as? String == version,
                  info?["CFBundleExecutable"] as? String == "LuminaApp",
                  fm.isExecutableFile(atPath: candidate.appending(path: "Contents/MacOS/lumina-server").path),
                  fm.isExecutableFile(atPath: candidate.appending(path: "Contents/MacOS/LuminaApp").path)
            else { throw UpdateError("安装包与目标版本不匹配，已保留当前版本。") }
            if let minimum = info?["LSMinimumSystemVersion"] as? String {
                let current = ProcessInfo.processInfo.operatingSystemVersion
                let os = "\(current.majorVersion).\(current.minorVersion).\(current.patchVersion)"
                guard minimum.compare(os, options: .numeric) != .orderedDescending else {
                    throw UpdateError("此版本需要 macOS \(minimum) 或更高版本。")
                }
            }
            return stage
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private static func run(_ path: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError("准备安装失败（\(URL(fileURLWithPath: path).lastPathComponent)），请检查磁盘空间和安装权限。")
        }
    }
}
