import Foundation

/// 快捷键加速键串,格式与 0.4.x 设置页录制器一致:`Cmd+Ctrl+Alt+Shift+<键>`,
/// 键取自物理键位(KeyboardEvent.code 的友好名:`A`、`2`、`Space`、`F5`、`ArrowUp`、`\` …)。
/// 解析宽容(大小写、`Command`/`Option`/`Control`/`CmdOrCtrl` 等别名),输出规范串。
public struct Accelerator: Hashable, Sendable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let cmd = Modifiers(rawValue: 1)
        public static let ctrl = Modifiers(rawValue: 2)
        public static let alt = Modifiers(rawValue: 4)
        public static let shift = Modifiers(rawValue: 8)
    }

    public var modifiers: Modifiers
    /// 规范键名(见 `Accelerator.keyCodes`)
    public var key: String

    public init(modifiers: Modifiers, key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    /// 解析;空串或无法识别返回 nil(空串在设置里 = 用户停用)。
    public init?(_ text: String) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard !parts.isEmpty, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var mods: Modifiers = []
        var key: String?
        for (i, raw) in parts.enumerated() {
            // 末尾空段 = 键本身是 "+"(如 "Cmd++"),录制器不会产生,按无法识别处理
            guard !raw.isEmpty else { return nil }
            switch raw.lowercased() {
            case "cmd", "command", "super", "meta", "cmdorctrl", "commandorcontrol", "cmdorcontrol": mods.insert(.cmd)
            case "ctrl", "control": mods.insert(.ctrl)
            case "alt", "option", "opt": mods.insert(.alt)
            case "shift": mods.insert(.shift)
            default:
                guard i == parts.count - 1, let k = Self.canonicalKey(raw) else { return nil }
                key = k
            }
        }
        guard let key else { return nil }
        self.modifiers = mods
        self.key = key
    }

    /// 规范串(录制器的修饰键顺序:Cmd, Ctrl, Alt, Shift)。
    public var description: String {
        var parts: [String] = []
        if modifiers.contains(.cmd) { parts.append("Cmd") }
        if modifiers.contains(.ctrl) { parts.append("Ctrl") }
        if modifiers.contains(.alt) { parts.append("Alt") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    /// 菜单式显示:⌃⌥⇧⌘ + 键(macOS 惯用顺序)。
    public var displayString: String {
        var s = ""
        if modifiers.contains(.ctrl) { s += "⌃" }
        if modifiers.contains(.alt) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.cmd) { s += "⌘" }
        return s + (Self.keyGlyphs[key] ?? key)
    }

    /// Secure input(如密码框)会拦截产生字符的快捷键;只有带 Cmd/Ctrl 才算安全主修饰键。
    public var hasSecureModifier: Bool { modifiers.contains(.cmd) || modifiers.contains(.ctrl) }

    /// Carbon 虚拟键码(物理键位,与录制器的 e.code 对应)。
    public var keyCode: UInt32? { Self.keyCodes[key] }

    // MARK: - 键表

    static func canonicalKey(_ raw: String) -> String? {
        if raw.count == 1 {
            let up = raw.uppercased()
            if keyCodes[up] != nil { return up }
            return keyCodes[raw] != nil ? raw : nil
        }
        let lower = raw.lowercased()
        if let alias = aliases[lower] { return alias }
        // 大小写不敏感地匹配规范名(F5、ArrowUp、Numpad1 …)
        return keyCodes.keys.first { $0.lowercased() == lower }
    }

    static let aliases: [String: String] = [
        "return": "Enter", "esc": "Escape", "backspace": "Backspace", "delete": "Delete",
        "up": "ArrowUp", "down": "ArrowDown", "left": "ArrowLeft", "right": "ArrowRight",
        "pgup": "PageUp", "pgdown": "PageDown", "plus": "=", "minus": "-",
        "backquote": "`", "backslash": "\\", "bracketleft": "[", "bracketright": "]",
        "comma": ",", "period": ".", "slash": "/", "semicolon": ";", "quote": "'", "equal": "=",
    ]

    /// 规范键名 → kVK_* 键码。
    public static let keyCodes: [String: UInt32] = {
        var m: [String: UInt32] = [
            "A": 0x00, "S": 0x01, "D": 0x02, "F": 0x03, "H": 0x04, "G": 0x05, "Z": 0x06, "X": 0x07,
            "C": 0x08, "V": 0x09, "B": 0x0B, "Q": 0x0C, "W": 0x0D, "E": 0x0E, "R": 0x0F, "Y": 0x10,
            "T": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
            "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "O": 0x1F, "U": 0x20,
            "[": 0x21, "I": 0x22, "P": 0x23, "Enter": 0x24, "L": 0x25, "J": 0x26, "'": 0x27, "K": 0x28,
            ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "N": 0x2D, "M": 0x2E, ".": 0x2F, "Tab": 0x30,
            "Space": 0x31, "`": 0x32, "Backspace": 0x33, "Escape": 0x35,
            "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76, "F5": 0x60, "F6": 0x61, "F7": 0x62,
            "F8": 0x64, "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F, "F13": 0x69, "F14": 0x6B,
            "F15": 0x71, "F16": 0x6A, "F17": 0x40, "F18": 0x4F, "F19": 0x50, "F20": 0x5A,
            "Home": 0x73, "End": 0x77, "PageUp": 0x74, "PageDown": 0x79, "Delete": 0x75,
            "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E,
            "NumpadDecimal": 0x41, "NumpadMultiply": 0x43, "NumpadAdd": 0x45, "NumpadDivide": 0x4B,
            "NumpadEnter": 0x4C, "NumpadSubtract": 0x4E, "NumpadEqual": 0x51,
        ]
        let pad: [UInt32] = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]
        for (i, code) in pad.enumerated() { m["Numpad\(i)"] = code }
        return m
    }()

    static let keyGlyphs: [String: String] = [
        "Space": "Space", "Enter": "↩", "Tab": "⇥", "Backspace": "⌫", "Delete": "⌦", "Escape": "⎋",
        "ArrowLeft": "←", "ArrowRight": "→", "ArrowUp": "↑", "ArrowDown": "↓",
        "PageUp": "⇞", "PageDown": "⇟", "Home": "↖", "End": "↘",
    ]
}
