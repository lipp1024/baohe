import AppKit
import PBoxKit
import SwiftUI
import VisionKit

/// 钉图(桌面悬浮截图)。每张一个窗口,可同时多张。
/// - 默认钉在截图原位、原尺寸(太大才缩到长边 460,居中级联)
/// - 文字可直接框选:系统 Live Text(VisionKit),取代 0.4.x 逐字 span 的自制方案;松手弹「复制 | 翻译」气泡
///   (翻译引擎见截图设置);二维码点按即开
/// - 取色:色块 + 可点的 HEX / RGB 复制按钮(0.4.x .swatch)
/// - 悬停显示工具条与左上角关闭按钮;双指捏合 / ⌘= ⌘- 缩放;Esc 关闭;↩ 复制并关闭
@MainActor
final class PinManager {
    private weak var model: ShotModel?
    private(set) var pins: [PinPanel] = []
    private var seq = 0

    init(model: ShotModel) {
        self.model = model
    }

    func open(_ img: CGImage, scale: CGFloat, at sel: CGRect?) {
        guard let model else { return }
        seq += 1
        let p = PinPanel(image: img, scale: scale, model: model)
        p.onClose = { [weak self, weak p] in self?.pins.removeAll { $0 === p } }
        let pts = CGSize(width: CGFloat(img.width) / scale, height: CGFloat(img.height) / scale)
        let screen = NSScreen.screens.first { $0.frame.contains(sel.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        var size = pts
        var origin: CGPoint
        if let sel, pts.width <= vf.width * 0.9, pts.height + PinView.bar <= vf.height * 0.9 {
            origin = CGPoint(x: sel.minX, y: sel.minY - PinView.bar)  // 原位原大
        } else {
            let long = max(pts.width, pts.height)
            let k = long > 460 ? 460 / long : long < 60 ? 60 / long : 1
            size = CGSize(width: pts.width * k, height: pts.height * k)
            let off = CGFloat(seq % 6) * 26
            origin = CGPoint(x: vf.midX - size.width / 2 + off, y: vf.midY - size.height / 2 - off)
        }
        let win = p.frameFor(imageSize: size)
        origin.x -= (win.width - size.width) / 2
        var f = CGRect(origin: origin, size: win)
        f.origin.x = min(max(f.minX, vf.minX), vf.maxX - f.width)
        f.origin.y = min(max(f.minY, vf.minY), vf.maxY - f.height)
        p.setFrame(f, display: true)
        PBoxFocus.makeKey(p)
        pins.append(p)
    }

    func closeAll() {
        for p in pins { p.close() }
        pins = []
    }

    /// 唤醒 / 屏幕变化:跑出屏外的拉回来
    func revalidate() {
        for p in pins where !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(p.frame) }) {
            let vf = NSScreen.main?.visibleFrame ?? .zero
            p.setFrameOrigin(CGPoint(x: vf.midX - p.frame.width / 2, y: vf.midY - p.frame.height / 2))
        }
    }
}

final class PinPanel: NSPanel, NSWindowDelegate {
    var onClose: (() -> Void)?
    let pinView: PinView

    @MainActor
    init(image: CGImage, scale: CGFloat, model: ShotModel) {
        pinView = PinView(image: image, scale: scale, model: model)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow
        contentView = pinView
        delegate = self
        pinView.panel = self
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    @MainActor
    func frameFor(imageSize s: CGSize) -> CGSize {
        CGSize(width: max(s.width, pinView.minBarWidth), height: s.height + PinView.bar)
    }

    /// 缩放时锁住图片比例(高度驱动)
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        MainActor.assumeIsolated {
            let aspect = pinView.aspect
            let h = max(60, frameSize.height - PinView.bar)
            return frameFor(imageSize: CGSize(width: h * aspect, height: h))
        }
    }

    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { onClose?() }
    }

    override func keyDown(with e: NSEvent) {
        let handled = MainActor.assumeIsolated { pinView.key(e) }
        if !handled { super.keyDown(with: e) }
    }

    override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { pinView.closePin() }
    }

    override func magnify(with e: NSEvent) {
        MainActor.assumeIsolated { pinView.zoom(by: 1 + e.magnification) }
    }
}

@MainActor
final class PinView: NSView {
    static let bar: CGFloat = 44
    weak var panel: PinPanel?
    let editor: EditorView
    private weak var model: ShotModel?
    private let tb = ToolbarState()
    private var toolbar: NSHostingView<ShotToolbar>!
    private var closeButton: NSHostingView<AnyView>!
    let live: LiveTextLayer
    private let swatch = SwatchPresenter()
    private var hovering = false

    var aspect: CGFloat { editor.imageSize.width / max(editor.imageSize.height, 1) }
    var minBarWidth: CGFloat { toolbar.fittingSize.width + 16 }

    init(image: CGImage, scale: CGFloat, model: ShotModel) {
        editor = EditorView(base: image, imageScale: scale)
        live = LiveTextLayer(model: model)
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 6
        editor.layer?.masksToBounds = true
        addSubview(editor)
        live.bubbleContainer = self
        addSubview(live)
        tb.hidden = model.hiddenTools
        toolbar = NSHostingView(
            rootView: ShotToolbar(
                state: tb, groups: pinGroups, action: { [weak self] in self?.action($0) },
                onColor: { [weak self] i in
                    self?.tb.colorIndex = i
                    self?.editor.color = shotPalette[i].1
                    self?.editor.applyEditingStyle()
                },
                onSize: { [weak self] s in
                    self?.tb.fontSize = s
                    self?.editor.fontSize = s
                    self?.editor.applyEditingStyle()
                }))
        toolbar.alphaValue = 0
        addSubview(toolbar)
        closeButton = NSHostingView(rootView: AnyView(PBoxCloseButton(help: "关闭(Esc)") { [weak self] in self?.closePin() }))
        closeButton.alphaValue = 0
        addSubview(closeButton)
        editor.onChange = { [weak self] in self?.sync() }
        editor.onSample = { [weak self] c, p in
            guard let self else { return }
            swatch.show(c, in: self, at: editor.convert(p, to: self))
        }
        swatch.onCopy = { [weak model] v, label in
            model?.copyText(v)
            ShotHUD.show(label)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        applyBorder()
        analyze()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func applyBorder() {
        guard let model else { return }
        let bw = (model.cfg.border ?? true) ? CGFloat(model.cfg.borderWidth ?? 2) : 0
        editor.layer?.borderWidth = bw
        editor.layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
    }

    /// 系统 Live Text:框选文字、二维码点按
    private func analyze() {
        live.analyze(editor.base)
    }

    override func layout() {
        super.layout()
        let area = CGRect(x: 0, y: Self.bar, width: bounds.width, height: bounds.height - Self.bar)
        let h = area.height, w = min(area.width, h * aspect)
        let img = CGRect(x: area.midX - w / 2, y: area.minY, width: w, height: h)
        editor.frame = img
        live.frame = img
        let ts = toolbar.fittingSize
        toolbar.frame = CGRect(x: bounds.midX - ts.width / 2, y: (Self.bar - ts.height) / 2 + (tb.tool == .none ? 0 : 0), width: ts.width, height: ts.height)
        let cs = closeButton.fittingSize
        closeButton.frame = CGRect(x: img.minX + 4, y: img.maxY - cs.height - 4, width: cs.width, height: cs.height)
    }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }

    private func setHover(_ on: Bool) {
        hovering = on
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.16
            toolbar.animator().alphaValue = on || tb.tool != .none ? 1 : 0
            closeButton.animator().alphaValue = on ? 1 : 0
        }
    }

    private func sync() {
        tb.tool = editor.tool
        tb.canUndo = editor.canUndo
        if let i = shotPalette.firstIndex(where: { $0.1 == editor.color }) { tb.colorIndex = i }
        tb.fontSize = editor.fontSize
        // 有工具或改过图时收起 Live Text(否则框选文字与画标注抢鼠标,改图后文字位置也对不上)
        live.isHidden = editor.tool != .none || editor.isEdited
        if editor.tool != .dropper { swatch.hide() }
        // 工具条变宽(颜色行)时窗口别比它窄
        if let p = panel, p.frame.width < minBarWidth {
            var f = p.frame
            f.origin.x -= (minBarWidth - f.width) / 2
            f.size.width = minBarWidth
            p.setFrame(f, display: true)
        }
        needsLayout = true
    }

    func zoom(by k: CGFloat) {
        guard let p = panel else { return }
        let cur = editor.frame.size
        let natural = editor.imageSize
        let h = min(max(cur.height * k, max(60, natural.height * 0.2)), natural.height * 3)
        let size = p.frameFor(imageSize: CGSize(width: h * aspect, height: h))
        let f = p.frame
        p.setFrame(CGRect(x: f.midX - size.width / 2, y: f.midY - size.height / 2, width: size.width, height: size.height), display: true)
    }

    func closePin() {
        swatch.hide()
        live.reset()
        editor.commitText()
        panel?.close()
    }

    private func action(_ item: ToolItem) {
        guard let model else { return }
        if let t = item.tool {
            editor.tool = editor.tool == t ? .none : t
            return
        }
        switch item {
        case .copy:
            if let img = editor.renderImage() { model.copy(img) }
        case .done:
            if let img = editor.renderImage() { model.copy(img, silent: true) }
            ShotHUD.show("已复制到剪贴板")
            closePin()
        case .qr:
            guard let img = editor.renderImage() else { return }
            Task { tb.codes = await model.detectCodes(img) }
        case .flip:
            editor.flipHorizontal()
            analyze()
        case .rotate:
            let natural = editor.rotateClockwise()
            if let p = panel {
                let k = editor.frame.height / max(natural.width, 1)  // 保持当前缩放
                let size = p.frameFor(imageSize: CGSize(width: natural.width * k, height: natural.height * k))
                let f = p.frame
                p.setFrame(CGRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height), display: true)
            }
            analyze()
        case .undo:
            editor.undo()
        case .save:
            if let img = editor.renderImage() { model.saveWithPanel(img) }
        case .ocr:
            if let img = editor.renderImage() { model.ocrToPad(img) }
        default:
            break
        }
    }

    /// 返回 true = 已处理
    func key(_ e: NSEvent) -> Bool {
        let cmd = e.modifierFlags.contains(.command)
        switch (e.keyCode, cmd) {
        case (53, _): closePin()
        case (36, false), (76, false): action(.done)
        case (6, true): editor.undo()
        case (1, true): action(.save)
        case (24, true): zoom(by: 1.15)  // ⌘=
        case (27, true): zoom(by: 1 / 1.15)  // ⌘-
        case (8, true):  // ⌘C:有框选文字复制文字,否则复制图
            if live.hasActiveTextSelection {
                return false  // 交给 Live Text 自己复制
            }
            action(.copy)
        default: return false
        }
        return true
    }
}
