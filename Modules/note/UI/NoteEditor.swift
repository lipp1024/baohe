import AppKit
import NoteKit

/// 单栏实时渲染编辑器(Typora / Obsidian 式):NSTextView(TextKit 2)+ 按行增量的 Markdown 样式器。
///
/// - 文本存储里永远是 markdown 原文(唯一真相),样式只改属性:非活动块的语法标记缩成 0.01pt 透明字,
///   光标所在块显示弱化的原始标记;代码块底、引用条、分隔线、图片、复选框、圆点由自定义
///   NSTextLayoutFragment 画在段落上。
/// - 编辑后只重解析/重设受影响的行(MarkdownDocument.update);中文输入法组字期间(hasMarkedText)
///   只更新解析模型、不碰属性,组字结束再补设。
/// - 源码模式:关掉一切样式,纯等宽。
@MainActor
final class NoteEditor: NSObject, NSTextViewDelegate, NSTextStorageDelegate, NSTextLayoutManagerDelegate {
    let scrollView = NSScrollView()
    let textView: NoteTextView
    private(set) var doc = MarkdownDocument()

    /// 当前笔记所在目录(解析相对图片路径)
    var baseDir: URL? {
        didSet { if baseDir != oldValue { restyleAll() } }
    }

    var sourceMode = false {
        didSet {
            guard sourceMode != oldValue else { return }
            restyleAll()
        }
    }

    /// 文本被用户改动(自动保存防抖用)
    var onChange: (() -> Void)?
    /// 粘贴了图片:(png/jpg 数据, 扩展名)→ 返回 markdown 相对路径
    var onPasteImage: ((Data, String) async -> String?)?
    /// 快捷键交给窗口处理(⌘⇧F / ⌘N / ⌘S / ⌘W)
    var onCommand: ((NoteCommand) -> Void)?

    private var pendingEdit: (range: NSRange, delta: Int)?
    private var needsFullReparse = false
    private var styleDirty: NSRange?
    private var activeChars = NSRange(location: 0, length: 0)
    private var applying = false
    private var lastWidth: CGFloat = 0

    override init() {
        textView = NoteTextView(usingTextLayoutManager: true)
        super.init()
        let tv = textView
        tv.editor = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 12, height: 12)
        tv.textContainer?.lineFragmentPadding = 4
        tv.insertionPointColor = NoteStyle.accent
        tv.font = NoteStyle.body
        tv.typingAttributes = NoteStyle.bodyAttrs
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        tv.delegate = self
        tv.textStorage?.delegate = self
        tv.textLayoutManager?.delegate = self

        scrollView.documentView = tv
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.contentView.postsBoundsChangedNotifications = false
        tv.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: tv)
    }

    var storage: NSTextStorage { textView.textStorage! }

    var string: String { textView.string }

    var isComposing: Bool { textView.hasMarkedText() }

    // MARK: - 载入

    /// 整篇替换(载入 / 切换笔记)。不进撤销栈。
    func setText(_ text: String, selection: NSRange? = nil) {
        applying = true
        textView.undoManager?.removeAllActions(withTarget: storage)
        textView.undoManager?.removeAllActions()
        storage.beginEditing()
        storage.setAttributedString(NSAttributedString(string: text, attributes: sourceMode ? NoteStyle.sourceAttrs : NoteStyle.bodyAttrs))
        storage.endEditing()
        applying = false
        pendingEdit = nil
        needsFullReparse = false
        styleDirty = nil
        doc.reset(text: storage.mutableString)
        let len = storage.length
        let sel = selection.map { NSRange(location: min($0.location, len), length: min($0.length, len - min($0.location, len))) }
            ?? NSRange(location: 0, length: 0)
        textView.setSelectedRange(sel)
        activeChars = sel
        restyleAll()
    }

    // MARK: - 样式

    func restyleAll() {
        guard !doc.lines.isEmpty else { return }
        restyle(lines: 0..<doc.lines.count)
    }

    private func restyle(chars r: NSRange) {
        guard !doc.lines.isEmpty else { return }
        let a = doc.lineIndex(containing: r.location)
        let b = doc.lineIndex(containing: max(r.location, r.upperBound))
        // 代码块要整块重设(首末行圆角取决于整块)
        let lo = doc.blockLines(at: a).lowerBound
        let hi = doc.blockLines(at: b).upperBound
        restyle(lines: lo..<(hi + 1))
    }

    private func restyle(lines: Range<Int>) {
        let len = storage.length
        let activeLines = doc.lines.isEmpty ? 0...0 : doc.activeLines(for: clamp(activeChars, len))
        let width = textWidth
        applying = true
        storage.beginEditing()
        for i in lines where doc.lines.indices.contains(i) {
            apply(line: i, active: activeLines.contains(i), width: width)
        }
        storage.endEditing()
        applying = false
        refreshTypingAttributes()
    }

    private var textWidth: CGFloat {
        let w = textView.textContainer?.size.width ?? 0
        return max(120, (w > 1 ? w : textView.bounds.width - 24) - 8)
    }

    private func clamp(_ r: NSRange, _ len: Int) -> NSRange {
        let loc = min(max(0, r.location), len)
        return NSRange(location: loc, length: min(r.length, len - loc))
    }

    private func apply(line i: Int, active: Bool, width: CGFloat) {
        let l = doc.lines[i]
        let len = storage.length
        let full = clamp(l.fullRange, len)
        guard full.length > 0 || l.length > 0 else { return }
        if sourceMode {
            storage.setAttributes(NoteStyle.sourceAttrs, range: full)
            return
        }
        // 图片
        var image: (NSImage, CGSize)?
        if case .image(_, let src) = l.kind, !active, let url = resolve(src), let img = NoteImageCache.image(url) {
            let maxW = max(60, width - 8)
            let s = img.size
            let k = min(1, maxW / s.width, 420 / s.height)
            image = (img, CGSize(width: floor(s.width * k), height: floor(s.height * k)))
        }
        var base = baseAttributes(for: l, active: active, image: image?.1)
        if let d = decor(for: i, active: active, image: image) {
            base[.noteDecor] = d
            // 代码块上下留白(画在底色里)
            if case .code(let first, let last) = d.kind { base[.paragraphStyle] = codeParas[(first ? 1 : 0) + (last ? 2 : 0)] }
        }
        storage.setAttributes(base, range: full)
        let runs = MarkdownPresentation.runs(for: l, active: active, imageAvailable: image != nil)
        let baseFont = base[.font] as? NSFont ?? NoteStyle.body
        for run in runs where !run.traits.isEmpty {
            let r = NSRange(location: l.start + run.range.location, length: run.range.length)
            guard r.upperBound <= len else { continue }
            storage.addAttributes(attributes(for: run, baseFont: baseFont), range: r)
        }
        // 隐藏整行(非活动的围栏 / 图片行)时连换行符一起缩掉
        if l.terminator > 0, runs.count == 1, runs[0].traits.contains(.hidden), runs[0].range.length == l.length {
            storage.addAttributes([.font: NoteStyle.tiny, .foregroundColor: NSColor.clear], range: NSRange(location: l.start + l.length, length: l.terminator))
        }
    }

    private func baseAttributes(for l: MDLine, active: Bool, image: CGSize?) -> [NSAttributedString.Key: Any] {
        var a = NoteStyle.bodyAttrs
        switch l.kind {
        case .heading(let level):
            a[.font] = NoteStyle.headingFont(level)
            a[.paragraphStyle] = NoteStyle.para { p in
                p.paragraphSpacingBefore = [10, 8, 6, 4, 3, 3][min(level, 6) - 1]
                p.paragraphSpacing = 4
            }
        case .quote(let depth):
            a[.foregroundColor] = NoteStyle.text2
            let ind = CGFloat(depth) * 14
            a[.paragraphStyle] = NoteStyle.para { p in
                p.firstLineHeadIndent = ind
                p.headIndent = ind
            }
        case .bullet(let indent, let task, _), .ordered(let indent, _, let task, _):
            let first = CGFloat(indent) * 18
            a[.paragraphStyle] = NoteStyle.para { p in
                p.firstLineHeadIndent = first
                p.headIndent = first + prefixWidth(l, active: active, task: task)
            }
            if case .bullet(_, true, true) = l.kind { a[.foregroundColor] = NoteStyle.text2 }
            if case .ordered(_, _, true, true) = l.kind { a[.foregroundColor] = NoteStyle.text2 }
        case .fenceOpen, .fenceClose:
            a[.font] = NoteStyle.mono
            a[.foregroundColor] = NoteStyle.text3
            a[.paragraphStyle] = active ? codePara : NoteStyle.collapsedPara
        case .code:
            a[.font] = NoteStyle.mono
            a[.paragraphStyle] = codePara
        case .hr:
            a[.paragraphStyle] = NoteStyle.para { p in
                p.paragraphSpacingBefore = 4
                p.paragraphSpacing = 6
            }
        case .image:
            if let image {
                a[.paragraphStyle] = NoteStyle.para { p in
                    p.minimumLineHeight = image.height + 10
                    p.maximumLineHeight = image.height + 10
                    p.lineSpacing = 0
                }
            }
        case .blank:
            // 空行收矮一些(渲染后的段落间距感,接近 0.4.x 预览的 0.55em 段距)
            a[.paragraphStyle] = NoteStyle.blankPara
        case .paragraph:
            break
        }
        return a
    }

    private let codePara = NoteStyle.para { p in
        p.lineSpacing = 2
        p.paragraphSpacing = 0
        p.firstLineHeadIndent = 12
        p.headIndent = 12
        p.tailIndent = -12
    }

    /// [中间, 首行, 末行, 单行]
    private let codeParas: [NSParagraphStyle] = (0..<4).map { k in
        NoteStyle.para { p in
            p.lineSpacing = 2
            p.paragraphSpacing = k & 2 != 0 ? 7 : 0
            p.paragraphSpacingBefore = k & 1 != 0 ? 7 : 0
            p.firstLineHeadIndent = 12
            p.headIndent = 12
            p.tailIndent = -12
        }
    }

    /// 列表项折行后对齐正文:首行缩进 + 可见前缀宽度
    private func prefixWidth(_ l: MDLine, active: Bool, task: Bool) -> CGFloat {
        let t = storage.mutableString.substring(with: clamp(l.range, storage.length)) as NSString
        let start = l.spans.first?.range.location ?? 0
        let end = listPrefixEnd(l, t)
        guard end > start, end <= t.length else { return 0 }
        var prefix = t.substring(with: NSRange(location: start, length: end - start))
        // 非活动的任务项:「- 」被隐藏;「[ ]」用等宽小字占位(勾没勾宽度一致)
        if !active, case .bullet(_, true, _) = l.kind { prefix = String(prefix.drop { $0 != "[" }) }
        func w(_ s: String, _ f: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: f]).width }
        if !active, task, let lb = prefix.firstIndex(of: "["), prefix.distance(from: lb, to: prefix.endIndex) >= 3 {
            let box = prefix.index(lb, offsetBy: 3)
            return w(String(prefix[..<lb]), NoteStyle.body) + w(String(prefix[lb..<box]), NoteStyle.checkboxFont) + w(String(prefix[box...]), NoteStyle.body)
        }
        return w(prefix, NoteStyle.body)
    }

    private func attributes(for run: MDRun, baseFont: NSFont) -> [NSAttributedString.Key: Any] {
        let t = run.traits
        if t.contains(.hidden) { return [.font: NoteStyle.tiny, .foregroundColor: NSColor.clear, .kern: 0] }
        var a: [NSAttributedString.Key: Any] = [:]
        var font = baseFont
        if t.contains(.code) {
            font = .monospacedSystemFont(ofSize: max(10, baseFont.pointSize * 0.92), weight: .regular)
            a[.backgroundColor] = NoteStyle.chip
        }
        if t.contains(.bold) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if t.contains(.italic) {
            // .obliqueness 在 TextKit 2 下不生效;用带斜切矩阵的字体(中文回退字体也跟着斜)
            font = NSFont(descriptor: font.fontDescriptor.withMatrix(AffineTransform(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0)), size: font.pointSize) ?? font
        }
        a[.font] = font
        if t.contains(.strike) {
            a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            a[.foregroundColor] = NoteStyle.text2
        }
        if t.contains(.link), let url = run.link {
            a[.foregroundColor] = NoteStyle.accent
            a[.noteLink] = url
        }
        if t.contains(.number) { a[.foregroundColor] = NoteStyle.text2 }
        if t.contains(.marker) { a[.foregroundColor] = NoteStyle.text3 }
        if t.contains(.checkbox) {
            a[.font] = NoteStyle.checkboxFont
            a[.foregroundColor] = NSColor.clear
            a[.noteCheckbox] = NSNumber(value: t.contains(.checked))
        }
        if t.contains(.bullet) {
            a[.foregroundColor] = NSColor.clear
            a[.noteBullet] = true
        }
        if t.contains(.invisible) { a[.foregroundColor] = NSColor.clear }
        return a
    }

    private func decor(for i: Int, active: Bool, image: (NSImage, CGSize)?) -> NoteDecor? {
        let l = doc.lines[i]
        switch l.kind {
        case .quote(let d): return NoteDecor(.quote(depth: d))
        case .hr: return active ? nil : NoteDecor(.hr)
        case .image:
            guard let image else { return nil }
            return NoteDecor(.image(image.0, image.1, indent: 0))
        case .fenceOpen, .code, .fenceClose:
            if !active, l.kind != .code { return nil }
            // 本块可见的行:活动时含围栏,非活动时只有代码体
            let block = doc.blockLines(at: i)
            let visible = block.filter { active || doc.lines[$0].kind == .code }
            guard let f = visible.first, let la = visible.last else { return nil }
            return NoteDecor(.code(first: i == f, last: i == la))
        default: return nil
        }
    }

    /// 打字属性 = 当前行的正文样式(别让隐藏标记的 0.01pt 字体传染到新输入的字)
    private func refreshTypingAttributes() {
        guard !isComposing else { return }
        if sourceMode {
            textView.typingAttributes = NoteStyle.sourceAttrs
            return
        }
        let sel = textView.selectedRange()
        guard !doc.lines.isEmpty else { return }
        let l = doc.lines[doc.lineIndex(containing: sel.location)]
        var a = baseAttributes(for: l, active: true, image: nil)
        a[.noteDecor] = nil
        textView.typingAttributes = a
    }

    func resolve(_ src: String) -> URL? {
        if src.hasPrefix("http://") || src.hasPrefix("https://") || src.hasPrefix("data:") { return nil }
        if src.hasPrefix("file://") { return URL(string: src) }
        if src.hasPrefix("/") { return URL(fileURLWithPath: src) }
        guard let baseDir else { return nil }
        let decoded = src.removingPercentEncoding ?? src
        return baseDir.appendingPathComponent(decoded).standardizedFileURL
    }

    @objc private func frameChanged() {
        let w = textWidth
        guard abs(w - lastWidth) > 4 else { return }
        lastWidth = w
        // 图片按宽度缩放:宽度变化后重设图片行
        let imgs = doc.lines.indices.filter { if case .image = doc.lines[$0].kind { return true } else { return false } }
        guard !imgs.isEmpty, !sourceMode else { return }
        applying = true
        storage.beginEditing()
        let active = doc.activeLines(for: clamp(activeChars, storage.length))
        for i in imgs { apply(line: i, active: active.contains(i), width: w) }
        storage.endEditing()
        applying = false
    }

    // MARK: - 编辑跟踪

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            guard !applying else { return }
            if pendingEdit != nil {
                needsFullReparse = true
            } else {
                pendingEdit = (editedRange, delta)
            }
            DispatchQueue.main.async { [weak self] in self?.processPending() }
        }
    }

    func textDidChange(_ notification: Notification) {
        processPending()
        onChange?()
    }

    func processPending() {
        guard pendingEdit != nil || needsFullReparse || styleDirty != nil else { return }
        let text = storage.mutableString
        var changed: NSRange?
        if needsFullReparse {
            doc.reset(text: text)
            changed = NSRange(location: 0, length: text.length)
        } else if let e = pendingEdit {
            changed = doc.update(text: text, edited: e.range, delta: e.delta)
            // 旧的活动范围随编辑平移
            if activeChars.location >= e.range.location + e.range.length - e.delta {
                activeChars.location += e.delta
            }
        }
        pendingEdit = nil
        needsFullReparse = false
        if let c = changed { styleDirty = styleDirty.map { NSUnionRange($0, c) } ?? c }
        guard !isComposing, let dirty = styleDirty else { return }  // 组字中:只更新模型,不碰属性
        styleDirty = nil
        let len = storage.length
        let oldActive = clamp(activeChars, len)
        activeChars = textView.selectedRange()
        restyle(chars: NSUnionRange(NSUnionRange(clamp(dirty, len), oldActive), clamp(activeChars, len)))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !applying, !isComposing else { return }
        // 拖选中不切换活动块(文字跟着跳会让选区乱飞),松开鼠标后再切
        if NSEvent.pressedMouseButtons & 1 != 0 { return }
        updateActiveBlock()
    }

    func updateActiveBlock() {
        guard !isComposing, !doc.lines.isEmpty else { return }
        if pendingEdit != nil || styleDirty != nil { processPending() }
        let len = storage.length
        let sel = textView.selectedRange()
        let newLines = doc.activeLines(for: clamp(sel, len))
        let oldLines = doc.activeLines(for: clamp(activeChars, len))
        activeChars = sel
        guard newLines != oldLines, !sourceMode else {
            refreshTypingAttributes()
            return
        }
        let lo = min(newLines.lowerBound, oldLines.lowerBound)
        let hi = max(newLines.upperBound, oldLines.upperBound)
        if hi - lo < 400 {
            restyle(lines: oldLines.lowerBound..<(oldLines.upperBound + 1))
            restyle(lines: newLines.lowerBound..<(newLines.upperBound + 1))
        } else {
            restyle(lines: lo..<(hi + 1))
        }
    }

    // MARK: - TextKit 2 段落装饰

    nonisolated func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation, in textElement: NSTextElement) -> NSTextLayoutFragment {
        NoteLayoutFragment(textElement: textElement, range: textElement.elementRange)
    }

    // MARK: - 交互

    /// 点击:复选框切换 / ⌘ 点链接。返回 true = 已处理(不移动光标)
    func handleClick(at p: CGPoint, event: NSEvent) -> Bool {
        guard !sourceMode, storage.length > 0 else { return false }
        let idx = textView.characterIndexForInsertion(at: p)
        let len = storage.length
        for k in [idx, idx - 1] where k >= 0 && k < len {
            var eff = NSRange()
            if let on = storage.attribute(.noteCheckbox, at: k, effectiveRange: &eff) as? NSNumber {
                toggleCheckbox(at: eff, checked: on.boolValue)
                return true
            }
        }
        if event.modifierFlags.contains(.command) {
            for k in [idx, idx - 1] where k >= 0 && k < len {
                if let url = storage.attribute(.noteLink, at: k, effectiveRange: nil) as? String {
                    open(link: url)
                    return true
                }
            }
        }
        return false
    }

    private func toggleCheckbox(at r: NSRange, checked: Bool) {
        let mark = NSRange(location: r.location + 1, length: 1)
        let sel = textView.selectedRange()
        replace(mark, with: checked ? " " : "x")
        textView.setSelectedRange(sel)
    }

    private func open(link: String) {
        if let u = URL(string: link), u.scheme != nil {
            NSWorkspace.shared.open(u)
        } else if let u = resolve(link) {
            NSWorkspace.shared.open(u)
        }
    }

    /// 走 NSTextView 的修改通道(进撤销栈、通知代理)
    func replace(_ r: NSRange, with s: String) {
        guard textView.shouldChangeText(in: r, replacementString: s) else { return }
        storage.replaceCharacters(in: r, with: s)
        textView.didChangeText()
    }

    /// 回车:续列表 / 续引用 / 空项结束列表 / ``` 自动补全闭合。返回 true = 已处理
    func handleNewline() -> Bool {
        guard !isComposing else { return false }
        processPending()
        let sel = textView.selectedRange()
        guard sel.length == 0, !doc.lines.isEmpty else { return false }
        let i = doc.lineIndex(containing: sel.location)
        let l = doc.lines[i]
        let ns = storage.mutableString
        let lineText = ns.substring(with: l.range) as NSString
        let caretInLine = sel.location - l.start
        switch l.kind {
        case .code, .fenceClose:
            return false
        case .fenceOpen:
            guard caretInLine == l.length, !doc.fenceIsClosed(openAt: i) else { return false }
            let indent = String((lineText as String).prefix { $0 == " " })
            let fence = String((lineText as String).dropFirst(indent.count).prefix { $0 == "`" || $0 == "~" })
            insert("\n\(indent)\n\(indent)\(fence)", caretOffset: 1 + indent.count)
            return true
        case .bullet, .ordered:
            // 前缀 = 到第一个正文字符
            let prefixEnd = listPrefixEnd(l, lineText)
            if lineText.substring(from: prefixEnd).trimmingCharacters(in: .whitespaces).isEmpty {
                // 空项:结束列表(删掉前缀)
                replace(l.range, with: "")
                textView.setSelectedRange(NSRange(location: l.start, length: 0))
                return true
            }
            guard caretInLine >= prefixEnd else { return false }
            insert("\n" + nextListPrefix(l, lineText, prefixEnd), caretOffset: nil)
            return true
        case .quote:
            let prefix = l.spans.first.map { lineText.substring(with: $0.range) } ?? "> "
            if lineText.substring(from: prefix.utf16.count).trimmingCharacters(in: .whitespaces).isEmpty {
                replace(l.range, with: "")
                textView.setSelectedRange(NSRange(location: l.start, length: 0))
                return true
            }
            guard caretInLine >= prefix.utf16.count else { return false }
            insert("\n" + (prefix.hasSuffix(" ") ? prefix : prefix + " "), caretOffset: nil)
            return true
        default:
            return false
        }
    }

    private func listPrefixEnd(_ l: MDLine, _ t: NSString) -> Int {
        var end = 0
        for s in l.spans {
            switch s.kind {
            case .checkbox, .bullet, .number: end = max(end, s.range.upperBound)
            case .marker where s.range.location == (l.spans.first?.range.location ?? 0): end = max(end, s.range.upperBound)
            default: break
            }
        }
        while end < t.length, t.character(at: end) == 0x20 || t.character(at: end) == 0x09 { end += 1 }
        return end
    }

    private func nextListPrefix(_ l: MDLine, _ t: NSString, _ prefixEnd: Int) -> String {
        let s = t.substring(to: prefixEnd)
        let indent = String(s.prefix { $0 == " " || $0 == "\t" })
        switch l.kind {
        case .bullet(_, let task, _):
            let sym = s.dropFirst(indent.count).first.map(String.init) ?? "-"
            return indent + sym + " " + (task ? "[ ] " : "")
        case .ordered(_, let n, let task, _):
            let delim = s.contains(")") && !s.contains(".") ? ")" : "."
            return indent + "\(n + 1)\(delim) " + (task ? "[ ] " : "")
        default:
            return ""
        }
    }

    private func insert(_ s: String, caretOffset: Int?) {
        let sel = textView.selectedRange()
        replace(sel, with: s)
        let pos = sel.location + (caretOffset ?? s.utf16.count)
        textView.setSelectedRange(NSRange(location: pos, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    /// Tab / ⇧Tab:列表项缩进 / 反缩进 2 空格
    func handleTab(back: Bool) -> Bool {
        guard !isComposing, !doc.lines.isEmpty else { return false }
        processPending()
        let sel = textView.selectedRange()
        let i = doc.lineIndex(containing: sel.location)
        let l = doc.lines[i]
        guard l.kind.isListItem else { return false }
        if back {
            let ns = storage.mutableString
            var n = 0
            while n < 2, l.start + n < ns.length, ns.character(at: l.start + n) == 0x20 { n += 1 }
            guard n > 0 else { return true }
            replace(NSRange(location: l.start, length: n), with: "")
            textView.setSelectedRange(NSRange(location: max(l.start, sel.location - n), length: sel.length))
        } else {
            replace(NSRange(location: l.start, length: 0), with: "  ")
            textView.setSelectedRange(NSRange(location: sel.location + 2, length: sel.length))
        }
        return true
    }

    /// ⌘B / ⌘I:给选区包上 / 去掉强调标记
    func wrapSelection(_ marker: String) {
        let sel = textView.selectedRange()
        let ns = storage.mutableString
        let m = marker.utf16.count
        if sel.length == 0 {
            insert(marker + marker, caretOffset: m)
            return
        }
        let inner = ns.substring(with: sel)
        if sel.location >= m, sel.upperBound + m <= ns.length,
            ns.substring(with: NSRange(location: sel.location - m, length: m)) == marker,
            ns.substring(with: NSRange(location: sel.upperBound, length: m)) == marker
        {
            replace(NSRange(location: sel.location - m, length: sel.length + 2 * m), with: inner)
            textView.setSelectedRange(NSRange(location: sel.location - m, length: sel.length))
        } else {
            replace(sel, with: marker + inner + marker)
            textView.setSelectedRange(NSRange(location: sel.location + m, length: sel.length))
        }
    }

    /// 粘贴:剪贴板里只有图片(或图片文件)→ 存进 images/ 插入相对路径;其余按纯文本粘贴
    func handlePaste() -> Bool {
        let pb = NSPasteboard.general
        var images: [(Data, String)] = []
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            for u in urls {
                let ext = u.pathExtension.lowercased()
                guard ["png", "jpg", "jpeg", "gif", "webp"].contains(ext), let d = try? Data(contentsOf: u) else { continue }
                images.append((d, ext == "jpeg" ? "jpg" : ext))
            }
            if images.isEmpty { return false }
        } else if pb.string(forType: .string) == nil {
            if let d = pb.data(forType: .png) {
                images.append((d, "png"))
            } else if let t = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: t), let png = rep.representation(using: .png, properties: [:]) {
                images.append((png, "png"))
            }
        }
        guard !images.isEmpty, let onPasteImage else { return false }
        let at = textView.selectedRange()
        Task { @MainActor in
            var parts: [String] = []
            for (d, ext) in images {
                if let rel = await onPasteImage(d, ext) { parts.append("![](\(rel))") }
            }
            guard !parts.isEmpty else { return }
            let ns = storage.mutableString
            let r = clamp(at, ns.length)
            let needLead = r.location > 0 && ns.character(at: r.location - 1) != 0x0A
            let s = (needLead ? "\n" : "") + parts.joined(separator: "\n") + "\n"
            textView.setSelectedRange(r)
            insert(s, caretOffset: nil)
        }
        return true
    }

    // MARK: - 查找

    func showFindBar() {
        textView.window?.makeFirstResponder(textView)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(item)
    }

    func findAction(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        textView.performTextFinderAction(item)
    }

    /// 定位第一处命中(全局搜索打开笔记后),并把词放进查找条,⌘G 可继续
    func reveal(query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let r = storage.mutableString.range(of: q, options: [.caseInsensitive])
        let fp = NSPasteboard(name: .find)
        fp.clearContents()
        fp.setString(q, forType: .string)
        guard r.location != NSNotFound else { return }
        textView.window?.makeFirstResponder(textView)
        textView.setSelectedRange(r)
        textView.scrollRangeToVisible(r)
        textView.showFindIndicator(for: r)
    }
}

enum NoteCommand {
    case globalSearch, newNote, save, close
}

/// NSTextView 子类:首击即响应、点复选框 / ⌘ 点链接、回车续列表、粘贴图片、无主菜单时的编辑快捷键。
final class NoteTextView: NSTextView {
    weak var editor: NoteEditor?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let handled = MainActor.assumeIsolated { editor?.handleClick(at: p, event: event) ?? false }
        if handled { return }
        super.mouseDown(with: event)
        // 跟踪循环结束(鼠标已松开):这时再切活动块
        MainActor.assumeIsolated { editor?.updateActiveBlock() }
    }

    override func insertNewline(_ sender: Any?) {
        let handled = MainActor.assumeIsolated { editor?.handleNewline() ?? false }
        if !handled { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) {
        let handled = MainActor.assumeIsolated { editor?.handleTab(back: false) ?? false }
        if !handled { super.insertTab(sender) }
    }

    override func insertBacktab(_ sender: Any?) {
        let handled = MainActor.assumeIsolated { editor?.handleTab(back: true) ?? false }
        if !handled { super.insertBacktab(sender) }
    }

    override func paste(_ sender: Any?) {
        let handled = MainActor.assumeIsolated { editor?.handlePaste() ?? false }
        if !handled { pasteAsPlainText(sender) }
    }

    /// Esc:收起查找条,否则交给窗口(关搜索浮层等)。NSTextView 默认把 Esc 当「补全」弹候选词
    override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated {
            if enclosingScrollView?.isFindBarVisible == true {
                editor?.findAction(.hideFindInterface)
            } else {
                (window as? NotePanel)?.controller?.escape()
            }
        }
    }

    override func unmarkText() {
        super.unmarkText()
        // 组字结束:补设组字期间攒下的样式
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.editor?.processPending() } }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let wasComposing = hasMarkedText()
        super.insertText(string, replacementRange: replacementRange)
        if wasComposing {
            MainActor.assumeIsolated { editor?.processPending() }
        }
    }
}

/// 段落装饰:代码块底(连续圆角)、引用左条、分隔线、内联图片;复选框与列表圆点画在占位字符上。
final class NoteLayoutFragment: NSTextLayoutFragment {
    private var paragraph: NSAttributedString? { (textElement as? NSTextParagraph)?.attributedString }

    private var containerWidth: CGFloat { textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width }

    override var renderingSurfaceBounds: CGRect {
        let base = super.renderingSurfaceBounds
        let full = CGRect(x: -layoutFragmentFrame.minX, y: 0, width: containerWidth, height: layoutFragmentFrame.height)
        return base.union(full)
    }

    override func draw(at point: CGPoint, in ctx: CGContext) {
        guard let para = paragraph, para.length > 0 else {
            super.draw(at: point, in: ctx)
            return
        }
        let decor = para.attribute(.noteDecor, at: 0, effectiveRange: nil) as? NoteDecor
        let h = layoutFragmentFrame.height
        let x0 = point.x - layoutFragmentFrame.minX
        let w = containerWidth
        if let decor {
            switch decor.kind {
            case .code(let first, let last):
                let r = CGRect(x: x0 + 4, y: point.y - (first ? 0 : 1), width: w - 8, height: h + (first ? 0 : 1) + (last ? 0 : 1))
                let path = Self.roundedRect(r, radius: 7, top: first, bottom: last)
                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(NoteStyle.codeBG.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            case .quote(let depth):
                ctx.saveGState()
                ctx.setFillColor(NoteStyle.accent.cgColor)
                for d in 0..<max(1, depth) {
                    let bar = CGRect(x: x0 + 4 + CGFloat(d) * 14, y: point.y + 1, width: 3, height: max(2, h - 2))
                    ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
                }
                ctx.fillPath()
                ctx.restoreGState()
            case .hr:
                ctx.saveGState()
                ctx.setFillColor(NoteStyle.separator.cgColor)
                ctx.fill(CGRect(x: x0 + 6, y: point.y + floor(h / 2), width: w - 12, height: 1))
                ctx.restoreGState()
            case .image(let img, let size, _):
                let r = CGRect(x: x0 + 6, y: point.y + 5, width: size.width, height: size.height)
                ctx.saveGState()
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: 9, cornerHeight: 9, transform: nil))
                ctx.clip()
                if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    // CGContext 原点在左上(翻转),图片要再翻一次
                    ctx.translateBy(x: r.minX, y: r.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(cg, in: CGRect(origin: .zero, size: r.size))
                }
                ctx.restoreGState()
                ctx.saveGState()
                ctx.setStrokeColor(NoteStyle.codeBorder.cgColor)
                ctx.setLineWidth(0.5)
                ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 9, cornerHeight: 9, transform: nil))
                ctx.strokePath()
                ctx.restoreGState()
            }
        }
        super.draw(at: point, in: ctx)
        drawMarkers(para, at: point, in: ctx)
    }

    private func drawMarkers(_ para: NSAttributedString, at point: CGPoint, in ctx: CGContext) {
        let full = NSRange(location: 0, length: para.length)
        para.enumerateAttribute(.noteCheckbox, in: full) { v, r, _ in
            guard let on = (v as? NSNumber)?.boolValue, let box = charBox(r) else { return }
            let side: CGFloat = 13
            let rect = CGRect(x: point.x + box.midX - side / 2, y: point.y + box.midY - side / 2, width: side, height: side)
            ctx.saveGState()
            let path = CGPath(roundedRect: rect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            if on {
                ctx.addPath(path)
                ctx.setFillColor(NoteStyle.accent.cgColor)
                ctx.fillPath()
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.6)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.move(to: CGPoint(x: rect.minX + 3.2, y: rect.midY + 0.2))
                ctx.addLine(to: CGPoint(x: rect.minX + 5.6, y: rect.maxY - 3.4))
                ctx.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.minY + 3.6))
                ctx.strokePath()
            } else {
                ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.6, dy: 0.6), cornerWidth: 3.2, cornerHeight: 3.2, transform: nil))
                ctx.setStrokeColor(NoteStyle.text2.cgColor)
                ctx.setLineWidth(1.2)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
        para.enumerateAttribute(.noteBullet, in: full) { v, r, _ in
            guard v != nil, let box = charBox(r) else { return }
            let d: CGFloat = 5
            ctx.saveGState()
            ctx.setFillColor(NoteStyle.text2.cgColor)
            ctx.fillEllipse(in: CGRect(x: point.x + box.midX - d / 2, y: point.y + box.midY - d / 2, width: d, height: d))
            ctx.restoreGState()
        }
    }

    /// 字符范围在片段坐标里的框(取所在行的基线与字体推算竖直中心)
    private func charBox(_ r: NSRange) -> CGRect? {
        for lf in textLineFragments {
            let cr = lf.characterRange
            guard r.location >= cr.location, r.location < cr.upperBound else { continue }
            let a = lf.locationForCharacter(at: r.location)
            let b = lf.locationForCharacter(at: min(r.upperBound, cr.upperBound))
            let o = lf.typographicBounds.origin
            // 复选框 / 圆点只出现在列表行(正文字号):按正文字体的大写高度居中
            let baseline = o.y + lf.glyphOrigin.y
            let midY = baseline - NoteStyle.body.capHeight / 2
            return CGRect(x: o.x + a.x, y: midY - 6, width: max(8, b.x - a.x), height: 12)
        }
        return nil
    }

    static func roundedRect(_ r: CGRect, radius: CGFloat, top: Bool, bottom: Bool) -> CGPath {
        let p = CGMutablePath()
        let tr = top ? radius : 0, br = bottom ? radius : 0
        p.move(to: CGPoint(x: r.minX + tr, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        if tr > 0 { p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + tr), radius: tr) }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        if br > 0 { p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.maxX - br, y: r.maxY), radius: br) }
        p.addLine(to: CGPoint(x: r.minX + br, y: r.maxY))
        if br > 0 { p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY - br), radius: br) }
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tr))
        if tr > 0 { p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + tr, y: r.minY), radius: tr) }
        p.closeSubpath()
        return p
    }
}
