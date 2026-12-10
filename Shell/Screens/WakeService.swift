import AppKit

/// 「环境变了」的统一信号:唤醒、显示器唤醒、会话恢复(解锁/快速切换用户回来)、屏幕参数变化。
/// 300ms 去抖后一次性回调——窗口重校验位置并重绘、托盘 reassert、模块收 `wake`。
/// 0.4.x 零唤醒处理 + alpha 假隐藏 + 关遮挡检测,是「黑屏后显示不全」的根因。
@MainActor
final class WakeService {
    enum Reason: String {
        case systemWake, screensWake, sessionActive, screenParameters
    }

    private var handlers: [(Set<Reason>) -> Void] = []
    private var pending: Set<Reason> = []
    private var debounce: Task<Void, Never>?

    init() {
        let ws = NSWorkspace.shared.notificationCenter
        observe(ws, NSWorkspace.didWakeNotification, .systemWake)
        observe(ws, NSWorkspace.screensDidWakeNotification, .screensWake)
        observe(ws, NSWorkspace.sessionDidBecomeActiveNotification, .sessionActive)
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, .screenParameters)
    }

    func onEnvironmentChanged(_ handler: @escaping (Set<Reason>) -> Void) {
        handlers.append(handler)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ reason: Reason) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.signal(reason) }
        }
    }

    private func signal(_ reason: Reason) {
        pending.insert(reason)
        debounce?.cancel()
        debounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let reasons = self.pending
            self.pending = []
            Log.screen.info("环境变化:\(reasons.map(\.rawValue).sorted().joined(separator: ","), privacy: .public)")
            self.handlers.forEach { $0(reasons) }
        }
    }
}
