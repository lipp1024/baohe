import Foundation
import Testing

@testable import NoteKit

/// 夹具按 0.4.x `modules/note/core/src/note.rs` 的写法构造:serde pretty 的 note_names.json、
/// serde 紧凑的 floating_note_frame_{id}.json(老版本还可能没有 expandedW/H 字段)。
@Suite("悬浮笔记存储(与 0.4.x 互读)")
struct NoteStoreTests {
    let root: URL
    let store: NoteStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("notekit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = NoteStore(dataDir: root)
        // 固定在 2026-12-10 09:30:00(本地时区)
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute, c.second) = (2026, 12, 10, 9, 30, 0)
        let fixed = Calendar(identifier: .gregorian).date(from: c)!
        store.clock = { fixed }
    }

    var notes: URL { root.appendingPathComponent("notes") }

    func write(_ rel: String, _ text: String) throws {
        let u = notes.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    func read(_ rel: String) -> String? {
        (try? Data(contentsOf: notes.appendingPathComponent(rel))).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: 读 0.4.x 写的数据

    @Test func readsLegacyNameMapAndFrame() throws {
        // serde_json::to_string_pretty(HashMap) 的真实输出样式
        try write("note_names.json", "{\n  \"2026-12-10:1\": \"会议记录.md\",\n  \"2026-12-09:1\": \"昨天.md\"\n}")
        try write("会议记录.md", "# 会议\n\n- [ ] 写周报\n")
        try write("floating_note_frame_1.json", #"{"x":120,"y":80,"w":1120,"h":840,"collapsed":false,"expandedW":1120,"expandedH":840}"#)
        let doc = store.load(1)
        #expect(doc.title == "会议记录.md")
        #expect(doc.markdown == "# 会议\n\n- [ ] 写周报\n")
        #expect(doc.path == notes.appendingPathComponent("会议记录.md").path)
        #expect(doc.expandedW == 1120 && doc.expandedH == 840 && !doc.collapsed)
        let f = try #require(store.loadFrame(1))
        #expect(f == NoteFrame(x: 120, y: 80, w: 1120, h: 840, collapsed: false, expandedW: 1120, expandedH: 840))
    }

    @Test func readsOldFrameWithoutOptionalFields() throws {
        try write("floating_note_frame_2.json", #"{"x":-1800,"y":40,"w":560,"h":420}"#)
        let f = try #require(store.loadFrame(2))
        #expect(f.x == -1800 && !f.collapsed && f.expandedW == nil)
    }

    @Test func defaultFileNameIsDateNoteId() {
        let doc = store.load(3)
        #expect(doc.title == "2026-12-10-note3.md")
        #expect(doc.markdown == "")
        #expect(store.load(0).title == "2026-12-10-note1.md", "id 下限 1(Rust id.max(1))")
    }

    // MARK: 写出的字节与 serde 一致

    @Test func frameFileIsSerdeCompactBytes() throws {
        store.frameChanged(1, x: 100, y: 200, w: 1120, h: 840)
        #expect(read("floating_note_frame_1.json") == #"{"x":100,"y":200,"w":1120,"h":840,"collapsed":false,"expandedW":1120,"expandedH":840}"#)
        // 折叠(h <= 90):展开尺寸沿用上次
        store.frameChanged(1, x: 100, y: 200, w: 560, h: 68)
        #expect(read("floating_note_frame_1.json") == #"{"x":100,"y":200,"w":560,"h":68,"collapsed":true,"expandedW":1120,"expandedH":840}"#)
        // 太小不写
        store.frameChanged(2, x: 0, y: 0, w: 100, h: 100)
        #expect(read("floating_note_frame_2.json") == nil)
    }

    @Test func saveUIStateFallbackWithoutFrame() throws {
        store.saveUIState(4, collapsed: true, expandedW: 600, expandedH: 400)
        #expect(read("floating_note_frame_4.json") == #"{"x":60,"y":60,"w":280,"h":34,"collapsed":true,"expandedW":600,"expandedH":400}"#)
        // 展开但框架仍是 280×34:按 Rust 的最小尺寸校验不写(等窗口真正展开后的 frameChanged 再写)
        store.saveUIState(4, collapsed: false, expandedW: nil, expandedH: nil)
        #expect(read("floating_note_frame_4.json")!.contains("\"collapsed\":true"))
        store.frameChanged(4, x: 60, y: 60, w: 1200, h: 800)
        store.saveUIState(4, collapsed: false, expandedW: nil, expandedH: nil)
        #expect(read("floating_note_frame_4.json") == #"{"x":60,"y":60,"w":1200,"h":800,"collapsed":false,"expandedW":600,"expandedH":400}"#)
    }

    @Test func nameMapIsSerdePretty() throws {
        try write("2026-12-10-note1.md", "hello")
        let doc = store.rename(1, name: "新名字")
        #expect(doc.title == "新名字.md")
        #expect(doc.markdown == "hello")
        #expect(read("note_names.json") == "{\n  \"2026-12-10:1\": \"新名字.md\"\n}")
        #expect(read("2026-12-10-note1.md") == nil)
        #expect(NoteStore.serdePretty([:]) == "{}")
        #expect(NoteStore.jsonString("a\"b\\c\n\u{1}/中") == "\"a\\\"b\\\\c\\n\\u0001/中\"")
    }

    @Test func renameConflictAddsSuffix() throws {
        try write("a.md", "A")
        try write("2026-12-10-note1.md", "1")
        let doc = store.rename(1, name: "a.md")
        #expect(doc.title == "a-2.md")
        #expect(read("a.md") == "A")
    }

    @Test(arguments: [
        ("a/b:c", "a-b-c.md"),
        ("  .hidden.md.md ", "hidden.md"),
        ("", "fallback.md"),
        ("x\ty", "x-y.md"),
        ("多   空格  ", "多 空格.md"),
        ("...", "fallback.md"),
        ("问号?星号*", "问号-星号-.md"),
    ])
    func sanitize(_ input: String, _ expected: String) {
        #expect(NoteStore.sanitizeName(input, fallback: "fallback.md") == expected)
    }

    // MARK: 子文件夹(修 0.4.x 打不开 / 改不了名)

    @Test func subfolderNotesOpenAndRename() throws {
        try write("项目/计划.md", "plan")
        let p = notes.appendingPathComponent("项目/计划.md").path
        let doc = try #require(store.setFile(2, path: p), "0.4.x 这里返回 None")
        #expect(doc.markdown == "plan")
        #expect(read("note_names.json")!.contains("\"项目/计划.md\""))
        // 改名留在原文件夹
        let renamed = try #require(store.renameFile(path: p, name: "计划v2"))
        #expect(renamed == notes.appendingPathComponent("项目/计划v2.md").path)
        #expect(read("项目/计划v2.md") == "plan")
        // 绑定它的窗口映射跟着改
        #expect(store.load(2).title == "计划v2.md")
        // 窗口标题改名也留在子文件夹
        let d2 = store.rename(2, name: "终稿")
        #expect(d2.path == notes.appendingPathComponent("项目/终稿.md").path)
        #expect(store.write(path: d2.path, markdown: "v3"))
        #expect(read("项目/终稿.md") == "v3")
    }

    @Test func traversalRejected() throws {
        let outside = root.appendingPathComponent("outside.md")
        try Data("x".utf8).write(to: outside)
        try write("a.md", "a")
        #expect(store.setFile(1, path: outside.path) == nil)
        #expect(store.setFile(1, path: notes.appendingPathComponent("../outside.md").path) == nil)
        #expect(store.renameFile(path: outside.path, name: "y") == nil)
        #expect(!store.delete(path: outside.path))
        #expect(!store.write(path: outside.path, markdown: "pwn"))
        #expect(!store.write(path: notes.appendingPathComponent("a.txt").path, markdown: "x"))
        #expect(store.read(path: notes.appendingPathComponent("a.md").path) == "a")
        // 映射被手改成越界路径 → 回退默认名
        try write("note_names.json", "{\n  \"2026-12-10:1\": \"../outside.md\"\n}")
        #expect(store.load(1).title == "2026-12-10-note1.md")
    }

    @Test func openedFileStillWritableAfterSaveDirChange() throws {
        let doc = store.load(1)
        store.saveDir = root.appendingPathComponent("新目录").path
        #expect(store.write(path: doc.path, markdown: "仍能写回"))
        #expect(read("2026-12-10-note1.md") == "仍能写回")
        #expect(!store.write(path: root.appendingPathComponent("别处.md").path, markdown: "x"))
    }

    @Test func customSaveDir() throws {
        let custom = root.appendingPathComponent("我的笔记", isDirectory: true)
        store.saveDir = custom.path
        let doc = store.load(1)
        #expect(doc.path == custom.appendingPathComponent("2026-12-10-note1.md").path)
        store.frameChanged(1, x: 1, y: 2, w: 600, h: 400)
        #expect(read("floating_note_frame_1.json") != nil, "元数据始终在 notes/")
    }

    // MARK: 树 / 搜索 / 图片 / 联动

    @Test func treeOrderAndFilters() throws {
        try write("b.md", "")
        try write("A.md", "")
        try write("z/c.md", "")
        try write("images/x.md", "")
        try write(".hidden/y.md", "")
        try write("空目录/readme.txt", "")
        try write("note_names.json", "{}")
        let t = store.tree()
        #expect(t.map(\.name) == ["z", "A.md", "b.md"])
        #expect(t[0].dir && t[0].children.map(\.name) == ["c.md"])
        // children 为空不输出(serde skip_serializing_if)
        let json = String(decoding: try JSONEncoder().encode(t[1]), as: UTF8.self)
        #expect(!json.contains("children"))
    }

    @Test func searchCountsSnippetAndOrder() throws {
        try write("one.md", "Apple\napple pie\n")
        try write("two.md", "x apple\n" + String(repeating: "长", count: 100) + "APPLE\n" + "apple apple")
        try write("sub/three.md", "nothing")
        let hits = store.search("  APPLE ")
        #expect(hits.map(\.name) == ["two.md", "one.md"])
        #expect(hits[0].count == 4 && hits[1].count == 2)
        #expect(hits[1].snippet == "Apple")
        #expect(store.search("长长").first?.snippet == String(repeating: "长", count: 80) + "…")
        #expect(store.search("   ").isEmpty)
    }

    @Test func imageNamingAndRelativePath() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let rel = try #require(store.saveImage(2, data: png, ext: "png"))
        #expect(rel.hasPrefix("images/2026-12-10-093000-note2-") && rel.hasSuffix(".png"))
        #expect(FileManager.default.fileExists(atPath: notes.appendingPathComponent(rel).path))
        let sub = try #require(store.saveImage(1, data: png, ext: "jpg", notePath: notes.appendingPathComponent("项目/a.md").path))
        #expect(sub.hasPrefix("../images/2026-12-10-093000-note1-") && sub.hasSuffix(".jpg"))
        let decoded = try #require(NoteStore.decodeDataURL("data:image/jpeg;base64," + png.base64EncodedString()))
        #expect(decoded.ext == "jpg" && decoded.data == png)
    }

    @Test func appendTextMatchesLegacy() throws {
        store.appendText("2026-12-10 初十\n- [ ] 开会\n\n", source: "万年历")
        #expect(read("2026-12-10-note1.md") == "# 悬浮笔记\n\n> 来自万年历\n2026-12-10 初十\n- [ ] 开会\n")
        store.appendText("第二段", source: "暂存柜")
        #expect(read("2026-12-10-note1.md") == "# 悬浮笔记\n\n> 来自万年历\n2026-12-10 初十\n- [ ] 开会\n\n> 来自暂存柜\n第二段\n")
    }

    @Test func newInPlaceUnique() throws {
        let a = store.newInPlace(1)
        #expect(a.title == "未命名.md")
        let b = store.newInPlace(2)
        #expect(b.title == "未命名-2.md")
        #expect(store.load(2).title == "未命名-2.md")
    }

    @Test func nonUTF8IsReadLossyNotEmpty() throws {
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data([0x61, 0xFF, 0x62]).write(to: notes.appendingPathComponent("2026-12-10-note1.md"))
        #expect(store.load(1).markdown.hasPrefix("a"))
    }
}
