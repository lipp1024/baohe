import Foundation
import os

/// 统一日志(Console.app 按 subsystem 过滤;`log stream --predicate 'subsystem BEGINSWITH "app.baohe"'`)。
enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "app.baohe.desktop"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let ui = Logger(subsystem: subsystem, category: "ui")
    static let screen = Logger(subsystem: subsystem, category: "screen")
    static let hotkey = Logger(subsystem: subsystem, category: "hotkey")
    static let settings = Logger(subsystem: subsystem, category: "settings")
    static let watchdog = Logger(subsystem: subsystem, category: "watchdog")
}
