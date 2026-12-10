import AppKit

/// 截屏能力(manifest 声明 `capture` 后经 `ctx.capability("capture", as: PBoxCaptureService.self)` 取得)。
/// 屏幕录制授权记在宝盒名下;坐标一律 AppKit 全局点坐标(左下原点),像素只出现在 `image` 里。
@MainActor
public protocol PBoxCaptureService: AnyObject {
    /// 已有「屏幕录制」授权(不弹窗)
    var hasPermission: Bool { get }
    /// 申请授权:首次弹系统框,之后打开系统设置对应页
    func requestPermission()
    /// 所有显示器各截一张(并行);顺序与 NSScreen.screens 一致
    func captureDisplays() async throws -> [PBoxDisplayShot]
    /// 当前屏幕上的普通窗口(前 → 后),用于选区吸附;不含宝盒自己的窗口
    func windowRects() -> [PBoxWindowRect]
}

public final class PBoxDisplayShot: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    /// 该屏在全局坐标里的 frame(点)
    public let frame: CGRect
    /// 像素 / 点
    public let scale: CGFloat
    public let image: CGImage

    public init(displayID: CGDirectDisplayID, frame: CGRect, scale: CGFloat, image: CGImage) {
        self.displayID = displayID
        self.frame = frame
        self.scale = scale
        self.image = image
    }

    /// 全局点坐标矩形 → 本屏图像里的像素矩形(图像左上原点)
    public func pixelRect(for global: CGRect) -> CGRect {
        let local = global.offsetBy(dx: -frame.minX, dy: -frame.minY)
        return CGRect(
            x: (local.minX * scale).rounded(), y: ((frame.height - local.maxY) * scale).rounded(),
            width: (local.width * scale).rounded(), height: (local.height * scale).rounded())
    }
}

public struct PBoxWindowRect: Sendable, Hashable {
    /// 全局点坐标
    public var frame: CGRect
    public var owner: String
    public var title: String
    public var windowID: CGWindowID

    public init(frame: CGRect, owner: String, title: String, windowID: CGWindowID) {
        self.frame = frame
        self.owner = owner
        self.title = title
        self.windowID = windowID
    }
}
