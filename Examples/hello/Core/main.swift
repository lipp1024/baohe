import Foundation
import PBoxModuleRuntime
import PBoxProto

// 示例模块 · 逻辑进程(编译成 pbox-mod-hello)。
//
// 逻辑进程是一个独立的命令行程序,壳启动它、经 stdin/stdout 用 NDJSON JSON-RPC 通信:
// - stdout 只能写协议帧(ModuleRuntime 负责),自己的日志用 host.log / stderr;
// - 请求路径不做慢事:耗时的活放后台,做完 host.emit("changed") 让界面重拉;
// - 持久化一律 atomicWrite,数据放 ctx.dataDirectory(壳保证存在,卸载模块时可选删除)。

/// 从设置快照里取问候语。逻辑进程拿到的是**脱敏**后的整份设置,自己的设置在 moduleSettings.<id> 下。
func greeting(from settings: JSONValue) -> String {
    let g = settings["moduleSettings"]?["hello"]?["greeting"]?.stringValue ?? ""
    return g.isEmpty ? defaultGreeting : g
}

/// 状态用 actor 保护:每个请求都在独立 Task 里处理,可能并发。
actor Counter {
    private struct Saved: Codable { var count: Int }

    private let file: URL
    private let host: HostLink
    private var count: Int
    private var greeting: String

    init(dir: URL, greeting: String, host: HostLink) {
        file = dir.appendingPathComponent("state.json")
        self.host = host
        self.greeting = greeting
        count = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }?.count ?? 0
    }

    var state: HelloState { HelloState(count: count, greeting: greeting) }

    func add(_ n: Int) throws -> HelloState {
        count += n
        try persist()
        return state
    }

    func reset() throws -> HelloState {
        count = 0
        try persist()
        return state
    }

    func setGreeting(_ g: String) { greeting = g }

    /// 菜单栏文字:用户在「设置 → 外观 → 菜单栏」选了本模块的 hello 模式时显示
    func pushTray() { host.trayText(mode: "hello", "👋 \(count)") }

    private func persist() throws {
        try atomicWrite(JSONEncoder().encode(Saved(count: count)), to: file)
        pushTray()
    }
}

ModuleRuntime.run(id: "hello", version: "1.0.0") { ctx in
    // 握手完成后才进到这里:ctx.hello 里有数据目录、脱敏设置、外观、壳版本
    let counter = Counter(dir: ctx.dataDirectory, greeting: greeting(from: ctx.hello.settings), host: ctx.host)
    await counter.pushTray()

    var r = Router()

    // 无参方法:手动把结果编码成 JSONValue
    r.on("hello.get") { _, _ in try JSONValue(encoding: await counter.state) }

    // 带参方法:Codable 便捷版,参数解析失败自动回 invalidParams
    // 也在 manifest services.provides 里声明了,别的模块可以 host.service.call / ctx.service 调它
    r.on("hello.add", params: AddParams.self) { p, host in
        let s = try await counter.add(p.by)
        if s.count > 0, s.count % 10 == 0 {
            await host.notify(title: s.greeting, body: "已经点了 \(s.count) 次")  // 需要 notification 能力
        }
        host.emit("changed")  // 推给界面:卡片、设置页等订阅了 changed 的地方会重拉
        return s
    }

    r.on("hello.reset") { _, host in
        let s = try await counter.reset()
        host.emit("changed")
        return try JSONValue(encoding: s)
    }

    // 壳发来的通知(没有 id,返回值会被忽略)
    r.on("mod.settingsChanged") { settings, host in
        await counter.setGreeting(greeting(from: settings))
        host.emit("changed")
        return .null
    }
    r.on("mod.wake") { _, _ in .null }  // 系统唤醒:需要重新采样的模块在这里处理

    return r
}
