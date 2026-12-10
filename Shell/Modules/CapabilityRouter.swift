import AppKit
import BaoheCore
import PBoxProto

/// 设备/系统类 host 能力的路由(需要 TCC 授权的都放在壳进程里,授权归属宝盒)。
/// 随模块移植逐步补齐:M2 电池(BLE / HID++ / 防睡眠),M4 剪贴板与截图。
@MainActor
enum CapabilityRouter {
    static func route(_ method: String, _ params: JSONValue, manifest m: ModuleManifest, host: ModuleHost) async -> Result<JSONValue, RPCError>? {
        func denied(_ cap: String) -> Result<JSONValue, RPCError> {
            .failure(RPCError(RPC.capabilityDenied, "未声明 \(cap) 能力"))
        }
        switch method {
        case "host.ble.batteries":
            guard m.hasCapability(Capability.bleBattery) else { return denied(Capability.bleBattery) }
            return .success(await BLEBatteryService.shared.batteries())
        case "host.hid.logitechBatteries":
            guard m.hasCapability(Capability.hidLogitech) else { return denied(Capability.hidLogitech) }
            return .success(await HIDPPService.batteries())
        case "host.pasteboard.write":
            guard m.hasCapability(Capability.pasteboardWrite) else { return denied(Capability.pasteboardWrite) }
            PasteboardService.shared.write(
                kind: params["kind"]?.stringValue ?? "text", text: params["text"]?.stringValue, path: params["path"]?.stringValue,
                record: params["record"]?.boolValue ?? false)
            return .success(.null)
        case "host.pasteboard.pasteInto":
            guard m.hasCapability(Capability.pasteboardPasteInto) else { return denied(Capability.pasteboardPasteInto) }
            PasteboardService.shared.pasteInto(from: m.id)
            return .success(.null)
        default:
            return nil
        }
    }

    /// 给模块 UI 的能力对象(ctx.capability)。
    static func uiCapability(_ name: String, host: ModuleHost) -> AnyObject? {
        switch name {
        case Capability.capture: CaptureService.shared
        default: nil
        }
    }
}
