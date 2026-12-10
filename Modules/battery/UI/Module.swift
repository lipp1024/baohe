import AppKit
import Observation
import PBoxKit
import SwiftUI

/// 电池 —— UI bundle 入口。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: BatteryModel

    init(context: ModuleContext) {
        model = BatteryModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(BatteryCard(model: model)) }
    func makeSettings() -> AnyView? { AnyView(BatterySettings(model: model)) }
}

struct BatteryCfg: Codable, Equatable {
    var preventSleep: Bool?
    var refreshSec: Int?
    var offlineMin: Int?
}

@MainActor
@Observable
final class BatteryModel {
    private(set) var snap: BatterySnapshot?
    private(set) var cfg = BatteryCfg()
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var poller: Task<Void, Never>?

    init(ctx: ModuleContext) {
        self.ctx = ctx
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.readCfg() }
        for ev in ["up", "changed", "wake"] { ctx.on(ev) { [weak self] _ in self?.load() } }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.load()
                try? await Task.sleep(for: .seconds(max(5, self?.cfg.refreshSec ?? 30)))
            }
        }
    }

    private func readCfg() { cfg = ctx.settings(as: BatteryCfg.self) ?? BatteryCfg() }

    func load() {
        Task { if let s: BatterySnapshot = try? await ctx.call("battery.snapshot") { snap = s } }
    }

    func patch(_ p: BatteryCfg) {
        try? ctx.patchSettings(p)
        readCfg()
    }
}

func levelColor(_ p: Int) -> Color { p <= 10 ? PBoxTheme.bad : p <= 20 ? PBoxTheme.warn : PBoxTheme.good }

func kindSymbol(_ k: String) -> String {
    switch k {
    case "keyboard": "keyboard"
    case "mouse": "computermouse"
    case "trackpad": "rectangle.and.hand.point.up.left"
    case "headphones": "airpods"
    default: "battery.75percent"
    }
}

func durationText(_ min: Int) -> String {
    min >= 60 ? "\(min / 60) 小时 \(min % 60) 分" : "\(min) 分钟"
}

func stateText(_ b: InternalBattery) -> String {
    if b.state == "full" || (b.percent >= 100 && b.state != "charging") { return "已充满" }
    if b.state == "charging" { return b.timeRemainingMin.map { "充电中 · \(durationText($0))" } ?? "充电中" }
    if b.state == "discharging" { return b.timeRemainingMin.map { "剩余 \(durationText($0))" } ?? "使用电池" }
    return "电池"
}

struct BatteryCard: View {
    let model: BatteryModel

    var body: some View {
        if let s = model.snap, s.internal != nil || !s.peripherals.isEmpty {
            VStack(spacing: 0) {  // 行间 0.5 分隔线(0.4.x 同款)
                if let b = s.internal {
                    row(symbol: nil, glyph: b, name: "本机电池",
                        sub: stateText(b) + (b.health.map { " · 健康 \($0)%" } ?? ""), pct: b.percent, online: true)
                }
                ForEach(s.peripherals, id: \.name) { p in
                    if s.internal != nil || p.name != s.peripherals.first?.name { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) }
                    row(symbol: kindSymbol(p.kind), glyph: nil, name: p.name, sub: p.online ? nil : "离线 · 上次电量", pct: p.percent, online: p.online)
                }
            }
        } else if model.snap != nil {
            PBoxPlaceholder("没有检测到电池或蓝牙外设", symbol: "battery.0percent")
        } else {
            PBoxPlaceholder("读取中…")
        }
    }

    /// 0.4.x 行样式:图标 21 宽、名称限宽、进度条吃满中间、百分比 14 粗体 + 小号 %
    private func row(symbol: String?, glyph: InternalBattery?, name: String, sub: String?, pct: Int, online: Bool) -> some View {
        HStack(spacing: 11) {
            Group {
                if let g = glyph {
                    BatteryGlyph(percent: g.percent, charging: g.state == "charging")
                } else {
                    PBoxIcon(symbol ?? "battery.75percent", size: 18)
                }
            }
            .frame(width: 24)
            .foregroundStyle(PBoxTheme.text2)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12.5)).lineLimit(1)
                if let sub { Text(sub).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3).lineLimit(1) }
            }
            .frame(maxWidth: 116, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            PBoxMeter(Double(pct) / 100, tint: online ? levelColor(pct) : PBoxTheme.text3)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(pct)").font(.system(size: 14, weight: .bold).monospacedDigit())
                Text("%").font(.system(size: 10, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
            }
            .frame(width: 42, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .opacity(online ? 1 : 0.5)
    }
}

/// 电池形状小图(分段填充 + 充电闪电)。
struct BatteryGlyph: View {
    let percent: Int
    let charging: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 3).strokeBorder(PBoxTheme.text3, lineWidth: 1.2).frame(width: 22, height: 11)
            RoundedRectangle(cornerRadius: 1.5).fill(levelColor(percent))
                .frame(width: max(2, 18 * CGFloat(percent) / 100), height: 7).padding(.leading, 2)
            RoundedRectangle(cornerRadius: 1).fill(PBoxTheme.text3).frame(width: 2, height: 4).offset(x: 23)
            if charging {
                PBoxIcon("bolt.fill", size: 10).font(.system(size: 8, weight: .bold)).foregroundStyle(.yellow).offset(x: 7)
            }
        }
        .frame(width: 26, height: 12, alignment: .leading)
    }
}

struct BatterySettings: View {
    let model: BatteryModel
    let refresh: [(Int, String)] = [(10, "10秒"), (30, "30秒"), (60, "1分"), (120, "2分"), (300, "5分")]
    let offline: [(Int, String)] = [(0, "立即"), (5, "5分"), (15, "15分"), (30, "30分"), (60, "1时"), (120, "2时")]

    var body: some View {
        PBoxSettingsGroup {
            seg("数据更新间隔", "多久刷新一次电量", refresh, \.refreshSec, default: 60)
            Divider()
            seg("移除离线设备", "外设断连后保留多久再移除", offline, \.offlineMin, default: 30)
            Divider()
            PBoxSettingRow("不睡眠模式", "下载、投屏时保持系统不睡眠(卡片标题栏也可一键切换)") {
                Toggle("", isOn: Binding(get: { model.cfg.preventSleep ?? false }, set: { model.patch(BatteryCfg(preventSleep: $0)) }))
                    .toggleStyle(.switch).labelsHidden()
            }
        }
        Text("罗技 Bolt 接收器下的设备需要在「系统设置 → 隐私与安全性 → 输入监控」里允许宝盒;蓝牙直连设备无需授权。")
            .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
    }

    private func seg(_ title: String, _ sub: String, _ opts: [(Int, String)], _ key: WritableKeyPath<BatteryCfg, Int?>, default def: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(sub).font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            }
            Picker("", selection: Binding(
                get: { model.cfg[keyPath: key] ?? def },
                set: { v in
                    var p = BatteryCfg()
                    p[keyPath: key] = v
                    model.patch(p)
                })) {
                ForEach(opts, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}
