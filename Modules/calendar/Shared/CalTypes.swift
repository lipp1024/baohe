import Foundation

/// 逻辑进程与 UI 共用(JSON 字段名与 0.4.x 相同)。

struct DayInfo: Codable, Sendable, Hashable {
    var day: Int
    /// 农历短标签:初一显示月名(正月),其余显示日名(初二)
    var lunar: String
    var festival: String?
    var term: String?
    /// true = 放假,false = 调休上班,nil = 普通日
    var off: Bool?
    var holidayName: String?
}

struct MonthInfo: Codable, Sendable, Equatable {
    var year: Int
    var month: Int
    /// 0 = 周日 … 6 = 周六
    var firstWeekday: Int
    var days: [DayInfo]
}

struct TodayInfo: Codable, Sendable, Equatable {
    var date: String
    /// 例:正月初一
    var lunar: String
    /// 例:丙午年
    var ganzhi: String
    /// 例:马
    var zodiac: String
    var festival: String?
    var term: String?
}

/// 悬停老黄历(与 0.4.x 卡片用 6tail lunar 算出的字段一致)
struct AlmanacFull: Codable, Sendable, Equatable {
    var ganzhi: String
    var nayin: String
    var zhixing: String
    var tianshen: String
    var tianshenType: String
    var chong: String
    var xiu: String
    var yi: [String]
    var ji: [String]
    var pengzu: [String]
}

struct Todo: Codable, Sendable, Hashable, Identifiable {
    var id: Int64
    /// YYYY-MM-DD
    var date: String
    /// 自午夜的分钟数;-1 = 不提醒
    var remindMin: Int
    var title: String
    var note: String
    var sound: String
    var done: Bool
    var created: Int64
}

struct DayMark: Codable, Sendable, Hashable {
    var date: String
    /// "rest" | "work" | ""
    var kind: String
    /// emoji 或 ""
    var mood: String
}

struct FortuneResult: Codable, Sendable, Equatable {
    var date: String
    var jiXiong: String
    var qianWen: String
    /// 上上 | 中上 | 中 | 中下 | 下下
    var level: String
}

struct YearMonth: Codable, Sendable {
    var year: Int
    var month: Int
}

struct DateParam: Codable, Sendable {
    var date: String
}

struct AddTodo: Codable, Sendable {
    var dates: [String]
    var title: String
    var note: String?
    var remindMin: Int?
    var sound: String?
}

struct TodoDone: Codable, Sendable {
    var id: Int64
    var done: Bool
}

struct TodoID: Codable, Sendable {
    var id: Int64
}

struct SetMark: Codable, Sendable {
    var date: String
    var kind: String?
    var mood: String?
}

struct SoundName: Codable, Sendable {
    var name: String
}
