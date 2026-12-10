import AppKit

/// 入口。菜单栏常驻应用:Accessory 激活策略(Info.plist LSUIElement 同步),运行期永不切换
/// (0.4.x 曾为剪贴板临时切 Regular,导致策略卡死与 Dock 冒图标)。
@main
@MainActor
enum BaoheApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
