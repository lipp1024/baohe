import Foundation

/// 框架与模块逻辑进程之间的协议:NDJSON JSON-RPC 2.0 over stdio。
/// 与 0.4.x 的 `sdk/pbox-proto` 帧格式逐字段一致(stdout 只走协议帧,日志走 stderr,大负载传文件路径)。
public enum RPC {
    /// 协议版本,模块在 host.hello 里上报。
    public static let protoVersion: UInt32 = 1
    /// 单帧上限。超限整帧丢弃(大负载一律走临时文件路径)。
    public static let maxFrameBytes = 8 * 1024 * 1024

    // 错误码(与 0.4.x 相同)
    public static let methodNotFound: Int64 = -32601
    public static let invalidParams: Int64 = -32602
    public static let internalError: Int64 = -32603
    /// 调用了 manifest.capabilities 未声明的框架能力
    public static let capabilityDenied: Int64 = -32001
    /// 目标模块未运行 / 已崩溃 / 已停用
    public static let moduleDown: Int64 = -32002
    /// 调用超时
    public static let timeout: Int64 = -32003
    /// 联动调用未在 services.uses / provides 中声明
    public static let serviceDenied: Int64 = -32004
    /// 对端进程退出,等待中的调用被取消(0.4.x 误报成超时,这里单列)
    public static let disconnected: Int64 = -32005
}

public struct RPCError: Error, Codable, Sendable, Hashable, CustomStringConvertible {
    public var code: Int64
    public var message: String

    public init(_ code: Int64, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "RPCError(\(code)): \(message)" }
}

/// 单帧。请求(method+id)、通知(method 无 id)、响应(result/error+id)共用一个结构,按字段有无区分。
public struct Frame: Codable, Sendable, Hashable {
    public var jsonrpc: String
    public var id: UInt64?
    public var method: String?
    public var params: JSONValue?
    public var result: JSONValue?
    public var error: RPCError?

    public init(
        id: UInt64? = nil, method: String? = nil, params: JSONValue? = nil,
        result: JSONValue? = nil, error: RPCError? = nil
    ) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
        self.result = result
        self.error = error
    }

    public static func request(id: UInt64, method: String, params: JSONValue) -> Frame {
        Frame(id: id, method: method, params: params)
    }

    public static func notification(_ method: String, params: JSONValue) -> Frame {
        Frame(method: method, params: params)
    }

    public static func ok(id: UInt64, result: JSONValue) -> Frame {
        Frame(id: id, result: result)
    }

    public static func failure(id: UInt64, error: RPCError) -> Frame {
        Frame(id: id, error: error)
    }

    /// 请求或通知(带 method)
    public var isCall: Bool { method != nil }
    /// 响应(无 method、带 id)
    public var isResponse: Bool { method == nil && id != nil }

    /// 编码为一行(不含换行)。省略 nil 字段,与 serde `skip_serializing_if` 一致。
    public func encodedLine() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return try enc.encode(self)
    }

    public static func decode(line: Data) throws -> Frame {
        try JSONDecoder().decode(Frame.self, from: line)
    }
}

// MARK: - 握手

/// 模块启动后发出的第一帧请求 host.hello 的参数。
public struct HelloParams: Codable, Sendable, Hashable {
    public var module: String
    public var version: String
    public var proto: UInt32

    public init(module: String, version: String, proto: UInt32 = RPC.protoVersion) {
        self.module = module
        self.version = version
        self.proto = proto
    }
}

/// 框架对 host.hello 的应答:模块运行所需的全部初始上下文。
public struct HelloResult: Codable, Sendable, Hashable {
    public var shellVersion: String
    /// 模块私有数据目录($A/modules/{id}),框架保证已存在
    public var dataDir: String
    /// 脱敏后的设置快照(含 moduleSettings;密钥为哨兵 `__masked__`)
    public var settings: JSONValue
    public var appearance: String
    /// 附加上下文(预留;壳不下发任何本机标识)
    public var extras: JSONValue

    public init(
        shellVersion: String, dataDir: String, settings: JSONValue,
        appearance: String, extras: JSONValue = .object([:])
    ) {
        self.shellVersion = shellVersion
        self.dataDir = dataDir
        self.settings = settings
        self.appearance = appearance
        self.extras = extras
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shellVersion = try c.decode(String.self, forKey: .shellVersion)
        dataDir = try c.decode(String.self, forKey: .dataDir)
        settings = try c.decodeIfPresent(JSONValue.self, forKey: .settings) ?? .object([:])
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
        extras = try c.decodeIfPresent(JSONValue.self, forKey: .extras) ?? .object([:])
    }
}

/// 脱敏哨兵:出壳的设置副本里密钥字段的占位值(与 0.4.x 相同)。
public let maskedSecret = "__masked__"
