import DiskArbitration
import Darwin
import Foundation

/// 系统采样(0.4.x 用 sysinfo crate,这里直接调系统接口,零子进程)。
/// CPU / 网速是差值量:每次 sample 与上次比较,间隔由调用方控制(≥ 200ms 才有意义)。
final class Sampler {
    private var prevTicks: [[UInt32]] = []
    private var prevNet: (rx: UInt64, tx: UInt64, at: Date)?
    private var diskImageCache: [String: Bool] = [:]

    init() {
        _ = cpuSample()
        let n = netTotals()
        prevNet = (n.rx, n.tx, Date())
    }

    func sample() -> SysSnapshot {
        var s = SysSnapshot()
        let (cpu, cores) = cpuSample()
        s.cpu = cpu
        s.cores = cores
        (s.memUsed, s.memTotal) = memory()
        s.memPercent = pct(s.memUsed, s.memTotal)
        (s.swapUsed, s.swapTotal) = swap()
        s.disks = disks()
        let n = netTotals()
        if let p = prevNet {
            let dt = max(0.05, Date().timeIntervalSince(p.at))
            // 计数器变小 = 网卡重置,本轮记 0
            s.netRx = n.rx >= p.rx ? Double(n.rx - p.rx) / dt : 0
            s.netTx = n.tx >= p.tx ? Double(n.tx - p.tx) / dt : 0
        }
        prevNet = (n.rx, n.tx, Date())
        s.uptime = uptime()
        return s
    }

    // MARK: CPU(各核 tick 差值)

    private func cpuSample() -> (Double, [Double]) {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
            let info
        else { return (0, []) }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        var ticks: [[UInt32]] = []
        for i in 0..<Int(count) {
            let base = i * Int(CPU_STATE_MAX)
            ticks.append((0..<Int(CPU_STATE_MAX)).map { UInt32(bitPattern: info[base + $0]) })
        }
        defer { prevTicks = ticks }
        guard prevTicks.count == ticks.count else { return (0, Array(repeating: 0, count: ticks.count)) }
        var cores: [Double] = []
        var busyAll: UInt64 = 0
        var totalAll: UInt64 = 0
        for (now, prev) in zip(ticks, prevTicks) {
            let d = (0..<Int(CPU_STATE_MAX)).map { UInt64(now[$0] &- prev[$0]) }
            let idle = d[Int(CPU_STATE_IDLE)]
            let total = d.reduce(0, +)
            let busy = total - idle
            busyAll += busy
            totalAll += total
            cores.append(total == 0 ? 0 : Double(busy) / Double(total) * 100)
        }
        return (totalAll == 0 ? 0 : Double(busyAll) / Double(totalAll) * 100, cores)
    }

    // MARK: 内存(与「活动监视器」的「已使用内存」同口径:App 内存 + 联动 + 压缩)

    private func memory() -> (Int64, Int64) {
        let total = Int64(ProcessInfo.processInfo.physicalMemory)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return (0, total) }
        let page = Int64(getpagesize())
        let app = Int64(stats.internal_page_count) - Int64(stats.purgeable_count)
        let used = (app + Int64(stats.wire_count) + Int64(stats.compressor_page_count)) * page
        return (min(max(0, used), total), total)
    }

    private func swap() -> (Int64, Int64) {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return (0, 0) }
        return (Int64(usage.xsu_used), Int64(usage.xsu_total))
    }

    // MARK: 磁盘(启动盘 + 外接卷,排除磁盘映像,按容量去重)

    private func disks() -> [DiskInfo] {
        let keys: [URLResourceKey] = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeNameKey]
        guard let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else { return [] }
        var out: [DiskInfo] = []
        var seen = Set<String>()
        for v in vols {
            let mount = v.path
            guard mount == "/" || mount.hasPrefix("/Volumes/") else { continue }
            if mount != "/" && isDiskImage(mount) { continue }
            guard let rv = try? v.resourceValues(forKeys: Set(keys)), let total = rv.volumeTotalCapacity, total > 0 else { continue }
            let avail = rv.volumeAvailableCapacity ?? 0
            guard seen.insert("\(total)-\(avail)").inserted else { continue }
            let used = Int64(total - avail)
            out.append(DiskInfo(
                name: mount == "/" ? "Macintosh HD" : (rv.volumeName ?? v.lastPathComponent), mount: mount,
                total: Int64(total), used: used, percent: pct(used, Int64(total))))
        }
        return out
    }

    private func isDiskImage(_ mount: String) -> Bool {
        if let v = diskImageCache[mount] { return v }
        var result = false
        if let session = DASessionCreate(kCFAllocatorDefault),
            let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: mount) as CFURL),
            let desc = DADiskCopyDescription(disk) as? [String: Any]
        {
            let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? ""
            result = model.contains("Disk Image")
        }
        diskImageCache[mount] = result
        return result
    }

    // MARK: 网络(只统计物理网卡 en*;64 位计数器,不会像 getifaddrs 的 32 位那样回绕)

    private func netTotals() -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return (0, 0) }
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var off = 0
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        while off + MemoryLayout<if_msghdr>.size <= len {
            let (msglen, type, index) = buf.withUnsafeBytes { raw -> (Int, Int32, UInt16) in
                let h = raw.load(fromByteOffset: off, as: if_msghdr.self)
                return (Int(h.ifm_msglen), Int32(h.ifm_type), h.ifm_index)
            }
            guard msglen > 0 else { break }
            if type == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                let h2 = buf.withUnsafeBytes { $0.load(fromByteOffset: off, as: if_msghdr2.self) }
                if if_indextoname(UInt32(index), &name) != nil,
                    String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).hasPrefix("en")
                {
                    rx += h2.ifm_data.ifi_ibytes
                    tx += h2.ifm_data.ifi_obytes
                }
            }
            off += msglen
        }
        return (rx, tx)
    }

    private func uptime() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int64(Date().timeIntervalSince1970) - Int64(tv.tv_sec)
    }
}

func pct(_ used: Int64, _ total: Int64) -> Int {
    total == 0 ? 0 : Int((Double(used) / Double(total) * 100).rounded().clamped(0, 100))
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}
