import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var env: AppEnvironment?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SingleInstance.claim() else {
            NSApp.terminate(nil)
            return
        }
        let env = AppEnvironment()
        self.env = env
        env.start()
    }

    /// Finder 里再次双击宝盒 → 弹出面板(菜单栏应用没有 Dock 图标可点)。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        env?.panel.show()
        return false
    }

    /// 退出:同步收尾后立即退出。不用 terminateLater + 异步——从主队列任务里触发退出时,
    /// 模态等待循环不会再出队主队列任务,异步收尾永远跑不到(实测卡死)。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        env?.shutdown()
        return .terminateNow
    }
}
