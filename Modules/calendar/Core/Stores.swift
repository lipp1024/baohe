import Foundation
import PBoxModuleRuntime
import PBoxProto
import SQLite3

// MARK: - 法定节假日(内置兜底 + holidays/{year}.json 缓存覆盖 + GitHub 公开数据 holiday-cn 同步)

actor Holidays {
    private(set) var map: [String: (String, Bool)] = [:]
    let dir: URL

    init(dataDir: URL) {
        dir = dataDir.appendingPathComponent("holidays", isDirectory: true)
        map = Self.load(dir)
    }

    /// 内置 holidays_cn.json(按年分组的数组,`_comment` 等非数组值跳过)
    static func parseEmbedded() -> [String: (String, Bool)] {
        var out: [String: (String, Bool)] = [:]
        guard let obj = try? JSONSerialization.jsonObject(with: Data(embeddedHolidaysJSON.utf8)) as? [String: Any] else { return out }
        for case let list as [[String: Any]] in obj.values {
            for e in list {
                if let date = e["date"] as? String, let name = e["name"] as? String, let off = e["off"] as? Bool { out[date] = (name, off) }
            }
        }
        return out
    }

    /// holiday-cn 格式:{"days":[{"name","date","isOffDay"}]}
    static func merge(_ data: Data, into map: inout [String: (String, Bool)]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let days = obj["days"] as? [[String: Any]] else { return }
        for d in days {
            if let date = d["date"] as? String, let name = d["name"] as? String, let off = d["isOffDay"] as? Bool { map[date] = (name, off) }
        }
    }

    static func load(_ dir: URL) -> [String: (String, Bool)] {
        var m = parseEmbedded()
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            if let d = try? Data(contentsOf: f) { merge(d, into: &m) }
        }
        return m
    }

    /// 公开数据源(NateScarlet/holiday-cn,按国务院通知整理);GitHub 直连不通时走 jsDelivr 镜像。
    /// 不带任何本机标识,纯 GET 静态文件。
    static func sources(_ year: Int) -> [URL] {
        [
            "https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/\(year).json",
            "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/\(year).json",
        ].compactMap(URL.init(string:))
    }

    /// 有效数据:holiday-cn 格式且 days 非空(次年未公布时文件不存在或为空,不覆盖已有缓存)
    static func valid(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let days = obj["days"] as? [[String: Any]] else { return false }
        return !days.isEmpty
    }

    /// 同步当年+次年调休安排(失败静默沿用内置/缓存)。
    func sync(years: [Int]) async -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var any = false
        for y in years {
            for url in Self.sources(y) {
                guard let (data, resp) = try? await session.data(from: url),
                    (resp as? HTTPURLResponse)?.statusCode == 200, Self.valid(data)
                else { continue }
                let file = dir.appendingPathComponent("\(y).json")
                if (try? Data(contentsOf: file)) != data {
                    try? atomicWrite(data, to: file)
                    any = true
                }
                break
            }
        }
        if any { map = Self.load(dir) }
        return any
    }
}

// MARK: - 待办 / 日期标注(agenda.sqlite,表结构与 0.4.x 相同)

actor Agenda {
    nonisolated(unsafe) private var db: OpaquePointer?

    init(dataDir: URL) {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        sqlite3_open(dataDir.appendingPathComponent("agenda.sqlite").path, &db)
        Self.exec(db, "PRAGMA journal_mode=WAL")
        Self.exec(db, """
            CREATE TABLE IF NOT EXISTS todos (
                id INTEGER PRIMARY KEY AUTOINCREMENT, date TEXT NOT NULL,
                remind_min INTEGER NOT NULL DEFAULT -1, title TEXT NOT NULL,
                note TEXT NOT NULL DEFAULT '', sound TEXT NOT NULL DEFAULT '',
                done INTEGER NOT NULL DEFAULT 0, notified INTEGER NOT NULL DEFAULT 0, created INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_todo_date ON todos(date);
            CREATE TABLE IF NOT EXISTS day_marks (date TEXT PRIMARY KEY, kind TEXT NOT NULL DEFAULT '', mood TEXT NOT NULL DEFAULT '');
            """)
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    static func exec(_ db: OpaquePointer?, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 绑定参数执行;返回每行的列(Int64 / String)
    private func run(_ sql: String, _ args: [Any] = []) -> [[Any]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        var rows: [[Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [Any] = []
            for c in 0..<sqlite3_column_count(stmt) {
                if sqlite3_column_type(stmt, c) == SQLITE_TEXT {
                    row.append(String(cString: sqlite3_column_text(stmt, c)))
                } else {
                    row.append(sqlite3_column_int64(stmt, c))
                }
            }
            rows.append(row)
        }
        return rows
    }

    private static let cols = "id,date,remind_min,title,note,sound,done,created"

    private func todos(_ sql: String, _ args: [Any]) -> [Todo] {
        run(sql, args).map { r in
            Todo(id: r[0] as? Int64 ?? 0, date: r[1] as? String ?? "", remindMin: Int(r[2] as? Int64 ?? -1), title: r[3] as? String ?? "",
                 note: r[4] as? String ?? "", sound: r[5] as? String ?? "", done: (r[6] as? Int64 ?? 0) != 0, created: r[7] as? Int64 ?? 0)
        }
    }

    func add(_ p: AddTodo) -> [Todo] {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        for d in p.dates {
            _ = run("INSERT INTO todos (date,remind_min,title,note,sound,done,notified,created) VALUES (?,?,?,?,?,0,0,?)",
                    [d, p.remindMin ?? -1, p.title, p.note ?? "", p.sound ?? "", ts])
        }
        return all()
    }

    func month(_ y: Int, _ m: Int) -> [Todo] {
        todos("SELECT \(Self.cols) FROM todos WHERE date LIKE ? ORDER BY date, remind_min", [String(format: "%04d-%02d-%%", y, m)])
    }

    func forDate(_ d: String) -> [Todo] {
        todos("SELECT \(Self.cols) FROM todos WHERE date=? ORDER BY remind_min, id", [d])
    }

    func all() -> [Todo] {
        todos("SELECT \(Self.cols) FROM todos ORDER BY date DESC, remind_min", [])
    }

    func setDone(_ id: Int64, _ done: Bool) { _ = run("UPDATE todos SET done=? WHERE id=?", [done ? 1 : 0, id]) }
    func delete(_ id: Int64) { _ = run("DELETE FROM todos WHERE id=?", [id]) }

    func setMark(_ date: String, kind: String, mood: String) {
        if kind.isEmpty && mood.isEmpty {
            _ = run("DELETE FROM day_marks WHERE date=?", [date])
        } else {
            _ = run("INSERT INTO day_marks (date,kind,mood) VALUES (?,?,?) ON CONFLICT(date) DO UPDATE SET kind=excluded.kind, mood=excluded.mood", [date, kind, mood])
        }
    }

    func marks(_ y: Int, _ m: Int) -> [DayMark] {
        run("SELECT date,kind,mood FROM day_marks WHERE date LIKE ?", [String(format: "%04d-%02d-%%", y, m)]).map {
            DayMark(date: $0[0] as? String ?? "", kind: $0[1] as? String ?? "", mood: $0[2] as? String ?? "")
        }
    }

    /// 到点的未完成提醒:取出并标记 done+notified(一次性)
    func takeDue(today: String, minute: Int) -> [Todo] {
        let due = todos("SELECT \(Self.cols) FROM todos WHERE date=? AND done=0 AND notified=0 AND remind_min>=0 AND remind_min<=?", [today, minute])
        for t in due { _ = run("UPDATE todos SET done=1, notified=1 WHERE id=?", [t.id]) }
        return due
    }
}

// MARK: - 抽签(诸葛神算,每天一签,抽定不改;fortune.json = {日期: 数据下标})

struct FortuneEntry: Decodable {
    var jiXiong: String
    var qianWen: String
}

enum Fortune {
    static let entries: [FortuneEntry] = (try? JSONDecoder().decode([FortuneEntry].self, from: Data(fortuneDataJSON.utf8))) ?? []

    /// 7 档归并为 5 档角标
    static func level(_ ji: String) -> String {
        let tok = ji.trimmingCharacters(in: CharacterSet(charactersIn: "【")).components(separatedBy: "签").first ?? ""
        switch tok {
        case "上上": return "上上"
        case "上", "中上": return "中上"
        case "中下", "下": return "中下"
        case "下下": return "下下"
        default: return "中"
        }
    }

    /// 抽取权重:坏签(中下/下下)是好签的 1/10
    static func weight(_ ji: String) -> Int { ["中下", "下下"].contains(level(ji)) ? 1 : 10 }

    static func randomIndex() -> Int {
        let total = entries.reduce(0) { $0 + weight($1.jiXiong) }
        guard total > 0 else { return 0 }
        var r = Int.random(in: 0..<total)
        for (i, e) in entries.enumerated() {
            let w = weight(e.jiXiong)
            if r < w { return i }
            r -= w
        }
        return 0
    }

    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("fortune.json") }

    static func draws(_ dir: URL) -> [String: Int] {
        (try? Data(contentsOf: url(dir))).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    static func result(_ idx: Int, date: String) -> FortuneResult? {
        guard idx >= 0, idx < entries.count else { return nil }
        let e = entries[idx]
        return FortuneResult(date: date, jiXiong: e.jiXiong, qianWen: e.qianWen, level: level(e.jiXiong))
    }

    static func today() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    static func draw(_ dir: URL) -> FortuneResult? {
        let d = today()
        var m = draws(dir)
        let idx = m[d] ?? {
            let i = randomIndex()
            m[d] = i
            if let data = try? JSONEncoder().encode(m) { try? atomicWrite(data, to: url(dir)) }
            return i
        }()
        return result(idx, date: d)
    }

    static func todayResult(_ dir: URL) -> FortuneResult? {
        let d = today()
        return draws(dir)[d].flatMap { result($0, date: d) }
    }

    static func marks(_ dir: URL, _ y: Int, _ m: Int) -> [String: String] {
        let prefix = String(format: "%04d-%02d-", y, m)
        var out: [String: String] = [:]
        for (date, idx) in draws(dir) where date.hasPrefix(prefix) && idx < entries.count {
            if let day = Int(date.dropFirst(prefix.count)) { out[String(day)] = level(entries[idx].jiXiong) }
        }
        return out
    }
}
