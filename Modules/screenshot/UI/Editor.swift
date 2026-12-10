import AppKit

/// 标注工具(与 0.4.x 相同的一套;0.4.x 没有椭圆/画笔/序号,这里也不凭空加)
enum ShotTool: String, Sendable {
    case none, rect, arrow, mosaic, text, dropper
}

/// 一个标注。坐标/尺寸单位都是「图像点」(像素 / 屏幕缩放),左上原点——
/// 显示时 × 视图缩放,导出时 × 像素缩放,所以导出永远是原图分辨率(0.4.x 编辑后导出会缩水)。
struct ShotMark: Identifiable {
    enum Kind { case rect, arrow, mosaic, text }
    let id = UUID()
    var kind: Kind
    var p0: CGPoint
    var p1: CGPoint
    var color: NSColor
    var lineWidth: CGFloat
    var text = ""
    var fontSize: CGFloat = 24
    /// 拖框创建的文字:固定宽度自动折行
    var wrapWidth: CGFloat?

    var rect: CGRect { CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y), width: abs(p1.x - p0.x), height: abs(p1.y - p0.y)) }
}

/// 文字颜色板(0.4.x 原值)
let shotPalette: [(String, NSColor)] = [
    ("红", NSColor(srgbRed: 1, green: 59 / 255, blue: 48 / 255, alpha: 1)),
    ("黄", NSColor(srgbRed: 1, green: 214 / 255, blue: 10 / 255, alpha: 1)),
    ("蓝", NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1)),
    ("绿", NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 1)),
    ("黑", .black),
    ("灰", NSColor(srgbRed: 142 / 255, green: 142 / 255, blue: 147 / 255, alpha: 1)),
    ("白", .white),
]

/// 截图编辑画布。覆盖层内联编辑与钉图共用。
/// 工具为 none 且没在打字时不接鼠标(`hitTest` 返回 nil),事件落到下层:覆盖层拿去调选区,钉图拿去拖窗口。
@MainActor
final class EditorView: NSView {
    private(set) var base: CGImage
    /// 像素 / 图像点
    let imageScale: CGFloat
    private(set) var marks: [ShotMark] = []
    private(set) var mirrored = false
    private(set) var rotated = 0
    var tool: ShotTool = .none {
        didSet {
            if tool != oldValue { commitText() }
            window?.invalidateCursorRects(for: self)
            onChange?()
        }
    }
    var color: NSColor = shotPalette[0].1
    /// 文字字号(屏幕上看到的大小,8–32)
    var fontSize: CGFloat = 24
    var onChange: (() -> Void)?
    /// 取色采样回调(按下/拖动时持续回调;点在本视图坐标,翻转坐标系)。宿主据此弹色块(0.4.x .swatch)
    var onSample: ((PickedColor, CGPoint) -> Void)?

    private var draft: ShotMark?
    private var textDrag: CGRect?
    private var dragStart: CGPoint?
    private var editing: (view: MarkTextView, mark: ShotMark)?
    private var mosaicCache: [UUID: CGImage] = [:]

    init(base: CGImage, imageScale: CGFloat) {
        self.base = base
        self.imageScale = imageScale
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 图像点尺寸
    var imageSize: CGSize { CGSize(width: CGFloat(base.width) / imageScale, height: CGFloat(base.height) / imageScale) }
    var viewScale: CGFloat { bounds.width / max(imageSize.width, 1) }
    var isEdited: Bool { !marks.isEmpty || mirrored || rotated != 0 || editing != nil }
    var canUndo: Bool { !marks.isEmpty || editing != nil }
    var isTyping: Bool { editing != nil }

    /// 换底图(覆盖层调整选区后重新裁剪)。只在还没有标注时调用。
    func setBase(_ img: CGImage) {
        base = img
        marks = []
        mosaicCache = [:]
        mirrored = false
        rotated = 0
        needsDisplay = true
    }

    private func toImage(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / viewScale, y: p.y / viewScale) }

    // MARK: - 渲染

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        render(ctx, unit: viewScale, live: true)
    }

    /// 在左上原点的上下文里画底图 + 标注。unit = 目标单位 / 图像点。
    func render(_ ctx: CGContext, unit: CGFloat, live: Bool) {
        let size = CGSize(width: imageSize.width * unit, height: imageSize.height * unit)
        drawImage(ctx, base, in: CGRect(origin: .zero, size: size))
        var all = marks
        if live, let draft { all.append(draft) }
        for m in all { draw(m, ctx: ctx, unit: unit) }
        if live, let r = textDrag {
            let vr = CGRect(x: r.minX * unit, y: r.minY * unit, width: r.width * unit, height: r.height * unit)
            ctx.setFillColor(NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.08).cgColor)
            ctx.fill(vr)
            ctx.setStrokeColor(NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.9).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [5, 4])
            ctx.stroke(vr)
            ctx.setLineDash(phase: 0, lengths: [])
        }
    }

    /// 上下文是翻转的(左上原点),CGImage 要局部再翻一次才不倒
    private func drawImage(_ ctx: CGContext, _ img: CGImage, in r: CGRect, smooth: Bool = true) {
        ctx.saveGState()
        ctx.interpolationQuality = smooth ? .high : .none
        ctx.translateBy(x: r.minX, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: r.size))
        ctx.restoreGState()
    }

    private func draw(_ m: ShotMark, ctx: CGContext, unit: CGFloat) {
        let r = CGRect(x: m.rect.minX * unit, y: m.rect.minY * unit, width: m.rect.width * unit, height: m.rect.height * unit)
        switch m.kind {
        case .rect:
            ctx.setStrokeColor(m.color.cgColor)
            ctx.setLineWidth(m.lineWidth * unit)
            ctx.setLineJoin(.round)
            ctx.stroke(r)
        case .arrow:
            let a = CGPoint(x: m.p0.x * unit, y: m.p0.y * unit), b = CGPoint(x: m.p1.x * unit, y: m.p1.y * unit)
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 1 else { return }
            let ang = atan2(b.y - a.y, b.x - a.x)
            let head = max(11 * m.lineWidth / 3 * unit, len * 0.22)
            let base = CGPoint(x: b.x - cos(ang) * head * 0.8, y: b.y - sin(ang) * head * 0.8)
            ctx.setStrokeColor(m.color.cgColor)
            ctx.setFillColor(m.color.cgColor)
            ctx.setLineWidth(m.lineWidth * unit)
            ctx.setLineCap(.round)
            ctx.move(to: a)
            ctx.addLine(to: base)
            ctx.strokePath()
            ctx.move(to: b)
            ctx.addLine(to: CGPoint(x: b.x - cos(ang - 0.45) * head, y: b.y - sin(ang - 0.45) * head))
            ctx.addLine(to: CGPoint(x: b.x - cos(ang + 0.45) * head, y: b.y - sin(ang + 0.45) * head))
            ctx.closePath()
            ctx.fillPath()
        case .mosaic:
            guard r.width >= 1, r.height >= 1, let small = mosaicImage(m) else { return }
            drawImage(ctx, small, in: r, smooth: false)
        case .text:
            let s = attributed(m, unit: unit)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            if let w = m.wrapWidth {
                s.draw(with: CGRect(x: m.p0.x * unit, y: m.p0.y * unit, width: w * unit, height: 100_000), options: [.usesLineFragmentOrigin])
            } else {
                s.draw(at: CGPoint(x: m.p0.x * unit, y: m.p0.y * unit))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    func attributed(_ m: ShotMark, unit: CGFloat) -> NSAttributedString {
        let size = m.fontSize * unit
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = size * 1.28
        para.maximumLineHeight = size * 1.28
        para.lineBreakMode = .byWordWrapping
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(m.color == .white ? 0.32 : 0.24)
        shadow.shadowBlurRadius = 1 * unit
        shadow.shadowOffset = NSSize(width: 0, height: -0.5 * unit)
        return NSAttributedString(
            string: m.text,
            attributes: [.font: NSFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: m.color, .paragraphStyle: para, .shadow: shadow])
    }

    /// 马赛克:从底图(不含标注)缩小采样,关插值放大
    private func mosaicImage(_ m: ShotMark) -> CGImage? {
        if let c = mosaicCache[m.id] { return c }
        let r = m.rect
        let px = CGRect(x: r.minX * imageScale, y: r.minY * imageScale, width: r.width * imageScale, height: r.height * imageScale).integral
            .intersection(CGRect(x: 0, y: 0, width: base.width, height: base.height))
        guard px.width >= 1, px.height >= 1, let crop = base.cropping(to: px) else { return nil }
        let block = max(7, min(r.width, r.height) / 8) * imageScale
        let w = max(1, Int(px.width / block)), h = max(1, Int(px.height / block))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        c.interpolationQuality = .medium
        c.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        let img = c.makeImage()
        if draft?.id != m.id { mosaicCache[m.id] = img }  // 拖动中的草稿每帧都变,不缓存
        return img
    }

    /// 原图分辨率导出(含标注)
    func renderImage() -> CGImage? {
        commitText()
        guard !isEdited else { return renderComposite() }
        return base
    }

    private func renderComposite() -> CGImage? {
        guard let ctx = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(base.height))
        ctx.scaleBy(x: 1, y: -1)
        render(ctx, unit: imageScale, live: false)
        return ctx.makeImage()
    }

    // MARK: - 镜像 / 旋转(不进撤销栈,与 0.4.x 相同;标注坐标跟着变换)

    func flipHorizontal() {
        commitText()
        guard let img = transformed(width: base.width, height: base.height, { c in
            c.translateBy(x: CGFloat(self.base.width), y: 0)
            c.scaleBy(x: -1, y: 1)
        }) else { return }
        let w = imageSize.width
        base = img
        mirrored.toggle()
        for i in marks.indices where marks[i].kind != .text {
            marks[i].p0.x = w - marks[i].p0.x
            marks[i].p1.x = w - marks[i].p1.x
        }
        mosaicCache = [:]
        needsDisplay = true
        onChange?()
    }

    /// 顺时针 90°。返回新的图像点尺寸(钉图据此改窗口大小)
    @discardableResult
    func rotateClockwise() -> CGSize {
        commitText()
        let h = imageSize.height
        guard let img = transformed(width: base.height, height: base.width, { c in
            c.translateBy(x: 0, y: CGFloat(self.base.width))
            c.rotate(by: -.pi / 2)
        }) else { return imageSize }
        base = img
        rotated = (rotated + 1) % 4
        for i in marks.indices {
            let (a, b) = (marks[i].p0, marks[i].p1)
            marks[i].p0 = CGPoint(x: h - a.y, y: a.x)
            marks[i].p1 = CGPoint(x: h - b.y, y: b.x)
        }
        mosaicCache = [:]
        needsDisplay = true
        onChange?()
        return imageSize
    }

    private func transformed(width: Int, height: Int, _ t: (CGContext) -> Void) -> CGImage? {
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        t(c)
        c.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        return c.makeImage()
    }

    // MARK: - 撤销

    func undo() {
        if let e = editing {
            e.view.removeFromSuperview()
            editing = nil
        } else if !marks.isEmpty {
            let m = marks.removeLast()
            mosaicCache[m.id] = nil
        }
        needsDisplay = true
        onChange?()
    }

    // MARK: - 鼠标

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard tool != .none || editing != nil else { return nil }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        switch tool {
        case .none: break
        case .text: addCursorRect(bounds, cursor: .iBeam)
        default: addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func mouseDown(with e: NSEvent) {
        let p = toImage(convert(e.locationInWindow, from: nil))
        if editing != nil {
            commitText()
            if tool == .text { return }  // 点别处 = 提交,不立刻开新的
        }
        dragStart = p
        switch tool {
        case .rect, .arrow, .mosaic:
            let kind: ShotMark.Kind = tool == .rect ? .rect : tool == .arrow ? .arrow : .mosaic
            draft = ShotMark(kind: kind, p0: p, p1: p, color: color, lineWidth: 3 / viewScale)
        case .text:
            if let i = marks.lastIndex(where: { $0.kind == .text && textBounds($0).contains(p) }) {
                let m = marks.remove(at: i)  // 点已有文字 → 取出来重新编辑
                color = m.color
                fontSize = (m.fontSize * viewScale).rounded()
                needsDisplay = true
                beginText(m)
                dragStart = nil
                onChange?()
            }
        case .dropper:
            pick(at: p, event: e)
        case .none:
            break
        }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let s = dragStart else { return }
        let p = toImage(convert(e.locationInWindow, from: nil))
        let clamped = CGPoint(x: min(max(p.x, 0), imageSize.width), y: min(max(p.y, 0), imageSize.height))
        switch tool {
        case .rect, .arrow, .mosaic:
            draft?.p1 = clamped
            needsDisplay = true
        case .text:
            textDrag = CGRect(x: min(s.x, clamped.x), y: min(s.y, clamped.y), width: abs(clamped.x - s.x), height: abs(clamped.y - s.y))
            needsDisplay = true
        case .dropper:
            pick(at: clamped, event: e)
        case .none:
            break
        }
    }

    override func mouseUp(with e: NSEvent) {
        defer {
            dragStart = nil
            draft = nil
            textDrag = nil
            needsDisplay = true
        }
        guard let s = dragStart else { return }
        let minDim = 4 / viewScale
        switch tool {
        case .rect, .arrow, .mosaic:
            if var d = draft, max(abs(d.p1.x - d.p0.x), abs(d.p1.y - d.p0.y)) > minDim {
                if d.kind == .mosaic { d = ShotMark(kind: .mosaic, p0: d.p0, p1: d.p1, color: d.color, lineWidth: d.lineWidth) }
                marks.append(d)
                onChange?()
            }
        case .text:
            var m = ShotMark(kind: .text, p0: s, p1: s, color: color, lineWidth: 0, fontSize: fontSize / viewScale)
            if let r = textDrag, r.width > imageSize.width * 0.035, r.height > imageSize.height * 0.012 {
                m.p0 = r.origin
                if r.width > m.fontSize * 2.2 { m.wrapWidth = r.width }
            }
            beginText(m)
        case .dropper:
            break
        case .none:
            break
        }
    }

    // MARK: - 取色

    private func pick(at p: CGPoint, event: NSEvent) {
        let px = Int(p.x * imageScale), py = Int(p.y * imageScale)
        guard px >= 0, py >= 0, px < base.width, py < base.height, let one = base.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)) else { return }
        var rgba = [UInt8](repeating: 0, count: 4)
        guard let c = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        c.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        onSample?(PickedColor(r: Int(rgba[0]), g: Int(rgba[1]), b: Int(rgba[2])), convert(event.locationInWindow, from: nil))
    }

    // MARK: - 文字

    func textBounds(_ m: ShotMark) -> CGRect {
        let s = attributed(m, unit: 1)
        let size = s.boundingRect(with: CGSize(width: m.wrapWidth ?? 100_000, height: 100_000), options: [.usesLineFragmentOrigin]).size
        let pad = max(7, m.fontSize * 0.26)
        return CGRect(x: m.p0.x, y: m.p0.y, width: m.wrapWidth ?? size.width, height: size.height).insetBy(dx: -pad, dy: -pad)
    }

    private func beginText(_ m: ShotMark) {
        var m = m
        m.color = color
        m.fontSize = fontSize / viewScale
        let tv = MarkTextView(frame: .zero)
        tv.string = m.text
        tv.onCommit = { [weak self] in self?.commitText() }
        tv.onCancel = { [weak self] in self?.undo() }
        tv.onResize = { [weak self] in self?.layoutEditing() }
        editing = (tv, m)
        applyEditingStyle()
        addSubview(tv)
        layoutEditing()
        window?.makeFirstResponder(tv)
        onChange?()
    }

    /// 打字中改颜色/字号
    func applyEditingStyle() {
        guard let e = editing else { return }
        e.view.font = .systemFont(ofSize: fontSize, weight: .bold)
        let para = NSMutableParagraphStyle()  // 与渲染同行高,提交前后不跳
        para.minimumLineHeight = fontSize * 1.28
        para.maximumLineHeight = fontSize * 1.28
        e.view.defaultParagraphStyle = para
        e.view.typingAttributes[.paragraphStyle] = para
        e.view.textColor = color
        e.view.insertionPointColor = color
        editing?.mark.color = color
        editing?.mark.fontSize = fontSize / viewScale
        layoutEditing()
    }

    private func layoutEditing() {
        guard let e = editing else { return }
        let origin = CGPoint(x: e.mark.p0.x * viewScale, y: e.mark.p0.y * viewScale)
        e.view.fitTo(origin: origin, wrapWidth: e.mark.wrapWidth.map { $0 * viewScale }, maxWidth: bounds.width - origin.x)
    }

    func commitText() {
        guard let e = editing else { return }
        editing = nil
        e.view.removeFromSuperview()
        var m = e.mark
        m.text = e.view.string.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        if !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { marks.append(m) }
        window?.makeFirstResponder(superview)
        needsDisplay = true
        onChange?()
    }
}

/// 标注打字框:透明底、虚线边框;⌘↩ 提交,Esc 只丢弃本次文字(0.4.x 会冒泡把整个截图取消)
final class MarkTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onResize: (() -> Void)?

    override init(frame: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        setup()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setup()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        drawsBackground = true
        backgroundColor = NSColor.black.withAlphaComponent(0.16)
        isRichText = false
        allowsUndo = true
        textContainerInset = NSSize(width: 2, height: 2)
        textContainer?.lineFragmentPadding = 0
        wantsLayer = true
        layer?.borderColor = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.86).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 3
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 {  // Esc
            onCancel?()
            return
        }
        if (e.keyCode == 36 || e.keyCode == 76), e.modifierFlags.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: e)
    }

    override func didChangeText() {
        super.didChangeText()
        onResize?()
    }

    func fitTo(origin: CGPoint, wrapWidth: CGFloat?, maxWidth: CGFloat) {
        guard let lm = layoutManager, let tc = textContainer else { return }
        let size = font?.pointSize ?? 24
        if let w = wrapWidth {
            tc.containerSize = CGSize(width: w, height: .greatestFiniteMagnitude)
            tc.widthTracksTextView = false
        } else {
            tc.containerSize = CGSize(width: max(maxWidth, 96), height: .greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let w = max(96, (wrapWidth ?? used.width + size) + 4)
        let h = max(34, used.height + 4, size * 1.28 + 4)
        frame = CGRect(x: origin.x - 2, y: origin.y - 2, width: w, height: h)
    }
}
