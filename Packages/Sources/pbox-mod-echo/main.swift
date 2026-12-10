import Foundation
import PBoxModuleRuntime
import PBoxProto

/// 测试夹具模块:验证运行时 ↔ 壳侧 ModuleProcess 的完整往返。
ModuleRuntime.run(id: "echo", version: "1.0.0") { ctx in
    var r = Router()
    r.on("echo.ping") { params, _ in params }
    r.on("echo.hello") { _, _ in try JSONValue(encoding: ["dataDir": ctx.hello.dataDir, "shell": ctx.hello.shellVersion]) }
    // 回调壳能力,把壳的答复原样带回
    r.on("echo.callHost") { _, host in try await host.call("host.test", ["x": 1]) }
    r.on("echo.emit") { _, host in
        host.emit("changed", ["n": 7])
        return .null
    }
    r.on("echo.fail") { _, _ in throw RPCError(RPC.invalidParams, "故意失败") }
    r.on("echo.slow") { _, _ in
        try await Task.sleep(for: .seconds(2))
        return "late"
    }
    r.on("echo.crash") { _, _ in exit(3) }
    return r
}
