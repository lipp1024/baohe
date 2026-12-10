import AppKit
import SwiftUI

/// 动效统一出口,数值对齐 0.4.x `app.css`:`--ease-spring: cubic-bezier(.22, 1, .36, 1)`。
/// 系统「减弱动态效果」打开时一律无动画(时长归零)。
public enum PBoxMotion {
    /// 系统是否要求减弱动态效果
    @MainActor public static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// 0.4.x 的 spring 曲线(先快后缓、无回弹)
    public static func spring(_ duration: Double = 0.2) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }

    /// 悬停淡入淡出(.15s)
    public static let quick: Animation = .easeOut(duration: 0.15)
    /// 设置页切换(.16s)
    public static let page: Animation = .easeOut(duration: 0.16)
    /// 卡片折叠 / 面板高度跟随
    public static let collapse: Animation = spring(0.26)

    /// 尊重减弱动态效果的 `withAnimation`
    @MainActor public static func animate<R>(_ animation: Animation = spring(), _ body: () throws -> R) rethrows -> R {
        reduced ? try body() : try withAnimation(animation, body)
    }

    /// AppKit 侧(窗口 frame / alpha)用的同一条曲线
    public static var caCurve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1) }
}

public extension View {
    /// 减弱动态效果时不加动画的 `.animation`
    func pboxAnimation<V: Equatable>(_ animation: Animation = PBoxMotion.spring(), value: V) -> some View {
        modifier(ReducibleAnimation(animation: animation, value: value))
    }

    /// 按钮按下回馈:缩到 .85(0.4.x `.hact:active`)
    func pboxPressable() -> some View { buttonStyle(PBoxPressStyle()) }
}

private struct ReducibleAnimation<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content.animation(reduce ? nil : animation, value: value)
    }
}

/// 按下缩放 .85,松开 spring 回弹
public struct PBoxPressStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.85 : 1)
            .pboxAnimation(PBoxMotion.spring(0.15), value: configuration.isPressed)
    }
}

/// 点击脉冲:缩 → 弹 → 归位,主色点亮一瞬(0.4.x `hactpulse` .48s:1 → .78 → 1.12 → 1)。
/// 用法:`.pboxPulse(trigger: count)`,每次 trigger 变化播放一次。
public struct PBoxPulse: ViewModifier {
    let trigger: Int
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduce

    public func body(content: Content) -> some View {
        if reduce {
            content
        } else {
            content.keyframeAnimator(initialValue: PulseFrame(), trigger: trigger) { view, f in
                view
                    .scaleEffect(f.scale)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(f.glow)))
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    CubicKeyframe(0.78, duration: 0.134)
                    CubicKeyframe(1.12, duration: 0.163)
                    CubicKeyframe(1, duration: 0.183)
                }
                KeyframeTrack(\.glow) {
                    CubicKeyframe(0.16, duration: 0.134)
                    CubicKeyframe(0, duration: 0.346)
                }
            }
        }
    }

    struct PulseFrame {
        var scale: CGFloat = 1
        var glow: Double = 0
    }
}

public extension View {
    func pboxPulse(trigger: Int, tint: Color = PBoxTheme.accent) -> some View {
        modifier(PBoxPulse(trigger: trigger, tint: tint))
    }
}
