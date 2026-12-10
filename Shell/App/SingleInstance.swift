import AppKit

/// 单实例:同 bundle id 已有原生版在跑 → 让它弹出面板,自己退出;
/// 跑着的是 0.4.x(用户覆盖安装后旧进程还活着)→ 请它退出,自己接管。
@MainActor
enum SingleInstance {
    static var showPanelNotification: Notification.Name {
        Notification.Name("\(Bundle.main.bundleIdentifier ?? "app.baohe.desktop").showPanel")
    }

    /// 返回 false 表示本进程应退出。
    static func claim() -> Bool {
        let me = NSRunningApplication.current
        guard let id = Bundle.main.bundleIdentifier else { return true }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else { return true }
        for other in others {
            let version = other.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String } ?? ""
            if version.hasPrefix("0.") {
                Log.app.info("检测到旧版 \(version, privacy: .public) 仍在运行,请求其退出")
                other.terminate()
                continue
            }
            DistributedNotificationCenter.default().postNotificationName(showPanelNotification, object: nil, userInfo: nil, deliverImmediately: true)
            return false
        }
        return true
    }

    static func listen(_ handler: @escaping @MainActor () -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: showPanelNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
    }
}
