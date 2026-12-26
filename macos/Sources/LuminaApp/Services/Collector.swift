import CryptoKit
import Foundation
import Observation

/// The browser keys unpacked extensions by their path. Keep that path stable
/// and never write inside an app bundle or a checkout.
struct CollectorPackage: Sendable {
    static let bundled = Bundle.main.resourceURL?.appending(path: "browser-extension")
    static let standard = URL.applicationSupportDirectory.appending(path: "Lumina/Lumina Collector", directoryHint: .isDirectory)
    let directory: URL
    let version: String
    let digest: String

    init(_ directory: URL) throws {
        let fm = FileManager.default
        let invalid = ConnectionFailure("请选择完整的 Lumina 采集器目录，包含 manifest.json、popup 和 src。")
        let layout = ["": ["manifest.json", "src", "popup"],
                      "popup": ["popup.css", "popup.html", "popup.js"],
                      "src": ["background.js", "content.js", "media_candidates.js", "site_adapters.js", "post_media.js", "x_media.js"]]
        var hash = SHA256()
        for (folder, files) in layout.sorted(by: { $0.key < $1.key }) {
            let url = folder.isEmpty ? directory : directory.appending(path: folder)
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isSymbolicLink != true, info.isDirectory == true else { throw invalid }
            var names = try fm.contentsOfDirectory(atPath: url.path)
            if let index = names.firstIndex(of: ".DS_Store") {
                let flags = try url.appending(path: names.remove(at: index)).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw invalid }
            }
            guard Set(names).isSubset(of: files) else {
                throw ConnectionFailure("此目录包含其他文件，已停止更新。请使用原版采集器目录。")
            }
            let required = folder == "src" ? ["background.js", "content.js"] : files
            guard Set(required).isSubset(of: names) else { throw invalid }
            for name in names.sorted() where !folder.isEmpty || name == "manifest.json" {
                let file = url.appending(path: name)
                let flags = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard flags.isSymbolicLink != true, flags.isRegularFile == true,
                      (flags.fileSize ?? 0) < 4_194_304 else { throw invalid }
                hash.update(data: Data((folder + "/" + name).utf8))
                hash.update(data: Data(SHA256.hash(data: try Data(contentsOf: file))))
            }
        }
        struct Manifest: Decodable {
            struct Background: Decodable { let service_worker: String }
            struct Action: Decodable { let default_popup: String }
            let name, version: String
            let background: Background
            let action: Action
        }
        let data = try Data(contentsOf: directory.appending(path: "manifest.json"))
        guard let info = try? JSONDecoder().decode(Manifest.self, from: data),
              info.name == "Lumina 灵感采集器", info.background.service_worker == "src/background.js",
              info.action.default_popup == "popup/popup.html"
        else { throw invalid }
        _ = try GitHubRelease.numbers(info.version)
        self.directory = directory
        version = info.version
        digest = Data(hash.finalize()).base64EncodedString()
    }

    /// A nil fingerprint is only used for an explicit installation. Preserve the
    /// original ZIP installation once. Subsequent updates require unchanged files.
    func install(at target: URL, previous: String?, create: Bool = false) throws -> Bool {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard !target.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }),
              !fm.fileExists(atPath: parent.appending(path: ".git").path),
              target.resolvingSymlinksInPath().standardizedFileURL.path == target.standardizedFileURL.path,
              target.standardizedFileURL.path != directory.standardizedFileURL.path else {
            throw ConnectionFailure("不能覆盖源码、应用包或链接目录，请选择已解压的采集器。")
        }
        if create { try fm.createDirectory(at: parent, withIntermediateDirectories: true) }
        guard try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw ConnectionFailure("请将采集器放在这台 Mac 上。")
        }
        let exists = fm.fileExists(atPath: target.path)
        var original: String?
        if exists {
            let current = try CollectorPackage(target)
            original = current.digest
            if current.digest == digest { return false }
            guard previous == nil || previous == current.digest else {
                throw ConnectionFailure("原目录已被修改，未自动覆盖。请重新选择需要更新的采集器。")
            }
            guard try GitHubRelease.numbers(current.version).lexicographicallyPrecedes(GitHubRelease.numbers(version)) else {
                throw ConnectionFailure("原目录版本相同或更高，已保留原文件。")
            }
        } else if !create || previous != nil {
            throw ConnectionFailure("原插件目录已移动，请重新选择。")
        }

        let stage = parent.appending(path: ".lumina-collector-\(UUID())", directoryHint: .isDirectory)
        try fm.copyItem(at: directory, to: stage)
        defer { try? fm.removeItem(at: stage) }
        guard try CollectorPackage(stage).digest == digest else { throw ConnectionFailure("采集器文件校验失败。") }
        if exists {
            guard try CollectorPackage(target).digest == original else {
                throw ConnectionFailure("更新期间目录发生变化，请重试。")
            }
            let backup = previous == nil ? ".lumina-original-\(UUID())" : nil
            _ = try fm.replaceItemAt(target, withItemAt: stage, backupItemName: backup,
                                     options: backup == nil ? [] : [.withoutDeletingBackupItem])
        } else {
            try fm.moveItem(at: stage, to: target)
        }
        return true
    }
}

@MainActor @Observable final class CollectorManager {
    private let key = "collector.installation"
    private(set) var busy = false
    private(set) var error: String?
    private(set) var location = UserDefaults.standard.dictionary(forKey: "collector.installation") as? [String: String]
    var folder: URL? { location?["path"].map { URL(filePath: $0, directoryHint: .isDirectory) } }

    func stopSync() {
        UserDefaults.standard.removeObject(forKey: key)
        location = nil
        error = nil
    }

    @discardableResult
    func sync(select: URL? = nil, create: Bool = false) async -> Bool {
        guard !busy, let target = select ?? folder else { return false }
        let previous = select == nil ? location?["digest"] : nil
        guard select != nil || previous != nil else { return false }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                guard let source = CollectorPackage.bundled else { throw ConnectionFailure("缺少内置采集器。") }
                let package = try CollectorPackage(source)
                let updated = try package.install(at: target, previous: previous, create: create)
                return (package, updated)
            }.value
            let saved = ["path": target.path, "digest": result.0.digest, "version": result.0.version]
            if location != saved {
                UserDefaults.standard.set(saved, forKey: key)
                location = saved
            }
            return result.1
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
