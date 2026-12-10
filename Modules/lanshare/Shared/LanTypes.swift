import Foundation

/// 逻辑进程与 UI 共用(字段与 0.4.x 相同)。
struct LanInfo: Codable, Sendable, Equatable {
    var running = false
    var url = ""
    var ip = ""
    var port = 0
    var dir = ""
    /// 启动失败原因(端口被占用等);原生版新增
    var error: String?
}

struct LanLog: Codable, Sendable, Hashable {
    var time: String
    var ip: String
    var path: String
    /// 访问 | 下载
    var kind: String
}
