import AppKit

/// 菜单栏面板窗口。nonactivating:显示/成为 key 都不激活 App(绕开 macOS 14 协作式激活,
/// 也不抢走用户当前 App 的焦点);能成为 key 才能接键盘(搜索框、Esc)。
final class PanelWindow: NSPanel {
    var onCancel: (() -> Void)?

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect, styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .popUpMenu
        // 所有 Space / 全屏 App 上都能弹出,且不把用户拽回别的 Space(0.4.x 面板没设,会切 Space)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// 圆角毛玻璃底。state = .active:菜单栏工具的窗口常常不是 key/App 不活跃,
/// 跟随窗口活跃态的材质会退化成灰底(0.4.x 毛玻璃底色掩盖白屏的另一面)。
final class GlassView: NSVisualEffectView {
    init(cornerRadius: CGFloat, material: NSVisualEffectView.Material = .popover) {
        super.init(frame: .zero)
        self.material = material
        blendingMode = .behindWindow
        state = .active
        maskImage = Self.mask(radius: cornerRadius)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func mask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: CGSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }
}
