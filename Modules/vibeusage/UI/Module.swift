import AppKit
import Observation
import PBoxKit
import SwiftUI

/// vibe coding 用量 —— UI bundle 入口(Info.plist NSPrincipalClass = PBoxMod_vibeusage.Module)。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: UsageModel

    init(context: ModuleContext) {
        model = UsageModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(UsageCard(model: model)) }
    func makeWidget() -> AnyView? { AnyView(UsageWidget(model: model)) }
    func makeSettings() -> AnyView? { AnyView(UsageSettings(model: model)) }

    func handle(_ action: ModuleAction) {
        if action == .cardButton("refresh") { model.refreshNow() }
    }
}

/// 卡片 / 小图标 / 设置页共享一份模型:一处拉取,多处显示。
@MainActor
@Observable
final class UsageModel {
    private(set) var snap: UsageSnapshot?
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var poller: Task<Void, Never>?

    init(ctx: ModuleContext) {
        self.ctx = ctx
        // 事件驱动 + 20s 轮询兜底;up(进程就绪/重启)、wake(唤醒)都重拉 —— 卡片三件套(lessons #3)
        for ev in ["changed", "up", "wake"] { ctx.on(ev) { [weak self] _ in self?.load() } }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.load()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    func load() {
        Task {
            if let s: UsageSnapshot = try? await ctx.call("usage.snapshot") { snap = s }
        }
    }

    func refreshNow() {
        Task {
            if let s: UsageSnapshot = try? await ctx.call("usage.refresh") { snap = s }
        }
    }

    func setConfig(_ p: UsageConfigPatch) {
        Task {
            if let c: UsageConfig = try? await ctx.call("usage.setConfig", p) { snap?.config = c }
        }
    }

    /// 两家里最高的百分比(小图标用)
    var maxPct: Double? {
        [snap?.claude.pct, snap?.codex.pct].compactMap { $0 }.max()
    }
}

enum Level {
    case idle, ok, warn, bad

    init(_ pct: Double?) {
        guard let pct else {
            self = .idle
            return
        }
        self = pct >= 90 ? .bad : pct >= 70 ? .warn : .ok
    }

    var color: Color {
        switch self {
        case .idle: .secondary.opacity(0.4)
        case .ok: PBoxTheme.good
        case .warn: PBoxTheme.warn
        case .bad: PBoxTheme.bad
        }
    }
}

func fmtTok(_ n: Int) -> String {
    if n >= 1_000_000 { return n >= 10_000_000 ? "\(n / 1_000_000)M" : String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return "\(Int((Double(n) / 1_000).rounded()))k" }
    return "\(n)"
}

func fmtReset(_ min: Int?) -> String {
    guard let min else { return "" }
    return min >= 60 ? "\(Int((Double(min) / 60).rounded())) 小时后重置" : "\(max(1, min)) 分钟后重置"
}

struct UsageCard: View {
    let model: UsageModel

    var body: some View {
        if let s = model.snap {
            VStack(alignment: .leading, spacing: 8) {
                row(name: "Claude Code", pct: s.claude.detected ? s.claude.pct : nil) {
                    if !s.claude.detected {
                        dim("未检测到 Claude Code 使用记录")
                    } else {
                        PBoxMeter(min(100, s.claude.pct ?? 0) / 100, tint: Level(s.claude.pct).color)
                        dim(claudeLine(s.claude))
                        dim("今日 \(fmtTok(s.claude.today)) · 近 7 天 \(fmtTok(s.claude.week))")
                    }
                }
                Divider().opacity(0.6)
                row(name: "Codex", pct: s.codex.detected ? s.codex.pct : nil) {
                    if !s.codex.detected {
                        dim("未检测到 Codex CLI 使用记录")
                    } else {
                        PBoxMeter(min(100, s.codex.pct ?? 0) / 100, tint: Level(s.codex.pct).color)
                        dim(codexLine(s.codex))
                        dim("今日 \(fmtTok(s.codex.todayTokens)) · 近 7 天 \(fmtTok(s.codex.weekTokens))")
                    }
                }
            }
        } else {
            PBoxPlaceholder("正在读取用量…")
        }
    }

    private func claudeLine(_ c: ClaudeUsage) -> String {
        var t = c.limit5h > 0
            ? "5 小时窗口 \(fmtTok(c.used5h)) / \(fmtTok(c.limit5h))\(c.autoLimit ? "(14 天峰值估算)" : "")"
            : "5 小时窗口 \(fmtTok(c.used5h)) · 峰值数据积累中"
        if c.resetMin != nil { t += " · " + fmtReset(c.resetMin) }
        return t
    }

    private func codexLine(_ c: CodexUsage) -> String {
        if c.native {
            var t = "5 小时限额"
            if c.resetMin != nil { t += " · " + fmtReset(c.resetMin) }
            if let w = c.weekPct { t += "   每周 \(Int(w.rounded()))%" }
            return t
        }
        if c.limit5h > 0 {
            var t = "5 小时窗口 \(fmtTok(c.used5h)) / \(fmtTok(c.limit5h))(14 天峰值估算)"
            if c.resetMin != nil { t += " · " + fmtReset(c.resetMin) }
            return t
        }
        return "5 小时窗口 \(fmtTok(c.used5h)) · 峰值数据积累中"
    }

    private func row<Content: View>(name: String, pct: Double?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Text(name).font(.system(size: 12, weight: .semibold))
                if let pct {
                    Text("\(Int(pct.rounded()))%").font(.system(size: 11.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(Level(pct).color)
                }
            }
            content()
        }
    }

    private func dim(_ t: String) -> some View {
        Text(t).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text2).lineSpacing(2)
    }
}

struct UsageWidget: View {
    let model: UsageModel

    var body: some View {
        Group {
            if let pct = model.maxPct {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("\(Int(pct.rounded()))").font(.system(size: 11, weight: .bold).monospacedDigit())
                    Text("%").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(Level(pct) == .ok ? Color.secondary : Level(pct).color)
            } else {
                PBoxIcon("gauge.with.dots.needle.67percent", size: 17).font(.system(size: 13)).foregroundStyle(PBoxTheme.text3)
            }
        }
        .frame(width: 26, height: 26)
        .help("vibe coding 用量" + (model.maxPct.map { " \(Int($0.rounded()))%" } ?? ""))
    }
}

struct UsageSettings: View {
    let model: UsageModel
    @State private var limitDraft = ""

    var body: some View {
        if let cfg = model.snap?.config {
            PBoxSettingsGroup {
                PBoxSettingRow("提醒阈值", "任一窗口用量达到该百分比时提醒") {
                    Stepper("\(cfg.threshold)%", value: Binding(get: { cfg.threshold }, set: { model.setConfig(.init(threshold: $0)) }), in: 50...100, step: 5)
                        .monospacedDigit()
                }
                Divider()
                PBoxSettingRow("达阈值时系统通知", "每个限额窗口只提醒一次,回落后重新武装") {
                    Toggle("", isOn: Binding(get: { cfg.notify }, set: { model.setConfig(.init(notify: $0)) })).toggleStyle(.switch).labelsHidden()
                }
                Divider()
                PBoxSettingRow("Claude 5 小时额度", "官方不公开限额;留空按近 14 天窗口峰值自动估算") {
                    TextField("自动估算", text: $limitDraft)
                        .textFieldStyle(.roundedBorder).frame(width: 140)
                        .onSubmit {
                            let n = Int(limitDraft.filter(\.isNumber)) ?? 0
                            model.setConfig(.init(claudeLimit: n))
                        }
                        .onAppear { limitDraft = cfg.claudeLimit > 0 ? "\(cfg.claudeLimit)" : "" }
                }
                Divider()
                label("Codex 限额", "ChatGPT 套餐直接采用 CLI 原生百分比;API key 用法按峰值估算,无需设置")
            }
        } else {
            PBoxPlaceholder("加载中…")
        }
    }

    private func label(_ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13))
            Text(sub).font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
        }
    }
}
