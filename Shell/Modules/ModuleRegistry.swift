import BaoheCore
import Foundation
import PBoxProto

/// 一个已装(或 dev 发现)的模块。
struct InstalledModule: Hashable {
    enum Source: Hashable {
        /// 随 App 内置:清单在 Contents/Resources/Modules/{id}/,进程在 Contents/Helpers,界面在 Contents/PlugIns
        case builtin
        /// 正式安装:$A/native/registry/{id}/{version}/(GitHub 目录下载 / 本地 .pboxmod)
        case installed(version: String)
        /// Debug 壳从仓库 Modules/{id} + 构建产物发现
        case dev
    }

    var manifest: ModuleManifest
    var source: Source
    var root: URL
    var executable: URL?
    var uiBundle: URL?
    /// 官方签名包(false = 开发者模式载入的 dev 包,UI 上常驻「未验证」标记)
    var verified: Bool

    var id: String { manifest.id }
}

/// 模块注册表:**只以磁盘为准**(lessons #2:对账只在壳侧、只认磁盘 registry)。
///
/// 正式布局:`$A/native/registry/{id}/{version}/`(解开的 .pboxmod)+ `{id}/current` 指针
/// + `{id}/pending`(UI 有变化的更新,下次启动切换)+ `.removed-{id}` 墓碑。
@MainActor
final class ModuleRegistry {
    let paths: AppPaths
    private(set) var modules: [String: InstalledModule] = [:]

    init(paths: AppPaths) {
        self.paths = paths
    }

    var ids: [String] { modules.keys.sorted() }

    func module(_ id: String) -> InstalledModule? { modules[id] }

    /// 启动时调用:先把 pending 切成 current(上次运行期间下载的 UI 更新),再扫描。
    func load() {
        applyPendingUpdates()
        refresh()
    }

    /// 优先级:内置 < 已装(仅当版本更高:从目录装过新版)< Debug dev 产物
    func refresh() {
        var found: [String: InstalledModule] = [:]
        for m in Self.scanBuiltin() { found[m.id] = m }
        for m in scanInstalled() {
            if let b = found[m.id], case .builtin = b.source, !(SemVer(m.manifest.version) > SemVer(b.manifest.version)) { continue }
            found[m.id] = m
        }
        #if DEBUG
            for m in DevModuleDiscovery.discover() { found[m.id] = m }  // dev 产物覆盖安装版
        #endif
        modules = found
    }

    /// 内置模块(随 App 签名封存,视为已验证)
    static func scanBuiltin(app: URL = Bundle.main.bundleURL) -> [InstalledModule] {
        let fm = FileManager.default
        let dir = app.appendingPathComponent("Contents/Resources/Modules", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [InstalledModule] = []
        for id in names.sorted() where ModuleID.isValid(id) {
            let root = dir.appendingPathComponent(id, isDirectory: true)
            guard let data = try? Data(contentsOf: root.appendingPathComponent("module.json")),
                let manifest = try? JSONDecoder().decode(ModuleManifest.self, from: data), manifest.id == id
            else { continue }
            let exe = app.appendingPathComponent("Contents/Helpers/pbox-mod-\(id)")
            let ui = app.appendingPathComponent("Contents/PlugIns/PBoxMod_\(id).bundle")
            guard manifest.process == nil || fm.isExecutableFile(atPath: exe.path),
                  manifest.ui == nil || fm.fileExists(atPath: ui.path) else {
                Log.app.error("内置模块 \(id, privacy: .public) 缺少进程或界面,跳过")
                continue
            }
            out.append(InstalledModule(
                manifest: manifest, source: .builtin, root: root,
                executable: manifest.process == nil ? nil : exe, uiBundle: manifest.ui == nil ? nil : ui, verified: true))
        }
        return out
    }

    /// 内置版本(目录里同 id 的模块据此判断「可更新」)
    func builtinVersion(_ id: String) -> String? {
        Self.scanBuiltin().first { $0.id == id }?.manifest.version
    }

    // MARK: - 扫描

    private func scanInstalled() -> [InstalledModule] {
        let fm = FileManager.default
        let reg = paths.nativeRegistry
        guard let names = try? fm.contentsOfDirectory(atPath: reg.path) else { return [] }
        var out: [InstalledModule] = []
        for id in names where ModuleID.isValid(id) {
            guard let v = try? String(contentsOf: reg.appendingPathComponent("\(id)/current"), encoding: .utf8) else { continue }
            let version = v.trimmingCharacters(in: .whitespacesAndNewlines)
            let root = reg.appendingPathComponent("\(id)/\(version)", isDirectory: true)
            guard let m = Self.load(root: root, source: .installed(version: version)), m.id == id else {
                Log.app.error("已装模块 \(id, privacy: .public)@\(version, privacy: .public) 清单无效,跳过")
                continue
            }
            out.append(m)
        }
        return out
    }

    static func load(root: URL, source: InstalledModule.Source) -> InstalledModule? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("module.json")),
            let manifest = try? JSONDecoder().decode(ModuleManifest.self, from: data), ModuleID.isValid(manifest.id)
        else { return nil }
        let exe = manifest.process.map { root.appendingPathComponent($0.exec) }
        let ui = manifest.ui.map { root.appendingPathComponent($0.bundle) }
        return InstalledModule(
            manifest: manifest, source: source, root: root, executable: exe, uiBundle: ui, verified: !manifest.dev)
    }

    private func applyPendingUpdates() {
        let fm = FileManager.default
        let reg = paths.nativeRegistry
        guard let names = try? fm.contentsOfDirectory(atPath: reg.path) else { return }
        for id in names where ModuleID.isValid(id) {
            let pending = reg.appendingPathComponent("\(id)/pending")
            guard let v = try? String(contentsOf: pending, encoding: .utf8) else { continue }
            let version = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard fm.fileExists(atPath: reg.appendingPathComponent("\(id)/\(version)/module.json").path) else {
                try? fm.removeItem(at: pending)
                continue
            }
            try? AtomicFile.write(Data(version.utf8), to: reg.appendingPathComponent("\(id)/current"))
            try? fm.removeItem(at: pending)
            Log.app.info("模块 \(id, privacy: .public) 切换到待生效版本 \(version, privacy: .public)")
        }
    }

    // MARK: - 墓碑

    func isTombstoned(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: paths.nativeRegistry.appendingPathComponent(".removed-\(id)").path)
    }
}

#if DEBUG
    /// Debug 壳的 dev 发现:仓库 `Modules/*/module.json`、`Examples/*/module.json` + 与 App 同目录的构建产物
    /// (`PBoxMod_<id>.bundle`、`pbox-mod-<id>`)。与 0.4.x 不同,**无需先打包上架再安装**——
    /// 仓库里有、编出来了,就当已装(Debug 数据目录与正式版隔离,不会污染用户数据)。
    enum DevModuleDiscovery {
        static var repoModulesDir: URL {
            if let env = ProcessInfo.processInfo.environment["PBOX_DEV_MODULES"] { return URL(fileURLWithPath: env) }
            // 本文件:Shell/Modules/ModuleRegistry.swift → Modules
            return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Modules", isDirectory: true)
        }

        /// 示例模块(Examples/<id>):只在 Debug 里被发现,不内置进正式 App
        static var exampleModulesDir: URL {
            repoModulesDir.deletingLastPathComponent().appendingPathComponent("Examples", isDirectory: true)
        }

        static var productsDir: URL { Bundle.main.bundleURL.deletingLastPathComponent() }

        static func discover() -> [InstalledModule] {
            // PBOX_NO_DEV_MODULES=1:关闭 dev 发现,用来测真实的市场安装链路
            if ProcessInfo.processInfo.environment["PBOX_NO_DEV_MODULES"] == "1" { return [] }
            let fm = FileManager.default
            var candidates: [(id: String, root: URL)] = []
            for dir in [repoModulesDir, exampleModulesDir] {
                for id in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
                where ModuleID.isValid(id) && !candidates.contains(where: { $0.id == id }) {
                    candidates.append((id, dir.appendingPathComponent(id, isDirectory: true)))
                }
            }
            var out: [InstalledModule] = []
            for (id, root) in candidates {
                guard let data = try? Data(contentsOf: root.appendingPathComponent("module.json")),
                    let manifest = try? JSONDecoder().decode(ModuleManifest.self, from: data), manifest.id == id
                else { continue }
                let exe = productsDir.appendingPathComponent("pbox-mod-\(id)")
                let ui = productsDir.appendingPathComponent("PBoxMod_\(id).bundle")
                let hasExe = manifest.process == nil || fm.isExecutableFile(atPath: exe.path)
                let hasUI = manifest.ui == nil || fm.fileExists(atPath: ui.path)
                guard hasExe, hasUI else {
                    Log.app.info("dev 模块 \(id, privacy: .public) 未编译,跳过")
                    continue
                }
                out.append(
                    InstalledModule(
                        manifest: manifest, source: .dev, root: root,
                        executable: manifest.process == nil ? nil : exe, uiBundle: manifest.ui == nil ? nil : ui, verified: true))
            }
            return out
        }
    }
#endif
