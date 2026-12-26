import CollectorBridge
import Foundation
import Observation

@MainActor @Observable
final class CollectorPairing {
    private(set) var ready = false
    private(set) var error: String?
    private var origins: [String] = []
    private static let sourceKey = "collector.pairedFolder"

    /// The source checkout may be used as an unpacked extension. Verify its contents,
    /// but never let automatic updates overwrite the checkout.
    func allowReadOnlyFolder(_ url: URL) throws {
        guard let bundled = CollectorPackage.bundled,
              try CollectorPackage(url).digest == CollectorPackage(bundled).digest else {
            throw ConnectionFailure("此文件夹与内置版本不一致，请先更新采集器。")
        }
        UserDefaults.standard.set(url.path, forKey: Self.sourceKey)
    }

    private var registration = UUID()

    func register(folder: URL?) async {
        let generation = UUID()
        registration = generation
        ready = false
        origins = []
        error = nil
        let fm = FileManager.default
        let app = Bundle.main.bundleURL
        let host = app.appending(path: "Contents/MacOS/LuminaCollectorHost")
        guard app.pathExtension == "app", fm.isExecutableFile(atPath: host.path),
              let bundled = CollectorPackage.bundled else { return }
        do {
            let source = UserDefaults.standard.string(forKey: Self.sourceKey).map { URL(fileURLWithPath: $0) }
            let approved = try await Task.detached(priority: .utility) {
                let expected = try CollectorPackage(bundled).digest
                return [folder, source].compactMap { $0 }.filter { (try? CollectorPackage($0).digest) == expected }
            }.value
            guard generation == registration else { return }
            origins = Set(approved.map(CollectorBridge.origin)).sorted()
            guard !origins.isEmpty else {
                try? fm.removeItem(at: CollectorBridge.file)
                if folder != nil || source != nil { error = "采集器文件与内置版本不一致，请先同步。" }
                return
            }
            let manifest: [String:Any] = ["name":CollectorBridge.name, "type":"stdio",
                "path":host.path, "description":"Lumina Collector", "allowed_origins":origins]
            let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            let roots = ["Google/Chrome", "Dia/User Data", "Arc/User Data", "Chromium", "Microsoft Edge",
                         "BraveSoftware/Brave-Browser", "Vivaldi", "Google/Chrome for Testing"]
            var written = false
            for root in roots {
                let folder = URL.applicationSupportDirectory.appending(path: root)
                guard fm.fileExists(atPath: folder.path) else { continue }
                let manifest = folder.appending(path: "NativeMessagingHosts/" + CollectorBridge.name + ".json")
                do {
                    try CollectorBridge.persist(bytes, at: manifest)
                    written = true
                } catch { continue }
            }
            if !written { throw ConnectionFailure("未找到可配对的浏览器，请先打开浏览器再试。") }
        } catch {
            guard generation == registration else { return }
            try? fm.removeItem(at: CollectorBridge.file)
            origins = []
            self.error = error.localizedDescription
        }
    }

    func suspend() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        ready = false
        try? FileManager.default.removeItem(at: CollectorBridge.file)
    }

    func publish(client: LuminaClient, root: String, connection: LibraryConnection?, settings: URL) {
        guard !origins.isEmpty else { return }
        let mode = connection?.mode ?? .local
        let target = CollectorBridge(origins: origins, baseUrl: client.baseURL.absoluteString, root: root,
            mode: mode.rawValue, label: connection?.title ?? URL(fileURLWithPath: root).lastPathComponent,
            connection: connection?.id, credentialPath: mode == .remote ? nil : settings.path)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try CollectorBridge.persist(try encoder.encode(target), at: CollectorBridge.file)
            ready = true
            error = nil
        } catch {
            suspend()
            self.error = "采集器暂时无法跟随素材库，请重新配对。"
        }
    }
}
