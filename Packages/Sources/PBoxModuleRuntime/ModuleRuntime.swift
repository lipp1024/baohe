import Foundation
import PBoxProto

/// 模块逻辑进程运行时。用法:
///
/// ```swift
/// ModuleRuntime.run(id: "battery", version: "1.0.0") { ctx in
///     var r = Router()
///     r.on("battery.snapshot") { _, host in try JSONValue(encoding: snapshot()) }
///     return r
/// }
/// ```
///
/// - stdout 只走协议帧(一行一帧);日志一律 `host.log` / stderr。
/// - 每个请求在独立 Task 里处理(handler 内可再 `host.call`);**请求路径不做慢事**,耗时活放后台
///   完成后 `host.emit("changed")` 让 UI 重拉。
/// - `mod.shutdown`、stdin EOF、父进程(壳)消失 → 自行退出,不留孤儿进程。
public enum ModuleRuntime {
    public struct Context: Sendable {
        public let hello: HelloResult
        public let host: HostLink
        public var dataDirectory: URL { URL(fileURLWithPath: hello.dataDir, isDirectory: true) }
    }

    public static func run(id: String, version: String, setup: @escaping @Sendable (Context) async -> Router) -> Never {
        let io = StdIO()
        let host = HostLink(module: id, io: io)
        io.onFrame = { frame in host.receive(frame) }
        io.startReading()
        watchParent()

        Task {
            do {
                let raw = try await host.call(
                    "host.hello", try JSONValue(encoding: HelloParams(module: id, version: version)), id: 0, timeout: 30)
                let hello = try raw.decode(HelloResult.self)
                let router = await setup(Context(hello: hello, host: host))
                host.install(router)
            } catch {
                FileHandle.standardError.write(Data("[\(id)] 握手失败:\(error),退出\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    /// 壳被强杀时 stdin 未必立刻 EOF;轮询父进程,变成 launchd(1)即退出。
    static func watchParent() {
        let original = getppid()
        let t = Thread {
            while true {
                Thread.sleep(forTimeInterval: 2)
                if getppid() != original || getppid() == 1 { exit(0) }
            }
        }
        t.stackSize = 64 * 1024
        t.start()
    }
}

/// 方法路由表。handler 抛 `RPCError` 原样回给调用方,其它错误映射为 internalError。
public struct Router: Sendable {
    public typealias Handler = @Sendable (JSONValue, HostLink) async throws -> JSONValue
    var handlers: [String: Handler] = [:]

    public init() {}

    public mutating func on(_ method: String, _ handler: @escaping Handler) {
        handlers[method] = handler
    }

    /// 便捷:Decodable 参数 + Encodable 结果。
    public mutating func on<P: Decodable & Sendable, R: Encodable & Sendable>(
        _ method: String, params: P.Type, _ handler: @escaping @Sendable (P, HostLink) async throws -> R
    ) {
        handlers[method] = { raw, host in
            let p: P
            do { p = try raw.decode(P.self) } catch { throw RPCError(RPC.invalidParams, "参数无法解析:\(error)") }
            return try JSONValue(encoding: try await handler(p, host))
        }
    }
}

/// 到壳的通道:回调壳能力(host.*)、发事件、写日志。线程安全。
public final class HostLink: @unchecked Sendable {
    public let module: String
    private let io: StdIO
    private let lock = NSLock()
    private var nextID: UInt64 = 1
    private var pending: [UInt64: CheckedContinuation<JSONValue, Error>] = [:]
    private var router: Router?
    /// 握手完成前到达的请求先排队(0.4.x SDK 直接丢弃,调用方只能干等超时)
    private var backlog: [Frame] = []

    init(module: String, io: StdIO) {
        self.module = module
        self.io = io
    }

    // MARK: 对外 API

    /// 调用壳能力(如 host.notify / host.tray.push / host.service.call)。默认 10s 超时。
    public func call(_ method: String, _ params: JSONValue = .object([:]), timeout: TimeInterval = 10) async throws -> JSONValue {
        let id = lock.withLock { () -> UInt64 in
            defer { nextID += 1 }
            return nextID
        }
        return try await call(method, params, id: id, timeout: timeout)
    }

    /// 发事件给本模块 UI(UI 侧 `ctx.on(event)` 收)。
    public func emit(_ event: String, _ payload: JSONValue = .null) {
        send(.notification("host.emit", params: ["event": .string(event), "payload": payload]))
    }

    public func notify(title: String, body: String) async {
        _ = try? await call("host.notify", ["title": .string(title), "body": .string(body)])
    }

    /// 托盘文本源。
    public func trayText(mode: String, _ text: String) {
        send(.notification("host.tray.push", params: ["mode": .string(mode), "text": .string(text)]))
    }

    /// 托盘自绘图标源(RGBA,按 2x 绘制;`key` 不变则壳不重绘)。
    public func trayIcon(mode: String, rgba: Data, width: Int, height: Int, key: String, template: Bool) {
        send(.notification("host.tray.push", params: [
            "mode": .string(mode),
            "icon": ["rgba": .string(rgba.base64EncodedString()), "w": .int(Int64(width)), "h": .int(Int64(height)), "key": .string(key), "template": .bool(template)],
        ]))
    }

    /// 跨模块联动(manifest services.uses 必须声明)。
    public func service(_ target: String, _ method: String, _ payload: JSONValue = .null) async throws -> JSONValue {
        try await call("host.service.call", ["target": .string(target), "method": .string(method), "payload": payload])
    }

    public func log(_ message: String) {
        FileHandle.standardError.write(Data("[\(module)] \(message)\n".utf8))
    }

    // MARK: 内部

    func call(_ method: String, _ params: JSONValue, id: UInt64, timeout: TimeInterval) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock { pending[id] = cont }
            send(.request(id: id, method: method, params: params))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let c = self.lock.withLock({ self.pending.removeValue(forKey: id) }) else { return }
                c.resume(throwing: RPCError(RPC.timeout, "\(method) 调用超时"))
            }
        }
    }

    func install(_ router: Router) {
        let queued = lock.withLock { () -> [Frame] in
            self.router = router
            defer { backlog = [] }
            return backlog
        }
        queued.forEach(dispatch)
    }

    func receive(_ frame: Frame) {
        if frame.isResponse, let id = frame.id {
            guard let cont = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
            if let err = frame.error {
                cont.resume(throwing: err)
            } else {
                cont.resume(returning: frame.result ?? .null)
            }
            return
        }
        guard let method = frame.method else { return }
        if method == "mod.shutdown" {
            if let id = frame.id { send(.ok(id: id, result: .null)) }
            exit(0)
        }
        let ready = lock.withLock { () -> Bool in
            if router == nil { backlog.append(frame) }
            return router != nil
        }
        if ready { dispatch(frame) }
    }

    private func dispatch(_ frame: Frame) {
        guard let method = frame.method, let router = lock.withLock({ router }) else { return }
        Task {
            let result: Result<JSONValue, RPCError>
            if let handler = router.handlers[method] {
                do {
                    result = .success(try await handler(frame.params ?? .null, self))
                } catch let e as RPCError {
                    result = .failure(e)
                } catch {
                    result = .failure(RPCError(RPC.internalError, "\(error)"))
                }
            } else {
                result = .failure(RPCError(RPC.methodNotFound, "未知方法 \(method)"))
            }
            guard let id = frame.id else { return }  // 通知不回
            switch result {
            case .success(let v): send(.ok(id: id, result: v))
            case .failure(let e): send(.failure(id: id, error: e))
            }
        }
    }

    private func send(_ frame: Frame) {
        io.write(frame)
    }
}

/// stdio 读写。读在专用线程(阻塞 read),写串行加锁,一帧一行。
final class StdIO: @unchecked Sendable {
    var onFrame: (@Sendable (Frame) -> Void)?
    private let writeLock = NSLock()

    func startReading() {
        let t = Thread { [self] in
            var framer = LineFramer()
            let input = FileHandle.standardInput
            while true {
                let chunk = input.availableData
                if chunk.isEmpty { exit(0) }  // stdin EOF:壳退出或主动停我
                for line in framer.push(chunk) {
                    guard let frame = try? Frame.decode(line: line) else {
                        FileHandle.standardError.write(Data("丢弃无法解析的帧\n".utf8))
                        continue
                    }
                    onFrame?(frame)
                }
            }
        }
        t.start()
    }

    func write(_ frame: Frame) {
        guard var data = try? frame.encodedLine() else { return }
        data.append(0x0A)
        writeLock.withLock { FileHandle.standardOutput.write(data) }
    }
}

/// 模块持久化一律用它:同目录临时文件 + fsync + rename。断电/崩溃/磁盘满不留空文件或半截 JSON。
public func atomicWrite(_ data: Data, to url: URL) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(getpid())")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let ok = data.withUnsafeBytes { raw -> Bool in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            off += n
        }
        return fsync(fd) == 0
    }
    close(fd)
    guard ok, rename(tmp.path, url.path) == 0 else {
        unlink(tmp.path)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
