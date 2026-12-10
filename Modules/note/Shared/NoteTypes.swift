import Foundation

// 悬浮笔记 UI ↔ 逻辑进程的 RPC 参数。返回类型(NoteDoc / NoteTreeNode / NoteSearchHit / NoteFrame)在 NoteKit。
// `win` 沿用 0.4.x 的窗口 label(note / note-2 …),逻辑进程据此算笔记编号。

enum NoteLabel {
    static func label(_ id: Int) -> String { id <= 1 ? "note" : "note-\(id)" }

    static func id(_ label: String?) -> Int {
        guard let label else { return 1 }
        if label == "note" { return 1 }
        return label.hasPrefix("note-") ? Int(label.dropFirst(5)) ?? 1 : 1
    }
}

struct NoteWin: Codable, Sendable {
    var win: String
}

struct NoteWrite: Codable, Sendable {
    var win: String
    /// 原生 UI 按路径写(跨午夜不串文件);缺省按 win 绑定的文件写(0.4.x 语义)
    var path: String?
    var markdown: String
}

struct NoteName: Codable, Sendable {
    var win: String
    var name: String
}

struct NotePath: Codable, Sendable {
    var win: String?
    var path: String
}

struct NoteRenameFile: Codable, Sendable {
    var win: String?
    var path: String
    var name: String
}

struct NoteQuery: Codable, Sendable {
    var win: String?
    var query: String
}

struct NoteImage: Codable, Sendable {
    var win: String
    /// data:image/png;base64,…(0.4.x 约定)
    var dataUrl: String
    /// 当前笔记路径(子文件夹笔记要返回 ../images/…)
    var notePath: String?
}

struct NoteUIState: Codable, Sendable {
    var win: String
    var collapsed: Bool
    var expandedW: Int?
    var expandedH: Int?
}

struct NoteFrameReport: Codable, Sendable {
    var win: String
    var x: Int
    var y: Int
    var w: Int
    var h: Int
}

struct NoteFromText: Codable, Sendable {
    var text: String
    var source: String?
}

/// 逻辑进程 emit("open") 的负载:联动追加文本后让界面显示并重载该窗口
struct NoteOpenEvent: Codable, Sendable {
    var id: Int
    var path: String
}
