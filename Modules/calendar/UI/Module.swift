import AppKit
import Observation
import PBoxKit
import SwiftUI

/// 万年历 —— UI bundle 入口。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: CalModel

    init(context: ModuleContext) {
        model = CalModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(CalendarCard(model: model)) }
    func makeSettings() -> AnyView? { AnyView(CalendarSettings(model: model)) }

    func handle(_ action: ModuleAction) {
        if action == .cardButton("fortune") { model.drawFortune() }
    }
}

struct CalCfg: Codable {
    var fortuneEnabled: Bool?
}

@MainActor
@Observable
final class CalModel {
    var viewYear: Int
    var viewMonth: Int
    private(set) var month: MonthInfo?
    private(set) var today: TodayInfo?
    private(set) var todos: [Todo] = []
    private(set) var marks: [String: DayMark] = [:]
    private(set) var fortuneMarks: [String: String] = [:]
    private(set) var noteAvailable = false
    private(set) var fortuneEnabled = false
    private(set) var allTodos: [Todo] = []
    /// 抽签结果弹层
    var fortune: FortuneResult?
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private var midnight: Task<Void, Never>?

    init(ctx: ModuleContext) {
        self.ctx = ctx
        let c = Calendar.current.dateComponents([.year, .month], from: Date())
        viewYear = c.year!
        viewMonth = c.month!
        readSettings()
        for ev in ["refresh", "agendaChanged", "up"] { ctx.on(ev) { [weak self] _ in self?.loadMonth() } }
        // 唤醒/跨天:今天可能变了 → 跟随到今天所在月
        ctx.on("wake") { [weak self] _ in self?.refreshToday(follow: true) }
        ctx.on("settingsChanged") { [weak self] _ in
            self?.readSettings()
            self?.loadMonth()
        }
        ctx.on("modulesChanged") { [weak self] _ in self?.refreshNoteAvailable() }
        refreshNoteAvailable()
        refreshToday(follow: false)
        loadMonth()
        scheduleMidnight()
    }

    private func readSettings() {
        fortuneEnabled = ctx.settings(as: CalCfg.self)?.fortuneEnabled ?? false
    }

    /// 联动入口跟随笔记模块可用性(lessons #9)
    func refreshNoteAvailable() { noteAvailable = ctx.isModuleAvailable("note") }

    func loadMonth() {
        let ym = YearMonth(year: viewYear, month: viewMonth)
        Task {
            async let m: MonthInfo? = try? ctx.call("cal.month", ym)
            async let t: [Todo]? = try? ctx.call("agenda.month", ym)
            async let k: [DayMark]? = try? ctx.call("agenda.marks", ym)
            let (mm, tt, kk) = await (m, t, k)
            guard ym.year == viewYear, ym.month == viewMonth else { return }
            if let mm { month = mm }
            if let tt { todos = tt }
            if let kk { marks = Dictionary(kk.map { ($0.date, $0) }, uniquingKeysWith: { a, _ in a }) }
            fortuneMarks = fortuneEnabled ? ((try? await ctx.call("fortune.marks", ym)) ?? [:]) : [:]
            if month == nil {  // 进程握手窗口期:1.5s 快速重试(lessons #3)
                try? await Task.sleep(for: .seconds(1.5))
                loadMonth()
            }
        }
    }

    func refreshToday(follow: Bool) {
        Task {
            if let t: TodayInfo = try? await ctx.call("cal.today") { today = t }
            if follow {
                let c = Calendar.current.dateComponents([.year, .month], from: Date())
                if viewYear != c.year! || viewMonth != c.month! {
                    viewYear = c.year!
                    viewMonth = c.month!
                }
                loadMonth()
            }
        }
    }

    /// 午夜后刷新「今天」(面板常驻,跨天不刷会一直高亮昨天)
    private func scheduleMidnight() {
        midnight = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let next = Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: 0, minute: 0, second: 5), matchingPolicy: .nextTime) ?? Date().addingTimeInterval(3600)
                try? await Task.sleep(for: .seconds(max(60, next.timeIntervalSinceNow)))
                self?.refreshToday(follow: true)
            }
        }
    }

    func shift(_ n: Int) {
        var m = viewMonth + n, y = viewYear
        while m < 1 { m += 12; y -= 1 }
        while m > 12 { m -= 12; y += 1 }
        viewYear = y
        viewMonth = m
        loadMonth()
    }

    func goToday() { refreshToday(follow: true) }

    func dateKey(_ day: Int) -> String { String(format: "%04d-%02d-%02d", viewYear, viewMonth, day) }

    func todos(on day: Int) -> [Todo] { todos.filter { $0.date == dateKey(day) } }

    var todayDay: Int? {
        guard let t = today, t.date.hasPrefix(String(format: "%04d-%02d-", viewYear, viewMonth)) else { return nil }
        return Int(t.date.suffix(2))
    }

    // MARK: 操作

    func almanac(_ day: Int) async -> AlmanacFull? {
        try? await ctx.call("cal.almanac", DateParam(date: dateKey(day)))
    }

    func setMark(days: [Int], kind: String?, mood: String?) {
        Task {
            for d in days {
                let cur = marks[dateKey(d)]
                try? await ctx.send("agenda.setMark", SetMark(date: dateKey(d), kind: kind ?? cur?.kind ?? "", mood: mood ?? cur?.mood ?? ""))
            }
            loadMonth()
        }
    }

    func addTodo(days: [Int], title: String, note: String, remindMin: Int, sound: String) {
        Task {
            try? await ctx.send("agenda.add", AddTodo(dates: days.map(dateKey), title: title, note: note, remindMin: remindMin, sound: sound))
            loadMonth()
        }
    }

    func deleteTodo(_ id: Int64) {
        Task {
            try? await ctx.send("agenda.delete", TodoID(id: id))
            loadMonth()
            loadAllTodos()
        }
    }

    func setDone(_ id: Int64, _ done: Bool) {
        Task {
            try? await ctx.send("agenda.done", TodoDone(id: id, done: done))
            loadAllTodos()
        }
    }

    func loadAllTodos() {
        Task { if let a: [Todo] = try? await ctx.call("agenda.all") { allTodos = a } }
    }

    func previewSound(_ name: String) {
        guard !name.isEmpty else { return }
        Task { try? await ctx.send("agenda.previewSound", SoundName(name: name)) }
    }

    /// 记到笔记(跨模块联动 note.createFromText)
    func sendToNote(days: [Int]) {
        var lines: [String] = []
        for d in days.sorted() {
            let info = month?.days.first { $0.day == d }
            var line = "\(dateKey(d))"
            if let info { line += " \(info.lunar)\(info.festival.map { " · \($0)" } ?? info.term.map { " · \($0)" } ?? "")" }
            lines.append(line)
            for t in todos(on: d) { lines.append("- [\(t.done ? "x" : " ")] \(t.title)") }
        }
        Task {
            struct Payload: Codable {
                var text: String
                var source: String
            }
            do {
                let _: PBoxAny = try await ctx.service("note", "note.createFromText", Payload(text: lines.joined(separator: "\n"), source: "万年历"))
            } catch {
                ctx.toast("记到笔记失败:\(error.localizedDescription)")
            }
        }
    }

    func drawFortune() {
        Task {
            fortune = try? await ctx.call("fortune.draw")
            fortuneMarks = (try? await ctx.call("fortune.marks", YearMonth(year: viewYear, month: viewMonth))) ?? fortuneMarks
        }
    }

    func setFortuneEnabled(_ on: Bool) {
        try? ctx.patchSettings(CalCfg(fortuneEnabled: on))
        fortuneEnabled = on
        loadMonth()
    }
}

// MARK: - 卡片

let weekNames = ["日", "一", "二", "三", "四", "五", "六"]
let moods = ["😀", "🥳", "😌", "😴", "😢"]
let festRed = Color(red: 1, green: 59 / 255, blue: 48 / 255)

struct CalendarCard: View {
    @Bindable var model: CalModel
    @State private var pickerOpen = false
    @State private var selected: Set<Int> = []
    @State private var dragStart: Int?
    @State private var hoverDay: Int?
    @State private var almanac: AlmanacFull?
    @State private var todoDays: [Int]?
    @State private var cellFrames: [Int: CGRect] = [:]

    var body: some View {
        VStack(spacing: 6) {
            header
            HStack {
                navButton("chevron.left") { model.shift(-1) }
                Spacer()
                Button { pickerOpen.toggle() } label: {
                    Text(verbatim: "\(model.viewYear) 年 \(model.viewMonth) 月").font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $pickerOpen, arrowEdge: .bottom) { MonthPicker(model: model, open: $pickerOpen) }
                Spacer()
                navButton("chevron.right") { model.shift(1) }
            }
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(weekNames[i]).font(.system(size: 10.5)).frame(maxWidth: .infinity)
                        .foregroundStyle(i == 0 || i == 6 ? PBoxTheme.text2 : PBoxTheme.text3)
                        .padding(.bottom, 3)
                }
            }
            grid
            Text("右键日期:加待办 · 设休 · 心情(可拖动多选)").font(.system(size: 10)).foregroundStyle(PBoxTheme.text3).padding(.top, 2)
        }
        // 抽签结果:整面板居中对话框(0.4.x 同款),不是锚在卡片边上的 popover
        .pboxDialog(isPresented: Binding(get: { model.fortune != nil }, set: { if !$0 { model.fortune = nil } })) {
            if let r = model.fortune { FortuneView(result: r) { model.fortune = nil } }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let t = model.today {
                Text("\(t.ganzhi) \(t.zodiac) · \(t.lunar)").font(.system(size: 11.5, weight: .medium)).foregroundStyle(PBoxTheme.text2)
                if let f = t.festival { chip(f, festRed) }
                if let term = t.term { chip(term, PBoxTheme.text2) }
            }
        }
        .frame(minHeight: 18)
    }

    private func chip(_ s: String, _ c: Color) -> some View {
        Text(s).font(.system(size: 10, weight: .semibold)).foregroundStyle(c)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5).fill(c.opacity(0.14)))
    }

    private func navButton(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { PBoxIcon(symbol, size: 16, stroke: 1.8).frame(width: 24, height: 24).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(PBoxTheme.text2)
    }

    private var cells: [Int?] {
        guard let m = model.month else { return [] }
        return Array(repeating: nil, count: m.firstWeekday) + m.days.map { Optional($0.day) }
    }

    private var grid: some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 1), count: 7)
        return LazyVGrid(columns: cols, spacing: 1) {
            ForEach(Array(cells.enumerated()), id: \.offset) { idx, day in
                if let day, let info = model.month?.days.first(where: { $0.day == day }) {
                    DayCell(info: info, mark: model.marks[model.dateKey(day)], weekend: idx % 7 == 0 || idx % 7 == 6,
                            isToday: day == model.todayDay, isSelected: selected.contains(day),
                            hasTodo: !model.todos(on: day).isEmpty, fortune: model.fortuneMarks[String(day)])
                        .background(GeometryReader { g in Color.clear.preference(key: CellFrames.self, value: [day: g.frame(in: .named("calgrid"))]) })
                        .onHover { inside in hover(day, inside) }
                        .popover(isPresented: Binding(get: { hoverDay == day && almanac != nil && todoDays == nil }, set: { if !$0 { hoverDay = nil } }), arrowEdge: .top) {
                            if let a = almanac { AlmanacView(a: a) }
                        }
                        .popover(isPresented: Binding(get: { todoDays?.first == day }, set: { if !$0 { todoDays = nil } }), arrowEdge: .bottom) {
                            TodoForm(model: model, days: todoDays ?? [day]) {
                                todoDays = nil
                                selected = []
                            }
                        }
                        .contextMenu { menu(for: day) }
                } else {
                    Color.clear.frame(height: 40)
                }
            }
        }
        .coordinateSpace(name: "calgrid")
        .onPreferenceChange(CellFrames.self) { cellFrames = $0 }
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("calgrid"))
                .onChanged { v in
                    guard let start = day(at: v.startLocation), let cur = day(at: v.location) else { return }
                    dragStart = start
                    selected = Set(min(start, cur)...max(start, cur))
                }
                .onEnded { _ in dragStart = nil }
        )
        .onTapGesture { selected = [] }
    }

    private func day(at p: CGPoint) -> Int? { cellFrames.first { $0.value.contains(p) }?.key }

    private func hover(_ day: Int, _ inside: Bool) {
        if inside {
            hoverDay = day
            almanac = nil
            Task {
                try? await Task.sleep(for: .milliseconds(450))  // 停留才弹,划过不闪
                guard hoverDay == day else { return }
                almanac = await model.almanac(day)
            }
        } else if hoverDay == day {
            hoverDay = nil
            almanac = nil
        }
    }

    /// 右键菜单:作用于选区(右键的日子在选区里)或单日
    @ViewBuilder
    private func menu(for day: Int) -> some View {
        let days = selected.contains(day) ? selected.sorted() : [day]
        let suffix = days.count > 1 ? "(\(days.count) 天)" : ""
        Button("＋ 加待办\(suffix)") {
            hoverDay = nil
            todoDays = days
        }
        if model.noteAvailable {
            Button("记到笔记\(suffix)") { model.sendToNote(days: days) }
        }
        let dayTodos = days.flatMap { model.todos(on: $0) }
        if !dayTodos.isEmpty {
            Divider()
            if dayTodos.count > 1 {
                Button("删除这 \(dayTodos.count) 个待办", role: .destructive) { dayTodos.forEach { model.deleteTodo($0.id) } }
            }
            ForEach(dayTodos) { t in
                Button("✕ \(t.remindMin >= 0 ? String(format: "%02d:%02d ", t.remindMin / 60, t.remindMin % 60) : "")\(t.title)") { model.deleteTodo(t.id) }
            }
        }
        Divider()
        let restOn = days.allSatisfy { model.marks[model.dateKey($0)]?.kind == "rest" }
        Button(restOn ? "取消休息日" : "设为休息日") { model.setMark(days: days, kind: restOn ? "" : "rest", mood: nil) }
        Menu("心情") {
            ForEach(moods, id: \.self) { m in Button(m) { model.setMark(days: days, kind: nil, mood: m) } }
            Button("清除心情") { model.setMark(days: days, kind: nil, mood: "") }
        }
    }
}

struct CellFrames: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) { value.merge(nextValue()) { $1 } }
}


struct DayCell: View {
    let info: DayInfo
    let mark: DayMark?
    let weekend: Bool
    let isToday: Bool
    let isSelected: Bool
    let hasTodo: Bool
    let fortune: String?

    /// 休/班:用户标注优先,其次法定安排
    private var badge: String? {
        if mark?.kind == "rest" { return "rest" }
        if mark?.kind == "work" { return "work" }
        if info.off == true { return "rest" }
        if info.off == false { return "work" }
        return nil
    }

    private var sub: String { info.festival ?? info.term ?? info.lunar }

    @State private var hover = false

    /// 0.4.x 配色:休息日数字红、周末灰、节日红字、节气中灰、农历浅灰;今天蓝底白字
    private var numColor: Color {
        if isToday { return .white }
        if info.festival != nil || badge == "rest" { return PBoxTheme.bad }
        if weekend { return PBoxTheme.text2 }
        return .primary
    }

    private var subColor: Color {
        if isToday { return .white.opacity(0.85) }
        if info.festival != nil { return PBoxTheme.bad }
        if info.term != nil { return PBoxTheme.text2 }
        return PBoxTheme.text3
    }

    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(info.day)").font(.system(size: 13.5, weight: isToday ? .bold : .regular).monospacedDigit())
                .foregroundStyle(numColor)
            Text(sub).font(.system(size: 9)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(subColor)
        }
        .frame(maxWidth: .infinity, minHeight: 39)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isToday ? PBoxTheme.accent : isSelected ? PBoxTheme.accent.opacity(0.2) : hover ? PBoxTheme.hover : .clear))
        .overlay(alignment: .topTrailing) {
            if let badge {
                Text(badge == "rest" ? "休" : "班").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isToday ? .white : badge == "rest" ? PBoxTheme.good : PBoxTheme.warn)
                    .padding(.top, 2).padding(.trailing, 3)
            }
        }
        .overlay(alignment: .topLeading) {
            if let m = mark?.mood, !m.isEmpty { Text(m).font(.system(size: 9)).padding(.leading, 1) }
        }
        .overlay(alignment: .bottom) {
            if hasTodo { Circle().fill(isToday ? Color.white : PBoxTheme.color(hex: "#ffb300")).frame(width: 4, height: 4).padding(.bottom, 2) }
        }
        .overlay(alignment: .bottomTrailing) {
            if let f = fortune {
                let (sym, c) = fortuneMark(f)
                Text(sym).font(.system(size: 6.5, weight: .black)).foregroundStyle(c).padding(.bottom, 2).padding(.trailing, 3)
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// 档位 → 角标:上上=▲▲、中上=▲、中=—、中下=▼、下下=▼▼
func fortuneMark(_ level: String) -> (String, Color) {
    switch level {
    case "上上": ("▲▲", PBoxTheme.good)
    case "中上": ("▲", PBoxTheme.good)
    case "中下": ("▼", Color(red: 0.88, green: 0.64, blue: 0))
    case "下下": ("▼▼", Color(red: 0.88, green: 0.64, blue: 0))
    default: ("—", PBoxTheme.text3)
    }
}

struct MonthPicker: View {
    @Bindable var model: CalModel
    @Binding var open: Bool

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button { model.viewYear -= 1 } label: { PBoxIcon("chevron.left", size: 16) }.buttonStyle(.plain)
                Text(verbatim: "\(model.viewYear) 年").font(.system(size: 13, weight: .semibold)).frame(width: 80)
                Button { model.viewYear += 1 } label: { PBoxIcon("chevron.right", size: 16) }.buttonStyle(.plain)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(52)), count: 4), spacing: 6) {
                ForEach(1...12, id: \.self) { m in
                    Button("\(m) 月") {
                        model.viewMonth = m
                        model.loadMonth()
                        open = false
                    }
                    .buttonStyle(.bordered)
                    .tint(m == model.viewMonth ? .accentColor : nil)
                    .controlSize(.small)
                }
            }
            Button("回到今天") {
                model.goToday()
                open = false
            }
            .controlSize(.small)
        }
        .padding(14)
        .onDisappear { model.loadMonth() }
    }
}

struct AlmanacView: View {
    let a: AlmanacFull

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(a.ganzhi)日 · \(a.zhixing)日").font(.system(size: 12.5, weight: .semibold))
            Text("\(a.nayin) · \(a.tianshen)(\(a.tianshenType))· 冲\(a.chong)").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            Text("值宿 \(a.xiu)").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            row("宜", a.yi.isEmpty ? "诸事不宜" : a.yi.joined(separator: "、"), .green)
            row("忌", a.ji.isEmpty ? "无" : a.ji.joined(separator: "、"), festRed)
            if let g = a.pengzu.first, !g.isEmpty {
                Text("\(g)　\(a.pengzu.count > 1 ? a.pengzu[1] : "")").font(.system(size: 10)).foregroundStyle(PBoxTheme.text3)
            }
        }
        .padding(12)
        .frame(width: 240, alignment: .leading)
    }

    private func row(_ k: String, _ v: String, _ c: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(k).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18).background(Circle().fill(c))
            Text(v).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 新待办对话框(0.4.x CalendarCard .dialog 版式:252 宽、15 内边距、chip 底输入框、TimeWheel、声音 chip、ghost/primary 按钮)
struct TodoForm: View {
    let model: CalModel
    let days: [Int]
    let onDone: () -> Void
    @State private var title = ""
    @State private var note = ""
    @State private var remind = false
    @State private var hour = 9
    @State private var minute = 0
    @State private var sound = ""
    @FocusState private var focus: Int?
    let sounds: [(String, String)] = [("", "无声"), ("Ping", "Ping"), ("Hero", "Hero"), ("Blow", "Blow")]

    private var canSave: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("新待办 · \(days.count > 1 ? "\(days.count) 天" : model.dateKey(days[0]))")
                .font(.system(size: 12, weight: .bold)).foregroundStyle(PBoxTheme.text2)
                .padding(.bottom, 10)
            field("标题", $title, 0).onSubmit(save)
            field("备注(可选)", $note, 1)
            Toggle(isOn: $remind) { Text("提醒").font(.system(size: 12.5)) }
                .toggleStyle(.checkbox).tint(PBoxTheme.accent)
                .padding(.bottom, 8)
            if remind {
                TimeWheel(hour: $hour, minute: $minute)
                Text("提醒声音").font(.system(size: 12.5)).padding(.bottom, 6)
                HStack(spacing: 5) {
                    ForEach(sounds, id: \.0) { s in
                        SoundChip(label: s.1, on: sound == s.0) {
                            sound = s.0
                            model.previewSound(s.0)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
            HStack(spacing: 8) {
                Spacer()
                DialogButton(label: "取消", primary: false, action: onDone)
                DialogButton(label: "保存", primary: true, action: save).disabled(!canSave).opacity(canSave ? 1 : 0.45)
            }
        }
        .padding(15)
        .frame(width: 252)
        .onAppear { focus = 0 }
    }

    private func field(_ ph: String, _ text: Binding<String>, _ tag: Int) -> some View {
        TextField(ph, text: text)
            .textFieldStyle(.plain).font(.system(size: 13))
            .focused($focus, equals: tag)
            .padding(.vertical, 8).padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 8).fill(PBoxTheme.chip))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focus == tag ? PBoxTheme.accent : PBoxTheme.cardBorder, lineWidth: focus == tag ? 1 : 0.5))
            .padding(.bottom, 8)
    }

    private func save() {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        model.addTodo(days: days, title: t, note: note, remindMin: remind ? hour * 60 + minute : -1, sound: remind ? sound : "")
        onDone()
    }
}

/// 0.4.x .schip:11.5px text-2 chip 底,选中 = accent 16% 底 + accent 边 + 粗体
private struct SoundChip: View {
    let label: String
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 11.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? PBoxTheme.accent : PBoxTheme.text2)
                .padding(.vertical, 4).padding(.horizontal, 9)
                .background(RoundedRectangle(cornerRadius: 7).fill(on ? PBoxTheme.accent.opacity(0.16) : hover ? PBoxTheme.hover : PBoxTheme.chip))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? PBoxTheme.accent : .clear, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: on)
    }
}

/// 0.4.x .dacts:ghost(text-2,悬停 hover 底)/ primary(accent 底白字 600)
private struct DialogButton: View {
    let label: String
    let primary: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 12.5, weight: primary ? .semibold : .regular))
                .foregroundStyle(primary ? Color.white : PBoxTheme.text2)
                .padding(.vertical, 7).padding(.horizontal, primary ? 16 : 13)
                .background(RoundedRectangle(cornerRadius: 8).fill(primary ? PBoxTheme.accent : hover ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .keyboardShortcut(primary ? .defaultAction : .cancelAction)
    }
}

/// 时间滚轮(0.4.x TimeWheel.svelte):两列 48 宽、行高 30、可视 3 行,中间 chip 色圆角带,上下渐隐;
/// 滚动吸附到行,点某行平滑滚到中间。中间行 = text 粗体,其余 text-3,16px 等宽数字。
struct TimeWheel: View {
    @Binding var hour: Int
    @Binding var minute: Int
    static let item: CGFloat = 30

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(PBoxTheme.chip)
                .frame(height: Self.item)
                .padding(.horizontal, 26)
            HStack(spacing: 2) {
                WheelColumn(count: 24, value: $hour)
                Text(":").font(.system(size: 16, weight: .bold)).foregroundStyle(PBoxTheme.text2).padding(.bottom, 1)
                WheelColumn(count: 60, value: $minute)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.item * 3)
    }
}

private struct WheelColumn: View {
    let count: Int
    @Binding var value: Int
    @State private var pos: Int?

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { i in
                    Button {
                        withAnimation(.easeOut(duration: 0.25)) { pos = i }
                    } label: {
                        Text(String(format: "%02d", i))
                            .font(.system(size: 16, weight: i == value ? .bold : .regular).monospacedDigit())
                            .foregroundStyle(i == value ? Color.primary : PBoxTheme.text3)
                            .frame(width: 48, height: TimeWheel.item)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(i)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.vertical, TimeWheel.item, for: .scrollContent)
        .scrollPosition(id: $pos, anchor: .center)
        .frame(width: 48, height: TimeWheel.item * 3)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3),
                                     .init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
        .onAppear { pos = value }
        .onChange(of: pos) { _, p in
            if let p { value = max(0, min(count - 1, p)) }
        }
    }
}

/// 抽签结果(0.4.x .fdlg 版式:签筒图标、档位彩字、吉凶、楷体签文 + 悬停复制、日期、整宽「好」)
struct FortuneView: View {
    let result: FortuneResult
    let onClose: () -> Void
    @State private var copied = false
    @State private var hoverPoem = false

    var body: some View {
        let (sym, c) = fortuneMark(result.level)
        let levelColor = ["上上", "中上"].contains(result.level) ? PBoxTheme.good : ["中下", "下下"].contains(result.level) ? Color(red: 224 / 255, green: 164 / 255, blue: 0) : Color.primary
        VStack(spacing: 0) {
            PBoxIcon("sticks", size: 34).foregroundStyle(PBoxTheme.accent).padding(.bottom, 8)
            HStack(spacing: 8) {
                Text(sym).font(.system(size: 15, weight: .black)).tracking(-2).foregroundStyle(c)
                Text(["上上": "上上签", "中上": "中上签", "中": "中签", "中下": "中下签", "下下": "下下签"][result.level] ?? result.level)
                    .font(.system(size: 20, weight: .heavy)).foregroundStyle(levelColor)
            }
            Text(result.jiXiong).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2).multilineTextAlignment(.center)
                .padding(.top, 8).padding(.bottom, 12)
            Text(result.qianWen)
                .font(.custom("STKaiti", size: 14.5)).tracking(0.5).lineSpacing(10).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 12).padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PBoxTheme.chip))
                .overlay(alignment: .topTrailing) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.qianWen, forType: .string)
                        copied = true
                    } label: {
                        PBoxIcon(copied ? "checkmark" : "doc.on.doc", size: 15)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 7).fill(PBoxTheme.cardBG))
                    }
                    .buttonStyle(.plain).foregroundStyle(copied ? PBoxTheme.accent : PBoxTheme.text3)
                    .padding(5).help("复制签文")
                    .opacity(hoverPoem || copied ? 1 : 0)
                }
                .onHover { hoverPoem = $0 }
            Text("\(result.date) · 每日一签,抽定不改").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
                .padding(.top, 12).padding(.bottom, 14)
            Button(action: onClose) {
                Text("好").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PBoxTheme.accent))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 18)
        .frame(width: 290)
    }
}

// MARK: - 设置页

struct CalendarSettings: View {
    let model: CalModel

    var body: some View {
        PBoxSettingsGroup {
            PBoxSettingRow("每日抽签", "诸葛神算 · 离线 · 每天一签,抽定不改;开启后卡片标题栏出现抽签按钮") {
                Toggle("", isOn: Binding(get: { model.fortuneEnabled }, set: { model.setFortuneEnabled($0) })).toggleStyle(.switch).labelsHidden()
            }
        }
        PBoxSettingsGroup {
            Text("待办").font(.system(size: 13, weight: .medium))
            if model.allTodos.isEmpty {
                Text("还没有待办。在卡片里右键日期即可添加。").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            } else {
                ForEach(model.allTodos.prefix(100)) { t in
                    HStack {
                        Toggle("", isOn: Binding(get: { t.done }, set: { model.setDone(t.id, $0) })).toggleStyle(.checkbox).labelsHidden()
                        VStack(alignment: .leading, spacing: 1) {
                            Text(t.title).strikethrough(t.done).foregroundStyle(t.done ? .secondary : .primary)
                            Text(t.date + (t.remindMin >= 0 ? String(format: " %02d:%02d", t.remindMin / 60, t.remindMin % 60) : "") + (t.note.isEmpty ? "" : " · \(t.note)"))
                                .font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text2)
                        }
                        Spacer()
                        Button { model.deleteTodo(t.id) } label: { PBoxIcon("trash", size: 16) }.buttonStyle(.borderless)
                    }
                    .font(.system(size: 12))
                }
            }
        }
        .task {
            model.loadAllTodos()
        }
        Text("黄历宜忌依传统历法推算,仅供娱乐参考。").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
    }
}
