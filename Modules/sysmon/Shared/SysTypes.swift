import Foundation

/// 逻辑进程与 UI 共用(JSON 字段名与 0.4.x 相同)。
struct DiskInfo: Codable, Sendable, Hashable {
    var name: String
    var mount: String
    var total: Int64
    var used: Int64
    var percent: Int
}

struct SysSnapshot: Codable, Sendable, Equatable {
    /// 全局 CPU 占用 %
    var cpu: Double = 0
    /// 各核占用 %
    var cores: [Double] = []
    var memUsed: Int64 = 0
    var memTotal: Int64 = 0
    var memPercent: Int = 0
    var swapUsed: Int64 = 0
    var swapTotal: Int64 = 0
    var disks: [DiskInfo] = []
    /// bytes/s
    var netRx: Double = 0
    var netTx: Double = 0
    /// 秒
    var uptime: Int64 = 0
}

struct PortEntry: Codable, Sendable, Hashable, Identifiable {
    var port: Int
    var addr: String
    var pid: Int32
    /// 短名(lsof 截断)
    var process: String
    /// 完整命令行(ps 补全)
    var cmd: String
    /// IPv4 | IPv6
    var family: String

    var id: String { "\(pid)-\(port)" }
}

struct PidParam: Codable, Sendable {
    var pid: Int32
}
