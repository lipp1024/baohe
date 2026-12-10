import AppKit
import ApplicationServices
import ImageIO
import Observation
import PBoxKit
import SwiftUI

/// 剪贴板 —— UI bundle 入口。卡片(快速复制)+ 历史窗口(⌘⇧V,选中回车直接粘贴回原 App)+ 设置页。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: ClipModel

    init(context: ModuleContext) {
        model = ClipModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(ClipCard(model: model)) }
    func makeSettings() -> AnyView? { AnyView(ClipSettings(model: model)) }
    func makeWindowContent(_ name: String) -> AnyView? { name == "history" ? AnyView(HistoryWindow(model: model)) : nil }

    func handle(_ action: ModuleAction) {
        if action == .hotkey("toggleHistory") { model.ctx.toggleWindow("history") }
    }
}

struct ClipCfg: Codable {
    var retentionDays: Int?
    var ocr: Bool?
    var paused: Bool?
}

// MARK: - 数据

/// 一个带搜索的列表(卡片、历史窗各一份,互不干扰)
@MainActor
@Observable
final class ClipList {
    var query = "" { didSet { if query != oldValue { schedule() } } }
    private(set) var entries: [ClipEntry] = []
    private(set) var loaded = false
    @ObservationIgnored private let ctx: ModuleContext
    @ObservationIgnored private let limit: Int
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored var onLoaded: (() -> Void)?

    init(ctx: ModuleContext, limit: Int) {
        self.ctx = ctx
        self.limit = limit
    }

    func load() {
        timer?.cancel()
        token += 1
        let my = token
        Task {
            guard let l: [ClipEntry] = try? await ctx.call("clip.list", ClipListParams(query: query, limit: limit, offset: 0)), my == token else { return }
            if l != entries { entries = l }
            loaded = true
            onLoaded?()
        }
    }

    /// 逐键搜索去抖
    private func schedule() {
        timer?.cancel()
        timer = Task {
            try? await Task.sleep(for: .milliseconds(90))
            if !Task.isCancelled { load() }
        }
    }
}

@MainActor
@Observable
final class ClipModel {
    let card: ClipList
    let history: ClipList
    private(set) var cfg = ClipCfg()
    private(set) var stats: ClipStats?
    /// 历史窗:选中行、放大预览、选中项详情
    private(set) var sel = 0
    var zoom = false
    private(set) var detail: ClipDetail?
    private(set) var copiedID: Int64?
    /// 每次呼出历史窗 +1(视图据此聚焦搜索框)
    private(set) var openToken = 0
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var historyVisible = false
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var choosing = false
    @ObservationIgnored private var lastQuery = ""

    init(ctx: ModuleContext) {
        self.ctx = ctx
        card = ClipList(ctx: ctx, limit: 60)
        history = ClipList(ctx: ctx, limit: 200)
        history.onLoaded = { [weak self] in self?.clampSelection() }
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.readCfg() }
        for ev in ["changed", "up", "wake"] {
            ctx.on(ev) { [weak self] _ in
                guard let self else { return }
                card.load()
                if historyVisible { history.load() }
            }
        }
        ctx.on("windowShown") { [weak self] _ in self?.historyShown() }
        ctx.on("windowHidden") { [weak self] _ in self?.historyHidden() }
        card.load()
    }

    private func readCfg() {
        cfg = ctx.settings(as: ClipCfg.self) ?? ClipCfg()
    }

    func patch(_ c: ClipCfg) {
        try? ctx.patchSettings(c)
        readCfg()
    }

    func loadStats() {
        Task { stats = try? await ctx.call("clip.stats") }
    }

    // MARK: 操作

    func copy(_ e: ClipEntry) {
        Task {
            _ = try? await ctx.call("clip.copy", ClipID(id: e.id), as: Bool.self)
            copiedID = e.id
            try? await Task.sleep(for: .seconds(0.9))
            if copiedID == e.id { copiedID = nil }
        }
    }

    func paste(_ e: ClipEntry) {
        guard !choosing else { return }
        choosing = true
        Task {
            _ = try? await ctx.call("clip.paste", ClipID(id: e.id), as: Bool.self)  // 写剪贴板 → 壳收窗、激活原 App、⌘V
            choosing = false
        }
    }

    func togglePin(_ e: ClipEntry) {
        Task { _ = try? await ctx.call("clip.pin", ClipPin(id: e.id, pinned: !e.pinned), as: Bool.self) }
    }

    func delete(_ e: ClipEntry) {
        Task { _ = try? await ctx.call("clip.delete", ClipID(id: e.id), as: Bool.self) }
    }

    func clearUnpinned() {
        Task { try? await ctx.send("clip.clear") }
    }

    func purge(_ scope: String) {
        Task {
            _ = try? await ctx.call("clip.purge", ClipPurge(scope: scope), as: Int.self)
            loadStats()
        }
    }

    // MARK: 历史窗

    var selected: ClipEntry? { history.entries.indices.contains(sel) ? history.entries[sel] : nil }

    private func historyShown() {
        historyVisible = true
        history.query = ""
        lastQuery = ""
        sel = 0
        zoom = false
        openToken += 1
        history.load()
        installKeyMonitor()
    }

    private func historyHidden() {
        historyVisible = false
        zoom = false
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    func select(_ i: Int) {
        guard history.entries.indices.contains(i) else { return }
        if i != sel { sel = i }
        loadDetail()
    }

    func move(_ d: Int) { select(min(max(sel + d, 0), history.entries.count - 1)) }

    private func clampSelection() {
        if history.query != lastQuery {  // 换了搜索词:回到第一行
            lastQuery = history.query
            sel = 0
        }
        if sel >= history.entries.count { sel = max(history.entries.count - 1, 0) }
        loadDetail(force: true)  // 同一条也可能刚补上 OCR / 缩略图
    }

    private func loadDetail(force: Bool = false) {
        detailTask?.cancel()
        guard let e = selected else {
            detail = nil
            return
        }
        if detail?.id == e.id && !force { return }
        detailTask = Task {
            try? await Task.sleep(for: .milliseconds(40))  // 按住方向键快速滚动时不逐行请求
            guard !Task.isCancelled, let d: ClipDetail = try? await ctx.call("clip.get", ClipID(id: e.id)), !Task.isCancelled else { return }
            detail = d
        }
    }

    func hideHistory() { ctx.hideWindow("history") }

    /// 历史窗的键盘:搜索框始终保持焦点,方向键/回车/Tab/Esc 在这里截获。
    /// 用本地事件监听而不是 SwiftUI onKeyPress:输入框的 field editor 会先吃掉方向键和回车。
    /// 输入法正在组字(有 marked text)时一律放行,不抢候选词的回车和方向键。
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self, ev.window?.identifier?.rawValue == "mod-clipboard-history" else { return ev }
            if let tv = ev.window?.firstResponder as? NSTextView, tv.hasMarkedText() { return ev }
            let cmd = ev.modifierFlags.contains(.command)
            switch ev.keyCode {
            case 125: move(1)
            case 126: move(-1)
            case 36, 76:
                if let e = selected {
                    if cmd {
                        copy(e)
                        hideHistory()
                    } else {
                        paste(e)
                    }
                }
            case 48: zoom.toggle()
            case 53: hideHistory()
            case 35 where cmd: if let e = selected { togglePin(e) }  // ⌘P
            case 51 where cmd: if let e = selected { delete(e) }  // ⌘⌫
            default: return ev
            }
            return nil
        }
    }
}

// MARK: - 图片缓存

/// NSImage 不是 Sendable;后台解码出的 CGImage 装箱带回主线程
struct ImageBox: @unchecked Sendable { let image: CGImage? }

@MainActor
enum ClipImages {
    private static let thumbs = NSCache<NSString, NSImage>()
    private static let icons = NSCache<NSString, NSImage>()

    static func thumb(_ path: String) -> NSImage? {
        if let i = thumbs.object(forKey: path as NSString) { return i }
        guard let i = downscaled(path, max: 160).image.map({ NSImage(cgImage: $0, size: .zero) }) else { return nil }
        thumbs.setObject(i, forKey: path as NSString)
        return i
    }

    static func icon(_ path: String) -> NSImage? {
        if let i = icons.object(forKey: path as NSString) { return i }
        guard let i = NSImage(contentsOfFile: path) else { return nil }
        icons.setObject(i, forKey: path as NSString)
        return i
    }

    nonisolated static func downscaled(_ path: String, max: Int) -> ImageBox {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return ImageBox(image: nil) }
        return ImageBox(
            image: CGImageSourceCreateThumbnailAtIndex(
                src, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary))
    }
}

func ago(_ ts: Int64) -> String {
    let s = Date().timeIntervalSince1970 - Double(ts) / 1000
    if s < 60 { return "刚刚" }
    if s < 3600 { return "\(Int(s / 60))分钟前" }
    if s < 86400 { return "\(Int(s / 3600))小时前" }
    return "\(Int(s / 86400))天前"
}

func kindSymbol(_ kind: String) -> String {
    switch kind {
    case "image": "photo"
    case "files": "folder"
    default: "doc.text"
    }
}

/// 行首图标:图片显示缩略图,其余显示类型图标
struct EntryThumb: View {
    let entry: ClipEntry
    var size: CGFloat = 28

    var body: some View {
        Group {
            if entry.kind == "image", let p = entry.thumbPath ?? entry.path, let img = ClipImages.thumb(p) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else if entry.kind == "files", let first = entry.preview.split(separator: ",").first, entry.preview.split(separator: ",").count == 1 {
                PBoxIcon(first.contains(".") ? "doc" : "folder", size: 16).foregroundStyle(PBoxTheme.text2)
            } else {
                PBoxIcon(kindSymbol(entry.kind), size: 16).foregroundStyle(PBoxTheme.text2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.05)))
    }
}

struct SourceLine: View {
    let entry: ClipEntry

    var body: some View {
        HStack(spacing: 4) {
            if let p = entry.iconPath, let icon = ClipImages.icon(p) {
                Image(nsImage: icon).resizable().frame(width: 11, height: 11)
            }
            if let s = entry.source { Text(s).lineLimit(1) }
            Text(ago(entry.ts))
            if entry.pinned { PBoxIcon("pin.fill", size: 16).foregroundStyle(.orange) }
        }
        .font(.system(size: 10))
        .foregroundStyle(PBoxTheme.text2)
    }
}

// MARK: - 卡片

struct ClipCard: View {
    let model: ClipModel
    @State private var armClear = false

    var body: some View {
        let list = model.card
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                PBoxIcon("magnifyingglass", size: 14).font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                TextField("搜索剪贴板…", text: Bindable(list).query).textFieldStyle(.plain).font(.system(size: 12))
                if !list.entries.isEmpty {
                    Button(armClear ? "确认清空" : "清空") {
                        if armClear {
                            model.clearUnpinned()
                            armClear = false
                        } else {
                            armClear = true
                            Task {
                                try? await Task.sleep(for: .seconds(3))
                                armClear = false
                            }
                        }
                    }
                    .buttonStyle(.borderless).font(.system(size: 11)).foregroundStyle(armClear ? .red : .secondary)
                    .help("清空(保留置顶)")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            if model.cfg.paused == true {
                PBoxLabel("记录已暂停", icon: "pause.circle", size: 14).font(.system(size: 11)).foregroundStyle(.orange)
            }
            if list.entries.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        PBoxIcon("doc.on.clipboard", size: 26).font(.system(size: 20)).foregroundStyle(PBoxTheme.text3)
                        Text(list.query.isEmpty ? "复制内容后将出现在这里" : "无匹配记录").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                    }
                    Spacer()
                }
                .padding(.vertical, 12)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(list.entries) { e in CardRow(entry: e, model: model) }
                    }
                }
                .frame(height: min(CGFloat(list.entries.count) * 42, 252))
            }
        }
    }
}

struct CardRow: View {
    let entry: ClipEntry
    let model: ClipModel
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            EntryThumb(entry: entry)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.preview.isEmpty ? " " : entry.preview).font(.system(size: 12)).lineLimit(1)
                SourceLine(entry: entry)
            }
            Spacer(minLength: 4)
            if model.copiedID == entry.id {
                PBoxIcon("checkmark", size: 14).foregroundStyle(.green).font(.system(size: 11, weight: .semibold))
            } else if hover {
                Button { model.togglePin(entry) } label: { PBoxIcon(entry.pinned ? "pin.slash" : "pin", size: 16) }
                    .buttonStyle(.borderless).help(entry.pinned ? "取消置顶" : "置顶")
                Button { model.delete(entry) } label: { PBoxIcon("trash", size: 16) }
                    .buttonStyle(.borderless).help("删除")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 6)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { model.copy(entry) }
        .help("点击复制")
    }
}

// MARK: - 历史窗口

struct HistoryWindow: View {
    @Bindable var model: ClipModel
    @FocusState private var focused: Bool

    private var filter: String {
        let q = model.history.query.lowercased()
        if q == "/pic" || q.hasPrefix("/pic ") { return "图片" }
        if q == "/url" || q.hasPrefix("/url ") { return "链接" }
        return ""
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // macOS 习惯:关闭按钮在左上角
                PBoxCloseButton { model.hideHistory() }.padding(.top, -6)
                PBoxIcon("magnifyingglass", size: 20).font(.system(size: 15)).foregroundStyle(PBoxTheme.text2)
                if !filter.isEmpty {
                    Text(filter).font(.system(size: 11, weight: .medium)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                }
                TextField("搜索剪贴板…  (/url /pic 过滤)", text: Bindable(model.history).query)
                    .textFieldStyle(.plain).font(.system(size: 16)).focused($focused)
                if model.cfg.paused == true {
                    PBoxLabel("已暂停", icon: "pause.circle", size: 14).font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 46)
            Divider().opacity(0.5)
            HStack(spacing: 0) {
                if !model.zoom {
                    list.frame(width: 300)
                    Divider().opacity(0.5)
                }
                PreviewPane(model: model).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.5)
            HStack(spacing: 14) {
                ForEach(["↑↓ 选择", "⏎ 粘贴", "⌘⏎ 仅复制", "Tab 放大", "⌘P 置顶", "⌘⌫ 删除", "Esc 关闭"], id: \.self) { Text($0) }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(PBoxTheme.text2)
            .frame(height: 26)
        }
        .onAppear { focused = true }
        .onChange(of: model.openToken) {
            focused = true
            Task {  // 窗口成为 key 之后再抢一次焦点
                try? await Task.sleep(for: .milliseconds(60))
                focused = true
            }
        }
    }

    @ViewBuilder
    private var list: some View {
        let entries = model.history.entries
        if entries.isEmpty {
            VStack(spacing: 8) {
                PBoxIcon("doc.on.clipboard", size: 34).font(.system(size: 26)).foregroundStyle(PBoxTheme.text3)
                Text(!model.history.loaded ? "加载中…" : model.history.query.isEmpty ? "暂无剪贴板记录" : "无匹配记录")
                    .font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                            HistoryRow(entry: e, selected: i == model.sel)
                                .id(e.id)
                                .onTapGesture(count: 2) { model.paste(e) }
                                .simultaneousGesture(TapGesture().onEnded { model.select(i) })
                                .contextMenu {
                                    Button("粘贴") { model.paste(e) }
                                    Button("仅复制") {
                                        model.copy(e)
                                        model.hideHistory()
                                    }
                                    Button(e.pinned ? "取消置顶" : "置顶") { model.togglePin(e) }
                                    Divider()
                                    Button("删除") { model.delete(e) }
                                }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.sel) {
                    if let e = model.selected { proxy.scrollTo(e.id) }
                }
                .onChange(of: model.openToken) {
                    if let e = entries.first { proxy.scrollTo(e.id, anchor: .top) }
                }
            }
        }
    }
}

struct HistoryRow: View {
    let entry: ClipEntry
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            EntryThumb(entry: entry, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.preview.isEmpty ? " " : entry.preview).font(.system(size: 12.5)).lineLimit(1)
                SourceLine(entry: entry)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.28) : .clear))
        .contentShape(Rectangle())
    }
}

struct PreviewPane: View {
    let model: ClipModel
    @State private var big: NSImage?
    @State private var bigPath = ""

    var body: some View {
        if let d = model.detail, d.id == model.selected?.id {
            VStack(alignment: .leading, spacing: 8) {
                content(d)
                Divider().opacity(0.4)
                HStack(spacing: 8) {
                    if let s = d.source { Text("来自 \(s)") }
                    Text(ago(d.ts))
                    Spacer()
                    if d.kind == "text" { Text("\(d.chars) 字") }
                }
                .font(.system(size: 10.5))
                .foregroundStyle(PBoxTheme.text2)
            }
            .padding(12)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func content(_ d: ClipDetail) -> some View {
        switch d.kind {
        case "image":
            VStack(spacing: 8) {
                Group {
                    if let big, bigPath == d.path {
                        Image(nsImage: big).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let o = d.ocrText, !o.isEmpty {
                    ScrollView { Text(o).font(.system(size: 11)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: model.zoom ? 70 : 110)
                }
            }
            .task(id: d.path) {
                guard let p = d.path else { return }
                let box = await Task.detached(priority: .userInitiated) { ClipImages.downscaled(p, max: 1600) }.value
                big = box.image.map { NSImage(cgImage: $0, size: .zero) }
                bigPath = p
            }
        case "files":
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach((d.text ?? "").split(separator: "\n").map(String.init), id: \.self) { p in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 28, height: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((p as NSString).lastPathComponent).font(.system(size: 12.5))
                                Text(p).font(.system(size: 10)).foregroundStyle(PBoxTheme.text2).lineLimit(1).truncationMode(.middle)
                            }
                            if !FileManager.default.fileExists(atPath: p) {
                                Text("已不存在").font(.system(size: 10)).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            ScrollView {
                Text(d.text ?? "")
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if d.chars > 20_000 {
                    Text("……(预览只显示前 2 万字,粘贴为全文)").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                }
            }
        }
    }
}

// MARK: - 设置

struct ClipSettings: View {
    let model: ClipModel
    @State private var armed = ""
    @State private var trusted = AXIsProcessTrusted()

    private static let retention: [(Int, String)] = [(1, "1 天"), (7, "7 天"), (30, "30 天"), (365, "1 年"), (0, "永久")]
    private static let buckets: [(String, Int, String)] = [("1d", 1, "一天前"), ("7d", 7, "一周前"), ("30d", 30, "一月前"), ("365d", 365, "一年前")]

    var body: some View {
        let days = model.cfg.retentionDays ?? 7
        PBoxSettingsGroup {
            PBoxSettingRow("历史记忆时长", "超期的非置顶记录会自动清除") {
                Picker("", selection: Binding(get: { days }, set: { model.patch(ClipCfg(retentionDays: $0)) })) {
                    ForEach(Self.retention, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 260)
            }
            Divider()
            PBoxSettingRow("图片文字识别(OCR)", "离线识别图内文字,可搜索、可预览") {
                Toggle("", isOn: Binding(get: { model.cfg.ocr ?? false }, set: { model.patch(ClipCfg(ocr: $0)) })).toggleStyle(.switch).labelsHidden()
            }
            Divider()
            PBoxSettingRow("暂停记录", "暂停期间复制的内容不会进入历史") {
                Toggle("", isOn: Binding(get: { model.cfg.paused ?? false }, set: { model.patch(ClipCfg(paused: $0)) })).toggleStyle(.switch).labelsHidden()
            }
        }
        PBoxSettingsGroup {
            PBoxSettingRow("自动粘贴", trusted ? "已授权「辅助功能」:历史窗回车直接粘贴到原来的 App" : "需要「辅助功能」权限;未授权时只复制,需手动 ⌘V") {
                if trusted {
                    PBoxLabel("已授权", icon: "checkmark.circle.fill", size: 14).font(.system(size: 11)).foregroundStyle(.green)
                } else {
                    Button("去授权") {
                        model.ctx.openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .controlSize(.small)
                }
            }
        }
        PBoxSettingsGroup {
            HStack {
                Text("存储").font(.system(size: 13, weight: .medium))
                if let s = model.stats {
                    Text("共 \(s.total) 条,其中图片 \(s.images) 张").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                ForEach(Self.buckets.filter { days == 0 || $0.1 < days }, id: \.0) { b in
                    purgeButton(b.0, "清除\(b.2)")
                }
                Spacer()
                purgeButton("all", "全部清除", destructive: true).help("连同置顶记录一起清除")
            }
            Text("按时间清除只删非置顶记录;「全部清除」含置顶。再点一次确认。").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
        }
        .task {
            model.loadStats()
            trusted = AXIsProcessTrusted()
        }
    }

    private func purgeButton(_ scope: String, _ label: String, destructive: Bool = false) -> some View {
        Button(armed == scope ? "确认?" : label) {
            if armed == scope {
                armed = ""
                model.purge(scope)
            } else {
                armed = scope
            }
        }
        .controlSize(.small)
        .foregroundStyle(armed == scope || destructive ? .red : .primary)
    }
}
