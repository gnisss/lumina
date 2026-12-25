import AppKit
import Observation

@MainActor @Observable
final class AppUpdater {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
    var automatic = !UserDefaults.standard.bool(forKey: "updates.disabled") {
        didSet {
            UserDefaults.standard.set(!automatic, forKey: "updates.disabled")
            if automatic { check() }
        }
    }
    private(set) var hasLegacyToken = UserDefaults.standard.bool(forKey: "updates.useKeychain")
    private(set) var available: GitHubRelease.Update?
    private(set) var message = "尚未检查更新"
    private(set) var failed = false
    private(set) var checking = false
    private(set) var installing = false
    private(set) var progress: Double?
    private(set) var checkedAt: Date?
    var dismissed: String?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var download: Task<Void, Never>?
    var busy: Bool { checking || installing }
    var showBanner: Bool { installing || (available != nil && dismissed != available?.version) }

    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                if self?.automatic == true { self?.check() }
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
            }
        }
    }

    func removeLegacyToken() {
        guard !busy, hasLegacyToken else { return }
        do {
            try LegacyUpdateCredential.remove()
            hasLegacyToken = false
            UserDefaults.standard.removeObject(forKey: "updates.useKeychain")
        } catch { report(error) }
    }

    func check() {
        guard !busy else { return }
        checking = true
        failed = false
        message = "正在检查更新…"
        let source = GitHubSource()
        Task {
            defer { checking = false }
            do {
                let release = try await source.latest()
                available = try release.update(from: version)
                checkedAt = Date()
                message = available.map { "可更新至 \($0.version)" } ?? "已是最新版本"
            } catch {
                available = nil
                report(error)
            }
        }
    }

    private func report(_ error: Error) {
        failed = true
        message = error.localizedDescription
    }

    func cancel() { download?.cancel() }

    func install(store: AssetStore) {
        guard let update = available, !busy else { return }
        let app = Bundle.main.bundleURL
        let source = GitHubSource()
        installing = true
        dismissed = nil
        failed = false
        message = "正在准备下载…"
        download = Task { [self] in
            var staging: URL?
            defer {
                download = nil
                installing = false
                progress = nil
                if let staging { try? FileManager.default.removeItem(at: staging) }
            }
            do {
                try await store.requireIdleForUpdate()
                let folder = try await UpdateInstaller.prepare(update, source: source, app: app) { [weak self] label, fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.installing else { return }
                        self.message = label
                        self.progress = fraction
                    }
                }
                staging = folder
                try Task.checkCancellation()
                try await store.requireIdleForUpdate()
                try Task.checkCancellation()
                guard !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else {
                    throw UpdateError("请先关闭对话框，再点击「更新并重启」。")
                }
                message = "正在重启 Lumina…"
                let helper = Process()
                helper.executableURL = app.appending(path: "Contents/MacOS/LuminaUpdater")
                helper.arguments = [String(getpid()), String(folder.lastPathComponent.dropFirst(".lumina-update-".count))]
                try helper.run()
                staging = nil
                NSApp.terminate(nil)
            } catch {
                if Task.isCancelled { message = "已取消更新" }
                else { report(error) }
            }
        }
    }
}
