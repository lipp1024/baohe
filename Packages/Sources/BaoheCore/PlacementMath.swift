import CoreGraphics
import Foundation

/// 一块显示器的几何快照。坐标全部是 AppKit 全局「点」坐标(左下原点,主屏左下为 0,0)。
/// 像素只在截图裁剪时出现;0.4.x 的「物理像素」坐标只在迁移时换算一次。
public struct DisplayGeometry: Hashable, Sendable {
    /// CGDirectDisplayID
    public var id: UInt32
    /// CGDisplayCreateUUIDFromDisplayID —— 跨重启/插拔稳定,持久化用它
    public var uuid: String
    public var frame: CGRect
    public var visibleFrame: CGRect
    public var scale: CGFloat
    public var isPrimary: Bool

    public init(id: UInt32, uuid: String, frame: CGRect, visibleFrame: CGRect, scale: CGFloat, isPrimary: Bool) {
        self.id = id
        self.uuid = uuid
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.scale = scale
        self.isPrimary = isPrimary
    }
}

/// 窗口位置的持久化形态:显示器 + 在其 visibleFrame 内的归一化位置 + 尺寸(点)。
/// 换分辨率 / 换排列 / 拔插显示器后都能落在可见区域内。
public struct Placement: Codable, Hashable, Sendable {
    public var displayUUID: String
    /// 0 = 贴左,1 = 贴右(窗口左边缘在可移动范围内的比例)
    public var nx: Double
    /// 0 = 贴顶,1 = 贴底
    public var ny: Double
    public var width: Double
    public var height: Double

    public init(displayUUID: String, nx: Double, ny: Double, width: Double, height: Double) {
        self.displayUUID = displayUUID
        self.nx = nx
        self.ny = ny
        self.width = width
        self.height = height
    }
}

public enum PlacementMath {
    /// 与 rect 相交面积最大的显示器;都不相交时取离中心最近的。
    public static func display(for rect: CGRect, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        let best = displays.max { area($0.frame.intersection(rect)) < area($1.frame.intersection(rect)) }
        if let best, area(best.frame.intersection(rect)) > 0 { return best }
        return display(nearest: CGPoint(x: rect.midX, y: rect.midY), in: displays)
    }

    public static func display(containing p: CGPoint, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        // 右/上边界开区间,与 NSMouseInRect 一致
        displays.first { p.x >= $0.frame.minX && p.x < $0.frame.maxX && p.y >= $0.frame.minY && p.y < $0.frame.maxY }
    }

    public static func display(nearest p: CGPoint, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        displays.min { distance(p, $0.frame) < distance(p, $1.frame) }
    }

    /// 把 rect 约束进 bounds(先缩尺寸再平移),与 NSWindow.constrainFrameRect 的意图一致但对四边都生效。
    public static func clamp(_ rect: CGRect, into bounds: CGRect) -> CGRect {
        var r = rect
        r.size.width = min(r.width, bounds.width)
        r.size.height = min(r.height, bounds.height)
        r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
        r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
        return r
    }

    public static func placement(for frame: CGRect, displays: [DisplayGeometry]) -> Placement? {
        guard let d = display(for: frame, in: displays) else { return nil }
        let vf = d.visibleFrame
        let r = clamp(frame, into: vf)
        let spanX = vf.width - r.width
        let spanY = vf.height - r.height
        return Placement(
            displayUUID: d.uuid,
            nx: spanX > 0 ? Double((r.minX - vf.minX) / spanX) : 0,
            ny: spanY > 0 ? Double((vf.maxY - r.maxY) / spanY) : 0,
            width: Double(frame.width), height: Double(frame.height))
    }

    /// 恢复:原显示器在就用它,不在就落到主屏(同一归一化位置)。结果保证完整落在 visibleFrame 内。
    public static func frame(for p: Placement, displays: [DisplayGeometry]) -> CGRect? {
        guard let d = displays.first(where: { $0.uuid == p.displayUUID }) ?? displays.first(where: \.isPrimary) ?? displays.first
        else { return nil }
        let vf = d.visibleFrame
        let w = min(CGFloat(p.width), vf.width)
        let h = min(CGFloat(p.height), vf.height)
        let nx = CGFloat(min(max(p.nx, 0), 1))
        let ny = CGFloat(min(max(p.ny, 0), 1))
        let x = vf.minX + (vf.width - w) * nx
        let top = vf.maxY - (vf.height - h) * ny
        return CGRect(x: x, y: top - h, width: w, height: h)
    }

    /// 菜单栏面板的位置:水平居中于状态栏按钮下方,完整落在按钮所在屏的 visibleFrame 内(留 margin)。
    public static func panelFrame(below button: CGRect, size: CGSize, on display: DisplayGeometry, gap: CGFloat = 4, margin: CGFloat = 8) -> CGRect {
        let vf = display.visibleFrame.insetBy(dx: margin, dy: 0)
        let w = min(size.width, vf.width)
        let h = min(size.height, display.visibleFrame.height - gap)
        let x = min(max(button.midX - w / 2, vf.minX), vf.maxX - w)
        let top = min(button.minY - gap, display.visibleFrame.maxY)
        return CGRect(x: x.rounded(), y: (top - h).rounded(), width: w, height: h)
    }

    /// 0.4.x 坐标迁移:tao 的「物理像素」左上原点坐标 → AppKit 点坐标的窗口左上角。
    /// tao 的物理坐标 = CG 全局点坐标 × 所在屏的 scale(各屏各乘各的,不是统一空间),
    /// 所以按「各屏 CG 点矩形 × 该屏 scale」逐屏反查 (px,py) 落在哪块屏,再除以该屏 scale。
    /// 找不到所在屏(显示器已变)返回 nil,调用方用默认位置。
    public static func legacyPhysicalTopLeft(px: Double, py: Double, displays: [DisplayGeometry]) -> CGPoint? {
        guard let primary = displays.first(where: \.isPrimary) else { return nil }
        let primaryHeight = primary.frame.maxY
        for d in displays {
            // AppKit frame → CG(左上原点)点矩形
            let cg = CGRect(x: d.frame.minX, y: primaryHeight - d.frame.maxY, width: d.frame.width, height: d.frame.height)
            let phys = CGRect(x: cg.minX * d.scale, y: cg.minY * d.scale, width: cg.width * d.scale, height: cg.height * d.scale)
            if px >= phys.minX && px < phys.maxX && py >= phys.minY && py < phys.maxY {
                let cgX = px / d.scale
                let cgY = py / d.scale
                return CGPoint(x: cgX, y: primaryHeight - cgY)
            }
        }
        return nil
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
