import Foundation

/// 悬浮笔记存储——0.4.x `note.rs` 的逐行移植,磁盘格式完全一致(老版本与原生版可来回切换):
///
/// - 元数据目录 `dataDir/notes/`:`note_names.json`(`"YYYY-MM-DD:id"` → 文件名,serde pretty 格式)、
///   `floating_note_frame_{id}.json`(serde 紧凑格式)。
/// - 存储目录 = 设置 `saveDir` 或元数据目录;`.md` 默认名 `YYYY-MM-DD-note{id}.md`,
///   图片 `images/{YYYY-MM-DD-HHMMSS}-note{id}-{seq}.{ext}`。
///
/// 与 0.4.x 的差别(修 bug,格式不变):
/// - 子文件夹里的笔记可打开/改名/删除:路径一律以存储根为基准做穿越校验(0.4.x 要求父目录 == 根,子文件夹全被拒);
///   名称映射的值可以是相对路径(`子目录/xx.md`,0.4.x 读出来照样 `dir.join` 能用)。
/// - 改名留在原文件夹(0.4.x 会把子文件夹笔记挪到根目录)。
/// - 删除移到废纸篓(lessons #31)。
/// - 读不了 UTF-8 的文件按有损解码读出(0.4.x 读成空串,一编辑就把原文件覆盖成空)。
public final class NoteStore: @unchecked Sendable {
    public let dataDir: URL
    /// 递归锁:公开方法互相调用(storageDir 读 saveDir)
    private let lock = NSRecursiveLock()
    private var _saveDir: String
    /// 交给界面打开过的文件:存储目录改了以后,已打开窗口的旧路径仍允许写回(否则编辑会存不上)
    private var served: Set<String> = []
    /// 测试注入时间
    public var clock: @Sendable () -> Date = { Date() }
    private static let imageSeq = Counter()

    public init(dataDir: URL, saveDir: String = "") {
        self.dataDir = dataDir
        _saveDir = saveDir
    }

    public var saveDir: String {
        get { lock.withLock { _saveDir } }
        set { lock.withLock { _saveDir = newValue } }
    }

    // MARK: - 目录

    public var metaDir: URL {
        let d = dataDir.appendingPathComponent("notes", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    public var storageDir: URL {
        let custom = saveDir
        let d = custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? metaDir : URL(fileURLWithPath: custom, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: - 日期 / 命名

    private func format(_ f: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = Calendar(identifier: .gregorian)
        df.timeZone = .current
        df.dateFormat = f
        return df.string(from: clock())
    }

    func today() -> String { format("yyyy-MM-dd") }
    func stamp() -> String { format("yyyy-MM-dd-HHmmss") }
    func noteName(_ id: Int) -> String { "\(today())-note\(max(id, 1)).md" }
    func nameKey(_ id: Int) -> String { "\(today()):\(max(id, 1))" }

    /// 0.4.x `sanitize_name`:去 .md 后缀、非法字符换成 -、空白折叠、首尾去点和空格,空了用 fallback。
    public static func sanitizeName(_ name: String, fallback: String) -> String {
        var t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix(".md") { t.removeLast(3) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = String(
            t.map { c -> Character in
                if "/\\:*?\"<>|".contains(c) { return "-" }
                if c.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "-" }
                return c
            })
        var stem = mapped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let f = stem.first, f == "." || f == " " { stem.removeFirst() }
        while let l = stem.last, l == "." || l == " " { stem.removeLast() }
        if stem.isEmpty {
            var fb = fallback
            while fb.hasSuffix(".md") { fb.removeLast(3) }
            stem = fb
        }
        return stem + ".md"
    }

    // MARK: - 路径校验(以存储根为基准)

    private static func canon(_ u: URL) -> URL { u.standardizedFileURL.resolvingSymlinksInPath() }

    /// 已存在的文件 → 相对存储根的路径(`a.md` / `sub/a.md`);不在根内、不存在或不是 .md 返回 nil。
    func relativeExisting(_ path: String, root: URL) -> String? {
        let f = Self.canon(URL(fileURLWithPath: path))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: f.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return relative(f, root: root)
    }

    /// 可能还不存在的文件(写入用):校验父目录在根内。
    func relativeMaybeNew(_ path: String, root: URL) -> String? {
        let u = URL(fileURLWithPath: path).standardizedFileURL
        let parent = Self.canon(u.deletingLastPathComponent())
        return relative(parent.appendingPathComponent(u.lastPathComponent), root: root)
    }

    private func relative(_ canonFile: URL, root: URL) -> String? {
        guard canonFile.pathExtension.lowercased() == "md" else { return nil }
        let r = Self.canon(root).pathComponents
        let c = canonFile.pathComponents
        guard c.count > r.count, Array(c.prefix(r.count)) == r else { return nil }
        let rest = c[r.count...]
        guard !rest.contains(".."), !rest.contains(".") else { return nil }
        return rest.joined(separator: "/")
    }

    /// 名称映射里的值 → 存储根下的 URL(值越界时回退默认名)
    private func resolveMapped(_ value: String, root: URL) -> URL? {
        guard !value.isEmpty, !value.hasPrefix("/") else { return nil }
        let parts = value.split(separator: "/").map(String.init)
        guard !parts.contains(".."), !parts.isEmpty else { return nil }
        return parts.reduce(root) { $0.appendingPathComponent($1) }
    }

    // MARK: - 名称映射 note_names.json

    private var nameMapURL: URL { metaDir.appendingPathComponent("note_names.json") }

    func loadNameMap() -> [String: String] {
        guard let d = try? Data(contentsOf: nameMapURL), let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
        return m
    }

    func saveNameMap(_ map: [String: String]) {
        try? atomicWriteNote(Data(Self.serdePretty(map).utf8), to: nameMapURL)
    }

    /// serde_json::to_string_pretty(HashMap<String,String>) 的格式(键排序以便稳定)。
    public static func serdePretty(_ map: [String: String]) -> String {
        if map.isEmpty { return "{}" }
        let body = map.keys.sorted().map { "  \(jsonString($0)): \(jsonString(map[$0]!))" }.joined(separator: ",\n")
        return "{\n\(body)\n}"
    }

    /// serde_json 的字符串转义:只转 `"` `\` 与控制字符(非 ASCII 与 / 原样)。
    public static func jsonString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out + "\""
    }

    func notePath(_ id: Int) -> URL {
        let root = storageDir
        if let v = loadNameMap()[nameKey(id)], let u = resolveMapped(v, root: root) { return u }
        return root.appendingPathComponent(noteName(id))
    }

    // MARK: - 读写

    static func readText(_ url: URL) -> String {
        guard let d = try? Data(contentsOf: url) else { return "" }
        return String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self)
    }

    public func load(_ id: Int) -> NoteDoc {
        lock.lock()
        defer { lock.unlock() }
        return loadInner(id)
    }

    private func loadInner(_ id: Int) -> NoteDoc {
        let path = notePath(id)
        served.insert(path.standardizedFileURL.path)
        let frame = loadFrameInner(id)
        return NoteDoc(
            id: max(id, 1), title: path.lastPathComponent, markdown: Self.readText(path), path: path.path,
            collapsed: frame?.collapsed ?? false, expandedW: frame?.expandedW, expandedH: frame?.expandedH)
    }

    /// 按窗口 id 写(0.4.x note.save 语义:写到今天该 id 绑定的文件)
    public func save(_ id: Int, markdown: String) {
        lock.lock()
        defer { lock.unlock() }
        try? atomicWriteNote(Data(markdown.utf8), to: notePath(id))
    }

    /// 按路径写(原生 UI 用:跨午夜也不会把内容写进第二天的新文件)。路径必须在存储根内、是 .md。
    @discardableResult
    public func write(path: String, markdown: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        let target: URL
        if let rel = relativeMaybeNew(path, root: root), let u = resolveMapped(rel, root: root) {
            target = u
        } else if served.contains(URL(fileURLWithPath: path).standardizedFileURL.path), path.lowercased().hasSuffix(".md") {
            target = URL(fileURLWithPath: path)
        } else {
            return false
        }
        return (try? atomicWriteNote(Data(markdown.utf8), to: target)) != nil
    }

    /// 读任意存储根内的 .md(切换文件前预览等)
    public func read(path: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        guard let rel = relativeExisting(path, root: root), let u = resolveMapped(rel, root: root) else { return nil }
        return Self.readText(u)
    }

    private func uniqueName(in dir: URL, stem: String, current: URL?) -> String {
        let fm = FileManager.default
        let first = "\(stem).md"
        let firstURL = dir.appendingPathComponent(first)
        if firstURL.standardizedFileURL == current?.standardizedFileURL || !fm.fileExists(atPath: firstURL.path) { return first }
        for n in 2..<1000 {
            let cand = "\(stem)-\(n).md"
            if !fm.fileExists(atPath: dir.appendingPathComponent(cand).path) { return cand }
        }
        return first
    }

    /// 重命名窗口 id 当前绑定的笔记(留在原文件夹;重名自动加 -N)。
    public func rename(_ id: Int, name: String) -> NoteDoc {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        let old = notePath(id)
        let oldRel = relativeMaybeNew(old.path, root: root) ?? old.lastPathComponent
        let parentRel = oldRel.split(separator: "/").dropLast().joined(separator: "/")
        let dir = parentRel.isEmpty ? root : root.appendingPathComponent(parentRel, isDirectory: true)
        let safe = Self.sanitizeName(name, fallback: noteName(id))
        let finalName = uniqueName(in: dir, stem: String(safe.dropLast(3)), current: old)
        let new = dir.appendingPathComponent(finalName)
        let fm = FileManager.default
        if new.standardizedFileURL != old.standardizedFileURL {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
                try? fm.moveItem(at: old, to: new)
            }
        }
        var map = loadNameMap()
        let newRel = parentRel.isEmpty ? finalName : "\(parentRel)/\(finalName)"
        // 其它绑定到旧文件的窗口跟着改
        for (k, v) in map where v == oldRel { map[k] = newRel }
        map[nameKey(id)] = newRel
        saveNameMap(map)
        return loadInner(id)
    }

    /// 「打开其他笔记」/ 侧栏点文件:把窗口 id 绑定到存储根内(含子文件夹)已有的 .md。
    public func setFile(_ id: Int, path: String) -> NoteDoc? {
        lock.lock()
        defer { lock.unlock() }
        guard let rel = relativeExisting(path, root: storageDir) else { return nil }
        var map = loadNameMap()
        map[nameKey(id)] = rel
        saveNameMap(map)
        return loadInner(id)
    }

    /// 就地新建空笔记(未命名.md / 未命名-N.md)并绑定到窗口 id。
    public func newInPlace(_ id: Int) -> NoteDoc {
        lock.lock()
        defer { lock.unlock() }
        let dir = storageDir
        let fm = FileManager.default
        var name = "未命名.md"
        if fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
            for n in 2..<100_000 where !fm.fileExists(atPath: dir.appendingPathComponent("未命名-\(n).md").path) {
                name = "未命名-\(n).md"
                break
            }
        }
        try? atomicWriteNote(Data(), to: dir.appendingPathComponent(name))
        var map = loadNameMap()
        map[nameKey(id)] = name
        saveNameMap(map)
        return loadInner(id)
    }

    /// 重命名目录树里任意 .md(含子文件夹,留在原文件夹)。同步更新绑定到它的窗口映射。返回新绝对路径。
    public func renameFile(path: String, name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        guard let rel = relativeExisting(path, root: root), let old = resolveMapped(rel, root: root) else { return nil }
        let parentRel = rel.split(separator: "/").dropLast().joined(separator: "/")
        let dir = old.deletingLastPathComponent()
        let safe = Self.sanitizeName(name, fallback: old.lastPathComponent)
        let finalName = uniqueName(in: dir, stem: String(safe.dropLast(3)), current: old)
        let new = dir.appendingPathComponent(finalName)
        if new.standardizedFileURL != old.standardizedFileURL {
            do { try FileManager.default.moveItem(at: old, to: new) } catch { return nil }
            let newRel = parentRel.isEmpty ? finalName : "\(parentRel)/\(finalName)"
            var map = loadNameMap()
            var changed = false
            for (k, v) in map where v == rel {
                map[k] = newRel
                changed = true
            }
            if changed { saveNameMap(map) }
        }
        return new.path
    }

    /// 删除(移到废纸篓)存储根内的一个 .md。
    public func delete(path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        guard let rel = relativeExisting(path, root: root), let u = resolveMapped(rel, root: root) else { return false }
        return (try? FileManager.default.trashItem(at: u, resultingItemURL: nil)) != nil
    }

    // MARK: - 目录树 / 搜索

    /// 存储根下全部 .md(跳过隐藏项、images/、空目录),目录在前,名称不区分大小写排序。
    public func tree() -> [NoteTreeNode] {
        Self.walkTree(storageDir, depth: 0)
    }

    private static func lowerLess(_ a: String, _ b: String) -> Bool {
        a.lowercased().unicodeScalars.lexicographicallyPrecedes(b.lowercased().unicodeScalars) { $0.value < $1.value }
    }

    private static func entries(_ dir: URL) -> [(name: String, url: URL, isDir: Bool)] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.compactMap { n in
            guard !n.hasPrefix(".") else { return nil }
            let u = dir.appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return nil }
            return (n, u, isDir.boolValue)
        }
    }

    static func walkTree(_ dir: URL, depth: Int) -> [NoteTreeNode] {
        guard depth < 16 else { return [] }
        var nodes: [NoteTreeNode] = []
        for e in entries(dir) {
            if e.isDir {
                guard e.name != "images" else { continue }
                let children = walkTree(e.url, depth: depth + 1)
                if !children.isEmpty { nodes.append(NoteTreeNode(name: e.name, path: e.url.path, dir: true, children: children)) }
            } else if e.url.pathExtension == "md" {
                nodes.append(NoteTreeNode(name: e.name, path: e.url.path, dir: false))
            }
        }
        return nodes.sorted { a, b in a.dir != b.dir ? a.dir : lowerLess(a.name, b.name) }
    }

    /// 全局搜索:递归、大小写不敏感;命中数降序取前 50;片段 = 首个命中行(trim,80 字截断加 …)。
    public func search(_ query: String) -> [NoteSearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var hits: [NoteSearchHit] = []
        func walk(_ dir: URL, _ depth: Int) {
            guard depth < 16 else { return }
            for e in Self.entries(dir) {
                if e.isDir {
                    if e.name != "images" { walk(e.url, depth + 1) }
                } else if e.url.pathExtension == "md" {
                    guard let d = try? Data(contentsOf: e.url), let content = String(data: d, encoding: .utf8) else { continue }
                    let count = Self.countOccurrences(of: q, in: content.lowercased())
                    guard count > 0 else { continue }
                    var snippet = ""
                    for raw in content.split(separator: "\n", omittingEmptySubsequences: false) {
                        var line = String(raw)
                        if line.hasSuffix("\r") { line.removeLast() }
                        if line.lowercased().contains(q) {
                            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            snippet = t.count > 80 ? String(t.prefix(80)) + "…" : t
                            break
                        }
                    }
                    hits.append(NoteSearchHit(name: e.name, path: e.url.path, count: count, snippet: snippet))
                }
            }
        }
        walk(storageDir, 0)
        hits.sort { a, b in a.count != b.count ? a.count > b.count : Self.lowerLess(a.name, b.name) }
        return Array(hits.prefix(50))
    }

    static func countOccurrences(of needle: String, in hay: String) -> Int {
        var n = 0
        var r = hay.startIndex..<hay.endIndex
        while let f = hay.range(of: needle, options: .literal, range: r) {
            n += 1
            r = f.upperBound..<hay.endIndex
        }
        return n
    }

    // MARK: - 图片

    /// 0.4.x 的 dataUrl 约定:按 mime 选扩展名(jpeg/gif/webp,其余 png)。
    public static func decodeDataURL(_ s: String) -> (data: Data, ext: String)? {
        guard let comma = s.firstIndex(of: ",") else { return nil }
        let mime = s[..<comma]
        let ext = mime.contains("jpeg") || mime.contains("jpg") ? "jpg" : mime.contains("gif") ? "gif" : mime.contains("webp") ? "webp" : "png"
        guard let d = Data(base64Encoded: String(s[s.index(after: comma)...]), options: .ignoreUnknownCharacters) else { return nil }
        return (d, ext)
    }

    /// 存到 `{存储根}/images/`,返回相对**笔记所在目录**的 markdown 路径(根目录笔记 = `images/x.png`,
    /// 子文件夹笔记 = `../images/x.png`)。
    public func saveImage(_ id: Int, data: Data, ext: String, notePath: String? = nil) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let root = storageDir
        let dir = root.appendingPathComponent("images", isDirectory: true)
        let seq = Self.imageSeq.next()
        let safeExt = ["png", "jpg", "gif", "webp"].contains(ext.lowercased()) ? ext.lowercased() : "png"
        let name = "\(stamp())-note\(max(id, 1))-\(seq).\(safeExt)"
        guard (try? atomicWriteNote(data, to: dir.appendingPathComponent(name))) != nil else { return nil }
        var depth = 0
        if let p = notePath, let rel = relativeMaybeNew(p, root: root) { depth = rel.split(separator: "/").count - 1 }
        return String(repeating: "../", count: depth) + "images/\(name)"
    }

    // MARK: - 窗口框架

    private func frameURL(_ id: Int) -> URL { metaDir.appendingPathComponent("floating_note_frame_\(max(id, 1)).json") }

    public func loadFrame(_ id: Int) -> NoteFrame? {
        lock.lock()
        defer { lock.unlock() }
        return loadFrameInner(id)
    }

    private func loadFrameInner(_ id: Int) -> NoteFrame? {
        guard let d = try? Data(contentsOf: frameURL(id)) else { return nil }
        return try? JSONDecoder().decode(NoteFrame.self, from: d)
    }

    private func saveFrameInner(_ id: Int, _ f: NoteFrame) {
        let tooSmall = f.collapsed ? (f.w < 200 || f.h < 30) : (f.w < 260 || f.h < 180)
        guard !tooSmall else { return }
        try? atomicWriteNote(Data(f.serdeJSON.utf8), to: frameURL(id))
    }

    /// 窗口移动/缩放上报:合并推断折叠态与展开尺寸(0.4.x frame_changed)。
    public func frameChanged(_ id: Int, x: Int, y: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        let prev = loadFrameInner(id)
        let collapsed = (prev?.collapsed ?? false) || h <= 90
        saveFrameInner(
            id,
            NoteFrame(
                x: x, y: y, w: w, h: h, collapsed: collapsed,
                expandedW: collapsed ? prev?.expandedW : w, expandedH: collapsed ? prev?.expandedH : h))
    }

    /// 折叠/展开时持久化 UI 态;x/y/w/h 沿用上次上报的框架(0.4.x save_ui_state)。
    public func saveUIState(_ id: Int, collapsed: Bool, expandedW: Int?, expandedH: Int?) {
        lock.lock()
        defer { lock.unlock() }
        let prev = loadFrameInner(id)
        let (x, y, w, h) =
            prev.map { ($0.x, $0.y, $0.w, $0.h) }
            ?? (60, 60, collapsed ? 280 : (expandedW ?? 560), collapsed ? 34 : (expandedH ?? 420))
        saveFrameInner(
            id,
            NoteFrame(
                x: x, y: y, w: w, h: h, collapsed: collapsed,
                expandedW: expandedW ?? prev?.expandedW, expandedH: expandedH ?? prev?.expandedH))
    }

    // MARK: - 联动

    /// note.createFromText:向窗口 1 今天绑定的笔记追加一段引用文本。返回写入的文件路径。
    @discardableResult
    public func appendText(_ text: String, source: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let path = notePath(1)
        let existing = Self.readText(path)
        let block = "> 来自\(source)\n\(text.trimmingTrailingWhitespace)\n"
        let next = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "# 悬浮笔记\n\n\(block)" : "\(existing.trimmingTrailingWhitespace)\n\n\(block)"
        try? atomicWriteNote(Data(next.utf8), to: path)
        return path.path
    }
}

extension String {
    /// Rust `trim_end()`
    public var trimmingTrailingWhitespace: String {
        var s = Substring(self)
        while let l = s.last, l.isWhitespace { s.removeLast() }
        return String(s)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var v: UInt64 = 0
    func next() -> UInt64 {
        lock.withLock {
            defer { v += 1 }
            return v
        }
    }
}

/// 原子写:同目录临时文件 + fsync + rename(与 PBoxModuleRuntime.atomicWrite 相同;NoteKit 不依赖运行时)。
public func atomicWriteNote(_ data: Data, to url: URL) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(getpid())-\(UInt32.random(in: 0...UInt32.max))")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let ok = data.withUnsafeBytes { raw -> Bool in
        var off = 0
        while off < raw.count {
            let n = Foundation.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            off += n
        }
        return fsync(fd) == 0
    }
    close(fd)
    guard ok, rename(tmp.path, url.path) == 0 else {
        unlink(tmp.path)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
