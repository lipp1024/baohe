import Foundation

/// 原生版模块清单(module.json,schema 2)。解码宽容:缺省字段一律给默认值,
/// 多余字段忽略——新壳读老清单、老壳读新清单都不会因一个字段整份失败。
///
/// 与 v1 必须保持一致的:`id`、快捷键 action 名(键 = "{id}.{action}")、moduleSettings 的键、数据格式。
public struct ModuleManifest: Codable, Sendable, Hashable {
    public var schema: Int
    public var id: String
    public var name: String
    public var hint: String
    /// SF Symbol 名(原生版图标)
    public var symbol: String
    /// 内联 SVG(网站/老壳用),原生壳不渲染
    public var iconSvg: String?
    /// "#rrggbb"
    public var tint: String
    public var version: String
    public var minShell: String
    public var process: ProcessSpec?
    public var ui: UISpec?
    public var capabilities: [String]
    public var panel: PanelSpec?
    public var windows: [WindowSpec]
    public var settings: SettingsSpec?
    public var hotkeys: [HotkeySpec]
    public var traySource: [TrayMode]
    public var services: ServicesSpec
    public var dev: Bool
    public var defaultDisplay: String
    public var permissions: [String]
    public var category: String
    public var description: String

    public struct ProcessSpec: Codable, Sendable, Hashable {
        /// 相对包根的可执行文件路径(通用二进制),如 "bin/pbox-mod-battery"
        public var exec: String
        public var keepAlive: Bool
        /// 逻辑进程协议版本(UI bundle 与进程 rpc 相同才允许单独热更进程)
        public var rpc: Int

        public init(exec: String, keepAlive: Bool = true, rpc: Int = 1) {
            self.exec = exec
            self.keepAlive = keepAlive
            self.rpc = rpc
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            exec = try c.decode(String.self, forKey: .exec)
            keepAlive = try c.decodeIfPresent(Bool.self, forKey: .keepAlive) ?? true
            rpc = try c.decodeIfPresent(Int.self, forKey: .rpc) ?? 1
        }
    }

    public struct UISpec: Codable, Sendable, Hashable {
        /// 相对包根的 UI bundle 路径,如 "UI/PBoxMod_battery.bundle"
        public var bundle: String
        /// 需要的最低 PBoxKit 版本
        public var kitMin: String
        public var rpc: Int

        public init(bundle: String, kitMin: String = "1.0", rpc: Int = 1) {
            self.bundle = bundle
            self.kitMin = kitMin
            self.rpc = rpc
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            bundle = try c.decode(String.self, forKey: .bundle)
            kitMin = try c.decodeIfPresent(String.self, forKey: .kitMin) ?? "1.0"
            rpc = try c.decodeIfPresent(Int.self, forKey: .rpc) ?? 1
        }
    }

    public struct PanelSpec: Codable, Sendable, Hashable {
        public var card: CardSpec?
        /// 有值 = 提供顶栏小图标
        public var widget: WidgetSpec?

        public init(card: CardSpec? = nil, widget: WidgetSpec? = nil) {
            self.card = card
            self.widget = widget
        }
    }

    public struct WidgetSpec: Codable, Sendable, Hashable {
        public init() {}
    }

    public struct CardSpec: Codable, Sendable, Hashable {
        public var defaultVisible: Bool
        public var actions: [CardAction]

        public init(defaultVisible: Bool = true, actions: [CardAction] = []) {
            self.defaultVisible = defaultVisible
            self.actions = actions
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            defaultVisible = try c.decodeIfPresent(Bool.self, forKey: .defaultVisible) ?? true
            actions = Array((try c.decodeIfPresent([CardAction].self, forKey: .actions) ?? []).prefix(3))
        }
    }

    /// 卡片头部按钮(≤3),壳统一渲染。
    public struct CardAction: Codable, Sendable, Hashable {
        public var id: String
        public var symbol: String
        public var onSymbol: String?
        public var label: String
        public var onLabel: String?
        /// "event"(默认,发 cardAction 给模块 UI)| "toggle:{设置键}" | "win:{窗口名}"
        public var handler: String
        /// 该模块设置键为真时才显示
        public var showWhen: String?

        public init(id: String, symbol: String, label: String, handler: String = "event", onSymbol: String? = nil, onLabel: String? = nil, showWhen: String? = nil) {
            self.id = id
            self.symbol = symbol
            self.label = label
            self.handler = handler
            self.onSymbol = onSymbol
            self.onLabel = onLabel
            self.showWhen = showWhen
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "circle"
            onSymbol = try c.decodeIfPresent(String.self, forKey: .onSymbol)
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
            onLabel = try c.decodeIfPresent(String.self, forKey: .onLabel)
            handler = try c.decodeIfPresent(String.self, forKey: .handler) ?? "event"
            showWhen = try c.decodeIfPresent(String.self, forKey: .showWhen)
        }
    }

    public struct WindowSpec: Codable, Sendable, Hashable {
        public var name: String
        public var title: String?
        public var width: Double
        public var height: Double
        public var style: WindowStyle

        public init(name: String, title: String? = nil, width: Double, height: Double, style: WindowStyle = WindowStyle()) {
            self.name = name
            self.title = title
            self.width = width
            self.height = height
            self.style = style
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            title = try c.decodeIfPresent(String.self, forKey: .title)
            width = try c.decodeIfPresent(Double.self, forKey: .width) ?? 360
            height = try c.decodeIfPresent(Double.self, forKey: .height) ?? 280
            style = try c.decodeIfPresent(WindowStyle.self, forKey: .style) ?? WindowStyle()
        }
    }

    public struct WindowStyle: Codable, Sendable, Hashable {
        /// "panel":无边框浮窗(毛玻璃);"window":带标题栏的普通窗口
        public var kind: String
        /// 毛玻璃材质(panel):hudWindow | popover | menu | sidebar
        public var material: String
        /// "floating" | "normal" | "statusBar"
        public var level: String
        /// 显示时是否成为 key(接键盘);false = 不抢焦点(如番茄浮窗、桌宠)
        public var activates: Bool
        /// 记忆:"frame"(位置+尺寸)| "position" | "none"
        public var remember: String
        /// "all":所有 Space / 全屏 App 上都在;"active":只在当前 Space
        public var spaces: String
        public var resizable: Bool
        public var shadow: Bool
        /// 透明无底(桌宠这类自绘形状的窗口)
        public var clear: Bool
        /// 失去焦点即隐藏(剪贴板历史这类「呼出—选择—消失」的窗口)
        public var transient: Bool

        public init(
            kind: String = "panel", material: String = "hudWindow", level: String = "floating", activates: Bool = true,
            remember: String = "position", spaces: String = "all", resizable: Bool = false, shadow: Bool = true, clear: Bool = false,
            transient: Bool = false
        ) {
            self.kind = kind
            self.material = material
            self.level = level
            self.activates = activates
            self.remember = remember
            self.spaces = spaces
            self.resizable = resizable
            self.shadow = shadow
            self.clear = clear
            self.transient = transient
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let def = WindowStyle()
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? def.kind
            material = try c.decodeIfPresent(String.self, forKey: .material) ?? def.material
            level = try c.decodeIfPresent(String.self, forKey: .level) ?? def.level
            activates = try c.decodeIfPresent(Bool.self, forKey: .activates) ?? def.activates
            remember = try c.decodeIfPresent(String.self, forKey: .remember) ?? def.remember
            spaces = try c.decodeIfPresent(String.self, forKey: .spaces) ?? def.spaces
            resizable = try c.decodeIfPresent(Bool.self, forKey: .resizable) ?? def.resizable
            shadow = try c.decodeIfPresent(Bool.self, forKey: .shadow) ?? def.shadow
            clear = try c.decodeIfPresent(Bool.self, forKey: .clear) ?? def.clear
            transient = try c.decodeIfPresent(Bool.self, forKey: .transient) ?? def.transient
        }
    }

    public struct SettingsSpec: Codable, Sendable, Hashable {
        /// 提供设置页(壳侧栏「模块」组自动出现)
        public var page: Bool
        /// moduleSettings 里这些键出壳前脱敏,属主经 getOwn 取真值
        public var secretKeys: [String]

        public init(page: Bool = true, secretKeys: [String] = []) {
            self.page = page
            self.secretKeys = secretKeys
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            page = try c.decodeIfPresent(Bool.self, forKey: .page) ?? true
            secretKeys = try c.decodeIfPresent([String].self, forKey: .secretKeys) ?? []
        }
    }

    public struct HotkeySpec: Codable, Sendable, Hashable {
        public var action: String
        /// 默认加速键;空 = 默认不绑定
        public var `default`: String
        public var label: String
        /// "win:{窗口名}" | "ui:{动作}"(交给 UI bundle handle)| "module:{方法}"(通知逻辑进程)| "capture:{模式}"
        public var handler: String
        public var primary: Bool

        public init(action: String, default def: String, label: String, handler: String, primary: Bool = false) {
            self.action = action
            self.default = def
            self.label = label
            self.handler = handler
            self.primary = primary
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            action = try c.decode(String.self, forKey: .action)
            self.default = try c.decodeIfPresent(String.self, forKey: .default) ?? ""
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? action
            handler = try c.decodeIfPresent(String.self, forKey: .handler) ?? "ui:\(action)"
            primary = try c.decodeIfPresent(Bool.self, forKey: .primary) ?? false
        }
    }

    public struct TrayMode: Codable, Sendable, Hashable {
        public var mode: String
        public var label: String

        public init(mode: String, label: String) {
            self.mode = mode
            self.label = label
        }
    }

    public struct ServiceMethod: Codable, Sendable, Hashable {
        public var method: String
        public var label: String

        public init(method: String, label: String = "") {
            self.method = method
            self.label = label
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            method = try c.decode(String.self, forKey: .method)
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        }
    }

    public struct ServicesSpec: Codable, Sendable, Hashable {
        public var provides: [ServiceMethod]
        public var uses: [String]

        public init(provides: [ServiceMethod] = [], uses: [String] = []) {
            self.provides = provides
            self.uses = uses
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            provides = try c.decodeIfPresent([ServiceMethod].self, forKey: .provides) ?? []
            uses = try c.decodeIfPresent([String].self, forKey: .uses) ?? []
        }
    }

    enum CodingKeys: String, CodingKey {
        case schema, id, name, hint, symbol, iconSvg, tint, version, minShell, process, ui, capabilities, panel, windows
        case settings, hotkeys, traySource, services, dev, defaultDisplay, permissions, category
        case description
    }

    /// traySource 两种写法:{mode,label} 或 {modes:[{mode,label}...]}
    private struct TraySourceRaw: Decodable {
        var mode: String?
        var label: String?
        var modes: [TrayMode]?
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        hint = try c.decodeIfPresent(String.self, forKey: .hint) ?? ""
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "square.grid.2x2"
        iconSvg = try c.decodeIfPresent(String.self, forKey: .iconSvg)
        tint = try c.decodeIfPresent(String.self, forKey: .tint) ?? "#8e8e93"
        version = try c.decode(String.self, forKey: .version)
        minShell = try c.decodeIfPresent(String.self, forKey: .minShell) ?? "1.0.0"
        process = try c.decodeIfPresent(ProcessSpec.self, forKey: .process)
        ui = try c.decodeIfPresent(UISpec.self, forKey: .ui)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        panel = try c.decodeIfPresent(PanelSpec.self, forKey: .panel)
        windows = try c.decodeIfPresent([WindowSpec].self, forKey: .windows) ?? []
        settings = try c.decodeIfPresent(SettingsSpec.self, forKey: .settings)
        hotkeys = try c.decodeIfPresent([HotkeySpec].self, forKey: .hotkeys) ?? []
        if let raw = try c.decodeIfPresent(TraySourceRaw.self, forKey: .traySource) {
            if let modes = raw.modes {
                traySource = modes
            } else if let m = raw.mode {
                traySource = [TrayMode(mode: m, label: raw.label ?? m)]
            } else {
                traySource = []
            }
        } else {
            traySource = []
        }
        services = try c.decodeIfPresent(ServicesSpec.self, forKey: .services) ?? ServicesSpec()
        dev = try c.decodeIfPresent(Bool.self, forKey: .dev) ?? false
        defaultDisplay = try c.decodeIfPresent(String.self, forKey: .defaultDisplay) ?? "card"
        permissions = try c.decodeIfPresent([String].self, forKey: .permissions) ?? []
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(hint, forKey: .hint)
        try c.encode(symbol, forKey: .symbol)
        try c.encodeIfPresent(iconSvg, forKey: .iconSvg)
        try c.encode(tint, forKey: .tint)
        try c.encode(version, forKey: .version)
        try c.encode(minShell, forKey: .minShell)
        try c.encodeIfPresent(process, forKey: .process)
        try c.encodeIfPresent(ui, forKey: .ui)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encodeIfPresent(panel, forKey: .panel)
        try c.encode(windows, forKey: .windows)
        try c.encodeIfPresent(settings, forKey: .settings)
        try c.encode(hotkeys, forKey: .hotkeys)
        try c.encode(["modes": traySource], forKey: .traySource)
        try c.encode(services, forKey: .services)
        try c.encode(dev, forKey: .dev)
        try c.encode(defaultDisplay, forKey: .defaultDisplay)
        try c.encode(permissions, forKey: .permissions)
        try c.encode(category, forKey: .category)
        try c.encode(description, forKey: .description)
    }

    // MARK: - 查询

    public func hasCapability(_ cap: String) -> Bool { capabilities.contains(cap) }
    public func window(named name: String) -> WindowSpec? { windows.first { $0.name == name } }
    public func provides(_ method: String) -> Bool { services.provides.contains { $0.method == method } }
    public func uses(_ method: String) -> Bool { services.uses.contains(method) }
    public func ownsTrayMode(_ mode: String) -> Bool { traySource.contains { $0.mode == mode } }
}

/// 壳侧 host.* 能力名(manifest.capabilities 白名单)。
public enum Capability {
    public static let notification = "notification"
    public static let trayPush = "tray.push"
    public static let bleBattery = "ble.battery"
    public static let hidLogitech = "hid.logitech"
    public static let pasteboardWrite = "pasteboard.write"
    public static let pasteboardPasteInto = "pasteboard.pasteInto"
    public static let pasteboardWatch = "pasteboard.watch"
    public static let aiConfig = "ai.config"
    public static let capture = "capture"
    public static let floatImage = "floatImage"
    public static let powerAssertion = "power.assertion"
}

/// 语义化版本比较(`1.2.10 > 1.2.9`;非数字段按 0)。
public struct SemVer: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var parts: [Int]

    public init(_ s: String) {
        let core = s.split(separator: "-", maxSplits: 1).first.map(String.init) ?? s
        parts = core.split(separator: ".").map { Int($0) ?? 0 }
        while parts.count < 3 { parts.append(0) }
    }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0
            let y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }
}
