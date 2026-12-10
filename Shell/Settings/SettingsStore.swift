import BaoheCore
import Foundation
import Observation
import PBoxProto

/// 设置的唯一持有者(@MainActor)。读写 0.4.x 同一份 `$A/settings.json`(格式见 SettingsCodec),
/// 变更后 150ms 合并落盘(原子写),并通知订阅者(热键重注册、外观、模块广播…)。
@MainActor
@Observable
final class SettingsStore {
    private(set) var settings: Settings
    @ObservationIgnored let paths: AppPaths
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [(Settings, Settings) -> Void] = []
    @ObservationIgnored private(set) var loadReport = SettingsCodec.LoadReport()

    init(paths: AppPaths) {
        self.paths = paths
        let text = try? String(contentsOf: paths.settings, encoding: .utf8)
        let (s, report) = SettingsCodec.load(text: text)
        settings = s
        loadReport = report
        if !report.dropped.isEmpty {
            Log.settings.error("旧配置部分字段不兼容,已用默认值替代:\(report.dropped.joined(separator: ", "), privacy: .public)")
        }
        if report.unreadable {
            Log.settings.error("settings.json 不可解析,按全新安装处理(原文件已在迁移备份中)")
        }
    }

    /// (旧值, 新值)
    func observe(_ handler: @escaping (Settings, Settings) -> Void) {
        observers.append(handler)
    }

    func update(_ mutate: (inout Settings) -> Void) {
        let old = settings
        var next = settings
        mutate(&next)
        guard next != old else { return }
        settings = next
        scheduleSave()
        observers.forEach { $0(old, next) }
    }

    /// 首次启动迁移等「读后即需持久化」的场景:立即落盘。
    func persistNow() {
        saveTask?.cancel()
        write()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        do {
            try AtomicFile.write(try SettingsCodec.encode(settings), to: paths.settings)
        } catch {
            Log.settings.error("设置落盘失败:\(error.localizedDescription, privacy: .public)")
        }
    }
}
