import BaoheCore
import PBoxKit
import PBoxProto
import SwiftUI

/// 面板顶部/底部的提示状态。
@MainActor
@Observable
final class PanelStatus {
    /// 菜单栏图标被刘海/系统藏起来了
    var statusItemHidden = false
    /// 面板底部一次性提示(模块错误、联动结果等)
    var toast: String?
    /// 有新版壳可装(头部绿色更新点);`updating` = 正在下载(变红上下浮动)
    var updateVersion: String?
    var updating = false
}

/// 面板对外动作(由 AppEnvironment 注入,视图不直接持有控制器)。
@MainActor
struct PanelActions {
    var openSettings: () -> Void
    var quit: () -> Void
    var contentHeightChanged: (CGFloat) -> Void
    var installUpdate: () -> Void = {}
}

/// 面板内容。数据全部来自 Swift 模型层(SettingsStore / ModuleHost),视图随时可重建——
/// 唤醒后重绘不依赖「推一次就丢」的事件(lessons #3)。
struct PanelRootView: View {
    let settings: SettingsStore
    let modules: ModuleHost
    let status: PanelStatus
    let actions: PanelActions
    @State private var quitArmed = false
    // 拖拽排序:按下瞬间快照各卡中线(0.4.x 同法,拖动中不读几何)
    @State private var dragId: String?
    @State private var liveOrder: [String]?
    @State private var dragMids: [CGFloat] = []
    @State private var cardMids: [String: CGFloat] = [:]

    private var cards: [CardPref] {
        // 没有卡片内容的模块(截图、暂存柜这类只有快捷动作/浮窗的)不占空卡片,它们在顶栏小图标里
        settings.settings.cards.filter { $0.visible && !$0.disabled && !(modules.uiLoaded.contains($0.id) && modules.cardView($0.id) == nil) }
    }

    private var widgets: [CardPref] {
        Array(settings.settings.cards.filter { $0.widget && !$0.disabled && modules.isInstalled($0.id) }.prefix(3))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 9) {
                    if status.statusItemHidden { hiddenIconBanner }
                    if cards.isEmpty {
                        emptyState
                    } else {
                        ForEach(displayedCards, id: \.id) { card in
                            ModuleCardFrame(
                                card: card, settings: settings, modules: modules,
                                dragging: dragId == card.id,
                                onToggleCollapse: { toggleCollapse(card.id) },
                                grip: gripGesture(card.id)
                            )
                            .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named("cards")).midY }) { cardMids[card.id] = $0 }
                            .zIndex(dragId == card.id ? 1 : 0)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 14)
                .coordinateSpace(.named("cards"))
                .pboxAnimation(PBoxMotion.spring(), value: liveOrder)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in
                    actions.contentHeightChanged(h + 48)
                }
            }
            .scrollIndicators(.never)
        }
        .overlay(alignment: .bottom) { toastView }
        .background(PBoxTheme.panelTint)  // 0.4.x:HUD 毛玻璃 + 极淡叠色,桌面颜色透得出来
    }

    private var header: some View {
        HStack(spacing: 7) {
            // 品牌 logo:橙色渐变圆角方块 +「宝」(0.4.x 同款)
            Text("宝").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                        LinearGradient(
                            colors: [Color(red: 1, green: 138 / 255, blue: 61 / 255), Color(red: 1, green: 94 / 255, blue: 58 / 255)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)))
                .shadow(color: Color(red: 1, green: 94 / 255, blue: 58 / 255).opacity(0.4), radius: 2, y: 1)
            Text("宝盒").font(.system(size: 14, weight: .bold)).tracking(0.3)
            if let v = status.updateVersion { UpdateDot(version: v, loading: status.updating, action: actions.installUpdate) }
            Spacer()
            HStack(spacing: 1) {
                ForEach(widgets, id: \.id) { w in
                    if let v = modules.widgetView(w.id) {
                        v.frame(maxHeight: 26)
                    } else if let m = modules.registry.module(w.id) {
                        HeaderButton(symbol: m.manifest.id == "screenshot" ? "scissors" : m.manifest.symbol, help: m.manifest.name) {
                            modules.ui(w.id)?.handle(.hotkey(m.manifest.hotkeys.first(where: \.primary)?.action ?? "primary"))
                        }
                    }
                }
                HeaderButton(symbol: "settings", help: "设置") { actions.openSettings() }
                HeaderButton(symbol: "power", help: quitArmed ? "再次点击退出" : "退出", size: 16, danger: true, armed: quitArmed) {
                    if quitArmed {
                        actions.quit()
                    } else {
                        quitArmed = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.2))
                            quitArmed = false
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var hiddenIconBanner: some View {
        let hotkey = settings.settings.hotkeys["panel"] ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            PBoxLabel("菜单栏图标被刘海挡住了", icon: "exclamationmark.triangle.fill", size: 14)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.orange)
            Text("菜单栏图标太多时,系统会把放不下的图标排到刘海后面。按住 ⌘ 拖动菜单栏图标可以调整顺序,或减少其他图标。")
                .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            Text(hotkey.isEmpty ? "建议在 设置 → 快捷键 里给「打开面板」设一个快捷键。" : "也可以随时按 \(Accelerator(hotkey)?.displayString ?? hotkey) 打开面板。")
                .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    /// 面板底部胶囊提示(0.4.x 只打到 console;这里做成真提示),3s 后淡出,换文案重新计时
    @ViewBuilder
    private var toastView: some View {
        ZStack {
            if let toast = status.toast {
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    .padding(.horizontal, 24).padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(3))
                        PBoxMotion.animate(PBoxMotion.spring(0.26)) { status.toast = nil }
                    }
            }
        }
        .pboxAnimation(PBoxMotion.spring(0.3), value: status.toast)
    }

    /// 0.4.x:模块都装了但卡片全隐藏 →「所有卡片已隐藏 · 前往设置开启」;一个模块都没有 → 引导去装
    private var emptyState: some View {
        let anyCard = !settings.settings.cards.filter { !$0.disabled }.isEmpty
        return VStack(spacing: 8) {
            PBoxIcon(anyCard ? "eye" : "square.grid.2x2", size: 26)
            Text(anyCard ? "所有卡片已隐藏" : "面板还是空的").font(.system(size: 12))
            Button(anyCard ? "前往设置开启" : "去设置里添加模块") { actions.openSettings() }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(PBoxTheme.accent)
        }
        .foregroundStyle(PBoxTheme.text3)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: 拖拽排序

    private var displayedCards: [CardPref] {
        guard let liveOrder, dragId != nil else { return cards }
        let byId = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return liveOrder.compactMap { byId[$0] }
    }

    private func gripGesture(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("cards"))
            .onChanged { g in
                if dragId == nil {
                    let order = cards.map(\.id)
                    dragMids = order.map { cardMids[$0] ?? 0 }
                    liveOrder = order
                    PBoxMotion.animate(PBoxMotion.spring()) { dragId = id }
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
                if let order = liveOrder { applyVisibleOrder(order) }
                PBoxMotion.animate(PBoxMotion.spring()) {
                    dragId = nil
                    liveOrder = nil
                }
            }
    }

    /// 写回 settings.cards:只在「显示中的卡片」占的槽位里换序,隐藏/停用的卡原地不动(0.4.x `applyVisibleOrder`)
    private func applyVisibleOrder(_ order: [String]) {
        let shown = Set(order)
        settings.update { s in
            let byId = Dictionary(s.cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var k = 0
            for i in s.cards.indices where shown.contains(s.cards[i].id) && k < order.count {
                if let c = byId[order[k]] { s.cards[i] = c }
                k += 1
            }
        }
    }

    private func toggleCollapse(_ id: String) {
        PBoxMotion.animate(PBoxMotion.collapse) {
            settings.update { s in
                if let i = s.cards.firstIndex(where: { $0.id == id }) { s.cards[i].collapsed.toggle() }
            }
        }
    }
}

/// 卡片外框:标题、头部按钮由壳按 manifest 统一绘制;内容是模块 UI 的 makeCard()。
struct ModuleCardFrame<Grip: Gesture>: View {
    let card: CardPref
    let settings: SettingsStore
    let modules: ModuleHost
    var dragging = false
    let onToggleCollapse: () -> Void
    let grip: Grip
    @State private var hover = false
    @State private var pulses: [String: Int] = [:]

    var body: some View {
        let installed = modules.registry.module(card.id)
        let manifest = installed?.manifest
        let meta = ModuleMeta.lookup(card.id)
        let tint = manifest.map { PBoxTheme.color(hex: $0.tint) } ?? meta.tint
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                // 彩色圆角图标块 + 白色线条图标(0.4.x 同款)
                PBoxIcon(manifest?.symbol ?? meta.symbol, size: 13, stroke: 1.8)
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint))
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                Button(action: onToggleCollapse) {
                    HStack(spacing: 3) {
                        Text(manifest?.name ?? meta.name).font(.system(size: 12.5, weight: .semibold)).tracking(0.1)
                        PBoxIcon("chevron", size: 14)
                            .foregroundStyle(PBoxTheme.text3)
                            .rotationEffect(.degrees(card.collapsed ? 0 : 90))
                            .pboxAnimation(PBoxMotion.spring(), value: card.collapsed)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if installed?.verified == false {
                    Text("未验证").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(PBoxTheme.bad))
                        .help("开发者模式载入的模块,未经官方签名,与宝盒同等权限")
                }
                stateBadge
                Spacer()
                // 头部按钮悬停才出现(0.4.x 同款,平时卡片干净);打开状态的开关常显
                HStack(spacing: 2) {
                    ForEach(manifest?.panel?.card?.actions ?? [], id: \.id) { action in
                        if let m = manifest { actionButton(action, manifest: m) }
                    }
                    PBoxIcon("grip", size: 15)
                        .foregroundStyle(PBoxTheme.text3)
                        .frame(width: 19, height: 24)
                        .contentShape(Rectangle())
                        .help("拖动排序")
                        .onHover { inside in if inside { NSCursor.openHand.push() } else { NSCursor.pop() } }
                        .gesture(grip)
                        .opacity(hover || dragging ? 1 : 0)
                    CardIconButton(symbol: "eyeOff", help: "隐藏此卡片(可在 设置 → 已装模块 里恢复)") { hideCard() }
                        .opacity(hover ? 1 : 0)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 33)
            if !card.collapsed {
                content(installed)
                    .padding(.horizontal, 11)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous))
        .background(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).fill(PBoxTheme.cardBG))
        .overlay(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(dragging ? 0.25 : 0.05), radius: dragging ? 11 : 1, y: dragging ? 12 : 1)
        .scaleEffect(dragging ? 1.02 : 1)
        .onHover { hover = $0 }
        .pboxAnimation(PBoxMotion.quick, value: hover)
    }

    /// 头部按钮按下:脉冲一次(0.4.x `pulse()`)
    private func pulse(_ id: String) { pulses[id, default: 0] += 1 }

    private func hideCard() {
        settings.update { s in
            if let i = s.cards.firstIndex(where: { $0.id == card.id }) { s.cards[i].visible = false }
        }
    }

    @ViewBuilder
    private var stateBadge: some View {
        let st = modules.status(card.id)
        if st.state == .crashed {
            PBoxIcon("exclamationmark.triangle.fill", size: 13).font(.system(size: 10)).foregroundStyle(.orange)
                .help(st.message ?? "模块已崩溃")
        }
    }

    @ViewBuilder
    private func content(_ installed: InstalledModule?) -> some View {
        if installed == nil {
            PBoxPlaceholder("原生版即将到来", symbol: "hammer")
        } else if let view = modules.cardView(card.id) {
            view
        } else if modules.uiLoaded.contains(card.id) {
            EmptyView()
        } else {
            PBoxPlaceholder("界面加载失败(详见日志)", symbol: "exclamationmark.triangle")
        }
    }

    @ViewBuilder
    private func actionButton(_ a: ModuleManifest.CardAction, manifest m: ModuleManifest) -> some View {
        let show = a.showWhen.map { settings.settings.moduleBool(m.id, $0, default: false) } ?? true
        if show {
            if a.handler.hasPrefix("toggle:") {
                let key = String(a.handler.dropFirst(7))
                let on = settings.settings.moduleBool(m.id, key, default: false)
                CardIconButton(symbol: on ? (a.onSymbol ?? a.symbol) : a.symbol, help: on ? (a.onLabel ?? a.label) : a.label, tint: on ? PBoxTheme.accent : nil, on: on) {
                    pulse(a.id)
                    try? modules.patchOwnSettings(module: m.id, patch: JSONEncoder().encode([key: !on]))
                }
                .pboxPulse(trigger: pulses[a.id] ?? 0)
                .opacity(hover || on ? 1 : 0)
            } else if a.handler.hasPrefix("win:") {
                CardIconButton(symbol: a.symbol, help: a.label) {
                    pulse(a.id)
                    modules.windows.op(module: m.id, name: String(a.handler.dropFirst(4)), op: .toggle)
                }
                .pboxPulse(trigger: pulses[a.id] ?? 0)
                .opacity(hover ? 1 : 0)
            } else {
                CardIconButton(symbol: a.symbol, help: a.label) {
                    pulse(a.id)
                    modules.ui(m.id)?.handle(.cardButton(a.id))
                    modules.emitToUI(m.id, "cardAction", (try? JSONEncoder().encode(a.id)) ?? Data())
                }
                .pboxPulse(trigger: pulses[a.id] ?? 0)
                .opacity(hover ? 1 : 0)
            }
        }
    }
}

/// 顶栏工具按钮:30×30、圆角 8、悬停浅底(0.4.x `.tools button`);退出按钮悬停变红,二次确认实底红
struct HeaderButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 17
    var danger = false
    var armed = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            PBoxIcon(symbol, size: size)
                .foregroundStyle(armed ? Color.white : danger && hover ? PBoxTheme.bad : hover ? Color.primary : PBoxTheme.text2)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(
                        armed ? PBoxTheme.bad : danger && hover ? PBoxTheme.bad.opacity(0.16) : hover ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hover = $0 }
        .pboxAnimation(PBoxMotion.quick, value: hover)
    }
}

/// 有新版:18pt 绿色圆点 + ↑;下载中变红 + ↓ 上下浮动 .72s(0.4.x `.update-dot`)
struct UpdateDot: View {
    let version: String
    let loading: Bool
    let action: () -> Void
    @State private var hover = false
    @State private var bob = false

    var body: some View {
        let fill = loading ? Color(red: 1, green: 69 / 255, blue: 58 / 255) : Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
        Button(action: action) {
            PBoxIcon(loading ? "arrowDown" : "arrowUp", size: 9, stroke: 2)
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(fill))
                .overlay(Circle().strokeBorder(fill.opacity(0.38), lineWidth: 1).padding(-1))
                .brightness(hover ? 0.05 : 0)
                .offset(y: loading ? (bob ? 2 : 0) : (hover ? -1 : 0))
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .help(loading ? "正在下载 \(version)…" : "下载更新 \(version)")
        .onHover { hover = $0 }
        .pboxAnimation(.easeOut(duration: 0.14), value: hover)
        .onChange(of: loading, initial: true) { _, on in
            if on && !PBoxMotion.reduced {
                withAnimation(.easeInOut(duration: 0.36).repeatForever(autoreverses: true)) { bob = true }
            } else {
                bob = false
            }
        }
    }
}

/// 卡片头小按钮(24×24)
struct CardIconButton: View {
    let symbol: String
    let help: String
    var tint: Color?
    var on = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            PBoxIcon(symbol, size: 15)
                .foregroundStyle(tint ?? (hover ? PBoxTheme.accent : PBoxTheme.text3))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                    on ? PBoxTheme.accent.opacity(0.13) : hover ? PBoxTheme.hover : .clear))
                .contentShape(Rectangle())
        }
        .pboxPressable()
        .help(help)
        .onHover { hover = $0 }
    }
}
