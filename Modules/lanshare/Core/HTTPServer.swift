import Foundation
import Network
import UniformTypeIdentifiers

/// 极简 HTTP/1.1 静态文件服务(Network.framework,无第三方依赖),取代 0.4.x 的 axum + tower-http。
/// - `/`、`/?p=子目录`:目录浏览页;`/dl/<相对路径>`:下载,支持单段 Range(断点续传)
/// - 安全:目标路径 realpath 后必须仍在共享根目录内(杜绝 `..` / 符号链接穿越),隐藏文件不列出
/// - 每个连接处理一个请求后关闭(Connection: close),大文件按 256KB 分块流式发送
/// - Bonjour:`_http._tcp` 广播「PBox 文件分享」
final class HTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "baohe.lanshare.http")
    private let rootPath: String
    private let onLog: @Sendable (LanLog) -> Void
    private(set) var port: UInt16 = 0

    init(port: UInt16, root: URL, onLog: @escaping @Sendable (LanLog) -> Void) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = port == 0 ? try NWListener(using: params) : try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener.service = NWListener.Service(name: "PBox 文件分享", type: "_http._tcp")
        rootPath = Self.realpath(root.path) ?? root.path
        self.onLog = onLog
    }

    /// 启动并等到真正就绪(拿到实际端口);失败抛出原因(端口占用等)。
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if !once.done {
                        once.done = true
                        self.port = self.listener.port?.rawValue ?? 0
                        c.resume(returning: self.port)
                    }
                case .failed(let e):
                    if !once.done {
                        once.done = true
                        c.resume(throwing: e)
                    }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    // MARK: - 连接

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHeader(conn, buffer: Data())
    }

    private func receiveHeader(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(conn, header: String(decoding: buf[..<end.lowerBound], as: UTF8.self))
            } else if error != nil || done || buf.count > 32 * 1024 {
                conn.cancel()
            } else {
                self.receiveHeader(conn, buffer: buf)
            }
        }
    }

    private func handle(_ conn: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, ["GET", "HEAD"].contains(String(parts[0])) else {
            return send(conn, status: "405 Method Not Allowed", headers: [:], body: Data())
        }
        let head = parts[0] == "HEAD"
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let peer: String = {
            if case .hostPort(let h, _) = conn.endpoint { return "\(h)".replacingOccurrences(of: "::ffff:", with: "") }
            return "?"
        }()
        let comps = URLComponents(string: target)
        let path = comps?.percentEncodedPath ?? "/"
        let time: String = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return f.string(from: Date())
        }()

        if path.hasPrefix("/dl/") {
            let rel = String(path.dropFirst(4)).removingPercentEncoding ?? ""
            // 续传的 Range 分段不记日志,避免一个下载刷屏(与 0.4.x 相同)
            if headers["range"] == nil { onLog(LanLog(time: time, ip: peer, path: rel, kind: "下载")) }
            return sendFile(conn, rel: rel, range: headers["range"], head: head)
        }
        if path == "/" || path.isEmpty {
            onLog(LanLog(time: time, ip: peer, path: "首页", kind: "访问"))
            let p = comps?.queryItems?.first { $0.name == "p" }?.value ?? ""
            let html = Data(indexPage(rel: p).utf8)
            return send(conn, status: "200 OK", headers: ["Content-Type": "text/html; charset=utf-8"], body: head ? Data() : html, length: html.count)
        }
        send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data("Not Found".utf8))
    }

    // MARK: - 响应

    private func send(_ conn: NWConnection, status: String, headers: [String: String], body: Data, length: Int? = nil) {
        var h = "HTTP/1.1 \(status)\r\nConnection: close\r\nServer: Baohe\r\nContent-Length: \(length ?? body.count)\r\n"
        for (k, v) in headers { h += "\(k): \(v)\r\n" }
        h += "\r\n"
        var out = Data(h.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// 解析到共享根内的真实路径;越界/不存在返回 nil
    private func resolve(_ rel: String) -> String? {
        let trimmed = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let joined = trimmed.isEmpty ? rootPath : rootPath + "/" + trimmed
        guard let real = Self.realpath(joined), real == rootPath || real.hasPrefix(rootPath + "/") else { return nil }
        return real
    }

    private func sendFile(_ conn: NWConnection, rel: String, range: String?, head: Bool) {
        var isDir: ObjCBool = false
        guard let real = resolve(rel), FileManager.default.fileExists(atPath: real, isDirectory: &isDir), !isDir.boolValue,
            let fh = FileHandle(forReadingAtPath: real)
        else {
            return send(conn, status: "404 Not Found", headers: [:], body: Data("Not Found".utf8))
        }
        let size = Self.fileSize(real)
        var start: Int64 = 0
        var end: Int64 = max(0, size - 1)
        var status = "200 OK"
        var extra: [String: String] = [:]
        if let r = range, r.hasPrefix("bytes="), let spec = r.dropFirst(6).split(separator: ",").first {
            let se = spec.split(separator: "-", omittingEmptySubsequences: false)
            if se.count == 2 {
                if se[0].isEmpty, let suffix = Int64(se[1]) {
                    start = max(0, size - suffix)
                } else if let s = Int64(se[0]) {
                    start = s
                    if let e = Int64(se[1]) { end = min(e, size - 1) }
                }
                guard start <= end, start < size else {
                    try? fh.close()
                    return send(conn, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(size)"], body: Data())
                }
                status = "206 Partial Content"
                extra["Content-Range"] = "bytes \(start)-\(end)/\(size)"
            }
        }
        let length = size == 0 ? 0 : end - start + 1
        let name = (real as NSString).lastPathComponent
        let mime = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var h = "HTTP/1.1 \(status)\r\nConnection: close\r\nServer: Baohe\r\nAccept-Ranges: bytes\r\n"
        h += "Content-Type: \(mime)\r\nContent-Length: \(length)\r\n"
        h += "Content-Disposition: attachment; filename*=UTF-8''\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file")\r\n"
        for (k, v) in extra { h += "\(k): \(v)\r\n" }
        h += "\r\n"
        let offset = start
        conn.send(content: Data(h.utf8), completion: .contentProcessed { [weak self] err in
            guard err == nil, !head, length > 0 else {
                try? fh.close()
                return conn.cancel()
            }
            do { try fh.seek(toOffset: UInt64(offset)) } catch {
                try? fh.close()
                return conn.cancel()
            }
            self?.pump(conn, fh, remaining: length)
        })
    }

    /// 分块流式发送(每块 256KB,发完一块再读下一块,内存恒定)
    private func pump(_ conn: NWConnection, _ fh: FileHandle, remaining: Int64) {
        let n = Int(min(remaining, 256 * 1024))
        guard n > 0, let chunk = try? fh.read(upToCount: n), !chunk.isEmpty else {
            try? fh.close()
            return conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
        }
        conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard err == nil else {
                try? fh.close()
                return conn.cancel()
            }
            self?.pump(conn, fh, remaining: remaining - Int64(chunk.count))
        })
    }

    // MARK: - 目录浏览页(与 0.4.x 同款样式)

    private func indexPage(rel: String) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        var target = resolve(rel) ?? rootPath
        if !fm.fileExists(atPath: target, isDirectory: &isDir) || !isDir.boolValue { target = rootPath }
        let cur = target == rootPath ? "" : String(target.dropFirst(rootPath.count + 1))
        var rows = ""
        if !cur.isEmpty {
            let parent = (cur as NSString).deletingLastPathComponent
            rows += "<li class=dir><a href=\"/?p=\(Self.encPath(parent))\"><span class=ic>↩</span>上级目录</a></li>"
        }
        let names = ((try? fm.contentsOfDirectory(atPath: target)) ?? []).filter { !$0.hasPrefix(".") }
        var dirs: [String] = []
        var files: [(String, Int64)] = []
        for n in names {
            var d: ObjCBool = false
            let full = target + "/" + n
            guard fm.fileExists(atPath: full, isDirectory: &d) else { continue }
            if d.boolValue {
                dirs.append(n)
            } else {
                files.append((n, Self.fileSize(full)))
            }
        }
        for n in dirs.sorted(by: { $0.lowercased() < $1.lowercased() }) {
            let sub = cur.isEmpty ? n : cur + "/" + n
            rows += "<li class=dir><a href=\"/?p=\(Self.encPath(sub))\"><span class=ic>📁</span>\(Self.esc(n))</a></li>"
        }
        for (n, size) in files.sorted(by: { $0.0.lowercased() < $1.0.lowercased() }) {
            let sub = cur.isEmpty ? n : cur + "/" + n
            let kb = Double(size) / 1024
            let sz = kb >= 1024 ? String(format: "%.1f MB", kb / 1024) : String(format: "%.0f KB", kb)
            rows += "<li><a href=\"/dl/\(Self.encPath(sub))\" download><span class=ic>📄</span>\(Self.esc(n))</a><span class=sz>\(sz)</span></li>"
        }
        if rows.isEmpty { rows = "<li class=empty>此文件夹为空</li>" }
        let crumb = cur.isEmpty ? "" : "<p class=path>/\(Self.esc(cur))</p>"
        return """
            <!doctype html><html lang=zh><head><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'><title>宝盒 · 文件分享</title><style>\
            *{box-sizing:border-box}body{font-family:-apple-system,system-ui,sans-serif;max-width:680px;margin:0 auto;padding:24px 18px 48px;color:#1c1c1e;background:#f5f5f7}\
            header{display:flex;align-items:center;justify-content:space-between;margin-bottom:6px}.brand{display:flex;align-items:center;gap:10px}\
            .logo{width:30px;height:30px;border-radius:8px;background:linear-gradient(145deg,#ff8a3d,#ff5e3a);color:#fff;font-weight:700;font-size:16px;display:flex;align-items:center;justify-content:center;box-shadow:0 2px 6px rgba(255,94,58,.35)}\
            .brand b{font-size:17px;font-weight:700}\
            .path{color:#8e8e93;font-size:13px;margin:2px 0 14px;word-break:break-all}ul{list-style:none;padding:0;margin:12px 0 0}\
            li{display:flex;justify-content:space-between;align-items:center;padding:12px 14px;background:#fff;border-radius:10px;margin-bottom:8px;box-shadow:0 1px 3px rgba(0,0,0,.06)}\
            li a{display:flex;align-items:center;gap:10px;color:#1c1c1e;text-decoration:none;font-weight:500;word-break:break-all;min-width:0}li.dir a{color:#007aff}\
            .ic{flex:none;font-size:16px;width:20px;text-align:center}.sz{color:#8e8e93;font-size:13px;margin-left:12px;white-space:nowrap}.empty{justify-content:center;color:#8e8e93}\
            @media(prefers-color-scheme:dark){body{background:#000;color:#f5f5f7}li{background:#1c1c1e}li a{color:#f5f5f7}li.dir a{color:#0a84ff}}\
            </style></head><body><header><div class=brand><span class=logo>宝</span><b>宝盒 · 文件分享</b></div></header>\(crumb)<ul>\(rows)</ul></body></html>
            """
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 逐段编码相对路径,保留 `/`
    static func encPath(_ rel: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return rel.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }.joined(separator: "/")
    }

    static func fileSize(_ path: String) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path), let n = attrs[.size] as? NSNumber else { return 0 }
        return n.int64Value
    }

    static func realpath(_ path: String) -> String? {
        guard let p = Darwin.realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}
