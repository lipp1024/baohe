import AppKit
import BaoheCore
import Observation
import PBoxKit
import SwiftUI

/// 首装向导(可跳过):① 欢迎 → ② 选模块(内置模块勾选 = 启用、取消 = 停用;目录里的社区模块勾选 = 在线安装;权限跟着模块走)→ ③ 组装面板 → ④ 完成。
/// 0.4.x `Tutorial.svelte` 的原生版;只在 `settings.tutorialDone == false` 时出现(0.4.x 老用户该字段已为 true)。
@MainActor
@Observable
final class OnboardingModel {
    static let steps = ["欢迎", "选模块", "组装面板", "完成"]
    static let categoryOrder = ["系统显示", "办公效率", "开发常用"]

    var step = 0
    private(set) var catalog: [CatalogItem] = []
    var picked: [String: Bool] = [:]
    private(set) var catalogError = ""
    private(set) var installError = ""
    private(set) var applying = false
    /// id → pending / download / done
    private(set) var progress: [String: String] = [:]
    private(set) var needsRestart = false

    @ObservationIgnored let source: ModuleCatalog
    @ObservationIgnored let installer: ModuleInstaller
    @ObservationIgnored let registry: ModuleRegistry
    @ObservationIgnored let settings: SettingsStore
    let perms: PermissionService
    /// 授权弹框会把向导窗挤到后面:多次拉回(0.4.x restoreTutorial)
    @ObservationIgnored var restoreWindow: () -> Void = {}
    @ObservationIgnored var onFinish: (_ openHotkeys: Bool) -> Void = { _ in }

    init(source: ModuleCatalog, installer: ModuleInstaller, registry: ModuleRegistry, settings: SettingsStore, perms: PermissionService) {
        self.source = source
        self.installer = installer
        self.registry = registry
        self.settings = settings
        self.perms = perms
    }

    var groups: [(cat: String, items: [CatalogItem])] {
        let byCat = Dictionary(grouping: catalog) { $0.category.isEmpty ? "其他" : $0.category }
        let rank = { (c: String) in (Self.categoryOrder.firstIndex(of: c) ?? 98) + 1 }
        return byCat.keys.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0 < $1 }.map { ($0, byCat[$0]!) }
    }

    var pickedIds: [String] { catalog.filter { picked[$0.id] == true }.map(\.id) }

    func installed(_ id: String) -> Bool { registry.module(id) != nil }

    /// 列表 = 本机已有模块(内置 / 已装)+ 目录里还没装的社区模块。目录拉不到不影响内置模块。
    func load() async {
        catalogError = ""
        var items = registry.modules.values.sorted { $0.manifest.name < $1.manifest.name }.map { m in
            CatalogItem(id: m.id, name: m.manifest.name, hint: m.manifest.hint, symbol: m.manifest.symbol, tint: m.manifest.tint,
                        category: m.manifest.category, description: m.manifest.description, permissions: m.manifest.permissions,
                        version: m.manifest.version)
        }
        if source.isConfigured {
            do {
                let remote = try await source.modules()
                items += remote.filter { r in !items.contains { $0.id == r.id } }
            } catch {
                catalogError = "社区模块目录暂时获取不到(内置模块不受影响):\(error.localizedDescription)"
            }
        }
        catalog = items
        for m in catalog where picked[m.id] == nil {
            // 本机已有的:按当前启用状态;社区模块默认不勾
            picked[m.id] = installed(m.id) && !settings.settings.isModuleDisabled(m.id)
        }
        await perms.refresh()
    }

    func toggle(_ m: CatalogItem) {
        picked[m.id] = !(picked[m.id] ?? false)
    }

    /// 「下一步」:装勾选的、卸取消的 → 请求已选模块需要的权限 → 进入组装
    func toPlacement() async {
        applying = true
        defer { applying = false }
        installError = ""
        let toInstall = catalog.filter { picked[$0.id] == true && !installed($0.id) }
        progress = Dictionary(uniqueKeysWithValues: toInstall.map { ($0.id, "pending") })
        var ok = true
        for m in catalog {
            let want = picked[m.id] == true
            do {
                if want && !installed(m.id) {
                    progress[m.id] = "download"
                    try await installer.installFromCatalog(m)
                    progress[m.id] = "done"
                } else if installed(m.id) {
                    // 本机已有的模块:勾选 = 启用,取消 = 停用(内置模块不卸载)
                    settings.update { s in
                        if let i = s.cards.firstIndex(where: { $0.id == m.id }) { s.cards[i].disabled = !want }
                    }
                }
            } catch {
                installError = "「\(m.name)」安装失败:\(error.localizedDescription)"
                progress[m.id] = nil
                ok = false
            }
        }
        guard ok else { return }
        await requestPermissions()
        scheduleRestore([0.6, 1.5, 3, 6, 10])
        PBoxMotion.animate(PBoxMotion.spring(0.28)) { step = 2 }
    }

    private func requestPermissions() async {
        await perms.refresh()
        var needed = Set<String>()
        for m in catalog where picked[m.id] == true { needed.formUnion(m.permissions) }
        for kind in needed.sorted() where PermissionService.requestable.contains(kind) && perms.state(kind) != "granted" {
            await perms.request(kind)
            restoreWindow()
        }
        await perms.refresh()
        // 屏幕录制授权只对新进程生效
        if needed.contains("screen") && perms.state("screen") != "granted" { needsRestart = true }
    }

    func requestChip(_ kind: String) {
        Task {
            await perms.request(kind)
            scheduleRestore([1.2, 3, 6, 10])
        }
    }

    func scheduleRestore(_ delays: [Double]) {
        for d in delays {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(d))
                self?.restoreWindow()
                await self?.perms.refresh()
            }
        }
    }

    /// 进入完成页:托盘模式给合理默认(优先日历,其次第一个模块模式,再不行宝盒)
    func ensureTrayDefault(_ options: [String]) {
        guard !options.contains(settings.settings.trayMode) else { return }
        let next = options.contains("calendar") ? "calendar" : (options.dropFirst().first ?? "baohe")
        settings.update { $0.trayMode = next }
    }

    func finish(openHotkeys: Bool) {
        settings.update { $0.tutorialDone = true }
        settings.persistNow()
        onFinish(openHotkeys)
    }
}

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    let modules: ModuleHost
    let trayOptions: () -> [(mode: String, label: String)]
    let relaunch: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                Group {
                    switch model.step {
                    case 0: welcome
                    case 1: pickModules
                    case 2: compose
                    default: done
                    }
                }
                .id(model.step)
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 10)), removal: .opacity))
                .padding(EdgeInsets(top: 16, leading: 22, bottom: 18, trailing: 22))
            }
            .scrollIndicators(.never)
            footer
        }
        .frame(width: 620, height: 540)
        .background(
            LinearGradient(colors: [PBoxTheme.accent.opacity(0.07), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35))
                .background(.background))
        .task { await model.load() }
    }

    // MARK: 头尾

    private var header: some View {
        HStack(spacing: 13) {
            BrandMark(size: 38, radius: 10, font: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text("首次运行宝盒").font(.system(size: 19, weight: .bold))
                Text("四步完成,随时可以跳过。").font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(Array(OnboardingModel.steps.enumerated()), id: \.offset) { i, name in
                    let on = i == model.step, isDone = i < model.step
                    HStack(spacing: 5) {
                        Text("\(i + 1)").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(on || isDone ? Color.white : PBoxTheme.text3)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(on ? PBoxTheme.accent : isDone ? PBoxTheme.good : PBoxTheme.cardBG))
                        Text(name).font(.system(size: 11)).fixedSize()
                    }
                    .foregroundStyle(on ? PBoxTheme.accent : isDone ? PBoxTheme.text2 : PBoxTheme.text3)
                    .padding(.leading, 4).padding(.trailing, 9).frame(height: 24)
                    .background(Capsule().fill(on ? PBoxTheme.accent.opacity(0.14) : PBoxTheme.chip))
                }
            }
            .pboxAnimation(PBoxMotion.spring(0.28), value: model.step)
        }
        .padding(EdgeInsets(top: 40, leading: 28, bottom: 14, trailing: 28))
        .overlay(alignment: .bottom) { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            GhostButton("跳过") { model.finish(openHotkeys: false) }
            Spacer()
            if model.step > 0 {
                GhostButton("上一步") { go(model.step - 1) }
            }
            switch model.step {
            case 1:
                PrimaryButton(model.applying ? (model.progress.values.contains("download") ? "安装中…" : "授权中…") : "下一步",
                              disabled: model.pickedIds.isEmpty || model.applying) {
                    Task { await model.toPlacement() }
                }
                .help(model.pickedIds.isEmpty ? "至少选择一个模块" : "")
            case 2:
                PrimaryButton("下一步") {
                    model.settings.persistNow()
                    go(3)
                }
            case 3:
                GhostButton("打开快捷键设置", icon: "keyboard") { model.finish(openHotkeys: true) }
                PrimaryButton("开始使用") { model.finish(openHotkeys: false) }
            default:
                EmptyView()
            }
        }
        .padding(EdgeInsets(top: 12, leading: 22, bottom: 16, trailing: 22))
        .overlay(alignment: .top) { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) }
    }

    private func go(_ s: Int) { PBoxMotion.animate(PBoxMotion.spring(0.28)) { model.step = s } }

    // MARK: ① 欢迎

    @State private var heroIn = false

    private var welcome: some View {
        VStack(spacing: 0) {
            BrandMark(size: 84, radius: 22, font: 42)
                .shadow(color: PBoxTheme.accent.opacity(0.34), radius: 22, y: 18)
                .scaleEffect(heroIn ? 1 : 0.7).offset(y: heroIn ? 0 : 10).opacity(heroIn ? 1 : 0)
            Text("欢迎使用宝盒").font(.system(size: 24, weight: .heavy)).tracking(0.3).padding(.top, 26)
            Text("一个可以自由组装的菜单栏工具箱——\n按需安装模块,像搭积木一样组织你的面板。")
                .font(.system(size: 13)).foregroundStyle(PBoxTheme.text2).multilineTextAlignment(.center).lineSpacing(9).padding(.top, 12)
            Button { go(1) } label: {
                Text("开始").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 34).frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PBoxTheme.accent))
                    .shadow(color: PBoxTheme.accent.opacity(0.3), radius: 12, y: 10)
            }
            .buttonStyle(.plain).padding(.top, 30)
        }
        .frame(maxWidth: .infinity)
        .padding(EdgeInsets(top: 34, leading: 24, bottom: 40, trailing: 24))
        .onAppear { PBoxMotion.animate(PBoxMotion.spring(0.6)) { heroIn = true } }
    }

    // MARK: ② 选模块

    private var pickModules: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("宝盒的功能全部来自模块,官方模块已经内置。勾选想启用的模块,点「下一步」完成授权;以后可以随时在设置里开关。")
                .font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).lineSpacing(4)
                .padding(EdgeInsets(top: 2, leading: 4, bottom: 14, trailing: 4))
            if !model.catalogError.isEmpty {
                Banner(text: model.catalogError, color: PBoxTheme.bad, action: ("重试", { Task { await model.load() } }))
            }
            if !model.installError.isEmpty { Banner(text: model.installError, color: PBoxTheme.bad) }
            if model.needsRestart {
                Banner(text: "截图模块需要「屏幕录制」权限,重启宝盒后生效。", color: PBoxTheme.warn, action: ("重启宝盒", relaunch))
            }
            if model.catalog.isEmpty && model.catalogError.isEmpty {
                Text("模块加载中…").font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).padding(4)
            }
            ForEach(model.groups, id: \.cat) { g in
                Text(g.cat).font(.system(size: 10.5, weight: .bold)).foregroundStyle(PBoxTheme.text3)
                    .padding(EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
                    ForEach(g.items) { m in moduleTile(m) }
                }
            }
            Text("以后可以随时打开「模块市场」安装更多模块。").font(.system(size: 11)).foregroundStyle(PBoxTheme.text3)
                .padding(EdgeInsets(top: 13, leading: 4, bottom: 0, trailing: 4))
        }
    }

    private func moduleTile(_ m: CatalogItem) -> some View {
        let on = model.picked[m.id] == true
        let tint = PBoxTheme.color(hex: m.tint)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PBoxIcon(m.symbol ?? ModuleMeta.lookup(m.id).symbol, size: 18).foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(0.16)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(m.name).font(.system(size: 12.5, weight: .bold))
                    }
                    Text(m.hint).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3).lineLimit(1)
                }
                .padding(.trailing, 22)
            }
            if !m.permissions.isEmpty {
                FlowChips(kinds: m.permissions, perms: model.perms) { model.requestChip($0) }
            }
        }
        .padding(EdgeInsets(top: 11, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(on ? PBoxTheme.accent.opacity(0.06) : PBoxTheme.cardBG))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(on ? PBoxTheme.accent.opacity(0.55) : PBoxTheme.cardBorder, lineWidth: 1))
        .overlay(alignment: .bottomTrailing) {
            PBoxIcon("check", size: 12, stroke: 2.4).foregroundStyle(on ? Color.white : .clear)
                .frame(width: 18, height: 18).background(Circle().fill(on ? PBoxTheme.accent : PBoxTheme.chip))
                .scaleEffect(on ? 1.06 : 1)
                .padding(10)
        }
        .overlay(alignment: .bottom) {
            if let p = model.progress[m.id] { InstallBar(phase: p) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { PBoxMotion.animate(PBoxMotion.spring(0.2)) { model.toggle(m) } }
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(on ? "已选" : "未选")
    }

    // MARK: ③ 组装

    private var compose: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("组装你的面板").font(.system(size: 17, weight: .heavy)).tracking(0.2).padding(.horizontal, 4)
            Text("这就是你的面板:点 + 添加卡片或顶栏小图标,拖动卡片排序,改动实时生效。")
                .font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).padding(EdgeInsets(top: 2, leading: 4, bottom: 14, trailing: 4))
            PlacementPicker(mode: .compose, pool: model.pickedIds, settings: model.settings, registry: model.registry, confirmLabel: nil)
        }
    }

    // MARK: ④ 完成

    private var done: some View {
        let options = trayOptions()
        return VStack(alignment: .leading, spacing: 0) {
            Text("一切就绪").font(.system(size: 24, weight: .heavy)).tracking(0.3)
            Text("宝盒已经常驻在菜单栏,随点随用。").font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).padding(.top, 7).padding(.bottom, 10)
            VStack(alignment: .leading, spacing: 5) {
                Text("菜单栏显示什么").font(.system(size: 14, weight: .bold))
                Text("选一个作为菜单栏图标;装了新模块随时能在设置里更换。按住 ⌘ 拖动可挪位置。")
                    .font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).lineSpacing(3)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(options, id: \.mode) { o in
                        TrayOptionButton(label: o.label, mode: o.mode, modules: modules, on: model.settings.settings.trayMode == o.mode) {
                            model.settings.update { $0.trayMode = o.mode }
                        }
                    }
                }
                .padding(.top, 7)
            }
            .padding(.top, 4).padding(.bottom, 14)
            .overlay(alignment: .bottom) { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) }
            HStack(alignment: .top, spacing: 12) {
                PBoxIcon("bolt", size: 18).foregroundStyle(.white).frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(red: 94 / 255, green: 92 / 255, blue: 230 / 255)))
                VStack(alignment: .leading, spacing: 5) {
                    Text("快捷键让一切更快").font(.system(size: 14, weight: .bold))
                    Text("面板、截图、剪贴板都能用快捷键呼出;默认值能用,换成自己顺手的更好。")
                        .font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).lineSpacing(3)
                }
            }
            .padding(.vertical, 14)
        }
        .padding(EdgeInsets(top: 6, leading: 8, bottom: 0, trailing: 8))
        .onAppear { model.ensureTrayDefault(options.map(\.mode)) }
    }
}

// MARK: - 小部件

/// 品牌方块(向导用 0.4.x 的蓝绿渐变)
struct BrandMark: View {
    let size: CGFloat
    let radius: CGFloat
    let font: CGFloat
    var body: some View {
        Text("宝").font(.system(size: font, weight: .heavy)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(
                LinearGradient(colors: [Color(red: 0, green: 122 / 255, blue: 1), Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255)], startPoint: .topLeading, endPoint: .bottomTrailing)))
            .shadow(color: PBoxTheme.accent.opacity(0.26), radius: 9, y: 8)
    }
}

struct PrimaryButton: View {
    let title: String
    var disabled = false
    let action: () -> Void
    init(_ title: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.disabled = disabled
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 18).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.accent))
        }
        .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1)
        .keyboardShortcut(.defaultAction)
    }
}

struct GhostButton: View {
    let title: String
    var icon: String?
    let action: () -> Void
    @State private var hover = false
    init(_ title: String, icon: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { PBoxIcon(icon, size: 14) }
                Text(title)
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(hover ? Color.primary : PBoxTheme.text2)
            .padding(.horizontal, 14).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? PBoxTheme.hover : PBoxTheme.chip))
        }
        .buttonStyle(.plain).onHover { hover = $0 }
    }
}

private struct Banner: View {
    let text: String
    let color: Color
    var action: (String, () -> Void)?
    var body: some View {
        HStack {
            Text(text).font(.system(size: 12)).foregroundStyle(color)
            Spacer(minLength: 8)
            if let action {
                Button(action: action.1) {
                    Text(action.0).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PBoxTheme.accent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.12)))
        .padding(EdgeInsets(top: 0, leading: 4, bottom: 12, trailing: 4))
    }
}

/// 权限 chip:圆点 + 名称 + 状态;待授权可点
private struct FlowChips: View {
    let kinds: [String]
    let perms: PermissionService
    let request: (String) -> Void
    var body: some View {
        HStack(spacing: 5) {
            ForEach(kinds, id: \.self) { k in
                let st = perms.state(k)
                let clickable = st == "denied" && PermissionService.requestable.contains(k)
                Button { request(k) } label: {
                    HStack(spacing: 4) {
                        Circle().fill(st == "granted" ? PBoxTheme.good : st == "auto" ? PBoxTheme.accent : PBoxTheme.text3).frame(width: 6, height: 6)
                        Text(PermissionService.names[k] ?? k).font(.system(size: 10, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
                        Text(st == "granted" ? "已授权" : st == "denied" ? "待授权" : "自动请求").font(.system(size: 9.5))
                            .foregroundStyle(st == "granted" ? PBoxTheme.good : st == "auto" ? PBoxTheme.accent.opacity(0.8) : PBoxTheme.text3)
                    }
                    .padding(EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 8))
                    .background(Capsule().fill(PBoxTheme.chip))
                }
                .buttonStyle(.plain)
                .disabled(!clickable)
                .help(clickable ? "点击授权「\(PermissionService.names[k] ?? k)」" : "")
            }
        }
    }
}

/// 卡片底边 3pt 安装进度条:排队/安装中呼吸,完成变绿
private struct InstallBar: View {
    let phase: String
    @State private var pulse = false
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.09))
                Rectangle().fill(phase == "done" ? PBoxTheme.good : PBoxTheme.accent)
                    .frame(width: geo.size.width * (phase == "done" ? 1 : phase == "pending" ? 0.08 : 0.6))
                    .opacity(phase == "done" ? 1 : (pulse ? 1 : 0.45))
            }
        }
        .frame(height: 3)
        .pboxAnimation(PBoxMotion.spring(0.4), value: phase)
        .onAppear {
            guard !PBoxMotion.reduced else { return }
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}

/// 托盘样式选项:名称 + 菜单栏预览(模块已推送的托盘图像/文字;否则皇冠)
struct TrayOptionButton: View {
    let label: String
    let mode: String
    let modules: ModuleHost
    let on: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack {
                Text(label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 6)
                preview
                    .frame(height: 22).padding(.horizontal, 8)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.78)))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 11).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(on ? PBoxTheme.accent.opacity(0.1) : hover ? PBoxTheme.hover : PBoxTheme.cardBG))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(on ? PBoxTheme.accent.opacity(0.6) : PBoxTheme.cardBorder, lineWidth: on ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
    }

    @ViewBuilder
    private var preview: some View {
        switch modules.trayFeed[mode] {
        case .image(let img, _)?: Image(nsImage: img).renderingMode(.template).resizable().scaledToFit().frame(height: 16)
        case .text(let t)?: Text(t).font(.system(size: 11, weight: .medium).monospacedDigit())
        case nil: PBoxIcon("crown", size: 14, filled: true)
        }
    }
}
