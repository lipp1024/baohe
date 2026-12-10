import PBoxKit
import AppKit
import BaoheCore
import SwiftUI

/// 面板的显隐与定位。铁律:
/// 1. 显隐只用 orderFront / orderOut,状态以 `isVisible` 为准(弃用 alpha 假隐藏);
/// 2. 先在主线程同步 setFrame 到目标屏,再 orderFront(弃用「异步摆位 + 同步显示」);
/// 3. 目标屏 = 用户点击/光标所在屏,面板完整落在该屏 visibleFrame 内。
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    static let width: CGFloat = 380
    static let minHeight: CGFloat = 200
    static let maxHeight: CGFloat = 600

    let window: PanelWindow
    private let screens: ScreenService
    private let anchorProvider: () -> (rect: CGRect, screen: NSScreen)?
    private var outsideClickMonitor: Any?
    private var lastHiddenAt = Date.distantPast
    private var contentHeight: CGFloat = 320
    /// 本次显示锚定的屏与水平中心(高度变化时保持顶边与锚点不动)
    private var anchor: (screen: DisplayGeometry, button: CGRect)?

    init<Content: View>(screens: ScreenService, anchorProvider: @escaping () -> (rect: CGRect, screen: NSScreen)?, content: Content) {
        self.screens = screens
        self.anchorProvider = anchorProvider
        window = PanelWindow(contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 320))
        super.init()
        let glass = GlassView(cornerRadius: 13, material: .hudWindow)  // 与 0.4.x 同材质
        let host = NSHostingView(rootView: content)
        host.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            host.topAnchor.constraint(equalTo: glass.topAnchor),
            host.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])
        window.contentView = glass
        hostView = host
        window.delegate = self
        window.onCancel = { [weak self] in self?.hide(reason: "esc") }
    }

    private var hostView: NSView?

    var isShown: Bool { window.isVisible }

    #if DEBUG
        /// 自检「毛玻璃实验室」:换面板底材质,对比实拍
        func setBackdrop(_ kind: String) {
            guard let host = hostView else { return }
            host.removeFromSuperview()
            host.translatesAutoresizingMaskIntoConstraints = false
            func pin(_ v: NSView, in c: NSView) {
                NSLayoutConstraint.activate([
                    v.leadingAnchor.constraint(equalTo: c.leadingAnchor), v.trailingAnchor.constraint(equalTo: c.trailingAnchor),
                    v.topAnchor.constraint(equalTo: c.topAnchor), v.bottomAnchor.constraint(equalTo: c.bottomAnchor),
                ])
            }
            if kind.hasPrefix("glass"), #available(macOS 26, *) {
                let g = NSGlassEffectView()
                g.cornerRadius = 13
                g.style = kind == "glassClear" ? .clear : .regular
                let wrap = NSView()
                wrap.addSubview(host)
                pin(host, in: wrap)
                g.contentView = wrap
                window.contentView = g
                return
            }
            let material: NSVisualEffectView.Material = kind == "under" ? .underWindowBackground : kind == "fullScreen" ? .fullScreenUI : .hudWindow
            let container = NSView()
            let fx = GlassView(cornerRadius: 13, material: material)
            fx.translatesAutoresizingMaskIntoConstraints = false
            if kind == "hudAlpha" { fx.alphaValue = 0.72 }
            container.addSubview(fx)
            pin(fx, in: container)
            container.addSubview(host)
            pin(host, in: container)
            window.contentView = container
        }
    #endif

    /// 托盘左键 / 快捷键。`fromStatusItem`:点在了状态栏按钮上(按点击所在屏定位)。
    func toggle(fromStatusItem: Bool) {
        let target = targetAnchor(fromStatusItem: fromStatusItem)
        if window.isVisible {
            // 面板开在别的屏 → 搬过来(而不是「藏掉一个用户看不见的面板」= 0.4.x 的点了没反应)
            if let current = anchor, current.screen.id != target.screen.id {
                show(at: target)
            } else {
                hide(reason: "toggle")
            }
            return
        }
        // 刚因失焦/外部点击被收起(同一次点击的连带效应),不立刻重开
        if Date().timeIntervalSince(lastHiddenAt) < 0.2 { return }
        show(at: target)
    }

    func show() {
        show(at: targetAnchor(fromStatusItem: false))
    }

    private func show(at target: (screen: DisplayGeometry, button: CGRect)) {
        anchor = target
        window.setFrame(frame(for: target), display: false)
        let fade = !window.isVisible && !PBoxMotion.reduced
        if fade { window.alphaValue = 0 }
        window.orderFrontRegardless()
        window.makeKey()
        window.invalidateShadow()
        installOutsideClickMonitor()
        // 真显隐只靠 orderFront/orderOut(lessons 铁律);这里只是出现时 120ms 淡入,更柔和
        if fade {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = PBoxMotion.caCurve
                window.animator().alphaValue = 1
            }
        } else {
            window.alphaValue = 1
        }
    }

    /// 最近一次收起的原因(自检报告用,定位「面板被意外收起」)
    private(set) var lastHideReason = ""

    func hide(reason: String = "api") {
        guard window.isVisible else { return }
        lastHideReason = reason
        window.orderOut(nil)
        window.alphaValue = 1
        lastHiddenAt = Date()
        removeOutsideClickMonitor()
    }

    /// SwiftUI 内容高度变化:保持顶边不动重新落位。
    func contentHeightChanged(_ h: CGFloat) {
        let clamped = min(max(h, Self.minHeight), Self.maxHeight)
        guard abs(clamped - contentHeight) > 4 else { return }  // 0.4.x:变化 ≤4pt 忽略,防抖
        contentHeight = clamped
        if window.isVisible, let anchor {
            let target = frame(for: anchor)
            if PBoxMotion.reduced {
                window.setFrame(target, display: true)
                window.invalidateShadow()
            } else {
                // 与卡片折叠同一条曲线同步缓动(0.4.x 是瞬切)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.26
                    ctx.timingFunction = PBoxMotion.caCurve
                    window.animator().setFrame(target, display: true)
                } completionHandler: { [weak window] in
                    MainActor.assumeIsolated { window?.invalidateShadow() }
                }
            }
        }
    }

    /// 唤醒 / 屏幕变化:重新取锚点、重新落位、强制重绘。
    func revalidate() {
        guard window.isVisible else { return }
        let target = targetAnchor(fromStatusItem: false, preferring: anchor?.screen)
        anchor = target
        window.setFrame(frame(for: target), display: true)
        window.contentView?.needsLayout = true
        window.contentView?.needsDisplay = true
        window.contentView?.subviews.forEach { $0.needsDisplay = true }
        window.invalidateShadow()
    }

    // MARK: - 定位

    private func frame(for target: (screen: DisplayGeometry, button: CGRect)) -> CGRect {
        PlacementMath.panelFrame(below: target.button, size: CGSize(width: Self.width, height: contentHeight), on: target.screen)
    }

    /// 目标屏与锚点。按钮所在屏 == 目标屏时用按钮真实矩形;否则(多屏各自有菜单栏 / 快捷键唤起)
    /// 在目标屏的菜单栏下方、按「按钮离右边缘的距离」镜像出锚点。
    private func targetAnchor(fromStatusItem: Bool, preferring preferred: DisplayGeometry? = nil) -> (screen: DisplayGeometry, button: CGRect) {
        screens.refresh()
        let cursor = screens.geometry(for: screens.cursorScreen)
        let targetScreen: DisplayGeometry
        if let preferred, screens.displays.contains(where: { $0.id == preferred.id }) {
            targetScreen = preferred
        } else {
            targetScreen = cursor
        }
        if let (rect, screen) = anchorProvider() {
            let buttonDisplay = screens.geometry(for: screen)
            if buttonDisplay.id == targetScreen.id {
                return (targetScreen, rect)
            }
            let fromRight = buttonDisplay.frame.maxX - rect.midX
            let x = targetScreen.frame.maxX - fromRight
            let top = targetScreen.visibleFrame.maxY
            return (targetScreen, CGRect(x: x - rect.width / 2, y: top, width: rect.width, height: 0))
        }
        // 状态栏按钮不可用(被系统隐藏):右上角
        let top = targetScreen.visibleFrame.maxY
        return (targetScreen, CGRect(x: targetScreen.visibleFrame.maxX - 220, y: top, width: 30, height: 0))
    }

    // MARK: - 收起时机

    func windowDidResignKey(_ notification: Notification) {
        // 焦点交给面板自己的弹层(模块卡片里的 popover / 菜单)时不收起,下一个事件循环再判定
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window.isVisible, !self.window.isKeyWindow else { return }
            if let kw = NSApp.keyWindow, kw.parent === self.window || String(describing: type(of: kw)).contains("Popover") {
                return
            }
            self.hide(reason: "resignKey→\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
        }
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        // 自检时用户还在用电脑:别的 App 里的点击会把面板收起导致误报;自检不测这条行为
        if ProcessInfo.processInfo.environment["PBOX_SELFTEST"] != nil { return }
        // 全局监听只收到「别的进程」的点击;自己的状态栏按钮点击由 toggle 处理
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide(reason: "outsideClick") }
        }
    }

    private func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
    }
}
