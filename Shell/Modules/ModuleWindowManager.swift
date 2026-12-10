import AppKit
import BaoheCore
import PBoxKit
import PBoxProto
import SwiftUI

/// 模块独立窗口(manifest `windows[]`)。与 0.4.x 的关键差别:
/// - **首次 show 时才创建**(0.4.x 握手即建全部窗口、常驻 park,桌宠收起后渲染循环仍在跑);
/// - 真显隐 orderFront/orderOut;先按记忆落位再显示;关闭按钮 = 隐藏;
/// - 唤醒/屏幕变化后把跑到屏幕外的窗口拉回来并重绘。
@MainActor
final class ModuleWindowManager: NSObject, NSWindowDelegate {
    private weak var host: ModuleHost?
    private let screens: ScreenService
    private let placements: PlacementStore
    private var windows: [String: NSWindow] = [:]
    private var specs: [String: (module: String, spec: ModuleManifest.WindowSpec)] = [:]

    init(host: ModuleHost, screens: ScreenService, placements: PlacementStore) {
        self.host = host
        self.screens = screens
        self.placements = placements
    }

    static func key(_ module: String, _ name: String) -> String { "mod-\(module)-\(name)" }

    func isVisible(module: String, name: String) -> Bool {
        windows[Self.key(module, name)]?.isVisible == true
    }

    func op(module: String, name: String, op: WindowOp) {
        let visible = isVisible(module: module, name: name)
        switch op {
        case .show: show(module, name)
        case .hide: hide(module, name)
        case .toggle: visible ? hide(module, name) : show(module, name)
        }
    }

    func setSize(module: String, name: String, size: CGSize) {
        guard let w = windows[Self.key(module, name)] else { return }
        var f = w.frame
        f.origin.y += f.height - size.height  // 顶边不动
        f.size = size
        if let s = w.screen { f = PlacementMath.clamp(f, into: s.visibleFrame) }
        w.setFrame(f, display: true)
    }

    /// 隐藏某模块全部窗口(粘贴回填前先让出焦点)
    func hideAll(module: String) {
        for (key, w) in windows where key.hasPrefix("mod-\(module)-") && w.isVisible {
            if let s = specs[key] { hide(s.module, s.spec.name) } else { w.orderOut(nil) }
        }
    }

    func closeAll(module: String) {
        for (key, w) in windows where key.hasPrefix("mod-\(module)-") {
            w.orderOut(nil)
            w.contentView = nil
            windows[key] = nil
            specs[key] = nil
        }
    }

    /// 唤醒 / 屏幕变化。
    func revalidate() {
        screens.refresh()
        for (key, w) in windows where w.isVisible {
            let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(w.frame) }
            if !onScreen || w.screen == nil {
                let size = w.frame.size
                let f = placements.frame(for: key, size: size, displays: screens.displays) ?? centered(size)
                w.setFrame(f, display: true)
            }
            w.contentView?.needsLayout = true
            w.contentView?.needsDisplay = true
            w.invalidateShadow()
        }
    }

    // MARK: - 显隐

    private func show(_ module: String, _ name: String) {
        guard let host, let m = host.registry.module(module), let spec = m.manifest.window(named: name) else { return }
        let key = Self.key(module, name)
        let w = windows[key] ?? make(module: module, spec: spec, key: key, host: host)
        windows[key] = w
        if !w.isVisible {
            let size = CGSize(width: spec.width, height: spec.height)
            let remembered = spec.style.remember == "none" ? nil : placements.frame(for: key, size: spec.style.remember == "frame" ? w.frame.size : size, displays: screens.displays)
            var f = remembered ?? centered(size)
            if spec.style.remember == "position" { f.size = w.frame.size }
            w.setFrame(f, display: false)  // 先落位,再显示
        }
        if spec.style.transient {
            // 呼出式窗口:不激活宝盒、直接拿键盘(Spotlight 式)。原 App 保持前台,回填粘贴无需再切回去;
            // macOS 14 起 NSApp.activate() 只是「请求」,从快捷键触发时常被拒,窗口拿不到焦点。
            PBoxFocus.makeKey(w)
        } else if spec.style.activates {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
        } else {
            w.orderFrontRegardless()
        }
        notify(module, name, visible: true)
    }

    private func hide(_ module: String, _ name: String) {
        guard let w = windows[Self.key(module, name)], w.isVisible else { return }
        w.orderOut(nil)
        notify(module, name, visible: false)
    }

    /// 告诉模块 UI 窗口显隐(orderOut 不会触发 SwiftUI onDisappear;模块据此启停轮询/渲染循环)。
    private func notify(_ module: String, _ name: String, visible: Bool) {
        host?.emitToUI(module, visible ? "windowShown" : "windowHidden", (try? JSONEncoder().encode(name)) ?? Data())
    }

    private func centered(_ size: CGSize) -> CGRect {
        let vf = screens.cursorScreen.visibleFrame
        return CGRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func make(module: String, spec: ModuleManifest.WindowSpec, key: String, host: ModuleHost) -> NSWindow {
        let style = spec.style
        let rect = CGRect(x: 0, y: 0, width: spec.width, height: spec.height)
        let content = host.ui(module)?.makeWindowContent(spec.name) ?? AnyView(PBoxPlaceholder("窗口内容加载失败", symbol: "exclamationmark.triangle"))
        let w: NSWindow
        if style.kind == "window" {
            var mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
            if style.resizable { mask.insert(.resizable) }
            w = NSWindow(contentRect: rect, styleMask: mask, backing: .buffered, defer: false)
            w.title = spec.title ?? host.registry.module(module)?.manifest.name ?? module
            w.contentView = NSHostingView(rootView: content)
        } else {
            var mask: NSWindow.StyleMask = [.borderless, .fullSizeContentView]
            if !style.activates || style.transient { mask.insert(.nonactivatingPanel) }
            if style.resizable { mask.insert(.resizable) }
            let p = ModulePanel(contentRect: rect, styleMask: mask, backing: .buffered, defer: false)
            p.canKey = style.activates
            p.isFloatingPanel = style.level != "normal"
            p.hidesOnDeactivate = false
            p.isOpaque = false
            p.backgroundColor = .clear
            p.isMovableByWindowBackground = true
            let host = NSHostingView(rootView: content)
            if style.clear {
                p.contentView = host
            } else {
                let glass = GlassView(cornerRadius: 12, material: Self.material(style.material))
                host.translatesAutoresizingMaskIntoConstraints = false
                glass.addSubview(host)
                NSLayoutConstraint.activate([
                    host.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                    host.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                    host.topAnchor.constraint(equalTo: glass.topAnchor),
                    host.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                ])
                p.contentView = glass
            }
            w = p
        }
        w.isReleasedWhenClosed = false
        w.hasShadow = style.shadow
        w.level = Self.level(style.level)
        if style.spaces == "all" { w.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary]) }
        w.identifier = NSUserInterfaceItemIdentifier(key)
        w.delegate = self
        specs[key] = (module, spec)
        return w
    }

    static func level(_ s: String) -> NSWindow.Level {
        switch s {
        case "normal": .normal
        case "statusBar": .statusBar
        default: .floating
        }
    }

    static func material(_ s: String) -> NSVisualEffectView.Material {
        switch s {
        case "popover": .popover
        case "menu": .menu
        case "sidebar": .sidebar
        default: .hudWindow
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 关闭 = 隐藏(可重开)
        if let key = sender.identifier?.rawValue, let s = specs[key] {
            hide(s.module, s.spec.name)
        } else {
            sender.orderOut(nil)
        }
        return false
    }

    /// transient 窗口:失焦即隐藏。延后一拍再判断——弹出的 popover / 菜单 / 子窗口抢走 key 不算离开。
    func windowDidResignKey(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let key = w.identifier?.rawValue, let s = specs[key], s.spec.style.transient else { return }
        DispatchQueue.main.async { [weak self, weak w] in
            guard let self, let w, w.isVisible, !w.isKeyWindow else { return }
            if let k = NSApp.keyWindow, k.parent === w || k.sheetParent === w || k.className.contains("Popover") || k.className.contains("Menu") { return }
            self.hide(s.module, s.spec.name)
        }
    }

    func windowDidMove(_ notification: Notification) { remember(notification) }
    func windowDidEndLiveResize(_ notification: Notification) { remember(notification) }

    private func remember(_ n: Notification) {
        guard let w = n.object as? NSWindow, let key = w.identifier?.rawValue, let s = specs[key], s.spec.style.remember != "none" else { return }
        placements.save(key, frame: w.frame, displays: screens.displays)
    }
}

/// 模块浮窗:可配置能否成为 key(不抢焦点的浮窗如番茄钟、桌宠)。
final class ModulePanel: NSPanel {
    var canKey = true
    override var canBecomeKey: Bool { canKey }
    override var canBecomeMain: Bool { false }
}
