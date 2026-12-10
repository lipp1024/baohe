import AppKit
import BaoheCore
import Observation
import PBoxKit
import PBoxProto
import SwiftUI
import UniformTypeIdentifiers

/// 模块市场的数据:服务端目录 × 本地已装 → 可安装 / 可更新。
@MainActor
@Observable
final class MarketModel {
    private(set) var catalog: [CatalogItem] = []
    private(set) var loading = false
    private(set) var error: String?
    /// 需要重启才生效的更新(UI 有变化)
    private(set) var pendingRestart: Set<String> = []
    var message: String?

    @ObservationIgnored let catalogSource: ModuleCatalog
    @ObservationIgnored let installer: ModuleInstaller
    @ObservationIgnored let registry: ModuleRegistry
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored var lastFetch = Date.distantPast
    /// 新装(不是更新)一个模块后:弹单模块布局器让用户选位置
    @ObservationIgnored var onInstalledNew: (String) -> Void = { _ in }

    init(catalog: ModuleCatalog, installer: ModuleInstaller, registry: ModuleRegistry, settings: SettingsStore) {
        self.catalogSource = catalog
        self.installer = installer
        self.registry = registry
        self.settings = settings
    }

    func refresh(force: Bool = false) async {
        guard force || Date().timeIntervalSince(lastFetch) > 60 else { return }
        loading = true
        defer { loading = false }
        do {
            catalog = try await catalogSource.modules()
            error = nil
            lastFetch = Date()
            settings.update { $0.moduleUpdateLastCheckAt = Int64(Date().timeIntervalSince1970) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func installedVersion(_ id: String) -> String? {
        guard let m = registry.module(id) else { return nil }
        if case .installed(let v) = m.source { return v }
        return m.manifest.version
    }

    func hasUpdate(_ item: CatalogItem) -> Bool {
        guard let m = registry.module(item.id), let v = installedVersion(item.id) else { return false }
        if case .dev = m.source { return false }
        return SemVer(item.version) > SemVer(v)
    }

    var updates: [CatalogItem] { catalog.filter(hasUpdate) }

    func install(_ item: CatalogItem) async {
        do {
            let outcome = try await installer.installFromCatalog(item)
            switch outcome {
            case .pendingRestart:
                pendingRestart.insert(item.id)
                message = "「\(item.name)」已下载,界面更新将在重启宝盒后生效"
            case .installed:
                message = "已安装「\(item.name)」"
                onInstalledNew(item.id)
            case .updatedNow: message = "「\(item.name)」已更新"
            case .alreadyInstalled: message = "「\(item.name)」已是最新"
            }
        } catch {
            message = "安装「\(item.name)」失败:\(error.localizedDescription)"
        }
    }

    func updateAll() async {
        for item in updates { await install(item) }
    }

    func installLocalFile() async {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "pboxmod") ?? .zip]
        panel.allowsMultipleSelection = false
        panel.prompt = "安装"
        NSApp.activate()
        let resp = await withCheckedContinuation { (c: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            panel.begin { c.resume(returning: $0) }
        }
        guard resp == .OK, let url = panel.url else { return }
        do {
            let outcome = try await installer.install(file: url)
            message = outcome == .pendingRestart ? "已安装,重启宝盒后生效" : "已从本地安装"
        } catch {
            message = "安装失败:\(error.localizedDescription)"
        }
    }

    /// 重启宝盒(让 pending 的界面更新生效)
    func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? p.run()
        NSApp.terminate(nil)
    }
}

/// 模块市场(0.4.x ModuleMarket.svelte):搜索 / 可更新条 / 紧凑卡片网格 → 点卡片进详情页(介绍、权限、更新说明、管理)。
struct MarketPane: View {
    let market: MarketModel
    let modules: ModuleHost
    let settings: SettingsStore
    @State private var query = ""
    @State private var detailId: String?
    @State private var devAsk = false
    @State private var updatingAll = false
    @State private var uninstallArmed: String?
    @State private var perms = PermissionService()

    private var shown: [CatalogItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return market.catalog }
        return market.catalog.filter { "\($0.name) \($0.hint) \($0.id) \($0.description)".lowercased().contains(q) }
    }

    private var grouped: [(String, [CatalogItem])] {
        let order = ["系统显示", "办公效率", "开发常用"]
        let groups = Dictionary(grouping: shown) { $0.category.isEmpty ? "其他" : $0.category }
        return groups.sorted { (order.firstIndex(of: $0.key) ?? 99, $0.key) < (order.firstIndex(of: $1.key) ?? 99, $1.key) }
            .map { ($0.key, $0.value.sorted { $0.name < $1.name }) }
    }

    var body: some View {
        Group {
            if let id = detailId, let item = market.catalog.first(where: { $0.id == id }) {
                detail(item).transition(.opacity.combined(with: .offset(x: 12)))
            } else {
                list.transition(.opacity)
            }
        }
        .task {
            await market.refresh()
            await perms.refresh()
        }
        .sheet(isPresented: $devAsk) { devSheet }
    }

    // MARK: 列表

    @ViewBuilder
    private var list: some View {
        PaneNote(market.catalogSource.isConfigured ? "官方模块已内置(在「模块状态」里开关);这里是 GitHub 模块目录里的更新与社区模块。装完即用,卸载不删数据。" : "官方模块已内置(在「模块状态」里开关)。此版本未配置在线模块目录,可用「载入本地模块…」安装 .pboxmod 包。")
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                PBoxIcon("search", size: 13).foregroundStyle(PBoxTheme.text3)
                TextField("搜索", text: $query).textFieldStyle(.plain).font(.system(size: 12.5))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        PBoxIcon("x", size: 10).foregroundStyle(PBoxTheme.text3).frame(width: 16, height: 16).background(Circle().fill(PBoxTheme.chip))
                    }
                    .buttonStyle(.plain).help("清空")
                }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.chip))
            GhostButton(market.loading ? "刷新中…" : "刷新", icon: "rotate") { Task { await market.refresh(force: true) } }
            GhostButton("载入本地模块…") {
                if settings.settings.developerMode { Task { await market.installLocalFile() } } else { devAsk = true }
            }
            .help("开发者功能:安装本地 .pboxmod 包")
        }
        if let msg = market.message { messageBar(msg) }
        if !market.updates.isEmpty {
            HStack {
                HStack(spacing: 6) {
                    Circle().fill(PBoxTheme.accent).frame(width: 7, height: 7)
                    Text("\(market.updates.count) 个模块可更新").font(.system(size: 12.5, weight: .semibold))
                }
                Spacer()
                Button {
                    updatingAll = true
                    Task {
                        await market.updateAll()
                        updatingAll = false
                    }
                } label: {
                    Text(updatingAll ? "更新中…" : "全部更新").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 12).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PBoxTheme.accent))
                }
                .buttonStyle(.plain).disabled(updatingAll)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PBoxTheme.accent.opacity(0.08)))
        }
        if market.catalog.isEmpty {
            Text(market.loading ? "加载中…" : market.error ?? "目录里暂无模块").font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text3)
                .frame(maxWidth: .infinity).padding(.vertical, 30)
        } else if shown.isEmpty {
            Text("没有匹配「\(query.trimmingCharacters(in: .whitespaces))」的模块").font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text3)
                .frame(maxWidth: .infinity).padding(.vertical, 30)
        }
        ForEach(grouped, id: \.0) { category, items in
            Text(category).font(.system(size: 10.5, weight: .bold)).foregroundStyle(PBoxTheme.text3).padding(.horizontal, 2).padding(.top, 4)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(items) { item in card(item) }
            }
        }
        if let err = market.error, !market.catalog.isEmpty {
            Text(err).font(.system(size: 11.5)).foregroundStyle(PBoxTheme.bad)
        }
        SettingsCard {
            SettingsRow(title: "开发者模式", subtitle: "允许载入未经官方签名的本地模块(与宝盒同等权限,只装你信任的包)") {
                Toggle("", isOn: Binding(get: { settings.settings.developerMode }, set: { v in settings.update { $0.developerMode = v } }))
                    .toggleStyle(.switch).labelsHidden()
            }
        }
        .padding(.top, 6)
    }

    private func card(_ item: CatalogItem) -> some View {
        let installed = market.installedVersion(item.id)
        let tint = PBoxTheme.color(hex: item.tint)
        return Button {
            uninstallArmed = nil
            PBoxMotion.animate(PBoxMotion.page) { detailId = item.id }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    PBoxIcon(item.symbol ?? ModuleMeta.lookup(item.id).symbol, size: 19).foregroundStyle(tint)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(0.16)))
                    Spacer()
                    pill(item, installed: installed)
                }
                .padding(.bottom, 4)
                Text(item.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                Text(item.hint).font(.system(size: 11)).foregroundStyle(PBoxTheme.text3).lineLimit(2).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                HStack(spacing: 6) {
                    Text("v\(installed ?? item.version)")
                }
                .font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PBoxTheme.cardBG))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(LiftButtonStyle())
    }

    @ViewBuilder
    private func pill(_ item: CatalogItem, installed: String?) -> some View {
        if market.installer.busy[item.id] != nil {
            ProgressView().controlSize(.mini)
        } else if market.pendingRestart.contains(item.id) {
            PillLabel(text: "待重启", fg: PBoxTheme.text2, bg: PBoxTheme.chip)
        } else if market.hasUpdate(item) {
            Button { Task { await market.install(item) } } label: { PillLabel(text: "更新", fg: .white, bg: PBoxTheme.accent) }
                .buttonStyle(.plain).help("更新到 v\(item.version)")
        } else if installed != nil {
            PillLabel(text: "已装", fg: PBoxTheme.good, bg: PBoxTheme.good.opacity(0.13))
        } else {
            Button { Task { await market.install(item) } } label: { PillLabel(text: "安装", fg: PBoxTheme.accent, bg: PBoxTheme.accent.opacity(0.13)) }
                .buttonStyle(.plain)
        }
    }

    private func messageBar(_ msg: String) -> some View {
        HStack {
            Text(msg).font(.system(size: 12))
            Spacer()
            if !market.pendingRestart.isEmpty { MiniButton(title: "立即重启宝盒", primary: true) { market.relaunch() } }
            Button { market.message = nil } label: { PBoxIcon("x", size: 12).foregroundStyle(PBoxTheme.text3) }.buttonStyle(.plain)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PBoxTheme.accent.opacity(0.1)))
    }

    // MARK: 详情页

    @ViewBuilder
    private func detail(_ item: CatalogItem) -> some View {
        let installed = modules.registry.module(item.id)
        let st = modules.status(item.id)
        let tint = PBoxTheme.color(hex: item.tint)
        Button {
            PBoxMotion.animate(PBoxMotion.page) { detailId = nil }
        } label: {
            HStack(spacing: 3) {
                PBoxIcon("chevron", size: 14).rotationEffect(.degrees(180))
                Text("模块市场")
            }
            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(PBoxTheme.accent)
        }
        .buttonStyle(.plain)
        HStack(alignment: .top, spacing: 14) {
            PBoxIcon(item.symbol ?? ModuleMeta.lookup(item.id).symbol, size: 30).foregroundStyle(tint)
                .frame(width: 54, height: 54)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(tint.opacity(0.16)))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.system(size: 18, weight: .bold))
                Text(item.hint).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
                HStack(spacing: 5) {
                    Chip("v\(market.installedVersion(item.id) ?? item.version)")
                    if item.size > 0 { Chip(PBoxFormat.bytes(Double(item.size))) }
                    if !item.category.isEmpty { Chip(item.category) }
                    if installed != nil {
                        HStack(spacing: 4) {
                            Circle().fill(st.state == .running ? PBoxTheme.good : st.state == .crashed ? PBoxTheme.bad : PBoxTheme.text3).frame(width: 6, height: 6)
                            Text(st.state == .running ? "运行中" : st.state == .crashed ? "已崩溃" : st.state == .starting ? "启动中" : "未运行")
                        }
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(Capsule().fill(PBoxTheme.chip))
                    }
                }
                .padding(.top, 2)
            }
            Spacer()
            detailAction(item)
        }
        .padding(.vertical, 6)
        detailSection("介绍")
        Text(item.details?.isEmpty == false ? item.details! : (item.description.isEmpty ? item.hint : item.description))
            .font(.system(size: 12.5)).foregroundStyle(PBoxTheme.text2).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        if !item.permissions.isEmpty {
            detailSection("所需权限")
            HStack(spacing: 6) {
                ForEach(item.permissions, id: \.self) { k in
                    let s = perms.state(k)
                    let clickable = s == "denied" && PermissionService.requestable.contains(k)
                    Button { Task { await perms.request(k) } } label: {
                        HStack(spacing: 4) {
                            Circle().fill(s == "granted" ? PBoxTheme.good : s == "auto" ? PBoxTheme.accent : PBoxTheme.text3).frame(width: 6, height: 6)
                            Text(PermissionService.names[k] ?? k).font(.system(size: 11, weight: .semibold))
                            Text(s == "granted" ? "已授权" : s == "denied" ? "待授权" : "自动请求").font(.system(size: 10)).foregroundStyle(PBoxTheme.text3)
                        }
                        .foregroundStyle(PBoxTheme.text2)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(Capsule().fill(PBoxTheme.chip))
                    }
                    .buttonStyle(.plain).disabled(!clickable)
                    .help(clickable ? "点击授权「\(PermissionService.names[k] ?? k)」" : "")
                }
            }
        }
        detailSection("更新说明")
        VStack(alignment: .leading, spacing: 4) {
            Text("v\(item.version)").font(.system(size: 12.5, weight: .bold))
            Text(item.notes?.isEmpty == false ? item.notes! : "暂无版本记录").font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
        if installed != nil, case .installed? = installed?.source {
            detailSection("管理")
            HStack(spacing: 8) {
                Spacer()
                if uninstallArmed == item.id {
                    MiniButton(title: "卸载,保留数据") { uninstall(item.id, purge: false) }
                    MiniButton(title: "卸载并删除数据", danger: true) { uninstall(item.id, purge: true) }
                    MiniButton(title: "取消") { uninstallArmed = nil }
                } else {
                    MiniButton(title: "卸载…", danger: true) { PBoxMotion.animate(PBoxMotion.quick) { uninstallArmed = item.id } }
                }
            }
            if uninstallArmed == item.id {
                Text("保留数据 = 重装后原样恢复;删除数据不可撤销。").font(.system(size: 11)).foregroundStyle(PBoxTheme.text3)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private func detailAction(_ item: CatalogItem) -> some View {
        if let busy = market.installer.busy[item.id] {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(busy).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2) }
        } else if market.hasUpdate(item) {
            PrimaryButton("更新到 v\(item.version)") { Task { await market.install(item) } }
        } else if market.installedVersion(item.id) != nil {
            HStack(spacing: 4) { PBoxIcon("check", size: 13); Text("已安装") }.font(.system(size: 12.5, weight: .semibold)).foregroundStyle(PBoxTheme.good)
        } else {
            PrimaryButton("安装") { Task { await market.install(item) } }
        }
    }

    private func detailSection(_ t: String) -> some View {
        Text(t).font(.system(size: 11, weight: .bold)).foregroundStyle(PBoxTheme.text3).padding(.top, 8)
    }

    private func uninstall(_ id: String, purge: Bool) {
        uninstallArmed = nil
        Task { await market.installer.uninstall(id, purgeData: purge) }
    }

    // MARK: 开发者模式确认

    private var devSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                PBoxIcon("chip", size: 16).foregroundStyle(.white).frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(red: 94 / 255, green: 92 / 255, blue: 230 / 255)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("开启开发者模式?").font(.system(size: 14, weight: .bold))
                    Text("载入未签名的本地开发包需要开发者模式").font(.system(size: 11.5)).foregroundStyle(PBoxTheme.text3)
                }
            }
            Text("仅放行未经官方签名的本机开发包;模块市场的官方签名模块不受影响。开关在「模块市场」页底部,随时可关。")
                .font(.system(size: 12)).foregroundStyle(PBoxTheme.text2).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                GhostButton("取消") { devAsk = false }
                PrimaryButton("开启并继续") {
                    settings.update { $0.developerMode = true }
                    devAsk = false
                    Task { await market.installLocalFile() }
                }
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

private struct PillLabel: View {
    let text: String
    let fg: Color
    let bg: Color
    var body: some View {
        Text(text).font(.system(size: 11, weight: .bold)).foregroundStyle(fg)
            .padding(.horizontal, 10).padding(.vertical, 3).background(Capsule().fill(bg))
    }
}

/// 卡片悬停上浮 1pt、按下微缩
private struct LiftButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LiftBody(configuration: configuration)
    }

    private struct LiftBody: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .offset(y: hover && !configuration.isPressed ? -1 : 0)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .shadow(color: .black.opacity(hover ? 0.08 : 0), radius: 6, y: 3)
                .onHover { hover = $0 }
                .pboxAnimation(PBoxMotion.spring(0.18), value: hover)
                .pboxAnimation(PBoxMotion.spring(0.15), value: configuration.isPressed)
        }
    }
}
