import AppKit
import PBoxKit
@preconcurrency import ScreenCaptureKit

/// 截屏能力(`capture`)。ScreenCaptureKit 截全部显示器(并行),主线程只等结果不做编码;
/// 0.4.x 的 `screencapture -i` / 同步跨屏编码是「托盘点不开」的主线程阻塞源之一。
@MainActor
final class CaptureService: NSObject, PBoxCaptureService {
    static let shared = CaptureService()

    private static let requestedKey = "capturePermissionRequested"
    /// 截屏时排除的宝盒窗口(面板等):从面板小图标点截图时,面板还没来得及收起
    var excludedWindows: () -> [NSWindow] = { [] }

    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    func requestPermission() {
        // 系统授权框一辈子只弹一次;之后只能引导去系统设置
        if !UserDefaults.standard.bool(forKey: Self.requestedKey) {
            UserDefaults.standard.set(true, forKey: Self.requestedKey)
            if CGRequestScreenCaptureAccess() { return }
            return
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func captureDisplays() async throws -> [PBoxDisplayShot] {
        let screens = NSScreen.screens.map { s in
            (id: ScreenService.displayID(s), frame: s.frame, scale: s.backingScaleFactor)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = content.displays
        let skipIDs = Set(excludedWindows().filter(\.isVisible).map { CGWindowID($0.windowNumber) })
        let skip = content.windows.filter { skipIDs.contains($0.windowID) }
        let jobs = screens.enumerated().compactMap { i, s in
            displays.first(where: { $0.displayID == s.id }).map { ShotJob(index: i, display: $0, skip: skip, id: s.id, frame: s.frame, scale: s.scale) }
        }
        return try await withThrowingTaskGroup(of: (Int, PBoxDisplayShot).self) { group in
            for job in jobs { group.addTask { try await Self.shoot(job) } }
            var out: [(Int, PBoxDisplayShot)] = []
            for try await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// SC 类型不是 Sendable;装箱后跨进并发子任务(只读)
    private struct ShotJob: @unchecked Sendable {
        let index: Int
        let display: SCDisplay
        let skip: [SCWindow]
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
    }

    nonisolated private static func shoot(_ j: ShotJob) async throws -> (Int, PBoxDisplayShot) {
        let cfg = SCStreamConfiguration()
        cfg.width = Int((j.frame.width * j.scale).rounded())
        cfg.height = Int((j.frame.height * j.scale).rounded())
        cfg.showsCursor = false
        cfg.captureResolution = .best
        cfg.colorSpaceName = CGColorSpace.sRGB
        let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: j.display, excludingWindows: j.skip), configuration: cfg)
        return (j.index, PBoxDisplayShot(displayID: j.id, frame: j.frame, scale: j.scale, image: img))
    }

    #if DEBUG
        /// 自检用:不排除任何窗口(要拍到面板本身)
        func captureRaw() async throws -> [PBoxDisplayShot] {
            let keep = excludedWindows
            excludedWindows = { [] }
            defer { excludedWindows = keep }
            return try await captureDisplays()
        }
    #endif

    func windowRects() -> [PBoxWindowRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
            let primary = NSScreen.screens.first?.frame
        else { return [] }
        let me = getpid()
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                (w[kCGWindowOwnerPID as String] as? pid_t) != me,
                (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                width >= 40, height >= 40
            else { return nil }
            // CG 全局坐标(主屏左上原点、y 向下)→ AppKit(主屏左下原点、y 向上)
            let frame = CGRect(x: x, y: primary.height - y - height, width: width, height: height)
            return PBoxWindowRect(
                frame: frame, owner: w[kCGWindowOwnerName as String] as? String ?? "", title: w[kCGWindowName as String] as? String ?? "",
                windowID: w[kCGWindowNumber as String] as? CGWindowID ?? 0)
        }
    }
}
