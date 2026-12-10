#if DEBUG
    import AppKit
    import NoteKit
    import PBoxKit

    /// Debug 自检(壳的 PBOX_SELFTEST 触发 `.hotkey("__selftest")`)。逻辑进程在自检时把数据放到
    /// `$PBOX_SELFTEST/note-data`(不碰真实笔记)。走:开窗 → 实时渲染(标记隐藏/活动块显示)→ 复选框 →
    /// 回车续列表 → 输入法组字 → 自动保存落盘 → 侧栏 → 全局搜索 → 折叠 → 联动追加 → 源码模式;
    /// 结果写 `$PBOX_SELFTEST/note.json` + 各阶段 PNG。
    @MainActor
    enum NoteSelfTest {
        static let sample = """
            # 悬浮笔记自检

            正文 **粗体**、*斜体*、~~删除线~~、`行内代码` 和 [链接](https://example.com)。

            ## 清单
            - [ ] 待办一
            - [x] 已完成
            - [ ] 一个很长很长的待办事项,用来检查折行之后第二行是否和第一行的正文对齐,而不是顶到复选框下面去
            - 项目一
            1. 第一步

            > 引用一段话

            ```swift
            let a = 1 // **不是粗体**
            ```

            ---
            中文段落,测试一下行高与换行是否正常,足够长才能看出折行之后的缩进对齐效果如何如何如何如何如何。

            """

        static func run(_ manager: NoteManager) {
            guard let out = ProcessInfo.processInfo.environment["PBOX_SELFTEST"] else { return }
            let dir = URL(fileURLWithPath: out)
            Task {
                var r: [String: Any] = [:]
                var fails: [String] = []
                func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
                defer {}
                guard let w = await manager.show(1) else {
                    fails.append("窗口 1 没打开(逻辑进程未就绪)")
                    write(dir, r, fails)
                    return
                }
                try? await Task.sleep(for: .milliseconds(400))
                let e = w.editor
                r["frame"] = "\(w.panel.frame)"
                check(w.panel.frame.width >= 320 && w.panel.frame.height >= 220, "窗口尺寸小于最小值")
                check(w.panel.isVisible, "窗口不可见")
                r["path"] = w.state.path
                check(w.state.path.contains("note-data"), "自检没有隔离到 note-data(会写到真实笔记目录)")

                // 1. 实时渲染:光标在末尾,其它块标记隐藏
                // 图片:先存一张,再插进正文
                let img = NSImage(size: NSSize(width: 160, height: 60), flipped: false) { rect in
                    NSColor.systemTeal.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
                    NSAttributedString(string: "图片", attributes: [.font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.white]).draw(at: CGPoint(x: 56, y: 16))
                    return true
                }
                var text = sample
                if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    let rel: String? = try? await manager.ctx.call(
                        "note.saveImage", NoteImage(win: "note", dataUrl: "data:image/png;base64," + png.base64EncodedString(), notePath: w.state.path))
                    r["image"] = rel ?? "nil"
                    check(rel?.hasPrefix("images/") == true, "saveImage 返回 \(rel ?? "nil")")
                    if let rel { text += "![](\(rel))\n" }
                }
                text += "\n"
                e.setText(text, selection: NSRange(location: (text as NSString).length, length: 0))
                try? await Task.sleep(for: .milliseconds(300))
                let ts = e.storage
                func fontSize(at i: Int) -> CGFloat { (ts.attribute(.font, at: i, effectiveRange: nil) as? NSFont)?.pointSize ?? -1 }
                check(fontSize(at: 0) < 1, "非活动标题的 # 没有隐藏(字号 \(fontSize(at: 0)))")
                check(fontSize(at: 2) >= 20, "一级标题字号不对(\(fontSize(at: 2)))")
                let ns = ts.string as NSString
                let boldR = ns.range(of: "粗体")
                check(fontSize(at: boldR.location - 1) < 1, "非活动的 ** 没有隐藏")
                let boldFont = ts.attribute(.font, at: boldR.location, effectiveRange: nil) as? NSFont
                check(boldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true, "粗体没有加粗")
                let cb = ns.range(of: "[ ]")
                check(ts.attribute(.noteCheckbox, at: cb.location, effectiveRange: nil) != nil, "复选框占位属性缺失")
                let codeR = ns.range(of: "不是粗体")
                check((ts.attribute(.font, at: codeR.location, effectiveRange: nil) as? NSFont)?.isFixedPitch == true, "代码块不是等宽")
                check(ts.attribute(.noteDecor, at: codeR.location, effectiveRange: nil) != nil, "代码块没有底色装饰")
                if let rel = r["image"] as? String, rel != "nil" {
                    let ir = ns.range(of: "![](")
                    let decor = ts.attribute(.noteDecor, at: ir.location, effectiveRange: nil) as? NoteDecor
                    if case .image = decor?.kind {} else { fails.append("图片行没有内联显示") }
                }
                render(w.panel, dir.appendingPathComponent("note-1-rendered.png"))
                w.panel.appearance = NSAppearance(named: .aqua)
                try? await Task.sleep(for: .milliseconds(200))
                render(w.panel, dir.appendingPathComponent("note-1-light.png"))
                w.panel.appearance = nil

                // 2. 光标进标题:显示原始标记
                e.textView.setSelectedRange(NSRange(location: 3, length: 0))
                e.updateActiveBlock()
                check(fontSize(at: 0) >= 20, "活动块的 # 没有显示出来")
                check(fontSize(at: boldR.location - 1) < 1, "光标在标题时正文段的 ** 不该显示")
                render(w.panel, dir.appendingPathComponent("note-2-active-heading.png"))

                // 3. 复选框切换
                e.textView.setSelectedRange(NSRange(location: (ts.string as NSString).length, length: 0))
                e.updateActiveBlock()
                let sel0 = e.textView.selectedRange()
                e.toggleCheckboxForTest(at: cb.location)
                check((ts.string as NSString).substring(with: cb) == "[x]", "点复选框没有切换成 [x]")
                check(e.textView.selectedRange() == sel0, "切换复选框移动了光标")
                e.textView.undoManager?.undo()
                r["undoCheckbox"] = (ts.string as NSString).substring(with: cb)

                // 4. 回车续列表 / 空项结束
                let item = (ts.string as NSString).range(of: "- 项目一")
                e.textView.setSelectedRange(NSRange(location: item.upperBound, length: 0))
                _ = e.handleNewline()
                let after = (ts.string as NSString).substring(with: NSRange(location: item.upperBound, length: 3))
                check(after == "\n- ", "回车没有续无序列表(得到 \(after.debugDescription))")
                _ = e.handleNewline()
                let after2 = (ts.string as NSString).substring(with: NSRange(location: item.upperBound, length: 2))
                check(after2 == "\n\n", "空列表项回车没有结束列表(得到 \(after2.debugDescription))")
                let num = (ts.string as NSString).range(of: "1. 第一步")
                e.textView.setSelectedRange(NSRange(location: num.upperBound, length: 0))
                _ = e.handleNewline()
                check((ts.string as NSString).substring(with: NSRange(location: num.upperBound, length: 4)) == "\n2. ", "回车没有续有序列表")

                // 5. 中文输入法组字:组字中不重设样式,提交后补设
                let end = (ts.string as NSString).length
                e.textView.setSelectedRange(NSRange(location: end, length: 0))
                e.textView.insertText("**", replacementRange: NSRange(location: NSNotFound, length: 0))
                e.textView.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                r["markedDuringIME"] = e.textView.hasMarkedText()
                e.processPending()
                e.textView.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
                e.textView.insertText("**", replacementRange: NSRange(location: NSNotFound, length: 0))
                e.processPending()
                let tail = (ts.string as NSString).range(of: "**中文**", options: .backwards)
                check(tail.location != NSNotFound, "组字提交后文本不对")
                if tail.location != NSNotFound {
                    let f = ts.attribute(.font, at: tail.location + 2, effectiveRange: nil) as? NSFont
                    check(f?.fontDescriptor.symbolicTraits.contains(.bold) == true, "组字提交后没有补设粗体样式")
                }
                r["doc"] = e.doc.lines.count

                // 6. 自动保存(900ms 防抖)落盘
                e.textView.didChangeText()
                try? await Task.sleep(for: .milliseconds(1600))
                let disk = (try? String(contentsOfFile: w.state.path, encoding: .utf8)) ?? ""
                check(disk == e.string, "自动保存没有落盘(磁盘 \(disk.count) 字 / 编辑器 \(e.string.count) 字)")
                check(w.state.saved, "保存状态没回到「已保存」")

                // 7. 侧栏
                w.toggleTree()
                try? await Task.sleep(for: .milliseconds(700))
                r["tree"] = w.state.tree.map(\.name)
                check(!w.state.tree.isEmpty, "侧栏目录树为空")
                render(w.panel, dir.appendingPathComponent("note-3-sidebar.png"))

                // 8. 全局搜索
                w.state.searchQuery = "粗体"
                w.openSearch()
                try? await Task.sleep(for: .milliseconds(600))
                r["hits"] = w.state.hits.map { "\($0.name)×\($0.count)" }
                check(!w.state.hits.isEmpty, "全局搜索没有命中")
                render(w.panel, dir.appendingPathComponent("note-4-search.png"))
                w.closeSearch()
                w.toggleTree()
                try? await Task.sleep(for: .milliseconds(400))

                // 9. 源码模式
                w.toggleSource()
                try? await Task.sleep(for: .milliseconds(200))
                check((ts.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true, "源码模式不是等宽")
                render(w.panel, dir.appendingPathComponent("note-5-source.png"))
                w.toggleSource()

                // 10. 折叠 / 展开
                let before = w.panel.frame
                w.toggleCollapse()
                try? await Task.sleep(for: .milliseconds(500))
                r["collapsedFrame"] = "\(w.panel.frame)"
                check(abs(w.panel.frame.height - 34) < 1, "折叠后高度不是 34")
                check(w.panel.frame.width >= 280 && w.panel.frame.width <= 760, "折叠条宽度不在 280–760")
                check(abs(w.panel.frame.maxY - before.maxY) < 1, "折叠时顶边移动了")
                render(w.panel, dir.appendingPathComponent("note-6-collapsed.png"))
                w.toggleCollapse()
                try? await Task.sleep(for: .milliseconds(500))
                check(abs(w.panel.frame.height - before.height) < 1, "展开后没恢复原高度")

                // 11. 联动追加(note.createFromText → emit open → 窗口重载)
                let _: PBoxAny? = try? await manager.ctx.call("note.createFromText", NoteFromText(text: "联动内容 123", source: "自检"))
                try? await Task.sleep(for: .milliseconds(1200))
                check(e.string.contains("> 来自自检\n联动内容 123"), "联动追加后窗口没有重载出新内容")

                // 12. 框架记忆落盘
                w.reportFrame()
                try? await Task.sleep(for: .milliseconds(500))
                let frameFile = dir.appendingPathComponent("note-data/notes/floating_note_frame_1.json")
                let frameText = (try? String(contentsOf: frameFile, encoding: .utf8)) ?? ""
                r["frameFile"] = frameText
                check(frameText.hasPrefix("{\"x\":"), "框架记忆文件没写")
                check(frameText.contains("\"collapsed\":false"), "展开后框架记忆仍是折叠态")

                // 12b. 性能:3000 行混合文档整篇载入 + 单次按键增量
                let big = (0..<3000).map { i -> String in
                    switch i % 6 {
                    case 0: return "## 小节 \(i)"
                    case 1: return "正文 **粗体** 和 `代码` 以及 [链接](https://x.y/\(i)) 第 \(i) 行"
                    case 2: return "- [ ] 任务 \(i)"
                    case 3: return "> 引用 \(i)"
                    case 4: return "1. 有序 \(i)"
                    default: return ""
                    }
                }.joined(separator: "\n")
                let saved = e.string
                var t0 = Date()
                e.setText(big, selection: NSRange(location: 0, length: 0))
                let loadMs = Int(Date().timeIntervalSince(t0) * 1000)
                let mid = (e.string as NSString).range(of: "第 1501 行")
                e.textView.setSelectedRange(NSRange(location: mid.location, length: 0))
                e.updateActiveBlock()
                t0 = Date()
                for _ in 0..<20 { e.textView.insertText("字", replacementRange: NSRange(location: NSNotFound, length: 0)) }
                let keyMs = Date().timeIntervalSince(t0) * 1000 / 20
                r["perf"] = ["load3000Ms": loadMs, "keystrokeMs": String(format: "%.2f", keyMs), "reparsedLines": e.doc.lastReparsedCount]
                check(loadMs < 3000, "3000 行载入太慢:\(loadMs)ms")
                check(keyMs < 40, "单次按键太慢:\(keyMs)ms")
                check(e.doc.lastReparsedCount <= 3, "按键重解析了 \(e.doc.lastReparsedCount) 行(应只重解析当前行)")
                e.setText(saved)
                w.saveNow()
                try? await Task.sleep(for: .milliseconds(300))

                // 13. 第二个窗口 + 关闭语义(#1 隐藏 / #N 销毁)
                if let w2 = await manager.show(2) {
                    try? await Task.sleep(for: .milliseconds(300))
                    r["window2"] = w2.state.title
                    w2.close()
                    try? await Task.sleep(for: .milliseconds(400))
                    check(manager.windows[2] == nil, "关闭 #2 后没有销毁")
                }
                w.close()
                try? await Task.sleep(for: .milliseconds(400))
                check(manager.windows[1] != nil && !w.panel.isVisible, "关闭 #1 应该只是隐藏")
                write(dir, r, fails)
            }
        }

        static func write(_ dir: URL, _ r: [String: Any], _ fails: [String]) {
            var out = r
            out["failures"] = fails
            if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: dir.appendingPathComponent("note.json"))
            }
        }

        static func render(_ window: NSWindow, _ url: URL) {
            guard let view = window.contentView else { return }
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                NSColor.windowBackgroundColor.setFill()
                bounds.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    extension NoteEditor {
        func toggleCheckboxForTest(at location: Int) {
            var eff = NSRange()
            guard let on = storage.attribute(.noteCheckbox, at: location, effectiveRange: &eff) as? NSNumber else { return }
            let mark = NSRange(location: eff.location + 1, length: 1)
            let sel = textView.selectedRange()
            replace(mark, with: on.boolValue ? " " : "x")
            textView.setSelectedRange(sel)
        }
    }
#endif
