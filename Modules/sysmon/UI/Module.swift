import AppKit
import Observation
import PBoxKit
import SwiftUI

/// 系统监控 —— UI bundle 入口。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: SysModel
    let ports: PortsModel

    init(context: ModuleContext) {
        model = SysModel(ctx: context)
        ports = PortsModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(SysCard(model: model)) }
    func makeSettings() -> AnyView? { AnyView(SysSettings(model: model)) }

    func makeWindowContent(_ name: String) -> AnyView? {
        name == "ports" ? AnyView(PortsWindow(model: ports)) : nil
    }
}

struct SysSettingsValue: Codable {
    var refreshSec: Int?
}

@MainActor
@Observable
final class SysModel {
    private(set) var snap: SysSnapshot?
    private(set) var refreshSec = 2
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var poller: Task<Void, Never>?

    init(ctx: ModuleContext) {
        self.ctx = ctx
        readSettings()
        ctx.on("settingsChanged") { [weak self] _ in self?.readSettings() }
        for ev in ["up", "wake"] { ctx.on(ev) { [weak self] _ in self?.load() } }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.load()
                try? await Task.sleep(for: .seconds(self?.refreshSec ?? 2))
            }
        }
    }

    private func readSettings() {
        refreshSec = max(1, ctx.settings(as: SysSettingsValue.self)?.refreshSec ?? 2)
    }

    func load() {
        Task { if let s: SysSnapshot = try? await ctx.call("sys.snapshot") { snap = s } }
    }

    func setRefresh(_ sec: Int) {
        try? ctx.patchSettings(["refreshSec": sec])
        refreshSec = sec
    }
}

func loadColor(_ p: Double) -> Color { p >= 88 ? PBoxTheme.bad : p >= 72 ? PBoxTheme.warn : .accentColor }
func valueColor(_ p: Double) -> Color { p >= 88 ? PBoxTheme.bad : p >= 72 ? PBoxTheme.warn : .primary }
func gib(_ b: Int64) -> String { String(format: "%.1f GB", Double(b) / 1_073_741_824) }

struct SysCard: View {
    let model: SysModel

    var body: some View {
        if let s = model.snap {
            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    statRow("cpu", "处理器", sub: nil, value: s.cpu)
                    HStack(alignment: .bottom, spacing: 2) {
                        ForEach(Array(s.cores.enumerated()), id: \.offset) { i, c in
                            GeometryReader { g in
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 1.5).fill(loadColor(c))
                                        .frame(height: max(0.06, c / 100) * g.size.height)
                                }
                            }
                            .background(RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.06)))
                            .help("核 \(i + 1):\(Int(c.rounded()))%")
                        }
                    }
                    .frame(height: 22)
                }
                bar("memorychip", "内存", sub: "\(gib(s.memUsed)) / \(gib(s.memTotal))", pct: s.memPercent)
                ForEach(s.disks, id: \.mount) { d in
                    bar("internaldrive", d.name, sub: "\(gib(d.used)) / \(gib(d.total))", pct: d.percent)
                }
                HStack(spacing: 12) {
                    PBoxLabel(PBoxFormat.rate(s.netRx), icon: "arrow.down", size: 14)
                    PBoxLabel(PBoxFormat.rate(s.netTx), icon: "arrow.up", size: 14)
                    Spacer()
                    Text("已运行 \(PBoxFormat.duration(Double(s.uptime)))").foregroundStyle(PBoxTheme.text2)
                }
                .font(.system(size: 11).monospacedDigit())
                .labelStyle(.titleAndIcon)
            }
        } else {
            PBoxPlaceholder("读取中…")
        }
    }

    private func statRow(_ symbol: String, _ label: String, sub: String?, value: Double) -> some View {
        HStack(spacing: 6) {
            PBoxIcon(symbol, size: 14).font(.system(size: 11)).foregroundStyle(PBoxTheme.text2).frame(width: 14)
            Text(label).font(.system(size: 12))
            if let sub { Text(sub).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text2) }
            Spacer()
            Text("\(Int(value.rounded()))%").font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(valueColor(value))
        }
    }

    private func bar(_ symbol: String, _ label: String, sub: String, pct: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            statRow(symbol, label, sub: sub, value: Double(pct))
            PBoxMeter(Double(pct) / 100, tint: loadColor(Double(pct)))
        }
    }
}

struct SysSettings: View {
    let model: SysModel
    let options: [(Int, String)] = [(1, "1秒"), (2, "2秒"), (3, "3秒"), (5, "5秒"), (10, "10秒")]

    var body: some View {
        PBoxSettingsGroup {
            VStack(alignment: .leading, spacing: 2) {
                Text("刷新频率").font(.system(size: 13))
                Text("越短越实时,越长越省电").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            }
            Picker("", selection: Binding(get: { model.refreshSec }, set: { model.setRefresh($0) })) {
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        Text("卡片标题栏的插头图标 → 端口管理。").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
    }
}

// MARK: - 端口管理窗口

@MainActor
@Observable
final class PortsModel {
    private(set) var ports: [PortEntry] = []
    private(set) var loading = true
    private(set) var busyPid: Int32?
    /// root 模式:列出全部(含系统/其它用户);不自动轮询(否则反复弹授权框)
    private(set) var rootMode = false
    var query = ""
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored var visible = false {
        didSet { visible ? startPolling() : poller?.cancel() }
    }

    init(ctx: ModuleContext) {
        self.ctx = ctx
        ctx.on("windowShown", as: String.self) { [weak self] n in if n == "ports" { self?.visible = true } }
        ctx.on("windowHidden", as: String.self) { [weak self] n in if n == "ports" { self?.visible = false } }
    }

    var shown: [PortEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return ports }
        return ports.filter { String($0.port).contains(q) || $0.process.lowercased().contains(q) || String($0.pid).contains(q) }
    }

    /// 窗口可见时才轮询(0.4.x 窗口常驻、收起后仍在 3s 一次派生 lsof)
    private func startPolling() {
        poller?.cancel()
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if self?.rootMode == false { await self?.refresh() }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func refresh() async {
        guard !inFlight else { return }  // 防重入:lsof 慢时请求不堆积
        inFlight = true
        defer {
            inFlight = false
            loading = false
        }
        if let p: [PortEntry] = try? await ctx.call(rootMode ? "ports.listRoot" : "ports.list") { ports = p }
    }

    func enterRoot() async {
        loading = true
        rootMode = true
        await refresh()  // 弹管理员授权框
        if ports.isEmpty {  // 空 = 取消授权 → 退回普通模式
            rootMode = false
            await refresh()
        }
    }

    func exitRoot() async {
        rootMode = false
        await refresh()
    }

    func kill(_ p: PortEntry) async {
        busyPid = p.pid
        defer { busyPid = nil }
        let _: Bool? = try? await ctx.call(rootMode ? "ports.killRoot" : "ports.kill", PidParam(pid: p.pid))
        await refresh()
    }
}

struct PortsWindow: View {
    @Bindable var model: PortsModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PBoxIcon("powerplug", size: 16).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("监听端口").font(.system(size: 14, weight: .semibold))
                        if model.rootMode {
                            Text("root").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 5).background(Capsule().fill(.red))
                        }
                    }
                    Text("\(model.shown.count) 个 TCP 监听端口\(model.rootMode ? " · 全部" : "")")
                        .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 8) {
                TextField("搜索端口 / 进程 / PID", text: $model.query).textFieldStyle(.roundedBorder)
                if model.rootMode {
                    Button("退出 root") { Task { await model.exitRoot() } }
                } else {
                    Button("root 获取全部") { Task { await model.enterRoot() } }
                        .help("以管理员权限列出全部端口(含 443 等系统端口),可 root 结束")
                }
                Button { Task { await model.refresh() } } label: { PBoxIcon("arrow.clockwise", size: 16) }
                    .help("刷新")
            }
            .padding(14)
            Divider()
            if model.loading {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if model.shown.isEmpty {
                Spacer()
                Text(model.query.isEmpty ? "当前没有监听端口" : "无匹配端口").foregroundStyle(PBoxTheme.text2)
                Spacer()
            } else {
                Table(model.shown) {
                    TableColumn("端口") { p in Text(verbatim: String(p.port)).fontWeight(.semibold).monospacedDigit() }.width(56)
                    TableColumn("进程") { p in Text(p.process).help(p.cmd) }
                    TableColumn("PID") { p in Text(verbatim: String(p.pid)).monospacedDigit().foregroundStyle(PBoxTheme.text2) }.width(56)
                    TableColumn("地址") { p in Text("\(p.addr == "*" ? "所有" : p.addr) · \(p.family)").foregroundStyle(PBoxTheme.text2) }
                    TableColumn("") { p in
                        Button(model.busyPid == p.pid ? "…" : "结束") { Task { await model.kill(p) } }
                            .controlSize(.small)
                            .disabled(model.busyPid != nil)
                    }
                    .width(52)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 360)
    }
}
