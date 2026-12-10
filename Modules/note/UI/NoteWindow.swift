import AppKit
import NoteKit
import PBoxKit
import SwiftUI
import UniformTypeIdentifiers

/// 笔记浮窗:无边框、可缩放、不激活宝盒(nonactivatingPanel + 能成为 key,lessons #32)、不进 Dock。
final class NotePanel: NSPanel {
    weak var controller: NoteWindowController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 宝盒是 LSUIElement 没有主菜单:编辑快捷键(⌘C/V/X/A/Z)与笔记快捷键在这里接
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return super.performKeyEquivalent(with: e) }
        let shift = flags.contains(.shift)
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        func send(_ sel: String) -> Bool { NSApp.sendAction(Selector(sel), to: nil, from: self) }
        let handled: Bool = MainActor.assumeIsolated {
            let c = controller
            switch (key, shift) {
            case ("c", false): return send("copy:")
            case ("x", false): return send("cut:")
            case ("v", false): return send("paste:")
            case ("v", true): return send("pasteAsPlainText:")
            case ("a", false): return send("selectAll:")
            case ("z", false), ("z", true):
                guard let um = self.firstResponder?.undoManager else { return false }
                if shift { if um.canRedo { um.redo() } } else if um.canUndo { um.undo() }
                return true
            case ("f", false): c?.openFind(); return true
            case ("f", true): c?.openSearch(); return true
            case ("g", false): c?.editor.findAction(.nextMatch); return true
            case ("g", true): c?.editor.findAction(.previousMatch); return true
            case ("n", false): c?.newNote(); return true
            case ("s", false): c?.saveNow(); return true
            case ("w", false): c?.close(); return true
            case ("b", false): c?.wrap("**"); return true
            case ("i", false): c?.wrap("*"); return true
            default: return false
            }
        }
        return handled || super.performKeyEquivalent(with: e)
    }

    override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { controller?.escape() }
    }

    // MARK: 标题栏拖动
    // 以前靠 SwiftUI 背景里的 NSView 调 performDrag,但标题文字的双击手势会先吃掉鼠标,窗口就拖不动。
    // 改为窗口层拦截:标题栏(顶部 34pt)单击按下后自己跟踪,移动 ≥3pt 就拖窗口并吞掉这次点击;
    // 没移动就把按下/抬起原样转给内容(按钮照常触发,第二击 clickCount==2 不拦截,双击改名照常)。
    static let titleBarHeight: CGFloat = 34

    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown, e.clickCount == 1,
           e.locationInWindow.y >= frame.height - Self.titleBarHeight,
           MainActor.assumeIsolated({ controller?.state.renaming != true }) {
            trackTitleBarPress(e)
            return
        }
        super.sendEvent(e)
    }

    private func trackTitleBarPress(_ down: NSEvent) {
        let start = NSEvent.mouseLocation
        let origin = frame.origin
        var dragging = false
        while let ev = nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            let p = NSEvent.mouseLocation
            let dx = p.x - start.x, dy = p.y - start.y
            if ev.type == .leftMouseUp {
                if !dragging {
                    super.sendEvent(down)
                    super.sendEvent(ev)
                }
                return
            }
            if !dragging, hypot(dx, dy) >= 3 { dragging = true }
            if dragging { setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy)) }
        }
    }
}

/// 根视图:HUD 毛玻璃 r14 + 34pt 标题栏 + (侧栏 188)+ 编辑区;全局搜索浮层盖在正文上。
@MainActor
final class NoteRootView: NSView {
    let glass = NSVisualEffectView()
    let tint = NSView()
    let titleHost: NSView
    let titleLine = NSView()
    let sidebarHost: NSView
    let sidebarLine = NSView()
    let editorBox = NSView()
    let searchHost: NSView
    unowned let state: NoteWinState

    init(state: NoteWinState, editor: NoteEditor) {
        self.state = state
        titleHost = NoteHostingView(rootView: NoteTitleBar(state: state))
        sidebarHost = NoteHostingView(rootView: NoteSidebar(state: state))
        searchHost = NoteHostingView(rootView: NoteSearchOverlay(state: state))
        super.init(frame: .zero)
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.maskImage = Self.mask(radius: 14)
        addSubview(glass)
        tint.wantsLayer = true
        addSubview(tint)
        editorBox.wantsLayer = true
        editorBox.addSubview(editor.scrollView)
        addSubview(editorBox)
        addSubview(sidebarHost)
        sidebarLine.wantsLayer = true
        addSubview(sidebarLine)
        addSubview(titleHost)
        titleLine.wantsLayer = true
        addSubview(titleLine)
        addSubview(searchHost)
        updateColors()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // 0.4.x `.note { background: var(--panel-tint) }`:浅色不叠色透出桌面,深色压暗保证可读
            tint.layer?.backgroundColor = NoteStyle.dynamic(.clear, NoteStyle.rgba(30, 30, 32, 0.55)).cgColor
            editorBox.layer?.backgroundColor = NoteStyle.editorBG.cgColor
            titleLine.layer?.backgroundColor = NoteStyle.separator.cgColor
            sidebarLine.layer?.backgroundColor = NoteStyle.separator.cgColor
        }
    }

    override func layout() {
        super.layout()
        let b = bounds
        glass.frame = b
        tint.frame = b
        // 圆角裁剪:毛玻璃靠 maskImage,上面叠的层靠 cornerRadius
        tint.layer?.cornerRadius = 14
        titleHost.frame = CGRect(x: 0, y: 0, width: b.width, height: 34)
        let collapsed = state.collapsed
        titleLine.isHidden = collapsed
        titleLine.frame = CGRect(x: 0, y: 34, width: b.width, height: 0.5)
        let bodyRect = CGRect(x: 0, y: 34.5, width: b.width, height: max(0, b.height - 34.5))
        let side = state.treeOpen && !collapsed
        sidebarHost.isHidden = !side
        sidebarLine.isHidden = !side
        sidebarHost.frame = CGRect(x: 0, y: bodyRect.minY, width: 188, height: bodyRect.height)
        sidebarLine.frame = CGRect(x: 188, y: bodyRect.minY, width: 0.5, height: bodyRect.height)
        editorBox.isHidden = collapsed
        editorBox.frame = side ? CGRect(x: 188.5, y: bodyRect.minY, width: max(0, b.width - 188.5), height: bodyRect.height) : bodyRect
        if let sv = editorBox.subviews.first { sv.frame = editorBox.bounds }
        searchHost.isHidden = !state.searchOpen || collapsed
        searchHost.frame = bodyRect
        // 编辑区底部圆角跟窗口一致
        editorBox.layer?.cornerRadius = 14
        editorBox.layer?.maskedCorners = side ? [.layerMaxXMaxYCorner] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        searchHost.wantsLayer = true
        searchHost.layer?.cornerRadius = 14
        searchHost.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        searchHost.layer?.masksToBounds = true
    }

    static func mask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: CGSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }
}

/// 0.4.x 框架文件的坐标是 tao 的物理像素、左上原点(以主屏顶边为 0)。
@MainActor
enum NoteFrameCodec {
    static var primaryTop: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    static func encode(_ f: CGRect, screen: NSScreen?) -> (x: Int, y: Int, w: Int, h: Int) {
        let k = (screen ?? NSScreen.main)?.backingScaleFactor ?? 2
        return (
            Int((f.minX * k).rounded()), Int(((primaryTop - f.maxY) * k).rounded()),
            Int((f.width * k).rounded()), Int((f.height * k).rounded())
        )
    }

    static func scale(at p: CGPoint) -> CGFloat {
        (NSScreen.screens.first { $0.frame.contains(p) } ?? NSScreen.main)?.backingScaleFactor ?? 2
    }

    /// 物理像素框 → 屏幕点坐标:逐屏试缩放比,取中心落在该屏内的解
    static func decode(_ fr: NoteFrame) -> CGRect {
        for s in NSScreen.screens {
            let k = s.backingScaleFactor
            let r = CGRect(
                x: CGFloat(fr.x) / k, y: primaryTop - CGFloat(fr.y) / k - CGFloat(fr.h) / k,
                width: CGFloat(fr.w) / k, height: CGFloat(fr.h) / k)
            if s.frame.contains(CGPoint(x: r.midX, y: r.midY)) { return r }
        }
        let k = NSScreen.main?.backingScaleFactor ?? 2
        return CGRect(
            x: CGFloat(fr.x) / k, y: primaryTop - CGFloat(fr.y) / k - CGFloat(fr.h) / k,
            width: CGFloat(fr.w) / k, height: CGFloat(fr.h) / k)
    }

    /// 保证在屏内:几乎看不见就居中到鼠标所在屏,否则夹进所在屏可见区
    static func onScreen(_ f: CGRect) -> CGRect {
        let screens = NSScreen.screens
        let best = screens.max { $0.visibleFrame.intersection(f).area < $1.visibleFrame.intersection(f).area }
        guard let s = best, s.visibleFrame.intersection(f).width >= 80, s.visibleFrame.intersection(f).height >= 30 else {
            let vf = cursorScreen.visibleFrame
            return CGRect(x: vf.midX - f.width / 2, y: vf.midY - f.height / 2, width: min(f.width, vf.width), height: min(f.height, vf.height))
        }
        let vf = s.visibleFrame
        var r = f
        r.size.width = min(r.width, vf.width)
        r.size.height = min(r.height, vf.height)
        r.origin.x = min(max(r.minX, vf.minX), vf.maxX - r.width)
        r.origin.y = min(max(r.minY, vf.minY), vf.maxY - r.height)
        return r
    }

    static var cursorScreen: NSScreen {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
}

extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// 一个笔记窗口(id 1..N)。窗口 #1 关闭 = 隐藏,其余关闭 = 销毁。
@MainActor
final class NoteWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = CGSize(width: 560, height: 420)
    static let minSize = CGSize(width: 320, height: 220)
    static let treeWidth: CGFloat = 188

    let id: Int
    let state: NoteWinState
    let editor = NoteEditor()
    let panel: NotePanel
    private(set) var root: NoteRootView!
    unowned let manager: NoteManager
    private var lastSaved = ""
    private var saveTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var expandedSize = NoteWindowController.defaultSize
    private var saveFailedNotified = false

    var ctx: ModuleContext { manager.ctx }
    var label: String { NoteLabel.label(id) }
    var isDirty: Bool { !state.path.isEmpty && editor.string != lastSaved }

    init(id: Int, manager: NoteManager) {
        self.id = id
        self.manager = manager
        state = NoteWinState(id: id)
        panel = NotePanel(
            contentRect: CGRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        state.controller = self
        state.pinned = manager.pinned
        panel.controller = self
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .utilityWindow
        panel.minSize = Self.minSize
        panel.title = "悬浮笔记"
        panel.identifier = NSUserInterfaceItemIdentifier("mod-note-\(label)")
        panel.delegate = self
        root = NoteRootView(state: state, editor: editor)
        panel.contentView = root
        applyLevel()
        editor.onChange = { [weak self] in self?.textChanged() }
        editor.onPasteImage = { [weak self] data, ext in await self?.saveImage(data, ext) }
    }

    // MARK: - 显示 / 文档

    func applyLevel() {
        panel.level = state.pinned ? .floating : .normal
        // 不置顶时也要 .moveToActiveSpace:否则窗口留在当初打开它的桌面,在别的桌面/全屏 App 里按 ⌘⇧N 根本看不到
        panel.collectionBehavior = state.pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    /// 首次落位:按 id 记住的框架(物理像素)→ 点坐标,保证在屏内;没有记录则居中(按 id 级联)。
    func placeInitially(frame: NoteFrame?, doc: NoteDoc) {
        var f: CGRect
        if let frame {
            f = NoteFrameCodec.decode(frame)
            f.size.width = max(f.width, doc.collapsed ? 240 : Self.minSize.width)
            f.size.height = max(f.height, doc.collapsed ? 34 : Self.minSize.height)
        } else {
            let vf = NoteFrameCodec.cursorScreen.visibleFrame
            let off = CGFloat((id - 1) % 8) * 26
            f = CGRect(x: vf.midX - Self.defaultSize.width / 2 + off, y: vf.midY - Self.defaultSize.height / 2 - off, width: Self.defaultSize.width, height: Self.defaultSize.height)
        }
        let k = NoteFrameCodec.scale(at: CGPoint(x: f.midX, y: f.midY))
        if let ew = doc.expandedW, let eh = doc.expandedH, ew > 0, eh > 0 {
            expandedSize = CGSize(width: max(Self.minSize.width, CGFloat(ew) / k), height: max(Self.minSize.height, CGFloat(eh) / k))
        } else if !doc.collapsed {
            expandedSize = f.size
        }
        state.collapsed = doc.collapsed
        if doc.collapsed {
            panel.minSize = CGSize(width: 240, height: 34)
            panel.maxSize = CGSize(width: 10000, height: 34)
            f.origin.y = f.maxY - 34
            f.size = CGSize(width: compactWidth(), height: 34)
        }
        panel.setFrame(NoteFrameCodec.onScreen(f), display: false)
        root.needsLayout = true
    }

    /// 载入文档。`placeholder`:空文件显示「# 悬浮笔记」(0.4.x loadNote 行为,不落盘直到编辑)
    func load(_ doc: NoteDoc, placeholder: Bool) {
        state.title = doc.title
        state.path = doc.path
        let text = doc.markdown.isEmpty && placeholder ? "# 悬浮笔记\n\n" : doc.markdown
        editor.baseDir = doc.path.isEmpty ? nil : URL(fileURLWithPath: doc.path).deletingLastPathComponent()
        lastSaved = text
        editor.setText(text, selection: NSRange(location: (text as NSString).length, length: 0))
        state.saved = true
    }

    func present(focus: Bool = true) {
        applyLevel()
        // 还挂在别的桌面上:先收起再放出来,才会落到当前桌面
        if panel.isVisible, !panel.isOnActiveSpace { panel.orderOut(nil) }
        if !panel.isVisible { panel.setFrame(NoteFrameCodec.onScreen(panel.frame), display: false) }
        if focus {
            PBoxFocus.makeKey(panel)
            if !state.collapsed { panel.makeFirstResponder(editor.textView) }
        } else {
            panel.orderFrontRegardless()
        }
        panel.invalidateShadow()
    }

    /// 重新从磁盘载入(open 事件 / 再次显示)。有未保存修改时:磁盘只是被追加(联动)就合并,
    /// 否则保留编辑内容并立即落盘,绝不丢字。
    func reload(merging: Bool) async {
        guard let doc: NoteDoc = try? await ctx.call("note.load", NoteWin(win: label)) else { return }
        if isDirty, doc.path == state.path {
            let base = lastSaved.trimmingTrailingWhitespace
            if merging, doc.markdown != lastSaved, doc.markdown.hasPrefix(base) {
                // 磁盘 = 上次保存 + 追加块:把追加块接到当前编辑内容后面
                let appended = String(doc.markdown.dropFirst(base.count))
                let merged = editor.string.trimmingTrailingWhitespace + appended
                let sel = editor.textView.selectedRange()
                lastSaved = doc.markdown
                editor.setText(merged, selection: sel)
                textChanged()
            } else {
                await flushSave()
            }
            return
        }
        if doc.path == state.path, doc.markdown == editor.string { return }
        let samePath = doc.path == state.path
        let sel = editor.textView.selectedRange()
        load(doc, placeholder: true)
        if samePath { editor.textView.setSelectedRange(NSRange(location: min(sel.location, editor.storage.length), length: 0)) }
    }

    /// 其它窗口保存了同一文件:没改动就跟着刷新
    func externalSave(path: String, text: String) {
        guard path == state.path, !isDirty, text != editor.string else { return }
        let sel = editor.textView.selectedRange()
        lastSaved = text
        editor.setText(text, selection: sel)
    }

    // MARK: - 保存

    private func textChanged() {
        state.saved = editor.string == lastSaved
        saveTask?.cancel()
        guard !state.saved else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            await self?.flushSave()
        }
    }

    func flushSave() async {
        saveTask?.cancel()
        guard isDirty else {
            state.saved = true
            return
        }
        let text = editor.string
        let path = state.path
        let ok: Bool = (try? await ctx.call("note.write", NoteWrite(win: label, path: path, markdown: text))) ?? false
        guard ok else {
            state.saved = false
            if !saveFailedNotified {
                saveFailedNotified = true
                ctx.toast("笔记保存失败:\(URL(fileURLWithPath: path).lastPathComponent)")
            }
            return
        }
        saveFailedNotified = false
        if path == state.path { lastSaved = text }
        state.saved = editor.string == lastSaved
        manager.didSave(path: path, text: text, from: self)
        if state.treeOpen { await refreshTree() }
        if !state.saved { textChanged() }
    }

    func saveNow() { Task { await flushSave() } }

    /// 退出时同步落盘(进程可能已在停)
    func flushSync() {
        guard isDirty else { return }
        try? atomicWriteNote(Data(editor.string.utf8), to: URL(fileURLWithPath: state.path))
        lastSaved = editor.string
    }

    private func saveImage(_ data: Data, _ ext: String) async -> String? {
        let mime = ext == "jpg" ? "image/jpeg" : "image/\(ext)"
        let url = "data:\(mime);base64," + data.base64EncodedString()
        return try? await ctx.call("note.saveImage", NoteImage(win: label, dataUrl: url, notePath: state.path))
    }

    // MARK: - 标题栏动作

    func close() {
        Task {
            await flushSave()
            reportFrame()
            if id == 1 {
                closeSearch()
                panel.orderOut(nil)
            } else {
                panel.orderOut(nil)
                manager.remove(self)
                panel.close()
            }
        }
    }

    func hide() {
        Task { await flushSave() }
        reportFrame()
        panel.orderOut(nil)
    }

    func toggleTree() {
        guard !state.collapsed else { return }
        var f = panel.frame
        if !state.treeOpen {
            Task { await refreshTree() }
            state.treeOpen = true
            f.size.width += Self.treeWidth
        } else {
            state.treeOpen = false
            f.size.width = max(Self.minSize.width, f.width - Self.treeWidth)
        }
        animate(to: NoteFrameCodec.onScreen(f))
    }

    func refreshTree() async {
        state.tree = (try? await ctx.call("note.tree", NoteWin(win: label), as: [NoteTreeNode].self)) ?? []
    }

    func newNote() {
        Task {
            await flushSave()
            if state.treeOpen {
                guard let doc: NoteDoc = try? await ctx.call("note.newInPlace", NoteWin(win: label)) else { return }
                load(doc, placeholder: false)
                await refreshTree()
                panel.makeFirstResponder(editor.textView)
            } else {
                await manager.openNew()
            }
        }
    }

    func pickFile() {
        Task {
            await flushSave()
            let dir: String = (try? await ctx.call("note.storageDir")) ?? ""
            let open = NSOpenPanel()
            open.title = "打开笔记"
            open.prompt = "打开"
            open.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            open.allowsMultipleSelection = false
            open.canChooseDirectories = false
            if !dir.isEmpty { open.directoryURL = URL(fileURLWithPath: dir, isDirectory: true) }
            NSApp.activate()
            open.level = .modalPanel
            guard open.runModal() == .OK, let url = open.url else { return }
            await manager.openFile(url.path)
        }
    }

    func beginRename() {
        guard !state.path.isEmpty else { return }
        state.draftTitle = NoteWinState.label(state.title)
        state.renaming = true
        PBoxFocus.makeKey(panel)
    }

    func commitRename() {
        guard state.renaming else { return }
        state.renaming = false
        let next = state.draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty, next != state.title, "\(next).md" != state.title else {
            panel.makeFirstResponder(editor.textView)
            return
        }
        Task {
            await flushSave()
            let old = state.path
            guard let doc: NoteDoc = try? await ctx.call("note.rename", NoteName(win: label, name: next)) else { return }
            state.title = doc.title
            state.path = doc.path
            editor.baseDir = URL(fileURLWithPath: doc.path).deletingLastPathComponent()
            state.saved = true
            manager.fileRenamed(from: old, to: doc.path, by: self)
            if state.treeOpen { await refreshTree() }
            if state.collapsed { resizeCollapsed() }
            panel.makeFirstResponder(editor.textView)
        }
    }

    func toggleSource() {
        state.sourceMode.toggle()
        editor.sourceMode = state.sourceMode
        panel.makeFirstResponder(editor.textView)
    }

    func togglePin() {
        manager.setPinned(!state.pinned)
    }

    func setPinned(_ on: Bool) {
        state.pinned = on
        applyLevel()
    }

    func toggleCollapse() {
        var f = panel.frame
        if !state.collapsed {
            expandedSize = f.size
            closeSearch()
            Task { await flushSave() }
            state.collapsed = true
            panel.minSize = CGSize(width: 240, height: 34)
            panel.maxSize = CGSize(width: 10000, height: 34)
            let w = compactWidth()
            f = CGRect(x: f.minX, y: f.maxY - 34, width: w, height: 34)
        } else {
            state.collapsed = false
            f = CGRect(x: f.minX, y: f.maxY - expandedSize.height, width: expandedSize.width, height: expandedSize.height)
            panel.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            panel.minSize = Self.minSize
        }
        root.needsLayout = true
        let target = NoteFrameCodec.onScreen(f)
        animate(to: target)
        persistUIState(frame: target)
        if !state.collapsed { panel.makeFirstResponder(editor.textView) }
    }

    private func resizeCollapsed() {
        var f = panel.frame
        f.size.width = compactWidth()
        panel.setFrame(NoteFrameCodec.onScreen(f), display: true)
    }

    /// 折叠条宽度:标题宽 + 按钮区,280–760 之间(0.4.x compactWidth 是 +154;原生多了左上角关闭按钮)
    func compactWidth() -> CGFloat {
        let tw = (state.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .bold)]).width
        let maxW = min((panel.screen ?? NoteFrameCodec.cursorScreen).visibleFrame.width - 40, 760)
        return min(maxW, max(280, ceil(tw) + 184))
    }

    private func animate(to f: CGRect) {
        if PBoxMotion.reduced {
            panel.setFrame(f, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.22
                c.timingFunction = PBoxMotion.caCurve
                panel.animator().setFrame(f, display: true)
            }
        }
        root.needsLayout = true
    }

    /// 先报目标框架再存 UI 态(与 0.4.x 的事件顺序一致:frame_changed 的折叠推断是粘性的,
    /// 展开时必须先让框架记录变大,save_ui_state 才能通过最小尺寸校验写入 collapsed=false)
    private func persistUIState(frame: CGRect) {
        let k = panel.screen?.backingScaleFactor ?? 2
        let (x, y, w, h) = NoteFrameCodec.encode(frame, screen: panel.screen)
        let fr = NoteFrameReport(win: label, x: x, y: y, w: w, h: h)
        let s = NoteUIState(
            win: label, collapsed: state.collapsed, expandedW: Int((expandedSize.width * k).rounded()), expandedH: Int((expandedSize.height * k).rounded()))
        frameTask?.cancel()
        Task {
            try? await ctx.send("note.frameChanged", fr)
            try? await ctx.send("note.saveUiState", s)
        }
    }

    func wrap(_ marker: String) {
        guard panel.firstResponder === editor.textView else { return }
        editor.wrapSelection(marker)
    }

    // MARK: - 侧栏

    func openFromTree(_ path: String) {
        guard path != state.path else { return }
        Task {
            await flushSave()
            guard let doc: NoteDoc = try? await ctx.call("note.setFile", NotePath(win: label, path: path)) else {
                ctx.toast("打不开这篇笔记")
                return
            }
            load(doc, placeholder: false)
            panel.makeFirstResponder(editor.textView)
        }
    }

    func reveal(_ path: String) { ctx.reveal(URL(fileURLWithPath: path)) }

    func commitTreeRename() {
        guard let path = state.renamingPath else { return }
        state.renamingPath = nil
        let next = state.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        Task {
            if path == state.path { await flushSave() }
            guard let newPath: String = try? await ctx.call("note.renameFile", NoteRenameFile(win: label, path: path, name: next)) else {
                ctx.toast("重命名失败")
                return
            }
            manager.fileRenamed(from: path, to: newPath, by: nil)
            await refreshTree()
        }
    }

    /// 文件被改名(本窗口或别的窗口 / 侧栏):跟着更新标题与路径
    func followRename(from old: String, to new: String) {
        guard state.path == old else { return }
        state.path = new
        state.title = URL(fileURLWithPath: new).lastPathComponent
        editor.baseDir = URL(fileURLWithPath: new).deletingLastPathComponent()
    }

    func deleteFile(_ path: String) {
        state.pendingDelete = nil
        Task {
            if path == state.path { saveTask?.cancel() }
            let ok: Bool = (try? await ctx.call("note.delete", NotePath(win: label, path: path))) ?? false
            guard ok else {
                ctx.toast("删除失败")
                return
            }
            await refreshTree()
            await manager.fileDeleted(path)
        }
    }

    /// 当前文件被删:切到目录里另一篇;没有了就清空成空白笔记
    func currentFileDeleted() async {
        await refreshTree()
        func first(_ ns: [NoteTreeNode]) -> String? {
            for n in ns {
                if n.dir, let f = first(n.children) { return f }
                if !n.dir { return n.path }
            }
            return nil
        }
        lastSaved = editor.string
        if let other = first(state.tree), let doc: NoteDoc = try? await ctx.call("note.setFile", NotePath(win: label, path: other)) {
            load(doc, placeholder: false)
        } else {
            state.title = ""
            state.path = ""
            lastSaved = ""
            editor.setText("")
            state.saved = true
        }
    }

    // MARK: - 查找 / 全局搜索

    func openFind() {
        guard !state.collapsed else { return }
        closeSearch()
        editor.showFindBar()
    }

    func openSearch() {
        guard !state.collapsed else { return }
        state.searchOpen = true
        state.searchFocus += 1
        root.needsLayout = true
        PBoxFocus.makeKey(panel)
        installKeyMonitor()
        runSearch()
    }

    func closeSearch() {
        guard state.searchOpen else { return }
        state.searchOpen = false
        root.needsLayout = true
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        panel.makeFirstResponder(editor.textView)
    }

    func runSearch() {
        searchTask?.cancel()
        let q = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            if q.isEmpty {
                self.state.hits = []
            } else {
                self.state.hits = (try? await self.ctx.call("note.search", NoteQuery(win: self.label, query: q), as: [NoteSearchHit].self)) ?? []
            }
            self.state.searchSel = 0
        }
    }

    func openSelectedHit() {
        guard state.hits.indices.contains(state.searchSel) else { return }
        openHit(state.hits[state.searchSel].path)
    }

    func openHit(_ path: String) {
        let q = state.searchQuery
        closeSearch()
        Task {
            if path != state.path {
                await flushSave()
                guard let doc: NoteDoc = try? await ctx.call("note.setFile", NotePath(win: label, path: path)) else { return }
                load(doc, placeholder: false)
            }
            editor.reveal(query: q)
        }
    }

    /// ↑↓ 选结果、回车打开、Esc 关闭。用本地事件监听(输入框的 field editor 会先吃掉方向键,lessons #33);组字中放行
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let code = e.keyCode
            let inPanel = e.window === self?.panel
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self, self.state.searchOpen, inPanel else { return false }
                if let tv = self.panel.firstResponder as? NSTextView, tv.hasMarkedText() { return false }
                let n = self.state.hits.count
                switch code {
                case 125:
                    if n > 0 { self.state.searchSel = (self.state.searchSel + 1) % n }
                case 126:
                    if n > 0 { self.state.searchSel = (self.state.searchSel - 1 + n) % n }
                case 36, 76:
                    self.openSelectedHit()
                case 53:
                    self.closeSearch()
                default:
                    return false
                }
                return true
            }
            return consumed ? nil : e
        }
    }

    func escape() {
        if state.searchOpen {
            closeSearch()
        } else if state.renaming {
            state.renaming = false
        } else if state.renamingPath != nil {
            state.renamingPath = nil
        } else if state.pendingDelete != nil {
            state.pendingDelete = nil
        }
    }

    // MARK: - 框架记忆

    func reportFrame() {
        let (x, y, w, h) = NoteFrameCodec.encode(panel.frame, screen: panel.screen)
        let r = NoteFrameReport(win: label, x: x, y: y, w: w, h: h)
        Task { try? await ctx.send("note.frameChanged", r) }
    }

    private func scheduleFrameReport() {
        frameTask?.cancel()
        frameTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.reportFrame()
        }
    }

    func windowDidMove(_ notification: Notification) { scheduleFrameReport() }

    func windowDidResize(_ notification: Notification) {
        root.needsLayout = true
        scheduleFrameReport()
    }

    func windowDidChangeScreen(_ notification: Notification) { panel.invalidateShadow() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }
}
