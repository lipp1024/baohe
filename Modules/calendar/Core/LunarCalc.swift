import Foundation
import LunarSwift

/// 万年历计算:公历 ↔ 农历、二十四节气、传统节日、老黄历。
/// 0.4.x 的 Rust 端用 chinese-lunisolar-calendar + 寿星经验公式,卡片 hover 黄历用 6tail lunar(TS);
/// 原生版统一用 6tail 的 LunarSwift(同一作者、同一算法),节气改为天文精确计算。
/// 节日规则与 0.4.x 逐条一致:农历节日 → 除夕 → 公历节日。
enum LunarCalc {
    static func solarFestival(_ month: Int, _ day: Int) -> String? {
        switch (month, day) {
        case (1, 1): "元旦"
        case (2, 14): "情人节"
        case (3, 8): "妇女节"
        case (3, 12): "植树节"
        case (5, 1): "劳动节"
        case (5, 4): "青年节"
        case (6, 1): "儿童节"
        case (7, 1): "建党节"
        case (8, 1): "建军节"
        case (9, 10): "教师节"
        case (10, 1): "国庆"
        case (12, 25): "圣诞节"
        default: nil
        }
    }

    static func lunarFestival(_ m: Int, _ d: Int, leap: Bool) -> String? {
        guard !leap else { return nil }
        switch (m, d) {
        case (1, 1): return "春节"
        case (1, 15): return "元宵"
        case (2, 2): return "龙抬头"
        case (5, 5): return "端午"
        case (7, 7): return "七夕"
        case (7, 15): return "中元"
        case (8, 15): return "中秋"
        case (9, 9): return "重阳"
        case (12, 8): return "腊八"
        case (12, 23): return "小年"
        default: return nil
        }
    }

    static func lunar(_ y: Int, _ m: Int, _ d: Int) -> Lunar {
        Solar(year: y, month: m, day: d).lunar
    }

    /// 月名:正月 / 闰四月 / 冬月 / 腊月
    static func monthName(_ l: Lunar) -> String { l.monthInChinese + "月" }

    /// (农历短标签, 节日)
    static func shortLabel(_ y: Int, _ m: Int, _ d: Int) -> (String, String?) {
        let l = lunar(y, m, d)
        let leap = l.month < 0
        let lm = abs(l.month)
        let label = l.day == 1 ? monthName(l) : l.dayInChinese
        var festival = lunarFestival(lm, l.day, leap: leap)
        if festival == nil {
            // 除夕:次日为正月初一(非闰)
            let next = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: date(y, m, d))!
            let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: next)
            let nl = lunar(c.year!, c.month!, c.day!)
            if nl.month == 1 && nl.day == 1 { festival = "除夕" }
        }
        if festival == nil { festival = solarFestival(m, d) }
        return (label, festival)
    }

    static func term(_ y: Int, _ m: Int, _ d: Int) -> String? {
        let t = lunar(y, m, d).jieQi
        return t.isEmpty ? nil : t
    }

    static func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        c.hour = 12
        return Calendar(identifier: .gregorian).date(from: c)!
    }

    static func monthInfo(_ year: Int, _ month: Int, holidays: [String: (String, Bool)]) -> MonthInfo {
        let cal = Calendar(identifier: .gregorian)
        let first = date(year, month, 1)
        let firstWeekday = cal.component(.weekday, from: first) - 1  // 0 = 周日
        let n = cal.range(of: .day, in: .month, for: first)?.count ?? 30
        var days: [DayInfo] = []
        days.reserveCapacity(n)
        for d in 1...n {
            let (label, festival) = shortLabel(year, month, d)
            let key = String(format: "%04d-%02d-%02d", year, month, d)
            let h = holidays[key]
            days.append(DayInfo(day: d, lunar: label, festival: festival, term: term(year, month, d), off: h?.1, holidayName: h?.0))
        }
        return MonthInfo(year: year, month: month, firstWeekday: firstWeekday, days: days)
    }

    static func todayInfo(now: Date = Date()) -> TodayInfo {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let (y, m, d) = (c.year!, c.month!, c.day!)
        let l = lunar(y, m, d)
        let (_, festival) = shortLabel(y, m, d)
        return TodayInfo(
            date: String(format: "%04d-%02d-%02d", y, m, d), lunar: monthName(l) + l.dayInChinese,
            ganzhi: l.yearInGanZhi + "年", zodiac: l.yearShengXiao, festival: festival, term: term(y, m, d))
    }

    /// 老黄历(与 0.4.x 卡片 computeAlm 同字段同口径)
    static func almanac(_ y: Int, _ m: Int, _ d: Int) -> AlmanacFull {
        let l = lunar(y, m, d)
        return AlmanacFull(
            ganzhi: l.dayInGanZhi, nayin: l.dayNaYin, zhixing: l.zhiXing, tianshen: l.dayTianShen,
            tianshenType: l.dayTianShenType, chong: l.dayChongDesc, xiu: l.xiu + l.zheng + l.animal,
            yi: l.getDayYi(sect: 1), ji: l.getDayJi(sect: 1), pengzu: [l.pengZuGan, l.pengZuZhi])
    }
}
