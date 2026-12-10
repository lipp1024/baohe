import AppKit
import NoteKit
import Observation
import PBoxKit
import SwiftUI

/// 一个笔记窗口的界面状态(标题栏 / 侧栏 / 全局搜索浮层共用)。
@MainActor
@Observable
final class NoteWinState {
    let id: Int
    var title = "悬浮笔记"
    var path = ""
    var saved = true
    var collapsed = false
    var treeOpen = false
    var sourceMode = false
    var pinned = true
    var renaming = false
    var draftTitle = ""
    // 侧栏
    var tree: [NoteTreeNode] = []
    var collapsedDirs: Set<String> = []
    var renamingPath: String?
    var renameDraft = ""
    var pendingDelete: String?
    // 全局搜索
    var searchOpen = false
    var searchQuery = ""
    var hits: [NoteSearchHit] = []
    var searchSel = 0
    var searchFocus = 0

    @ObservationIgnored weak var controller: NoteWindowController?

    init(id: Int) {
        self.id = id
    }

    static func label(_ name: String) -> String {
        name.hasSuffix(".md") ? String(name.dropLast(3)) : name
    }
}

// MARK: - 标题栏(34pt)

struct NoteTitleBar: View {
    @Bindable var state: NoteWinState
    @FocusState private var renameFocused: Bool

    private var c: NoteWindowController? { state.controller }

    var body: some View {
        HStack(spacing: 6) {
            // macOS 习惯:关闭按钮在左上角(lessons #28)
            PBoxCloseButton(help: state.id == 1 ? "关闭(隐藏)" : "关闭") { c?.close() }
                .padding(.top, -6)
                .padding(.leading, -2)
            NoteIconButton("sidebar", help: state.treeOpen ? "收起笔记目录" : "打开笔记目录", on: state.treeOpen) { c?.toggleTree() }
                .disabled(state.collapsed)
                .opacity(state.collapsed ? 0.4 : 1)
            NoteIconButton("plus", size: 14, help: state.treeOpen ? "新建笔记(当前窗口)" : "新建笔记窗口", tint: PBoxTheme.accent) { c?.newNote() }
            NoteIconButton("note", size: 14, help: "打开其他笔记", tint: PBoxTheme.accent) { c?.pickFile() }
            titleView
            Spacer(minLength: 4)
            if !state.collapsed {
                Text(state.saved ? "已保存" : "保存中…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PBoxTheme.text3)
                    .lineLimit(1)
                    .fixedSize()
                NoteIconButton(state.sourceMode ? "pencil" : "columns", help: state.sourceMode ? "关闭源码模式" : "打开源码模式", on: state.sourceMode) {
                    c?.toggleSource()
                }
                NoteIconButton(state.pinned ? "pin" : "pinOff", help: state.pinned ? "取消置顶" : "窗口置顶", on: state.pinned) { c?.togglePin() }
            }
            NoteIconButton("chevron", help: state.collapsed ? "展开" : "收起", rotation: state.collapsed ? -90 : 90) { c?.toggleCollapse() }
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        // 拖动窗口由 NotePanel.sendEvent 统一处理(标题栏按下后移动 ≥3pt 即拖,否则照常点击/双击)
    }

    @ViewBuilder
    private var titleView: some View {
        if state.renaming {
            TextField("", text: $state.draftTitle)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .bold))
                .padding(.horizontal, 7)
                .frame(minWidth: 82, maxWidth: 210, minHeight: 22, maxHeight: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(PBoxTheme.chip))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PBoxTheme.accent.opacity(0.45), lineWidth: 0.5))
                .focused($renameFocused)
                .onSubmit { c?.commitRename() }
                .onExitCommand { state.renaming = false }
                .onAppear { renameFocused = true }
                .onChange(of: renameFocused) { _, f in if !f && state.renaming { c?.commitRename() } }
        } else {
            Text(state.title.isEmpty ? " " : state.title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(state.collapsed ? PBoxTheme.text2 : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: state.collapsed ? .infinity : 210, alignment: .leading)
                .help("双击重命名")
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { c?.beginRename() }
        }
    }
}

/// 22×22 图标按钮(0.4.x `.ib`):悬停浅底,开启态主色 + 13% 主色底
struct NoteIconButton: View {
    let icon: String
    let size: CGFloat
    let help: String
    let on: Bool
    let tint: Color?
    let rotation: Double
    let action: () -> Void
    @State private var hover = false

    init(_ icon: String, size: CGFloat = 13, help: String, on: Bool = false, tint: Color? = nil, rotation: Double = 0, action: @escaping () -> Void) {
        self.icon = icon
        self.size = size
        self.help = help
        self.on = on
        self.tint = tint
        self.rotation = rotation
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            PBoxIcon(icon, size: size + 3)
                .rotationEffect(.degrees(rotation))
                .pboxAnimation(PBoxMotion.spring(0.18), value: rotation)
                .frame(width: 22, height: 22)
                .foregroundStyle(on ? PBoxTheme.accent : tint ?? (hover ? Color.primary : PBoxTheme.text2))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(on ? PBoxTheme.accent.opacity(0.13) : hover ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(PBoxPressStyle())
        .help(help)
        .onHover { hover = $0 }
        .pboxAnimation(PBoxMotion.quick, value: hover)
    }
}

// MARK: - 侧栏目录树(188pt)

struct NoteSidebar: View {
    @Bindable var state: NoteWinState
    @FocusState private var renameFocused: Bool

    private var c: NoteWindowController? { state.controller }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                if state.tree.isEmpty {
                    Text("还没有笔记文件")
                        .font(.system(size: 11))
                        .foregroundStyle(PBoxTheme.text3)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                } else {
                    ForEach(flatten(state.tree, depth: 0), id: \.node.path) { item in
                        row(item.node, depth: item.depth)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .scrollIndicators(.never)
    }

    private func flatten(_ nodes: [NoteTreeNode], depth: Int) -> [(node: NoteTreeNode, depth: Int)] {
        var out: [(NoteTreeNode, Int)] = []
        for n in nodes {
            out.append((n, depth))
            if n.dir, !state.collapsedDirs.contains(n.path) { out += flatten(n.children, depth: depth + 1) }
        }
        return out
    }

    @ViewBuilder
    private func row(_ n: NoteTreeNode, depth: Int) -> some View {
        if n.dir {
            Button {
                if state.collapsedDirs.contains(n.path) { state.collapsedDirs.remove(n.path) } else { state.collapsedDirs.insert(n.path) }
            } label: {
                HStack(spacing: 4) {
                    PBoxIcon("chevron", size: 12)
                        .rotationEffect(.degrees(state.collapsedDirs.contains(n.path) ? 0 : 90))
                        .foregroundStyle(PBoxTheme.text3)
                    Text(n.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(8 + depth * 12) - 4)
                .padding(.vertical, 4)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(NoteRowStyle(current: false))
        } else if state.renamingPath == n.path {
            TextField("笔记名称", text: $state.renameDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(PBoxTheme.chip))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PBoxTheme.accent, lineWidth: 0.5))
                .padding(.leading, CGFloat(20 + depth * 12) - 8)
                .focused($renameFocused)
                .onAppear { renameFocused = true }
                .onSubmit { c?.commitTreeRename() }
                .onExitCommand { state.renamingPath = nil }
                .onChange(of: renameFocused) { _, f in if !f && state.renamingPath != nil { c?.commitTreeRename() } }
        } else if state.pendingDelete == n.path {
            HStack(spacing: 6) {
                Button { c?.deleteFile(n.path) } label: {
                    HStack(spacing: 4) {
                        PBoxIcon("trash", size: 13)
                        Text("移到废纸篓").font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(PBoxTheme.bad))
                }
                .buttonStyle(.plain)
                Button("取消") { state.pendingDelete = nil }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PBoxTheme.text2)
            }
            .padding(.leading, CGFloat(20 + depth * 12) - 8)
            .help(NoteWinState.label(n.name))
        } else {
            Button { c?.openFromTree(n.path) } label: {
                HStack(spacing: 0) {
                    Text(NoteWinState.label(n.name))
                        .font(.system(size: 12, weight: n.path == state.path ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(20 + depth * 12) - 8)
                .padding(.vertical, 4)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(NoteRowStyle(current: n.path == state.path))
            .help(n.name)
            .contextMenu {
                Button("重命名") {
                    state.renameDraft = NoteWinState.label(n.name)
                    state.renamingPath = n.path
                }
                Button("在 Finder 中显示") { c?.reveal(n.path) }
                Divider()
                Button("删除…") { state.pendingDelete = n.path }
            }
        }
    }
}

struct NoteRowStyle: ButtonStyle {
    let current: Bool

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, current: current)
    }

    struct Row: View {
        let configuration: Configuration
        let current: Bool
        @State private var hover = false

        var body: some View {
            configuration.label
                .foregroundStyle(current ? PBoxTheme.accent : hover ? Color.primary : PBoxTheme.text2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(current ? PBoxTheme.accent.opacity(0.12) : hover ? PBoxTheme.hover : .clear))
                .onHover { hover = $0 }
                .pboxAnimation(PBoxMotion.quick, value: hover)
        }
    }
}

// MARK: - 全局搜索浮层(⌘⇧F)

struct NoteSearchOverlay: View {
    @Bindable var state: NoteWinState
    @FocusState private var focused: Bool

    private var c: NoteWindowController? { state.controller }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                PBoxIcon("search", size: 15).foregroundStyle(PBoxTheme.text3)
                TextField("搜索所有笔记…", text: $state.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    .onChange(of: state.searchQuery) { _, _ in c?.runSearch() }
                    .onSubmit { c?.openSelectedHit() }
                NoteIconButton("x", help: "关闭 (Esc)") { c?.closeSearch() }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            Rectangle().fill(PBoxTheme.separator).frame(height: 0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if state.hits.isEmpty {
                            Text(state.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty ? "输入关键词,搜索所有笔记内容" : "没有匹配的笔记")
                                .font(.system(size: 12))
                                .foregroundStyle(PBoxTheme.text3)
                                .padding(.vertical, 24)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(Array(state.hits.enumerated()), id: \.element.path) { i, h in
                            hitRow(h, selected: i == state.searchSel)
                                .id(i)
                                .onHover { if $0 { state.searchSel = i } }
                                .onTapGesture { c?.openHit(h.path) }
                        }
                    }
                    .padding(4)
                }
                .onChange(of: state.searchSel) { _, i in proxy.scrollTo(i) }
            }
        }
        .background(Color(nsColor: NoteStyle.solidBG))
        .onAppear { focused = true }
        .onChange(of: state.searchFocus) { _, _ in focused = true }
    }

    private func hitRow(_ h: NoteSearchHit, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(NoteWinState.label(h.name))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(h.path == state.path ? PBoxTheme.accent : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(verbatim: String(h.count))
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(PBoxTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(PBoxTheme.accent.opacity(0.13)))
            }
            if !h.snippet.isEmpty {
                Text(h.snippet).font(.system(size: 11)).foregroundStyle(PBoxTheme.text3).lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? PBoxTheme.accent.opacity(0.14) : .clear))
        .contentShape(Rectangle())
    }
}

/// 首击即响应的 NSHostingView(浮窗不在前台时第一下点击就生效)
final class NoteHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
