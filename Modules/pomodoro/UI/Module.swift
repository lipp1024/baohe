import AppKit
import Observation
import PBoxKit
import SwiftUI

/// 番茄钟 —— UI bundle 入口。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: PomoModel

    init(context: ModuleContext) {
        model = PomoModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(PomoCard(model: model)) }
    func makeWidget() -> AnyView? { AnyView(PomoWidget(model: model)) }
    func makeSettings() -> AnyView? { AnyView(PomoSettings(model: model)) }
    func makeWindowContent(_ name: String) -> AnyView? { name == "float" ? AnyView(PomoFloat(model: model)) : nil }

    func handle(_ action: ModuleAction) {
        if action == .hotkey("float") { model.ctx.toggleWindow("float") }
    }
}

@MainActor
@Observable
final class PomoModel {
    private(set) var snap: PomoSnapshot?
    /// 阶段结束的视觉提醒(浮窗描边闪 2.2s)
    private(set) var flashing = false
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var flashTask: Task<Void, Never>?

    init(ctx: ModuleContext) {
        self.ctx = ctx
        for ev in ["changed", "up", "wake"] { ctx.on(ev) { [weak self] _ in self?.load() } }
        ctx.on("flash") { [weak self] _ in self?.flash() }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func load() {
        Task { if let s: PomoSnapshot = try? await ctx.call("pomo.snapshot") { snap = s } }
    }

    func act(_ method: String) {
        Task {
            if let s: PomoSnapshot = try? await ctx.call(method) { snap = s }
        }
    }

    func start(_ p: PomoStart) {
        Task {
            if let s: PomoSnapshot = try? await ctx.call("pomo.start", p) {
                snap = s
                if s.config.autoFloat { ctx.showWindow("float") }
            }
        }
    }

    func restart() {
        Task {
            if let s: PomoSnapshot = try? await ctx.call("pomo.restart") {
                snap = s
                if s.config.autoFloat { ctx.showWindow("float") }
            }
        }
    }

    func setDefaults(_ p: PomoConfigPatch) {
        Task { if let s: PomoSnapshot = try? await ctx.call("pomo.setDefaults", p) { snap = s } }
    }

    private func flash() {
        flashing = true
        flashTask?.cancel()
        flashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            self?.flashing = false
        }
    }
}

/// 0.4.x 浮窗 --clr:work #ff453a / rest #0a84ff / done #30d158;idle 用 accent
func phaseColor(_ phase: String) -> Color {
    switch phase {
    case "rest": restBlue
    case "done": Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
    case "idle": PBoxTheme.accent
    default: Color(red: 1, green: 69 / 255, blue: 58 / 255)
    }
}

let restBlue = Color(red: 10 / 255, green: 132 / 255, blue: 1)

func phaseLabel(_ phase: String, long: Bool = false) -> String {
    switch phase {
    case "rest": long ? "休息一下" : "休息"
    case "done": "完成"
    default: long ? "专注中" : "专注"
    }
}

/// 0.4.x --bg-solid(浅 #ffffff / 深 #242426)
let pomoSolidBG = PBoxTheme.dynamic(light: .white, dark: NSColor(srgbRed: 36 / 255, green: 36 / 255, blue: 38 / 255, alpha: 1))

private func clampInt(_ v: Int, _ lo: Int, _ hi: Int) -> Int { max(lo, min(hi, v)) }

// MARK: - 共用小控件(数值照搬 0.4.x PomoCard/PomoFloat/PomoSettings 的 <style>)

/// .seg:chip 底 3pt 内边距,选中 = accent 实心白字
struct PomoSeg: View {
    let options: [(String, String)]
    @Binding var value: String
    var height: CGFloat = 24
    var font: CGFloat = 11.5
    var border = false
    var fill = true

    var body: some View {
        HStack(spacing: border ? 3 : 4) {
            ForEach(options, id: \.0) { o in
                Button { value = o.0 } label: {
                    Text(o.1).font(.system(size: font, weight: .semibold))
                        .foregroundStyle(value == o.0 ? Color.white : PBoxTheme.text2)
                        .padding(.horizontal, fill ? 0 : 10)
                        .frame(maxWidth: fill ? .infinity : nil).frame(height: height)
                        .background(RoundedRectangle(cornerRadius: 6).fill(value == o.0 ? PBoxTheme.accent : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(PBoxTheme.chip))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border ? PBoxTheme.separator : .clear, lineWidth: 1))
    }
}

/// 卡片 .btn:等分 30 高 chip 底,primary = accent 白字
struct PomoBtn<L: View>: View {
    var primary = false
    var help: String?
    let action: () -> Void
    @ViewBuilder let label: () -> L
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            label()
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(primary ? Color.white : Color.primary)
                .frame(maxWidth: .infinity).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(primary ? PBoxTheme.accent : hover ? PBoxTheme.hover : PBoxTheme.chip))
                .opacity(primary && hover ? 0.9 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help ?? "")
    }
}

/// 卡片 .fields:10.5 text-3 小标题 + 28 高数字框(圆角 7、sep 描边、chip 底、等宽数字)
struct PomoNumField: View {
    let title: String
    @Binding var value: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
            TextField("", value: $value, format: .number.grouping(.never))
                .textFieldStyle(.plain).font(.system(size: 12).monospacedDigit())
                .padding(.horizontal, 8).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(PBoxTheme.chip))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(PBoxTheme.separator, lineWidth: 1))
        }
        .frame(maxWidth: .infinity)
    }
}

/// .in:30 高、圆角 8、sep 描边、chip 底
func pomoInput(_ ph: String, _ text: Binding<String>, center: Bool = false, font: CGFloat = 12) -> some View {
    TextField(ph, text: text)
        .textFieldStyle(.plain).font(.system(size: font))
        .multilineTextAlignment(center ? .center : .leading)
        .padding(.horizontal, center ? 8 : 10).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8).fill(PBoxTheme.chip))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(PBoxTheme.separator, lineWidth: 1))
}

// MARK: - 卡片(0.4.x PomoCard:无任务 → 虚线「添加番茄钟」;运行中 → 进度条倒退倒计时 + 控制)

struct PomoCard: View {
    let model: PomoModel
    @State private var showForm = false
    @State private var label = ""
    @State private var mode = "single"
    @State private var work = 25
    @State private var rest = 5
    @State private var rounds = 4
    @State private var reminder = "both"
    @State private var seeded = false
    @State private var addHover = false

    var body: some View {
        Group {
            if let s = model.snap {
                if s.active {
                    active(s)
                } else if showForm {
                    form
                } else {
                    addButton
                }
            } else {
                Text("…").font(.system(size: 12)).foregroundStyle(PBoxTheme.text3).padding(.vertical, 6)
            }
        }
        .onChange(of: model.snap?.config, initial: true) { _, c in
            guard !seeded, let c else { return }
            seeded = true
            work = c.workMin
            rest = c.restMin
            rounds = c.rounds
            reminder = c.reminder
        }
    }

    private var addButton: some View {
        Button { showForm = true } label: {
            HStack(spacing: 6) {
                PBoxIcon("plus", size: 16)
                Text("添加番茄钟").font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(addHover ? Color.primary : PBoxTheme.text2)
            .frame(maxWidth: .infinity).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 9).fill(addHover ? PBoxTheme.hover : .clear))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(PBoxTheme.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { addHover = $0 }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 7) {
            pomoInput("专注做什么(可选)", $label)
            PomoSeg(options: [("single", "单轮"), ("multi", "多轮")], value: $mode)
            HStack(spacing: 6) {
                PomoNumField(title: "专注", value: $work)
                if mode == "multi" {
                    PomoNumField(title: "休息", value: $rest)
                    PomoNumField(title: "轮数", value: $rounds)
                }
            }
            PomoSeg(options: [("notify", "通知"), ("visual", "浮窗"), ("both", "两者")], value: $reminder, font: 11)
            HStack(spacing: 6) {
                PomoBtn(primary: true, action: start) { Text("开始") }.keyboardShortcut(.defaultAction)
                PomoBtn(action: { showForm = false }) { Text("取消") }
            }
        }
    }

    private func start() {
        model.start(PomoStart(label: label, mode: mode, workMin: clampInt(work, 1, 600), restMin: clampInt(rest, 0, 600),
                              rounds: clampInt(rounds, 1, 99), reminder: reminder))
        showForm = false
        label = ""
    }

    private func active(_ s: PomoSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(s.label).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading).help(s.label)
                if s.mode == "multi" {
                    Text(verbatim: "\(min(s.round, s.rounds))/\(s.rounds)").font(.system(size: 11).monospacedDigit()).foregroundStyle(PBoxTheme.text3)
                }
                Text(phaseLabel(s.phase)).font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(s.phase == "rest" ? restBlue : s.phase == "done" ? PBoxTheme.good : PBoxTheme.accent)
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .background(Capsule().fill(PBoxTheme.chip))
            }
            if s.phase == "done" {
                Text("🎉 全部完成,辛苦啦").font(.system(size: 15, weight: .bold)).foregroundStyle(PBoxTheme.good)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                HStack(spacing: 6) {
                    PomoBtn(primary: true, action: { model.restart() }) { Text("再来一轮") }
                    PomoBtn(action: { model.act("pomo.stop") }) { Text("结束") }
                }
            } else {
                TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                    let rem = s.remaining(now: ctx.date)
                    let frac = s.phaseTotalMs > 0 ? max(0, min(1, Double(rem) / Double(s.phaseTotalMs))) : 0
                    VStack(spacing: 8) {
                        Text(mmss(rem)).font(.system(size: 34, weight: .bold).monospacedDigit()).tracking(1)
                            .foregroundStyle(s.phase == "rest" ? restBlue : Color.primary)
                            .frame(maxWidth: .infinity)
                        // 倒退进度条:随剩余时间缩短(5 高、圆角 3)
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3).fill(PBoxTheme.chip)
                                RoundedRectangle(cornerRadius: 3).fill(s.phase == "rest" ? restBlue : PBoxTheme.accent)
                                    .frame(width: frac * g.size.width)
                                    .animation(.linear(duration: 0.3), value: frac)
                            }
                        }
                        .frame(height: 5)
                    }
                }
                HStack(spacing: 6) {
                    if s.paused {
                        PomoBtn(help: "继续", action: { model.act("pomo.resume") }) { PBoxIcon("play", size: 15) }
                    } else {
                        PomoBtn(help: "暂停", action: { model.act("pomo.pause") }) { PBoxIcon("pause", size: 15) }
                    }
                    PomoBtn(help: "跳过本阶段", action: { model.act("pomo.skip") }) { PBoxIcon("chevron", size: 15) }
                    PomoBtn(help: "结束", action: { model.act("pomo.stop") }) { PBoxIcon("x", size: 15) }
                }
            }
        }
    }
}

// MARK: - 浮窗(0.4.x PomoFloat:实心卡片、闹钟样式大倒计时、阶段变色、完成变绿道贺)

struct PomoFloat: View {
    let model: PomoModel
    @State private var showForm = false
    @State private var label = ""
    @State private var mode = "single"
    @State private var work = 25
    @State private var rest = 5
    @State private var rounds = 4
    @State private var seeded = false

    private var phase: String { model.snap.map { $0.active ? $0.phase : "idle" } ?? "idle" }

    /// 按内容自适应高度(0.4.x:表单 单轮 176 / 多轮 252、空闲 108、完成 146、计时 134);
    /// 原生版关闭按钮在左上角(lessons #28),顶部多留 9pt
    private var desiredHeight: CGFloat {
        let h: CGFloat
        if showForm {
            h = mode == "multi" ? 252 : 176
        } else if let s = model.snap, s.active {
            h = s.phase == "done" ? 146 : 134
        } else {
            h = 108
        }
        return h + 9
    }

    var body: some View {
        let clr = phaseColor(phase)
        ZStack(alignment: .topLeading) {
            VStack(spacing: 7) {
                if showForm {
                    form
                } else if let s = model.snap, s.active {
                    if s.phase == "done" {
                        Text("🎉").font(.system(size: 34))
                        Text("恭喜完成!").font(.system(size: 16, weight: .heavy)).foregroundStyle(clr)
                        HStack(spacing: 6) {
                            mini("再来一轮", clr, filled: true) { model.restart() }
                            mini("新任务", clr) { showForm = true }
                            mini("结束", clr) { model.act("pomo.stop") }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text(phaseLabel(s.phase, long: true)).font(.system(size: 11, weight: .bold)).foregroundStyle(clr)
                            if s.mode == "multi" {
                                Text(verbatim: "\(min(s.round, s.rounds))/\(s.rounds)").font(.system(size: 11).monospacedDigit()).foregroundStyle(PBoxTheme.text3)
                            }
                        }
                        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                            Text(mmss(s.remaining(now: ctx.date)))
                                .font(.system(size: 46, weight: .heavy).monospacedDigit()).tracking(1)
                                .foregroundStyle(clr)
                        }
                        HStack(spacing: 6) {
                            if s.paused {
                                mini("继续", clr, symbol: "play") { model.act("pomo.resume") }
                            } else {
                                mini("暂停", clr, symbol: "pause") { model.act("pomo.pause") }
                            }
                            mini("", clr, symbol: "chevron", help: "跳过") { model.act("pomo.skip") }
                            mini("", clr, symbol: "x", help: "结束") { model.act("pomo.stop") }
                        }
                    }
                } else {
                    mini("新的番茄钟", clr, symbol: "plus", big: true) { showForm = true }
                }
            }
            .padding(.horizontal, 15).padding(.top, 13 + 9).padding(.bottom, 13)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            PBoxCloseButton(help: "收起浮窗") { model.ctx.hideWindow("float") }
        }
        // 0.4.x:实心卡片(不用半透明毛玻璃)圆角 15 + 0.5 描边;阶段结束内描边闪 2.5pt
        .background(RoundedRectangle(cornerRadius: 15).fill(pomoSolidBG))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(PBoxTheme.separator, lineWidth: 0.5))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(clr, lineWidth: model.flashing ? 2.5 : 0).animation(.easeOut(duration: 0.25), value: model.flashing))
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .onChange(of: desiredHeight, initial: true) { _, h in model.ctx.setWindowSize("float", CGSize(width: 220, height: h)) }
        .onChange(of: model.snap?.config, initial: true) { _, c in
            guard !seeded, let c else { return }
            seeded = true
            work = c.workMin
            rest = c.restMin
            rounds = c.rounds
        }
    }

    private var form: some View {
        VStack(spacing: 7) {
            pomoInput("任务名称(可选)", $label, center: true, font: 12.5)
            PomoSeg(options: [("single", "单轮"), ("multi", "多轮")], value: $mode, height: 22, border: true)
            stepRow("专注", $work, 5, 1...600, "分")
            if mode == "multi" {
                stepRow("休息", $rest, 1, 0...600, "分")
                stepRow("轮数", $rounds, 1, 1...99, "轮")
            }
            HStack(spacing: 7) {
                FloatFormBtn(title: "开始", primary: true) {
                    model.start(PomoStart(label: label, mode: mode, workMin: clampInt(work, 1, 600), restMin: clampInt(rest, 0, 600),
                                          rounds: clampInt(rounds, 1, 99), reminder: nil))
                    showForm = false
                    label = ""
                }
                .keyboardShortcut(.defaultAction)
                FloatFormBtn(title: "取消", primary: false) { showForm = false }
            }
            .padding(.top, 1)
        }
    }

    /// .frow:左 32 宽标签 + 右侧步进器(−/可键入数字+单位/+),30 高 chip 底 sep 描边
    private func stepRow(_ title: String, _ v: Binding<Int>, _ step: Int, _ range: ClosedRange<Int>, _ unit: String) -> some View {
        HStack(spacing: 9) {
            Text(title).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2).frame(width: 32, alignment: .leading)
            HStack(spacing: 0) {
                StepKey(title: "−", width: 24, height: 26, font: 16, plainBG: true) {
                    v.wrappedValue = clampInt(v.wrappedValue - step, range.lowerBound, range.upperBound)
                }
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    TextField("", value: v, format: .number.grouping(.never))
                        .textFieldStyle(.plain).multilineTextAlignment(.center)
                        .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                        .frame(width: 30)
                        .onSubmit { v.wrappedValue = clampInt(v.wrappedValue, range.lowerBound, range.upperBound) }
                    Text(unit).font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
                }
                .frame(maxWidth: .infinity)
                StepKey(title: "+", width: 24, height: 26, font: 16, plainBG: true) {
                    v.wrappedValue = clampInt(v.wrappedValue + step, range.lowerBound, range.upperBound)
                }
            }
            .padding(.horizontal, 4).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(PBoxTheme.chip))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(PBoxTheme.separator, lineWidth: 1))
        }
    }

    private func mini(_ title: String, _ clr: Color, symbol: String? = nil, filled: Bool = false, big: Bool = false, help: String? = nil,
                      _ action: @escaping () -> Void) -> some View {
        FloatMini(title: title, clr: clr, symbol: symbol, filled: filled, big: big, action: action).help(help ?? "")
    }
}

/// .mini / .start:阶段色 16% 底(悬停 28%)+ 阶段色字;.go = 实心阶段色白字
private struct FloatMini: View {
    let title: String
    let clr: Color
    let symbol: String?
    let filled: Bool
    let big: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { PBoxIcon(symbol, size: big ? 18 : 13) }
                if !title.isEmpty { Text(title) }
            }
            .font(.system(size: big ? 13.5 : 12, weight: .bold))
            .padding(.horizontal, 12).frame(height: big ? 34 : 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(filled ? clr : clr.opacity(hover ? 0.28 : 0.16)))
            .foregroundStyle(filled ? Color.white : clr)
            .opacity(filled && hover ? 0.9 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// .fbtn:等宽 32 高圆角 9;开始 = accent 实心,取消 = chip 底 sep 描边
private struct FloatFormBtn: View {
    let title: String
    let primary: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .bold))
                .foregroundStyle(primary ? Color.white : hover ? Color.primary : PBoxTheme.text2)
                .frame(maxWidth: .infinity).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 9).fill(primary ? PBoxTheme.accent : hover ? PBoxTheme.hover : PBoxTheme.chip))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(primary ? .clear : PBoxTheme.separator, lineWidth: 1))
                .opacity(primary && hover ? 0.9 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 步进器按键(浮窗 .stp button / 设置 .stepper button)
private struct StepKey: View {
    let title: String
    let width: CGFloat
    let height: CGFloat
    let font: CGFloat
    var plainBG = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: font)).foregroundStyle(hover ? Color.primary : PBoxTheme.text2)
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover && !plainBG ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

// MARK: - 顶栏小图标(0.4.x PomoWidget:与顶栏按钮同款 30×30 图标,只用颜色表达阶段,点击打开浮窗)

struct PomoWidget: View {
    let model: PomoModel
    @State private var hover = false

    var body: some View {
        let ph = model.snap.map { $0.active ? $0.phase : "idle" } ?? "idle"
        let color: Color = switch ph {
        case "work": PBoxTheme.accent
        case "rest": restBlue
        case "done": PBoxTheme.good
        default: hover ? Color.primary : PBoxTheme.text2
        }
        Button { model.ctx.showWindow("float") } label: {
            PBoxIcon(ph == "done" ? "check" : "timer", size: 17)
                .foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(hover ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(tooltip)
    }

    private var tooltip: String {
        guard let s = model.snap, s.active, s.phase != "done" else { return "番茄钟" }
        return "番茄钟 · 剩余 \(mmss(s.remaining(now: Date())))"
    }
}

// MARK: - 设置页(0.4.x PomoSettings:默认值步进器 + 提醒分段 + 自动浮窗 + 可折叠历史)

struct PomoSettings: View {
    let model: PomoModel
    @State private var history: [PomoHistoryItem] = []
    @State private var showHistory = false

    var body: some View {
        if let c = model.snap?.config {
            PBoxSettingsGroup {
                PBoxSettingRow("默认专注时长", "新建番茄钟时的默认工作分钟数") {
                    stepper("\(c.workMin) 分", { model.setDefaults(.init(workMin: max(1, c.workMin - 5))) },
                            { model.setDefaults(.init(workMin: min(600, c.workMin + 5))) })
                }
                Divider()
                PBoxSettingRow("默认休息时长", "多轮之间的休息分钟数(0 = 不休息)") {
                    stepper("\(c.restMin) 分", { model.setDefaults(.init(restMin: max(0, c.restMin - 1))) },
                            { model.setDefaults(.init(restMin: min(600, c.restMin + 1))) })
                }
                Divider()
                PBoxSettingRow("默认轮数", "多轮模式默认循环几轮") {
                    stepper("\(c.rounds) 轮", { model.setDefaults(.init(rounds: max(1, c.rounds - 1))) },
                            { model.setDefaults(.init(rounds: min(99, c.rounds + 1))) })
                }
                Divider()
                PBoxSettingRow("默认提醒方式", "每轮结束的提醒:系统通知 / 浮窗卡片变化 / 两者") {
                    PomoSeg(options: [("notify", "系统通知"), ("visual", "浮窗变化"), ("both", "两者")],
                            value: Binding(get: { c.reminder }, set: { model.setDefaults(.init(reminder: $0)) }), fill: false)
                        .fixedSize()
                }
                Divider()
                PBoxSettingRow("开始后自动打开浮窗", "新建或开始番茄钟时立即弹出计时浮窗") {
                    Toggle("", isOn: Binding(get: { c.autoFloat }, set: { model.setDefaults(.init(autoFloat: $0)) })).toggleStyle(.switch).labelsHidden()
                }
                Divider()
                PBoxSettingRow("历史番茄记录", "已保存 \(history.count) 条") {
                    HStack(spacing: 10) {
                        Button(showHistory ? "收起" : "查看") { showHistory.toggle() }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(PBoxTheme.accent)
                        if !history.isEmpty {
                            Button("清空") {
                                Task {
                                    let _: PomoHistory? = try? await model.ctx.call("pomo.clearHistory")
                                    history = []
                                }
                            }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(PBoxTheme.bad)
                        }
                    }
                }
                if showHistory {
                    if history.isEmpty {
                        Text("还没有记录。完成或结束一次番茄钟后会出现在这里。").font(.system(size: 11.5)).foregroundStyle(PBoxTheme.text3)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(history.enumerated()), id: \.offset) { _, h in
                                Divider()
                                HStack(spacing: 8) {
                                    Text(h.label).fontWeight(.semibold).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).help(h.label)
                                    Text(verbatim: "\(h.roundsDone)/\(h.roundsPlanned) 轮 · \(h.workMin)分\(h.restMin > 0 ? "/\(h.restMin)休" : "")")
                                        .monospacedDigit().foregroundStyle(PBoxTheme.text3)
                                    Text(h.outcome == "completed" ? "完成" : "中断").fontWeight(.semibold)
                                        .foregroundStyle(h.outcome == "completed" ? PBoxTheme.good : PBoxTheme.text3)
                                    Text(Self.date(h.finishedAt)).monospacedDigit().foregroundStyle(PBoxTheme.text3)
                                        .frame(minWidth: 66, alignment: .trailing)
                                }
                                .font(.system(size: 11.5))
                                .padding(.vertical, 6)
                            }
                        }
                    }
                }
            }
            .task {
                let r: PomoHistory? = try? await model.ctx.call("pomo.history")
                history = r?.items ?? []
            }
        } else {
            PBoxPlaceholder("加载中…")
        }
    }

    /// .stepper:chip 底圆角 7,−/+ 24×22 + 中间 46 宽数值
    private func stepper(_ text: String, _ minus: @escaping () -> Void, _ plus: @escaping () -> Void) -> some View {
        HStack(spacing: 2) {
            StepKey(title: "−", width: 24, height: 22, font: 14, action: minus)
            Text(verbatim: text).font(.system(size: 12, weight: .bold).monospacedDigit()).frame(minWidth: 46)
            StepKey(title: "+", width: 24, height: 22, font: 14, action: plus)
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 7).fill(PBoxTheme.chip))
    }

    static func date(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}
