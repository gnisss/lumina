import Foundation
import CollectorBridge

func run() throws {
    guard CommandLine.arguments.count >= 2 else { throw CocoaError(.fileReadNoPermission) }
    let origin = CommandLine.arguments[1]
    let request = try BrowserRelay.read(.standardInput, maxBytes: 512)
    // The browser may start before the App publishes its destination. Recheck
    // the approved origin against that destination on every relayed request.
    if origin.range(of: "^chrome-extension://[a-p]{32}/$", options: .regularExpression) != nil,
       try JSONDecoder().decode([String:String].self, from: request) == ["action":"listen"] {
        try BrowserRelay.listen(origin: origin)
        return
    }
    let target = try JSONDecoder().decode(CollectorBridge.self, from: Data(contentsOf: CollectorBridge.file))
    let reply = try target.response(origin: origin, request: request)
    try BrowserRelay.write(JSONEncoder().encode(reply), to: .standardOutput)
}

do { try run() }
catch { try? BrowserRelay.write(JSONEncoder().encode(["error":"unavailable"]), to: .standardOutput) }
