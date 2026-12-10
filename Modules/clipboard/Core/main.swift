import Foundation
import ImageIO
import PBoxModuleRuntime
import PBoxProto
import SQLite3
import UniformTypeIdentifiers
import Vision

// 宝盒模块:剪贴板历史(逻辑进程)。
// 「手」在壳(轮询采集 / 写入 / Cmd+V 回填),「脑」在这里:壳推 pb.changed(内容已读好,图片是临时文件)
// → 判重、入库(clipboard.sqlite WAL,表结构与 0.4.x 相同,两版共用同一份数据)、缩略图、可选 OCR、按保留策略裁剪。
// 与 0.4.x 的差别:缩略图用 ImageIO(不再 spawn sips),OCR 直接调 Vision(不再 spawn 边车)。

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

/// FNV-1a 64:文本去重指纹(与 0.4.x 逐位相同,老库的 thash 列直接可用)
func thash(_ s: String) -> Int64 {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 0x0000_0100_0000_01b3
    }
    return Int64(bitPattern: h)
}

func previewOf(_ kind: String, text: String?, path: String?) -> String {
    switch kind {
    case "text": String((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))
    case "files": (text ?? "").split(separator: "\n").map { $0.split(separator: "/").last.map(String.init) ?? String($0) }.joined(separator: ", ")
    case "image": path.flatMap { $0.split(separator: "/").last.map(String.init) } ?? "图片"
    default: ""
    }
}

/// 只索引前 800 字(小写)用于 LIKE 搜索
func buildSearch(_ text: String?, preview: String) -> String {
    let s = String((text ?? "").prefix(800))
    return (s.isEmpty ? preview : s).lowercased()
}

/// `/pic` `/url` 前缀过滤 → (附加 SQL 条件, 剩余关键词)
func parseFilter(_ q: String) -> (String, String) {
    let lower = q.lowercased()
    for (prefix, cond) in [
        ("/pic", " AND kind='image'"),
        ("/url", " AND kind='text' AND (search LIKE '%http%' OR search LIKE '%://%')"),
    ] where lower.hasPrefix(prefix) {
        let rest = q.dropFirst(prefix.count)
        if rest.isEmpty || rest.first == " " { return (cond, rest.trimmingCharacters(in: .whitespaces)) }
    }
    return ("", q)
}

/// 列表缩略图(长边 320px)。大图全量解码是历史列表卡顿的主因。
func makeThumb(_ src: String, to dest: URL) -> Bool {
    guard let isrc = CGImageSourceCreateWithURL(URL(fileURLWithPath: src) as CFURL, nil),
        let img = CGImageSourceCreateThumbnailAtIndex(
            isrc, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 320,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary),
        let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(out, img, nil)
    return CGImageDestinationFinalize(out)
}

/// 图内文字识别(离线,中英)
func recognizeText(_ path: String) -> String {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = true
    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    let handler = VNImageRequestHandler(url: URL(fileURLWithPath: path))
    guard (try? handler.perform([req])) != nil else { return "" }
    return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

actor ClipDB {
    nonisolated(unsafe) private var db: OpaquePointer?
    let dataDir: URL
    let imagesDir: URL
    private var settings: JSONValue
    private var ingestSeq = 1

    init(dataDir: URL, settings: JSONValue) {
        self.dataDir = dataDir
        imagesDir = dataDir.appendingPathComponent("images", isDirectory: true)
        self.settings = settings
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        sqlite3_open(dataDir.appendingPathComponent("clipboard.sqlite").path, &db)
        sqlite3_busy_timeout(db, 3000)  // 0.4.x 可能同时开着同一个库
        Self.exec(db, "PRAGMA journal_mode=WAL")
        Self.exec(db, """
            CREATE TABLE IF NOT EXISTS entries (
                id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, text TEXT, path TEXT, preview TEXT NOT NULL,
                search TEXT, source TEXT, source_bundle TEXT, icon_path TEXT, thumb TEXT, ocr_text TEXT,
                pinned INTEGER NOT NULL DEFAULT 0, ts INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_ts ON entries(pinned DESC, ts DESC);
            """)
        // 老库补列(「列已存在」错误忽略)
        for col in ["search TEXT", "source TEXT", "source_bundle TEXT", "icon_path TEXT", "thumb TEXT", "ocr_text TEXT", "thash INTEGER"] {
            Self.exec(db, "ALTER TABLE entries ADD COLUMN \(col)")
        }
        Self.exec(db, "CREATE INDEX IF NOT EXISTS idx_dedup ON entries(kind, thash)")
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    static func exec(_ db: OpaquePointer?, _ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 绑定参数执行;每行的列为 Int64 / String / nil
    @discardableResult
    private func run(_ sql: String, _ args: [Any?] = []) -> [[Any?]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as Bool: sqlite3_bind_int64(stmt, idx, v ? 1 : 0)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        var rows: [[Any?]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [Any?] = []
            for c in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_NULL: row.append(nil)
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(stmt, c)))
                default: row.append(sqlite3_column_int64(stmt, c))
                }
            }
            rows.append(row)
        }
        return rows
    }

    private var changes: Int { Int(sqlite3_changes(db)) }
    private var lastID: Int64 { sqlite3_last_insert_rowid(db) }

    private func count(_ sql: String) -> Int { Int(run(sql).first?.first as? Int64 ?? 0) }

    // MARK: - 设置

    func setSettings(_ s: JSONValue) { settings = s }

    private var own: JSONValue? { settings["moduleSettings"]?["clipboard"] }
    var ocrEnabled: Bool { own?["ocr"]?.boolValue ?? false }

    /// (保留天数, 条数上限)。按设置(默认 7 天 / 5000 条);「永久」也有 5 万条硬上限(LIKE 全扫不能无限长)
    var retention: (days: Int, max: Int) {
        let days = Int(own?["retentionDays"]?.intValue ?? 7)
        return days <= 0 ? (0, 50_000) : (days, 5000)
    }

    // MARK: - 旧库收编(0.2.7:$A/clipboard.sqlite + clip_images/)

    func adoptLegacy() {
        let marker = dataDir.appendingPathComponent(".legacy_adopted")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: marker.path) else { return }
        let appData = dataDir.deletingLastPathComponent().deletingLastPathComponent()
        let legacy = appData.appendingPathComponent("clipboard.sqlite")
        guard fm.fileExists(atPath: legacy.path) else {
            try? Data("no-legacy".utf8).write(to: marker)
            return
        }
        guard Self.exec(db, "ATTACH DATABASE '\(legacy.path.replacingOccurrences(of: "'", with: "''"))' AS legacy") else { return }
        run("""
            INSERT INTO entries (kind, text, path, preview, search, source, source_bundle, ocr_text, pinned, ts)
            SELECT kind, text, path, preview, search, source, source_bundle, ocr_text, pinned, ts
            FROM legacy.entries WHERE ts NOT IN (SELECT ts FROM entries)
            """)
        let imported = changes
        // 图片复制进模块目录并改写路径(旧文件保留,防止回退 0.2.7 丢图)
        for row in run("SELECT id, path FROM entries WHERE kind='image' AND path LIKE '%clip_images%'") {
            guard let id = row[0] as? Int64, let old = row[1] as? String else { continue }
            let dest = imagesDir.appendingPathComponent((old as NSString).lastPathComponent)
            if !fm.fileExists(atPath: dest.path) && (try? fm.copyItem(atPath: old, toPath: dest.path)) == nil { continue }
            run("UPDATE entries SET path=? WHERE id=?", [dest.path, id])
        }
        // 图标:旧库无 icon_path,按 source_bundle 指向共享缓存
        let icons = appData.appendingPathComponent("app_icons")
        for row in run("SELECT DISTINCT source_bundle FROM entries WHERE source_bundle IS NOT NULL AND icon_path IS NULL") {
            guard let b = row[0] as? String else { continue }
            let p = icons.appendingPathComponent("\(b).png").path
            if fm.fileExists(atPath: p) { run("UPDATE entries SET icon_path=? WHERE source_bundle=? AND icon_path IS NULL", [p, b]) }
        }
        Self.exec(db, "DETACH DATABASE legacy")
        try? Data("imported:\(imported)".utf8).write(to: marker)
        FileHandle.standardError.write(Data("[clipboard] 旧库收编完成:\(imported) 条\n".utf8))
    }

    // MARK: - 入库

    /// 返回需要后台补做的图片(新条目 id, 原图路径);nil = 不是新图片
    func ingest(_ p: JSONValue) -> (id: Int64, path: String, ts: Int64)? {
        let kind = p["kind"]?.stringValue ?? ""
        guard ["text", "image", "files"].contains(kind) else { return nil }
        let text = p["text"]?.stringValue
        let source = p["source"]?.stringValue
        let bundle = p["sourceBundle"]?.stringValue
        let icon = p["iconPath"]?.stringValue
        let ts = nowMs()
        var path: String?
        if kind == "image" {
            // 壳写的临时文件挪进 images/
            guard let tmp = p["imagePath"]?.stringValue else { return nil }
            let dest = imagesDir.appendingPathComponent("clip_\(ts).png")
            let fm = FileManager.default
            if (try? fm.moveItem(atPath: tmp, toPath: dest.path)) == nil {
                guard (try? fm.copyItem(atPath: tmp, toPath: dest.path)) != nil else { return nil }
                try? fm.removeItem(atPath: tmp)
            }
            path = dest.path
        }
        defer {
            ingestSeq += 1
            if ingestSeq % 16 == 0 { prune() }  // 裁剪按次数节流(启动时另有一趟兜底)
        }
        // 判重:同类同内容只刷新时间(顶到最前)。图片不判重。(kind, thash) 索引点查 + 全文复核
        if kind != "image" {
            let h = thash(text ?? "")
            if let id = run("SELECT id FROM entries WHERE kind=? AND thash=? AND text=? LIMIT 1", [kind, h, text]).first?.first as? Int64 {
                run("UPDATE entries SET ts=?, source=?, source_bundle=?, icon_path=? WHERE id=?", [ts, source, bundle, icon, id])
                return nil
            }
        }
        let preview = previewOf(kind, text: text, path: path)
        run(
            """
            INSERT INTO entries (kind, text, path, thumb, preview, search, source, source_bundle, icon_path, thash, pinned, ts)
            VALUES (?,?,?,NULL,?,?,?,?,?,?,0,?)
            """, [kind, text, path, preview, buildSearch(text, preview: preview), source, bundle, icon, thash(text ?? ""), ts])
        if kind == "image", let path { return (lastID, path, ts) }
        return nil
    }

    /// 缩略图写库;条目已被裁剪则回收孤儿文件
    func setThumb(_ id: Int64, _ thumb: String) {
        run("UPDATE entries SET thumb=? WHERE id=?", [thumb, id])
        if changes == 0 { try? FileManager.default.removeItem(atPath: thumb) }
    }

    func setOCR(_ id: Int64, _ text: String) {
        let oneLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        run(
            "UPDATE entries SET ocr_text=?, preview=?, search=? WHERE id=?",
            [text, String(oneLine.prefix(140)), String(oneLine.prefix(800)).lowercased(), id])
    }

    // MARK: - 裁剪 / 删除

    func prune() {
        let (days, max) = retention
        if days > 0 { deleteWhere("pinned=0 AND ts < \(nowMs() - Int64(days) * 86_400_000)") }
        let extra = run("SELECT id FROM entries WHERE pinned=0 ORDER BY ts DESC LIMIT -1 OFFSET ?", [max]).compactMap { $0[0] as? Int64 }
        if !extra.isEmpty { deleteWhere("id IN (\(extra.map(String.init).joined(separator: ",")))") }
    }

    /// cond 只由内部数字拼成,无注入面
    private func deleteWhere(_ cond: String) {
        for row in run("SELECT path, thumb FROM entries WHERE \(cond)") {
            for case let f as String in row { try? FileManager.default.removeItem(atPath: f) }
        }
        run("DELETE FROM entries WHERE \(cond)")
    }

    func delete(_ id: Int64) { deleteWhere("id=\(id)") }
    func clear() { deleteWhere("pinned=0") }

    func purge(_ scope: String) -> Int {
        if scope == "all" {
            deleteWhere("1=1")
        } else if let days = ["1d": 1, "7d": 7, "30d": 30, "365d": 365][scope] {
            deleteWhere("pinned=0 AND ts < \(nowMs() - Int64(days) * 86_400_000)")
        }
        return count("SELECT COUNT(*) FROM entries")
    }

    func pin(_ id: Int64, _ on: Bool) { run("UPDATE entries SET pinned=? WHERE id=?", [on, id]) }
    func touch(_ id: Int64) { run("UPDATE entries SET ts=? WHERE id=?", [nowMs(), id]) }

    // MARK: - 查询

    func list(_ p: ClipListParams) -> [ClipEntry] {
        let (cond, rest) = parseFilter((p.query ?? "").trimmingCharacters(in: .whitespaces))
        let q = rest.trimmingCharacters(in: .whitespaces).lowercased()
        let limit = min(max(p.limit ?? 80, 1), 500)
        return run(
            """
            SELECT id,kind,path,thumb,preview,source,icon_path,pinned,ts FROM entries
            WHERE (?1 = '' OR search LIKE '%' || ?1 || '%')\(cond)
            ORDER BY pinned DESC, ts DESC LIMIT ?2 OFFSET ?3
            """, [q, limit, max(p.offset ?? 0, 0)]
        ).map { r in
            ClipEntry(
                id: r[0] as? Int64 ?? 0, kind: r[1] as? String ?? "text", path: r[2] as? String, thumbPath: r[3] as? String,
                preview: r[4] as? String ?? "", source: r[5] as? String, iconPath: r[6] as? String, pinned: (r[7] as? Int64 ?? 0) != 0,
                ts: r[8] as? Int64 ?? 0)
        }
    }

    /// copy/paste 用:完整内容
    func full(_ id: Int64) -> (kind: String, text: String?, path: String?)? {
        guard let r = run("SELECT kind, text, path FROM entries WHERE id=?", [id]).first else { return nil }
        return (r[0] as? String ?? "text", r[1] as? String, r[2] as? String)
    }

    func detail(_ id: Int64) -> ClipDetail? {
        guard let r = run("SELECT id, kind, text, path, ocr_text, source, ts FROM entries WHERE id=?", [id]).first else { return nil }
        let text = r[2] as? String
        return ClipDetail(
            id: r[0] as? Int64 ?? id, kind: r[1] as? String ?? "text", text: text.map { String($0.prefix(20_000)) }, path: r[3] as? String,
            ocrText: r[4] as? String, source: r[5] as? String, ts: r[6] as? Int64 ?? 0, chars: text?.count ?? 0)
    }

    func stats() -> ClipStats {
        ClipStats(
            total: count("SELECT COUNT(*) FROM entries"), images: count("SELECT COUNT(*) FROM entries WHERE kind='image'"),
            retentionDays: retention.days)
    }

    // MARK: - 启动后台补齐

    func missingHashes() -> [(Int64, String)] {
        run("SELECT id, COALESCE(text,'') FROM entries WHERE thash IS NULL AND kind!='image'").compactMap { r in
            (r[0] as? Int64).map { ($0, r[1] as? String ?? "") }
        }
    }

    func setHashes(_ rows: ArraySlice<(Int64, String)>) {
        Self.exec(db, "BEGIN")
        for (id, text) in rows { run("UPDATE entries SET thash=? WHERE id=?", [thash(text), id]) }
        Self.exec(db, "COMMIT")
    }

    func missingThumbs() -> [(id: Int64, path: String, ts: Int64)] {
        run("SELECT id, path, ts FROM entries WHERE kind='image' AND thumb IS NULL AND path IS NOT NULL").compactMap { r in
            guard let id = r[0] as? Int64, let p = r[1] as? String else { return nil }
            return (id, p, r[2] as? Int64 ?? id)
        }
    }
}

/// 新图片入库后的后台活:缩略图 + 可选 OCR,完成各广播一次刷新
func postProcessImage(_ db: ClipDB, _ host: HostLink, id: Int64, path: String, ts: Int64, ocr: Bool) {
    Task.detached(priority: .utility) {
        let thumb = db.imagesDir.appendingPathComponent("thumb_\(ts).png")
        if makeThumb(path, to: thumb) {
            await db.setThumb(id, thumb.path)
            host.emit("changed")
        }
        if ocr {
            let text = recognizeText(path).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                await db.setOCR(id, text)
                host.emit("changed")
            }
        }
    }
}

/// 写系统剪贴板(历史自身的写入,壳会跳过这次采集)+ 刷新时间戳
func copyToPasteboard(_ db: ClipDB, _ host: HostLink, _ id: Int64) async throws -> Bool {
    guard let e = await db.full(id) else { return false }
    _ = try await host.call(
        "host.pasteboard.write",
        ["kind": .string(e.kind), "text": e.text.map(JSONValue.string) ?? .null, "path": e.path.map(JSONValue.string) ?? .null])
    await db.touch(id)
    return true
}

ModuleRuntime.run(id: "clipboard", version: "1.0.1") { ctx in
    let db = ClipDB(dataDir: ctx.dataDirectory, settings: ctx.hello.settings)
    await db.adoptLegacy()
    let host = ctx.host

    // 启动兜底:裁剪 → 老条目补文本指纹 → 老图片补缩略图(逐张限速,不与前台采集争 IO)
    Task.detached(priority: .background) {
        await db.prune()
        let rows = await db.missingHashes()
        for i in stride(from: 0, to: rows.count, by: 500) {
            await db.setHashes(rows[i..<min(i + 500, rows.count)])
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !rows.isEmpty { host.log("文本指纹回填 \(rows.count) 条") }
        var done = 0
        for t in await db.missingThumbs() {
            let dest = db.imagesDir.appendingPathComponent("thumb_\(t.ts).png")
            if makeThumb(t.path, to: dest) {
                await db.setThumb(t.id, dest.path)
                done += 1
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        if done > 0 {
            host.log("缩略图回填 \(done) 张")
            host.emit("changed")
        }
    }

    var r = Router()
    r.on("pb.changed") { p, h in
        if let img = await db.ingest(p) {
            postProcessImage(db, h, id: img.id, path: img.path, ts: img.ts, ocr: await db.ocrEnabled)
        }
        h.emit("changed")
        return .null
    }
    r.on("clip.list", params: ClipListParams.self) { p, _ in await db.list(p) }
    r.on("clip.get", params: ClipID.self) { p, _ in
        guard let d = await db.detail(p.id) else { throw RPCError(RPC.invalidParams, "条目不存在") }
        return d
    }
    r.on("clip.copy", params: ClipID.self) { p, h in try await copyToPasteboard(db, h, p.id) }
    r.on("clip.paste", params: ClipID.self) { p, h in
        // 写剪贴板 → 壳隐藏历史窗、激活原 App、发 Cmd+V
        if try await copyToPasteboard(db, h, p.id) { _ = try await h.call("host.pasteboard.pasteInto") }
        return true
    }
    r.on("clip.pin", params: ClipPin.self) { p, h in
        await db.pin(p.id, p.pinned)
        h.emit("changed")
        return true
    }
    r.on("clip.delete", params: ClipID.self) { p, h in
        await db.delete(p.id)
        h.emit("changed")
        return true
    }
    r.on("clip.clear") { _, h in
        await db.clear()
        h.emit("changed")
        return .null
    }
    r.on("clip.purge", params: ClipPurge.self) { p, h in
        let remain = await db.purge(p.scope)
        h.emit("changed")
        return remain
    }
    r.on("clip.stats") { _, _ in try JSONValue(encoding: await db.stats()) }
    // 联动服务:其他模块写入一条文本历史(如截图 OCR 结果)
    r.on("clip.putText") { p, h in
        let text = p["text"]?.stringValue ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RPCError(RPC.invalidParams, "空文本") }
        _ = await db.ingest(["kind": "text", "text": .string(text), "source": p["source"] ?? .null])
        h.emit("changed")
        return .null
    }
    r.on("mod.settingsChanged") { p, _ in
        await db.setSettings(p)
        return .null
    }
    r.on("mod.wake") { _, _ in .null }
    return r
}
