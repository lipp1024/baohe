import AppKit
import NoteKit
import Observation
import PBoxKit
import SwiftUI

/// 悬浮笔记 —— UI bundle 入口。没有卡片;⌘⇧N(ui:toggle)显示/隐藏全部笔记窗口。
/// 窗口由模块自己持有(多窗口 NSPanel,照截图钉图 PinManager 的模式),不走 manifest windows。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let manager: NoteManager

    init(context: ModuleContext) {
        manager = NoteManager(ctx: context)
        super.init()
    }

    func makeSettings() -> AnyView? { AnyView(NoteSettingsView(manager: manager)) }

    func handle(_ action: ModuleAction) {
        switch action {
        case .hotkey("toggle"): manager.toggleAll()
        #if DEBUG
            case .hotkey("__selftest"): NoteSelfTest.run(manager)
        #endif
        default: break
        }
    }

    func willTerminate() { manager.flushAllSync() }
}

struct NoteCfg: Codable {
    var alwaysOnTop: Bool?
    var saveDir: String?
}

@MainActor
@Observable
final class NoteManager {
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private(set) var windows: [Int: NoteWindowController] = [:]
    private(set) var cfg = NoteCfg()
    @ObservationIgnored private var opening: Set<Int> = []
    var pinned: Bool { cfg.alwaysOnTop ?? true }

    init(ctx: ModuleContext) {
        self.ctx = ctx
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.settingsChanged() }
        ctx.on("wake") { [weak self] _ in self?.revalidate() }
        // 逻辑进程「记到笔记」追加文本后:显示窗口 1 并重载(日历 / 暂存柜联动)
        ctx.on("open", as: NoteOpenEvent.self) { [weak self] ev in
            Task { await self?.show(ev.id, merging: true) }
        }
    }

    private func readCfg() { cfg = ctx.settings(as: NoteCfg.self) ?? NoteCfg() }

    private func settingsChanged() {
        let oldPinned = pinned
        let oldDir = cfg.saveDir ?? ""
        readCfg()
        if pinned != oldPinned { windows.values.forEach { $0.setPinned(pinned) } }
        if (cfg.saveDir ?? "") != oldDir {
            for w in windows.values where w.state.treeOpen { Task { await w.refreshTree() } }
        }
    }

    private func revalidate() {
        for w in windows.values where w.panel.isVisible {
            w.panel.setFrame(NoteFrameCodec.onScreen(w.panel.frame), display: true)
        }
    }

    // MARK: - 窗口编排(0.4.x toggle_note / show_note_id / note_new 的语义)

    /// ⌘⇧N:没有窗口 → 打开 #1;当前桌面上有可见的 → 全部隐藏;否则 → 全部显示到当前桌面
    /// (只看 isVisible 不够:窗口在别的桌面上也算 visible,一按就被藏起来,用户永远看不到)
    func toggleAll() {
        if windows.isEmpty {
            Task { await show(1) }
        } else if windows.values.contains(where: { $0.panel.isVisible && $0.panel.isOnActiveSpace }) {
            for w in windows.values { w.hide() }
        } else {
            for id in windows.keys.sorted() { Task { await show(id) } }
        }
    }

    /// 显示窗口 id(没有就建)。每次显示都从磁盘重载(文件可能被联动追加或外部改过)。
    @discardableResult
    func show(_ id: Int, merging: Bool = false) async -> NoteWindowController? {
        if let w = windows[id] {
            await w.reload(merging: merging || w.isDirty)
            w.present()
            return w
        }
        guard !opening.contains(id) else { return nil }
        opening.insert(id)
        defer { opening.remove(id) }
        let w = NoteWindowController(id: id, manager: self)
        let label = NoteLabel.label(id)
        let frame = try? await ctx.call("note.frameGet", NoteWin(win: label), as: NoteFrame?.self)
        guard let doc: NoteDoc = try? await ctx.call("note.load", NoteWin(win: label)) else {
            ctx.toast("悬浮笔记还没准备好,请稍后再试")
            return nil
        }
        windows[id] = w
        w.placeInitially(frame: frame ?? nil, doc: doc)
        w.load(doc, placeholder: true)
        w.present()
        return w
    }

    func nextID() -> Int {
        var i = 1
        while windows[i] != nil || opening.contains(i) { i += 1 }
        return i
    }

    /// 「+」(侧栏关着时):新开一个窗口
    func openNew() async {
        await show(nextID())
    }

    /// 「打开其他笔记」:选中的 .md 开到新窗口(存储根内含子文件夹均可)
    func openFile(_ path: String) async {
        if let w = windows.values.first(where: { $0.state.path == path }) {
            w.present()
            return
        }
        let id = nextID()
        let doc: NoteDoc? = try? await ctx.call("note.setFile", NotePath(win: NoteLabel.label(id), path: path))
        guard doc != nil else {
            ctx.toast("只能打开笔记目录(含子文件夹)里的 .md 文件")
            return
        }
        await show(id)
    }

    func remove(_ w: NoteWindowController) {
        windows = windows.filter { $0.value !== w }
    }

    func setPinned(_ on: Bool) {
        try? ctx.patchSettings(NoteCfg(alwaysOnTop: on))
        readCfg()
        windows.values.forEach { $0.setPinned(pinned) }
    }

    // MARK: - 多窗口同步

    func didSave(path: String, text: String, from: NoteWindowController) {
        for w in windows.values where w !== from { w.externalSave(path: path, text: text) }
    }

    func fileRenamed(from old: String, to new: String, by: NoteWindowController?) {
        for w in windows.values where w !== by { w.followRename(from: old, to: new) }
    }

    func fileDeleted(_ path: String) async {
        for w in windows.values where w.state.path == path { await w.currentFileDeleted() }
    }

    func flushAllSync() {
        for w in windows.values { w.flushSync() }
    }
}

// MARK: - 设置页

struct NoteSettingsView: View {
    let manager: NoteManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PBoxSettingsGroup {
                PBoxSettingRow("默认置顶", "也可在笔记标题栏临时切换") {
                    Toggle("", isOn: Binding(get: { manager.pinned }, set: { manager.setPinned($0) }))
                        .toggleStyle(.switch).labelsHidden()
                }
                Divider()
                PBoxSettingRow("笔记保存目录", (manager.cfg.saveDir ?? "").isEmpty ? "默认位置" : manager.cfg.saveDir) {
                    HStack(spacing: 6) {
                        if !(manager.cfg.saveDir ?? "").isEmpty {
                            Button("默认") { patchDir("") }
                        }
                        Button("选择") {
                            Task { @MainActor in
                                if let u = await manager.ctx.pickFolder(prompt: "选择") { patchDir(u.path) }
                            }
                        }
                        Button("打开") {
                            Task { @MainActor in
                                if let d: String = try? await manager.ctx.call("note.storageDir") { manager.ctx.openURL(URL(fileURLWithPath: d, isDirectory: true)) }
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
            Text("笔记是普通的 Markdown 文件(.md),图片存在保存目录的 images/ 里;删除笔记会移到废纸篓。")
                .font(.system(size: 11))
                .foregroundStyle(PBoxTheme.text2)
        }
    }

    private func patchDir(_ d: String) {
        try? manager.ctx.patchSettings(NoteCfg(saveDir: d))
    }
}
