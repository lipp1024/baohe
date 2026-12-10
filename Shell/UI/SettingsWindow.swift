import AppKit
import BaoheCore
import PBoxKit
import ServiceManagement
import SwiftUI

/// 设置窗口(普通可激活窗口)。首次打开出现在光标所在屏中央。
@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let makeView: () -> AnyView
    private let screens: ScreenService

    init(screens: ScreenService, makeView: @escaping () -> AnyView) {
        self.screens = screens
        self.makeView = makeView
    }

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 680, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
                defer: false)
            w.title = "宝盒设置"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.minSize = CGSize(width: 600, height: 440)
            w.contentViewController = NSHostingController(rootView: makeView())
            w.setContentSize(CGSize(width: 680, height: 560))
            let vf = screens.cursorScreen.visibleFrame
            w.setFrameOrigin(CGPoint(x: vf.midX - 340, y: vf.midY - 280))
            window = w
        }
        guard let window else { return }
        // 窗口留在已拔掉的屏上 → 拉回光标屏
        if window.screen == nil {
            let vf = screens.cursorScreen.visibleFrame
            window.setFrameOrigin(CGPoint(x: vf.midX - window.frame.width / 2, y: vf.midY - window.frame.height / 2))
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

/// 设置窗当前页(外部可跳转:向导「打开快捷键设置」、模块更新红点…)
@MainActor
@Observable
final class SettingsNav {
    var page = "appearance"
}


struct SettingsView: View {
    let settings: SettingsStore
    let hotkeys: HotkeyService
    let loginItem: LoginItemService
    let modules: ModuleHost
    let paths: AppPaths
    var market: MarketModel?
    var installer: ModuleInstaller?
    var trayOptions: () -> [(mode: String, label: String)] = { [("baohe", "宝盒")] }
    @Bindable var nav: SettingsNav
    var updates: UpdateService?

    private struct Page: Identifiable {
        var id: String
        var title: String
        var symbol: String
        var tint: String
    }

    /// 与 0.4.x 侧栏同序同色;「关于」是原生版新增
    private var builtinPages: [Page] {
        [
            Page(id: "appearance", title: "外观", symbol: "eye", tint: "#8e8e93"),
            Page(id: "modules", title: "模块状态", symbol: "grip", tint: "#007aff"),
            Page(id: "market", title: "模块市场", symbol: "bag", tint: "#ff9500"),
            Page(id: "hotkeys", title: "快捷键", symbol: "bolt", tint: "#5e5ce6"),
            Page(id: "ai", title: "AI 模型", symbol: "chip", tint: "#af52de"),
            Page(id: "about", title: "关于与更新", symbol: "info", tint: "#8e8e93"),
        ]
    }

    /// 已装、启用、提供设置页、界面已装载的模块 → 侧栏「模块」组(manifest 驱动,零壳硬编码)
    private var modulePages: [Page] {
        modules.registry.modules.values
            .filter { $0.manifest.settings?.page == true && modules.isEnabled($0.id) && modules.uiLoaded.contains($0.id) }
            .sorted { $0.manifest.name < $1.manifest.name }
            .map { Page(id: "mod:\($0.id)", title: $0.manifest.name, symbol: $0.manifest.symbol, tint: $0.manifest.tint) }
    }

    /// 旧页名兼容(general / membership)+ 当前页的模块被卸载/停用时退回外观
    private var page: String {
        switch nav.page {
        case "general": return "appearance"
        case "membership", "account": return "about"
        default:
            if nav.page.hasPrefix("mod:"), !modulePages.contains(where: { $0.id == nav.page }) { return "appearance" }
            return nav.page
        }
    }

    private var title: String { (builtinPages + modulePages).first { $0.id == page }?.title ?? "" }
    private var moduleUpdatesPending: Int { market?.updates.count ?? 0 }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(PBoxTheme.separator).frame(width: 0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(title).font(.system(size: 20, weight: .bold))
                        Spacer()
                        if page == "modules", market != nil { MiniButton(title: "模块市场…") { select("market") } }
                    }
                    content
                }
                .id(page)
                .transition(.opacity.combined(with: .offset(y: 3)))
                .padding(EdgeInsets(top: 26, leading: 30, bottom: 26, trailing: 30))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
        }
        .frame(minWidth: 600, minHeight: 440)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("宝").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                        LinearGradient(colors: [Color(red: 1, green: 138 / 255, blue: 61 / 255), Color(red: 1, green: 94 / 255, blue: 58 / 255)], startPoint: .topLeading, endPoint: .bottomTrailing)))
                Text("设置").font(.system(size: 14, weight: .bold))
                Spacer()
                if let updates, updates.available {
                    Button { updates.prompt() } label: {
                        Text(updates.busy ? "下载中" : "更新").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 8).frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PBoxTheme.accent))
                    }
                    .buttonStyle(.plain)
                    .help("发现新版本 \(updates.info?.latestVersion ?? "")")
                }
            }
            .padding(EdgeInsets(top: 4, leading: 8, bottom: 14, trailing: 8))
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    groupLabel("通用")
                    ForEach(builtinPages) { p in
                        NavRow(title: p.title, symbol: p.symbol, tint: PBoxTheme.color(hex: p.tint), selected: p.id == page,
                               dot: p.id == "modules" && moduleUpdatesPending > 0) { select(p.id) }
                            .help(p.id == "modules" && moduleUpdatesPending > 0 ? "\(moduleUpdatesPending) 个模块可更新" : "")
                    }
                    if !modulePages.isEmpty {
                        groupLabel("模块")
                        ForEach(modulePages) { p in
                            NavRow(title: p.title, symbol: p.symbol, tint: PBoxTheme.color(hex: p.tint), selected: p.id == page, dot: false) { select(p.id) }
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            Text("宝盒 · v\(UpdateSection.appVersion)").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
                .frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .padding(EdgeInsets(top: 38, leading: 10, bottom: 10, trailing: 10))
        .frame(width: 176)
        .background(Color.primary.opacity(0.03))
    }

    private func groupLabel(_ t: String) -> some View {
        Text(t).font(.system(size: 10, weight: .bold)).tracking(0.5).foregroundStyle(PBoxTheme.text3)
            .padding(EdgeInsets(top: 12, leading: 9, bottom: 4, trailing: 9))
    }

    private func select(_ id: String) {
        PBoxMotion.animate(PBoxMotion.page) { nav.page = id }
    }

    @ViewBuilder
    private var content: some View {
        switch page {
        case "appearance": AppearancePane(settings: settings, loginItem: loginItem, modules: modules, trayOptions: trayOptions())
        case "modules": ModuleStatusPane(settings: settings, modules: modules, market: market, installer: installer) { select("market") }
        case "market":
            if let market { MarketPane(market: market, modules: modules, settings: settings) }
        case "hotkeys": HotkeysPane(settings: settings, hotkeys: hotkeys, modules: modules)
        case "ai": AIModelsPane(settings: settings)
        case "about": AboutPane(paths: paths, updates: updates)
        default:
            if page.hasPrefix("mod:"), let v = modules.ui(String(page.dropFirst(4)))?.makeSettings() {
                SettingsCard { v.padding(.vertical, 12) }
            } else {
                Text("该模块没有设置页").foregroundStyle(PBoxTheme.text2)
            }
        }
    }
}

/// 侧栏行:20×20 彩色圆角图标块 + 名称;选中 = 主色实底白字(0.4.x `nav button.active`)
struct NavRow: View {
    let title: String
    let symbol: String
    let tint: Color
    let selected: Bool
    let dot: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                PBoxIcon(symbol, size: 12, stroke: 1.9).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint))
                    .shadow(color: .black.opacity(0.2), radius: 0.75, y: 1)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                Spacer(minLength: 0)
                if dot { Circle().fill(selected ? Color.white : PBoxTheme.accent).frame(width: 7, height: 7) }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(selected ? PBoxTheme.accent : hover ? PBoxTheme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}


/// 快捷键(0.4.x 同款):卡片逐行,「−」停用(划掉,跨重启保留)、「↺」恢复默认
struct HotkeysPane: View {
    let settings: SettingsStore
    let hotkeys: HotkeyService
    var modules: ModuleHost?

    private struct Row: Identifiable {
        var id: String { key }
        var key: String
        var label: String
        var def: String
    }

    private var rows: [Row] {
        var out = [Row(key: "panel", label: "呼出面板", def: BaoheCore.Settings.defaultPanelHotkey)]
        guard let modules else { return out }
        for m in modules.registry.modules.values.sorted(by: { $0.manifest.name < $1.manifest.name }) where modules.isEnabled(m.id) {
            for hk in m.manifest.hotkeys {
                out.append(Row(key: "\(m.id).\(hk.action)", label: "\(m.manifest.name) · \(hk.label)", def: hk.default))
            }
        }
        return out
    }

    var body: some View {
        SettingsCard {
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                row(r, top: i > 0)
            }
        }
        PaneNote("按「−」停用某个快捷键(划掉),需要时再「↺」启用。停用后该快捷键不再响应,跨重启保留。")
        if !hotkeys.failures.isEmpty {
            SettingsCard {
                ForEach(hotkeys.failures, id: \.self) { f in
                    Text("\(f.action)「\(f.accelerator)」:\(f.reason)").font(.system(size: 11.5)).foregroundStyle(PBoxTheme.warn).padding(.vertical, 6)
                }
            }
        }
    }

    private func row(_ r: Row, top: Bool) -> some View {
        let locked = false
        let value = Binding(
            get: { settings.settings.hotkeys[r.key] ?? "" },
            set: { v in settings.update { $0.hotkeys[r.key] = v } })
        let off = value.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            Text(r.label).font(.system(size: 13)).strikethrough(off && !locked).foregroundStyle(off && !locked ? PBoxTheme.text3 : .primary)
            Spacer(minLength: 8)
            HotkeyRecorderView(value: value).disabled(locked || off).opacity(off && !locked ? 0.45 : 1)
            if !locked {
                Button {
                    value.wrappedValue = off ? r.def : ""
                } label: {
                    PBoxIcon(off ? "undo" : "minus", size: off ? 12 : 13).foregroundStyle(off ? PBoxTheme.accent : PBoxTheme.text3)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(off ? PBoxTheme.accent.opacity(0.13) : PBoxTheme.chip))
                }
                .buttonStyle(.plain)
                .help(off ? "启用快捷键" : "停用快捷键(可再启用)")
            }
        }
        .padding(.vertical, 9)
        .opacity(locked ? 0.55 : 1)
        .overlay(alignment: .top) { if top { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) } }
    }
}

struct AboutPane: View {
    let paths: AppPaths
    var updates: UpdateService?

    var body: some View {
        SettingsCard {
            SettingsRow(title: "版本") {
                Text("\(UpdateSection.appVersion)(开源版)").font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
            }
            SettingsRow(title: "数据目录", top: true) {
                Button(paths.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                    NSWorkspace.shared.activateFileViewerSelecting([paths.root])
                }
                .buttonStyle(.link).font(.system(size: 12))
            }
            if let repo = updates?.repo {
                SettingsRow(title: "项目主页", top: true) {
                    Button("github.com/\(repo)") { NSWorkspace.shared.open(URL(string: "https://github.com/\(repo)")!) }
                        .buttonStyle(.link).font(.system(size: 12))
                }
            }
        }
        if let updates { UpdateSection(updates: updates) }
    }
}
