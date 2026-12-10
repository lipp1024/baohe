import Foundation
@preconcurrency import UserNotifications

/// 系统通知(归属宝盒)。首次发送时才申请授权(市场装的模块没走向导也能正常提醒)。
@MainActor
final class NotifyService {
    private var requested = false
    /// 首装向导进行中:吞掉通知,避免授权框抢焦点让向导窗口消失(0.4.x 同款保护)
    var suppressed = false

    func post(title: String, body: String, from module: String) {
        guard !suppressed else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = module
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let first = !requested
        requested = true
        Task {
            if first { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
            try? await center.add(request)
        }
    }
}
