import Foundation

/// 原子落盘:同目录临时文件写入 + fsync + rename(与 0.4.x `atomic_write` 同语义、同临时名)。
/// 断电/崩溃/磁盘写满时旧文件要么完整保留、要么被完整新文件替换,绝不出现空文件或半截 JSON。
public enum AtomicFile {
    public static func write(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(getpid())")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw posixError() }
        var ok = false
        defer {
            if !ok { unlink(tmp.path) }
        }
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    let e = posixError()
                    close(fd)
                    throw e
                }
                off += n
            }
        }
        if fsync(fd) != 0 {
            let e = posixError()
            close(fd)
            throw e
        }
        close(fd)
        guard rename(tmp.path, url.path) == 0 else { throw posixError() }
        ok = true
    }

    /// 是否为 atomic_write 残留的临时文件(读目录时应忽略)。
    public static func isTempArtifact(_ name: String) -> Bool {
        name.hasPrefix(".") && name.contains(".tmp-")
    }

    private static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
