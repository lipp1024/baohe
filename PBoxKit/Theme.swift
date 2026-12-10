import AppKit
import SwiftUI

/// 模块 UI 共用的视觉语言(与壳面板一致)。模块优先用这些,而不是自己发明颜色/圆角。
public enum PBoxTheme {
    public static let cardRadius: CGFloat = 10

    /// 深浅色自适应颜色(0.4.x app.css 同一套变量)
    public static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? dark : light })
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    public static let text2 = dynamic(light: rgba(60, 60, 67, 0.6), dark: rgba(235, 235, 245, 0.6))
    public static let text3 = dynamic(light: rgba(60, 60, 67, 0.3), dark: rgba(235, 235, 245, 0.3))
    /// 卡片:半透明白(浅)/ 微亮(深),叠在毛玻璃上
    public static let cardBG = dynamic(light: rgba(255, 255, 255, 0.30), dark: rgba(255, 255, 255, 0.05))
    public static let cardBorder = dynamic(light: rgba(0, 0, 0, 0.06), dark: rgba(255, 255, 255, 0.08))
    /// 面板在毛玻璃上的叠色:浅色几乎透明(透出桌面),深色压暗保证可读
    public static let panelTint = dynamic(light: rgba(245, 245, 247, 0.0), dark: rgba(30, 30, 32, 0.55))
    public static let hover = dynamic(light: rgba(0, 0, 0, 0.045), dark: rgba(255, 255, 255, 0.06))
    public static let chip = dynamic(light: rgba(0, 0, 0, 0.05), dark: rgba(255, 255, 255, 0.1))
    public static let separator = dynamic(light: rgba(0, 0, 0, 0.08), dark: rgba(255, 255, 255, 0.1))
    public static let accent = dynamic(light: rgba(0, 122, 255, 1), dark: rgba(10, 132, 255, 1))
    public static let good = dynamic(light: rgba(52, 199, 89, 1), dark: rgba(48, 209, 88, 1))
    public static let warn = Color(nsColor: rgba(255, 159, 10, 1))
    public static let bad = dynamic(light: rgba(255, 59, 48, 1), dark: rgba(255, 69, 59, 1))
    /// 浮层(弹窗/菜单/黄历卡)底色,需足够不透明
    public static let popBG = dynamic(light: rgba(252, 252, 253, 0.97), dark: rgba(46, 46, 48, 0.98))

    /// "#rrggbb" → Color(解析失败返回灰色)
    public static func color(hex: String) -> Color {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return .gray }
        return Color(
            red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// 进度条(细圆角),数值 0...1。
public struct PBoxMeter: View {
    let value: Double
    let tint: Color

    public init(_ value: Double, tint: Color = .accentColor) {
        self.value = value
        self.tint = tint
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(PBoxTheme.chip)
                Capsule().fill(tint).frame(width: max(0, min(1, value)) * geo.size.width)
            }
        }
        .frame(height: 6)
    }
}

/// 设置页的分组卡片。
public struct PBoxSettingsGroup<Content: View>: View {
    let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: PBoxTheme.cardRadius).fill(Color.primary.opacity(0.04)))
    }
}

/// 卡片空态/加载态占位(lessons:卡片在模块未就绪/无数据时要有体面的空态)。
public struct PBoxPlaceholder: View {
    let text: String
    let symbol: String

    public init(_ text: String, symbol: String = "hourglass") {
        self.text = text
        self.symbol = symbol
    }

    public var body: some View {
        HStack(spacing: 6) {
            PBoxIcon(symbol, size: 16).foregroundStyle(.tertiary)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

/// 字节/速率/时长格式化。
public enum PBoxFormat {
    public static func bytes(_ v: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var x = v
        var i = 0
        while x >= 1024 && i < units.count - 1 {
            x /= 1024
            i += 1
        }
        return i == 0 ? "\(Int(x)) B" : String(format: x >= 100 ? "%.0f %@" : "%.1f %@", x, units[i])
    }

    public static func rate(_ bytesPerSec: Double) -> String { bytes(bytesPerSec) + "/s" }

    public static func duration(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)天\(h)小时" }
        if h > 0 { return "\(h)小时\(m)分" }
        if m > 0 { return "\(m)分钟" }
        return "\(s)秒"
    }

    public static func compact(_ n: Double) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", n / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", n / 1_000) }
        return "\(Int(n))"
    }
}

/// 设置行:左侧标题 + 说明,右侧控件(右对齐,对齐系统设置的视觉语言)。
public struct PBoxSettingRow<Control: View>: View {
    let title: String
    let subtitle: String?
    let control: Control

    public init(_ title: String, _ subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.subtitle = subtitle
        self.control = control()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            control
        }
    }
}

/// 无边框浮窗的关闭按钮:与 macOS 红绿灯一致——放在**左上角**,12pt 红色圆点,悬停显示 ×。
/// 用法:`.overlay(alignment: .topLeading) { PBoxCloseButton { ctx.hideWindow("float") } }`
public struct PBoxCloseButton: View {
    let help: String
    let action: () -> Void
    @State private var hover = false

    public init(help: String = "关闭", action: @escaping () -> Void) {
        self.help = help
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color(red: 1, green: 95 / 255, blue: 87 / 255))
                Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5)
                if hover {
                    Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(Color.black.opacity(0.55))
                }
            }
            .frame(width: 12, height: 12)
            .padding(4)  // 点击热区
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hover = $0 }
        .padding(.leading, 6)
        .padding(.top, 6)
    }
}

/// 让浮窗拿到键盘焦点(呼出式窗口 / 截图覆盖层 / 钉图共用)。
/// 先走不激活面板直接 makeKey(Spotlight 式);下一拍还不是 key(系统在无用户输入时会拒绝后台 App 抢焦点),
/// 再按协作式激活请求一次 `NSApp.activate()`。见 docs/lessons.md #32。
/// 必须先 `orderFrontRegardless()`:App 不在前台时 `makeKeyAndOrderFront` 不会把 .normal 层级的窗口
/// 提到前台 App 的窗口之上(面板能拿到 key 但被压在下面,看起来就是「出不来」)。见 lessons #47。
@MainActor
public enum PBoxFocus {
    public static func makeKey(_ w: NSWindow) {
        w.orderFrontRegardless()
        w.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            guard w.isVisible, !w.isKeyWindow else { return }
            NSApp.activate()
            w.orderFrontRegardless()
            w.makeKeyAndOrderFront(nil)
        }
    }
}
