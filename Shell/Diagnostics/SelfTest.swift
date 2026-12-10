#if DEBUG
    import AppKit
    import BaoheCore
    import PBoxProto
    import SwiftUI

    /// Debug 自检:`PBOX_SELFTEST=<输出目录>` 启动时自动跑一遍,产出 report.json + 窗口渲染 PNG,然后退出。
    /// 不需要屏幕录制权限(用 cacheDisplay 渲染视图树),供 CI/AI 在无界面权限时验证 M1 验收项:
    /// 托盘按钮存在、面板落在目标屏 visibleFrame 内、显隐状态真实、模拟唤醒后托盘与面板自愈。
    @MainActor
    enum SelfTest {
        static func runIfRequested(_ env: AppEnvironment) {
            guard let out = ProcessInfo.processInfo.environment["PBOX_SELFTEST"], !out.isEmpty else { return }
            let dir = URL(fileURLWithPath: out, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Task { @MainActor in
                var report: [String: Any] = [:]
                var failures: [String] = []
                func check(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
                // 对照册:PBOX_SELFTEST_APPEARANCE=light|dark 强制外观,同一套截图浅深各出一份
                if let ap = ProcessInfo.processInfo.environment["PBOX_SELFTEST_APPEARANCE"] {
                    NSApp.appearance = NSAppearance(named: ap == "dark" ? .darkAqua : .aqua)
                    report["appearance"] = ap
                }
                try? await Task.sleep(for: .seconds(3.5))  // 等托盘遮挡检测 + 挪位完成
                env.panel.hide()
                try? await Task.sleep(for: .milliseconds(300))

                report["displays"] = env.screens.displays.map {
                    ["uuid": $0.uuid, "frame": "\($0.frame)", "visible": "\($0.visibleFrame)", "scale": $0.scale, "primary": $0.isPrimary]
                }
                let anchor = env.statusItem.buttonAnchor
                report["statusButton"] = anchor.map { "\($0.rect)" } ?? "nil"
                report["statusVisible"] = env.statusItem.isEffectivelyVisible
                report["statusBehindNotch"] = env.statusItem.isBehindNotch
                report["statusHiddenBanner"] = env.panelStatus.statusItemHidden
                if let screen = anchor?.screen {
                    report["notch"] = ["left": "\(screen.auxiliaryTopLeftArea ?? .zero)", "right": "\(screen.auxiliaryTopRightArea ?? .zero)"]
                }
                check(anchor != nil, "状态栏按钮没有窗口")
                report["statusLeftClickRoutes"] = env.statusItem.leftClickRoutesToAction
                check(env.statusItem.leftClickRoutesToAction, "状态栏挂了常驻菜单或丢了 action,左键会弹菜单而不是面板")

                // 1. 显示面板
                env.panel.show()
                try? await Task.sleep(for: .milliseconds(600))
                let w = env.panel.window
                report["panelShown"] = ["frame": "\(w.frame)", "visible": w.isVisible, "key": w.isKeyWindow, "screen": "\(w.screen?.frame ?? .zero)"]
                // 透明度诊断:SwiftUI 内容层渲染到透明位图,取顶栏右侧与底部空白处的 alpha(期望≈0.16,=1 说明内容层画了不透明底)
                if let glass = w.contentView as? NSVisualEffectView, let host = glass.subviews.first {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        func a(_ x: Int, _ y: Int) -> String { String(format: "%.2f", rep.colorAt(x: x, y: y)?.alphaComponent ?? -1) }
                        let W = rep.pixelsWide, H = rep.pixelsHigh
                        report["alpha"] = ["headerRight": a(W - 140, 20), "headerMid": a(W / 2, 20), "bottom": a(W / 2, H - 6), "size": "\(W)x\(H)"]
                    }
                    // 有录屏权限时:截屏幕上面板区域的真实像素(含毛玻璃合成),看背景到底透没透
                    if CGPreflightScreenCaptureAccess(), let shot = try? await CaptureService.shared.captureRaw(), let s = shot.first(where: { $0.frame.intersects(w.frame) }) {
                        let px = s.pixelRect(for: w.frame)
                        if let crop = s.image.cropping(to: px) {
                            let rep = NSBitmapImageRep(cgImage: crop)
                            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("panel-onscreen.png"))
                            report["onscreen"] = "panel-onscreen.png"
                            // 同一区域、排除面板后的背景,用来量化「透出多少」
                            if let bg = try? await CaptureService.shared.captureDisplays().first(where: { $0.displayID == s.displayID }),
                                let bgCrop = bg.image.cropping(to: px)
                            {
                                try? NSBitmapImageRep(cgImage: bgCrop).representation(using: .png, properties: [:])?
                                    .write(to: dir.appendingPathComponent("panel-behind.png"))
                            }
                        }
                    }
                    report["glass"] = ["material": glass.material.rawValue, "state": glass.state.rawValue, "blending": glass.blendingMode.rawValue,
                        "opaqueWin": w.isOpaque, "bg": "\(w.backgroundColor!)", "appearance": glass.effectiveAppearance.name.rawValue,
                        "hostLayerBG": "\(String(describing: host.layer?.backgroundColor))", "hostOpaque": host.isOpaque]
                }
                check(w.isVisible, "面板 show 后不可见")
                if let s = w.screen { check(s.visibleFrame.insetBy(dx: -1, dy: -1).contains(w.frame), "面板越出所在屏 visibleFrame") }
                render(w, to: dir.appendingPathComponent("panel.png"))

                // 2. 再 toggle(快捷键路径)→ 收起
                env.panel.toggle(fromStatusItem: false)
                try? await Task.sleep(for: .milliseconds(300))
                report["panelAfterToggle"] = ["visible": w.isVisible]
                check(!w.isVisible, "toggle 后面板仍可见")

                // 3. 模拟唤醒:托盘 reassert + 面板 revalidate
                env.panel.show()
                try? await Task.sleep(for: .milliseconds(300))
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
                try? await Task.sleep(for: .milliseconds(800))
                report["afterWake"] = ["panelVisible": w.isVisible, "hideReason": env.panel.lastHideReason, "panelFrame": "\(w.frame)", "statusButton": env.statusItem.buttonAnchor.map { "\($0.rect)" } ?? "nil"]
                check(env.statusItem.buttonAnchor != nil, "唤醒后状态栏按钮丢失")
                check(w.isVisible, "唤醒后面板被意外收起(\(env.panel.lastHideReason))")
                if let s = w.screen { check(s.visibleFrame.insetBy(dx: -1, dy: -1).contains(w.frame), "唤醒后面板越界") }
                env.panel.hide()

                // 4. 设置窗口
                env.openSettings()
                try? await Task.sleep(for: .milliseconds(800))
                if let sw = NSApp.windows.first(where: { $0.title == "宝盒设置" }) {
                    var texts: [String] = []
                    if let root = sw.contentView { collectAX(root, into: &texts, depth: 0) }
                    report["settingsWindow"] = ["frame": "\(sw.frame)", "visible": sw.isVisible, "axTexts": Array(texts.prefix(60))]
                    render(sw, to: dir.appendingPathComponent("settings.png"))
                    sw.close()
                } else {
                    failures.append("设置窗口未出现")
                }

                // 4a. 模块:PBOX_SELFTEST_MODULES=a,b 启用并放上面板 → 等握手 → 经总线调用 → 渲染卡片与设置页
                let wanted = (ProcessInfo.processInfo.environment["PBOX_SELFTEST_MODULES"] ?? "")
                    .split(separator: ",").map(String.init)
                var moduleReport: [String: Any] = [:]
                if !wanted.isEmpty {
                    env.settings.update { s in
                        for id in wanted {
                            if let i = s.cards.firstIndex(where: { $0.id == id }) {
                                s.cards[i].disabled = false
                                s.cards[i].visible = true
                                s.cards[i].collapsed = false
                            }
                        }
                    }
                    try? await Task.sleep(for: .seconds(4))
                    for id in wanted {
                        var r: [String: Any] = ["installed": env.modules.isInstalled(id), "uiLoaded": env.modules.uiLoaded.contains(id)]
                        let st = env.modules.status(id)
                        r["state"] = st.state.rawValue
                        r["message"] = st.message ?? ""
                        check(st.state == .running, "模块 \(id) 未运行:\(st.state.rawValue) \(st.message ?? "")")
                        check(env.modules.uiLoaded.contains(id), "模块 \(id) 界面未装载")
                        if let m = env.registry.module(id), let probe = SelfTestProbes.method[id] {
                            do {
                                let v = try await env.modules.callProcess(id, probe, .null, timeout: 15)
                                r["probe"] = String(v.compactString().prefix(400))
                            } catch {
                                failures.append("模块 \(id) 调用 \(probe) 失败:\(error)")
                            }
                            _ = m
                        }
                        if let v = env.modules.cardView(id) {
                            let host = NSHostingView(rootView: v.padding(10).frame(width: 360))
                            let win = NSWindow(contentRect: CGRect(x: -3000, y: -3000, width: 360, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                            win.contentView = host
                            win.setContentSize(host.fittingSize)
                            render(win, to: dir.appendingPathComponent("module-\(id)-card.png"))
                        }
                        if let v = env.modules.ui(id)?.makeSettings() {
                            let host = NSHostingView(rootView: v.padding(24).frame(width: 500))
                            let win = NSWindow(contentRect: CGRect(x: -3000, y: -3000, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                            win.contentView = host
                            win.setContentSize(host.fittingSize)
                            render(win, to: dir.appendingPathComponent("module-\(id)-settings.png"))
                        }
                        moduleReport[id] = r
                    }
                    env.panel.show()
                    try? await Task.sleep(for: .milliseconds(800))
                    render(env.panel.window, to: dir.appendingPathComponent("panel-modules.png"))
                    env.panel.hide()
                }
                report["modules"] = moduleReport

                // 4a-lan. 局域网分享真实 HTTP 往返(首页 / 整文件 / Range 续传 / 路径穿越)
                if wanted.contains("lanshare") {
                    var lr: [String: Any] = [:]
                    if let dirV = try? await env.modules.callProcess("lanshare", "lan.shareDir", .null, timeout: 5), let dir = dirV.stringValue {
                        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        let probe = URL(fileURLWithPath: dir).appendingPathComponent("宝盒自检 test.txt")
                        try? Data("0123456789abcdef".utf8).write(to: probe)
                        if let info = try? await env.modules.callProcess("lanshare", "lan.start", .null, timeout: 10),
                            let port = info["port"]?.intValue, port > 0
                        {
                            lr["url"] = info["url"]?.stringValue ?? ""
                            let base = "http://127.0.0.1:\(port)"
                            func get(_ path: String, range: String? = nil) async -> (Int, String) {
                                var req = URLRequest(url: URL(string: base + path)!)
                                if let range { req.setValue(range, forHTTPHeaderField: "Range") }
                                guard let (d, r) = try? await URLSession.shared.data(for: req) else { return (0, "") }
                                return ((r as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: d, as: UTF8.self))
                            }
                            let enc = "%E5%AE%9D%E7%9B%92%E8%87%AA%E6%A3%80%20test.txt"
                            let index = await get("/")
                            let whole = await get("/dl/" + enc)
                            let part = await get("/dl/" + enc, range: "bytes=10-")
                            let escape = await get("/dl/..%2F..%2F..%2Fetc%2Fpasswd")
                            lr["index"] = index.0
                            lr["indexListsFile"] = index.1.contains("宝盒自检 test.txt")
                            lr["whole"] = "\(whole.0) \(whole.1)"
                            lr["range"] = "\(part.0) \(part.1)"
                            lr["traversal"] = escape.0
                            check(index.0 == 200 && index.1.contains("宝盒自检 test.txt"), "局域网首页没列出文件")
                            check(whole.0 == 200 && whole.1 == "0123456789abcdef", "整文件下载内容不对")
                            check(part.0 == 206 && part.1 == "abcdef", "Range 续传不对")
                            check(escape.0 == 404, "路径穿越未被拒绝")
                            let logs = try? await env.modules.callProcess("lanshare", "lan.logs", .null, timeout: 5)
                            lr["logCount"] = logs?.arrayValue?.count ?? -1
                            _ = try? await env.modules.callProcess("lanshare", "lan.stop", .null, timeout: 5)
                        } else {
                            failures.append("局域网分享启动失败")
                        }
                        try? FileManager.default.removeItem(at: probe)
                    }
                    report["lanshare"] = lr
                }

                // 4a-clip. 剪贴板真实采集链路:写系统剪贴板 → 壳轮询 → 模块入库/判重/缩略图;copy 不回采;隐私类型跳过
                if wanted.contains("clipboard") {
                    report["clipboard"] = await clipboardTest(env, dir: dir, check: check)
                }

                // 4a-shot. 截图:模块自带自检(合成图当屏幕,不需要录屏权限),结果写 screenshot.json
                if wanted.contains("screenshot") {
                    let f = dir.appendingPathComponent("screenshot.json")
                    env.modules.ui("screenshot")?.handle(.hotkey("__selftest"))
                    for _ in 0..<60 where !FileManager.default.fileExists(atPath: f.path) { try? await Task.sleep(for: .milliseconds(500)) }
                    if let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        report["screenshot"] = j
                        for x in j["failures"] as? [String] ?? [] { failures.append("截图:\(x)") }
                    } else {
                        failures.append("截图自检没有产出")
                    }
                }

                // 4a-note. 悬浮笔记:模块自带自检(数据隔离到 $PBOX_SELFTEST/note-data),结果写 note.json + 窗口 PNG
                if wanted.contains("note") {
                    let f = dir.appendingPathComponent("note.json")
                    env.modules.ui("note")?.handle(.hotkey("__selftest"))
                    for _ in 0..<80 where !FileManager.default.fileExists(atPath: f.path) { try? await Task.sleep(for: .milliseconds(500)) }
                    if let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        report["note"] = j
                        for x in j["failures"] as? [String] ?? [] { failures.append("笔记:\(x)") }
                    } else {
                        failures.append("笔记自检没有产出")
                    }
                }

                // 4a-fortune. 抽签对话框:面板打开时抽签 → 子窗口盖住整个面板、内容居中
                if wanted.contains("calendar") {
                    env.panel.show()
                    try? await Task.sleep(for: .milliseconds(600))
                    env.modules.ui("calendar")?.handle(.cardButton("fortune"))
                    try? await Task.sleep(for: .seconds(2))
                    let pw = env.panel.window
                    if let d = pw.childWindows?.first {
                        report["fortuneDialog"] = ["frame": "\(d.frame)", "panel": "\(pw.frame)", "sameFrame": d.frame == pw.frame, "key": d.isKeyWindow]
                        check(d.frame == pw.frame, "抽签对话框没有盖住面板")
                        render(pw, to: dir.appendingPathComponent("fortune-panel.png"))
                        render(d, to: dir.appendingPathComponent("fortune-dialog.png"))
                        d.cancelOperation(nil)
                        try? await Task.sleep(for: .milliseconds(300))
                        check(pw.childWindows?.isEmpty ?? true, "Esc 后抽签对话框没关")
                    } else {
                        failures.append("抽签对话框没出现")
                    }
                    env.panel.hide()
                }

                // 4a-lab. 毛玻璃实验室(PBOX_SELFTEST_GLASSLAB=1):面板后放彩色测试图,逐个材质实拍
                if ProcessInfo.processInfo.environment["PBOX_SELFTEST_GLASSLAB"] != nil, CGPreflightScreenCaptureAccess() {
                    env.panel.show()
                    try? await Task.sleep(for: .milliseconds(500))
                    let pf = env.panel.window.frame
                    let back = NSWindow(contentRect: pf.insetBy(dx: -70, dy: -30), styleMask: [.borderless], backing: .buffered, defer: false)
                    back.level = .floating
                    back.contentView = LabBackdrop()
                    back.orderFrontRegardless()
                    var lab: [String: Bool] = [:]
                    for kind in ["hud", "hudAlpha", "under", "fullScreen", "glassRegular", "glassClear"] {
                        env.panel.setBackdrop(kind)
                        if !env.panel.window.isVisible { env.panel.show() }
                        try? await Task.sleep(for: .milliseconds(700))
                        guard let shots = try? await CaptureService.shared.captureRaw(), let sh = shots.first(where: { $0.frame.intersects(pf) }),
                            let crop = sh.image.cropping(to: sh.pixelRect(for: pf.insetBy(dx: -40, dy: 0)))
                        else { continue }
                        try? NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("lab-\(kind).png"))
                        lab[kind] = env.panel.window.isVisible
                    }
                    report["glassLab"] = lab
                    env.panel.setBackdrop("hud")
                    back.orderOut(nil)
                    env.panel.hide()
                }

                // 4a-svc. 跨模块联动:日历「记到笔记」= calendar → note.createFromText(用户报过这条报错)
                if wanted.contains("calendar") && wanted.contains("note") {
                    let payload = try? JSONEncoder().encode(["text": "2026-12-10 自检联动\n- [ ] 待办", "source": "万年历"])
                    do {
                        _ = try await env.modules.service(caller: "calendar", target: "note", method: "note.createFromText", payload: payload)
                        report["serviceCalendarToNote"] = "ok"
                    } catch {
                        report["serviceCalendarToNote"] = "\(error)"
                        failures.append("日历「记到笔记」联动失败:\(error)")
                    }
                }

                // 4a'. 托盘模式(PBOX_SELFTEST_TRAY=cpu)
                if let mode = ProcessInfo.processInfo.environment["PBOX_SELFTEST_TRAY"] {
                    env.settings.update { $0.trayMode = mode }
                    try? await Task.sleep(for: .seconds(3))
                    report["tray"] = ["mode": mode, "title": env.statusItem.currentTitle, "brand": env.statusItem.isShowingBrand]
                    check(!env.statusItem.isShowingBrand, "托盘模式 \(mode) 仍显示皇冠(模块没推送或未被采用)")
                    env.settings.update { $0.trayMode = "calendar" }
                }
                // 4a''. 模块窗口(PBOX_SELFTEST_WINDOW=sysmon:ports)
                if let spec = ProcessInfo.processInfo.environment["PBOX_SELFTEST_WINDOW"], let colon = spec.firstIndex(of: ":") {
                    let mod = String(spec[..<colon]), name = String(spec[spec.index(after: colon)...])
                    env.modules.windows.op(module: mod, name: name, op: .show)
                    try? await Task.sleep(for: .seconds(3))
                    if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == ModuleWindowManager.key(mod, name) }) {
                        report["window"] = ["frame": "\(w.frame)", "visible": w.isVisible, "onScreen": w.screen != nil]
                        check(w.isVisible, "模块窗口 \(spec) 未显示")
                        render(w, to: dir.appendingPathComponent("window-\(mod)-\(name).png"))
                        env.modules.windows.op(module: mod, name: name, op: .hide)
                    } else {
                        failures.append("模块窗口 \(spec) 未创建")
                    }
                }

                // 4b'. 万年历差分导出(PBOX_SELFTEST_DUMP_MONTHS=<文件>):经总线取 2020–2030 每月 month_info
                if let path = ProcessInfo.processInfo.environment["PBOX_SELFTEST_DUMP_MONTHS"] {
                    var all: [PBoxProto.JSONValue] = []
                    for y in 2020...2030 {
                        for m in 1...12 {
                            if let v = try? await env.modules.callProcess("calendar", "cal.month", ["year": .int(Int64(y)), "month": .int(Int64(m))], timeout: 20) {
                                all.append(v)
                            }
                        }
                    }
                    if let d = try? JSONEncoder().encode(PBoxProto.JSONValue.array(all)) { try? d.write(to: URL(fileURLWithPath: path)) }
                    report["dumpMonths"] = all.count
                }

                // 4c. 真实安装链路(PBOX_SELFTEST_INSTALL=id;配合 PBOX_NO_DEV_MODULES=1 与 PBOX_MODULE_CATALOG=<catalog.json 地址>)
                if let id = ProcessInfo.processInfo.environment["PBOX_SELFTEST_INSTALL"] {
                    var r: [String: Any] = [:]
                    await env.market.refresh(force: true)
                    r["catalog"] = env.market.catalog.map { "\($0.id)@\($0.version)" }
                    r["marketError"] = env.market.error ?? ""
                    do {
                        guard let item = env.market.catalog.first(where: { $0.id == id }) else {
                            throw ModuleCatalog.CatalogError.rejected("目录里没有 \(id)")
                        }
                        let outcome = try await env.installer.installFromCatalog(item)
                        r["outcome"] = String(describing: outcome)
                        try? await Task.sleep(for: .seconds(3))
                        let st = env.modules.status(id)
                        r["stateAfterInstall"] = st.state.rawValue
                        r["uiLoaded"] = env.modules.uiLoaded.contains(id)
                        r["card"] = env.settings.settings.cards.first { $0.id == id }.map { "visible=\($0.visible)" } ?? "无卡片"
                        check(st.state == .running, "安装后 \(id) 未运行:\(st.state.rawValue)")
                        check(env.settings.settings.cards.contains { $0.id == id }, "安装后没有对账出卡片")
                        // 再装一次同版本:应识别为已安装
                        r["reinstall"] = String(describing: (try? await env.installer.installFromCatalog(item)).map { "\($0)" } ?? "失败")
                        // 卸载(保留数据)
                        await env.installer.uninstall(id, purgeData: false)
                        r["afterUninstall"] = ["installed": env.modules.isInstalled(id), "card": env.settings.settings.cards.contains { $0.id == id },
                                               "tombstone": FileManager.default.fileExists(atPath: env.paths.nativeRegistry.appendingPathComponent(".removed-\(id)").path),
                                               "dataKept": FileManager.default.fileExists(atPath: env.paths.moduleData(id).path)]
                        check(!env.modules.isInstalled(id), "卸载后仍显示已安装")
                    } catch {
                        failures.append("安装 \(id) 失败:\(error.localizedDescription)")
                    }
                    report["install"] = r
                }

                // 4b. 各设置页单独离屏渲染(验证内容与布局)
                let panes: [(String, AnyView)] = [
                    ("appearance", AnyView(AppearancePane(settings: env.settings, loginItem: env.loginItem, modules: env.modules, trayOptions: env.trayModeOptions))),
                    ("hotkeys", AnyView(HotkeysPane(settings: env.settings, hotkeys: env.hotkeys, modules: env.modules))),
                    ("modules", AnyView(ModuleStatusPane(settings: env.settings, modules: env.modules, market: env.market, installer: env.installer))),
                    ("ai", AnyView(AIModelsPane(settings: env.settings))),
                    ("about", AnyView(AboutPane(paths: env.paths, updates: env.updates))),
                ]
                for (name, view) in panes {
                    let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 18) { view }.padding(24).frame(width: 500))
                    let win = NSWindow(contentRect: CGRect(x: -3000, y: -3000, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                    win.contentView = host
                    host.setFrameSize(host.fittingSize)
                    win.setContentSize(host.fittingSize)
                    render(win, to: dir.appendingPathComponent("pane-\(name).png"))
                }

                // 4z. 更新:弹窗渲染 + (PBOX_SELFTEST_UPDATE_DMG=<dmg>)原地更新的暂存/校验/替换脚本真跑一遍
                await selfTestUpdate(env, dir: dir, report: &report, failures: &failures)
                await selfTestWizard(env, dir: dir, report: &report, failures: &failures)

                // 5. 快捷键注册结果
                report["hotkeyFailures"] = env.hotkeys.failures.map { "\($0.action)=\($0.accelerator): \($0.reason)" }
                report["settingsLoadDropped"] = env.settings.loadReport.dropped
                report["failures"] = failures
                report["ok"] = failures.isEmpty
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: dir.appendingPathComponent("report.json"))
                }
                NSApp.terminate(nil)
            }
        }

        /// 遍历无障碍树收集可见文字(证明内容真的渲染出来了,不依赖截图权限)。
        static func clipboardTest(_ env: AppEnvironment, dir: URL, check: (Bool, String) -> Void) async -> [String: Any] {
            var r: [String: Any] = [:]
            let pb = NSPasteboard.general
            // 先存下用户当前的剪贴板,测完放回去
            let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
                let n = NSPasteboardItem()
                for t in item.types { if let d = item.data(forType: t) { n.setData(d, forType: t) } }
                return n
            }
            env.settings.update { s in
                var c = s.moduleSettings["clipboard"]?.objectValue ?? [:]
                c["paused"] = .bool(false)
                s.moduleSettings["clipboard"] = .object(c)
            }
            func call(_ m: String, _ p: PBoxProto.JSONValue = .null) async -> PBoxProto.JSONValue? {
                try? await env.modules.callProcess("clipboard", m, p, timeout: 10)
            }
            func list(_ q: String) async -> [PBoxProto.JSONValue] {
                await call("clip.list", ["query": .string(q), "limit": 20])?.arrayValue ?? []
            }
            let tag = "宝盒自检\(Int.random(in: 100_000...999_999))"
            // 文本 + 判重
            pb.clearContents()
            pb.setString("\(tag) 你好 hello", forType: .string)
            try? await Task.sleep(for: .seconds(1.2))
            pb.clearContents()
            pb.setString("\(tag) 你好 hello", forType: .string)
            try? await Task.sleep(for: .seconds(1.2))
            let texts = await list(tag)
            r["textCount"] = texts.count
            check(texts.count == 1 && texts.first?["kind"]?.stringValue == "text", "剪贴板文本未入库或判重失败(\(texts.count) 条)")
            let textID = texts.first?["id"] ?? .null
            if let d = await call("clip.get", ["id": textID]) {
                check(d["text"]?.stringValue == "\(tag) 你好 hello", "clip.get 全文不对")
            }
            // 隐私类型(密码管理器)不记录
            pb.clearContents()
            pb.setString("\(tag) secret", forType: .string)
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            try? await Task.sleep(for: .seconds(1.2))
            check(await list("\(tag) secret").isEmpty, "隐私类型内容被记录了")
            // 图片 → 缩略图
            let img = NSImage(size: NSSize(width: 800, height: 500), flipped: false) { rect in
                NSColor.systemOrange.setFill()
                rect.fill()
                NSColor.white.setFill()
                NSRect(x: 100, y: 100, width: 300, height: 200).fill()
                return true
            }
            pb.clearContents()
            pb.writeObjects([img])
            try? await Task.sleep(for: .seconds(2.5))
            let pics = await list("/pic")
            let pic = pics.first
            r["imagePath"] = pic?["path"]?.stringValue ?? ""
            r["thumbPath"] = pic?["thumbPath"]?.stringValue ?? ""
            check(pic?["path"]?.stringValue.map { FileManager.default.fileExists(atPath: $0) } == true, "剪贴板图片未入库")
            check(pic?["thumbPath"]?.stringValue.map { FileManager.default.fileExists(atPath: $0) } == true, "剪贴板缩略图未生成")
            // 文件
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag).txt")
            try? Data("x".utf8).write(to: f)
            pb.clearContents()
            pb.writeObjects([f as NSURL])
            try? await Task.sleep(for: .seconds(1.2))
            let files = await list(tag).filter { $0["kind"]?.stringValue == "files" }
            check(files.count == 1, "剪贴板文件未入库")
            // copy:写回系统剪贴板,且不被再次采集
            let before = await call("clip.stats")?["total"]?.intValue ?? -1
            _ = await call("clip.copy", ["id": textID])
            try? await Task.sleep(for: .seconds(1.2))
            check(pb.string(forType: .string) == "\(tag) 你好 hello", "clip.copy 没写回系统剪贴板")
            let after = await call("clip.stats")?["total"]?.intValue ?? -2
            check(before == after, "clip.copy 被再次采集(\(before) → \(after))")
            // 联动服务
            _ = await call("clip.putText", ["text": .string("\(tag) 服务写入"), "source": "自检"])
            check(await list("\(tag) 服务写入").count == 1, "clip.putText 未入库")
            // 历史窗渲染
            env.modules.windows.op(module: "clipboard", name: "history", op: .show)
            try? await Task.sleep(for: .seconds(1.5))
            if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == ModuleWindowManager.key("clipboard", "history") }) {
                r["historyVisible"] = w.isVisible
                r["historyKey"] = w.isKeyWindow
                r["appActive"] = NSApp.isActive
                render(w, to: dir.appendingPathComponent("window-clipboard-history.png"))
            }
            env.modules.windows.op(module: "clipboard", name: "history", op: .hide)
            // 清理测试条目,放回用户剪贴板
            for e in await list(tag) + [pic].compactMap({ $0 }) { _ = await call("clip.delete", ["id": e["id"] ?? .null]) }
            try? FileManager.default.removeItem(at: f)
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
            PasteboardService.shared.markInternal()  // 放回用户原剪贴板,别记成新历史
            return r
        }

        static func collectAX(_ element: Any, into out: inout [String], depth: Int) {
            guard depth < 40, out.count < 200 else { return }
            if let e = element as? NSAccessibilityElementProtocol {
                _ = e
            }
            if let obj = element as? NSObject {
                for sel in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    let s = NSSelectorFromString(sel)
                    if obj.responds(to: s), let v = obj.perform(s)?.takeUnretainedValue() as? String, !v.isEmpty {
                        out.append(v)
                    }
                }
                if obj.responds(to: NSSelectorFromString("accessibilityChildren")),
                    let kids = obj.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [Any]
                {
                    for k in kids { collectAX(k, into: &out, depth: depth + 1) }
                }
            }
        }

        static func selfTestUpdate(_ env: AppEnvironment, dir: URL, report: inout [String: Any], failures: inout [String]) async {
            let cur = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
            var fake = UpdateInfo()
            fake.available = true
            fake.currentVersion = cur
            fake.latestVersion = "9.9.9"
            fake.version = "9.9.9"
            fake.sizeBytes = 23_456_789
            fake.packageUrl = "https://example.invalid/Baohe-9.9.9.dmg"
            fake.releases = [
                .init(version: "9.9.9", notes: "全新原生界面,更快更省电\n卡片折叠与排序动画\n一键原地更新", mandatory: true),
                .init(version: "9.9.8", notes: "修复若干问题"),
            ]
            env.updates.debugInject(fake)
            try? await Task.sleep(for: .milliseconds(200))
            var upd: [String: Any] = ["panelDot": env.panelStatus.updateVersion ?? "nil"]
            if env.panelStatus.updateVersion != "9.9.9" { failures.append("有新版时面板更新点没出现") }
            env.showUpdatePrompt()
            try? await Task.sleep(for: .milliseconds(500))
            if let w = env.updateWindow.nsWindow, w.isVisible {
                upd["promptFrame"] = "\(w.frame)"
                render(w, to: dir.appendingPathComponent("update-prompt.png"))
                env.updateWindow.close()
            } else {
                failures.append("更新弹窗未出现")
            }
            env.updates.debugInject(nil)

            env.moduleUpdates.debugLoad([
                CatalogItem(id: "calendar", name: "万年历", tint: "#ff3b30", version: "2.1.0", notes: "农历节气数据更新"),
                CatalogItem(id: "clipboard", name: "剪贴板", tint: "#ff9500", version: "2.0.3"),
            ])
            env.moduleUpdateWindow.show()
            try? await Task.sleep(for: .milliseconds(500))
            if let w = env.moduleUpdateWindow.nsWindow, w.isVisible {
                render(w, to: dir.appendingPathComponent("module-update-prompt.png"))
                env.moduleUpdateWindow.close()
            } else {
                failures.append("模块更新弹窗未出现")
            }

            // 原地更新的真实步骤(不联网):DMG → sha256 → 挂载/验签/暂存 → 替换脚本
            if let dmgPath = ProcessInfo.processInfo.environment["PBOX_SELFTEST_UPDATE_DMG"] {
                let dmg = URL(fileURLWithPath: dmgPath)
                let work = dir.appendingPathComponent("update-work")
                try? FileManager.default.removeItem(at: work)
                try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let target = work.appendingPathComponent(Bundle.main.bundleURL.lastPathComponent)
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                try? "old".write(to: target.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
                let r: [String: String] = await Task.detached { () -> [String: String] in
                    var r: [String: String] = ["team": UpdateService.currentTeamID() ?? "nil"]
                    r["sha256"] = (try? UpdateService.sha256(of: dmg)) ?? "fail"
                    do {
                        let staged = try UpdateService.stage(dmg: dmg, target: target, expectedVersion: cur)
                        r["staged"] = staged.lastPathComponent
                        // 替换脚本:等一个 1s 后退出的进程,「打开」换成 /usr/bin/true
                        let sleeper = Process()
                        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
                        sleeper.arguments = ["1"]
                        try sleeper.run()
                        let helper = try UpdateService.launchSwapHelper(staged: staged, target: target, fallbackDMG: dmg, waitPID: sleeper.processIdentifier, openCommand: "/usr/bin/true")
                        helper.waitUntilExit()
                        let swapped = Bundle(url: target)?.bundleIdentifier == Bundle.main.bundleIdentifier
                        r["swapped"] = "\(swapped)"
                        r["stagedLeftover"] = "\(FileManager.default.fileExists(atPath: staged.path))"
                        r["backupLeftover"] = ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).filter { $0.contains(".old-") }.joined(separator: ",")
                    } catch let e as UpdateService.UpdateError {
                        r["stageError"] = e.message
                    } catch {
                        r["stageError"] = error.localizedDescription
                    }
                    // 反例:别家签名的 App 必须验不过
                    do {
                        try UpdateService.verify(app: URL(fileURLWithPath: "/System/Applications/Calculator.app"), expectedVersion: "")
                        r["foreignRejected"] = "false"
                    } catch {
                        r["foreignRejected"] = "true"
                    }
                    return r
                }.value
                upd["inPlace"] = r
                if r["swapped"] != "true" { failures.append("原地更新替换失败:\(r["stageError"] ?? "?")") }
                if r["foreignRejected"] != "true" { failures.append("别家签名的 App 竟通过了更新校验") }
                if r["stagedLeftover"] == "true" { failures.append("原地更新后暂存目录残留") }
            }
            report["update"] = upd
        }

        /// 首装向导 4 步 + 单模块布局器:渲染 PNG(不点「完成」,不改 tutorialDone)
        static func selfTestWizard(_ env: AppEnvironment, dir: URL, report: inout [String: Any], failures: inout [String]) async {
            env.showOnboarding()
            try? await Task.sleep(for: .milliseconds(1500))  // 等目录加载(本地服务可能不在,会显示重试横幅)
            guard let w = env.onboardingWindow?.nsWindow, w.isVisible, let model = env.onboarding else {
                failures.append("首装向导窗口未出现")
                return
            }
            var steps: [String] = []
            for step in 0..<4 {
                if step == 1 {
                    // 目录拉不到时用已装模块凑一份,保证选模块页有内容可看
                    for id in env.registry.ids where model.picked[id] == nil { model.picked[id] = true }
                }
                model.step = step
                try? await Task.sleep(for: .milliseconds(700))
                render(w, to: dir.appendingPathComponent("onboarding-\(step + 1).png"))
                steps.append("\(step + 1)")
            }
            report["onboarding"] = ["steps": steps, "catalog": model.catalog.count, "frame": "\(w.frame)"]
            env.onboardingWindow?.close()

            if let id = env.registry.ids.sorted().first {
                env.showPlacement(for: id)
                try? await Task.sleep(for: .milliseconds(700))
                if let pw = env.placementWindow?.nsWindow, pw.isVisible {
                    render(pw, to: dir.appendingPathComponent("placement-single.png"))
                    env.placementWindow?.close()
                } else {
                    failures.append("单模块布局器窗口未出现")
                }
            }
        }

        /// 把窗口内容视图树渲染成 PNG(不需要屏幕录制权限;毛玻璃底不会被渲染,只验证内容布局)。
        static func render(_ window: NSWindow, to url: URL) {
            guard let view = window.contentView else { return }
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            // 给透明底铺一层窗口背景色,PNG 里能看清文字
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
#endif

#if DEBUG
    /// 自检时对各模块逻辑进程发的探针调用(只读方法)。
    enum SelfTestProbes {
        static let method: [String: String] = [
            "vibeusage": "usage.snapshot",  // refresh 会等首轮全量扫描(数 GB 日志),探针只验总线;卡片走的也是 snapshot
            "battery": "battery.snapshot",
            "sysmon": "sys.snapshot",
            "pomodoro": "pomo.snapshot",
            "calendar": "cal.today",
            "shelf": "shelf.list",
            "lanshare": "lan.status",
            "clipboard": "clip.stats",
            "screenshot": "mod.wake",
            "note": "note.tree",
            "hello": "hello.get",  // 示例模块(Examples/hello)
        ]
    }

    /// 鲜艳彩条 + 黑字:看得出模糊程度与透出多少
    final class LabBackdrop: NSView {
        override func draw(_ r: NSRect) {
            let cols: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink]
            let w = bounds.width / CGFloat(cols.count)
            for (i, c) in cols.enumerated() {
                c.setFill()
                NSRect(x: CGFloat(i) * w, y: 0, width: w + 1, height: bounds.height).fill()
            }
            let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 44, weight: .heavy), .foregroundColor: NSColor.black]
            var y: CGFloat = 40
            while y < bounds.height {
                NSAttributedString(string: "宝盒 BAOHE 透明度测试", attributes: attr).draw(at: CGPoint(x: 20, y: y))
                y += 150
            }
        }
    }
#endif
