import Foundation

/// shelf.json 条目(字段与 0.4.x 相同;只记引用,不复制文件)。
struct ShelfItem: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    /// 原始路径(引用)
    var path: String
    var size: Int64
    var ext: String
    var isDir: Bool
    /// 加入时间(ms)
    var added: Int64
}

struct ShelfPaths: Codable, Sendable {
    var paths: [String]
}

struct ShelfID: Codable, Sendable {
    var id: String
}

struct ShelfClear: Codable, Sendable {
    /// "delete" = 同时删除原文件;其它 = 仅清记录
    var mode: String
}
