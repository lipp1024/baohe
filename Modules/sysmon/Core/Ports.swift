import Darwin
import Foundation

/// 监听端口管理:列出 TCP LISTEN 端口及进程,支持结束进程(与 0.4.x ports.rs 同逻辑)。
enum Ports {
    /// 带硬超时跑命令,返回 (退出码, stdout)。lsof 遇网络挂载/僵死句柄可能永久阻塞——超时即杀,
    /// 绝不留挂起子进程(超时返回 nil)。stdout 在后台持续读,避免输出塞满管道卡住子进程。
    static func run(_ path: String, _ args: [String], seconds: Double) -> (status: Int32, out: Data)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let h = pipe.fileHandleForReading
        DispatchQueue.global().async {
            box.data = h.readDataToEndOfFile()
            done.signal()
        }
        let deadline = Date().addingTimeInterval(seconds)
        while p.isRunning && Date() < deadline { usleep(40_000) }
        if p.isRunning {
            p.terminate()
            Darwin.kill(p.processIdentifier, SIGKILL)
            return nil
        }
        _ = done.wait(timeout: .now() + 1)
        return (p.terminationStatus, box.data)
    }

    static func runCapped(_ path: String, _ args: [String], seconds: Double) -> Data? {
        run(path, args, seconds: seconds)?.out
    }

    static func list() -> [PortEntry] {
        // -F 机器可读;-b 不做可能阻塞的内核调用(网络挂载点上不挂死),再套 4s 硬超时
        guard let out = runCapped("/usr/sbin/lsof", ["-b", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpctn"], seconds: 4) else { return [] }
        return parse(String(decoding: out, as: UTF8.self))
    }

    /// 以 root 列出全部监听端口(含系统/其它用户进程)。会弹管理员授权框;取消返回空。
    /// 末尾 `; true`:lsof 常因个别句柄告警返回非 0,`do shell script` 会把非 0 当错误。
    static func listRoot() -> [PortEntry] {
        guard let text = runAdmin("/usr/sbin/lsof -b -nP -iTCP -sTCP:LISTEN -Fpctn 2>/dev/null; true") else { return [] }
        return parse(text)
    }

    static func parse(_ text: String) -> [PortEntry] {
        var res: [PortEntry] = []
        var seen = Set<String>()
        var pid: Int32 = 0
        var cmd = ""
        var fam = ""
        for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
            let tag = line.first!
            let val = String(line.dropFirst())
            switch tag {
            case "p": pid = Int32(val) ?? 0
            case "c": cmd = val
            case "t": fam = val
            case "n":
                guard let colon = val.lastIndex(of: ":"), let port = Int(val[val.index(after: colon)...]) else { continue }
                let addr = String(val[..<colon])
                if seen.insert("\(pid)-\(port)").inserted {
                    res.append(PortEntry(port: port, addr: addr, pid: pid, process: cmd, cmd: cmd, family: fam))
                }
            default: break
            }
        }
        // 补全完整命令行(lsof 的进程名会截断)
        let pids = Array(Set(res.map(\.pid))).sorted()
        if !pids.isEmpty,
            let out = runCapped("/bin/ps", ["-p", pids.map(String.init).joined(separator: ","), "-o", "pid=,args="], seconds: 3)
        {
            var full: [Int32: String] = [:]
            for line in String(decoding: out, as: UTF8.self).split(separator: "\n") {
                let t = line.drop { $0 == " " }
                guard let sp = t.firstIndex(of: " "), let p = Int32(t[..<sp]) else { continue }
                full[p] = t[t.index(after: sp)...].trimmingCharacters(in: .whitespaces)
            }
            for i in res.indices { if let f = full[res[i].pid], !f.isEmpty { res[i].cmd = f } }
        }
        return res.sorted { $0.port < $1.port }
    }

    /// 结束进程:先 SIGTERM,350ms 后仍在则 SIGKILL。
    static func kill(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        Darwin.kill(pid, SIGTERM)
        usleep(350_000)
        if Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
        return true
    }

    /// 以 root 结束进程(可结束系统/其它用户的进程)。
    static func killRoot(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        return runAdmin("/bin/kill -9 \(pid)") != nil
    }

    /// 以管理员权限跑一条 shell(系统授权框)。用户取消(非 0 退出)返回 nil。
    /// `do shell script` 用 \r 分行,归一化成 \n。
    static func runAdmin(_ shell: String) -> String? {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        guard let r = run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"], seconds: 120),
            r.status == 0
        else { return nil }
        return String(decoding: r.out, as: UTF8.self).replacingOccurrences(of: "\r", with: "\n")
    }
}
