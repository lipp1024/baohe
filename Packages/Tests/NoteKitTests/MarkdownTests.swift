import Foundation
import Testing

@testable import NoteKit

func line(_ s: String, fence: MDFence? = nil) -> MDLine {
    MarkdownDocument.makeLine(s as NSString, at: 0, fenceIn: fence)
}

func r(_ loc: Int, _ len: Int) -> NSRange { NSRange(location: loc, length: len) }

@Suite("Markdown 样式器")
struct MarkdownTests {
    @Test func headingMarkersHiddenOnlyWhenInactive() {
        let l = line("## 标题")
        #expect(l.kind == .heading(level: 2))
        #expect(MarkdownPresentation.hiddenRanges(for: l, active: false) == [r(0, 3)])
        #expect(MarkdownPresentation.hiddenRanges(for: l, active: true).isEmpty)
        let runs = MarkdownPresentation.runs(for: l, active: true)
        #expect(runs.first?.traits == .marker && runs.first?.range == r(0, 3))
        // 结尾的闭合 #
        #expect(MarkdownPresentation.hiddenRanges(for: line("# T ##"), active: false) == [r(0, 2), r(3, 3)])
        #expect(line("#没空格").kind == .paragraph)
    }

    @Test func boldItalicStrikeCode() {
        let l = line("a **b** *c* ~~d~~ `e`")
        let hidden = MarkdownPresentation.hiddenRanges(for: l, active: false)
        #expect(hidden == [r(2, 2), r(5, 2), r(8, 1), r(10, 1), r(12, 2), r(15, 2), r(18, 1), r(20, 1)])
        let runs = MarkdownPresentation.runs(for: l, active: false)
        func traits(at i: Int) -> MDTraits { runs.first { NSLocationInRange(i, $0.range) }!.traits }
        #expect(traits(at: 4) == .bold)
        #expect(traits(at: 9) == .italic)
        #expect(traits(at: 14) == .strike)
        #expect(traits(at: 19) == .code)
        let bi = line("***x***")
        #expect(MarkdownPresentation.runs(for: bi, active: false).first { $0.range.location == 3 }?.traits == [.bold, .italic])
    }

    @Test func codeSpanProtectsEmphasisAndNested() {
        let l = line("`*x*` *y* **a *b* c**")
        let runs = MarkdownPresentation.runs(for: l, active: false)
        func traits(at i: Int) -> MDTraits { runs.first { NSLocationInRange(i, $0.range) }!.traits }
        #expect(traits(at: 2) == .code)
        #expect(traits(at: 7) == .italic)
        #expect(traits(at: 12) == .bold)
        #expect(traits(at: 15) == [.bold, .italic])
        #expect(line("snake_case_name").spans.isEmpty, "词内下划线不是强调")
        #expect(line("2 * 3 * 4").spans.isEmpty)
    }

    @Test func linksAndAutolinks() {
        let l = line("看 [文档](https://a.com/x) 和 https://b.cn/y。")
        #expect(MarkdownPresentation.hiddenRanges(for: l, active: false) == [r(2, 1), r(5, 18)])
        let links = l.spans.compactMap { s -> (NSRange, String)? in
            if case .link(let u) = s.kind { return (s.range, u) }
            return nil
        }
        #expect(links.map(\.1) == ["https://a.com/x", "https://b.cn/y"])
        #expect(links[0].0 == r(3, 2))
        #expect((l.spans.isEmpty ? "" : "ok") == "ok")
        // 链接网址里的 * 不当强调
        #expect(!line("[a](http://x.com/*y*)").spans.contains { $0.kind == .italic })
    }

    @Test func taskAndListItems() {
        let t = line("- [ ] 买菜")
        #expect(t.kind == .bullet(indent: 0, task: true, checked: false))
        let runs = MarkdownPresentation.runs(for: t, active: false)
        #expect(runs[0] == MDRun(range: r(0, 2), traits: .hidden, link: nil))
        #expect(runs[1] == MDRun(range: r(2, 3), traits: .checkbox, link: nil))
        let done = line("  * [x] 完成")
        #expect(done.kind == .bullet(indent: 1, task: true, checked: true))
        #expect(MarkdownPresentation.runs(for: done, active: false).contains { $0.traits == [.checkbox, .checked] })
        let b = line("- 普通")
        #expect(MarkdownPresentation.runs(for: b, active: false).first?.traits == .bullet)
        #expect(MarkdownPresentation.runs(for: b, active: true).first?.traits == .marker)
        #expect(line("12. 第十二").kind == .ordered(indent: 0, number: 12, task: false, checked: false))
        #expect(line("1) [x] 好").kind == .ordered(indent: 0, number: 1, task: true, checked: true))
        #expect(line("---").kind == .hr)
        #expect(line("- - -").kind == .hr)
        #expect(line("-不是列表").kind == .paragraph)
        #expect(line("> > 引用").kind == .quote(depth: 2))
    }

    @Test func imageLine() {
        let l = line("![截图](images/2026-12-10-093000-note1-0.png)")
        #expect(l.kind == .image(alt: "截图", src: "images/2026-12-10-093000-note1-0.png"))
        #expect(MarkdownPresentation.hiddenRanges(for: l, active: false) == [r(0, l.length)])
        #expect(MarkdownPresentation.hiddenRanges(for: l, active: false, imageAvailable: false) == [r(0, 2), r(4, l.length - 4)])
    }

    @Test func fencedCodeBlock() {
        let doc = MarkdownDocument(text: "前\n```swift\nlet **a** = 1\n\n```\n后" as NSString)
        #expect(doc.lines.map(\.kind) == [.paragraph, .fenceOpen(lang: "swift"), .code, .code, .fenceClose, .paragraph])
        #expect(doc.lines[2].spans.isEmpty, "代码块里不解析强调")
        #expect(doc.blockLines(at: 3) == 1...4)
        #expect(doc.blockLines(at: 0) == 0...0)
        #expect(doc.activeLines(for: r(doc.lines[2].start + 1, 0)) == 1...4)
        #expect(doc.fenceIsClosed(openAt: 1))
        let open = MarkdownDocument(text: "```\nx" as NSString)
        #expect(!open.fenceIsClosed(openAt: 0))
        // ~~~ 不会被 ``` 关闭
        let t = MarkdownDocument(text: "~~~\n```\n~~~" as NSString)
        #expect(t.lines.map(\.kind) == [.fenceOpen(lang: ""), .code, .fenceClose])
    }

    @Test func utf16OffsetsWithCJKAndEmoji() {
        let s = "## 你好😀 **粗**"
        let l = line(s)
        let ns = s as NSString
        let bold = l.spans.first { $0.kind == .bold }!.range
        #expect(ns.substring(with: bold) == "粗")
        #expect(l.length == ns.length)
    }

    @Test func crlfLines() {
        let doc = MarkdownDocument(text: "a\r\n# b\r\n" as NSString)
        #expect(doc.lines.count == 3)
        #expect(doc.lines[0].terminator == 2 && doc.lines[1].start == 3 && doc.lines[1].kind == .heading(level: 1))
    }

    // MARK: 增量重解析

    @Test func incrementalTypingTouchesOnlyEditedLine() {
        let base = (0..<200).map { "第\($0)行 **粗**" }.joined(separator: "\n")
        var text = base as NSString
        var doc = MarkdownDocument(text: text)
        let target = doc.lines[100].start + 3
        let m = NSMutableString(string: text as String)
        m.insert("字", at: target)
        text = m
        let changed = doc.update(text: text, edited: r(target, 1), delta: 1)
        #expect(doc.lastReparsedCount <= 2)
        #expect(doc.lines == MarkdownDocument(text: text).lines)
        #expect(NSLocationInRange(target, changed))
        #expect(changed.length < 40)
    }

    @Test func incrementalFenceFlipsFollowingLines() {
        var text = "a\nb\nc\nd" as NSString
        var doc = MarkdownDocument(text: text)
        let m = NSMutableString(string: text as String)
        m.insert("```\n", at: 0)
        text = m
        doc.update(text: text, edited: r(0, 4), delta: 4)
        #expect(doc.lines.map(\.kind) == [.fenceOpen(lang: ""), .code, .code, .code, .code])
        #expect(doc.lines == MarkdownDocument(text: text).lines)
        m.deleteCharacters(in: r(0, 4))
        text = m
        doc.update(text: text, edited: r(0, 0), delta: -4)
        #expect(doc.lines.map(\.kind) == [.paragraph, .paragraph, .paragraph, .paragraph])
        #expect(doc.lines == MarkdownDocument(text: text).lines)
    }

    /// 随机编辑 500 次:增量结果必须与整篇重解析完全一致
    @Test func incrementalFuzzMatchesFullParse() {
        var rng = SplitMix(seed: 42)
        let pieces = ["a", "中", "\n", "```", "~~~", "# ", "- [ ] ", "**", "*", "`", "> ", "1. ", "---", " ", "😀", "[x](http://y.z)", "\r\n"]
        let m = NSMutableString(string: "# 标题\n\n正文 **粗** 和 `码`\n```\ncode\n```\n- [ ] 任务\n")
        var doc = MarkdownDocument(text: m)
        for _ in 0..<500 {
            let len = m.length
            let loc = len == 0 ? 0 : Int(rng.next() % UInt64(len + 1))
            let delLen = len - loc == 0 ? 0 : Int(rng.next() % UInt64(min(6, len - loc) + 1))
            // 不拆开代理对 / CRLF:按 composed character 对齐
            let del = delLen == 0 ? r(loc, 0) : m.rangeOfComposedCharacterSequences(for: r(loc, delLen))
            let start = del.length == 0 && loc < len ? m.rangeOfComposedCharacterSequence(at: loc).location : del.location
            let delR = del.length == 0 ? r(start, 0) : del
            let ins = rng.next() % 3 == 0 ? "" : pieces[Int(rng.next() % UInt64(pieces.count))]
            m.replaceCharacters(in: delR, with: ins)
            let insLen = (ins as NSString).length
            doc.update(text: m, edited: r(delR.location, insLen), delta: insLen - delR.length)
            let full = MarkdownDocument(text: m)
            #expect(doc.lines == full.lines)
            if doc.lines != full.lines { break }
        }
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
