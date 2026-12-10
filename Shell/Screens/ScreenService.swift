import AppKit
import BaoheCore

/// 显示器状态的唯一来源。全部用 AppKit 点坐标;订阅屏幕参数变化(插拔/分辨率/排列/主屏),
/// 0.4.x 全仓没有任何屏幕变化监听,是多屏错位的根因之一。
@MainActor
final class ScreenService {
    private(set) var displays: [DisplayGeometry] = []
    private var observers: [() -> Void] = []

    init() {
        refresh()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refresh()
                Log.screen.info("屏幕参数变化:\(self.displays.count) 块显示器")
                self.observers.forEach { $0() }
            }
        }
    }

    func onChange(_ handler: @escaping () -> Void) {
        observers.append(handler)
    }

    func refresh() {
        let primary = NSScreen.screens.first
        displays = NSScreen.screens.map { Self.geometry($0, isPrimary: $0 == primary) }
    }

    static func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static func geometry(_ s: NSScreen, isPrimary: Bool) -> DisplayGeometry {
        let id = displayID(s)
        var uuid = "display-\(id)"
        if let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
            let str = CFUUIDCreateString(nil, cf) as String?
        {
            uuid = str
        }
        return DisplayGeometry(
            id: id, uuid: uuid, frame: s.frame, visibleFrame: s.visibleFrame, scale: s.backingScaleFactor,
            isPrimary: isPrimary)
    }

    /// 光标所在屏(多屏下「用户正在看的那块」)。
    var cursorScreen: NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    func screen(for geometry: DisplayGeometry) -> NSScreen? {
        NSScreen.screens.first { Self.displayID($0) == geometry.id }
    }

    func geometry(for screen: NSScreen) -> DisplayGeometry {
        displays.first { $0.id == Self.displayID(screen) } ?? Self.geometry(screen, isPrimary: screen == NSScreen.screens.first)
    }
}
