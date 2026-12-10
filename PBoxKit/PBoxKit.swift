import Foundation

/// PBoxKit:模块 UI bundle 与壳之间唯一的接口层(M2 填充 ModuleContext / PBoxModuleUI)。
/// ABI 稳定(BUILD_LIBRARY_FOR_DISTRIBUTION),新增 API 一律带默认实现。
public enum PBoxKitInfo {
    /// SDK 版本:模块 manifest `ui.kitMin` 与之比较。
    public static let version = "1.0"
}
