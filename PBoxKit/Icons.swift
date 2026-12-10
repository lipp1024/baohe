import AppKit
import SwiftUI

/// 宝盒自绘线条图标(0.4.x 同一套,24×24 网格、1.6 线宽、圆角端点,读起来像 SF Symbols 但更统一)。
/// 颜色跟随 `.foregroundStyle`;AppKit 场景(菜单栏、菜单)用 `PBoxIcon.image(_:)` 取模板图。
/// 名字不存在时回退同名 SF Symbol,再不行画 activity。
public struct PBoxIcon: View {
    let name: String
    let size: CGFloat
    let stroke: CGFloat
    let filled: Bool

    public init(_ name: String, size: CGFloat = 18, stroke: CGFloat = 1.6, filled: Bool = false) {
        self.name = name
        self.size = size
        self.stroke = stroke
        self.filled = filled
    }

    public static func has(_ name: String) -> Bool { resolve(name) != nil }

    public var body: some View {
        if let shapes = Self.shapes(name) {
            Canvas { ctx, sz in
                let k = sz.width / 24
                ctx.scaleBy(x: k, y: k)
                for s in shapes {
                    let p = Path(s.path)
                    if s.fill || (filled && s.strokeOn) { ctx.fill(p, with: .foreground) }
                    if s.strokeOn {
                        ctx.stroke(
                            p, with: .foreground,
                            style: StrokeStyle(lineWidth: s.width ?? stroke, lineCap: .round, lineJoin: .round, dash: s.dash))
                    }
                }
            }
            .frame(width: size, height: size)
        } else {
            Image(systemName: name).font(.system(size: size * 0.72)).frame(width: size, height: size)
        }
    }

    // MARK: - AppKit

    /// 模板图(菜单栏 / NSMenu / NSButton 用)
    @MainActor
    public static func image(_ name: String, size: CGFloat = 18, stroke: CGFloat = 1.6, template: Bool = true) -> NSImage? {
        guard let shapes = shapes(name) else { return NSImage(systemSymbolName: name, accessibilityDescription: nil) }
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { r in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: r.width / 24, y: r.height / 24)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for s in shapes {
                if s.fill {
                    ctx.addPath(s.path)
                    ctx.fillPath()
                }
                if s.strokeOn {
                    ctx.setLineWidth(s.width ?? stroke)
                    ctx.setLineDash(phase: 0, lengths: s.dash)
                    ctx.addPath(s.path)
                    ctx.strokePath()
                }
            }
            return true
        }
        img.isTemplate = template
        return img
    }

    // MARK: - 解析(启动后按需解析、缓存)

    struct Shape: @unchecked Sendable {
        let path: CGPath
        let fill: Bool
        let strokeOn: Bool
        let width: CGFloat?
        let dash: [CGFloat]
    }

    nonisolated(unsafe) private static var cache: [String: [Shape]] = [:]
    private static let lock = NSLock()

    static func shapes(_ name: String) -> [Shape]? {
        lock.lock()
        defer { lock.unlock() }
        if let c = cache[name] { return c }
        guard let key = resolve(name), let src = svg[key] else { return nil }
        let s = parse(src)
        cache[name] = s
        return s
    }

    static func parse(_ src: String) -> [Shape] {
        var out: [Shape] = []
        let scanner = src.components(separatedBy: "<").dropFirst()
        for raw in scanner {
            let tag = raw.prefix { $0.isLetter }
            var attrs: [String: String] = [:]
            let re = try! NSRegularExpression(pattern: #"([a-zA-Z-]+)="([^"]*)""#)
            let ns = raw as NSString
            for m in re.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
                attrs[ns.substring(with: m.range(at: 1))] = ns.substring(with: m.range(at: 2))
            }
            func num(_ k: String) -> CGFloat { CGFloat(Double(attrs[k] ?? "0") ?? 0) }
            let path = CGMutablePath()
            switch tag {
            case "path": addSVGPath(attrs["d"] ?? "", to: path)
            case "rect":
                let r = CGRect(x: num("x"), y: num("y"), width: num("width"), height: num("height"))
                let rx = min(attrs["rx"] != nil ? num("rx") : 0, r.width / 2, r.height / 2)
                path.addRoundedRect(in: r, cornerWidth: rx, cornerHeight: rx)
            case "circle": path.addEllipse(in: CGRect(x: num("cx") - num("r"), y: num("cy") - num("r"), width: num("r") * 2, height: num("r") * 2))
            default: continue
            }
            let fill = attrs["fill"] == "currentColor"
            let strokeOn = attrs["stroke"] != "none"
            let dash = (attrs["stroke-dasharray"] ?? "").split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0).map { CGFloat($0) } }
            out.append(Shape(path: path, fill: fill, strokeOn: strokeOn, width: attrs["stroke-width"].flatMap { Double($0) }.map { CGFloat($0) }, dash: dash))
        }
        return out
    }

    /// SVG path 数据(M L H V C S Q T A Z,大小写均支持)
    static func addSVGPath(_ d: String, to p: CGMutablePath) {
        var tokens: [String] = []
        var cur = ""
        func flush() {
            if !cur.isEmpty { tokens.append(cur) }
            cur = ""
        }
        var prev: Character = " "
        for ch in d {
            if ch.isLetter && ch != "e" {
                flush()
                tokens.append(String(ch))
            } else if ch == "-" && prev != "e" {
                flush()
                cur.append(ch)
            } else if ch == "." && cur.contains(".") {
                flush()
                cur.append(ch)
            } else if ch == " " || ch == "," {
                flush()
            } else {
                cur.append(ch)
            }
            prev = ch
        }
        flush()

        var i = 0
        var cmd: Character = "M"
        var pt = CGPoint.zero, start = CGPoint.zero, lastCtrl: CGPoint?
        func n() -> CGFloat {
            defer { i += 1 }
            return i < tokens.count ? CGFloat(Double(tokens[i]) ?? 0) : 0
        }
        func hasNum() -> Bool { i < tokens.count && Double(tokens[i]) != nil }
        while i < tokens.count {
            if let c = tokens[i].first, tokens[i].count == 1, c.isLetter {
                cmd = c
                i += 1
            }
            let rel = cmd.isLowercase
            let o = rel ? pt : .zero
            switch cmd.uppercased().first! {
            case "M":
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.move(to: pt)
                start = pt
                cmd = rel ? "l" : "L"  // M 之后的坐标对按 L 处理
                lastCtrl = nil
            case "L":
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.addLine(to: pt)
                lastCtrl = nil
            case "H":
                pt.x = (rel ? pt.x : 0) + n()
                p.addLine(to: pt)
                lastCtrl = nil
            case "V":
                pt.y = (rel ? pt.y : 0) + n()
                p.addLine(to: pt)
                lastCtrl = nil
            case "C":
                let c1 = CGPoint(x: o.x + n(), y: o.y + n()), c2 = CGPoint(x: o.x + n(), y: o.y + n())
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.addCurve(to: pt, control1: c1, control2: c2)
                lastCtrl = c2
            case "S":
                let c1 = lastCtrl.map { CGPoint(x: 2 * pt.x - $0.x, y: 2 * pt.y - $0.y) } ?? pt
                let c2 = CGPoint(x: o.x + n(), y: o.y + n())
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.addCurve(to: pt, control1: c1, control2: c2)
                lastCtrl = c2
            case "Q":
                let c = CGPoint(x: o.x + n(), y: o.y + n())
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.addQuadCurve(to: pt, control: c)
                lastCtrl = c
            case "T":
                let c = lastCtrl.map { CGPoint(x: 2 * pt.x - $0.x, y: 2 * pt.y - $0.y) } ?? pt
                pt = CGPoint(x: o.x + n(), y: o.y + n())
                p.addQuadCurve(to: pt, control: c)
                lastCtrl = c
            case "A":
                let rx = abs(n()), ry = abs(n()), rot = n() * .pi / 180, large = n() != 0, sweep = n() != 0
                let to = CGPoint(x: o.x + n(), y: o.y + n())
                addArc(p, from: pt, to: to, rx: rx, ry: ry, phi: rot, large: large, sweep: sweep)
                pt = to
                lastCtrl = nil
            case "Z":
                p.closeSubpath()
                pt = start
                lastCtrl = nil
            default:
                i += 1
            }
            // 同一命令后续的隐式坐标组
            if cmd.uppercased() != "Z", !hasNum(), i < tokens.count, Double(tokens[i]) == nil {
                continue
            }
        }
    }

    /// SVG 端点参数化椭圆弧 → 中心参数化(W3C SVG 附录 F.6)
    static func addArc(_ p: CGMutablePath, from a: CGPoint, to b: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat, phi: CGFloat, large: Bool, sweep: Bool) {
        guard rx0 > 0, ry0 > 0, a != b else {
            p.addLine(to: b)
            return
        }
        var rx = rx0, ry = ry0
        let cosP = cos(phi), sinP = sin(phi)
        let dx = (a.x - b.x) / 2, dy = (a.y - b.y) / 2
        let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coef = sqrt(max(0, num / den))
        if large == sweep { coef = -coef }
        let cx1 = coef * rx * y1 / ry, cy1 = -coef * ry * x1 / rx
        let cx = cosP * cx1 - sinP * cy1 + (a.x + b.x) / 2
        let cy = sinP * cx1 + cosP * cy1 + (a.y + b.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let s: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let d = (ux * vx + uy * vy) / (hypot(ux, uy) * hypot(vx, vy))
            return s * acos(min(max(d, -1), 1))
        }
        let t1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var dt = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi }
        if sweep && dt < 0 { dt += 2 * .pi }
        let t = CGAffineTransform(translationX: cx, y: cy).rotated(by: phi).scaledBy(x: rx, y: ry)
        p.addRelativeArc(center: .zero, radius: 1, startAngle: t1, delta: dt, transform: t)
    }
}

/// 文字 + 自绘图标(替代 `Label(_, systemImage:)`)
public struct PBoxLabel: View {
    let title: String
    let icon: String
    let size: CGFloat

    public init(_ title: String, icon: String, size: CGFloat = 14) {
        self.title = title
        self.icon = icon
        self.size = size
    }

    public var body: some View {
        HStack(spacing: 4) {
            PBoxIcon(icon, size: size)
            Text(title)
        }
    }
}
