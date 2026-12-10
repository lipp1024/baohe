import Foundation
import Observation
import ServiceManagement

/// 开机自启:SMAppService(取代 0.4.x tauri-plugin-autostart 的 LaunchAgent plist)。
@MainActor
@Observable
final class LoginItemService {
    private(set) var lastError: String?

    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    func apply(_ on: Bool) {
        do {
            if on {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
        } catch {
            lastError = "开机自启设置失败:\(error.localizedDescription)"
            Log.app.error("SMAppService 失败:\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 迁移:删除 0.4.x 留下的、指向本 App 的 LaunchAgent plist(按 ProgramArguments 识别,不按文件名猜),
    /// 再按设置值注册 SMAppService。返回删掉的文件。
    @discardableResult
    func migrateLegacyLaunchAgent(enabled: Bool) -> [URL] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        var removed: [URL] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasSuffix(".plist") {
            let url = dir.appendingPathComponent(name)
            guard let dict = NSDictionary(contentsOf: url) as? [String: Any],
                let args = dict["ProgramArguments"] as? [String], let exe = args.first
            else { continue }
            if exe.contains("/宝盒.app/") || exe.hasSuffix("/MacOS/pbox") {
                do {
                    try FileManager.default.removeItem(at: url)
                    removed.append(url)
                } catch {
                    Log.app.error("删除旧自启 plist 失败 \(name, privacy: .public)")
                }
            }
        }
        apply(enabled)
        return removed
    }
}
