import AppKit
import BaoheCore
import SwiftUI

/// 快捷键录制按钮。产出与 0.4.x 录制器相同格式的串(`Cmd+Ctrl+Alt+Shift+<物理键>`);
/// 必须含 Cmd/Ctrl/Alt;Esc 取消;点别处退出录制、原值保留。
struct HotkeyRecorderView: View {
    @Binding var value: String
    var onChange: (String) -> Void = { _ in }
    @State private var recording = false
    @State private var monitor: Any?
    @State private var hint = ""

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(label)
                .font(.system(size: 12, weight: recording ? .regular : .medium, design: .rounded))
                .foregroundStyle(recording ? Color.accentColor : (value.isEmpty ? Color.secondary : Color.primary))
                .frame(minWidth: 110)
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(recording ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onDisappear { stop() }
    }

    private var label: String {
        if recording { return hint.isEmpty ? "按下快捷键…" : hint }
        if value.isEmpty { return "已停用" }
        return Accelerator(value)?.displayString ?? value
    }

    private func start() {
        recording = true
        hint = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
            // 本地监听在主线程回调;只把 Sendable 的键码/修饰键带进主 actor
            let isMouse = event.type == .leftMouseDown
            let code = isMouse ? 0 : event.keyCode
            let flags = event.modifierFlags
            let consumed = MainActor.assumeIsolated { handle(isMouse: isMouse, keyCode: code, flags: flags) }
            return consumed ? nil : event
        }
    }

    private func stop() {
        recording = false
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    /// 返回 true = 吞掉该事件。
    private func handle(isMouse: Bool, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard recording else { return false }
        if isMouse {
            stop()
            return false
        }
        if keyCode == 0x35 {  // Esc
            stop()
            return true
        }
        guard let accel = Self.accelerator(keyCode: keyCode, flags: flags) else { return true }
        guard accel.modifiers.contains(.cmd) || accel.modifiers.contains(.ctrl) || accel.modifiers.contains(.alt) else {
            hint = "需包含 ⌘ / ⌃ / ⌥"
            return true
        }
        value = accel.description
        onChange(accel.description)
        stop()
        return true
    }

    static let keyNames: [UInt16: String] = Dictionary(
        Accelerator.keyCodes.map { (UInt16($0.value), $0.key) }, uniquingKeysWith: { a, _ in a })

    static func accelerator(keyCode: UInt16, flags f: NSEvent.ModifierFlags) -> Accelerator? {
        guard let key = keyNames[keyCode] else { return nil }
        var mods: Accelerator.Modifiers = []
        if f.contains(.command) { mods.insert(.cmd) }
        if f.contains(.control) { mods.insert(.ctrl) }
        if f.contains(.option) { mods.insert(.alt) }
        if f.contains(.shift) { mods.insert(.shift) }
        return Accelerator(modifiers: mods, key: key)
    }
}
