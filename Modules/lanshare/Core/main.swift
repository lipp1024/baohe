import Darwin
import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:文件共享(逻辑进程)。HTTP 静态文件服务 + Bonjour + 访问日志。
// 设置(moduleSettings.lanshare):port / portRandom / dir(空 = $A/share),与 0.4.x 相同。

struct LanCfg {
    var port = 8787
    var random = false
    var dir = ""

    init(_ settings: JSONValue) {
        let c = settings["moduleSettings"]?["lanshare"]
        port = Int(c?["port"]?.intValue ?? 8787)
        random = c?["portRandom"]?.boolValue ?? false
        dir = c?["dir"]?.stringValue ?? ""
    }
}

/// 本机局域网 IPv4(优先 en0/en1 等物理网卡)
func localIP() -> String {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
    defer { freeifaddrs(ifaddr) }
    var candidates: [(String, String)] = []
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let a = p.pointee
        guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (a.ifa_flags & UInt32(IFF_UP)) != 0,
            (a.ifa_flags & UInt32(IFF_LOOPBACK)) == 0
        else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let name = String(decoding: Data(bytes: a.ifa_name, count: strlen(a.ifa_name)), as: UTF8.self)
        candidates.append((name, String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)))
    }
    return (candidates.first { $0.0.hasPrefix("en") } ?? candidates.first)?.1 ?? "127.0.0.1"
}

actor Lan {
    private var server: HTTPServer?
    private(set) var info = LanInfo()
    private var logs: [LanLog] = []
    private var cfg: LanCfg
    let defaultDir: URL

    init(cfg: LanCfg, dataDir: URL) {
        self.cfg = cfg
        // 默认共享目录 = $A/share(与 0.4.x 相同)
        defaultDir = dataDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("share", isDirectory: true)
    }

    var shareDir: URL { cfg.dir.isEmpty ? defaultDir : URL(fileURLWithPath: cfg.dir, isDirectory: true) }

    func setCfg(_ c: LanCfg) { cfg = c }

    func start() async -> LanInfo {
        stop()
        let dir = shareDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        logs.removeAll()  // 每次开启清空日志
        do {
            let s = try HTTPServer(port: cfg.random ? 0 : UInt16(clamping: cfg.port), root: dir) { [weak self] entry in
                Task { await self?.log(entry) }
            }
            let port = try await s.start()
            server = s
            let ip = localIP()
            info = LanInfo(running: true, url: "http://\(ip):\(port)", ip: ip, port: Int(port), dir: dir.path)
        } catch {
            info = LanInfo(error: "端口 \(cfg.port) 无法使用(可能被占用),可在设置里换端口或用随机端口")
        }
        return info
    }

    @discardableResult
    func stop() -> LanInfo {
        server?.stop()
        server = nil
        info = LanInfo()
        return info
    }

    func log(_ e: LanLog) {
        logs.append(e)
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
    }

    func allLogs() -> [LanLog] { logs }
    func clearLogs() { logs.removeAll() }
}

ModuleRuntime.run(id: "lanshare", version: "1.0.1") { ctx in
    let lan = Lan(cfg: LanCfg(ctx.hello.settings), dataDir: ctx.dataDirectory)
    var r = Router()
    r.on("lan.start") { _, h in
        let i = await lan.start()
        h.emit("changed")
        return try JSONValue(encoding: i)
    }
    r.on("lan.stop") { _, h in
        let i = await lan.stop()
        h.emit("changed")
        return try JSONValue(encoding: i)
    }
    r.on("lan.status") { _, _ in try JSONValue(encoding: await lan.info) }
    r.on("lan.logs") { _, _ in try JSONValue(encoding: await lan.allLogs()) }
    r.on("lan.clearLogs") { _, _ in
        await lan.clearLogs()
        return .null
    }
    r.on("lan.shareDir") { _, _ in .string(await lan.shareDir.path) }
    r.on("mod.settingsChanged") { params, _ in
        await lan.setCfg(LanCfg(params))
        return .null
    }
    // 唤醒后 IP 可能变了(换了 WiFi):在跑就按新地址重启
    r.on("mod.wake") { _, h in
        if await lan.info.running, localIP() != (await lan.info.ip) {
            _ = await lan.start()
            h.emit("changed")
        }
        return .null
    }
    return r
}
