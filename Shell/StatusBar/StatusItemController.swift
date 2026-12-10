import AppKit
import BaoheCore

/// 菜单栏图标。根治 0.4.x「点了没反应 / 菜单不弹 / 图标消失」:
/// - 自持 NSStatusItem,按钮上**不盖任何视图**(tray-icon 的覆盖 NSView frame 会过期);
/// - 左右键都走 button action(sendAction on up),右键才**临时**挂菜单弹出后立刻摘掉
///   (常驻 statusItem.menu 会吃掉左键 action);
/// - 有变化才更新图标(无 2s 轮询);唤醒/屏幕变化后 `reassert()`,按钮窗口丢了就重建。
@MainActor
final class StatusItemController: NSObject {
    enum Display: Equatable {
        case brand
        case image(NSImage)
        /// 文本模式;`template` 为预留的最长样式,用于固定宽度防抖
        case text(String, template: String)
    }

    private var item: NSStatusItem?
    private var display: Display = .brand
    var onLeftClick: (() -> Void)?
    var menuProvider: (() -> NSMenu)?

    override init() {
        super.init()
        create()
    }

    private func create() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "baohe.main"
        item.isVisible = true
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityTitle("宝盒")
        }
        self.item = item
        apply()
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            onLeftClick?()
        }
    }

    /// 左键能否走到 `clicked`:常驻 `item.menu` 会让系统直接弹菜单吃掉左键(0.4.8 在 macOS 27 的病根)。
    var leftClickRoutesToAction: Bool {
        guard let item, let button = item.button else { return false }
        return item.menu == nil && button.action != nil && button.target === self
    }

    func showMenu() {
        guard let item, let menu = menuProvider?() else { return }
        item.menu = menu
        item.button?.performClick(nil)  // 同步跟踪菜单,返回时菜单已关闭
        item.menu = nil
    }

    func setDisplay(_ d: Display) {
        guard d != display else { return }
        display = d
        apply()
    }

    private func apply() {
        guard let item, let button = item.button else { return }
        switch display {
        case .brand:
            item.length = NSStatusItem.variableLength
            button.attributedTitle = NSAttributedString()
            button.image = TrayRenderer.crown
            button.imagePosition = .imageOnly
        case .image(let img):
            item.length = NSStatusItem.variableLength
            button.attributedTitle = NSAttributedString()
            button.image = img
            button.imagePosition = .imageOnly
        case .text(let text, let template):
            let attrs = TrayRenderer.textAttributes()
            let width = (template as NSString).size(withAttributes: attrs).width
            let actual = (text as NSString).size(withAttributes: attrs).width
            item.length = ceil(max(width, actual)) + 10
            button.image = nil
            button.imagePosition = .noImage
            button.attributedTitle = NSAttributedString(string: text, attributes: attrs)
        }
    }

    /// 唤醒/屏幕变化后调用:按钮窗口丢失(系统重建菜单栏)就整个重建,否则强制重绘。
    func reassert() {
        guard let item else { return create() }
        if item.button?.window == nil {
            Log.ui.error("状态栏按钮窗口丢失,重建 NSStatusItem")
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
            create()
        } else {
            apply()
            item.button?.needsDisplay = true
        }
    }

    /// 是否在显示壳自带皇冠(自检/诊断用)
    var isShowingBrand: Bool { display == .brand }

    /// 当前显示的文字(自检/诊断用)
    var currentTitle: String { item?.button?.attributedTitle.string ?? "" }

    /// 状态栏按钮在屏幕上的矩形(AppKit 点坐标)与所在屏。
    var buttonAnchor: (rect: CGRect, screen: NSScreen)? {
        guard let button = item?.button, let window = button.window, let screen = window.screen else { return nil }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        return (rect, screen)
    }

    /// 是否被系统藏起来了(菜单栏放不下 / 用户在「菜单栏」设置里关了)。
    var isEffectivelyVisible: Bool {
        guard let window = item?.button?.window else { return false }
        return item?.isVisible == true && window.occlusionState.contains(.visible)
    }

    /// 按钮落在刘海区域里(菜单栏太挤时系统把溢出的图标排到刘海后面 = 用户眼中的「图标消失」)。
    var isBehindNotch: Bool {
        guard let (rect, screen) = buttonAnchor, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea,
            r.minX > l.maxX
        else { return false }
        let notch = CGRect(x: l.maxX, y: l.minY, width: r.minX - l.maxX, height: max(l.height, r.height))
        return rect.intersects(notch)
    }

    var isHiddenFromUser: Bool { item?.button?.window == nil || isBehindNotch || !isEffectivelyVisible }

    private static let preferredPositionKey = "NSStatusItem Preferred Position baohe.main"

    /// 把图标挪到靠近时钟的位置(系统按 autosaveName 记忆位置,值为离屏幕右缘的点数)后重建。
    /// 每个进程最多做一次,避免与其他 App 争位置来回跳。
    private var relocated = false
    func relocateNearClock() {
        guard !relocated, let item else { return }
        relocated = true
        UserDefaults.standard.set(Double(300), forKey: Self.preferredPositionKey)
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
        create()
        Log.ui.info("状态栏图标被遮挡,已尝试挪到时钟旁")
    }
}
