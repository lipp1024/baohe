import Foundation
import IOKit.pwr_mgt

/// 防睡眠(电池卡片「不睡眠模式」)。0.4.x 起一个 `caffeinate -dims` 子进程,这里直接持有
/// IOPM 断言:阻止显示器与系统空闲睡眠。设置来源 moduleSettings.battery.preventSleep。
@MainActor
final class PowerAssertion {
    private var ids: [IOPMAssertionID] = []

    var isActive: Bool { !ids.isEmpty }

    func set(_ on: Bool) {
        if on == isActive { return }
        if on {
            for type in [kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertPreventUserIdleSystemSleep] {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "宝盒:不睡眠模式" as CFString, &id) == kIOReturnSuccess {
                    ids.append(id)
                }
            }
        } else {
            for id in ids { IOPMAssertionRelease(id) }
            ids.removeAll()
        }
    }
}
