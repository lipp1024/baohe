import AppKit
import PBoxKit
import SwiftUI

/// 截图会话。与 0.4.x 的关键差别:
/// - **一次截全部显示器、每屏一块覆盖层**(0.4.x 只冻光标所在屏、400ms 轮询跟随换屏,
///   「保存后诈尸」就出在这条跟随链路上);选区仍限定在起笔那块屏内。
/// - 覆盖层是不激活的面板(lessons #32):原 App 保持前台,键盘照样进来。
/// - 坐标全程 AppKit 全局点坐标,像素只在裁剪时出现(PBoxDisplayShot.pixelRect)。
/// - 内联编辑态:选区上叠系统 Live Text 文字层(0.4.x 是后台 OCR 后逐字 span),可直接框选文字 →「复制 | 翻译」气泡;
///   动了工具/标注后收起(与 0.4.x showOcr 条件相同)。工具条的 OCR 按钮仍打开 OCR 结果窗。
@MainActor
final class CaptureController {
    enum Phase { case select, edit, busy }

    private weak var model: ShotModel?
    private(set) var active = false
    private var starting = false
    private(set) var ocrQuick = false
    private(set) var phase: Phase = .select
    private(set) var shots: [PBoxDisplayShot] = []
    private var windows: [PBoxWindowRect] = []
    private var overlays: [OverlayPanel] = []

    /// 选区(全局点坐标)与所在屏
    private(set) var selection: CGRect?
    private(set) var selIndex: Int?
    private(set) var hover: PBoxWindowRect?
    private var hoverTask: Task<Void, Never>?
    private var dragStart: CGPoint?
    private var dragIndex = 0
    private var dragging = false
    private enum Adjust { case move(CGPoint), resize(Int, CGRect) }
    private var adjusting: Adjust?

    private(set) var editor: EditorView?
    private var toolbar: NSHostingView<ShotToolbar>?
    /// 内联编辑态的原位文字层 / 取色色块
    private(set) var liveLayer: LiveTextLayer?
    let swatch = SwatchPresenter()
    let tb = ToolbarState()

    init(model: ShotModel) {
        self.model = model
    }

    // MARK: - 开始 / 结束

    func begin(ocr: Bool) {
        guard !active, !starting, let model else { return }
        guard let svc = model.service else {
            ShotHUD.show("截图能力不可用(模块未声明 capture)")
            return
        }
        guard svc.hasPermission else {
            svc.requestPermission()
            ShotHUD.show("需要「屏幕录制」权限:在系统设置里允许宝盒后重新截图")
            return
        }
        starting = true
        let t0 = Date()
        Task {
            defer { starting = false }
            do {
                let shots = try await svc.captureDisplays()
                guard !shots.isEmpty else { throw CocoaError(.featureUnsupported) }
                present(shots, windows: svc.windowRects(), ocr: ocr)
                NSLog("[screenshot] 快捷键 → 覆盖层 %.0f ms(%d 屏)", Date().timeIntervalSince(t0) * 1000, shots.count)
            } catch {
                ShotHUD.show("截图失败:\(error.localizedDescription)")
            }
        }
    }

    /// 自检入口:用现成的图当「屏幕」
    func present(_ shots: [PBoxDisplayShot], windows: [PBoxWindowRect], ocr: Bool) {
        cancel()
        self.shots = shots
        self.windows = windows
        ocrQuick = ocr
        active = true
        phase = .select
        let mouse = NSEvent.mouseLocation
        for (i, s) in shots.enumerated() {
            let p = OverlayPanel(frame: s.frame)
            let v = OverlayView(frame: CGRect(origin: .zero, size: s.frame.size), image: s.image, controller: self, index: i)
            p.contentView = v
            p.onKey = { [weak self] e in self?.key(e) ?? false }
            p.setFrame(s.frame, display: false)
            p.orderFrontRegardless()
            overlays.append(p)
        }
        if let k = overlays.first(where: { $0.frame.contains(mouse) }) ?? overlays.first { PBoxFocus.makeKey(k) }
        NSCursor.crosshair.set()
        moved(to: mouse)
    }

    func cancel() {
        hoverTask?.cancel()
        for p in overlays {
            p.orderOut(nil)
            p.contentView = nil
        }
        overlays = []
        shots = []  // 每屏一张全分辨率图,5K 屏一张 ~60MB,用完立刻放
        windows = []
        selection = nil
        selIndex = nil
        hover = nil
        editor = nil
        toolbar = nil
        liveLayer?.reset()
        liveLayer = nil
        swatch.hide()
        adjusting = nil
        dragStart = nil
        tb.tool = .none
        tb.codes = nil
        active = false
        phase = .select
        NSCursor.arrow.set()
    }

    private func redraw() {
        for p in overlays { (p.contentView as? OverlayView)?.mask.needsDisplay = true }
    }

    // MARK: - 鼠标(由各屏覆盖层转发,参数为全局点坐标)

    func moved(to p: CGPoint) {
        guard phase == .select, dragStart == nil else {
            if phase == .edit { updateEditCursor(p) }
            return
        }
        NSCursor.crosshair.set()
        let cand = windows.first { $0.frame.contains(p) }
        guard cand != hover else { return }
        hoverTask?.cancel()
        // 停留 130ms 才高亮整窗,划过时不闪(与 0.4.x 相同)
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled, phase == .select, dragStart == nil else { return }
            hover = cand
            redraw()
        }
    }

    func down(at p: CGPoint, index: Int) {
        switch phase {
        case .select:
            dragStart = p
            dragIndex = index
            dragging = false
        case .edit:
            liveLayer?.reset()
            guard canAdjust, let sel = selection, index == selIndex else { return }
            if let h = handle(at: p, sel: sel) {
                adjusting = .resize(h, sel)
            } else if sel.contains(p) {
                adjusting = .move(CGPoint(x: p.x - sel.minX, y: p.y - sel.minY))
            } else {
                return
            }
            dragStart = p
            editor?.isHidden = true
            toolbar?.isHidden = true
            liveLayer?.isHidden = true
        case .busy:
            break
        }
    }

    func dragged(to p: CGPoint) {
        guard let s = dragStart else { return }
        let screen = shots[min(dragIndex, shots.count - 1)].frame
        switch phase {
        case .select:
            if !dragging, hypot(p.x - s.x, p.y - s.y) > 4 {
                dragging = true
                hover = nil
                hoverTask?.cancel()
            }
            guard dragging else { return }
            let q = CGPoint(x: min(max(p.x, screen.minX), screen.maxX), y: min(max(p.y, screen.minY), screen.maxY))
            selection = CGRect(x: min(s.x, q.x), y: min(s.y, q.y), width: abs(q.x - s.x), height: abs(q.y - s.y))
            selIndex = dragIndex
            redraw()
        case .edit:
            guard let a = adjusting, let idx = selIndex else { return }
            let frame = shots[idx].frame
            let minW = frame.width * 0.012, minH = frame.height * 0.012
            switch a {
            case .move(let off):
                guard var r = selection else { return }
                r.origin = CGPoint(x: min(max(p.x - off.x, frame.minX), frame.maxX - r.width), y: min(max(p.y - off.y, frame.minY), frame.maxY - r.height))
                selection = r
            case .resize(let h, let r0):
                var minX = r0.minX, maxX = r0.maxX, minY = r0.minY, maxY = r0.maxY
                let x = min(max(p.x, frame.minX), frame.maxX), y = min(max(p.y, frame.minY), frame.maxY)
                // 手柄编号:0 左下 1 下 2 右下 3 右 4 右上 5 上 6 左上 7 左
                if [0, 6, 7].contains(h) { minX = min(x, maxX - minW) }
                if [2, 3, 4].contains(h) { maxX = max(x, minX + minW) }
                if [0, 1, 2].contains(h) { minY = min(y, maxY - minH) }
                if [4, 5, 6].contains(h) { maxY = max(y, minY + minH) }
                selection = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            redraw()
        case .busy:
            break
        }
    }

    func up(at p: CGPoint) {
        defer { dragStart = nil }
        guard dragStart != nil else { return }
        switch phase {
        case .select:
            let screen = shots[dragIndex].frame
            if dragging, let sel = selection {
                if sel.width < screen.width * 0.004 || sel.height < screen.height * 0.004 { return cancel() }
                commit(sel, index: dragIndex)
            } else if let w = windows.first(where: { $0.frame.contains(p) }) {
                commit(w.frame.intersection(screen), index: dragIndex)  // 点窗口 = 整窗
            } else {
                cancel()  // 空点一下 = 取消(与 0.4.x 相同)
            }
        case .edit:
            guard adjusting != nil else { return }
            adjusting = nil
            if let sel = selection, let idx = selIndex, let img = crop(sel, idx) {
                editor?.setBase(img)
                liveLayer?.analyze(img)
            }
            editor?.isHidden = false
            toolbar?.isHidden = false
            layoutEditor()
        case .busy:
            break
        }
    }

    func rightDown() {
        if phase == .select { cancel() }
    }

    /// 调选区只在动任何工具之前(与 0.4.x 相同)
    var canAdjust: Bool {
        guard phase == .edit, let e = editor else { return false }
        return !e.isEdited && e.tool == .none
    }

    func handlePoints(_ r: CGRect) -> [CGPoint] {
        [
            CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
            CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY),
        ]
    }

    private func handle(at p: CGPoint, sel: CGRect) -> Int? {
        handlePoints(sel).firstIndex { hypot($0.x - p.x, $0.y - p.y) <= 7 }
    }

    private func updateEditCursor(_ p: CGPoint) {
        guard canAdjust, let sel = selection else { return NSCursor.arrow.set() }
        // 文字上交给 Live Text 自己的 I 形光标
        if let l = liveLayer, !l.isHidden, let w = l.window {
            let lp = l.live.convert(w.convertPoint(fromScreen: p), from: nil)
            if l.live.hasText(at: lp) { return }
        }
        if let h = handle(at: p, sel: sel) {
            ([1, 5].contains(h) ? NSCursor.resizeUpDown : [3, 7].contains(h) ? NSCursor.resizeLeftRight : NSCursor.crosshair).set()
        } else if sel.contains(p) {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: - 选定之后

    private func crop(_ sel: CGRect, _ idx: Int) -> CGImage? {
        let s = shots[idx]
        let px = s.pixelRect(for: sel).intersection(CGRect(x: 0, y: 0, width: s.image.width, height: s.image.height))
        guard px.width >= 2, px.height >= 2 else { return nil }
        return s.image.cropping(to: px)
    }

    private func commit(_ sel: CGRect, index: Int) {
        guard let model, let img = crop(sel, index) else { return cancel() }
        selection = sel
        selIndex = index
        hover = nil
        if ocrQuick {
            runOCR(img)
        } else if model.floatMode {
            // 钉图模式:落盘 / 自动复制 / 钉在原位
            let scale = shots[index].scale
            cancel()
            model.autoSave(img)
            if model.autoCopy { model.copy(img, silent: true) }
            model.pins.open(img, scale: scale, at: sel)
        } else {
            beginEdit(img, index: index)
        }
    }

    private func beginEdit(_ img: CGImage, index: Int) {
        guard let model, let view = overlays[index].contentView as? OverlayView else { return }
        phase = .edit
        let ed = EditorView(base: img, imageScale: shots[index].scale)
        ed.onChange = { [weak self] in self?.syncToolbar() }
        ed.onSample = { [weak self, weak view, weak ed] c, p in
            guard let self, let view, let ed else { return }
            swatch.show(c, in: view, at: ed.convert(p, to: view))
        }
        swatch.onCopy = { [weak model] v, label in
            model?.copyText(v)
            ShotHUD.show(label)
        }
        view.addSubview(ed)
        editor = ed
        let live = LiveTextLayer(model: model)
        live.bubbleContainer = view
        view.addSubview(live)
        liveLayer = live
        live.analyze(img)
        tb.tool = .none
        tb.canUndo = false
        tb.hidden = model.hiddenTools
        let bar = NSHostingView(
            rootView: ShotToolbar(
                state: tb, groups: inlineGroups, action: { [weak self] in self?.toolAction($0) },
                onColor: { [weak self] i in
                    self?.tb.colorIndex = i
                    self?.editor?.color = shotPalette[i].1
                    self?.editor?.applyEditingStyle()
                },
                onSize: { [weak self] s in
                    self?.tb.fontSize = s
                    self?.editor?.fontSize = s
                    self?.editor?.applyEditingStyle()
                }))
        view.addSubview(bar)
        toolbar = bar
        layoutEditor()
        redraw()
    }

    private func syncToolbar() {
        guard let e = editor else { return }
        tb.tool = e.tool
        tb.canUndo = e.canUndo
        if let i = shotPalette.firstIndex(where: { $0.1 == e.color }) { tb.colorIndex = i }
        tb.fontSize = e.fontSize
        if e.tool != .dropper { swatch.hide() }
        layoutEditor()
        redraw()  // 手柄随「能否调选区」出现/消失
    }

    private func layoutEditor() {
        guard let sel = selection, let idx = selIndex, let view = overlays[idx].contentView else { return }
        let local = sel.offsetBy(dx: -shots[idx].frame.minX, dy: -shots[idx].frame.minY)
        editor?.frame = local
        editor?.needsDisplay = true
        liveLayer?.frame = local
        liveLayer?.isHidden = !canAdjust || adjusting != nil
        guard let bar = toolbar else { return }
        let size = bar.fittingSize
        let b = view.bounds
        let x = min(max(local.midX - size.width / 2, 8), b.width - size.width - 8)
        var y = local.minY - 8 - size.height  // 选区下方
        if y < 8 {
            y = local.maxY + 8  // 放不下 → 上方(0.4.x 只会塞进选区内部)
            if y + size.height > b.height - 8 { y = local.minY + 8 }  // 都放不下 → 选区内底部
        }
        bar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func toolAction(_ item: ToolItem) {
        guard let model, let e = editor else { return }
        if let t = item.tool {
            e.tool = e.tool == t ? .none : t
            return
        }
        switch item {
        case .qr:
            guard let img = e.renderImage() else { return }
            Task { tb.codes = await model.detectCodes(img) }
        case .flip: e.flipHorizontal()
        case .rotate: e.rotateClockwise()
        case .undo: e.undo()
        case .save:
            guard let img = e.renderImage() else { return }
            cancel()  // 先收覆盖层,存储面板才不会被压在屏保层级下面
            model.saveWithPanel(img)
        case .ocr:
            guard let img = e.renderImage() else { return }
            toolbar?.isHidden = true
            e.tool = .none
            runOCR(img)
        case .pin:
            guard let img = e.renderImage(), let sel = selection, let idx = selIndex else { return }
            let scale = shots[idx].scale
            cancel()
            model.pins.open(img, scale: scale, at: sel)
        case .done, .copy:
            guard let img = e.renderImage() else { return }
            model.copy(img, silent: true)
            cancel()
            ShotHUD.show("已复制到剪贴板")
        default:
            break
        }
    }

    /// 扫描动效 → 识别 → OCR 结果窗,退出截图
    private func runOCR(_ img: CGImage) {
        guard let model, let idx = selIndex else { return }
        phase = .busy
        liveLayer?.isHidden = true
        swatch.hide()
        (overlays[idx].contentView as? OverlayView)?.mask.startScan()
        redraw()
        model.ocr.begin()
        Task {
            let (text, boxes) = await model.recognizeText(img)
            cancel()
            model.ocr.finish(text: text, boxes: boxes)
            model.ctx.showWindow("ocrpad")
        }
    }

    // MARK: - 键盘

    /// 返回 true = 已处理
    func key(_ e: NSEvent) -> Bool {
        let cmd = e.modifierFlags.contains(.command)
        switch (e.keyCode, cmd) {
        case (53, _):
            cancel()
        case (36, false), (76, false):
            guard phase == .edit else { return false }
            toolAction(.done)
        case (6, true):  // ⌘Z
            editor?.undo()
        case (8, true):  // ⌘C:有框选文字 → 复制文字;否则复制图并退出
            guard phase == .edit else { return false }
            if let l = liveLayer, l.hasActiveTextSelection {
                let t = l.live.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
                model?.copyText(t)
                ShotHUD.show("已复制文字")
                l.reset()
                return true
            }
            toolAction(.done)
        case (1, true):  // ⌘S
            guard phase == .edit else { return false }
            toolAction(.save)
        default:
            return false
        }
        return true
    }
}

// MARK: - 覆盖层窗口

final class OverlayPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?

    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver  // 盖过菜单栏与程序坞(0.4.x 同为 1000)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with e: NSEvent) {
        if onKey?(e) != true { super.keyDown(with: e) }
    }

    override func cancelOperation(_ sender: Any?) {
        // Esc 在没有响应者处理时走到这里
        if let e = NSApp.currentEvent { _ = onKey?(e) }
    }
}

/// 一块屏的覆盖层:冻屏图(layer 内容,零拷贝)+ 遮罩/选框层
final class OverlayView: NSView {
    let mask: OverlayMask

    init(frame: CGRect, image: CGImage, controller: CaptureController, index: Int) {
        mask = OverlayMask(frame: CGRect(origin: .zero, size: frame.size), controller: controller, index: index)
        super.init(frame: frame)
        wantsLayer = true
        let img = NSView(frame: bounds)
        img.wantsLayer = true
        img.layer?.contents = image
        img.layer?.contentsGravity = .resize
        img.autoresizingMask = [.width, .height]
        addSubview(img)
        mask.autoresizingMask = [.width, .height]
        addSubview(mask)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

final class OverlayMask: NSView {
    private weak var controller: CaptureController?
    private let index: Int
    private var scanLayer: CALayer?

    init(frame: CGRect, controller: CaptureController, index: Int) {
        self.controller = controller
        self.index = index
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var origin: CGPoint { window?.frame.origin ?? .zero }
    private func global(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x + origin.x, y: p.y + origin.y)
    }
    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -origin.x, dy: -origin.y) }

    override func mouseMoved(with e: NSEvent) { MainActor.assumeIsolated { controller?.moved(to: global(e)) } }
    override func mouseDown(with e: NSEvent) { MainActor.assumeIsolated { controller?.down(at: global(e), index: index) } }
    override func mouseDragged(with e: NSEvent) { MainActor.assumeIsolated { controller?.dragged(to: global(e)) } }
    override func mouseUp(with e: NSEvent) { MainActor.assumeIsolated { controller?.up(at: global(e)) } }
    override func rightMouseDown(with e: NSEvent) { MainActor.assumeIsolated { controller?.rightDown() } }

    override func draw(_ dirtyRect: NSRect) {
        MainActor.assumeIsolated { drawOverlay() }
    }

    @MainActor
    private func drawOverlay() {
        guard let c = controller, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let sel = c.selIndex == index ? c.selection.map(local) : nil
        let hov = c.selection == nil ? c.hover.map { local($0.frame).intersection(bounds) } : nil
        guard let hole = sel ?? (hov?.isEmpty == false ? hov : nil) else {
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.36).cgColor)
            ctx.fill(bounds)
            if c.phase == .select, window?.frame.contains(NSEvent.mouseLocation) == true { drawHint(ctx) }
            return
        }
        // 挖洞遮罩
        ctx.addRect(bounds)
        ctx.addRect(hole)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.46).cgColor)
        ctx.fillPath(using: .evenOdd)
        if sel == nil {
            // 悬停整窗:绿光(0.4.x 样式)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 18, color: NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 0.42).cgColor)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.88).cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(hole.insetBy(dx: 0.5, dy: 0.5))
            ctx.restoreGState()
            ctx.setFillColor(NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 0.08).cgColor)
            ctx.fill(hole)
        } else {
            ctx.setStrokeColor(NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.95).cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(hole.insetBy(dx: -0.5, dy: -0.5))
            if c.canAdjust {
                for p in c.handlePoints(hole) {
                    let r = CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)
                    ctx.setFillColor(NSColor.white.cgColor)
                    ctx.fillEllipse(in: r)
                    ctx.setStrokeColor(NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.9).cgColor)
                    ctx.strokeEllipse(in: r)
                }
            }
        }
        // 尺寸标签(像素)
        let scale = window?.backingScaleFactor ?? 2
        var label = "\(Int((hole.width * scale).rounded())) × \(Int((hole.height * scale).rounded()))"
        if sel == nil, let owner = c.hover?.owner, !owner.isEmpty { label += "  \(owner)" }
        if c.phase == .busy { label = "识别中…" }
        drawTag(label, at: CGPoint(x: hole.minX, y: hole.maxY + 6 + 20 <= bounds.maxY ? hole.maxY + 6 : hole.maxY - 26))
    }

    private func drawTag(_ s: String, at p: CGPoint) {
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        let str = NSAttributedString(string: s, attributes: attr)
        let size = str.size()
        let r = CGRect(x: max(4, p.x), y: p.y, width: size.width + 16, height: size.height + 6)
        NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 22 / 255, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        str.draw(at: CGPoint(x: r.minX + 8, y: r.minY + 3))
    }

    @MainActor
    private func drawHint(_ ctx: CGContext) {
        let ocr = controller?.ocrQuick == true
        let s = (ocr ? "快速识别文字 · " : "") + "拖拽框选 · 悬停窗口自动整窗高亮,点击截取 · Esc 取消"
        let str = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white])
        let size = str.size()
        let r = CGRect(x: bounds.midX - size.width / 2 - 14, y: 26, width: size.width + 28, height: size.height + 14)
        NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 22 / 255, alpha: 0.86).setFill()
        NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill()
        str.draw(at: CGPoint(x: r.minX + 14, y: r.minY + 7))
    }

    /// 识别中的扫描线(1.05s 往返,0.4.x 样式)
    @MainActor
    func startScan() {
        guard let c = controller, let sel = c.selection else { return }
        let r = local(sel)
        let box = CALayer()
        box.frame = r
        box.masksToBounds = true
        box.backgroundColor = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.06).cgColor
        box.borderColor = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.55).cgColor
        box.borderWidth = 1.5
        let line = CAGradientLayer()
        line.colors = [NSColor.clear.cgColor, NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.45).cgColor]
        line.frame = CGRect(x: 0, y: r.height, width: r.width, height: 30)
        box.addSublayer(line)
        let anim = CABasicAnimation(keyPath: "position.y")
        anim.fromValue = r.height + 15
        anim.toValue = -15
        anim.duration = 1.05
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        line.add(anim, forKey: "scan")
        layer?.addSublayer(box)
        scanLayer = box
    }
}
