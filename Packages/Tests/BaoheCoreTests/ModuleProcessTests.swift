import Foundation
import PBoxProto
import Testing

@testable import BaoheCore

/// 端到端:壳侧 ModuleProcess ↔ 模块侧 PBoxModuleRuntime(真实子进程 pbox-mod-echo)。
@Suite("模块进程往返", .serialized)
struct ModuleProcessTests {
    static var echoBinary: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/pbox-mod-echo")
    }

    /// 起一个 echo 模块并扮演壳:应答 host.hello、host.test;收集 emit。
    final class FakeShell: @unchecked Sendable {
        let proc: ModuleProcess
        let lock = NSLock()
        var emits: [JSONValue] = []
        var exits: [(Int32, Bool)] = []
        var helloSeen = false

        init() throws {
            proc = ModuleProcess(moduleID: "echo", executable: ModuleProcessTests.echoBinary, logURL: nil)
            try proc.start { [weak self] ev in self?.handle(ev) }
        }

        func handle(_ ev: ModuleProcess.Event) {
            switch ev {
            case .incoming(let f):
                switch f.method {
                case "host.hello":
                    lock.withLock { helloSeen = true }
                    let hello = HelloResult(shellVersion: "1.0.0-test", dataDir: "/tmp/echo", settings: [:], appearance: "dark")
                    proc.reply(id: f.id!, .success(try! JSONValue(encoding: hello)))
                case "host.test":
                    proc.reply(id: f.id!, .success(["fromShell": true, "got": f.params ?? .null]))
                case "host.emit":
                    lock.withLock { emits.append(f.params ?? .null) }
                default:
                    if let id = f.id { proc.reply(id: id, .failure(RPCError(RPC.methodNotFound, "x"))) }
                }
            case .exited(let s, let expected):
                lock.withLock { exits.append((s, expected)) }
            }
        }

        func waitHello() async throws {
            for _ in 0..<100 {
                if lock.withLock({ helloSeen }) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("握手超时")
        }
    }

    @Test func roundTrips() async throws {
        let shell = try FakeShell()
        try await shell.waitHello()
        // 普通调用
        #expect(try await shell.proc.call("echo.ping", ["a": 1], timeout: 5) == ["a": 1])
        // 握手上下文到达模块
        let h = try await shell.proc.call("echo.hello", timeout: 5)
        #expect(h["dataDir"] == "/tmp/echo")
        #expect(h["shell"] == "1.0.0-test")
        // 模块回调壳(壳的应答穿回模块再回来)
        let back = try await shell.proc.call("echo.callHost", timeout: 5)
        #expect(back["fromShell"] == true)
        #expect(back["got"]?["x"] == .int(1))
        // 模块抛 RPCError 原样到壳
        await #expect(throws: RPCError(RPC.invalidParams, "故意失败")) { try await shell.proc.call("echo.fail", timeout: 5) }
        // 未知方法
        do {
            _ = try await shell.proc.call("echo.nope", timeout: 5)
            Issue.record("应抛错")
        } catch let e as RPCError {
            #expect(e.code == RPC.methodNotFound)
        }
        // 事件
        _ = try await shell.proc.call("echo.emit", timeout: 5)
        try await Task.sleep(for: .milliseconds(100))
        #expect(shell.lock.withLock { shell.emits.first?["event"] } == "changed")
        // 超时
        do {
            _ = try await shell.proc.call("echo.slow", timeout: 0.3)
            Issue.record("应超时")
        } catch let e as RPCError {
            #expect(e.code == RPC.timeout)
        }
        // 优雅停止
        await shell.proc.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(shell.lock.withLock { shell.exits.first?.1 } == true, "主动停止标记为 expected")
    }

    @Test func crashFailsPendingAsDisconnected() async throws {
        let shell = try FakeShell()
        try await shell.waitHello()
        do {
            _ = try await shell.proc.call("echo.crash", timeout: 5)
            Issue.record("应抛错")
        } catch let e as RPCError {
            #expect(e.code == RPC.disconnected, "进程退出要报 disconnected 而不是超时")
        }
        try await Task.sleep(for: .milliseconds(200))
        let exit = shell.lock.withLock { shell.exits.first }
        #expect(exit?.0 == 3)
        #expect(exit?.1 == false, "崩溃不是 expected")
        // 进程没了再调用:立即 moduleDown
        await #expect(throws: RPCError(RPC.moduleDown, "模块未运行")) { try await shell.proc.call("echo.ping", timeout: 5) }
    }
}

@Suite("重启策略与联动鉴权")
struct SupervisionLogicTests {
    @Test func backoffThenGiveUp() {
        var p = RestartPolicy()
        let t0 = Date()
        #expect(p.recordCrash(at: t0) == 10)
        #expect(p.recordCrash(at: t0.addingTimeInterval(20)) == 30)
        #expect(p.recordCrash(at: t0.addingTimeInterval(60)) == 120)
        #expect(p.recordCrash(at: t0.addingTimeInterval(200)) == nil, "5 分钟内第 4 次放弃")
        p.reset()
        #expect(p.recordCrash(at: t0.addingTimeInterval(210)) == 10)
    }

    @Test func oldCrashesExpire() {
        var p = RestartPolicy()
        let t0 = Date()
        _ = p.recordCrash(at: t0)
        _ = p.recordCrash(at: t0.addingTimeInterval(1))
        _ = p.recordCrash(at: t0.addingTimeInterval(2))
        #expect(p.recordCrash(at: t0.addingTimeInterval(400)) == 10, "窗口外的旧崩溃被遗忘")
    }

    func manifest(_ json: String) -> ModuleManifest {
        try! JSONDecoder().decode(ModuleManifest.self, from: Data(json.utf8))
    }

    @Test func serviceAuthorization() {
        let cal = manifest(#"{"id":"calendar","version":"1.0.0","services":{"uses":["note.createFromText"]}}"#)
        let note = manifest(#"{"id":"note","version":"1.0.0","services":{"provides":[{"method":"note.createFromText"}]}}"#)
        let other = manifest(#"{"id":"other","version":"1.0.0"}"#)
        #expect(ServiceAuth.check(caller: cal, method: "note.createFromText", target: note, targetEnabled: true) == nil)
        #expect(ServiceAuth.check(caller: other, method: "note.createFromText", target: note, targetEnabled: true)?.code == RPC.serviceDenied)
        #expect(ServiceAuth.check(caller: cal, method: "note.createFromText", target: other, targetEnabled: true)?.code == RPC.serviceDenied)
        #expect(ServiceAuth.check(caller: cal, method: "note.createFromText", target: note, targetEnabled: false)?.code == RPC.moduleDown)
        #expect(ServiceAuth.check(caller: cal, method: "note.createFromText", target: nil, targetEnabled: true)?.code == RPC.moduleDown)
    }
}

@Suite("清单 v2")
struct ManifestTests {
    @Test func lenientDecodeAndTraySourceForms() throws {
        let single = try JSONDecoder().decode(ModuleManifest.self, from: Data(#"{"id":"battery","version":"1.0.0","traySource":{"mode":"battery","label":"电量"}}"#.utf8))
        #expect(single.traySource == [.init(mode: "battery", label: "电量")])
        #expect(single.services.uses.isEmpty)
        #expect(single.minShell == "1.0.0")
        let multi = try JSONDecoder().decode(ModuleManifest.self, from: Data(#"{"id":"sysmon","version":"1.0.0","traySource":{"modes":[{"mode":"cpu","label":"CPU"},{"mode":"net","label":"网速"}]},"unknownField":42}"#.utf8))
        #expect(multi.ownsTrayMode("net"))
        #expect(!multi.ownsTrayMode("battery"))
        // 编码后再解码不变
        let again = try JSONDecoder().decode(ModuleManifest.self, from: JSONEncoder().encode(multi))
        #expect(again == multi)
    }

    @Test func cardActionsCappedAtThree() throws {
        let m = try JSONDecoder().decode(ModuleManifest.self, from: Data(#"{"id":"x","version":"1.0.0","panel":{"card":{"actions":[{"id":"a"},{"id":"b"},{"id":"c"},{"id":"d"}]}}}"#.utf8))
        #expect(m.panel?.card?.actions.count == 3)
        #expect(m.panel?.card?.actions.first?.handler == "event")
    }

    @Test func semver() {
        #expect(SemVer("1.2.10") > SemVer("1.2.9"))
        #expect(SemVer("1.0") == SemVer("1.0.0"))
        #expect(SemVer("0.4.8") < SemVer("1.0.0"))
        #expect(SemVer("1.0.0-beta.1") == SemVer("1.0.0"))
    }
}
