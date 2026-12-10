import AppKit
import ApplicationServices
import Observation
import UserNotifications

/// 系统权限状态与请求(向导权限 chip / 设置页共用)。
/// 状态:granted 已授权 / denied 待授权(可点请求)/ auto 由系统在首次使用时自动弹(蓝牙、本地网络)。
@MainActor
@Observable
final class PermissionService {
    static let names: [String: String] = [
        "screen": "屏幕录制", "accessibility": "辅助功能", "notifications": "通知", "bluetooth": "蓝牙", "localNetwork": "本地网络",
    ]
    /// 可主动发起请求的;蓝牙 / 本地网络由系统按需自动弹
    static let requestable: Set<String> = ["accessibility", "screen", "notifications"]

    private(set) var status: [String: String] = [:]
    @ObservationIgnored private var requested: Set<String> = []

    func refresh() async {
        var s: [String: String] = [:]
        s["screen"] = CGPreflightScreenCaptureAccess() ? "granted" : "denied"
        s["accessibility"] = AXIsProcessTrusted() ? "granted" : "denied"
        let n = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        s["notifications"] = (n == .authorized || n == .provisional) ? "granted" : (n == .notDetermined ? "denied" : "denied")
        s["bluetooth"] = "auto"
        s["localNetwork"] = "auto"
        status = s
    }

    func state(_ kind: String) -> String { status[kind] ?? "auto" }

    /// 第一次:弹系统授权框;请求过仍未授权 → 直接打开系统设置对应面板
    func request(_ kind: String) async {
        guard Self.requestable.contains(kind), state(kind) != "granted" else { return }
        if requested.contains(kind) {
            openSystemSettings(kind)
            return
        }
        requested.insert(kind)
        switch kind {
        case "screen":
            if !CGRequestScreenCaptureAccess() { openSystemSettings(kind) }
        case "accessibility":
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary  // = kAXTrustedCheckOptionPrompt(全局 var,Swift 6 不让直接读)
            _ = AXIsProcessTrustedWithOptions(opts)
        case "notifications":
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        default: break
        }
        await refresh()
    }

    func openSystemSettings(_ kind: String) {
        let anchor: String
        switch kind {
        case "screen": anchor = "Privacy_ScreenCapture"
        case "accessibility": anchor = "Privacy_Accessibility"
        case "notifications": anchor = "Notifications"
        case "bluetooth": anchor = "Privacy_Bluetooth"
        default: anchor = "Privacy"
        }
        let url = kind == "notifications"
            ? URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
            : URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
        NSWorkspace.shared.open(url)
    }
}
