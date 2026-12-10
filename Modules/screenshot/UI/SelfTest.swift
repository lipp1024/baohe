#if DEBUG
    import AppKit
    import CoreImage.CIFilterBuiltins
    import PBoxKit

    /// Debug 自检(壳的 PBOX_SELFTEST 触发 `.hotkey("__selftest")`)。不需要屏幕录制权限:
    /// 用合成图当「屏幕」,走覆盖层 → 悬停 → 框选 → 标注 → 原分辨率导出 → OCR → 二维码 → 钉图全链路。
    /// 结果写 `$PBOX_SELFTEST/screenshot.json` + 各阶段 PNG。
    @MainActor
    enum ShotSelfTest {
        static func run(_ model: ShotModel) {
            guard let out = ProcessInfo.processInfo.environment["PBOX_SELFTEST"] else { return }
            let dir = URL(fileURLWithPath: out)
            Task {
                var r: [String: Any] = [:]
                var fails: [String] = []
                func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
                let oldFloat = model.cfg.float
                model.patch(ShotCfg(float: false))

                // 0. 真实截屏(有权限才测;记延迟)
                if let svc = model.service {
                    r["permission"] = svc.hasPermission
                    if svc.hasPermission {
                        let t0 = Date()
                        let shots = (try? await svc.captureDisplays()) ?? []
                        r["realCaptureMs"] = Int(Date().timeIntervalSince(t0) * 1000)
                        r["realCaptureDisplays"] = shots.map { "\($0.image.width)x\($0.image.height)@\($0.scale)" }
                    }
                    r["windowRects"] = svc.windowRects().count
                } else {
                    fails.append("capture 能力未取到")
                }

                // 1. 合成「屏幕」
                guard let screen = NSScreen.main else { return }
                let frame = screen.frame, scale = screen.backingScaleFactor
                let img = synthetic(size: frame.size, scale: scale)
                let textRect = CGRect(x: frame.minX + 100, y: frame.maxY - 260, width: 760, height: 160)  // 全局点坐标
                let fakeWin = PBoxWindowRect(frame: CGRect(x: frame.minX + 80, y: frame.maxY - 300, width: 820, height: 240), owner: "自检窗口", title: "", windowID: 1)
                let shot = PBoxDisplayShot(displayID: 1, frame: frame, scale: scale, image: img)
                let c = model.capture
                c.present([shot], windows: [fakeWin], ocr: false)
                try? await Task.sleep(for: .milliseconds(300))
                let overlay = NSApp.windows.first { $0 is OverlayPanel && $0.isVisible }
                r["overlayKey"] = overlay?.isKeyWindow ?? false
                r["keyAfterPresent"] = NSApp.keyWindow.map { "\(type(of: $0)) \($0.identifier?.rawValue ?? "")" } ?? "nil"
                r["appActive"] = NSApp.isActive
                check(overlay != nil, "覆盖层未显示")
                if let o = overlay { render(o, dir.appendingPathComponent("shot-1-select.png")) }

                // 2. 悬停整窗
                c.moved(to: CGPoint(x: fakeWin.frame.midX, y: fakeWin.frame.midY))
                try? await Task.sleep(for: .milliseconds(250))
                check(c.hover?.owner == "自检窗口", "悬停窗口未高亮")
                if let o = overlay { render(o, dir.appendingPathComponent("shot-2-hover.png")) }

                // 3. 框选 → 内联编辑
                c.down(at: CGPoint(x: textRect.minX, y: textRect.maxY), index: 0)
                c.dragged(to: CGPoint(x: textRect.midX, y: textRect.midY))
                c.dragged(to: CGPoint(x: textRect.maxX, y: textRect.minY))
                c.up(at: CGPoint(x: textRect.maxX, y: textRect.minY))
                guard let ed = c.editor else {
                    fails.append("框选后没进入编辑态(phase=\(c.phase))")
                    return finish(r, fails, dir, model, oldFloat)
                }
                r["cropPixels"] = "\(ed.base.width)x\(ed.base.height)"
                check(ed.base.width == Int((textRect.width * scale).rounded()), "裁剪像素宽不对:\(ed.base.width)")
                try? await Task.sleep(for: .milliseconds(200))
                if let o = overlay { render(o, dir.appendingPathComponent("shot-3-edit.png")) }

                // 3b. 原位文字层(Live Text)+ 选中文字气泡(选区无公开 API 可设,气泡直接调出来看样子)
                if let live = c.liveLayer {
                    let ok = await live.waitForAnalysis()
                    r["liveTextReady"] = ok
                    r["liveText"] = live.recognizedText
                    r["liveTextVisible"] = !live.isHidden
                    check(live.recognizedText.contains("Baohe") || live.recognizedText.contains("宝盒"), "编辑态 Live Text 没认出文字")
                    if live.window != nil {
                        live.showBubble("宝盒截图自检 Baohe 2026", at: live.convert(CGPoint(x: live.bounds.midX, y: live.bounds.maxY - 20), to: nil))
                        check(live.bubbleShown, "选中文字气泡没弹出")
                        try? await Task.sleep(for: .milliseconds(150))
                        if let o = overlay { render(o, dir.appendingPathComponent("shot-3b-textpop.png")) }
                        live.hideBubble()
                    }
                } else {
                    fails.append("编辑态没有原位文字层")
                }

                // 4. 标注:矩形 / 箭头 / 马赛克 / 文字(合成鼠标事件)
                @MainActor func drag(_ tool: ShotTool, _ a: CGPoint, _ b: CGPoint) {
                    ed.tool = tool
                    guard let w = ed.window else { return }
                    @MainActor func ev(_ t: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
                        let wp = ed.convert(CGPoint(x: p.x * ed.bounds.width, y: p.y * ed.bounds.height), to: nil)
                        return NSEvent.mouseEvent(with: t, location: wp, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    }
                    ed.mouseDown(with: ev(.leftMouseDown, a))
                    ed.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)))
                    ed.mouseDragged(with: ev(.leftMouseDragged, b))
                    ed.mouseUp(with: ev(.leftMouseUp, b))
                }
                // 取色:色块 + HEX/RGB 按钮
                drag(.dropper, CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.32, y: 0.32))
                r["swatch"] = c.swatch.current?.hex ?? "nil"
                check(c.swatch.isShown, "取色后没出色块")
                try? await Task.sleep(for: .milliseconds(150))
                if let o = overlay { render(o, dir.appendingPathComponent("shot-3c-dropper.png")) }
                ed.tool = .none
                check(!c.swatch.isShown, "切走取色后色块还在")
                drag(.rect, CGPoint(x: 0.05, y: 0.1), CGPoint(x: 0.4, y: 0.9))
                drag(.arrow, CGPoint(x: 0.9, y: 0.9), CGPoint(x: 0.6, y: 0.3))
                drag(.mosaic, CGPoint(x: 0.45, y: 0.05), CGPoint(x: 0.6, y: 0.5))
                drag(.text, CGPoint(x: 0.62, y: 0.6), CGPoint(x: 0.62, y: 0.6))
                if let tv = ed.subviews.compactMap({ $0 as? MarkTextView }).first {
                    tv.insertText("标注 OK", replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                ed.commitText()
                r["marks"] = ed.marks.count
                check(ed.marks.count == 4, "标注数应为 4,实际 \(ed.marks.count)")
                ed.tool = .none
                try? await Task.sleep(for: .milliseconds(150))
                if let o = overlay { render(o, dir.appendingPathComponent("shot-4-marks.png")) }
                let exported = ed.renderImage()
                r["exportPixels"] = exported.map { "\($0.width)x\($0.height)" } ?? "nil"
                check(exported?.width == ed.base.width, "导出不是原图分辨率")
                if let e = exported, let d = ShotModel.png(e) { try? d.write(to: dir.appendingPathComponent("shot-5-export.png")) }
                ed.undo()
                check(ed.marks.count == 3, "撤销后应为 3")

                // 5. OCR(离线,走逻辑进程 Vision)+ 二维码
                let (text, boxes) = await model.recognizeText(ed.base)
                r["ocrText"] = text
                r["ocrBoxes"] = boxes.count
                check(text.contains("Baohe") || text.contains("宝盒"), "OCR 没认出文字:\(text)")
                let lines = OcrLayout.buildLines(boxes)
                r["ocrLayout"] = OcrLayout.apply(lines, .multiPara)
                let codes = await model.detectCodes(img)
                r["qr"] = codes.map(\.value)
                check(codes.contains { $0.value == "https://example.com/selftest" }, "二维码没识别出来")
                c.cancel()
                check(!(NSApp.windows.contains { $0 is OverlayPanel && $0.isVisible }), "取消后覆盖层还在")

                // 6. 钉图
                model.pins.open(exported ?? ed.base, scale: scale, at: textRect)
                try? await Task.sleep(for: .milliseconds(900))
                if let pin = model.pins.pins.last {
                    r["pinFrame"] = "\(pin.frame)"
                    r["pinKey"] = pin.isKeyWindow
                    render(pin, dir.appendingPathComponent("shot-6-pin.png"))
                    let live = pin.pinView.live
                    r["pinLiveText"] = await live.waitForAnalysis() ? live.recognizedText : "(未完成)"
                    live.showBubble("Hello OCR", at: live.convert(CGPoint(x: live.bounds.midX, y: live.bounds.midY), to: nil))
                    check(live.bubbleShown, "钉图选中文字气泡没弹出")
                    try? await Task.sleep(for: .milliseconds(150))
                    render(pin, dir.appendingPathComponent("shot-6b-pin-textpop.png"))
                    live.debugShowTranslated("你好,文字识别 12345(译文态样式自检)")
                    try? await Task.sleep(for: .milliseconds(150))
                    render(pin, dir.appendingPathComponent("shot-6c-pin-translated.png"))
                    live.hideBubble()
                    pin.pinView.zoom(by: 0.8)
                    r["pinZoomed"] = "\(pin.frame.size)"
                    pin.pinView.closePin()
                }
                check(model.pins.pins.isEmpty, "钉图没关掉")
                finish(r, fails, dir, model, oldFloat)
            }
        }

        private static func finish(_ r: [String: Any], _ fails: [String], _ dir: URL, _ model: ShotModel, _ oldFloat: Bool?) {
            model.capture.cancel()
            var cfg = ShotCfg()
            cfg.float = oldFloat ?? true
            model.patch(cfg)
            var out = r
            out["failures"] = fails
            if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: dir.appendingPathComponent("screenshot.json"))
            }
        }

        /// 白底 + 中英文大字 + 红块 + 二维码
        static func synthetic(size: CGSize, scale: CGFloat) -> CGImage {
            let w = Int(size.width * scale), h = Int(size.height * scale)
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.scaleBy(x: scale, y: scale)
            ctx.setFillColor(NSColor(white: 0.97, alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: NSColor.black]
            NSAttributedString(string: "宝盒截图自检 Baohe 2026", attributes: attr).draw(at: CGPoint(x: 120, y: size.height - 170))
            NSAttributedString(string: "Hello OCR 12345", attributes: attr).draw(at: CGPoint(x: 120, y: size.height - 235))
            NSGraphicsContext.restoreGraphicsState()
            ctx.setFillColor(NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 1000, y: size.height - 260, width: 120, height: 120))
            let f = CIFilter.qrCodeGenerator()
            f.message = Data("https://example.com/selftest".utf8)
            if let qr = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)), let cg = CIContext().createCGImage(qr, from: qr.extent) {
                ctx.interpolationQuality = .none
                ctx.draw(cg, in: CGRect(x: 1200, y: size.height - 400, width: 260, height: 260))
            }
            return ctx.makeImage()!
        }

        /// 覆盖层的冻屏图是 layer.contents,cacheDisplay 画不出来 → 先渲染 layer 树再叠 AppKit 绘制
        static func render(_ w: NSWindow, _ url: URL) {
            guard let v = w.contentView else { return }
            v.layoutSubtreeIfNeeded()
            let s = w.backingScaleFactor
            let pw = Int(v.bounds.width * s), ph = Int(v.bounds.height * s)
            guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            ctx.scaleBy(x: s, y: s)
            v.layer?.render(in: ctx)
            guard let img = ctx.makeImage() else { return }
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }
#endif
