import Foundation

/// 逻辑进程与 UI 共用。JSON 字段名与 0.4.x 相同(config.json / task.json / history.json 直接沿用)。

struct PomoConfig: Codable, Sendable, Equatable {
    var workMin = 25
    var restMin = 5
    var rounds = 4
    /// notify | visual | both
    var reminder = "both"
    /// 开始任务后自动打开浮窗
    var autoFloat = true

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = PomoConfig()
        workMin = try c.decodeIfPresent(Int.self, forKey: .workMin) ?? def.workMin
        restMin = try c.decodeIfPresent(Int.self, forKey: .restMin) ?? def.restMin
        rounds = try c.decodeIfPresent(Int.self, forKey: .rounds) ?? def.rounds
        reminder = try c.decodeIfPresent(String.self, forKey: .reminder) ?? def.reminder
        autoFloat = try c.decodeIfPresent(Bool.self, forKey: .autoFloat) ?? def.autoFloat
    }
}

struct PomoConfigPatch: Codable, Sendable {
    var workMin: Int?
    var restMin: Int?
    var rounds: Int?
    var reminder: String?
    var autoFloat: Bool?
}

/// 当前任务(task.json)。壳重启后以 endsAt 墙钟续跑。
struct PomoTimer: Codable, Sendable, Equatable {
    var label: String
    /// single | multi
    var mode: String
    var workMin: Int
    var restMin: Int
    var rounds: Int
    var reminder: String
    /// 当前轮(1 起)
    var round: Int
    /// work | rest | done
    var phase: String
    var paused: Bool
    var endsAt: Int64
    var remainingMs: Int64
    var startedAt: Int64
    var doneRounds: Int

    var phaseTotalMs: Int64 { Int64(phase == "rest" ? restMin : workMin) * 60_000 }
}

struct PomoHistoryItem: Codable, Sendable, Hashable {
    var label: String
    var mode: String
    var workMin: Int
    var restMin: Int
    var roundsPlanned: Int
    var roundsDone: Int
    var startedAt: Int64
    var finishedAt: Int64
    /// completed | stopped
    var outcome: String
}

struct PomoSnapshot: Codable, Sendable, Equatable {
    var active = false
    var label = ""
    var mode = ""
    var phase = ""
    var round = 0
    var rounds = 0
    var doneRounds = 0
    var paused = false
    var endsAt: Int64 = 0
    var remainingMs: Int64 = 0
    var phaseTotalMs: Int64 = 0
    var reminder = "both"
    var config = PomoConfig()

    /// 当前阶段剩余毫秒(运行中按墙钟,暂停用快照值)
    func remaining(now: Date = Date()) -> Int64 {
        guard active, phase != "done" else { return 0 }
        if paused { return max(0, remainingMs) }
        return max(0, endsAt - Int64(now.timeIntervalSince1970 * 1000))
    }
}

struct PomoStart: Codable, Sendable {
    var label: String?
    var mode: String?
    var workMin: Int?
    var restMin: Int?
    var rounds: Int?
    var reminder: String?
}

struct PomoHistory: Codable, Sendable {
    var items: [PomoHistoryItem]
}

/// ms → "mm:ss"
func mmss(_ ms: Int64) -> String {
    let secs = Int((Double(ms) / 1000).rounded(.up))
    return String(format: "%02d:%02d", secs / 60, secs % 60)
}
