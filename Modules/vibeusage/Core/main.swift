import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:vibe coding 用量(逻辑进程)。逐行对照 0.4.x modules/vibeusage/core/src/main.rs。
// 数据源(纯本地只读,不联网):
//   Claude Code: ~/.claude/projects/*/*.jsonl 里 assistant 消息的 usage
//     —— 官方未公开限额,百分比默认按「近 14 天已结束 5 小时块峰值」估算,可手填额度。
//   Codex CLI:  ~/.codex/sessions/**/*.jsonl 里 token_count 事件,
//     新版自带 rate_limits.used_percent(5 小时 primary / 每周 secondary),直接采用。

let scanInterval: Duration = .seconds(45)
let keepDays: Int64 = 14
let hourMs: Int64 = 3_600_000
let blockMs: Int64 = 5 * hourMs

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

struct Ev {
    var ts: Int64
    var tokens: Int
}

/// Horspool 子串搜索。系统 memmem 以首字节为锚,needle 以 `"` 开头时在 JSON 里几乎逐字节回退,比这慢一个量级。
struct Finder: Sendable {
    let needle: [UInt8]
    private let skip: [Int]

    init(_ s: String) {
        needle = Array(s.utf8)
        var t = [Int](repeating: needle.count, count: 256)
        for (i, c) in needle.dropLast().enumerated() { t[Int(c)] = needle.count - 1 - i }
        skip = t
    }

    func find(_ p: UnsafePointer<UInt8>, _ n: Int) -> Int? {
        let m = needle.count
        guard m > 0, n >= m else { return nil }
        return needle.withUnsafeBufferPointer { nd in
            skip.withUnsafeBufferPointer { sk in
                let lastC = nd[m - 1]
                var i = 0
                while i <= n - m {
                    let c = p[i + m - 1]
                    if c == lastC && memcmp(p + i, nd.baseAddress!, m - 1) == 0 { return i }
                    i += sk[Int(c)]
                }
                return nil
            }
        }
    }
}

/// 增量读取只追加的 jsonl:每个文件记已消费偏移,**只消费完整行**(0.4.x 会把正在写入的半行算掉)。
/// 分块读(4MB),整块 Horspool 找命中再定位所在行:首轮要扫数 GB 日志,
/// 旧做法(整文件读入 + 逐行 `Data.range(of:)` + 整行 JSON 解析)要 46s / 5.4GB 内存。
struct TailReader {
    var offsets: [String: UInt64] = [:]
    static let chunkSize = 4 << 20

    /// 逐个回调新增的、包含 `filter` 的完整行(行字节只在回调内有效);文件变小视为轮转,从头读。
    mutating func scanLines(_ path: String, size: UInt64, filter: Finder, _ body: (UnsafeRawBufferPointer) -> Void) {
        var from = offsets[path] ?? 0
        if from > size { from = 0 }
        guard from < size, let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        do { try h.seek(toOffset: from) } catch { return }
        var carry = Data()  // 跨块的半行
        var consumed = from
        while true {
            // FileHandle 读出的块是 autoreleased 的:不包池子,扫完数 GB 前一块都不释放
            let next: Data? = autoreleasepool { try? h.read(upToCount: Self.chunkSize) }
            guard let chunk = next, !chunk.isEmpty else { break }
            var buf = carry
            buf.append(chunk)
            let used = buf.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                // 只处理到最后一个换行(之后是半行,留到下一块)
                var end = raw.count
                while end > 0 && base[end - 1] != 0x0A { end -= 1 }
                guard end > 0 else { return 0 }
                var pos = 0
                while pos < end, let m = filter.find(base + pos, end - pos) {
                    let hit = pos + m
                    var ls = hit
                    while ls > pos && base[ls - 1] != 0x0A { ls -= 1 }
                    let le = base.distance(to: memchr(base + hit, 0x0A, end - hit)!.assumingMemoryBound(to: UInt8.self))
                    body(UnsafeRawBufferPointer(start: base + ls, count: le - ls))
                    pos = le + 1
                }
                return end
            }
            consumed += UInt64(used)
            carry = used < buf.count ? buf.subdata(in: used..<buf.count) : Data()
        }
        offsets[path] = consumed
    }

    /// 匹配行拷成 Data 返回(只用于行短且少的数据源)
    mutating func newLines(_ path: String, size: UInt64, filter: Finder) -> [Data] {
        var out: [Data] = []
        scanLines(path, size: size, filter: filter) { out.append(Data($0)) }
        return out
    }
}

/// 在一行里找 `needle` 最后一次出现的位置
func lastIndex(of needle: Finder, in line: UnsafeRawBufferPointer) -> Int? {
    guard let base = line.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
    var found: Int?
    var start = 0
    while start < line.count, let m = needle.find(base + start, line.count - start) {
        found = start + m
        start += m + 1
    }
    return found
}

/// 从 `open`(指向 `{`)起做括号配对(跳过字符串),返回整个对象的字节
func objectSlice(_ line: UnsafeRawBufferPointer, from open: Int) -> Data? {
    var depth = 0
    var inString = false
    var escaped = false
    var i = open
    while i < line.count {
        let c = line[i]
        if inString {
            if escaped { escaped = false } else if c == 0x5C { escaped = true } else if c == 0x22 { inString = false }
        } else if c == 0x22 {
            inString = true
        } else if c == 0x7B {
            depth += 1
        } else if c == 0x7D {
            depth -= 1
            if depth == 0 { return Data(UnsafeRawBufferPointer(rebasing: line[open...i])) }
        }
        i += 1
    }
    return nil
}

let usageKey = Finder(#""usage":{"#)
let timestampKey = Finder(#""timestamp":""#)

/// `YYYY-MM-DDTHH:MM:SS[.fff]Z` 快速解析(ISO8601DateFormatter 走 ICU,数万次调用是热点);格式不符返回 nil 走慢路径
func fastISOms(_ b: UnsafeRawBufferPointer) -> Int64? {
    guard b.count >= 20, b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54, b[13] == 0x3A, b[16] == 0x3A, b[b.count - 1] == 0x5A else { return nil }
    func num(_ i: Int, _ n: Int) -> Int? {
        var v = 0
        for k in i..<(i + n) {
            let d = Int(b[k]) - 48
            guard d >= 0 && d <= 9 else { return nil }
            v = v * 10 + d
        }
        return v
    }
    guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2), let se = num(17, 2) else { return nil }
    var ms = 0
    if b.count > 20 {
        guard b[19] == 0x2E else { return nil }
        let digits = b.count - 21
        guard digits >= 1, let f = num(20, digits) else { return nil }
        ms = digits >= 3 ? f / Int(pow(10.0, Double(digits - 3))) : f * Int(pow(10.0, Double(3 - digits)))
    }
    // 公历转天数(Howard Hinnant days_from_civil)
    let yy = mo <= 2 ? y - 1 : y
    let era = (yy >= 0 ? yy : yy - 399) / 400
    let yoe = yy - era * 400
    let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146097 + doe - 719468
    return Int64(((days * 24 + h) * 60 + mi) * 60 + se) * 1000 + Int64(ms)
}

/// Claude assistant 行:message.usage 是 message 的最后一个大字段、顶层 timestamp 在行尾,
/// 都取「最后一次出现」——前面 content 里的工具参数就算有同名键也不会被误用。只解析这一小段 JSON。
func claudeEvent(_ line: UnsafeRawBufferPointer, iso: ISO) -> Ev? {
    guard let k = lastIndex(of: usageKey, in: line),
          let obj = objectSlice(line, from: k + usageKey.needle.count - 1),
          let u = (try? JSONSerialization.jsonObject(with: obj)) as? [String: Any] else { return nil }
    let tokens = int(u["input_tokens"]) + int(u["output_tokens"]) + int(u["cache_creation_input_tokens"]) + int(u["cache_read_input_tokens"])
    guard tokens > 0 else { return nil }
    var ts: Int64?
    if let t = lastIndex(of: timestampKey, in: line) {
        let s = t + timestampKey.needle.count
        var e = s
        while e < line.count, line[e] != 0x22 { e += 1 }
        let raw = UnsafeRawBufferPointer(rebasing: line[s..<e])
        ts = fastISOms(raw) ?? iso.ms(String(decoding: raw, as: UTF8.self))
    }
    return Ev(ts: ts ?? nowMs(), tokens: tokens)
}

final class ISO: @unchecked Sendable {
    private let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let plain = ISO8601DateFormatter()

    func ms(_ s: String?) -> Int64? {
        guard let s, let d = frac.date(from: s) ?? plain.date(from: s) else { return nil }
        return Int64(d.timeIntervalSince1970 * 1000)
    }
}

/// 切成 5 小时计费块(块起点 = 空闲 ≥5h 后首条消息所在整点)。
/// 返回 (已结束块的峰值, 当前块 token, 当前块结束时间)。峰值只算已结束的块
/// ——进行中的块若计入,「当前 = 峰值 = 100%」会恒真误报。
func blocks(_ events: [Ev], now: Int64) -> (peak: Int, current: Int, end: Int64?) {
    guard !events.isEmpty else { return (0, 0, nil) }
    let evs = events.sorted { $0.ts < $1.ts }
    var peak = 0
    var blockStart = (evs[0].ts / hourMs) * hourMs
    var sum = 0
    var last = evs[0].ts
    for e in evs {
        if e.ts >= blockStart + blockMs || e.ts - last >= blockMs {
            peak = max(peak, sum)
            blockStart = (e.ts / hourMs) * hourMs
            sum = 0
        }
        sum += e.tokens
        last = e.ts
    }
    let end = blockStart + blockMs
    return now < end ? (peak, sum, end) : (max(peak, sum), 0, nil)
}

func todayStartMs() -> Int64 { Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000) }

func jsonObject(_ line: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
}

func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

// MARK: - Claude Code

struct ClaudeState {
    var reader = TailReader()
    var events: [Ev] = []
    var seenAny = false
}

func scanClaude(_ st: inout ClaudeState, iso: ISO) {
    let fm = FileManager.default
    let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    let cutoff = nowMs() - keepDays * 24 * hourMs
    guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
    for proj in projects {
        guard let files = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
        for f in files where f.pathExtension == "jsonl" {
            let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = Int64((rv?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
            if mtime < cutoff {
                st.reader.offsets[f.path] = nil
                continue
            }
            st.seenAny = true
            st.reader.scanLines(f.path, size: UInt64(rv?.fileSize ?? 0), filter: usageKey) { line in
                if let e = claudeEvent(line, iso: iso) { st.events.append(e) }
            }
        }
    }
    st.events.removeAll { $0.ts < cutoff }
}

func claudeUsage(_ st: ClaudeState, _ cfg: UsageConfig) -> ClaudeUsage {
    guard st.seenAny || !st.events.isEmpty else { return ClaudeUsage() }
    let now = nowMs()
    let today0 = todayStartMs()
    var u = ClaudeUsage()
    u.detected = true
    for e in st.events {
        if e.ts >= now - 7 * 24 * hourMs { u.week += e.tokens }
        if e.ts >= today0 { u.today += e.tokens }
    }
    let b = blocks(st.events, now: now)
    u.autoLimit = cfg.claudeLimit == 0
    u.limit5h = u.autoLimit ? b.peak : cfg.claudeLimit
    u.used5h = b.current
    u.pct = u.limit5h > 0 ? min(Double(u.used5h) / Double(u.limit5h) * 100, 999) : nil
    u.resetMin = b.end.map { Int(max(1, ($0 - now) / 60_000)) }
    return u
}

// MARK: - Codex CLI

struct CodexLast {
    var ts: Int64 = 0
    var total = 0
    var primaryPct: Double?
    var primaryResetMin: Int?
    var weeklyPct: Double?
    var weeklyResetMin: Int?
}

struct CodexState {
    var reader = TailReader()
    var last: [String: CodexLast] = [:]
    var events: [Ev] = []
}

func walkJSONL(_ dir: URL, cutoff: Int64, into out: inout [(path: String, size: UInt64)]) {
    let fm = FileManager.default
    guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]) else { return }
    for case let u as URL in e where u.pathExtension == "jsonl" {
        let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        if Int64((rv?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000) >= cutoff {
            out.append((u.path, UInt64(rv?.fileSize ?? 0)))
        }
    }
}

func scanCodex(_ st: inout CodexState, iso: ISO) {
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
    var files: [(path: String, size: UInt64)] = []
    walkJSONL(root, cutoff: nowMs() - 7 * 24 * hourMs, into: &files)
    let live = Set(files.map(\.path))
    st.last = st.last.filter { live.contains($0.key) }
    st.reader.offsets = st.reader.offsets.filter { live.contains($0.key) }
    for f in files {
        for line in st.reader.newLines(f.path, size: f.size, filter: Finder("token_count")) {
            guard let v = jsonObject(line) else { continue }
            // 两种形态:{payload:{type:"token_count",…}} 或顶层就是事件
            let node: [String: Any]
            if let p = v["payload"] as? [String: Any], p["type"] as? String == "token_count" {
                node = p
            } else if v["type"] as? String == "token_count" {
                node = v
            } else {
                continue
            }
            let ts = iso.ms(v["timestamp"] as? String) ?? nowMs()
            let usage = ((node["info"] as? [String: Any])?["total_token_usage"] ?? node["total_token_usage"]) as? [String: Any]
            let total = int(usage?["total_tokens"])
            var entry = st.last[f.path] ?? CodexLast()
            entry.ts = ts
            if total > entry.total {
                st.events.append(Ev(ts: ts, tokens: total - entry.total))
                entry.total = total
            }
            let rl = node["rate_limits"] as? [String: Any]
            if let p = rl?["primary"] as? [String: Any], let pct = (p["used_percent"] as? NSNumber)?.doubleValue {
                entry.primaryPct = pct
                entry.primaryResetMin = (p["resets_in_seconds"] as? NSNumber).map { $0.intValue / 60 }
            }
            if let s = rl?["secondary"] as? [String: Any], let pct = (s["used_percent"] as? NSNumber)?.doubleValue {
                entry.weeklyPct = pct
                entry.weeklyResetMin = (s["resets_in_seconds"] as? NSNumber).map { $0.intValue / 60 }
            }
            st.last[f.path] = entry
        }
    }
    let cutoff = nowMs() - keepDays * 24 * hourMs
    st.events.removeAll { $0.ts < cutoff }
}

func codexUsage(_ st: CodexState) -> CodexUsage {
    guard let newest = st.last.values.max(by: { $0.ts < $1.ts }) else { return CodexUsage() }
    let now = nowMs()
    let today0 = todayStartMs()
    var u = CodexUsage()
    u.detected = true
    for e in st.events {
        if e.ts >= today0 { u.todayTokens += e.tokens }
        if e.ts >= now - 7 * 24 * hourMs { u.weekTokens += e.tokens }
    }
    let b = blocks(st.events, now: now)
    u.used5h = b.current
    if let pct = newest.primaryPct {
        // ChatGPT 套餐:CLI 原生限额百分比
        u.pct = pct
        u.native = true
        u.resetMin = newest.primaryResetMin
        u.weekPct = newest.weeklyPct
        u.weekResetMin = newest.weeklyResetMin
    } else {
        // API key:无限额数据,按已结束块 14 天峰值估算;积累期不给百分比
        u.limit5h = b.peak
        u.pct = b.peak > 0 ? min(Double(b.current) / Double(b.peak) * 100, 999) : nil
        u.resetMin = b.end.map { Int(max(1, ($0 - now) / 60_000)) }
    }
    return u
}

// MARK: - 引擎(扫描在 actor 里,请求路径只读内存快照)

/// 最新快照的线程安全副本:`usage.snapshot` 直接读它,不进 actor——
/// 首轮全量扫描(数 GB 日志)期间 actor 一直被占着,走 actor 的读请求会排队到超时。
final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = UsageSnapshot()
    func get() -> UsageSnapshot { lock.withLock { value } }
    func set(_ v: UsageSnapshot) { lock.withLock { value = v } }
}

actor Engine {
    let host: HostLink
    nonisolated let latest = SnapshotBox()
    let configURL: URL
    private(set) var config: UsageConfig
    private(set) var snapshot = UsageSnapshot()
    private var claude = ClaudeState()
    private var codex = CodexState()
    private let iso = ISO()
    /// 阈值提醒去抖:越线只报一次,回落到 阈值-8 以下重新武装
    private var fired: [String: Bool] = [:]

    init(host: HostLink, dataDir: URL) {
        self.host = host
        configURL = dataDir.appendingPathComponent("config.json")
        config = (try? JSONDecoder().decode(UsageConfig.self, from: Data(contentsOf: configURL))) ?? UsageConfig()
        snapshot.config = config
        latest.set(snapshot)
    }

    func scan() async {
        scanClaude(&claude, iso: iso)
        scanCodex(&codex, iso: iso)
        snapshot = UsageSnapshot(claude: claudeUsage(claude, config), codex: codexUsage(codex), config: config, updatedAt: nowMs())
        latest.set(snapshot)
        await checkAlerts()
        host.emit("changed")
    }

    func setConfig(_ p: UsageConfigPatch) -> UsageConfig {
        if let t = p.threshold { config.threshold = min(max(t, 50), 100) }
        if let n = p.notify { config.notify = n }
        if let l = p.claudeLimit { config.claudeLimit = max(0, l) }
        if let data = try? JSONEncoder.pretty.encode(config) { try? atomicWrite(data, to: configURL) }
        snapshot.config = config
        latest.set(snapshot)
        host.emit("changed")
        return config
    }

    private func checkAlerts() async {
        guard config.notify else { return }
        let th = Double(config.threshold)
        func reset(_ m: Int?) -> String {
            guard let m else { return "" }
            return ",约 " + (m >= 60 ? "\((m + 30) / 60) 小时" : "\(m) 分钟") + " 后重置"
        }
        let s = snapshot
        let probes: [(String, Double?, String, String)] = [
            ("claude5h", s.claude.pct, "Claude Code 用量已达 \(Int((s.claude.pct ?? 0).rounded()))%",
             "5 小时窗口 \(s.claude.used5h) / \(s.claude.limit5h) tokens\(reset(s.claude.resetMin))"),
            ("codex5h", s.codex.pct, "Codex 用量已达 \(Int((s.codex.pct ?? 0).rounded()))%", "5 小时限额窗口\(reset(s.codex.resetMin))"),
            ("codexWeek", s.codex.weekPct, "Codex 每周限额已达 \(Int((s.codex.weekPct ?? 0).rounded()))%", "每周限额窗口\(reset(s.codex.weekResetMin))"),
        ]
        for (key, pct, title, body) in probes {
            guard let pct else { continue }
            if pct >= th && fired[key] != true {
                fired[key] = true
                await host.notify(title: title, body: body)
            } else if pct < th - 8 {
                fired[key] = false
            }
        }
    }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

ModuleRuntime.run(id: "vibeusage", version: "1.0.1") { ctx in
    let engine = Engine(host: ctx.host, dataDir: ctx.dataDirectory)
    // 首轮全量解析可能上百 MB:后台循环做,绝不出现在请求路径上
    Task.detached {
        while true {
            await engine.scan()
            try? await Task.sleep(for: scanInterval)
        }
    }
    var r = Router()
    r.on("usage.snapshot") { _, _ in try JSONValue(encoding: engine.latest.get()) }
    r.on("usage.setConfig", params: UsageConfigPatch.self) { p, _ in await engine.setConfig(p) }
    r.on("usage.refresh") { _, _ in
        await engine.scan()
        return try JSONValue(encoding: await engine.snapshot)
    }
    // 唤醒后立刻重扫(不用等下一轮 45s)
    r.on("mod.wake") { _, _ in
        Task { await engine.scan() }
        return .null
    }
    r.on("mod.settingsChanged") { _, _ in .null }
    return r
}
