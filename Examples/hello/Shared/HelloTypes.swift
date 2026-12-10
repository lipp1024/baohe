import Foundation

// 两边共用的数据类型:Shared/ 会同时编进 UI bundle 和逻辑进程。
// 它们就是 RPC 的「接口定义」——字段改了两边一起改。

/// `hello.get` / `hello.add` / `hello.reset` 的返回值
struct HelloState: Codable, Sendable, Hashable {
    var count: Int
    var greeting: String
}

/// `hello.add` 的参数
struct AddParams: Codable, Sendable, Hashable {
    var by: Int
}

/// 本模块的设置(存在 settings.json 的 moduleSettings.hello 里)。字段全部可选:老设置里没有也能解码。
struct HelloSettings: Codable, Sendable, Hashable {
    var greeting: String?
}

let defaultGreeting = "你好,宝盒"
