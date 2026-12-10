import Foundation
import PBoxProto

/// AI Provider(OpenAI/Anthropic 兼容端点;models 为拉取的模型列表缓存)。
public struct AIProvider: Hashable, Sendable {
    public var id = ""
    public var name = ""
    public var baseUrl = ""
    public var apiKey = ""
    /// "anthropic" | "openai" | ""(自动)
    public var flavor = ""
    public var models: [String] = []
    public var defaultModel = ""

    public init(
        id: String = "", name: String = "", baseUrl: String = "", apiKey: String = "",
        flavor: String = "", models: [String] = [], defaultModel: String = ""
    ) {
        self.id = id
        self.name = name
        self.baseUrl = baseUrl
        self.apiKey = apiKey
        self.flavor = flavor
        self.models = models
        self.defaultModel = defaultModel
    }
}

/// 面板卡片偏好。数组顺序即卡片顺序。
public struct CardPref: Hashable, Sendable {
    public var id: String
    public var visible = false
    public var collapsed = false
    public var disabled = false
    /// 右上角小图标(与卡片、快捷键正交,可同时开启)
    public var widget = false

    public init(id: String, visible: Bool = false, collapsed: Bool = false, disabled: Bool = false, widget: Bool = false) {
        self.id = id
        self.visible = visible
        self.collapsed = collapsed
        self.disabled = disabled
        self.widget = widget
    }
}

/// 全局设置,磁盘格式 = 0.4.x 的 `$A/settings.json`(camelCase)。
///
/// 回滚安全:只写 0.4.x 认识的字段与类型;不认识的顶层键收进 `extras` 原样写回。
/// 新版独有的状态一律不放这里,放 `$A/native/`。
public struct Settings: Hashable, Sendable {
    public var cards: [CardPref] = []
    /// "system" | "light" | "dark"
    public var appearance = "system"
    /// 托盘图标模式:"calendar" | "baohe" | 模块 traySource 声明的 mode
    public var trayMode = "calendar"
    public var launchAtLogin = false
    /// "panel" 与 "{module}.{action}" → 加速键串(如 "Cmd+Shift+Space");空串 = 用户主动停用,必须保留
    public var hotkeys: [String: String] = ["panel": Settings.defaultPanelHotkey]
    public var aiProviders: [AIProvider] = []
    /// 默认 provider id;悬空时读取处回退首项,不落盘「修复」
    public var aiDefaultProvider = ""
    public var updateLastCheckAt: Int64 = 0
    public var moduleUpdateLastCheckAt: Int64 = 0
    public var tutorialDone = false
    public var developerMode = false
    public var lastAppVersion = ""
    /// 模块自有设置:moduleId → 任意对象。仓库外/未知模块的整片原样透传。
    public var moduleSettings: [String: JSONValue] = [:]
    /// 本版本不认识的顶层键,原样回写(给更新的老壳/未来字段留路)。
    public var extras: [String: JSONValue] = [:]

    public static let defaultPanelHotkey = "Cmd+Shift+Space"

    public init() {}

    // MARK: 模块设置访问

    public func moduleValue(_ module: String, _ key: String) -> JSONValue? {
        moduleSettings[module]?[key]
    }

    public func moduleBool(_ module: String, _ key: String, default def: Bool) -> Bool {
        moduleValue(module, key)?.boolValue ?? def
    }

    public func moduleString(_ module: String, _ key: String, default def: String) -> String {
        moduleValue(module, key)?.stringValue ?? def
    }

    /// 浅合并写入某模块的设置片。
    public mutating func patchModule(_ module: String, _ patch: [String: JSONValue]) {
        var obj = moduleSettings[module]?.objectValue ?? [:]
        for (k, v) in patch { obj[k] = v }
        moduleSettings[module] = .object(obj)
    }

    public func isModuleDisabled(_ id: String) -> Bool {
        cards.contains { $0.id == id && $0.disabled }
    }

    /// 当前生效的默认 AI provider(悬空回退首项)。
    public var effectiveAIProvider: AIProvider? {
        aiProviders.first { $0.id == aiDefaultProvider } ?? aiProviders.first
    }
}

/// 0.4.x 时代的顶层旧字段(serde skip_serializing:只读一次、迁移进 moduleSettings 后不再写出)。
/// 默认值分两套,必须与 Rust 一致:
/// - `serdeDefaults`:文件存在但缺该键 / 该键坏了 → serde `#[serde(default = ...)]` 的值;
/// - `freshInstall`:根本没有 settings.json / 整份不是 JSON → `Settings::default()` 的值。
/// 两者在 clipboardRetentionDays(0 vs 1)与 screenshotFloat(true vs false)上不同。
struct LegacyFields: Hashable, Sendable {
    var clipboardRetentionDays: UInt32
    var clipboardOcr = false
    var clipboardPaused = false
    var fortuneEnabled = false
    var aiKey = ""
    var aiBaseUrl = ""
    var aiModel = ""
    var lanPort: UInt16 = 8787
    var lanPortRandom = false
    var lanDir = ""
    var screenshotBorder = true
    var screenshotBorderWidth: UInt32 = 2
    var screenshotTools: [String: Bool] = [:]
    var screenshotFloat: Bool
    var screenshotAutoCopy = true
    var screenshotSaveDir = "none"
    var ocrMode = "offline"
    var ocrYoudaoKey = ""
    var ocrYoudaoSecret = ""
    var shelfAutoOpen = false
    var shelfClearMode = "ask"
    var preventSleep = false
    var noteAlwaysOnTop = true
    var noteSaveDir = ""
    var batteryRefreshSec: UInt32 = 60
    var batteryOfflineMin: UInt32 = 30
    var sysmonRefreshSec: UInt32 = 2

    static let serdeDefaults = LegacyFields(clipboardRetentionDays: 0, screenshotFloat: true)
    static let freshInstall = LegacyFields(clipboardRetentionDays: 1, screenshotFloat: false)

    /// 全部旧键名(这些键被消费,不进 extras、不再写出)。
    static let keys: Set<String> = [
        "clipboardRetentionDays", "clipboardOcr", "clipboardPaused", "fortuneEnabled",
        "aiKey", "aiBaseUrl", "aiModel", "lanPort", "lanPortRandom", "lanDir",
        "screenshotBorder", "screenshotBorderWidth", "screenshotTools", "screenshotFloat",
        "screenshotAutoCopy", "screenshotSaveDir", "ocrMode", "ocrYoudaoKey", "ocrYoudaoSecret",
        "shelfAutoOpen", "shelfClearMode", "preventSleep", "noteAlwaysOnTop", "noteSaveDir",
        "batteryRefreshSec", "batteryOfflineMin", "sysmonRefreshSec", "serverBaseUrl",
    ]
}
