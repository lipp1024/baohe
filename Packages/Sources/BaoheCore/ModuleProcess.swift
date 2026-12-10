import Foundation
import PBoxProto

/// 一个模块逻辑子进程(壳侧)。只依赖 Foundation,可在 `swift test` 里端到端测。
///
/// - stdout:NDJSON 协议帧,在 GCD 读回调里分帧;响应就地完成等待者,请求/通知经 `onEvent` 交给壳路由
///   (路由在主 actor 上**异步**处理,绝不阻塞读回调——0.4.x 在读线程里同步跑 host.service.call 会互相卡死)。
/// - stderr:追加进模块日志(超 5MB 截断重来)。
/// - 进程退出:所有等待中的调用以 `disconnected` 失败(0.4.x 误报成超时)。
public final class ModuleProcess: @unchecked Sendable {
    public enum Event: Sendable {
        /// 模块发来的请求(有 id,需 `reply`)或通知(无 id)
        case incoming(Frame)
        /// 进程退出;`expected` = 壳主动停止
        case exited(status: Int32, expected: Bool)
    }

    public let moduleID: String
    public let executable: URL
    public let logURL: URL?
    private let environment: [String: String]
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var pending: [UInt64: CheckedContinuation<JSONValue, Error>] = [:]
    private var nextID: UInt64 = 1
    private var stopping = false
    private var framer = LineFramer()
    private var onEvent: (@Sendable (Event) -> Void)?

    public init(moduleID: String, executable: URL, logURL: URL?, environment: [String: String] = [:]) {
        self.moduleID = moduleID
        self.executable = executable
        self.logURL = logURL
        self.environment = environment
    }

    public var pid: Int32? { lock.withLock { process?.isRunning == true ? process?.processIdentifier : nil } }

    public func start(onEvent: @escaping @Sendable (Event) -> Void) throws {
        self.onEvent = onEvent
        let p = Process()
        p.executableURL = executable
        var env = ProcessInfo.processInfo.environment
        env.merge(environment) { _, new in new }
        env["PBOX_MODULE_ID"] = moduleID
        p.environment = env
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self else { return }
            if data.isEmpty {
                h.readabilityHandler = nil
                return
            }
            self.consume(data)
        }
        let log = logURL.flatMap(Self.openLog)
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                return
            }
            log?.write(data)
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            let (waiters, expected) = self.lock.withLock { () -> ([CheckedContinuation<JSONValue, Error>], Bool) in
                let w = Array(self.pending.values)
                self.pending.removeAll()
                return (w, self.stopping)
            }
            for w in waiters { w.resume(throwing: RPCError(RPC.disconnected, "模块进程已退出")) }
            try? log?.close()
            self.onEvent?(.exited(status: proc.terminationStatus, expected: expected))
        }
        try p.run()
        lock.withLock {
            process = p
            stdinHandle = inPipe.fileHandleForWriting
        }
    }

    // MARK: - 壳 → 模块

    public func call(_ method: String, _ params: JSONValue = .null, timeout: TimeInterval) async throws -> JSONValue {
        let id = lock.withLock { () -> UInt64 in
            defer { nextID += 1 }
            return nextID
        }
        return try await withCheckedThrowingContinuation { cont in
            lock.withLock { pending[id] = cont }
            guard write(.request(id: id, method: method, params: params)) else {
                if let c = lock.withLock({ pending.removeValue(forKey: id) }) {
                    c.resume(throwing: RPCError(RPC.moduleDown, "模块未运行"))
                }
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let c = self.lock.withLock({ self.pending.removeValue(forKey: id) }) else { return }
                c.resume(throwing: RPCError(RPC.timeout, "\(method) 调用超时"))
            }
        }
    }

    public func notify(_ method: String, _ params: JSONValue = .null) {
        write(.notification(method, params: params))
    }

    public func reply(id: UInt64, _ result: Result<JSONValue, RPCError>) {
        switch result {
        case .success(let v): write(.ok(id: id, result: v))
        case .failure(let e): write(.failure(id: id, error: e))
        }
    }

    /// 优雅停止:mod.shutdown → 宽限期 → SIGTERM → SIGKILL。用 Process 对象发信号,不会误杀复用的 pid。
    public func stop(grace: TimeInterval = 3) async {
        let p = lock.withLock { () -> Process? in
            stopping = true
            return process
        }
        guard let p, p.isRunning else { return }
        _ = try? await call("mod.shutdown", .null, timeout: min(grace, 1))
        let deadline = Date().addingTimeInterval(grace)
        while p.isRunning && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        if p.isRunning { p.terminate() }
        try? await Task.sleep(for: .milliseconds(300))
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    /// 退出路径专用的**同步**停止:不依赖任何 actor/主队列调度
    /// (AppKit terminateLater 的模态循环里主队列不再出队,异步停止会永远等不到)。
    /// 先只发通知,由调用方统一等待,所有模块并行收尾。
    public func beginShutdown() {
        lock.withLock { stopping = true }
        write(.notification("mod.shutdown", params: .null))
    }

    public var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// beginShutdown 之后:宽限期内没退的 SIGTERM,再不退 SIGKILL。
    public func forceStopIfRunning() {
        guard let p = lock.withLock({ process }), p.isRunning else { return }
        p.terminate()
        usleep(150_000)
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    // MARK: - 内部

    @discardableResult
    private func write(_ frame: Frame) -> Bool {
        guard var data = try? frame.encodedLine() else { return false }
        data.append(0x0A)
        return lock.withLock { () -> Bool in
            guard let h = stdinHandle, process?.isRunning == true else { return false }
            do {
                try h.write(contentsOf: data)
                return true
            } catch {
                return false
            }
        }
    }

    /// GCD 读回调里调用(同一 handle 的回调串行),framer 只在这里访问。
    private func consume(_ data: Data) {
        for line in framer.push(data) {
            guard let frame = try? Frame.decode(line: line) else { continue }
            if frame.isResponse, let id = frame.id {
                guard let cont = lock.withLock({ pending.removeValue(forKey: id) }) else { continue }
                if let err = frame.error {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: frame.result ?? .null)
                }
            } else if frame.isCall {
                onEvent?(.incoming(frame))
            }
        }
    }

    private static func openLog(_ url: URL) -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int, size > 5 * 1024 * 1024 {
            try? fm.removeItem(at: url)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }
}

/// 崩溃退避重启策略(与 0.4.x 相同:10s / 30s / 120s,5 分钟内崩溃超过 3 次放弃)。
public struct RestartPolicy: Sendable {
    public static let delays: [TimeInterval] = [10, 30, 120]
    public static let window: TimeInterval = 300
    public static let maxCrashes = 3
    private(set) var crashes: [Date] = []

    public init() {}

    /// 记一次崩溃;返回下次重启延时,nil = 放弃(进入 crashed 态,需用户手动重启/停用再启用)。
    public mutating func recordCrash(at now: Date = Date()) -> TimeInterval? {
        crashes = crashes.filter { now.timeIntervalSince($0) < Self.window }
        crashes.append(now)
        guard crashes.count <= Self.maxCrashes else { return nil }
        return Self.delays[min(crashes.count - 1, Self.delays.count - 1)]
    }

    /// 用户手动重启 / 停用后再启用:清零(0.4.x crashed 态停用再启用也救不回来)。
    public mutating func reset() { crashes = [] }
}

/// 跨模块联动鉴权(纯逻辑,移植 bus.rs check_service + service_route)。
public enum ServiceAuth {
    public static func check(caller: ModuleManifest, method: String, target: ModuleManifest?, targetEnabled: Bool) -> RPCError? {
        guard caller.uses(method) else {
            return RPCError(RPC.serviceDenied, "\(caller.id) 未在 services.uses 声明 \(method)")
        }
        guard let target else { return RPCError(RPC.moduleDown, "目标模块未安装") }
        guard target.id != caller.id else { return RPCError(RPC.serviceDenied, "不能联动调用自身") }
        guard target.provides(method) else {
            return RPCError(RPC.serviceDenied, "\(target.id) 未提供 \(method)")
        }
        guard targetEnabled else { return RPCError(RPC.moduleDown, "模块已停用") }
        return nil
    }
}
