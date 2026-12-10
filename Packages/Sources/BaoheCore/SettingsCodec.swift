import Foundation
import PBoxProto

/// settings.json 的读写与一次性迁移,逐行对照 0.4.x `apps/shell/src-tauri/src/settings.rs`。
///
/// 解析规则复刻 serde 的严格类型 + `tolerant_parse` 的逐字段抢救:
/// - 已序列化字段缺失或类型不对 → `Settings()` 默认值;
/// - 旧字段(skip_serializing)缺失或类型不对 → serde 默认值(`LegacyFields.serdeDefaults`);
/// - cards 整体坏 → 逐元素抢救,坏条目剔除;
/// - 整份不是 JSON 对象 → 视同全新安装(`LegacyFields.freshInstall`)。
public enum SettingsCodec {
    public struct LoadReport: Sendable, Hashable {
        /// 被默认值替代的键(含「cards 中 N 个坏条目」)
        public var dropped: [String] = []
        /// 文件存在但整份不可解析
        public var unreadable = false

        public init() {}
    }

    // MARK: - 读

    /// 读取并完成全部一次性迁移(= Rust `settings::load`)。`text == nil` 表示文件不存在。
    public static func load(text: String?, newID: () -> String = { UUID().uuidString.lowercased() }) -> (Settings, LoadReport) {
        var report = LoadReport()
        var settings: Settings
        var legacy: LegacyFields
        var legacyDisplay: [String: String] = [:]

        if let text, let data = text.data(using: .utf8),
            let root = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(let obj) = root
        {
            (settings, legacy, legacyDisplay) = parse(object: obj, report: &report)
        } else {
            if text != nil { report.unreadable = true }
            settings = Settings()
            legacy = .freshInstall
        }

        // 旧「三选一形态」迁移:widget → 小图标开、卡片关;hotkey → 卡片关
        for i in settings.cards.indices {
            switch legacyDisplay[settings.cards[i].id] {
            case "widget":
                settings.cards[i].widget = true
                settings.cards[i].visible = false
            case "hotkey":
                settings.cards[i].visible = false
            default: break
            }
        }

        // 旧单 key AI 配置 → Provider 列表
        if !legacy.aiKey.isEmpty && settings.aiProviders.isEmpty {
            let base = legacy.aiBaseUrl.isEmpty ? "https://api.anthropic.com" : legacy.aiBaseUrl
            let flavor = base.contains("anthropic") ? "anthropic" : ""
            let id = newID()
            settings.aiProviders.append(
                AIProvider(
                    id: id, name: flavor == "anthropic" ? "Anthropic" : "自定义", baseUrl: base,
                    apiKey: legacy.aiKey, flavor: flavor, models: [],
                    defaultModel: legacy.aiModel.isEmpty ? "claude-haiku-4-5-20251001" : legacy.aiModel))
            settings.aiDefaultProvider = id
        }

        migrateModuleSettings(&settings, legacy)

        // 快捷键旧键 → 命名空间键(搬用户已绑值,不覆盖新键)
        let hotkeyMigration = [
            ("screenshot", "screenshot.take"), ("clipboard", "clipboard.toggleHistory"),
            ("shelf", "shelf.toggle"), ("note", "note.toggle"),
        ]
        for (old, new) in hotkeyMigration {
            if let v = settings.hotkeys.removeValue(forKey: old), settings.hotkeys[new] == nil {
                settings.hotkeys[new] = v
            }
        }
        if settings.hotkeys["panel"] == nil {
            settings.hotkeys["panel"] = Settings.defaultPanelHotkey
        }
        return (settings, report)
    }

    static func parse(object obj: [String: JSONValue], report: inout LoadReport)
        -> (Settings, LegacyFields, [String: String])
    {
        var s = Settings()
        var legacy = LegacyFields.serdeDefaults
        var displays: [String: String] = [:]

        func take<T>(_ key: String, _ extract: (JSONValue) -> T?, _ apply: (T) -> Void) {
            guard let v = obj[key] else { return }
            if let t = extract(v) { apply(t) } else { report.dropped.append(key) }
        }

        // cards:整体严格,失败则逐元素抢救
        if let raw = obj["cards"] {
            if let items = raw.arrayValue {
                var good: [(CardPref, String)] = []
                for item in items {
                    if let c = cardPref(item) { good.append(c) }
                }
                if good.count == items.count {
                    s.cards = good.map(\.0)
                } else if !good.isEmpty {
                    s.cards = good.map(\.0)
                    report.dropped.append("cards 中 \(items.count - good.count) 个坏条目")
                } else {
                    report.dropped.append("cards")
                }
                for (c, d) in good where !d.isEmpty { displays[c.id] = d }
            } else {
                report.dropped.append("cards")
            }
        }

        take("appearance", { $0.stringValue }) { s.appearance = $0 }
        take("trayMode", { $0.stringValue }) { s.trayMode = $0 }
        take("launchAtLogin", { $0.boolValue }) { s.launchAtLogin = $0 }
        take("hotkeys", stringMap) { s.hotkeys = $0 }
        take("aiProviders", aiProviders) { s.aiProviders = $0 }
        take("aiDefaultProvider", { $0.stringValue }) { s.aiDefaultProvider = $0 }
        take("updateLastCheckAt", int64) { s.updateLastCheckAt = $0 }
        take("moduleUpdateLastCheckAt", int64) { s.moduleUpdateLastCheckAt = $0 }
        take("tutorialDone", { $0.boolValue }) { s.tutorialDone = $0 }
        take("developerMode", { $0.boolValue }) { s.developerMode = $0 }
        take("lastAppVersion", { $0.stringValue }) { s.lastAppVersion = $0 }
        take("moduleSettings", { $0.objectValue }) { s.moduleSettings = $0 }

        take("clipboardRetentionDays", uint32) { legacy.clipboardRetentionDays = $0 }
        take("clipboardOcr", { $0.boolValue }) { legacy.clipboardOcr = $0 }
        take("clipboardPaused", { $0.boolValue }) { legacy.clipboardPaused = $0 }
        take("fortuneEnabled", { $0.boolValue }) { legacy.fortuneEnabled = $0 }
        take("aiKey", { $0.stringValue }) { legacy.aiKey = $0 }
        take("aiBaseUrl", { $0.stringValue }) { legacy.aiBaseUrl = $0 }
        take("aiModel", { $0.stringValue }) { legacy.aiModel = $0 }
        take("lanPort", uint16) { legacy.lanPort = $0 }
        take("lanPortRandom", { $0.boolValue }) { legacy.lanPortRandom = $0 }
        take("lanDir", { $0.stringValue }) { legacy.lanDir = $0 }
        take("screenshotBorder", { $0.boolValue }) { legacy.screenshotBorder = $0 }
        take("screenshotBorderWidth", uint32) { legacy.screenshotBorderWidth = $0 }
        take("screenshotTools", boolMap) { legacy.screenshotTools = $0 }
        take("screenshotFloat", { $0.boolValue }) { legacy.screenshotFloat = $0 }
        take("screenshotAutoCopy", { $0.boolValue }) { legacy.screenshotAutoCopy = $0 }
        take("screenshotSaveDir", { $0.stringValue }) { legacy.screenshotSaveDir = $0 }
        take("ocrMode", { $0.stringValue }) { legacy.ocrMode = $0 }
        take("ocrYoudaoKey", { $0.stringValue }) { legacy.ocrYoudaoKey = $0 }
        take("ocrYoudaoSecret", { $0.stringValue }) { legacy.ocrYoudaoSecret = $0 }
        take("shelfAutoOpen", { $0.boolValue }) { legacy.shelfAutoOpen = $0 }
        take("shelfClearMode", { $0.stringValue }) { legacy.shelfClearMode = $0 }
        take("preventSleep", { $0.boolValue }) { legacy.preventSleep = $0 }
        take("noteAlwaysOnTop", { $0.boolValue }) { legacy.noteAlwaysOnTop = $0 }
        take("noteSaveDir", { $0.stringValue }) { legacy.noteSaveDir = $0 }
        take("batteryRefreshSec", uint32) { legacy.batteryRefreshSec = $0 }
        take("batteryOfflineMin", uint32) { legacy.batteryOfflineMin = $0 }
        take("sysmonRefreshSec", uint32) { legacy.sysmonRefreshSec = $0 }

        for (k, v) in obj where !serializedKeys.contains(k) && !LegacyFields.keys.contains(k) {
            s.extras[k] = v
        }
        return (s, legacy, displays)
    }

    /// 0.4.x 会写出的顶层键。
    static let serializedKeys: Set<String> = [
        "cards", "appearance", "trayMode", "launchAtLogin", "hotkeys", "aiProviders", "aiDefaultProvider",
        "updateLastCheckAt", "moduleUpdateLastCheckAt", "tutorialDone", "developerMode", "lastAppVersion",
        "moduleSettings",
    ]

    /// 旧顶层字段 → moduleSettings[mod][key]。只补缺,不覆盖已有值(幂等)。
    static func migrateModuleSettings(_ s: inout Settings, _ l: LegacyFields) {
        func put(_ module: String, _ key: String, _ value: JSONValue) {
            var obj: [String: JSONValue]
            switch s.moduleSettings[module] {
            case .object(let o)?: obj = o
            case nil: obj = [:]
            default: return  // 已有非对象值:Rust 的 as_object_mut 失败即不动
            }
            if obj[key] == nil { obj[key] = value }
            s.moduleSettings[module] = .object(obj)
        }
        put("battery", "preventSleep", .bool(l.preventSleep))
        put("battery", "refreshSec", .int(Int64(l.batteryRefreshSec)))
        put("battery", "offlineMin", .int(Int64(l.batteryOfflineMin)))
        put("sysmon", "refreshSec", .int(Int64(l.sysmonRefreshSec)))
        put("calendar", "fortuneEnabled", .bool(l.fortuneEnabled))
        put("lanshare", "port", .int(Int64(l.lanPort)))
        put("lanshare", "portRandom", .bool(l.lanPortRandom))
        put("lanshare", "dir", .string(l.lanDir))
        put("shelf", "autoOpen", .bool(l.shelfAutoOpen))
        put("shelf", "clearMode", .string(l.shelfClearMode))
        put("clipboard", "paused", .bool(l.clipboardPaused))
        put("clipboard", "ocr", .bool(l.clipboardOcr))
        put("clipboard", "retentionDays", .int(Int64(l.clipboardRetentionDays)))
        put("note", "alwaysOnTop", .bool(l.noteAlwaysOnTop))
        put("note", "saveDir", .string(l.noteSaveDir))
        put("screenshot", "float", .bool(l.screenshotFloat))
        put("screenshot", "autoCopy", .bool(l.screenshotAutoCopy))
        put("screenshot", "saveDir", .string(l.screenshotSaveDir))
        put("screenshot", "border", .bool(l.screenshotBorder))
        put("screenshot", "borderWidth", .int(Int64(l.screenshotBorderWidth)))
        put("screenshot", "tools", .object(l.screenshotTools.mapValues { .bool($0) }))
        put("screenshot", "ocrMode", .string(l.ocrMode))
        put("screenshot", "youdaoKey", .string(l.ocrYoudaoKey))
        put("screenshot", "youdaoSecret", .string(l.ocrYoudaoSecret))
    }

    // MARK: - 写

    /// 序列化为 0.4.x 可读的 JSON 对象(只含它认识的字段 + 原样 extras)。
    public static func jsonObject(_ s: Settings) -> [String: JSONValue] {
        var o = s.extras
        o["cards"] = .array(
            s.cards.map {
                .object([
                    "id": .string($0.id), "visible": .bool($0.visible), "collapsed": .bool($0.collapsed),
                    "disabled": .bool($0.disabled), "widget": .bool($0.widget),
                ])
            })
        o["appearance"] = .string(s.appearance)
        o["trayMode"] = .string(s.trayMode)
        o["launchAtLogin"] = .bool(s.launchAtLogin)
        o["hotkeys"] = .object(s.hotkeys.mapValues { .string($0) })
        o["aiProviders"] = .array(
            s.aiProviders.map {
                .object([
                    "id": .string($0.id), "name": .string($0.name), "baseUrl": .string($0.baseUrl),
                    "apiKey": .string($0.apiKey), "flavor": .string($0.flavor),
                    "models": .array($0.models.map { .string($0) }), "defaultModel": .string($0.defaultModel),
                ])
            })
        o["aiDefaultProvider"] = .string(s.aiDefaultProvider)
        o["updateLastCheckAt"] = .int(s.updateLastCheckAt)
        o["moduleUpdateLastCheckAt"] = .int(s.moduleUpdateLastCheckAt)
        o["tutorialDone"] = .bool(s.tutorialDone)
        o["developerMode"] = .bool(s.developerMode)
        o["lastAppVersion"] = .string(s.lastAppVersion)
        o["moduleSettings"] = .object(s.moduleSettings)
        return o
    }

    public static func encode(_ s: Settings) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(JSONValue.object(jsonObject(s)))
    }

    /// 出壳前脱敏:aiProviders.apiKey + 各模块声明的 secretKeys(非空)换哨兵,形状保留。
    /// `secretKeys`:(moduleId, key) 列表,来自已装模块 manifest。
    public static func masked(_ s: Settings, secretKeys: [(module: String, key: String)]) -> JSONValue {
        var o = jsonObject(s)
        o["aiProviders"] = .array(
            s.aiProviders.map { p in
                .object([
                    "id": .string(p.id), "name": .string(p.name), "baseUrl": .string(p.baseUrl),
                    "apiKey": .string(p.apiKey.isEmpty ? "" : maskedSecret), "flavor": .string(p.flavor),
                    "models": .array(p.models.map { .string($0) }), "defaultModel": .string(p.defaultModel),
                ])
            })
        var ms = s.moduleSettings
        for (module, key) in secretKeys {
            guard case .object(var obj)? = ms[module], let v = obj[key]?.stringValue, !v.isEmpty else { continue }
            obj[key] = .string(maskedSecret)
            ms[module] = .object(obj)
        }
        o["moduleSettings"] = .object(ms)
        return .object(o)
    }

    /// 脱敏副本回存时的反向防线:哨兵值按现值恢复(AI key 按 provider id;模块密钥按键)。
    /// 0.4.x 的 save_settings 只恢复了 AI key,模块 secretKeys 会被冲成哨兵——这里两者都恢复。
    public static func restoringSecrets(_ incoming: Settings, current: Settings, secretKeys: [(module: String, key: String)]) -> Settings {
        var s = incoming
        for i in s.aiProviders.indices where s.aiProviders[i].apiKey == maskedSecret {
            s.aiProviders[i].apiKey = current.aiProviders.first { $0.id == s.aiProviders[i].id }?.apiKey ?? ""
        }
        for (module, key) in secretKeys {
            guard case .object(var obj)? = s.moduleSettings[module], obj[key]?.stringValue == maskedSecret else {
                continue
            }
            if let old = current.moduleSettings[module]?[key] {
                obj[key] = old
            } else {
                obj.removeValue(forKey: key)
            }
            s.moduleSettings[module] = .object(obj)
        }
        return s
    }

    // MARK: - 严格类型提取(复刻 serde_json 的类型规则)

    static func cardPref(_ v: JSONValue) -> (CardPref, String)? {
        guard case .object(let o) = v, let id = o["id"]?.stringValue else { return nil }
        var c = CardPref(id: id)
        for (key, path) in [("visible", \CardPref.visible), ("collapsed", \.collapsed), ("disabled", \.disabled), ("widget", \.widget)] {
            guard let raw = o[key] else { continue }
            guard let b = raw.boolValue else { return nil }
            c[keyPath: path] = b
        }
        var display = ""
        if let raw = o["display"] {
            guard let d = raw.stringValue else { return nil }
            display = d
        }
        return (c, display)
    }

    static func aiProviders(_ v: JSONValue) -> [AIProvider]? {
        guard let items = v.arrayValue else { return nil }
        var out: [AIProvider] = []
        for item in items {
            guard case .object(let o) = item else { return nil }
            var p = AIProvider()
            for (key, path) in [
                ("id", \AIProvider.id), ("name", \.name), ("baseUrl", \.baseUrl), ("apiKey", \.apiKey),
                ("flavor", \.flavor), ("defaultModel", \.defaultModel),
            ] {
                guard let raw = o[key] else { continue }
                guard let s = raw.stringValue else { return nil }
                p[keyPath: path] = s
            }
            if let raw = o["models"] {
                guard let arr = raw.arrayValue else { return nil }
                var ms: [String] = []
                for m in arr {
                    guard let s = m.stringValue else { return nil }
                    ms.append(s)
                }
                p.models = ms
            }
            out.append(p)
        }
        return out
    }

    static func stringMap(_ v: JSONValue) -> [String: String]? {
        guard let o = v.objectValue else { return nil }
        var out: [String: String] = [:]
        for (k, x) in o {
            guard let s = x.stringValue else { return nil }
            out[k] = s
        }
        return out
    }

    static func boolMap(_ v: JSONValue) -> [String: Bool]? {
        guard let o = v.objectValue else { return nil }
        var out: [String: Bool] = [:]
        for (k, x) in o {
            guard let b = x.boolValue else { return nil }
            out[k] = b
        }
        return out
    }

    static func int64(_ v: JSONValue) -> Int64? {
        if case .int(let i) = v { return i }
        return nil
    }

    static func uint32(_ v: JSONValue) -> UInt32? {
        if case .int(let i) = v, i >= 0, i <= Int64(UInt32.max) { return UInt32(i) }
        return nil
    }

    static func uint16(_ v: JSONValue) -> UInt16? {
        if case .int(let i) = v, i >= 0, i <= Int64(UInt16.max) { return UInt16(i) }
        return nil
    }
}
