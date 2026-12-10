import Foundation

/// 一段字符的显示特征(与 AppKit 无关,界面层把它翻译成字体/颜色/装饰属性)。
public struct MDTraits: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// 非活动块的语法标记:不占宽、不可见
    public static let hidden = MDTraits(rawValue: 1 << 0)
    /// 活动块的语法标记:弱化显示
    public static let marker = MDTraits(rawValue: 1 << 1)
    public static let bold = MDTraits(rawValue: 1 << 2)
    public static let italic = MDTraits(rawValue: 1 << 3)
    public static let strike = MDTraits(rawValue: 1 << 4)
    public static let code = MDTraits(rawValue: 1 << 5)
    public static let link = MDTraits(rawValue: 1 << 6)
    /// 复选框占位(字符透明、保留宽度,界面画框)
    public static let checkbox = MDTraits(rawValue: 1 << 7)
    public static let checked = MDTraits(rawValue: 1 << 8)
    /// 无序列表圆点占位(字符透明,界面画点)
    public static let bullet = MDTraits(rawValue: 1 << 9)
    public static let number = MDTraits(rawValue: 1 << 10)
    /// 字符透明但保留宽高(分隔线)
    public static let invisible = MDTraits(rawValue: 1 << 11)
}

public struct MDRun: Equatable, Sendable {
    /// 相对行首
    public var range: NSRange
    public var traits: MDTraits
    public var link: String?
}

public enum MarkdownPresentation {
    /// 计算一行的显示分段。`active` = 光标所在块(显示原始标记);`imageAvailable` = 图片行能否加载出图
    /// (加载不了就按普通文字显示,别把整行藏没了)。
    public static func runs(for line: MDLine, active: Bool, imageAvailable: Bool = true) -> [MDRun] {
        let n = line.length
        guard n > 0 else { return [] }
        var traits = [MDTraits](repeating: [], count: n)
        var links = [String?](repeating: nil, count: n)
        func mark(_ r: NSRange, _ t: MDTraits) {
            let lo = max(0, r.location), hi = min(n, r.upperBound)
            guard lo < hi else { return }
            for i in lo..<hi { traits[i].insert(t) }
        }

        switch line.kind {
        case .fenceOpen, .fenceClose:
            mark(NSRange(location: 0, length: n), active ? .marker : .hidden)
            return coalesce(traits, links)
        case .code:
            return [MDRun(range: NSRange(location: 0, length: n), traits: [], link: nil)]
        case .hr:
            mark(NSRange(location: 0, length: n), active ? .marker : .invisible)
            return coalesce(traits, links)
        case .image where !active && imageAvailable:
            mark(NSRange(location: 0, length: n), .hidden)
            return coalesce(traits, links)
        default:
            break
        }

        for s in line.spans {
            switch s.kind {
            case .marker: mark(s.range, active ? .marker : .hidden)
            case .bold: mark(s.range, .bold)
            case .italic: mark(s.range, .italic)
            case .strike: mark(s.range, .strike)
            case .code: mark(s.range, .code)
            case .link(let url):
                mark(s.range, .link)
                for i in max(0, s.range.location)..<min(n, s.range.upperBound) { links[i] = url }
            case .checkbox(let on):
                if active {
                    mark(s.range, .marker)
                } else {
                    mark(s.range, on ? [.checkbox, .checked] : .checkbox)
                }
            case .bullet: mark(s.range, active ? .marker : .bullet)
            case .number: mark(s.range, .number)
            }
        }
        return coalesce(traits, links)
    }

    /// 非活动时被隐藏的范围(相对行首)——测试与诊断用
    public static func hiddenRanges(for line: MDLine, active: Bool, imageAvailable: Bool = true) -> [NSRange] {
        runs(for: line, active: active, imageAvailable: imageAvailable).filter { $0.traits.contains(.hidden) }.map(\.range)
    }

    static func coalesce(_ traits: [MDTraits], _ links: [String?]) -> [MDRun] {
        var out: [MDRun] = []
        var i = 0
        while i < traits.count {
            var j = i + 1
            while j < traits.count, traits[j] == traits[i], links[j] == links[i] { j += 1 }
            out.append(MDRun(range: NSRange(location: i, length: j - i), traits: traits[i], link: links[i]))
            i = j
        }
        return out
    }
}
