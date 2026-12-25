import Foundation
import Darwin

struct ConnectionFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum LibraryMode: String, Codable, CaseIterable {
    case local = "本机", nas = "NAS · SMB", remote = "远程服务"
}

struct LibraryConnection: Codable, Identifiable, Equatable {
    var id = UUID()
    var mode: LibraryMode = .local
    var name = ""
    var address = ""
    var directory = ""
    var token = ""

    var title: String {
        if !name.isEmpty { return name }
        return mode == .nas ? URL(fileURLWithPath: directory).lastPathComponent : address
    }

    var settingsRoot: URL {
        URL.applicationSupportDirectory.appending(path: "Lumina/NetworkLibraries/\(id.uuidString)")
    }

    var cache: String {
        URL.cachesDirectory.appending(path: "Lumina/NetworkLibraries/\(id.uuidString)").path
    }

    static func endpoint(_ text: String, smb: Bool = false) throws -> URL {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = (smb ? "smb://" : "https://") + raw }
        guard !raw.contains("\\"), var parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), (smb ? ["smb"] : ["https", "http"]).contains(scheme),
              let host = parts.host, !host.isEmpty, !host.contains(where: \.isWhitespace),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 1) else {
            throw ConnectionFailure(smb ? "请填写 smb://主机/共享名，账号和密码由系统管理" : "请填写 HTTP 或 HTTPS 服务地址，可带端口和代理路径")
        }
        parts.scheme = scheme
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if !smb && path.hasSuffix("/api/v1") { path.removeLast("/api/v1".count) }
        parts.percentEncodedPath = path
        guard let url = parts.url else { throw ConnectionFailure("地址无效") }
        return url
    }

    func remoteClient() throws -> LuminaClient {
        let url = try Self.endpoint(address)
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(where: \.isNewline) else { throw ConnectionFailure("请填写远程素材库的 API Token") }
        return LuminaClient(baseURL: url, token: key)
    }

    static func shareAddress(for directory: URL) -> String? {
        guard let values = try? directory.resourceValues(forKeys: [.volumeURLForRemountingKey]),
              let url = values.volumeURLForRemounting,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "smb" else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    static func isSMB(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return withUnsafeBytes(of: &info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "smbfs"
    }

    func checkMount() throws {
        guard !directory.isEmpty, directory.hasPrefix("/") else { throw ConnectionFailure("请先选择已挂载的 NAS 文件夹") }
        guard Self.isSMB(directory) else { throw ConnectionFailure("目录不在已挂载的 SMB 共享上，请先在 Finder 连接 NAS，再选择共享文件夹") }
        if !address.isEmpty, let mounted = Self.shareAddress(for: URL(fileURLWithPath: directory)) {
            let expected = try Self.endpoint(address, smb: true)
            let actual = try Self.endpoint(mounted, smb: true)
            guard expected.host()?.lowercased() == actual.host()?.lowercased(),
                  normalizedSMBPath(expected) == normalizedSMBPath(actual)
            else { throw ConnectionFailure("挂载的共享与保存的地址不一致，请重新选择 NAS 目录") }
        }
    }

    func verifyShare() async throws {
        try await Task.detached(priority: .userInitiated) {
            try checkMount()
            try Self.probeDirectory(URL(fileURLWithPath: directory, isDirectory: true))
        }.value
    }

    static func probeDirectory(_ root: URL) throws {
        let fm = FileManager.default
        let temp = root.appending(path: ".lumina-check-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        let file = temp.appending(path: "test")
        let renamed = temp.appending(path: "renamed")
        defer {
            try? fm.removeItem(at: renamed)
            try? fm.removeItem(at: file)
            try? fm.removeItem(at: temp)
        }
        let bytes = Data(UUID().uuidString.utf8)
        try bytes.write(to: file, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file)
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            try? handle.close()
            throw ConnectionFailure("共享目录不支持素材库需要的文件锁")
        }
        try handle.close()
        try fm.moveItem(at: file, to: renamed)
        guard try Data(contentsOf: renamed) == bytes else { throw ConnectionFailure("NAS 写入后读取的数据不一致") }
        try fm.removeItem(at: renamed)
        try fm.removeItem(at: temp)
        for entry in ["assets", ".lumina"] {
            let path = root.appending(path: entry).path
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDirectory),
               !isDirectory.boolValue || !fm.isReadableFile(atPath: path) || !fm.isWritableFile(atPath: path) {
                throw ConnectionFailure("素材库中的 \(entry) 目录不可读写")
            }
        }
    }

    private func normalizedSMBPath(_ url: URL) -> String {
        url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }
}

// No SMB login credentials are stored here. Finder handles authentication.
struct ConnectionBook: Codable {
    var entries: [LibraryConnection] = []
    var hostedID: UUID?
    var remoteID: UUID?
    var nas: LibraryConnection? { entries.first { $0.id == hostedID && $0.mode == .nas } }
    var remote: LibraryConnection? { entries.first { $0.id == remoteID && $0.mode == .remote } }
    static let file = URL.applicationSupportDirectory.appending(path: "Lumina/connections.json")

    static func load(from url: URL = file) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func save(to url: URL = file) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appending(path: UUID().uuidString)
        let data = try JSONEncoder().encode(self)
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw ConnectionFailure("无法保存连接")
        }
        if rename(temp.path, url.path) != 0 {
            try? fm.removeItem(at: temp)
            throw ConnectionFailure("无法更新连接文件")
        }
    }

    mutating func put(_ entry: LibraryConnection) {
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
    }
}
