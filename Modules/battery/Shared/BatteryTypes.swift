import Foundation

/// 逻辑进程与 UI 共用(JSON 字段名与 0.4.x 相同)。
struct InternalBattery: Codable, Sendable, Equatable {
    var percent: Int
    /// charging | discharging | full | empty | unknown
    var state: String
    var health: Int?
    var timeRemainingMin: Int?
}

struct Peripheral: Codable, Sendable, Hashable {
    var name: String
    var percent: Int
    /// keyboard | mouse | trackpad | headphones | device
    var kind: String
    var online: Bool
}

struct BatterySnapshot: Codable, Sendable, Equatable {
    var `internal`: InternalBattery?
    var peripherals: [Peripheral] = []
}
