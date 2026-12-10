import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:系统监控(逻辑进程)。后台按刷新周期采样进缓存,请求路径零等待;
// 每轮把 cpu / mem / net 三个托盘文本源推给壳(壳按当前托盘模式取用)。
// 30s 没人来取快照(面板收起)→ 降频到 10s,省电。

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

func humanRate(_ bps: Double) -> String {
    if bps >= 1024 * 1024 { return String(format: "%.1fM", bps / 1024 / 1024) }
    if bps >= 1024 { return String(format: "%.0fK", bps / 1024) }
    return String(format: "%.0fB", bps)
}

func refreshSec(_ settings: JSONValue) -> Int {
    max(1, Int(settings["moduleSettings"]?["sysmon"]?["refreshSec"]?.intValue ?? 2))
}

actor Monitor {
    private let sampler = Sampler()
    private var cache: SysSnapshot?
    private(set) var intervalSec: Int
    private var lastRequest = nowMs()
    let host: HostLink

    init(host: HostLink, intervalSec: Int) {
        self.host = host
        self.intervalSec = intervalSec
    }

    func tick() -> Duration {
        let s = sampler.sample()
        cache = s
        host.trayText(mode: "cpu", "CPU \(Int(s.cpu.rounded()))%")
        host.trayText(mode: "mem", "RAM \(s.memPercent)%")
        host.trayText(mode: "net", "↓\(humanRate(s.netRx)) ↑\(humanRate(s.netTx))")
        var sec = intervalSec
        if nowMs() - lastRequest > 30_000 { sec = max(sec, 10) }
        return .seconds(sec)
    }

    func snapshot() -> SysSnapshot {
        lastRequest = nowMs()
        if let c = cache { return c }
        let s = sampler.sample()  // 启动后首个采样之前兜底(进程生命周期内只发生一次)
        cache = s
        return s
    }

    func setInterval(_ sec: Int) { intervalSec = sec }
}

ModuleRuntime.run(id: "sysmon", version: "1.0.1") { ctx in
    let mon = Monitor(host: ctx.host, intervalSec: refreshSec(ctx.hello.settings))
    Task.detached {
        try? await Task.sleep(for: .milliseconds(300))  // CPU 是差值量:与初始化采样隔开
        while true {
            let next = await mon.tick()
            try? await Task.sleep(for: next)
        }
    }
    var r = Router()
    r.on("sys.snapshot") { _, _ in try JSONValue(encoding: await mon.snapshot()) }
    // 端口:子进程调用全在请求自己的 Task 里,不阻塞采样循环
    r.on("ports.list") { _, _ in try JSONValue(encoding: Ports.list()) }
    r.on("ports.listRoot") { _, _ in try JSONValue(encoding: Ports.listRoot()) }
    r.on("ports.kill", params: PidParam.self) { p, _ in Ports.kill(p.pid) }
    r.on("ports.killRoot", params: PidParam.self) { p, _ in Ports.killRoot(p.pid) }
    r.on("mod.settingsChanged") { params, _ in
        await mon.setInterval(refreshSec(params))
        return .null
    }
    r.on("mod.wake") { _, _ in .null }
    return r
}
