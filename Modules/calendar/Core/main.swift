import CoreGraphics
import CoreText
import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:万年历(逻辑进程)。农历/节气/节假日 + 待办提醒 + 抽签 + 老黄历,纯本地计算;
// 数据在 data_dir(agenda.sqlite / fortune.json / holidays/,格式与 0.4.x 相同)。
// 节假日启动后后台从 GitHub 公开数据(holiday-cn)同步当年+次年,完成后推 `refresh`;待办提醒 30s 轮询;
// 托盘「日历」模式:每天推一次今日日期模板图标。

func todayString() -> String {
    let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
    return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
}

/// 一次性收编 0.2.7 旧数据($A 根下 agenda.sqlite / fortune.json / holidays/):复制不搬移,幂等。
func adoptLegacy(_ dataDir: URL) {
    let fm = FileManager.default
    let marker = dataDir.appendingPathComponent(".legacy_adopted")
    guard !fm.fileExists(atPath: marker.path) else { return }
    try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
    let appData = dataDir.deletingLastPathComponent().deletingLastPathComponent()
    for name in ["agenda.sqlite", "fortune.json"] {
        let src = appData.appendingPathComponent(name), dst = dataDir.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) { try? fm.copyItem(at: src, to: dst) }
    }
    let legacyHol = appData.appendingPathComponent("holidays")
    if let files = try? fm.contentsOfDirectory(at: legacyHol, includingPropertiesForKeys: nil) {
        let dstDir = dataDir.appendingPathComponent("holidays")
        try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        for f in files where !fm.fileExists(atPath: dstDir.appendingPathComponent(f.lastPathComponent).path) {
            try? fm.copyItem(at: f, to: dstDir.appendingPathComponent(f.lastPathComponent))
        }
    }
    try? Data("ok".utf8).write(to: marker)
}

/// 菜单栏日历图标:小日历页 + 今日日期(42×30 RGBA,2x,白色墨水的模板图,系统按菜单栏明暗反色)。
func calendarIcon(day: String) -> Data {
    let w = 42, h = 30
    var buf = Data(count: w * h * 4)
    buf.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 5, y: 3, width: 32, height: 25), cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
        ctx.setBlendMode(.clear)  // 镂空内页与两个装订孔
        ctx.addPath(CGPath(roundedRect: CGRect(x: 8, y: 11, width: 26, height: 15), cornerWidth: 2, cornerHeight: 2, transform: nil))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 9, y: 5, width: 5, height: 4), cornerWidth: 1, cornerHeight: 1, transform: nil))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 28, y: 5, width: 5, height: 4), cornerWidth: 1, cornerHeight: 1, transform: nil))
        ctx.fillPath()
        ctx.setBlendMode(.normal)
        // 日期数字(居中于内页)
        let font = CTFontCreateWithName("SF Pro Rounded Bold" as CFString, 13, nil)
        let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: day, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.saveGState()
        ctx.scaleBy(x: 1, y: -1)  // CoreText 是左下原点
        ctx.textPosition = CGPoint(x: 21 - bounds.width / 2 - bounds.minX, y: -(18.5 + bounds.height / 2) - bounds.minY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
    // 反预乘(壳按非预乘 RGBA 解释)
    buf.withUnsafeMutableBytes { raw in
        let p = raw.bindMemory(to: UInt8.self)
        for i in stride(from: 0, to: p.count, by: 4) where p[i + 3] > 0 && p[i + 3] < 255 {
            let a = Double(p[i + 3]) / 255
            for c in 0..<3 { p[i + c] = UInt8(min(255, Double(p[i + c]) / a)) }
        }
    }
    return buf
}

func playSound(_ name: String) {
    guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber }) else { return }
    let path = "/System/Library/Sounds/\(name).aiff"
    guard FileManager.default.fileExists(atPath: path) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = [path]
    try? p.run()
}

ModuleRuntime.run(id: "calendar", version: "1.0.1") { ctx in
    let dir = ctx.dataDirectory
    adoptLegacy(dir)
    let host = ctx.host
    let holidays = Holidays(dataDir: dir)
    let agenda = Agenda(dataDir: dir)

    // 节假日后台同步(当年+次年)
    Task.detached {
        let y = Calendar.current.component(.year, from: Date())
        if await holidays.sync(years: [y, y + 1]) { host.emit("refresh") }
    }
    // 待办提醒:30s 轮询到点的提醒(停用模块时壳会停掉本进程,无需自查)
    Task.detached {
        while true {
            try? await Task.sleep(for: .seconds(30))
            let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
            let due = await agenda.takeDue(today: todayString(), minute: c.hour! * 60 + c.minute!)
            for t in due {
                await host.notify(title: "📅 \(t.title)", body: t.note.isEmpty ? "待办提醒" : t.note)
                playSound(t.sound)
            }
            if !due.isEmpty { host.emit("agendaChanged") }
        }
    }
    // 托盘日历图标:日期变了才推
    Task.detached {
        var last = ""
        while true {
            let today = todayString()
            if today != last {
                let day = String(Int(today.suffix(2)) ?? 1)
                host.trayIcon(mode: "calendar", rgba: calendarIcon(day: day), width: 42, height: 30, key: today, template: true)
                last = today
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    var r = Router()
    r.on("cal.month", params: YearMonth.self) { p, _ in LunarCalc.monthInfo(p.year, p.month, holidays: await holidays.map) }
    r.on("cal.today") { _, _ in try JSONValue(encoding: LunarCalc.todayInfo()) }
    r.on("cal.almanac", params: DateParam.self) { p, _ in
        let parts = p.date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { throw RPCError(RPC.invalidParams, "日期格式应为 YYYY-MM-DD") }
        return LunarCalc.almanac(parts[0], parts[1], parts[2])
    }
    r.on("fortune.draw") { _, _ in try JSONValue(encoding: Fortune.draw(dir)) }
    r.on("fortune.today") { _, _ in try JSONValue(encoding: Fortune.todayResult(dir)) }
    r.on("fortune.marks", params: YearMonth.self) { p, _ in Fortune.marks(dir, p.year, p.month) }
    r.on("agenda.add", params: AddTodo.self) { p, h in
        let all = await agenda.add(p)
        h.emit("agendaChanged")
        return all
    }
    r.on("agenda.month", params: YearMonth.self) { p, _ in await agenda.month(p.year, p.month) }
    r.on("agenda.forDate", params: DateParam.self) { p, _ in await agenda.forDate(p.date) }
    r.on("agenda.all") { _, _ in try JSONValue(encoding: await agenda.all()) }
    r.on("agenda.done", params: TodoDone.self) { p, h in
        await agenda.setDone(p.id, p.done)
        h.emit("agendaChanged")
        return true
    }
    r.on("agenda.delete", params: TodoID.self) { p, h in
        await agenda.delete(p.id)
        h.emit("agendaChanged")
        return true
    }
    r.on("agenda.setMark", params: SetMark.self) { p, h in
        await agenda.setMark(p.date, kind: p.kind ?? "", mood: p.mood ?? "")
        h.emit("agendaChanged")
        return true
    }
    r.on("agenda.marks", params: YearMonth.self) { p, _ in await agenda.marks(p.year, p.month) }
    r.on("agenda.previewSound", params: SoundName.self) { p, _ in
        playSound(p.name)
        return true
    }
    r.on("mod.settingsChanged") { _, _ in .null }
    // 唤醒:日期可能已跨天,让 UI 重拉(托盘图标的 60s 循环会自己更新)
    r.on("mod.wake") { _, h in
        h.emit("refresh")
        return .null
    }
    return r
}
