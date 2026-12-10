import AppKit
import Observation
import PBoxKit
import SwiftUI
import UniformTypeIdentifiers

/// 暂存柜 —— UI bundle 入口。主界面是一个浮窗(manifest windows: shelf)。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: ShelfModel

    init(context: ModuleContext) {
        model = ShelfModel(ctx: context)
        super.init()
        // 设置了「启动时自动打开」:就绪后弹出(0.4.x 由壳硬编码,现在模块自理)
        if model.cfg.autoOpen == true {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                context.showWindow("shelf")
            }
        }
    }

    func makeWindowContent(_ name: String) -> AnyView? { name == "shelf" ? AnyView(ShelfWindow(model: model)) : nil }
    func makeSettings() -> AnyView? { AnyView(ShelfSettings(model: model)) }

    func handle(_ action: ModuleAction) {
        if action == .hotkey("toggle") { model.ctx.toggleWindow("shelf") }
    }
}

struct ShelfCfg: Codable {
    var autoOpen: Bool?
    /// ask | record | delete
    var clearMode: String?
}

@MainActor
@Observable
final class ShelfModel {
    private(set) var items: [ShelfItem] = []
    private(set) var cfg = ShelfCfg()
    var collapsed = false
    var confirmClear = false
    /// 「记到笔记」入口跟随笔记模块可用性(lessons #9)
    private(set) var noteAvailable = false
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var expandedHeight: CGFloat = 340

    init(ctx: ModuleContext) {
        self.ctx = ctx
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.readCfg() }
        for ev in ["up", "windowShown", "wake"] { ctx.on(ev) { [weak self] _ in self?.refresh() } }
        for ev in ["modulesChanged", "windowShown"] { ctx.on(ev) { [weak self] _ in self?.refreshNote() } }
        refresh()
        refreshNote()
    }

    func refreshNote() {
        noteAvailable = ctx.isModuleAvailable("note")
    }

    /// 记到笔记(跨模块联动 note.createFromText):每个文件一行可 ⌘ 点击打开的链接
    func sendToNote(_ list: [ShelfItem]) {
        guard noteAvailable, !list.isEmpty else { return }
        let lines = list.map { it -> String in
            let url = URL(fileURLWithPath: it.path).absoluteString
                .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            let name = it.name.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            return "- [\(name)](\(url))"
        }
        Task {
            struct Payload: Codable {
                var text: String
                var source: String
            }
            do {
                let _: PBoxAny = try await ctx.service("note", "note.createFromText", Payload(text: lines.joined(separator: "\n"), source: "暂存柜"))
            } catch {
                ctx.toast("记到笔记失败:\(error.localizedDescription)")
            }
        }
    }

    private func readCfg() { cfg = ctx.settings(as: ShelfCfg.self) ?? ShelfCfg() }

    func refresh() {
        Task { if let l: [ShelfItem] = try? await ctx.call("shelf.list") { items = l } }
    }

    func add(_ urls: [URL]) {
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        Task { if let l: [ShelfItem] = try? await ctx.call("shelf.add", ShelfPaths(paths: paths)) { items = l } }
    }

    func remove(_ id: String) {
        Task { if let l: [ShelfItem] = try? await ctx.call("shelf.remove", ShelfID(id: id)) { items = l } }
    }

    func clear(_ mode: String) {
        confirmClear = false
        Task { if let l: [ShelfItem] = try? await ctx.call("shelf.clear", ShelfClear(mode: mode)) { items = l } }
    }

    func clearTapped() {
        switch cfg.clearMode ?? "ask" {
        case "delete": clear("delete")
        case "record": clear("record")
        default: confirmClear.toggle()
        }
    }

    /// 收起成一条标题栏 / 展开回原高度
    func toggleCollapse(currentHeight: CGFloat) {
        if !collapsed {
            expandedHeight = max(200, currentHeight)
            collapsed = true
            ctx.setWindowSize("shelf", CGSize(width: 240, height: 38))
        } else {
            collapsed = false
            ctx.setWindowSize("shelf", CGSize(width: 240, height: expandedHeight))
        }
    }

    func patch(_ c: ShelfCfg) {
        try? ctx.patchSettings(c)
        readCfg()
    }
}

struct ShelfWindow: View {
    @Bindable var model: ShelfModel
    @State private var dropTargeted = false

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                header(height: geo.size.height)
                if !model.collapsed {
                    Divider().opacity(0.5)
                    if model.confirmClear { confirmBar }
                    content
                }
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            Task { @MainActor in
                var urls: [URL] = []
                for p in providers {
                    if let u = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL {
                        urls.append(u)
                    } else if let d = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                        let u = URL(dataRepresentation: d, relativeTo: nil)
                    {
                        urls.append(u)
                    }
                }
                model.add(urls)
            }
            return true
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: dropTargeted ? 2 : 0))
    }

    private func header(height: CGFloat) -> some View {
        HStack(spacing: 6) {
            // macOS 习惯:关闭按钮在左上角
            PBoxCloseButton(help: "收起暂存柜") { model.ctx.hideWindow("shelf") }
                .padding(.top, -6)
            PBoxIcon("tray.full", size: 16).foregroundStyle(Color(red: 90 / 255, green: 200 / 255, blue: 250 / 255))
            Text("暂存柜").font(.system(size: 12.5, weight: .semibold))
            if !model.items.isEmpty {
                Text(verbatim: "\(model.items.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(PBoxTheme.text2)
            }
            Spacer()
            if model.noteAvailable && !model.items.isEmpty && !model.collapsed {
                Button { model.sendToNote(model.items) } label: { PBoxIcon("note", size: 16) }
                    .buttonStyle(.plain)
                    .foregroundStyle(PBoxTheme.text2)
                    .help("记到笔记")
            }
            if !model.items.isEmpty && !model.collapsed {
                Button { model.clearTapped() } label: { PBoxIcon("trash", size: 16) }
                    .buttonStyle(.plain).foregroundStyle(PBoxTheme.text2).help("清空")
            }
            Button { model.toggleCollapse(currentHeight: height) } label: {
                PBoxIcon(model.collapsed ? "chevron.down" : "chevron.up", size: 16)
            }
            .buttonStyle(.plain).foregroundStyle(PBoxTheme.text2).help(model.collapsed ? "展开" : "收起成一条")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private var confirmBar: some View {
        HStack(spacing: 6) {
            Text("清空:").font(.system(size: 11))
            Button("只清记录") { model.clear("record") }
            Button("原文件移到废纸篓", role: .destructive) { model.clear("delete") }
            Spacer()
            Button { model.confirmClear = false } label: { PBoxIcon("xmark", size: 16) }.buttonStyle(.borderless)
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.orange.opacity(0.1))
    }

    @ViewBuilder
    private var content: some View {
        if model.items.isEmpty {
            VStack(spacing: 8) {
                PBoxIcon("arrow.down.doc", size: 39).font(.system(size: 30)).foregroundStyle(PBoxTheme.text3)
                Text("把文件或文件夹拖到这里").font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
                Text("只记引用,不复制;需要时再拖出去").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 6)], spacing: 8) {
                    ForEach(model.items) { it in ShelfTile(item: it, model: model) }
                }
                .padding(8)
            }
        }
    }
}

struct ShelfTile: View {
    let item: ShelfItem
    let model: ShelfModel
    @State private var hover = false

    var body: some View {
        let url = URL(fileURLWithPath: item.path)
        VStack(spacing: 3) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path)).resizable().frame(width: 40, height: 40)
            Text(item.name).font(.system(size: 10.5)).lineLimit(2).multilineTextAlignment(.center).truncationMode(.middle)
            if !item.isDir {
                Text(PBoxFormat.bytes(Double(item.size))).font(.system(size: 9)).foregroundStyle(PBoxTheme.text3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hover ? 0.08 : 0)))
        .onHover { hover = $0 }
        .help(item.path)
        // 拖出:原生文件拖拽,可拖到 Finder / 聊天窗口 / 网页上传框
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .contextMenu {
            Button("打开") { NSWorkspace.shared.open(url) }
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            if model.noteAvailable {
                Button("记到笔记") { model.sendToNote([item]) }
            }
            Divider()
            Button("移除记录(不删文件)") { model.remove(item.id) }
        }
    }
}

struct ShelfSettings: View {
    let model: ShelfModel

    var body: some View {
        PBoxSettingsGroup {
            PBoxSettingRow("启动时自动打开", "宝盒启动后自动弹出暂存柜") {
                Toggle("", isOn: Binding(get: { model.cfg.autoOpen ?? false }, set: { model.patch(ShelfCfg(autoOpen: $0)) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            Divider()
            PBoxSettingRow("清空方式", "点暂存柜的清空按钮时") {
                Picker("", selection: Binding(get: { model.cfg.clearMode ?? "ask" }, set: { model.patch(ShelfCfg(clearMode: $0)) })) {
                    Text("每次询问").tag("ask")
                    Text("只清记录").tag("record")
                    Text("原文件移到废纸篓").tag("delete")
                }
                .labelsHidden().frame(width: 170)
            }
        }
        Text("暂存柜只记录文件位置,不会复制文件;原文件被移动或删除后记录会自动消失。").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
    }
}
