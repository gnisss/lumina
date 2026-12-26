import CollectorBridge
import CryptoKit
import Foundation
import WebKit

/// Prefer the paired browser for a requested work. The independent reader
/// uses an ephemeral WebKit session and the same bundled platform rules.
@MainActor
final class ShareCollector: NSObject, WKNavigationDelegate {
    private struct Target: Decodable {
        let site, id, mode, url, source: String
        let hosts: [String]
        let canVideo: Bool
        let direct: [LuminaClient.SharedClip]?
    }

    struct Result {
        var saved: [LuminaClient.ImportEnvelope] = []
        var failures: [String] = []
    }

    private struct BrowserRequest: Encodable {
        let action, url, libraryID, library: String
        let retry, autoTag: Bool
        let folder: String?
        let clip: LuminaClient.SharedClip?
    }

    private struct BrowserReply: Decodable {
        let ok: Bool
        let target: Target?
        let items: [LuminaClient.SharedClip]?
        let data: LuminaClient.ImportEnvelope?
        let uncertain, changed: Bool?
        let error: String?
        let status: Int?
    }

    private func browser(_ url: String, action: String, retry: Bool = false, clip: LuminaClient.SharedClip? = nil) async throws -> BrowserReply? {
        guard let bytes = try? Data(contentsOf: CollectorBridge.file),
              let paired = try? JSONDecoder().decode(CollectorBridge.self, from: bytes),
              paired.rootHash == library, paired.baseUrl == client.baseURL.absoluteString else { return nil }
        let request = BrowserRequest(action: action, url: url,
            libraryID: paired.libraryID, library: library, retry: retry, autoTag: autoTag, folder: folder, clip: clip)
        let response: BrowserReply
        do {
            guard let raw = try await BrowserRelay.send(JSONEncoder().encode(request), timeout: clip == nil ? 55 : 360)
                else { return nil }
            response = try JSONDecoder().decode(BrowserReply.self, from: raw)
        } catch {
            if clip == nil { return nil }
            throw ConnectionFailure("未收到浏览器入库确认，请先核对素材库")
        }
        if response.changed == true || response.status == 409 {
            throw LuminaClient.ClientError.badStatus(409, "素材库已切换，请重新采集")
        }
        if response.uncertain == true {
            throw ConnectionFailure("未收到入库确认，请先核对素材库")
        }
        guard response.ok else {
            if clip != nil, let status = response.status {
                throw LuminaClient.ClientError.badStatus(status, response.error ?? "浏览器保存失败")
            }
            return nil
        }
        return response
    }

    private let view: WKWebView
    private let rules: String
    private let readers: String
    private var hosts = [String]()
    private var rejected = false
    private var loadingError: String?
    private let client: LuminaClient
    private let folder: String?
    private let autoTag: Bool
    private let library: String

    init(client: LuminaClient, root: String, folder: String?, autoTag: Bool) throws {
        guard let src = CollectorPackage.bundled?.appending(path: "src") else {
            throw ConnectionFailure("缺少内置采集器，请重新安装 Lumina")
        }
        rules = try String(contentsOf: src.appending(path: "media_candidates.js"), encoding: .utf8)
        readers = try String(contentsOf: src.appending(path: "post_media.js"), encoding: .utf8)
        self.client = client
        self.folder = folder
        self.autoTag = autoTag
        library = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 850), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.absoluteString == "about:blank" { return .allow }
        guard action.targetFrame?.isMainFrame == true, let host = url.host?.lowercased(),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else {
            if action.targetFrame?.isMainFrame == true { rejected = true }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { loadingError = "无法打开作品，请检查网络或使用已配对的浏览器" }
    }

    // Arguments are structured-cloned. No pasted text is interpolated into code.
    private func js(_ body: String, _ args: [String: Any], page: Bool = false) async throws -> String {
        let value = try await view.callAsyncJavaScript(body, arguments: args, in: nil,
                                                      contentWorld: page ? .page : .defaultClient)
        guard let text = value as? String, text.utf8.count <= 4_000_000 else {
            throw ConnectionFailure("未能读取作品信息")
        }
        return text
    }

    private func initialTarget(_ input: String) async throws -> Target {
        // Give the paired reader the URL portion only. Do not send the
        // surrounding copied text, even when it includes personal notes.
        let text = String(input.prefix(32768))
        if let range = text.range(of: #"(?i)https?://[^\s<>"'“”‘’《》【】。，、！？；（）]+"#, options: .regularExpression),
           let response = try await browser(String(text[range]), action: "plan"),
           let target = response.target { return target }
        // A fresh, offscreen WKWebView need not have a main frame yet.
        view.loadHTMLString("<!doctype html><meta charset=utf-8>", baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while (view.url == nil || view.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        return try await plan(text)
    }

    private func plan(_ input: String) async throws -> Target {
        let data = try await js(rules + """
        \nconst media = globalThis.__LuminaMedia;
        const link = media.shareAddress(input);
        if (!link) return "";
        const target = media.shareTarget(link);
        if (target) return JSON.stringify(target);
        if (!media.isLikelyDirectMediaUrl(link)) return "";
        const candidates = media.getHighResCandidates(link.href);
        const source = new URL(link);
        source.hash = ""; source.search = "";
        return JSON.stringify({ site: media.siteTag(link.hostname), mode: "direct", hosts: [], id: "",
            url: link.href, source: source.href, canVideo: false,
            direct: [{ media_url: candidates[0], candidate_urls: candidates }] });
        """, ["input": input])
        guard let target = try? JSONDecoder().decode(Target.self, from: Data(data.utf8)) else {
            throw ConnectionFailure("请粘贴单条作品的分享链接、分享文案或图片和视频直链")
        }
        return target
    }

    private func scan(_ target: Target, address: String, metadata: Bool) async throws -> [LuminaClient.SharedClip]? {
        let raw = try await js("const globalThis = {};\n" + readers + """
        \nif (location.href !== address) return "";
        if (site === "X") return JSON.stringify({items: globalThis.__LuminaReadX(id)});
        return JSON.stringify(await globalThis.__LuminaReadPost(address, site, id, mode, metadata));
        """, ["address": address, "site": target.site, "id": target.id, "mode": target.mode,
              "metadata": metadata], page: true)
        guard !raw.isEmpty else { return nil }
        // Filter the page's response in an isolated content world.
        let data = try await js(rules + """
        \nconst media = globalThis.__LuminaMedia;
        const result = JSON.parse(raw);
        const items = media.postItems(media.shareTarget(url), result?.items);
        return items.length || result?.video ? JSON.stringify(items) : "";
        """, ["raw": raw, "url": target.url])
        if data.isEmpty { return nil }
        return try JSONDecoder().decode([LuminaClient.SharedClip].self, from: Data(data.utf8))
    }

    private func read(_ input: Target, fallback: Bool = false) async throws -> (Target, [LuminaClient.SharedClip]) {
        if let response = try await browser(input.url, action: "resolve", retry: fallback), let post = response.target,
           post.site == input.site, post.mode != "short", (input.mode == "short" || post.id == input.id),
           let items = response.items {
            if !items.isEmpty || (post.mode == "video" && !fallback) { return (post, items) }
            // A browser can expand a short link even if it cannot read the page.
            if input.mode == "short" { return try await readWeb(post, fallback: fallback) }
        }
        return try await readWeb(input, fallback: fallback)
    }

    private func readWeb(_ input: Target, fallback: Bool) async throws -> (Target, [LuminaClient.SharedClip]) {
        hosts = input.hosts
        var target = input
        var addresses = [input.url]
        if input.site == "X" {
            addresses = ["https://x.com/i/status/\(input.id)"]
            addresses.insert("https://platform.twitter.com/embed/Tweet.html?id=\(input.id)&lang=en&dnt=true", at: 0)
        }
        for address in addresses {
            guard let url = URL(string: address) else { continue }
            rejected = false
            loadingError = nil
            view.load(URLRequest(url: url, timeoutInterval: 18))
            let until = ContinuousClock.now + .seconds(15)
            var metadata = true
            while ContinuousClock.now < until && !rejected && loadingError == nil {
                try await Task.sleep(for: .milliseconds(550))
                guard let current = view.url?.absoluteString, view.estimatedProgress > 0.1 else { continue }
                let embed = url.host == "platform.twitter.com" && view.url?.host == url.host
                    && URLComponents(string: current)?.queryItems?.contains(where: { $0.name == "id" && $0.value == input.id }) == true
                if !embed {
                    guard let resolved = try? await plan(current), resolved.site == target.site,
                          resolved.mode != "short", target.mode == "short" || resolved.id == target.id else { continue }
                    if target.mode == "short" { target = resolved }
                    if target.mode == "video" && !fallback { return (target, []) }
                }
                do {
                    if let clips = try await scan(target, address: current, metadata: metadata) { return (target, clips) }
                    metadata = false
                } catch { continue }
            }
        }
        if let loadingError, !target.canVideo { throw ConnectionFailure(loadingError) }
        guard target.mode != "short" else {
            throw ConnectionFailure("短链接未能展开，请粘贴浏览器地址栏里的原帖链接")
        }
        return (target, [])
    }

    private typealias Progress = (String, Double) -> Void
    private func video(_ target: Target, progress: Progress) async throws -> LuminaClient.VideoStatus {
        progress("正在解析高清视频", 0)
        let id = try await client.startVideo(url: target.source, folder: folder, autoTag: autoTag, library: library)
        var disconnect: ContinuousClock.Instant?
        while true {
            let status: LuminaClient.VideoStatus
            do {
                status = try await client.videoStatus(id, library: library)
                disconnect = nil
            } catch {
                if case LuminaClient.ClientError.badStatus(let code, _) = error, (400...499).contains(code) { throw error }
                let since = disconnect ?? .now
                disconnect = since
                guard ContinuousClock.now - since < .seconds(120) else {
                    throw ConnectionFailure("无法读取下载进度，后台可能仍在采集，请稍后查看素材库")
                }
                progress("正在重新连接原视频任务", 0)
                try await Task.sleep(for: .seconds(2))
                continue
            }
            let value = min(1, Double(status.bytes ?? 0) / Double(max(1, status.total ?? 1)))
            switch status.stage {
            case "done", "failed": return status
            case "downloading":
                let size = ByteCountFormatter.string(fromByteCount: status.bytes ?? 0, countStyle: .file)
                progress("正在下载视频 · 已下载 \(size)", status.total == nil ? 0 : value * 0.84)
            case "merging": progress("正在合并音视频", 0.86)
            case "importing": progress("正在校验视频", 0.9)
            case "saving": progress("正在写入素材库", 0.9 + value * 0.1)
            default: progress("正在解析高清视频", 0)
            }
            try await Task.sleep(for: .milliseconds(700))
        }
    }

    func collect(_ input: String, progress: (String, Double) -> Void, stop: () -> Bool) async throws -> Result {
        defer { view.stopLoading() }
        progress("正在识别分享链接", 0)
        var target = try await initialTarget(input)
        var clips = target.direct ?? []
        if target.mode == "post" || target.mode == "short" {
            progress("正在读取作品和附件", 0)
            (target, clips) = try await read(target)
        }
        if stop() { return Result() }
        // A bare X post may include a single addressable attachment. Keep that
        // exact attachment, matching the popup, instead of resolving it again.
        if target.canVideo && (clips.isEmpty || (target.site != "X" && clips.count == 1 && clips[0].type == "video")) {
            let status: LuminaClient.VideoStatus
            do {
                status = try await video(target, progress: progress)
            } catch LuminaClient.ClientError.badStatus(let code, let reason) where [400, 404].contains(code) {
                if clips.isEmpty { (_, clips) = try await read(target, fallback: true) }
                guard !clips.isEmpty else { throw LuminaClient.ClientError.badStatus(code, reason) }
                return try await save(clips, target: target, progress: progress, stop: stop)
            }
            if let item = status.data { return Result(saved: [item]) }
            let reason = status.error ?? "未获取到可用的视频"
            if ["2 GiB", "写入", "入库", "空间"].contains(where: reason.contains) { throw ConnectionFailure(reason) }
            if stop() { return Result() }
            if clips.isEmpty && (target.mode == "video" || target.site != "X") {
                progress("正在从作品原页查找视频", 0)
                (_, clips) = try await read(target, fallback: true)
            }
            if clips.isEmpty && target.site != "X" {
                throw ConnectionFailure(reason + "。请在已配对的浏览器打开原帖后重试。")
            }
        }
        if stop() { return Result() }
        if clips.isEmpty, target.site == "X", let source = URL(string: target.source) {
            progress("正在核对 X 原帖附件", 0)
            do {
                let item = try await client.ingestRemote(mediaURL: source, sourceURL: source, pageURL: source,
                    folder: folder, site: target.site, autoTag: autoTag, library: library)
                return Result(saved: [item])
            } catch LuminaClient.ClientError.badStatus(503, let reason) where reason.contains("X 采集凭据") {
                throw ConnectionFailure("无法读取 X 附件，请在已配对的浏览器中打开原帖，并确认采集器已更新")
            }
        }
        return try await save(clips, target: target, progress: progress, stop: stop)
    }

    private func save(_ clips: [LuminaClient.SharedClip], target: Target,
                      progress: Progress, stop: () -> Bool) async throws -> Result {
        guard !clips.isEmpty, let source = URL(string: target.source) else {
            throw ConnectionFailure("原帖没有可读取的媒体，请在浏览器打开作品后用采集器重试")
        }
        var result = Result()
        for (i, clip) in clips.enumerated() {
            if stop() { break }
            progress("正在采集 \(i + 1)/\(clips.count) · \(target.site)", Double(i) / Double(clips.count))
            do {
                guard let url = URL(string: clip.media_url) else { throw ConnectionFailure("媒体地址无效") }
                if let reply = try await browser(target.url, action: "save", clip: clip) {
                    guard let item = reply.data else { throw ConnectionFailure("未收到浏览器入库确认，请先核对素材库") }
                    result.saved.append(item)
                    continue
                }
                let item = try await client.ingestRemote(mediaURL: url, sourceURL: source, pageURL: source, folder: folder,
                    candidates: clip.candidate_urls, site: target.site, autoTag: autoTag, library: library)
                result.saved.append(item)
            } catch {
                let message = error.localizedDescription
                result.failures.append("第 \(i + 1) 项 · " + (message.contains("://") ? "媒体地址失效或平台拒绝访问" : message))
                if case LuminaClient.ClientError.badStatus(let code, _) = error, [401, 409].contains(code) { break }
            }
        }
        return result
    }
}
