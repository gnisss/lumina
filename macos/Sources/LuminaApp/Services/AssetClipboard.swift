import AppKit
import UniformTypeIdentifiers

enum AssetLink {
    static let prefix = "lumina://asset/"

    static func id(_ url: URL) -> String? {
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let id = raw.dropFirst(prefix.count)
        guard id.utf8.count == 26, id.first.map({ "01234567".contains($0) }) == true,
              id.allSatisfy({ "0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains($0) }) else { return nil }
        return String(id)
    }

    static func text(_ ids: [String]) -> String? {
        guard !ids.isEmpty, ids.allSatisfy({ key in
            URL(string: prefix + key).flatMap(id) == key
        }) else { return nil }
        return ids.map { prefix + $0 }.joined(separator: "\n")
    }
}

/// File URLs let Finder and other document apps copy the originals. A single
/// image also supplies its original encoding for image-only paste targets.
struct AssetClipboard: Sendable {
    let files: [URL]
    let image: Data?
    let imageType: String?
    let staging: URL?

    nonisolated static func prepare(_ assets: [InspirationAsset], client: LuminaClient?) async throws -> Self {
        let fm = FileManager.default
        var stage: URL?
        var files: [URL] = []
        do {
            for asset in assets {
                try Task.checkCancellation()
                if let file = asset.localURL,
                   asset.externalPath == nil || asset.externalOwner == LuminaClient.deviceID || client == nil,
                   (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                   fm.isReadableFile(atPath: file.path) {
                    files.append(file)
                    continue
                }
                guard let client else { throw ConnectionFailure("无法读取「\(asset.filename)」的原件，请检查素材库连接。") }
                if stage == nil {
                    let parent = URL.cachesDirectory.appending(path: "Lumina/Pasteboard", directoryHint: .isDirectory)
                    let old = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.creationDateKey])) ?? []
                    for item in old where UUID(uuidString: item.lastPathComponent) != nil {
                        if let created = try? item.resourceValues(forKeys: [.creationDateKey]).creationDate,
                           created.timeIntervalSinceNow < -86400 { try? fm.removeItem(at: item) }
                    }
                    stage = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                }
                guard let stage, !asset.filename.isEmpty, ![".", ".."].contains(asset.filename),
                      !asset.filename.contains("/") else { throw ConnectionFailure("素材文件名无效。") }
                let directory = stage.appending(path: String(files.count), directoryHint: .isDirectory)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let file = directory.appending(path: asset.filename, directoryHint: .notDirectory)
                files.append(try await client.downloadMedia(assetID: asset.id, original: true, to: file))
            }
            var data: Data?
            var type: String?
            if files.count == 1, let file = files.first, let format = UTType(filenameExtension: file.pathExtension),
               format.conforms(to: .image), let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size <= 32 * 1024 * 1024 {
                data = try? Data(contentsOf: file, options: .mappedIfSafe)
                type = format.identifier
            }
            return Self(files: files, image: data, imageType: type, staging: stage)
        } catch {
            if let stage { try? fm.removeItem(at: stage) }
            throw error
        }
    }

    @MainActor func write(to board: NSPasteboard) -> Bool {
        guard !files.isEmpty else { return false }
        if let image, let imageType, let file = files.first, files.count == 1 {
            let item = NSPasteboardItem()
            guard item.setString(file.absoluteString, forType: .fileURL),
                  item.setData(image, forType: .init(imageType)) else { return false }
            board.clearContents()
            return board.writeObjects([item])
        }
        board.clearContents()
        return board.writeObjects(files as [NSURL])
    }
}
