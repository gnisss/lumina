import CryptoKit
import Foundation

/// Only opaque asset IDs live on disk. Local, NAS and remote roots have distinct keys.
struct AgentRetries {
    static func key(_ root: String) -> String {
        SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    let file: URL

    init(root: String, directory: URL = URL.applicationSupportDirectory.appending(path: "Lumina/AgentRetries")) {
        file = directory.appending(path: Self.key(root) + ".json")
    }

    func load() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
    }

    func save(_ ids: Set<String>) throws {
        let fm = FileManager.default
        if ids.isEmpty {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        let dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        let data = try JSONEncoder().encode(ids.sorted())
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temp.path, file.path) == 0 else { throw ConnectionFailure("无法保存待重试清单") }
    }
}

struct AgentBatch {
    struct Item: Sendable {
        let id: String
        let filename: String
        let video: Bool
        var retries = 0
    }

    struct Limit: Decodable {
        let retry_after_secs: Int?
        let requests_per_minute: Int?
        let message: String

        static func from(_ error: Error) -> Self? {
            guard case LuminaClient.ClientError.badStatus(let code, let text) = error else { return nil }
            if code == 429, let limit = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) {
                return limit
            }
            // Older remote servers wrap model 429s as a 422 or 503.
            guard code == 429 || ([422, 503].contains(code) && text.contains("HTTP 429")) else { return nil }
            let hard = ["insufficient_quota", "perday", "daily quota", "billing_hard_limit_reached"]
                .contains { text.localizedCaseInsensitiveContains($0) }
            return Self(retry_after_secs: hard ? nil : 60, requests_per_minute: nil,
                        message: hard ? "模型可用额度已用尽" : "模型请求过于频繁")
        }
    }

    private(set) var waiting: [Item]
    private(set) var pausedReason: String?
    private(set) var resumeAt = ContinuousClock.now
    private var spacing: Duration = .zero
    private var nextStart = ContinuousClock.now
    var concurrency: Int { spacing == .zero ? 2 : 1 }
    var earliestStart: ContinuousClock.Instant { max(resumeAt, nextStart) }

    init(_ items: [Item]) { waiting = items.reversed() }

    mutating func take(at now: ContinuousClock.Instant) -> Item? {
        guard pausedReason == nil, now >= earliestStart, let item = waiting.popLast() else { return nil }
        nextStart = now + spacing
        return item
    }

    /// A throttle applies to the whole model, not just the item that hit it.
    /// Drain requests already sent. Never replay a whole video automatically.
    mutating func throttled(_ item: Item, by limit: Limit, at now: ContinuousClock.Instant) {
        var retry = item
        retry.retries += 1
        waiting.append(retry)
        guard pausedReason == nil else { return }
        guard let delay = limit.retry_after_secs, (1...180).contains(delay),
              retry.retries <= 2, !item.video else {
            pausedReason = limit.message
            return
        }
        resumeAt = max(resumeAt, now + .seconds(delay + 1))
        let rpm = max(1, limit.requests_per_minute ?? 10)
        spacing = max(spacing, .milliseconds(max(250, 60_000 / rpm + 100)))
    }

    static func retryTransport(_ error: Error) -> Bool {
        if case LuminaClient.ClientError.badStatus(let code, let detail) = error {
            // 503 here means the service already exhausted model retries.
            return [0, 408, 425, 502, 504].contains(code)
                || (code == 422 && detail.lowercased().contains("tls handshake eof"))
        }
        guard let e = error as? URLError else { return false }
        return [.cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(e.code)
    }
}
