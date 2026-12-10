import Foundation

/// NDJSON 分帧器:把任意切分的字节块拼回一行一帧。
///
/// - 半帧缓存到下一块;空行跳过;行尾 `\r` 去掉。
/// - 单帧超过 `maxBytes` 时整帧丢弃(直到下一个换行),返回值里计入 `dropped`,
///   不让一个失控的模块把壳内存吃光。
public struct LineFramer: Sendable {
    public let maxBytes: Int
    private var buffer = Data()
    private var discarding = false
    public private(set) var dropped = 0

    public init(maxBytes: Int = RPC.maxFrameBytes) {
        self.maxBytes = maxBytes
    }

    /// 喂入一块字节,返回其中完整的行(不含换行符)。
    public mutating func push(_ chunk: Data) -> [Data] {
        var lines: [Data] = []
        var start = chunk.startIndex
        while let nl = chunk[start...].firstIndex(of: 0x0A) {
            let piece = chunk[start..<nl]
            if discarding {
                discarding = false
                buffer.removeAll(keepingCapacity: true)
            } else if buffer.count + piece.count > maxBytes {
                dropped += 1
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(piece)
                if let line = Self.trimmed(buffer) { lines.append(line) }
                buffer.removeAll(keepingCapacity: true)
            }
            start = chunk.index(after: nl)
        }
        let rest = chunk[start...]
        if !discarding {
            if buffer.count + rest.count > maxBytes {
                dropped += 1
                discarding = true
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(rest)
            }
        }
        return lines
    }

    private static func trimmed(_ data: Data) -> Data? {
        var d = data
        if d.last == 0x0D { d.removeLast() }
        if d.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return nil }
        return Data(d)
    }
}
