import AppKit
import NoteKit

/// 编辑器视觉(数值照抄 0.4.x Note.svelte 的 `.preview` 样式:正文 13px、h1 22 / h2 18 / h3 15、
/// 行内代码 chip 底、代码块 8% 文字色底 + 圆角 9、引用左侧 3px 主色条、图片圆角 9)。
enum NoteStyle {
    static let bodySize: CGFloat = 13
    static let codeSize: CGFloat = 12

    static func dynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? dark : light }
    }

    static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    static let text = NSColor.labelColor
    static let text2 = dynamic(rgba(60, 60, 67, 0.6), rgba(235, 235, 245, 0.6))
    static let text3 = dynamic(rgba(60, 60, 67, 0.3), rgba(235, 235, 245, 0.3))
    static let accent = dynamic(rgba(0, 122, 255, 1), rgba(10, 132, 255, 1))
    static let chip = dynamic(rgba(0, 0, 0, 0.05), rgba(255, 255, 255, 0.1))
    static let separator = dynamic(rgba(0, 0, 0, 0.08), rgba(255, 255, 255, 0.1))
    static let codeBG = dynamic(rgba(0, 0, 0, 0.06), rgba(255, 255, 255, 0.07))
    static let codeBorder = dynamic(rgba(0, 0, 0, 0.08), rgba(255, 255, 255, 0.1))
    /// 编辑区底色:0.4.x `color-mix(card-bg 46%)`
    static let editorBG = dynamic(rgba(255, 255, 255, 0.14), rgba(255, 255, 255, 0.025))
    static let findHL = dynamic(rgba(255, 214, 10, 0.45), rgba(255, 214, 10, 0.35))

    nonisolated(unsafe) static let body = NSFont.systemFont(ofSize: bodySize)
    nonisolated(unsafe) static let mono = NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
    nonisolated(unsafe) static let tiny = NSFont.systemFont(ofSize: 0.01)
    /// 复选框占位字:等宽,「[ ]」与「[x]」同宽
    nonisolated(unsafe) static let checkboxFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)

    static func headingFont(_ level: Int) -> NSFont {
        let sizes: [CGFloat] = [22, 18, 15, 14, 13, 13]
        return .systemFont(ofSize: sizes[min(max(level, 1), 6) - 1], weight: .bold)
    }

    static func para(_ build: (NSMutableParagraphStyle) -> Void) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 4
        p.paragraphSpacing = 2
        build(p)
        return p
    }

    nonisolated(unsafe) static let bodyPara = para { _ in }
    nonisolated(unsafe) static let sourcePara = para { p in
        p.lineSpacing = 3
        p.paragraphSpacing = 0
    }
    nonisolated(unsafe) static let blankPara = para { p in
        p.lineSpacing = 0
        p.paragraphSpacing = 0
        p.maximumLineHeight = 10
        p.minimumLineHeight = 10
    }
    /// 浮层底(实心,0.4.x --bg-solid)
    static let solidBG = dynamic(rgba(250, 250, 251, 1), rgba(38, 38, 40, 1))
    nonisolated(unsafe) static let collapsedPara = para { p in
        p.lineSpacing = 0
        p.paragraphSpacing = 0
        p.maximumLineHeight = 1
        p.minimumLineHeight = 0
    }

    static var bodyAttrs: [NSAttributedString.Key: Any] { [.font: body, .foregroundColor: text, .paragraphStyle: bodyPara] }
    static var sourceAttrs: [NSAttributedString.Key: Any] { [.font: mono, .foregroundColor: text, .paragraphStyle: sourcePara] }
}

extension NSAttributedString.Key {
    /// 段落装饰(代码块底 / 引用条 / 分隔线 / 图片),值为 NoteDecor
    static let noteDecor = NSAttributedString.Key("pbox.note.decor")
    /// 复选框占位(NSNumber bool:是否勾选)
    static let noteCheckbox = NSAttributedString.Key("pbox.note.checkbox")
    /// 无序列表圆点占位
    static let noteBullet = NSAttributedString.Key("pbox.note.bullet")
    /// 链接(⌘ 点击打开),值为字符串
    static let noteLink = NSAttributedString.Key("pbox.note.link")
}

final class NoteDecor: NSObject {
    enum Kind {
        case code(first: Bool, last: Bool)
        case quote(depth: Int)
        case hr
        case image(NSImage, CGSize, indent: CGFloat)
    }

    let kind: Kind

    init(_ kind: Kind) {
        self.kind = kind
    }

    // 属性值相等才不会每次重设都让 TextKit 重新排版
    override func isEqual(_ object: Any?) -> Bool {
        guard let o = object as? NoteDecor else { return false }
        switch (kind, o.kind) {
        case let (.code(a, b), .code(c, d)): return a == c && b == d
        case let (.quote(a), .quote(b)): return a == b
        case (.hr, .hr): return true
        case let (.image(i1, s1, n1), .image(i2, s2, n2)): return i1 === i2 && s1 == s2 && n1 == n2
        default: return false
        }
    }

    override var hash: Int {
        switch kind {
        case .code(let a, let b): return 1 &+ (a ? 2 : 0) &+ (b ? 4 : 0)
        case .quote(let d): return 10 &+ d
        case .hr: return 20
        case .image(let i, _, _): return 30 &+ ObjectIdentifier(i).hashValue
        }
    }
}

/// 图片缓存(按绝对路径;文件改动按修改时间失效)
@MainActor
enum NoteImageCache {
    private static var cache: [String: (NSImage, Date)] = [:]

    static func image(_ url: URL) -> NSImage? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
        guard let mtime else { return nil }
        if let c = cache[url.path], c.1 == mtime { return c.0 }
        guard let img = NSImage(contentsOf: url), img.size.width > 0 else { return nil }
        cache[url.path] = (img, mtime)
        return img
    }
}
