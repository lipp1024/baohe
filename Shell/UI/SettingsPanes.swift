import AppKit
import BaoheCore
import Darwin
import PBoxKit
import PBoxProto
import SwiftUI

// 设置页(0.4.x Settings.svelte 的原生版):外观 / 模块状态 / AI 模型 / 关于与更新。
// 视觉数值照抄 0.4.x:卡片 padding 4×14、行 11pt、标题 20/700、说明 12pt text2。

/// 0.4.x `.card`:半透明白 + 0.5pt 描边,行之间 0.5pt 分隔线(由行自己画)
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).fill(PBoxTheme.cardBG))
            .overlay(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
    }
}

/// 卡片里的一行:左标题(+小字说明),右控件;`top` 画上分隔线
struct SettingsRow<Control: View>: View {
    let title: String
    var subtitle: String?
    var top = false
    @ViewBuilder var control: Control
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(PBoxTheme.text3).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.vertical, 11)
        .overlay(alignment: .top) { if top { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) } }
    }
}

/// 小节标题(0.4.x `.seclabel`)
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(PBoxTheme.text3)
            .padding(.horizontal, 2).padding(.top, 10)
    }
}

/// 说明文字(0.4.x `.note`)
struct PaneNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2).lineSpacing(4).padding(.horizontal, 2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 分段选择(0.4.x `.seg`,最大 320 宽,选中项实底 + 阴影)
struct PBoxSegmented: View {
    let options: [(value: String, label: String)]
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { o in
                let on = selection == o.value
                Button {
                    PBoxMotion.animate(PBoxMotion.spring(0.2)) { selection = o.value }
                } label: {
                    Text(o.label).font(.system(size: 12, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : PBoxTheme.text2)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PBoxTheme.chip))
        .frame(maxWidth: 320)
    }
}

/// 小文字按钮(0.4.x `.mini`)
struct MiniButton: View {
    let title: String
    var primary = false
    var danger = false
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(primary ? Color.white : danger ? PBoxTheme.bad : PBoxTheme.accent)
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(
                    primary ? PBoxTheme.accent : hover ? (danger ? PBoxTheme.bad.opacity(0.12) : PBoxTheme.accent.opacity(0.12)) : PBoxTheme.chip))
        }
        .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.5 : 1)
        .onHover { hover = $0 }
    }
}

// MARK: - 外观

struct AppearancePane: View {
    let settings: SettingsStore
    let loginItem: LoginItemService
    let modules: ModuleHost
    var trayOptions: [(mode: String, label: String)]

    var body: some View {
        PBoxSegmented(options: [("system", "跟随系统"), ("light", "浅色"), ("dark", "深色")], selection: binding(\.appearance))
        SettingsCard {
            SettingsRow(title: "开机自动启动") {
                Toggle("", isOn: Binding(
                    get: { settings.settings.launchAtLogin },
                    set: { on in
                        settings.update { $0.launchAtLogin = on }
                        loginItem.apply(on)
                    })
                ).toggleStyle(.switch).labelsHidden()
            }
            if let err = loginItem.lastError {
                Text(err).font(.system(size: 11)).foregroundStyle(PBoxTheme.bad).padding(.bottom, 8)
            }
        }
        SectionLabel("面板布局")
        PlacementPicker(mode: .compose, pool: modules.registry.ids, settings: settings, registry: modules.registry, showHotkeys: false, confirmLabel: nil)
            .padding(.vertical, 6)
        SectionLabel("状态栏图标")
        SettingsCard {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("菜单栏显示").font(.system(size: 13))
                    Text("状态栏图标展示的内容;模块不可用时自动显示宝盒图标").font(.system(size: 11)).foregroundStyle(PBoxTheme.text3)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(trayOptions, id: \.mode) { o in
                        TrayOptionButton(label: o.label, mode: o.mode, modules: modules, on: settings.settings.trayMode == o.mode) {
                            settings.update { $0.trayMode = o.mode }
                        }
                    }
                }
            }
            .padding(.vertical, 11)
        }
    }

    private func binding(_ kp: WritableKeyPath<BaoheCore.Settings, String>) -> Binding<String> {
        Binding(get: { settings.settings[keyPath: kp] }, set: { v in settings.update { $0[keyPath: kp] = v } })
    }
}

// MARK: - 模块状态

/// 模块进程 CPU / 内存采样(proc_pid_rusage;3s 一次,只在模块状态页可见时跑)
@MainActor
@Observable
final class ProcessUsageSampler {
    struct Usage: Equatable {
        var cpu: Double
        var mem: UInt64
    }

    private(set) var usage: [Int32: Usage] = [:]
    @ObservationIgnored private var last: [Int32: (cpuNs: UInt64, at: UInt64)] = [:]

    func sample(_ pids: [Int32]) {
        var next: [Int32: Usage] = [:]
        let now = DispatchTime.now().uptimeNanoseconds
        for pid in pids {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue }
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let cpuNs = (info.ri_user_time + info.ri_system_time) * UInt64(tb.numer) / UInt64(tb.denom)
            var cpu = 0.0
            if let prev = last[pid], now > prev.at {
                cpu = Double(cpuNs &- prev.cpuNs) / Double(now - prev.at) * 100
            }
            last[pid] = (cpuNs, now)
            next[pid] = Usage(cpu: max(0, cpu), mem: info.ri_phys_footprint)
        }
        usage = next
    }
}

struct ModuleStatusPane: View {
    let settings: SettingsStore
    let modules: ModuleHost
    var market: MarketModel?
    var installer: ModuleInstaller?
    var openMarket: () -> Void = {}
    @State private var sampler = ProcessUsageSampler()
    @State private var confirmUninstall: String?
    @State private var updatingId: String?

    var body: some View {
        PaneNote("开关 = 启用;摆放和排序在「外观 → 面板布局」。")
        let installed = modules.registry.modules.values.sorted { $0.manifest.name < $1.manifest.name }
        SettingsCard {
            if installed.isEmpty {
                Text("还没有安装模块").font(.system(size: 13)).foregroundStyle(PBoxTheme.text2).padding(.vertical, 11)
            }
            ForEach(Array(installed.enumerated()), id: \.element.id) { i, m in
                row(m, top: i > 0)
            }
        }
        .task {
            await market?.refresh()
            while !Task.isCancelled {
                sampler.sample(installed.compactMap { modules.status($0.id).pid })
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .confirmationDialog(
            "卸载「\(confirmUninstall.flatMap { modules.registry.module($0)?.manifest.name } ?? "")」?",
            isPresented: Binding(get: { confirmUninstall != nil }, set: { if !$0 { confirmUninstall = nil } }), titleVisibility: .visible
        ) {
            Button("卸载,保留数据") { uninstall(purge: false) }
            Button("卸载并删除数据", role: .destructive) { uninstall(purge: true) }
            Button("取消", role: .cancel) { confirmUninstall = nil }
        } message: {
            Text("保留数据时,重新安装后笔记、记录等都还在。")
        }
    }

    private func row(_ m: InstalledModule, top: Bool) -> some View {
        let disabled = settings.settings.isModuleDisabled(m.id)
        let st = modules.status(m.id)
        let update = market?.catalog.first { $0.id == m.id && market?.hasUpdate($0) == true }
        return HStack(spacing: 11) {
            PBoxIcon(m.manifest.symbol, size: 13, stroke: 1.8).foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(PBoxTheme.color(hex: m.manifest.tint)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.manifest.name).font(.system(size: 13))
                    Text("v\(m.manifest.version)").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
                    if case .dev = m.source { Text("dev").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.purple) }
                    if case .builtin = m.source { Text("内置").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(PBoxTheme.text3) }
                }
                HStack(spacing: 4) {
                    if !disabled {
                        Circle().fill(stateColor(st.state)).frame(width: 6, height: 6)
                    }
                    Text(statusText(m, st, disabled: disabled)).font(.system(size: 11).monospacedDigit()).foregroundStyle(PBoxTheme.text3).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if st.state == .crashed && !disabled {
                MiniButton(title: "重启") { Task { await modules.restart(m.id) } }
            }
            if updatingId == m.id || installer?.busy[m.id] != nil {
                Text("更新中…").font(.system(size: 10, weight: .bold)).foregroundStyle(PBoxTheme.accent)
            } else if let update {
                Button {
                    updatingId = m.id
                    Task {
                        await market?.install(update)
                        updatingId = nil
                    }
                } label: {
                    Text("更新到 v\(update.version)").font(.system(size: 10, weight: .bold)).foregroundStyle(PBoxTheme.accent)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(PBoxTheme.accent.opacity(0.13)))
                }
                .buttonStyle(.plain)
                .help("点击更新到 v\(update.version)(即时生效,无需重启)")
            }
            if installer != nil, case .installed = m.source {
                Menu {
                    Button("卸载…") { confirmUninstall = m.id }
                } label: {
                    PBoxIcon("grid", size: 14).foregroundStyle(PBoxTheme.text3)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            Toggle("", isOn: Binding(
                get: { !settings.settings.isModuleDisabled(m.id) },
                set: { on in
                    settings.update { s in
                        if let i = s.cards.firstIndex(where: { $0.id == m.id }) { s.cards[i].disabled = !on }
                    }
                })
            ).toggleStyle(.switch).labelsHidden().controlSize(.small)
            .help(disabled ? "启用模块" : "停用模块")
        }
        .padding(.vertical, 11)
        .opacity(disabled ? 0.6 : 1)
        .overlay(alignment: .top) { if top { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) } }
    }

    private func statusText(_ m: InstalledModule, _ st: ModuleHost.Status, disabled: Bool) -> String {
        if disabled { return m.manifest.hint.isEmpty ? "已停用" : m.manifest.hint }
        switch st.state {
        case .running:
            if let pid = st.pid, let u = sampler.usage[pid] {
                return String(format: "运行中 · CPU %.1f%% · %@", u.cpu, PBoxFormat.bytes(Double(u.mem)))
            }
            return m.manifest.process == nil ? (m.manifest.hint.isEmpty ? "运行中" : m.manifest.hint) : "运行中"
        case .starting: return "启动中"
        case .crashed: return st.message ?? "已崩溃"
        case .stopped: return m.manifest.process == nil ? (m.manifest.hint.isEmpty ? "就绪" : m.manifest.hint) : "未运行"
        }
    }

    private func stateColor(_ s: ModuleHost.RunState) -> Color {
        switch s {
        case .running: PBoxTheme.good
        case .starting: PBoxTheme.warn
        case .crashed: PBoxTheme.bad
        case .stopped: PBoxTheme.text3
        }
    }

    private func uninstall(purge: Bool) {
        guard let id = confirmUninstall, let installer else { return }
        confirmUninstall = nil
        Task { await installer.uninstall(id, purgeData: purge) }
    }
}

// MARK: - AI 模型

struct AIModelsPane: View {
    let settings: SettingsStore
    @State private var selId = ""
    @State private var loading = false
    @State private var error = ""

    private var providers: [AIProvider] { settings.settings.aiProviders }
    private var sel: AIProvider? { providers.first { $0.id == selId } ?? providers.first }

    var body: some View {
        PaneNote("配置 AI 服务,供模块调用(需模块声明 ai.config 权限)。")
        HStack(spacing: 6) {
            ForEach(providers, id: \.id) { p in
                let on = sel?.id == p.id
                Button { selId = p.id } label: {
                    HStack(spacing: 5) {
                        if settings.settings.aiDefaultProvider == p.id && providers.count > 1 { Text("★").font(.system(size: 10)) }
                        Text(p.name.isEmpty ? "未命名" : p.name)
                    }
                    .font(.system(size: 12, weight: on ? .bold : .semibold))
                    .foregroundStyle(on ? Color.white : PBoxTheme.text2)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(on ? PBoxTheme.accent : PBoxTheme.chip))
                }
                .buttonStyle(.plain)
            }
            Button(action: add) {
                Text("＋ 添加").font(.system(size: 12, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().strokeBorder(PBoxTheme.separator, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            }
            .buttonStyle(.plain).help("添加 Provider")
        }
        if let p = sel {
            SettingsCard {
                SettingsRow(title: "名称") { field(p.id, \.name, placeholder: "OpenAI / Anthropic / 中转站…", width: 200) }
                SettingsRow(title: "Base URL", top: true) { field(p.id, \.baseUrl, placeholder: "https://api.openai.com", width: 260) }
                SettingsRow(title: "API Key", top: true) { field(p.id, \.apiKey, placeholder: "sk-…", width: 260, secure: true) }
                SettingsRow(title: "默认模型", subtitle: p.models.isEmpty ? "先获取列表,或直接手填" : "\(p.models.count) 个可选", top: true) {
                    HStack(spacing: 6) {
                        MiniButton(title: loading ? "获取中…" : "获取列表", disabled: loading) { Task { await loadModels(p) } }
                        if p.models.isEmpty {
                            field(p.id, \.defaultModel, placeholder: "模型 id", width: 170)
                        } else {
                            Picker("", selection: binding(p.id, \.defaultModel)) {
                                if !p.models.contains(p.defaultModel) { Text(p.defaultModel.isEmpty ? "选择模型" : p.defaultModel).tag(p.defaultModel) }
                                ForEach(p.models, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden().frame(width: 190)
                        }
                    }
                }
                if !error.isEmpty {
                    Text(error).font(.system(size: 11.5)).foregroundStyle(PBoxTheme.bad).padding(.bottom, 9)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                if providers.count > 1 && settings.settings.aiDefaultProvider != p.id {
                    MiniButton(title: "设为默认") { settings.update { $0.aiDefaultProvider = p.id } }
                }
                MiniButton(title: "删除此 Provider", danger: true) { remove(p.id) }
            }
        } else {
            SettingsCard {
                SettingsRow(title: "还没有 Provider", subtitle: "点上方「＋ 添加」开始") { EmptyView() }
            }
        }
    }

    private func binding(_ id: String, _ kp: WritableKeyPath<AIProvider, String>) -> Binding<String> {
        Binding(
            get: { settings.settings.aiProviders.first { $0.id == id }?[keyPath: kp] ?? "" },
            set: { v in
                settings.update { s in
                    if let i = s.aiProviders.firstIndex(where: { $0.id == id }) { s.aiProviders[i][keyPath: kp] = v }
                }
            })
    }

    @ViewBuilder
    private func field(_ id: String, _ kp: WritableKeyPath<AIProvider, String>, placeholder: String, width: CGFloat, secure: Bool = false) -> some View {
        Group {
            if secure {
                SecureField(placeholder, text: binding(id, kp))
            } else {
                TextField(placeholder, text: binding(id, kp))
            }
        }
        .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: width)
        .autocorrectionDisabled()
    }

    private func add() {
        let id = UUID().uuidString.lowercased()
        settings.update { s in
            s.aiProviders.append(AIProvider(id: id))
            if s.aiDefaultProvider.isEmpty { s.aiDefaultProvider = id }
        }
        selId = id
    }

    private func remove(_ id: String) {
        settings.update { s in
            s.aiProviders.removeAll { $0.id == id }
            if s.aiDefaultProvider == id { s.aiDefaultProvider = s.aiProviders.first?.id ?? "" }
        }
        selId = settings.settings.aiProviders.first?.id ?? ""
    }

    /// 与 0.4.x `ai_list_models` 相同:GET {base}/v1/models,OpenAI 与 Anthropic 两套鉴权头一起带
    private func loadModels(_ p: AIProvider) async {
        loading = true
        error = ""
        defer { loading = false }
        let base = p.baseUrl.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, let url = URL(string: base.hasSuffix("/v1") ? "\(base)/models" : "\(base)/v1/models") else {
            error = "请先填写 Base URL"
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(p.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(p.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                error = "服务返回 \(code)(检查 Base URL / API Key)"
                return
            }
            struct R: Decodable {
                struct M: Decodable { var id: String }
                var data: [M]
            }
            let models = Array(Set(((try? JSONDecoder().decode(R.self, from: data))?.data ?? []).map(\.id))).sorted()
            guard !models.isEmpty else {
                error = "未取到模型列表(接口不兼容?)"
                return
            }
            settings.update { s in
                if let i = s.aiProviders.firstIndex(where: { $0.id == p.id }) {
                    s.aiProviders[i].models = models
                    if s.aiProviders[i].defaultModel.isEmpty { s.aiProviders[i].defaultModel = models[0] }
                }
            }
        } catch {
            self.error = "请求失败:\(error.localizedDescription)"
        }
    }
}

// MARK: - 自动更新(GitHub Release)

struct UpdateSection: View {
    let updates: UpdateService
    @State private var checking = false
    @State private var checkedNone = false

    var body: some View {
        SectionLabel("自动更新")
        SettingsCard {
            SettingsRow(title: "自动更新", subtitle: updateStatus) {
                HStack(spacing: 6) {
                    Text("当前 \(UpdateSection.appVersion)").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(PBoxTheme.text3)
                        .padding(.horizontal, 9).frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PBoxTheme.chip))
                    MiniButton(title: checking ? "检查中" : "检查", disabled: checking || !updates.configured) {
                        checking = true
                        Task {
                            let info = await updates.check(force: true)
                            checkedNone = info == nil
                            checking = false
                        }
                    }
                    if updates.available {
                        MiniButton(title: "查看更新", primary: true) { updates.prompt() }
                    }
                }
            }
        }
    }

    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    private var updateStatus: String {
        guard let repo = updates.repo else { return "此版本未配置更新源(自行编译的版本请到 GitHub 获取新版)" }
        if let i = updates.info, i.available { return "发现新版本 \(i.latestVersion)(GitHub · \(repo))" }
        if checkedNone { return "已是最新版本" }
        return "每天从 GitHub(\(repo))检查一次,有新版会提示"
    }
}
