import Darwin
import Foundation

/// The paired extension keeps a native messaging pipe open. Only the sibling
/// LuminaApp can submit a link to it. No HTTP endpoint or on-disk link queue.
public enum BrowserRelay {
    private static let directory = URL.cachesDirectory.appending(path: "Lumina/collector-ipc", directoryHint: .isDirectory)
    private static let invalid = CocoaError(.fileReadCorruptFile)

    public static func read(_ input: FileHandle, maxBytes: Int = 1_000_000) throws -> Data {
        func exact(_ length: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < length {
                guard let chunk = try input.read(upToCount: length - bytes.count), !chunk.isEmpty else { throw invalid }
                bytes.append(chunk)
            }
            return bytes
        }
        let size = try exact(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        guard (1...maxBytes).contains(size) else { throw invalid }
        return try exact(size)
    }

    public static func write(_ data: Data, to output: FileHandle) throws {
        guard (1...1_000_000).contains(data.count) else { throw invalid }
        var length = UInt32(data.count).littleEndian
        try output.write(contentsOf: Data(bytes: &length, count: 4) + data)
    }

    private static func withSocket(_ url: URL, listen: Bool) throws -> FileHandle {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let name = url.path.utf8CString
        guard name.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw invalid }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: name.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(length)
        let ok = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                if listen { return Darwin.bind(fd, address, length) == 0 && Darwin.listen(fd, 4) == 0 }
                return Darwin.connect(fd, address, length) == 0
            }
        }
        guard ok else { throw invalid }
        return file
    }

    private static func trusted(_ fd: Int32, peer: String) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0, pid: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: pid))
        var path = [UInt8](repeating: 0, count: 4096)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0,
              pid > 0, proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              let executable = Bundle.main.executableURL else { return false }
        let expected = executable.deletingLastPathComponent().appending(path: peer).resolvingSymlinksInPath()
        let actual = URL(filePath: String(decoding: path.prefix(while: { $0 != 0 }), as: UTF8.self))
        return expected.path == actual.resolvingSymlinksInPath().path
    }

    private static func configure(_ fd: Int32, seconds: Int) {
        var flag: Int32 = 1
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Sleep in poll while idle. Closing the extension port ends this host.
    public static func listen(origin: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try fm.attributesOfItem(atPath: directory.path)
        guard info[.type] as? FileAttributeType == .typeDirectory, info[.ownerAccountID] as? UInt32 == geteuid(),
              info[.posixPermissions] as? Int == 0o700 else { throw invalid }
        let path = directory.appending(path: "\(getpid()).sock")
        try? fm.removeItem(at: path)
        let server = try withSocket(path, listen: true)
        defer { try? fm.removeItem(at: path) }
        guard chmod(path.path, 0o600) == 0 else { throw invalid }
        while true {
            var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: server.fileDescriptor, events: Int16(POLLIN), revents: 0)]
            let n = poll(&fds, 2, -1)
            if n < 0 && errno == EINTR { continue }
            guard n > 0, fds[0].revents == 0, fds[1].revents & Int16(POLLIN) != 0 else { return }
            let fd = accept(server.fileDescriptor, nil, nil)
            guard fd >= 0 else { continue }
            let app = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? app.close() }
            configure(fd, seconds: 5)
            guard trusted(fd, peer: "LuminaApp"),
                  let current = try? JSONDecoder().decode(CollectorBridge.self, from: Data(contentsOf: CollectorBridge.file)),
                  current.origins.contains(origin),
                  let request = try? read(app) else { continue }
            try write(request, to: .standardOutput)
            let reply = try read(.standardInput)
            try? write(reply, to: app)
        }
    }

    /// nil means no browser accepted the request. After sending, never roll
    /// an unconfirmed upload over to a second browser or a second POST.
    public static func send(_ data: Data, timeout: Int) async throws -> Data? {
        try await Task.detached(priority: .userInitiated) { () -> Data? in
            let fm = FileManager.default
            let paths = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for path in paths where path.pathExtension == "sock" {
                guard let host = try? withSocket(path, listen: false) else { continue }
                defer { try? host.close() }
                configure(host.fileDescriptor, seconds: timeout)
                guard trusted(host.fileDescriptor, peer: "LuminaCollectorHost") else { continue }
                try write(data, to: host)
                return try read(host)
            }
            return nil
        }.value
    }
}
