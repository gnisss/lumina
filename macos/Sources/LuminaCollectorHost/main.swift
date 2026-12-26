import Foundation
import CollectorBridge

// A single request per invocation, framed as specified by Chromium native messaging.
func readExactly(_ count: Int) throws -> Data {
    var data = Data()
    while data.count < count {
        guard let chunk = try FileHandle.standardInput.read(upToCount: count - data.count), !chunk.isEmpty
        else { throw CocoaError(.fileReadCorruptFile) }
        data.append(chunk)
    }
    return data
}
func current() throws -> [String:String] {
    guard CommandLine.arguments.count >= 2 else { throw CocoaError(.fileReadNoPermission) }
    let length = try readExactly(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard (1...512).contains(length) else { throw CocoaError(.fileReadTooLarge) }
    let request = try readExactly(Int(length))
    let target = try JSONDecoder().decode(CollectorBridge.self, from: Data(contentsOf: CollectorBridge.file))
    return try target.response(origin: CommandLine.arguments[1], request: request)
}
let reply = (try? current()) ?? ["error":"unavailable"]
let bytes = try JSONEncoder().encode(reply)
var size = UInt32(bytes.count)
FileHandle.standardOutput.write(Data(bytes: &size, count: 4) + bytes)
