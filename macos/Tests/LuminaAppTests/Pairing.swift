import Foundation
import Testing
import CollectorBridge
@testable import LuminaApp

@Test func pairingUsesOnlyCurrentVerifiedLibrary() throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let origin = CollectorBridge.origin(support.appending(path: "collector"))
    let nas = LibraryConnection(mode: .nas, directory: "/test/share")
    let remote = LibraryConnection(mode: .remote, address: "https://example.org/lumina", token: UUID().uuidString)
    let file = support.appending(path: "connections.json")
    var book = ConnectionBook(entries: [nas, remote], hostedID: nas.id)
    try book.save(to: file)
    let key = UUID().uuidString
    try CollectorBridge.persist(Data(key.utf8), at: support.appending(path: ".lumina/api_token"))
    let target = CollectorBridge(origins: [origin], baseUrl: "http://127.0.0.1:41590", root: nas.directory,
                                 mode: nas.mode.rawValue, label: nas.title, connection: nas.id, credentialPath: support.path)
    let request = Data(#"{"action":"current"}"#.utf8)
    let encoded = try JSONEncoder().encode(target)
    #expect(!String(decoding: encoded, as: UTF8.self).contains(key))
    #expect(try target.response(origin: origin, request: request, support: support)["token"] == key)
    #expect(throws: CocoaError.self) { try target.response(origin: "chrome-extension://other/", request: request, support: support) }
    #expect(throws: CocoaError.self) { try target.response(origin: origin, request: Data("{}".utf8), support: support) }
    book.remoteID = remote.id
    try book.save(to: file)
    #expect(throws: CocoaError.self) { try target.response(origin: origin, request: request, support: support) }
    let second = CollectorBridge(origins: [origin], baseUrl: remote.address, root: nas.directory,
                                 mode: remote.mode.rawValue, label: remote.title, connection: remote.id, credentialPath: nil)
    #expect(second.libraryID != target.libraryID)
    #expect(try second.response(origin: origin, request: request, support: support)["token"] == remote.token)
    book.entries[1].address += "/changed"
    try book.save(to: file)
    #expect(throws: CocoaError.self) { try second.response(origin: origin, request: request, support: support) }
}

@Test func automaticLoopbackPortAvoidsOccupiedListener() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
        }
    }
    try #require(bound)
    try #require(listen(fd, 1) == 0)
    let occupied = Int(UInt16(bigEndian: address.sin_port))
    #expect(ServerManager.availablePort(occupied) == nil)
    let available = try #require(ServerManager.availablePort(0))
    #expect(available > 0 && available != occupied)
}


@Test func automaticPortReusesRecentlyClosedServer() throws {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    let client = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(client) }
    var reuse: Int32 = 1
    try #require(setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let connected = withUnsafeMutablePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, size) == 0 && listen(listener, 1) == 0 &&
                getsockname(listener, $0, &size) == 0 && connect(client, $0, size) == 0
        }
    }
    try #require(connected)
    let port = Int(UInt16(bigEndian: address.sin_port))
    let live = accept(listener, nil, nil)
    try #require(live >= 0)
    #expect(ServerManager.availablePort(port) == nil)
    close(live)
    close(listener)
    var byte: UInt8 = 0
    try #require(read(client, &byte, 1) == 0)
    shutdown(client, SHUT_WR)
    #expect(ServerManager.availablePort(port) == port)
}
