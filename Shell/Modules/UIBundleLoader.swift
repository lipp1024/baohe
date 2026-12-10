import AppKit
import BaoheCore
import PBoxKit
import PBoxProto

/// 装载模块 UI bundle。失败只影响这一个模块(卡片显示占位),绝不炸整个面板(lessons #1)。
@MainActor
enum UIBundleLoader {
    static func load(_ module: InstalledModule, context: ModuleContext) -> (any PBoxModuleUI)? {
        guard let url = module.uiBundle else { return nil }
        let kitMin = module.manifest.ui?.kitMin ?? "1.0"
        guard SemVer(kitMin) <= SemVer(PBoxKitInfo.version) else {
            Log.app.error("模块 \(module.id, privacy: .public) 需要 PBoxKit \(kitMin, privacy: .public),本壳为 \(PBoxKitInfo.version, privacy: .public)")
            return nil
        }
        guard let bundle = Bundle(url: url) else {
            Log.app.error("模块 \(module.id, privacy: .public) UI bundle 不存在:\(url.path, privacy: .public)")
            return nil
        }
        do {
            try bundle.loadAndReturnError()
        } catch {
            Log.app.error("模块 \(module.id, privacy: .public) UI bundle 装载失败:\(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let cls = bundle.principalClass as? any PBoxModuleUI.Type else {
            Log.app.error("模块 \(module.id, privacy: .public) 的 NSPrincipalClass 未实现 PBoxModuleUI")
            return nil
        }
        return cls.init(context: context)
    }
}

/// UI bundle 崩溃的安全网:装载前记「正在装载谁」,稳定运行 30s 后清除。
/// 下次启动发现记录还在(= 上次在装载后 30s 内异常退出),从崩溃报告里找出是哪个模块,
/// 停用它的界面(逻辑进程照常跑)。启动时按住 ⌥ = 本次不装载任何模块界面。
@MainActor
final class SafeModeGuard {
    struct LaunchState: Codable {
        var startedAt: Date
        var loading: [String: String]  // id → version
    }

    struct Disabled: Codable {
        /// id → 被停用界面时的版本(换了版本自动解除)
        var ui: [String: String] = [:]
    }

    private let paths: AppPaths
    private var disabled = Disabled()
    private(set) var optionHeld = false
    private(set) var newlyDisabled: [String] = []

    private var disabledURL: URL { paths.native.appendingPathComponent("safemode.json") }

    init(paths: AppPaths) {
        self.paths = paths
        optionHeld = NSEvent.modifierFlags.contains(.option)
        if let d = try? Data(contentsOf: disabledURL), let v = try? JSONDecoder().decode(Disabled.self, from: d) {
            disabled = v
        }
        inspectPreviousLaunch()
    }

    func isUIDisabled(_ m: InstalledModule) -> Bool {
        if optionHeld { return true }
        return disabled.ui[m.id] == m.manifest.version
    }

    func beginLoading(_ modules: [InstalledModule]) {
        let state = LaunchState(startedAt: Date(), loading: Dictionary(uniqueKeysWithValues: modules.map { ($0.id, $0.manifest.version) }))
        try? AtomicFile.write(try JSONEncoder.isoEncoder.encode(state), to: paths.launchState)
        Task { @MainActor [paths] in
            try? await Task.sleep(for: .seconds(30))
            try? FileManager.default.removeItem(at: paths.launchState)
        }
    }

    /// 用户在模块状态页手动恢复界面。
    func enableUI(_ id: String) {
        disabled.ui[id] = nil
        save()
    }

    private func inspectPreviousLaunch() {
        guard let d = try? Data(contentsOf: paths.launchState),
            let last = try? JSONDecoder.isoDecoder.decode(LaunchState.self, from: d)
        else { return }
        try? FileManager.default.removeItem(at: paths.launchState)
        // 上次启动 30s 内没正常清除记录:可能崩溃。只有崩溃报告能指认到具体模块才处置。
        guard let culprit = CrashAttribution.culprit(since: last.startedAt, candidates: Array(last.loading.keys)) else { return }
        disabled.ui[culprit] = last.loading[culprit]
        newlyDisabled.append(culprit)
        save()
        Log.app.error("上次启动因模块 \(culprit, privacy: .public) 的界面崩溃,已停用其界面")
    }

    private func save() {
        if let d = try? JSONEncoder.isoEncoder.encode(disabled) { try? AtomicFile.write(d, to: disabledURL) }
    }
}

/// 从 `~/Library/Logs/DiagnosticReports/*.ips` 找本进程的崩溃报告,只看**崩溃线程的栈帧**落在哪个
/// `PBoxMod_<id>` 镜像里(usedImages 列的是全部已加载镜像,不能整份文本搜——会误伤无辜模块)。
enum CrashAttribution {
    static func culprit(since: Date, candidates: [String]) -> String? {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return nil }
        let exe = Bundle.main.executableURL?.lastPathComponent ?? "pbox"
        let recent = files.filter {
            $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix(exe)
                && ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= since
        }
        for f in recent {
            if let id = faultingModule(f), candidates.contains(id) { return id }
        }
        return nil
    }

    /// .ips = 第一行头部 JSON + 正文 JSON;正文 threads[faultingThread].frames[].imageIndex → usedImages[].name
    static func faultingModule(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), let nl = text.firstIndex(of: "\n"),
            let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: nl)...].utf8)) as? [String: Any],
            let threads = body["threads"] as? [[String: Any]], let ft = body["faultingThread"] as? Int, ft < threads.count,
            let frames = threads[ft]["frames"] as? [[String: Any]], let images = body["usedImages"] as? [[String: Any]]
        else { return nil }
        for frame in frames.prefix(24) {
            guard let idx = frame["imageIndex"] as? Int, idx < images.count, let name = images[idx]["name"] as? String,
                name.hasPrefix("PBoxMod_")
            else { continue }
            return String(name.dropFirst("PBoxMod_".count))
        }
        return nil
    }
}

extension JSONEncoder {
    static var isoEncoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var isoDecoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
