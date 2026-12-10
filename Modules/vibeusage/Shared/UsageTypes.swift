import Foundation

/// 逻辑进程与 UI 共用的数据结构(JSON 字段名与 0.4.x 相同)。

struct UsageConfig: Codable, Sendable, Equatable {
    /// 提醒阈值(百分比,50–100)
    var threshold: Int = 85
    /// 达阈值时发系统通知
    var notify: Bool = true
    /// Claude 5 小时窗口额度(token 数);0 = 按近 14 天峰值自动估算
    var claudeLimit: Int = 0

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? 85
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? true
        claudeLimit = try c.decodeIfPresent(Int.self, forKey: .claudeLimit) ?? 0
    }
}

/// usage.setConfig 的部分更新
struct UsageConfigPatch: Codable, Sendable {
    var threshold: Int?
    var notify: Bool?
    var claudeLimit: Int?
}

struct ClaudeUsage: Codable, Sendable, Equatable {
    var detected = false
    /// 当前 5 小时块内 token
    var used5h = 0
    /// 生效额度(手动设定或 14 天峰值)
    var limit5h = 0
    /// 额度是否为自动估算
    var autoLimit = false
    var pct: Double?
    var today = 0
    var week = 0
    /// 距当前块结束(重置)的分钟数
    var resetMin: Int?
}

struct CodexUsage: Codable, Sendable, Equatable {
    var detected = false
    /// CLI 原生 used_percent 优先,否则按 14 天块峰值估算
    var pct: Double?
    /// 百分比是否来自 CLI 原生限额数据
    var native = false
    var resetMin: Int?
    var weekPct: Double?
    var weekResetMin: Int?
    var used5h = 0
    var limit5h = 0
    var todayTokens = 0
    var weekTokens = 0
}

struct UsageSnapshot: Codable, Sendable, Equatable {
    var claude = ClaudeUsage()
    var codex = CodexUsage()
    var config = UsageConfig()
    var updatedAt: Int64 = 0
}
