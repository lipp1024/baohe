import Foundation

/// 按行缓存的解析结果 + 增量重解析。编辑后只重解析受影响的行;唯一会「传染」的是代码围栏状态,
/// 所以从编辑处往后解析,直到某行的入口围栏状态与旧结果一致就停下,后面的旧行整体平移复用。
public struct MarkdownDocument: Sendable {
    public private(set) var lines: [MDLine] = []
    /// 最近一次 update 实际重解析的行数(测试 / 诊断用)
    public private(set) var lastReparsedCount = 0

    public init() {}

    public init(text: NSString) {
        reset(text: text)
    }

    public mutating func reset(text: NSString) {
        lines = []
        var p = 0
        var state: MDFence?
        while true {
            let l = Self.makeLine(text, at: p, fenceIn: state)
            lines.append(l)
            state = l.fenceOut
            if l.terminator == 0 { break }
            p = l.end
        }
        lastReparsedCount = lines.count
    }

    /// 文本已被编辑:`edited` 是**新文本**里被替换进来的范围,`delta` = 新长度 − 旧长度。
    /// 返回需要重新设置样式的字符范围(新文本坐标)。
    @discardableResult
    public mutating func update(text: NSString, edited: NSRange, delta: Int) -> NSRange {
        guard !lines.isEmpty else {
            reset(text: text)
            return NSRange(location: 0, length: text.length)
        }
        let oldEditStart = edited.location
        let oldEditEnd = edited.upperBound - delta  // 旧文本坐标
        let newEditEnd = edited.upperBound
        // 包含编辑起点的旧行(编辑起点恰在行首时,上一行的换行符可能被删,所以退一行更稳妥)
        var a = lineIndex(containing: oldEditStart, in: lines)
        if a > 0, lines[a].start == oldEditStart { a -= 1 }
        var state = lines[a].fenceIn
        var p = lines[a].start
        var parsed: [MDLine] = []
        var b = a  // 旧行指针
        var spliceAt: Int?
        while true {
            let l = Self.makeLine(text, at: p, fenceIn: state)
            parsed.append(l)
            state = l.fenceOut
            if l.terminator == 0 {
                spliceAt = nil
                break
            }
            p = l.end
            if p >= newEditEnd {
                // 找旧行里起点(平移后)正好是 p 的那一行
                while b < lines.count, lines[b].start + delta < p || lines[b].start < oldEditEnd { b += 1 }
                if b < lines.count, lines[b].start + delta == p, lines[b].fenceIn == state {
                    spliceAt = b
                    break
                }
            }
        }
        var next = Array(lines[..<a])
        next += parsed
        if let s = spliceAt {
            next += lines[s...].map { var l = $0; l.start += delta; return l }
        }
        lines = next
        lastReparsedCount = parsed.count
        let first = parsed.first!.start
        let last = parsed.last!.end
        return NSRange(location: first, length: last - first)
    }

    static func makeLine(_ text: NSString, at p: Int, fenceIn: MDFence?) -> MDLine {
        let len = text.length
        var e = p
        while e < len {
            let c = text.character(at: e)
            if c == 0x0A || c == 0x0D { break }
            e += 1
        }
        var term = 0
        if e < len {
            term = 1
            if text.character(at: e) == 0x0D, e + 1 < len, text.character(at: e + 1) == 0x0A { term = 2 }
        }
        let content = text.substring(with: NSRange(location: p, length: e - p)) as NSString
        let r = MarkdownParser.parse(line: content, fenceIn: fenceIn)
        return MDLine(start: p, length: e - p, terminator: term, kind: r.kind, spans: r.spans, fenceIn: fenceIn, fenceOut: r.fenceOut)
    }

    // MARK: - 查询

    public func lineIndex(containing offset: Int) -> Int { lineIndex(containing: offset, in: lines) }

    func lineIndex(containing offset: Int, in ls: [MDLine]) -> Int {
        var lo = 0
        var hi = ls.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if ls[mid].start <= offset { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }

    /// 某行所在「块」的行号区间:代码围栏(开—体—闭)整体一块,其余每行一块。
    public func blockLines(at index: Int) -> ClosedRange<Int> {
        guard lines.indices.contains(index) else { return index...index }
        guard lines[index].kind.isCodeBlock else { return index...index }
        var s = index
        if !lines[s].kind.isFenceOpen {
            while s > 0, !lines[s].kind.isFenceOpen { s -= 1 }
        }
        var e = index
        if lines[e].kind != .fenceClose {
            while e + 1 < lines.count, lines[e + 1].kind == .code { e += 1 }
            if e + 1 < lines.count, lines[e + 1].kind == .fenceClose { e += 1 }
        }
        return s...e
    }

    /// 选区触到的全部块的行号(活动块:显示原始标记)
    public func activeLines(for selection: NSRange) -> ClosedRange<Int> {
        let a = lineIndex(containing: selection.location)
        let b = lineIndex(containing: selection.upperBound)
        return blockLines(at: a).lowerBound...blockLines(at: b).upperBound
    }

    /// 该代码围栏开头之后是否还有配对的结束围栏
    public func fenceIsClosed(openAt index: Int) -> Bool {
        let r = blockLines(at: index)
        return lines[r.upperBound].kind == .fenceClose
    }
}
