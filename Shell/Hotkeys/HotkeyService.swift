import AppKit
import BaoheCore
import Carbon.HIToolbox
import Observation

/// 全局快捷键(Carbon RegisterEventHotKey):回调本来就在主线程,零跨线程派发。
/// 绑定来源 = settings.hotkeys("panel" / "{module}.{action}");空串 = 用户停用,不注册。
@MainActor
@Observable
final class HotkeyService {
    struct Failure: Hashable {
        var action: String
        var accelerator: String
        var reason: String
    }

    @ObservationIgnored private var refs: [UInt32: EventHotKeyRef] = [:]
    @ObservationIgnored private var actions: [UInt32: String] = [:]
    @ObservationIgnored private var nextID: UInt32 = 1
    @ObservationIgnored private var handlerRef: EventHandlerRef?
    private(set) var failures: [Failure] = []
    @ObservationIgnored var onTrigger: ((String) -> Void)?

    init() {
        installHandler()
    }

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hk = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &hk)
                guard status == noErr else { return status }
                let service = Unmanaged<HotkeyService>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { service.fire(hk.id) }
                return noErr
            }, 1, &spec, me, &handlerRef)
    }

    private func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        Log.hotkey.info("触发 \(action, privacy: .public)")
        onTrigger?(action)
    }

    /// 全量重注册。`isAvailable(action)` 为 false 的不注册(模块停用/未装:不抢占按键)。
    @discardableResult
    func register(_ bindings: [String: String], isAvailable: (String) -> Bool) -> [Failure] {
        unregisterAll()
        var fails: [Failure] = []
        var taken: [String: String] = [:]
        for (action, text) in bindings.sorted(by: { $0.key < $1.key }) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, isAvailable(action) else { continue }
            guard let accel = Accelerator(trimmed), let code = accel.keyCode else {
                fails.append(Failure(action: action, accelerator: text, reason: "无法识别的快捷键"))
                continue
            }
            if let other = taken[accel.description] {
                fails.append(Failure(action: action, accelerator: text, reason: "与「\(other)」冲突"))
                continue
            }
            let id = nextID
            nextID += 1
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                code, Self.carbonModifiers(accel.modifiers), EventHotKeyID(signature: OSType(0x4241_4F48), id: id),  // 'BAOH'
                GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs[id] = ref
                actions[id] = action
                taken[accel.description] = action
            } else {
                let reason = status == OSStatus(eventHotKeyExistsErr) ? "已被其他 App 占用" : "注册失败(\(status))"
                fails.append(Failure(action: action, accelerator: text, reason: reason))
                Log.hotkey.error("注册快捷键失败 \(action, privacy: .public)=\(text, privacy: .public): \(reason, privacy: .public)")
            }
        }
        failures = fails
        return fails
    }

    func unregisterAll() {
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs.removeAll()
        actions.removeAll()
    }

    static func carbonModifiers(_ m: Accelerator.Modifiers) -> UInt32 {
        var r: UInt32 = 0
        if m.contains(.cmd) { r |= UInt32(cmdKey) }
        if m.contains(.ctrl) { r |= UInt32(controlKey) }
        if m.contains(.alt) { r |= UInt32(optionKey) }
        if m.contains(.shift) { r |= UInt32(shiftKey) }
        return r
    }
}
