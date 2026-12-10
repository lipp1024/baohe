import Foundation

// 悬浮笔记编辑器的轻量 Markdown 解析器:按行(TextKit 的段落)解析,只记「哪段是什么、哪些字符是标记」,
// 不生成 AST、不改原文——markdown 原文永远是唯一真相。全部用 UTF-16 偏移(与 NSString / NSTextStorage 一致,
// 中文、emoji 都不会错位)。行与行之间唯一的依赖是「是否在代码围栏里」,所以可以按行增量重解析。

/// 进入某行时的代码围栏状态(nil = 不在围栏内)
public struct MDFence: Equatable, Sendable {
    /// ` 或 ~
    public var char: UInt16
    public var count: Int
}

public enum MDLineKind: Equatable, Sendable {
    case blank
    case paragraph
    case heading(level: Int)
    case quote(depth: Int)
    /// 无序列表 `- ` `* ` `+ `;task = `- [ ] `
    case bullet(indent: Int, task: Bool, checked: Bool)
    case ordered(indent: Int, number: Int, task: Bool, checked: Bool)
    case hr
    /// 整行只有一张图片 `![alt](src)`
    case image(alt: String, src: String)
    case fenceOpen(lang: String)
    case code
    case fenceClose

    public var isCodeBlock: Bool {
        switch self {
        case .fenceOpen, .code, .fenceClose: true
        default: false
        }
    }

    public var isFenceOpen: Bool {
        if case .fenceOpen = self { return true }
        return false
    }

    public var isListItem: Bool {
        switch self {
        case .bullet, .ordered: true
        default: false
        }
    }
}

public enum MDSpanKind: Equatable, Sendable {
    /// 语法标记(`#`、`**`、`` ` ``、`](url)`…):非活动块隐藏,活动块弱化显示
    case marker
    case bold
    case italic
    case strike
    case code
    /// 链接文字 / 裸网址(⌘ 点击打开)
    case link(String)
    /// 任务列表的 `[ ]` / `[x]`
    case checkbox(Bool)
    /// 无序列表符号 `-`
    case bullet
    /// 有序列表序号 `1.`
    case number
}

public struct MDSpan: Equatable, Sendable {
    /// 相对行首的 UTF-16 范围
    public var range: NSRange
    public var kind: MDSpanKind

    public init(_ range: NSRange, _ kind: MDSpanKind) {
        self.range = range
        self.kind = kind
    }
}

public struct MDLine: Equatable, Sendable {
    /// 行首在全文中的 UTF-16 偏移
    public var start: Int
    /// 内容长度(不含换行符)
    public var length: Int
    /// 换行符长度(0 / 1 / 2)
    public var terminator: Int
    public var kind: MDLineKind
    public var spans: [MDSpan]
    public var fenceIn: MDFence?
    public var fenceOut: MDFence?

    public var range: NSRange { NSRange(location: start, length: length) }
    public var fullRange: NSRange { NSRange(location: start, length: length + terminator) }
    public var end: Int { start + length + terminator }
}

public enum MarkdownParser {
    // MARK: - 行

    /// 解析一行。`line` 是该行内容(不含换行)。
    public static func parse(line: NSString, fenceIn: MDFence?) -> (kind: MDLineKind, spans: [MDSpan], fenceOut: MDFence?) {
        let n = line.length
        let whole = NSRange(location: 0, length: n)

        // 围栏内:只认关闭围栏
        if let f = fenceIn {
            if let m = Regex.fence.firstMatch(in: line as String, range: whole) {
                let marks = m.range(at: 2)
                let first = line.character(at: marks.location)
                let rest = line.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
                if first == f.char, marks.length >= f.count, rest.isEmpty {
                    return (.fenceClose, [MDSpan(whole, .marker)], nil)
                }
            }
            return (.code, [], f)
        }
        if n == 0 || line.trimmingCharacters(in: .whitespaces).isEmpty { return (.blank, [], nil) }

        if let m = Regex.fence.firstMatch(in: line as String, range: whole) {
            let marks = m.range(at: 2)
            let lang = line.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
            let ch = line.character(at: marks.location)
            // ``` 的信息串里不能再有反引号(CommonMark)
            if !(ch == 0x60 && lang.contains("`")) {
                return (.fenceOpen(lang: lang), [MDSpan(whole, .marker)], MDFence(char: ch, count: marks.length))
            }
        }
        if Regex.hr.firstMatch(in: line as String, range: whole) != nil {
            return (.hr, [MDSpan(whole, .marker)], nil)
        }
        if let m = Regex.heading.firstMatch(in: line as String, range: whole) {
            let hashes = m.range(at: 2)
            var spans = [MDSpan(NSRange(location: 0, length: m.range(at: 3).upperBound), .marker)]
            var contentEnd = n
            if let c = Regex.closingHashes.firstMatch(in: line as String, range: NSRange(location: m.range(at: 3).upperBound, length: n - m.range(at: 3).upperBound)) {
                spans.append(MDSpan(c.range, .marker))
                contentEnd = c.range.location
            }
            let contentStart = m.range(at: 3).upperBound
            spans += inline(line, NSRange(location: contentStart, length: max(0, contentEnd - contentStart)))
            return (.heading(level: hashes.length), spans, nil)
        }
        if let m = Regex.quote.firstMatch(in: line as String, range: whole) {
            let prefix = m.range
            let depth = line.substring(with: prefix).filter { $0 == ">" }.count
            var spans = [MDSpan(prefix, .marker)]
            spans += inline(line, NSRange(location: prefix.upperBound, length: n - prefix.upperBound))
            return (.quote(depth: depth), spans, nil)
        }
        if let m = Regex.bullet.firstMatch(in: line as String, range: whole) {
            let indent = indentLevel(line.substring(with: m.range(at: 1)))
            let sym = m.range(at: 2)
            var spans: [MDSpan] = []
            var contentStart = m.range.upperBound
            let task = m.range(at: 4)
            var checked = false
            if task.location != NSNotFound {
                checked = line.substring(with: NSRange(location: task.location + 1, length: 1)).lowercased() == "x"
                spans.append(MDSpan(NSRange(location: sym.location, length: task.location - sym.location), .marker))
                spans.append(MDSpan(NSRange(location: task.location, length: 3), .checkbox(checked)))
                contentStart = m.range(at: 4).upperBound
            } else {
                spans.append(MDSpan(sym, .bullet))
            }
            spans += inline(line, NSRange(location: contentStart, length: n - contentStart))
            return (.bullet(indent: indent, task: task.location != NSNotFound, checked: checked), spans, nil)
        }
        if let m = Regex.ordered.firstMatch(in: line as String, range: whole) {
            let indent = indentLevel(line.substring(with: m.range(at: 1)))
            let num = Int(line.substring(with: m.range(at: 2))) ?? 1
            var spans = [MDSpan(NSRange(location: m.range(at: 2).location, length: m.range(at: 3).upperBound - m.range(at: 2).location), .number)]
            var contentStart = m.range.upperBound
            let task = m.range(at: 5)
            var checked = false
            if task.location != NSNotFound {
                checked = line.substring(with: NSRange(location: task.location + 1, length: 1)).lowercased() == "x"
                spans.append(MDSpan(NSRange(location: task.location, length: 3), .checkbox(checked)))
                contentStart = task.upperBound
            }
            spans += inline(line, NSRange(location: contentStart, length: n - contentStart))
            return (.ordered(indent: indent, number: num, task: task.location != NSNotFound, checked: checked), spans, nil)
        }
        if let m = Regex.imageLine.firstMatch(in: line as String, range: whole) {
            let alt = line.substring(with: m.range(at: 2))
            let src = line.substring(with: m.range(at: 3))
            let altR = m.range(at: 2)
            let spans = [
                MDSpan(NSRange(location: 0, length: altR.location), .marker),
                MDSpan(altR, .link(src)),
                MDSpan(NSRange(location: altR.upperBound, length: n - altR.upperBound), .marker),
            ]
            return (.image(alt: alt, src: src), spans, nil)
        }
        return (.paragraph, inline(line, whole), nil)
    }

    /// 列表缩进层级:每 2 个空格(tab = 4)一级
    static func indentLevel(_ ws: String) -> Int {
        var w = 0
        for c in ws { w += c == "\t" ? 4 : 1 }
        return w / 2
    }

    // MARK: - 行内

    /// 行内解析。返回的范围相对行首。
    public static func inline(_ line: NSString, _ range: NSRange) -> [MDSpan] {
        guard range.length > 0 else { return [] }
        var spans: [MDSpan] = []
        // 受保护区:代码内容 / 链接网址——后续规则不得穿过
        var protected = IndexSet()
        var masked = Array(repeating: UInt16(0), count: line.length)
        line.getCharacters(&masked, range: NSRange(location: 0, length: line.length))
        func protect(_ r: NSRange) {
            protected.insert(integersIn: r.location..<r.upperBound)
            for i in r.location..<r.upperBound { masked[i] = 0x01 }
        }
        let s = line as String
        let has = { (ch: Character) in line.substring(with: range).contains(ch) }

        // 1. 行内代码:N 个反引号配 N 个反引号
        if has("`") {
            var i = range.location
            let end = range.upperBound
            while i < end {
                guard line.character(at: i) == 0x60 else {
                    i += 1
                    continue
                }
                var j = i
                while j < end, line.character(at: j) == 0x60 { j += 1 }
                let ticks = j - i
                // 找同长度的闭合
                var k = j
                var close: Int?
                while k < end {
                    if line.character(at: k) == 0x60 {
                        var e = k
                        while e < end, line.character(at: e) == 0x60 { e += 1 }
                        if e - k == ticks {
                            close = k
                            break
                        }
                        k = e
                    } else {
                        k += 1
                    }
                }
                if let c = close, c > j {
                    spans.append(MDSpan(NSRange(location: i, length: ticks), .marker))
                    spans.append(MDSpan(NSRange(location: j, length: c - j), .code))
                    spans.append(MDSpan(NSRange(location: c, length: ticks), .marker))
                    protect(NSRange(location: i, length: c + ticks - i))
                    i = c + ticks
                } else {
                    i = j
                }
            }
        }

        // 2. 图片 / 链接 [text](url)
        if has("[") && has("]") {
            for m in Regex.link.matches(in: s, range: range) {
                let full = m.range
                if protected.intersects(integersIn: full.location..<full.upperBound) { continue }
                let bang = m.range(at: 1).length > 0
                let text = m.range(at: 2)
                let url = line.substring(with: m.range(at: 3))
                spans.append(MDSpan(NSRange(location: full.location, length: text.location - full.location), .marker))
                spans.append(MDSpan(text, .link(url)))
                let tail = NSRange(location: text.upperBound, length: full.upperBound - text.upperBound)
                spans.append(MDSpan(tail, .marker))
                protect(tail)
                for i in full.location..<text.location { masked[i] = 0x01 }
                if bang { protect(text) }
            }
        }

        // 3. 裸网址 / <网址>
        if line.substring(with: range).contains("://") {
            for m in Regex.autolink.matches(in: s, range: range) {
                var r = m.range
                if protected.intersects(integersIn: r.location..<r.upperBound) { continue }
                var angle = false
                if line.character(at: r.location) == 0x3C {  // <url>
                    angle = true
                    spans.append(MDSpan(NSRange(location: r.location, length: 1), .marker))
                    r.location += 1
                    r.length -= 1
                    if r.length > 0, line.character(at: r.upperBound - 1) == 0x3E {
                        spans.append(MDSpan(NSRange(location: r.upperBound - 1, length: 1), .marker))
                        r.length -= 1
                    }
                }
                // 去掉尾随标点
                while !angle, r.length > 0, let u = UnicodeScalar(line.character(at: r.upperBound - 1)),
                    ".,;:!?。，；：！？)）\"'>".unicodeScalars.contains(u)
                {
                    r.length -= 1
                }
                guard r.length > 8 else { continue }
                spans.append(MDSpan(r, .link(line.substring(with: r))))
                protect(m.range)
            }
        }

        // 4. 强调:在屏蔽了受保护区与已用分隔符的副本上跑正则(先长后短)
        if has("*") || has("_") || has("~") {
            func run(_ re: NSRegularExpression, delim: Int, _ kinds: [MDSpanKind]) {
                let src = NSString(characters: masked, length: masked.count) as String
                for m in re.matches(in: src, range: range) {
                    let full = m.range
                    guard full.length > delim * 2 else { continue }
                    let inner = NSRange(location: full.location + delim, length: full.length - delim * 2)
                    spans.append(MDSpan(NSRange(location: full.location, length: delim), .marker))
                    spans.append(MDSpan(NSRange(location: inner.upperBound, length: delim), .marker))
                    for k in kinds { spans.append(MDSpan(inner, k)) }
                    for i in full.location..<(full.location + delim) { masked[i] = 0x01 }
                    for i in inner.upperBound..<full.upperBound { masked[i] = 0x01 }
                }
            }
            run(Regex.boldItalic, delim: 3, [.bold, .italic])
            run(Regex.bold, delim: 2, [.bold])
            run(Regex.strike, delim: 2, [.strike])
            run(Regex.italicStar, delim: 1, [.italic])
            run(Regex.italicUnderscore, delim: 1, [.italic])
        }
        return spans
    }

    // MARK: - 正则

    enum Regex {
        static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
        static let fence = re(#"^(\s{0,3})(`{3,}|~{3,})(.*)$"#)
        static let hr = re(#"^\s{0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$"#)
        static let heading = re(#"^(\s{0,3})(#{1,6})([ \t]+|$)"#)
        static let closingHashes = re(#"[ \t]+#+[ \t]*$"#)
        static let quote = re(#"^(?:\s{0,3}>[ \t]?)+"#)
        static let bullet = re(#"^([ \t]*)([-*+])([ \t]+|$)(\[[ xX]\](?:[ \t]+|$))?"#)
        static let ordered = re(#"^([ \t]*)(\d{1,9})([.)])([ \t]+|$)(\[[ xX]\](?:[ \t]+|$))?"#)
        static let imageLine = re(#"^\s*(!\[)([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)\s*$"#)
        static let link = re(#"(!?)\[([^\]\n]+)\]\(([^)\s]+)(?:\s+"[^"]*")?\)"#)
        static let autolink = re(#"<?\bhttps?://[^\s<>]+>?"#)
        static let boldItalic = re(#"(?<![*\\])\*\*\*(?=\S)(.+?)(?<=\S)\*\*\*(?!\*)"#)
        static let bold = re(#"(?<![*\\])\*\*(?=[^\s*])(.+?)(?<=[^\s*])\*\*(?!\*)|(?<![\w_])__(?=\S)(.+?)(?<=\S)__(?![\w_])"#)
        static let strike = re(#"~~(?=\S)(.+?)(?<=\S)~~"#)
        static let italicStar = re(#"(?<![*\\])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?!\*)"#)
        static let italicUnderscore = re(#"(?<![\w_\\])_(?=[^\s_])(.+?)(?<=[^\s_])_(?![\w_])"#)
    }
}
