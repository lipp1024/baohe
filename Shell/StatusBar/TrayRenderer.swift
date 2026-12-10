import AppKit

/// 托盘图标绘制。全部矢量 + 模板图(isTemplate 只设一次),系统按菜单栏明暗自动反色,
/// 不再有 0.4.x「set_icon 重置 template 位 → 补设之间闪一帧黑图」的问题。
enum TrayRenderer {
    /// 宝盒品牌皇冠(5 尖 + 珠尖 + 底座横带 + 中心宝石),与 0.4.x 同一几何(26×22 设计稿)。
    static let crown: NSImage = {
        let design = CGSize(width: 26, height: 22)
        let size = CGSize(width: 20, height: 17)
        let img = NSImage(size: size, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width / design.width, rect.height / design.height)
            ctx.translateBy(x: (rect.width - design.width * s) / 2, y: (rect.height - design.height * s) / 2)
            ctx.scaleBy(x: s, y: s)
            ctx.setFillColor(NSColor.black.cgColor)
            let body: [CGPoint] = [
                .init(x: 3, y: 8), .init(x: 7, y: 13), .init(x: 9, y: 6.5), .init(x: 11.5, y: 11), .init(x: 13, y: 3.5),
                .init(x: 14.5, y: 11), .init(x: 17, y: 6.5), .init(x: 19, y: 13), .init(x: 23, y: 8),
                .init(x: 23, y: 19), .init(x: 3, y: 19),
            ]
            ctx.addLines(between: body)
            ctx.closePath()
            ctx.fillPath()
            for (x, y) in [(3.0, 8.0), (9.0, 6.5), (13.0, 3.5), (17.0, 6.5), (23.0, 8.0)] {
                ctx.fillEllipse(in: CGRect(x: x - 1.6, y: y - 1.6, width: 3.2, height: 3.2))
            }
            // 镂空:底座横带缝 + 中心宝石
            ctx.setBlendMode(.clear)
            ctx.fill(CGRect(x: 3, y: 15.5, width: 20, height: 1))
            ctx.addLines(between: [.init(x: 13, y: 16.5), .init(x: 14.3, y: 18), .init(x: 13, y: 19.5), .init(x: 11.7, y: 18)])
            ctx.closePath()
            ctx.fillPath()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "宝盒"
        return img
    }()

    /// 文本模式的属性:等宽数字,数字跳动时宽度不抖(宽度抖动会让刘海屏把图标挤掉)。
    static func textAttributes() -> [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)]
    }

    /// 模块推来的 RGBA 位图 → NSImage(点尺寸 = 像素 / 2,模块按 2x 绘制)。
    static func image(rgba: Data, width: Int, height: Int, template: Bool) -> NSImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        guard let provider = CGDataProvider(data: rgba as CFData),
            let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        let img = NSImage(cgImage: cg, size: CGSize(width: CGFloat(width) / 2, height: CGFloat(height) / 2))
        img.isTemplate = template
        return img
    }
}
