import AppKit
import BaoheCore
import PBoxKit
import PBoxProto
import SwiftUI

/// 面板布局器 = 一比一可直接编辑的面板复刻(0.4.x `PlacementPicker.svelte`)。
/// 所有操作直写 `settings.cards`,真面板实时同步,所见即所得。
/// - `compose`:向导 / 外观页用,`pool` 为可用模块全集,从零组装整个面板;
/// - `single`:市场新装后用,只摆放这一个模块(其余原样展示、不可动,新模块高亮)。
struct PlacementPicker: View {
    enum Mode { case compose, single }

    let mode: Mode
    let pool: [String]
    let settings: SettingsStore
    let registry: ModuleRegistry
    var showHotkeys = true
    var confirmLabel: String? = "完成"
    var onDone: () -> Void = {}

    @State private var popover: Pop?
    @State private var dragId: String?
    @State private var liveOrder: [String]?
    @State private var dragMids: [CGFloat] = []
    @State private var cardMids: [String: CGFloat] = [:]
    @State private var crossed: [String: String] = [:]
    @State private var cardPopUp = true

    enum Pop { case slot, card }

    private var singleId: String? { mode == .single ? pool.first : nil }
    private var candidates: [String] { mode == .single ? Array(pool.prefix(1)) : pool }
    private var cards: [CardPref] { settings.settings.cards }
    private var cardIds: [String] { cards.filter { $0.visible && !$0.disabled }.map(\.id) }
    private var widgetIds: [String] { Array(cards.filter { !$0.disabled && $0.widget }.map(\.id).prefix(3)) }
    private var displayCardIds: [String] { dragId != nil ? (liveOrder ?? cardIds) : cardIds }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let id = singleId {
                Text("选择「\(name(id))」的展示位置(可多选)").font(.system(size: 12, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
            }
            HStack {
                Spacer(minLength: 0)
                panelReplica
                Spacer(minLength: 0)
            }
            if showHotkeys { hotkeySection }
            if let confirmLabel {
                HStack {
                    Spacer()
                    Button(action: onDone) {
                        Text(confirmLabel).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 22).frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.accent))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    // MARK: 面板复刻

    private var panelReplica: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: 9) {
                if displayCardIds.isEmpty {
                    Text("面板还是空的,从下面开始组装").font(.system(size: 11)).foregroundStyle(PBoxTheme.text3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(EdgeInsets(top: 10, leading: 4, bottom: 2, trailing: 4))
                }
                ForEach(displayCardIds, id: \.self) { id in
                    editCard(id)
                        .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named("picker")).midY }) { cardMids[id] = $0 }
                        .zIndex(dragId == id ? 1 : 0)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                }
                addCardRow
            }
            .padding(EdgeInsets(top: 4, leading: 12, bottom: 14, trailing: 12))
            .frame(minHeight: 60)
            .coordinateSpace(.named("picker"))
            .pboxAnimation(PBoxMotion.spring(0.26), value: displayCardIds)
        }
        .frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 22, y: 18)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Text("宝").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                    LinearGradient(colors: [Color(red: 1, green: 138 / 255, blue: 61 / 255), Color(red: 1, green: 94 / 255, blue: 58 / 255)], startPoint: .topLeading, endPoint: .bottomTrailing)))
            Text("宝盒").font(.system(size: 14, weight: .bold)).tracking(0.3)
            Spacer()
            HStack(spacing: 1) {
                ForEach(0..<max(0, 3 - widgetIds.count), id: \.self) { _ in
                    DashedSlot { toggle(.slot) }
                }
                ForEach(widgetIds, id: \.self) { id in
                    WidgetSlot(symbol: id == "screenshot" ? "scissors" : symbol(id), tint: tint(id), fresh: id == singleId, removable: editable(id)) {
                        PBoxMotion.animate { setWidget(id, false) }
                    }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
                PBoxIcon("settings", size: 17).foregroundStyle(PBoxTheme.text3).frame(width: 30, height: 30).help("固定项")
                PBoxIcon("power", size: 16).foregroundStyle(PBoxTheme.text3).frame(width: 30, height: 30).help("固定项")
            }
            .pboxAnimation(PBoxMotion.spring(0.32), value: widgetIds)
            .popover(isPresented: popBinding(.slot), arrowEdge: .bottom) {
                candidateList(pool: candidates.filter { id in canWidget(id) && cards.first(where: { $0.id == id })?.widget != true }, empty: "没有可添加为小图标的模块") { id in
                    PBoxMotion.animate(PBoxMotion.spring(0.32)) { setWidget(id, true) }
                    popover = nil
                }
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 8, trailing: 12))
    }

    private func editCard(_ id: String) -> some View {
        let lifted = dragId == id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                PBoxIcon(symbol(id), size: 13, stroke: 1.8).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint(id)))
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                HStack(spacing: 3) {
                    Text(name(id)).font(.system(size: 12.5, weight: .semibold))
                    PBoxIcon("chevron", size: 14).foregroundStyle(PBoxTheme.text3).rotationEffect(.degrees(90))
                }
                Spacer()
                if editable(id) {
                    HoverRemoveButton { PBoxMotion.animate(PBoxMotion.spring(0.26)) { setCard(id, false) } }
                }
            }
            .frame(height: 33)
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(PBoxTheme.chip).frame(width: 316 * 0.72 - 22, height: 6)
                Capsule().fill(PBoxTheme.chip).frame(width: 316 * 0.46 - 22, height: 6)
            }
            .padding(.bottom, 10)
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).fill(PBoxTheme.cardBG))
        .overlay(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).strokeBorder(
            id == singleId ? PBoxTheme.accent.opacity(0.5) : PBoxTheme.cardBorder, lineWidth: id == singleId ? 1 : 0.5))
        .shadow(color: .black.opacity(lifted ? 0.25 : 0.05), radius: lifted ? 11 : 1, y: lifted ? 12 : 1)
        .scaleEffect(lifted ? 1.02 : 1)
        .contentShape(Rectangle())
        .gesture(editable(id) ? dragGesture(id) : nil)
        .onHover { inside in
            guard editable(id) else { return }
            if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
        }
        .accessibilityLabel(name(id) + (editable(id) ? "(拖动排序)" : ""))
    }

    private var addCardRow: some View {
        Button { toggle(.card) } label: {
            DashedRow()
        }
        .buttonStyle(.plain)
        .popover(isPresented: popBinding(.card), arrowEdge: .top) {
            candidateList(pool: candidates.filter { id in canCard(id) && cards.first(where: { $0.id == id })?.visible != true }, empty: "没有可添加为卡片的模块") { id in
                PBoxMotion.animate(PBoxMotion.spring(0.32)) { setCard(id, true) }
                popover = nil
            }
        }
    }

    private func candidateList(pool: [String], empty: String, pick: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if pool.isEmpty {
                Text(empty).font(.system(size: 11.5)).foregroundStyle(PBoxTheme.text3).padding(.vertical, 12).padding(.horizontal, 10)
            }
            ForEach(pool, id: \.self) { id in
                CandidateRow(name: name(id), symbol: symbol(id), tint: tint(id)) { pick(id) }
            }
        }
        .padding(5)
        .frame(minWidth: 168)
    }

    // MARK: 快捷键区

    private var hotkeyRows: [String] {
        if let s = singleId { return hasPrimary(s) ? [s] : [] }
        return pool.filter(hasPrimary)
    }

    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("快捷键").font(.system(size: 10.5, weight: .bold)).foregroundStyle(PBoxTheme.text3).padding(.horizontal, 2)
            VStack(spacing: 0) {
                if mode == .compose {
                    hotkeyRow(key: "panel", label: "呼出面板", icon: AnyView(
                        Text("宝").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).frame(width: 22, height: 22)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 1, green: 110 / 255, blue: 60 / 255)))))
                }
                ForEach(Array(hotkeyRows.enumerated()), id: \.element) { i, id in
                    hotkeyRow(key: hkKey(id), label: name(id), icon: AnyView(
                        PBoxIcon(symbol(id), size: 13).foregroundStyle(tint(id)).frame(width: 22, height: 22)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint(id).opacity(0.16)))))
                        .overlay(alignment: .top) { if i > 0 || mode == .compose { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) } }
                }
                if mode == .single && hotkeyRows.isEmpty {
                    Text("该模块无快捷键操作").font(.system(size: 11.5)).foregroundStyle(PBoxTheme.text3).padding(12)
                }
            }
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(PBoxTheme.cardBG))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
        }
    }

    private func hotkeyRow(key: String, label: String, icon: AnyView) -> some View {
        let isCrossed = crossed[key] != nil
        let binding = Binding<String>(
            get: { settings.settings.hotkeys[key] ?? "" },
            set: { v in settings.update { $0.hotkeys[key] = v } })
        return HStack(spacing: 10) {
            icon
            Text(label).font(.system(size: 12.5, weight: .medium)).strikethrough(isCrossed).foregroundStyle(isCrossed ? PBoxTheme.text3 : .primary)
            Spacer()
            HotkeyRecorderView(value: binding).opacity(isCrossed ? 0.4 : 1).disabled(isCrossed)
            Button {
                if let old = crossed[key] {
                    settings.update { $0.hotkeys[key] = old }
                    crossed[key] = nil
                } else {
                    crossed[key] = settings.settings.hotkeys[key] ?? ""
                    settings.update { $0.hotkeys[key] = "" }
                }
            } label: {
                PBoxIcon(isCrossed ? "undo" : "x", size: isCrossed ? 11 : 10).foregroundStyle(PBoxTheme.text3)
                    .frame(width: 20, height: 20).background(Circle().fill(PBoxTheme.chip))
            }
            .buttonStyle(.plain)
            .help(isCrossed ? "恢复快捷键" : "不设置快捷键(可恢复)")
        }
        .padding(.vertical, 8)
    }

    // MARK: 拖动排序(与真面板同手法:按下瞬间快照中线,拖动中不读几何)

    private func dragGesture(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("picker"))
            .onChanged { g in
                if dragId == nil {
                    let order = cardIds
                    dragMids = order.map { cardMids[$0] ?? 0 }
                    liveOrder = order
                    PBoxMotion.animate { dragId = id }
                }
                guard var order = liveOrder, let from = order.firstIndex(of: id) else { return }
                var to = from
                for (i, mid) in dragMids.enumerated() {
                    to = i
                    if g.location.y < mid { break }
                }
                if to != from {
                    order.insert(order.remove(at: from), at: to)
                    liveOrder = order
                }
            }
            .onEnded { _ in
                if let order = liveOrder { applyCardOrder(order) }
                PBoxMotion.animate {
                    dragId = nil
                    liveOrder = nil
                }
            }
    }

    // MARK: settings 读写

    private func ensure(_ id: String, in s: inout BaoheCore.Settings) -> Int {
        if let i = s.cards.firstIndex(where: { $0.id == id }) { return i }
        s.cards.append(CardPref(id: id))
        return s.cards.count - 1
    }

    private func setCard(_ id: String, _ on: Bool) {
        settings.update { s in
            let i = ensure(id, in: &s)
            s.cards[i].visible = on
            if on {
                s.cards[i].disabled = false
                // 新卡片排到末尾,与「添加卡片」入口位置一致
                let c = s.cards.remove(at: i)
                s.cards.append(c)
            }
        }
    }

    private func setWidget(_ id: String, _ on: Bool) {
        settings.update { s in
            if on && s.cards.filter({ !$0.disabled && $0.widget }).count >= 3 { return }
            let i = ensure(id, in: &s)
            s.cards[i].widget = on
            if on { s.cards[i].disabled = false }
        }
    }

    private func applyCardOrder(_ order: [String]) {
        settings.update { s in
            let byId = Dictionary(s.cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var k = 0
            for i in s.cards.indices where s.cards[i].visible && !s.cards[i].disabled && k < order.count {
                if let c = byId[order[k]] { s.cards[i] = c }
                k += 1
            }
        }
    }

    private func toggle(_ p: Pop) { popover = popover == p ? nil : p }

    private func popBinding(_ p: Pop) -> Binding<Bool> {
        Binding(get: { popover == p }, set: { if !$0, popover == p { popover = nil } })
    }

    // MARK: 元数据(查不到要有兜底,lessons #1)

    private func manifest(_ id: String) -> ModuleManifest? { registry.module(id)?.manifest }
    private func name(_ id: String) -> String { manifest(id)?.name ?? ModuleMeta.lookup(id).name }
    private func symbol(_ id: String) -> String { manifest(id)?.symbol ?? ModuleMeta.lookup(id).symbol }
    private func tint(_ id: String) -> Color { manifest(id).map { PBoxTheme.color(hex: $0.tint) } ?? ModuleMeta.lookup(id).tint }
    private func canCard(_ id: String) -> Bool { manifest(id).map { $0.panel?.card != nil } ?? true }
    private func hasPrimary(_ id: String) -> Bool { manifest(id)?.hotkeys.contains(where: \.primary) ?? false }
    private func canWidget(_ id: String) -> Bool { manifest(id).map { $0.panel?.widget != nil || $0.hotkeys.contains(where: \.primary) } ?? false }
    private func hkKey(_ id: String) -> String {
        manifest(id)?.hotkeys.first(where: \.primary).map { "\(id).\($0.action)" } ?? id
    }
    private func editable(_ id: String) -> Bool { mode == .compose || id == singleId }
}

// MARK: - 小部件

/// 虚线空槽(30×30,悬停变主色)
private struct DashedSlot: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            PBoxIcon("plus", size: 13)
                .foregroundStyle(hover ? PBoxTheme.accent : PBoxTheme.text3)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? PBoxTheme.accent.opacity(0.08) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(
                    hover ? PBoxTheme.accent.opacity(0.55) : Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5])))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("添加小图标")
        .onHover { hover = $0 }
        .pboxAnimation(PBoxMotion.quick, value: hover)
    }
}

/// 已占用小图标槽:悬停出右上角红色 ✕
private struct WidgetSlot: View {
    let symbol: String
    let tint: Color
    let fresh: Bool
    let removable: Bool
    let remove: () -> Void
    @State private var hover = false
    var body: some View {
        PBoxIcon(symbol, size: 17).foregroundStyle(tint)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? PBoxTheme.hover : .clear))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(fresh ? PBoxTheme.accent.opacity(0.6) : .clear, lineWidth: 1.5))
            .overlay(alignment: .topTrailing) {
                if removable && hover {
                    Button(action: remove) {
                        PBoxIcon("x", size: 8, stroke: 2.4).foregroundStyle(.white)
                            .frame(width: 14, height: 14).background(Circle().fill(PBoxTheme.bad))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 4, y: -4)
                    .help("移除小图标")
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .onHover { hover = $0 }
            .pboxAnimation(PBoxMotion.quick, value: hover)
    }
}

/// 卡片右上角移除按钮:卡片悬停才显示(由父视图 hover 控制透明度太繁琐,这里自带 hover 区)
private struct HoverRemoveButton: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            PBoxIcon("x", size: 13).foregroundStyle(hover ? PBoxTheme.bad : PBoxTheme.text3)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? PBoxTheme.bad.opacity(0.14) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("移除卡片")
        .onHover { hover = $0 }
    }
}

/// 虚线「添加卡片」行
private struct DashedRow: View {
    @State private var hover = false
    var body: some View {
        HStack(spacing: 6) {
            PBoxIcon("plus", size: 13)
            Text("添加卡片").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(hover ? PBoxTheme.accent : PBoxTheme.text3)
        .frame(maxWidth: .infinity).frame(height: 34)
        .background(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).fill(hover ? PBoxTheme.accent.opacity(0.07) : .clear))
        .overlay(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).strokeBorder(
            hover ? PBoxTheme.accent.opacity(0.55) : Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .pboxAnimation(PBoxMotion.quick, value: hover)
    }
}

/// 弹层里的候选模块行
private struct CandidateRow: View {
    let name: String
    let symbol: String
    let tint: Color
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                PBoxIcon(symbol, size: 14).foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.16)))
                Text(name).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? PBoxTheme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
