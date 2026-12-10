import Foundation

/// 列表条目(字段与 0.4.x clip.list 相同;列表不带全文,省带宽)。
struct ClipEntry: Codable, Sendable, Hashable, Identifiable {
    var id: Int64
    /// text | image | files
    var kind: String
    /// 图片原图绝对路径
    var path: String?
    /// 列表缩略图(320px);未生成前 UI 回退原图
    var thumbPath: String?
    var preview: String
    var source: String?
    var iconPath: String?
    var pinned: Bool
    var ts: Int64
}

/// 预览用的完整条目(clip.get)
struct ClipDetail: Codable, Sendable, Hashable {
    var id: Int64
    var kind: String
    /// 全文(超长截断到 2 万字,仅预览用;复制/粘贴走原文)
    var text: String?
    var path: String?
    var ocrText: String?
    var source: String?
    var ts: Int64
    /// 原文字数
    var chars: Int
}

struct ClipListParams: Codable, Sendable {
    var query: String?
    var limit: Int?
    var offset: Int?
}

struct ClipID: Codable, Sendable {
    var id: Int64
}

struct ClipPin: Codable, Sendable {
    var id: Int64
    var pinned: Bool
}

struct ClipPurge: Codable, Sendable {
    /// 1d | 7d | 30d | 365d | all
    var scope: String
}

struct ClipStats: Codable, Sendable, Hashable {
    var total: Int
    var images: Int
    var retentionDays: Int
}
