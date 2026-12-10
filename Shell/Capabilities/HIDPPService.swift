import Foundation
import IOKit.hid
import PBoxProto

/// 罗技 HID++ 2.0 电量(MX Master 等不向 macOS 上报标准电量,需走私有协议主动问)。
/// 只碰 vendor 专用 collection(usage page 0xFF43 / 0xFF00)的 Get/SetReport。
/// 「输入监控」是重权限,绝不主动索要:用户自行授予后才读(与 0.4.x 相同)。
/// 全部在专用后台线程(自带 run loop)里同步收发,绝不碰主线程。
///
/// 协议(长报文 20 字节):[0x11, 设备号, 特性索引, (函数<<4)|软件ID, 参数×16]
/// - 蓝牙直连设备号 0xFF;接收器下挂设备 1...6
/// - Root(索引 0)函数 0 getFeature(featId) → 特性索引
/// - 0x1004 UnifiedBattery 函数 1 → 参数[0] 电量%;0x1000 函数 0 → 参数[0] 电量%(旧设备)
enum HIDPPService {
    static var accessGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    static func batteries() async -> JSONValue {
        guard accessGranted else { return [] }
        let list = await withCheckedContinuation { (c: CheckedContinuation<[HIDPPReader.Peripheral], Never>) in
            let t = Thread { c.resume(returning: HIDPPReader().readAll()) }
            t.name = "baohe.hidpp"
            t.start()
        }
        return .array(list.map { ["name": .string($0.name), "percent": .int(Int64($0.percent)), "kind": .string($0.kind), "online": true] })
    }
}

final class HIDPPReader {
    struct Peripheral {
        var name: String
        var percent: Int
        var kind: String
    }

    static let vendor = 0x046D
    static let longMsg: UInt8 = 0x11
    static let swID: UInt8 = 0x0A

    /// 收到的输入报文(回调在本线程 run loop 上触发)
    final class Inbox {
        var reports: [[UInt8]] = []
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        deinit { buffer.deallocate() }
    }

    func readAll() -> [Peripheral] {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Int]] = [
            [kIOHIDVendorIDKey: Self.vendor, kIOHIDPrimaryUsagePageKey: 0xFF43],
            [kIOHIDVendorIDKey: Self.vendor, kIOHIDPrimaryUsagePageKey: 0xFF00],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matching as CFArray)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
            let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>
        else { return [] }
        defer {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        var out: [Peripheral] = []
        for dev in devices {
            let name = ((IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "Logitech 设备")
                .trimmingCharacters(in: .whitespaces)
            let inbox = Inbox()
            let ctx = Unmanaged.passUnretained(inbox).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(dev, inbox.buffer, 64, { context, result, _, _, _, report, length in
                guard result == kIOReturnSuccess, let context else { return }
                let box = Unmanaged<Inbox>.fromOpaque(context).takeUnretainedValue()
                box.reports.append(Array(UnsafeBufferPointer(start: report, count: length)))
            }, ctx)
            defer { IOHIDDeviceRegisterInputReportCallback(dev, inbox.buffer, 64, nil, nil) }

            if let pct = battery(dev, inbox, 0xFF) {
                if !out.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    out.append(Peripheral(name: name, percent: pct, kind: Self.guessKind(name)))
                }
                continue
            }
            let lname = name.lowercased()
            if lname.contains("receiver") || lname.contains("bolt") {
                for idx: UInt8 in 1...6 {
                    if let pct = battery(dev, inbox, idx) {
                        out.append(Peripheral(name: "\(name) #\(idx)", percent: pct, kind: "device"))
                    }
                }
            }
        }
        return out
    }

    private func request(_ dev: IOHIDDevice, _ inbox: Inbox, _ devIdx: UInt8, _ feat: UInt8, _ fn: UInt8, _ params: [UInt8]) -> [UInt8]? {
        var msg = [UInt8](repeating: 0, count: 20)
        msg[0] = Self.longMsg
        msg[1] = devIdx
        msg[2] = feat
        msg[3] = (fn << 4) | Self.swID
        for (i, b) in params.prefix(16).enumerated() { msg[4 + i] = b }
        inbox.reports.removeAll()
        let r = msg.withUnsafeBufferPointer { IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, CFIndex(Self.longMsg), $0.baseAddress!, 20) }
        guard r == kIOReturnSuccess else { return nil }
        // 设备可能先回其他事件帧:最多看 8 帧,单帧等 300ms
        var seen = 0
        let deadline = Date().addingTimeInterval(0.3 * 8)
        while seen < 8 && Date() < deadline {
            if inbox.reports.isEmpty {
                CFRunLoopRunInMode(.defaultMode, 0.02, true)
                continue
            }
            let buf = inbox.reports.removeFirst()
            seen += 1
            guard buf.count >= 5 else { continue }
            if buf[0] == 0x10 && buf.count > 3 && buf[2] == 0x8F && buf[3] == feat { return nil }  // HID++1.0 错误
            if buf[0] == Self.longMsg && buf[1] == devIdx && buf[2] == 0xFF && buf[3] == feat { return nil }  // 2.0 错误
            if buf[0] == Self.longMsg && buf[1] == devIdx && buf[2] == feat && (buf[3] & 0x0F) == Self.swID && (buf[3] >> 4) == fn,
                buf.count >= 20
            {
                return Array(buf.prefix(20))
            }
        }
        return nil
    }

    private func featureIndex(_ dev: IOHIDDevice, _ inbox: Inbox, _ devIdx: UInt8, _ featID: UInt16) -> UInt8? {
        guard let r = request(dev, inbox, devIdx, 0x00, 0x00, [UInt8(featID >> 8), UInt8(featID & 0xFF)]) else { return nil }
        return r[4] == 0 ? nil : r[4]
    }

    private func battery(_ dev: IOHIDDevice, _ inbox: Inbox, _ devIdx: UInt8) -> Int? {
        if let idx = featureIndex(dev, inbox, devIdx, 0x1004), let r = request(dev, inbox, devIdx, idx, 0x01, []), r[4] > 0, r[4] <= 100 {
            return Int(r[4])
        }
        if let idx = featureIndex(dev, inbox, devIdx, 0x1000), let r = request(dev, inbox, devIdx, idx, 0x00, []), r[4] > 0, r[4] <= 100 {
            return Int(r[4])
        }
        return nil
    }

    static func guessKind(_ name: String) -> String {
        let n = name.lowercased()
        if n.contains("keys") || n.contains("keyboard") { return "keyboard" }
        if n.contains("master") || n.contains("mouse") || n.contains("anywhere") { return "mouse" }
        return "device"
    }
}
