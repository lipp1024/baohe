import Foundation

/// 宝盒的磁盘布局。`root` = `~/Library/Application Support/<bundleID>`(0.4.x 的 app_config_dir 与
/// app_data_dir 是同一目录)。Debug 版 bundle id 为 `app.baohe.desktop.dev`,数据与正式版隔离。
public struct AppPaths: Sendable, Hashable {
    public let root: URL
    public let logs: URL

    public init(root: URL, logs: URL) {
        self.root = root
        self.logs = logs
    }

    public static func forBundleID(_ id: String) -> AppPaths {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return AppPaths(
            root: support.appendingPathComponent(id, isDirectory: true),
            logs: library.appendingPathComponent("Logs/\(id)", isDirectory: true))
    }

    // MARK: 0.4.x 共享文件(格式不变,回滚安全)
    public var settings: URL { root.appendingPathComponent("settings.json") }
    /// 模块私有数据目录(各模块数据格式与 0.4.x 相同)
    public func moduleData(_ id: String) -> URL { root.appendingPathComponent("modules/\(id)", isDirectory: true) }
    /// 0.4.x 的 Web 模块 registry —— 原生版**一个字节都不动**(只读扫描已装集合)
    public var legacyRegistry: URL { root.appendingPathComponent("registry", isDirectory: true) }
    public var legacyWindowPositions: URL { root.appendingPathComponent("module_win_pos.json") }
    public var legacyShelfPosition: URL { root.appendingPathComponent("shelf_pos.json") }

    // MARK: 原生版独有状态
    public var native: URL { root.appendingPathComponent("native", isDirectory: true) }
    public var nativeRegistry: URL { native.appendingPathComponent("registry", isDirectory: true) }
    public var placements: URL { native.appendingPathComponent("placements.json") }
    public var migrationState: URL { native.appendingPathComponent("migration.json") }
    public var launchState: URL { native.appendingPathComponent("launch_state.json") }
    public var backups: URL { root.appendingPathComponent("backup", isDirectory: true) }

    public func moduleLog(_ id: String) -> URL { logs.appendingPathComponent("modules/\(id).log") }
}
