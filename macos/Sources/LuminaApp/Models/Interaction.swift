import Foundation

struct LibraryActivity: Identifiable {
    let id = UUID()
    let time = Date()
    let message: String
    let failures: [String]
    let keep: Bool
    let assetID: String?
    let retryIDs: Set<String>
}

// Drafts live only in the current library session. A late response must
// never clear text typed after the user pressed Save.
struct NoteDrafts {
    private var values: [String: (base: String, text: String)] = [:]
    func text(_ id: String, saved: String) -> String { values[id]?.text ?? saved }
    func conflicted(_ id: String, saved: String) -> Bool {
        guard let draft = values[id] else { return false }
        return draft.base != saved && draft.text != saved
    }
    mutating func change(_ id: String, saved: String, text: String) {
        if text == saved { remove(id) }
        else { values[id] = (values[id]?.base ?? saved, text) }
    }
    mutating func acknowledge(_ id: String, saved: String) {
        if values[id]?.text == saved { remove(id) }
        else { values[id]?.base = saved }
    }
    mutating func remove(_ id: String) { values[id] = nil }
}

extension SidebarDestination {
    var title: String {
        switch self {
        case .all: "全部素材"
        case .favorites: "我的收藏"
        case .untagged: "待整理"
        case .videos: "视频素材"
        case .folder(let name), .tag(let name): name
        }
    }
    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .favorites: "heart"
        case .untagged: "tray"
        case .videos: "film"
        case .folder: "folder"
        case .tag: "tag"
        }
    }
}
