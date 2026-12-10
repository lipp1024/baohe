import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:电池(逻辑进程)。本机电量直接查 IOKit;外设电量合并
//   IORegistry(Magic 键鼠/触控板,BatteryPercent)+ system_profiler(AirPods 左右耳/充电盒)
//   + 壳的 BLE GATT(罗技 MX 等)+ 壳的罗技 HID++(接收器,需输入监控)。
// 外设扫描慢(system_profiler 1–3s):后台 45s 一轮进缓存,请求路径只读缓存。
// 同时是托盘「电量」模式的数据源:自绘彩色电量图标推给壳(key 不变不重推)。

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

// MARK: - 本机电池

func internalBattery() -> InternalBattery? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
        let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
    else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
            d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        else { continue }
        let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
        let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
        let percent = max > 0 ? min(100, Int((Double(cur) / Double(max) * 100).rounded())) : 0
        let charging = d[kIOPSIsChargingKey] as? Bool ?? false
        let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
        let charged = d[kIOPSIsChargedKey] as? Bool ?? false
        let state: String
        if charged || (onAC && !charging && percent >= 100) {
            state = "full"
        } else if charging {
            state = "charging"
        } else if !onAC {
            state = percent == 0 ? "empty" : "discharging"
        } else {
            state = "unknown"
        }
        // 剩余时间:-1 = 计算中;离谱大数(插电/极低耗电)过滤掉
        let minutes = (charging ? d[kIOPSTimeToFullChargeKey] : d[kIOPSTimeToEmptyKey]) as? Int
        let remain = minutes.flatMap { (1...2400).contains($0) && state != "full" ? $0 : nil }
        return InternalBattery(percent: percent, state: state, health: batteryHealth(), timeRemainingMin: remain)
    }
    return nil
}

/// 健康度 = 当前最大容量 / 设计容量(AppleSmartBattery 原始值)。
func batteryHealth() -> Int? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }
    func prop(_ k: String) -> Int? {
        IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }
    guard let design = prop("DesignCapacity"), design > 0 else { return nil }
    let raw = prop("AppleRawMaxCapacity") ?? prop("NominalChargeCapacity") ?? prop("MaxCapacity")
    guard let raw, raw > 100 else { return nil }  // Apple Silicon 的 MaxCapacity 是百分比,不能拿来除
    return min(100, Int((Double(raw) / Double(design) * 100).rounded()))
}

// MARK: - 外设

func guessKind(_ name: String) -> String {
    let n = name.lowercased()
    if n.contains("keyboard") || name.contains("键盘") { return "keyboard" }
    if n.contains("trackpad") || name.contains("触控板") { return "trackpad" }
    if n.contains("mouse") || name.contains("鼠标") { return "mouse" }
    if n.contains("airpods") || n.contains("headphone") || n.contains("buds") || name.contains("耳机") { return "headphones" }
    return "device"
}

/// IORegistry 里所有带 BatteryPercent 的条目(= `ioreg -r -k BatteryPercent`,不起子进程)。
func ioregPeripherals() -> [Peripheral] {
    var it: io_iterator_t = 0
    guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(it) }
    var out: [Peripheral] = []
    while case let entry = IOIteratorNext(it), entry != 0 {
        defer { IOObjectRelease(entry) }
        guard let pct = IORegistryEntryCreateCFProperty(entry, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Int
        else { continue }
        var name = "蓝牙设备"
        for key in ["Product", "DeviceName", "BatteryName", "name"] {
            if let v = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String, !v.isEmpty {
                name = v
                break
            }
        }
        out.append(Peripheral(name: name, percent: min(100, max(0, pct)), kind: guessKind(name), online: true))
    }
    return out
}

func parsePct(_ v: Any?) -> Int? {
    if let s = v as? String { return Int(s.trimmingCharacters(in: CharacterSet(charactersIn: " %"))).map { min($0, 100) } }
    if let n = v as? NSNumber { return min(100, max(0, Int(n.doubleValue.rounded()))) }
    return nil
}

/// `system_profiler SPBluetoothDataType -json` 里已连接设备电量(AirPods 左右耳取平均 + 充电盒)。
func systemProfilerPeripherals() -> [Peripheral] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    p.arguments = ["SPBluetoothDataType", "-json"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0, let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
    var out: [Peripheral] = []
    func walk(_ v: Any) {
        if let map = v as? [String: Any] {
            if let list = map["device_connected"] as? [[String: Any]] {
                for entry in list {
                    for (name, props) in entry {
                        guard let p = props as? [String: Any] else { continue }
                        var level = parsePct(p["device_batteryLevel"]) ?? parsePct(p["device_batteryLevelMain"])
                        if level == nil {
                            let l = parsePct(p["device_batteryLevelLeft"]), r = parsePct(p["device_batteryLevelRight"])
                            if let l, let r { level = (l + r) / 2 } else { level = l ?? r }
                        }
                        let kind = (p["device_minorType"] as? String).map(guessKind) ?? guessKind(name)
                        if let level { out.append(Peripheral(name: name, percent: level, kind: kind, online: true)) }
                        if let c = parsePct(p["device_batteryLevelCase"]) {
                            out.append(Peripheral(name: "\(name) 充电盒", percent: c, kind: "headphones", online: true))
                        }
                    }
                }
            }
            map.values.forEach(walk)
        } else if let arr = v as? [Any] {
            arr.forEach(walk)
        }
    }
    walk(root)
    return out
}

// MARK: - 托盘图标(44×22 RGBA,2x;与 0.4.x 同几何,改用 CoreGraphics 抗锯齿绘制)

func batteryIcon(pct: Int, charging: Bool) -> Data {
    let w = 44, h = 22
    var buf = Data(count: w * h * 4)
    buf.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
            data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        // 设计稿是左上原点
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        func rr(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ r: CGFloat, _ c: (CGFloat, CGFloat, CGFloat, CGFloat)) {
            ctx.setFillColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: c.3 / 255)
            ctx.addPath(CGPath(roundedRect: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
        }
        let fill: (CGFloat, CGFloat, CGFloat, CGFloat) = pct <= 20 ? (255, 69, 58, 255) : pct <= 50 ? (255, 204, 0, 255) : (142, 196, 63, 255)
        rr(2, 4, 36, 18, 3, (92, 96, 104, 210))  // 外框
        rr(4, 6, 34, 16, 2, (250, 251, 252, 235))  // 内底
        rr(36, 8, 40, 14, 1, (92, 96, 104, 210))  // 正极头
        rr(36, 10, 38, 12, 1, (126, 130, 138, 190))
        let segments = charging ? 4 : 5
        let active = Int((Double(pct) / 100 * Double(segments)).rounded(.up))
        for i in 0..<5 {
            let x = CGFloat(7 + i * 5)
            let on = i < active && (!charging || i < 4)
            rr(x, 8, x + 3, 15, 1, on ? fill : (215, 219, 226, 235))
        }
        if charging {
            let bolt: [CGPoint] = [.init(x: 31.5, y: 6.5), .init(x: 28, y: 11), .init(x: 30.5, y: 11), .init(x: 29, y: 15.5), .init(x: 32.5, y: 10), .init(x: 30, y: 10)]
            ctx.setFillColor(red: 104 / 255, green: 86 / 255, blue: 18 / 255, alpha: 120 / 255)
            ctx.addLines(between: bolt.map { CGPoint(x: $0.x + 1, y: $0.y) })
            ctx.closePath()
            ctx.fillPath()
            ctx.setFillColor(red: 1, green: 211 / 255, blue: 38 / 255, alpha: 1)
            ctx.addLines(between: bolt)
            ctx.closePath()
            ctx.fillPath()
        }
    }
    // CGContext 产出的是预乘 alpha;壳按非预乘解释——反预乘回去
    buf.withUnsafeMutableBytes { raw in
        let p = raw.bindMemory(to: UInt8.self)
        for i in stride(from: 0, to: p.count, by: 4) where p[i + 3] > 0 && p[i + 3] < 255 {
            let a = Double(p[i + 3]) / 255
            for c in 0..<3 { p[i + c] = UInt8(min(255, Double(p[i + c]) / a)) }
        }
    }
    return buf
}

// MARK: - 状态

func offlineMin(_ settings: JSONValue) -> Int {
    Int(settings["moduleSettings"]?["battery"]?["offlineMin"]?.intValue ?? 10)
}

actor BatteryState {
    let host: HostLink
    private var current: [Peripheral] = []
    /// 名称 → (电量, 类型, 最后在线时间):离线后保留 offlineMin 分钟再移除
    private var seen: [String: (Int, String, Int64)] = [:]
    private(set) var offlineMinutes: Int

    init(host: HostLink, offlineMinutes: Int) {
        self.host = host
        self.offlineMinutes = offlineMinutes
    }

    func setOffline(_ m: Int) { offlineMinutes = m }

    func scanPeripherals() async {
        var fresh = ioregPeripherals() + systemProfilerPeripherals()
        var seenNames = Set<String>()
        fresh = fresh.filter { seenNames.insert($0.name.lowercased()).inserted }
        for method in ["host.ble.batteries", "host.hid.logitechBatteries"] {
            guard let list = try? await host.call(method).decode([Peripheral].self) else { continue }
            for p in list where !fresh.contains(where: { $0.name.caseInsensitiveCompare(p.name) == .orderedSame }) {
                fresh.append(p)
            }
        }
        current = fresh
    }

    func snapshot() -> BatterySnapshot {
        let now = nowMs()
        let names = Set(current.map(\.name))
        for p in current { seen[p.name] = (p.percent, p.kind, now) }
        let window = Int64(max(0, offlineMinutes)) * 60_000
        seen = seen.filter { now - $0.value.2 <= window }
        let list = seen.map { Peripheral(name: $0.key, percent: $0.value.0, kind: $0.value.1, online: names.contains($0.key)) }
            .sorted { $0.online != $1.online ? $0.online : $0.name < $1.name }
        return BatterySnapshot(internal: internalBattery(), peripherals: list)
    }
}

ModuleRuntime.run(id: "battery", version: "1.0.1") { ctx in
    let state = BatteryState(host: ctx.host, offlineMinutes: offlineMin(ctx.hello.settings))
    // 外设:后台 45s 一轮;首轮完成立即通知卡片补拉
    Task.detached {
        var first = true
        while true {
            await state.scanPeripherals()
            if first {
                first = false
                ctx.host.emit("changed")
            }
            try? await Task.sleep(for: .seconds(45))
        }
    }
    // 托盘电量图标:2s 看一次,电量/充电状态变了才推
    Task.detached {
        var lastKey = ""
        while true {
            if let b = internalBattery() {
                let charging = b.state == "charging"
                let key = "\(b.percent):\(charging)"
                if key != lastKey {
                    ctx.host.trayIcon(mode: "battery", rgba: batteryIcon(pct: b.percent, charging: charging), width: 44, height: 22, key: key, template: false)
                    lastKey = key
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
    var r = Router()
    r.on("battery.snapshot") { _, _ in try JSONValue(encoding: await state.snapshot()) }
    r.on("mod.settingsChanged") { params, _ in
        await state.setOffline(offlineMin(params))
        return .null
    }
    r.on("mod.wake") { _, _ in
        Task { await state.scanPeripherals() }
        return .null
    }
    return r
}
