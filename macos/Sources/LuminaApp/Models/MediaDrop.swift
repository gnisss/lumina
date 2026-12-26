import AppKit
import UniformTypeIdentifiers

enum ImportSource: Sendable {
    case file(URL, preserve: Bool)
    case link(URL)
    case share(String, autoTag: Bool)
    case bytes(Data, String)
}

struct MediaDrop: @unchecked Sendable {
    static let acceptedTypes: [UTType] = [.fileURL, .url, .image, .movie, .data, .plainText, .utf8PlainText]
    let provider: NSItemProvider

    // NSString also advertises public.url for our internal selection string.
    var mayBeSelection: Bool {
        let media: [UTType] = [.fileURL, .image, .movie]
        return provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            && !media.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
    }

    func selectionIDs(prefix: String) async -> [String]? {
        let text: String? = await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                continuation.resume(returning: Self.stringFromDropItem(item))
            }
        }
        guard let text, text.hasPrefix(prefix) else { return nil }
        return text.dropFirst(prefix.count).split(separator: ",").map(String.init)
    }

    func resolve() async throws -> ImportSource {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        if let url = await address(.fileURL), url.isFileURL { return .file(url, preserve: true) }
        let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A URL, plain text and a property list all conform to public.data.
        // Only consume bytes if they actually describe a supported media file.
        let media = types.filter { $0.conforms(to: .image) || $0.conforms(to: .movie) }
        for type in media {
            if let data = await bytes(type), let ext = Self.detectedDropExtension(data) {
                var name = suggested
                if name == nil || name?.isEmpty == true || Self.isGenericDropName(name ?? "") {
                    name = await address(.url)?.lastPathComponent
                }
                return .bytes(data, Self.dropFilename(extensionName: ext, suggestedName: name))
            }
        }
        for type in [UTType.url, .utf8PlainText, .plainText] {
            if let url = await address(type), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return .link(url)
            }
        }
        if media.isEmpty, let data = await bytes(.data), let ext = Self.detectedDropExtension(data) {
            return .bytes(data, Self.dropFilename(extensionName: ext, suggestedName: suggested))
        }
        throw ConnectionFailure("无法读取拖入内容，请拖入原文件或图片直链")
    }

    private func address(_ type: UTType) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let url: URL?
                if type.conforms(to: .plainText), let raw = Self.stringFromDropItem(item) {
                    url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                } else { url = Self.urlFromDropItem(item) }
                continuation.resume(returning: url)
            }
        }
    }

    private func bytes(_ type: UTType) async -> Data? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private nonisolated static func urlFromDropItem(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let nsURL = item as? NSURL { return nsURL as URL }
        if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
        if let raw = item as? String {
            if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
            return URL(string: raw)
        }
        if let raw = item as? NSString {
            let value = raw as String
            if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
            return URL(string: value)
        }
        return nil
    }

    private nonisolated static func stringFromDropItem(_ item: NSSecureCoding?) -> String? {
        if let value = item as? String { return value }
        if let value = item as? NSString { return value as String }
        if let data = item as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }

    private nonisolated static func isGenericDropName(_ name: String) -> Bool {
        let base = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent.lowercased()
        return base == "dropped-image" || base == "dropped-video" || base == "image" || base == "video"
    }

    private nonisolated static func dropFilename(extensionName: String, suggestedName: String?) -> String {
        if let suggestedName {
            let name = URL(fileURLWithPath: suggestedName).deletingPathExtension().lastPathComponent
            if !name.isEmpty { return "\(name).\(extensionName)" }
        }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        return "import-\(suffix).\(extensionName)"
    }

    private nonisolated static func detectedDropExtension(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        if bytes.count >= 12, bytes[4...7] == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(bytes: bytes[8...11], encoding: .ascii)?.lowercased() ?? ""
            if brand.contains("avif") { return "avif" }
            if brand.contains("heic") || brand.contains("heix") || brand.contains("mif1") { return "heic" }
            if brand.contains("qt") { return "mov" }
            return "mp4"
        }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0]) || bytes.starts(with: [0x4D, 0x4D, 0, 0x2A]) { return "tiff" }
        if bytes.starts(with: [0x42, 0x4D]) { return "bmp" }
        if bytes.starts(with: [0x38, 0x42, 0x50, 0x53]) { return "psd" }
        if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "webm" }
        return nil
    }
}

extension AssetStore {
    func receiveDrops(_ providers: [NSItemProvider], folder: String?, allowMove: Bool = false) -> Bool {
        guard !providers.isEmpty else { return false }
        let drops = providers.map { MediaDrop(provider: $0) }
        // A whole Lumina selection travels as one string. Forward every item
        // in an external batch, including mixed file and text URL drags.
        guard let drop = drops.first, drops.count == 1, drop.mayBeSelection else {
            importDrops(drops, folder: folder)
            return true
        }
        let prefix = dragPrefix
        Task {
            let ids = await drop.selectionIDs(prefix: prefix)
            guard prefix == dragPrefix else { return }
            if let ids {
                guard allowMove, let folder, allFolders.contains(folder) else { return }
                moveAssets(ids, toFolder: folder)
            } else {
                importDrops(drops, folder: folder)
            }
        }
        return true
    }
}
