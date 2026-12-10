import PBoxKit
import SwiftUI

/// 模块展示元数据。按 id 查表**必须有占位兜底**(lessons #1:一张卡查不到元数据炸掉整个面板)。
/// M2 起优先用已装模块 manifest 的 name/symbol/tint,这里只是兜底与「尚无原生版」的休眠卡片。
struct ModuleMeta: Hashable {
    var id: String
    var name: String
    var symbol: String
    var tint: Color

    static func lookup(_ id: String) -> ModuleMeta {
        known[id] ?? ModuleMeta(id: id, name: id, symbol: "grid", tint: .secondary)
    }

    /// 与 0.4.x manifest 的 icon / tint 一致
    static let known: [String: ModuleMeta] = [
        "calendar": .init(id: "calendar", name: "万年历", symbol: "calendar", tint: PBoxTheme.color(hex: "#ff3b30")),
        "battery": .init(id: "battery", name: "电池", symbol: "battery", tint: PBoxTheme.color(hex: "#34c759")),
        "sysmon": .init(id: "sysmon", name: "系统监控", symbol: "activity", tint: PBoxTheme.color(hex: "#007aff")),
        "clipboard": .init(id: "clipboard", name: "剪贴板", symbol: "clipboard", tint: PBoxTheme.color(hex: "#ff9500")),
        "screenshot": .init(id: "screenshot", name: "截图", symbol: "camera", tint: PBoxTheme.color(hex: "#ff2d55")),
        "shelf": .init(id: "shelf", name: "暂存柜", symbol: "tray", tint: PBoxTheme.color(hex: "#5ac8fa")),
        "note": .init(id: "note", name: "悬浮笔记", symbol: "note", tint: PBoxTheme.color(hex: "#ffd60a")),
        "lanshare": .init(id: "lanshare", name: "文件共享", symbol: "share", tint: PBoxTheme.color(hex: "#00c1b6")),
        "pomodoro": .init(id: "pomodoro", name: "番茄钟", symbol: "timer", tint: PBoxTheme.color(hex: "#ff453a")),
        "vibeusage": .init(id: "vibeusage", name: "vibe coding 用量", symbol: "gauge", tint: PBoxTheme.color(hex: "#af52de")),
        "petpal": .init(id: "petpal", name: "桌面宠物", symbol: "paw", tint: PBoxTheme.color(hex: "#e8843c")),
    ]
}
