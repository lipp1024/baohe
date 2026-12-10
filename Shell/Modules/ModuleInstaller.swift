import AppKit
import BaoheCore
import Observation
import PBoxProto
import Security

/// 模块安装 / 更新 / 卸载。重活(解压、哈希、codesign 校验)全在后台,主线程只做登记。
///
/// 更新语义(用户已拍板):UI 指纹没变 → 立即切换并热重启逻辑进程;UI 变了且界面已装载 →
/// 写 `pending`,下次启动生效(进程内 Swift 代码无法安全卸载)。上一个版本目录保留,供崩溃回滚。
@MainActor
@Observable
final class ModuleInstaller {
    enum Outcome: Equatable {
        case installed
        case updatedNow
        /// 界面有变化,下次启动宝盒生效
        case pendingRestart
        case alreadyInstalled
    }

    struct InstallError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// 进行中的安装:id → 阶段文案
    private(set) var busy: [String: String] = [:]

    @ObservationIgnored let paths: AppPaths
    @ObservationIgnored let registry: ModuleRegistry
    @ObservationIgnored let host: ModuleHost
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let catalog: ModuleCatalog
    /// 安装/卸载完成后:卡片对账、补快捷键、权益补缺、托盘…(AppEnvironment 注入)
    @ObservationIgnored var onChanged: () -> Void = {}

    /// 正式模块包的代码签名要求:与宝盒本身同一个开发团队(Developer ID / Apple Development)。
    /// 团队号取自运行中的 App 自己的签名,不写死;ad-hoc 签名的宝盒没有团队 → 只能装开发者模式包。
    nonisolated static var codeRequirement: String? {
        guard let team = UpdateService.currentTeamID(), !team.isEmpty else { return nil }
        return #"anchor apple generic and certificate leaf[subject.OU] = ""# + team + #"""#
    }

    init(paths: AppPaths, registry: ModuleRegistry, host: ModuleHost, settings: SettingsStore, catalog: ModuleCatalog) {
        self.paths = paths
        self.registry = registry
        self.host = host
        self.settings = settings
        self.catalog = catalog
    }

    private var allowDev: Bool {
        #if DEBUG
            return true
        #else
            return settings.settings.developerMode
        #endif
    }

    // MARK: - 从模块目录(GitHub)安装 / 更新

    @discardableResult
    func installFromCatalog(_ item: CatalogItem) async throws -> Outcome {
        let id = item.id
        guard ModuleID.isValid(id) else { throw InstallError(message: "非法模块 id") }
        busy[id] = "下载中…"
        defer { busy[id] = nil }
        let file = try await catalog.download(item)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await install(file: file, expectedID: id)
    }

    // MARK: - 安装本地 .pboxmod

    @discardableResult
    func install(file: URL, expectedID: String? = nil) async throws -> Outcome {
        let tmpRoot = paths.native.appendingPathComponent("tmp", isDirectory: true)
        let work = tmpRoot.appendingPathComponent("inst-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        if let expectedID { busy[expectedID] = "校验中…" }
        let allowDev = allowDev
        // 后台:解压 + 签名/哈希 + codesign
        let verified: PBoxPackage.Verified = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try Self.unzip(file, to: work)
            let v: PBoxPackage.Verified
            do {
                v = try PBoxPackage.verify(work, allowDev: allowDev)
            } catch let e as PBoxPackage.VerifyError {
                throw InstallError(message: e.description)
            }
            if v.signed { try Self.checkCodeSignatures(work, manifest: v.manifest) }
            Self.stripQuarantine(work)
            return v
        }.value
        let m = verified.manifest
        if let expectedID, m.id != expectedID { throw InstallError(message: "包内模块是 \(m.id),不是 \(expectedID)") }
        let shellVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        guard SemVer(m.minShell) <= SemVer(shellVersion) else {
            throw InstallError(message: "需要宝盒 \(m.minShell) 以上(当前 \(shellVersion)),请先更新宝盒")
        }
        busy[m.id] = "安装中…"
        defer { busy[m.id] = nil }

        let fm = FileManager.default
        let modDir = paths.nativeRegistry.appendingPathComponent(m.id, isDirectory: true)
        let dest = modDir.appendingPathComponent(m.version, isDirectory: true)
        var meta = InstallMeta.load(modDir)
        let old = registry.module(m.id)
        if case .installed(let v)? = old?.source, v == m.version, meta.fingerprints[v] == verified.uiFingerprint {
            return .alreadyInstalled
        }
        try fm.createDirectory(at: modDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: work, to: dest)
        meta.fingerprints[m.version] = verified.uiFingerprint
        meta.save(modDir)

        // UI 已装载且界面有变化 → 下次启动生效;否则立即切换
        let oldFingerprint: String? = {
            if case .installed(let v)? = old?.source { return meta.fingerprints[v] }
            return nil
        }()
        let uiChanged = oldFingerprint != nil && oldFingerprint != verified.uiFingerprint
        let outcome: Outcome
        if host.uiLoaded.contains(m.id) && (uiChanged || oldFingerprint == nil && old != nil) {
            try AtomicFile.write(Data(m.version.utf8), to: modDir.appendingPathComponent("pending"))
            outcome = .pendingRestart
        } else {
            try AtomicFile.write(Data(m.version.utf8), to: modDir.appendingPathComponent("current"))
            try? fm.removeItem(at: modDir.appendingPathComponent("pending"))
            outcome = old == nil ? .installed : .updatedNow
        }
        try? fm.removeItem(at: paths.nativeRegistry.appendingPathComponent(".removed-\(m.id)"))
        pruneOldVersions(modDir, keep: [m.version, currentVersion(of: old)].compactMap { $0 })

        registry.refresh()
        if outcome != .pendingRestart {
            await host.stopProcess(m.id)
            host.activate(m.id)
        }
        onChanged()
        Log.app.info("模块 \(m.id, privacy: .public)@\(m.version, privacy: .public) 安装完成:\(String(describing: outcome), privacy: .public)")
        return outcome
    }

    // MARK: - 卸载

    func uninstall(_ id: String, purgeData: Bool) async {
        guard ModuleID.isValid(id) else { return }  // 0.4.x 未校验 id,`..` 可删掉整个数据目录
        busy[id] = "卸载中…"
        defer { busy[id] = nil }
        host.windows.closeAll(module: id)
        await host.stopProcess(id)
        host.deactivate(id)
        let fm = FileManager.default
        try? fm.removeItem(at: paths.nativeRegistry.appendingPathComponent(id, isDirectory: true))
        try? fm.createDirectory(at: paths.nativeRegistry, withIntermediateDirectories: true)
        try? AtomicFile.write(Data("user-removed".utf8), to: paths.nativeRegistry.appendingPathComponent(".removed-\(id)"))
        if purgeData { try? fm.removeItem(at: paths.moduleData(id)) }
        registry.refresh()
        onChanged()
    }

    // MARK: - 内部

    private func currentVersion(of m: InstalledModule?) -> String? {
        if case .installed(let v)? = m?.source { return v }
        return nil
    }

    /// 只保留当前/待生效 + 上一个版本(崩溃回滚用),其余删掉。
    private func pruneOldVersions(_ modDir: URL, keep: [String]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: modDir.path) else { return }
        let versions = names.filter { !$0.hasPrefix(".") && !["current", "pending", "meta.json"].contains($0) }
            .sorted { SemVer($0) > SemVer($1) }
        var kept = Set(keep)
        if let previous = versions.first(where: { !kept.contains($0) }) { kept.insert(previous) }
        for v in versions where !kept.contains(v) { try? fm.removeItem(at: modDir.appendingPathComponent(v)) }
    }

    nonisolated static func unzip(_ zip: URL, to dir: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw InstallError(message: "安装包损坏,无法解压") }
    }

    /// 官方包:UI bundle 与逻辑进程都必须是本 Team 的有效代码签名(防替换成他人二进制)。
    nonisolated static func checkCodeSignatures(_ root: URL, manifest m: ModuleManifest) throws {
        guard let codeRequirement else {
            throw InstallError(message: "当前宝盒没有开发者签名,不能校验正式模块包;请开启开发者模式安装 dev 包")
        }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(codeRequirement as CFString, [], &req) == errSecSuccess, let req else {
            throw InstallError(message: "内部错误:签名要求无效")
        }
        var targets: [String] = []
        if let ui = m.ui?.bundle { targets.append(ui) }
        if let exe = m.process?.exec { targets.append(exe) }
        for rel in targets {
            var code: SecStaticCode?
            let url = root.appendingPathComponent(rel) as CFURL
            guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code else {
                throw InstallError(message: "无法读取代码签名:\(rel)")
            }
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            let status = SecStaticCodeCheckValidity(code, flags, req)
            guard status == errSecSuccess else { throw InstallError(message: "代码签名无效(\(status)):\(rel)") }
        }
    }

    /// 我们已自行验过 ed25519 + codesign:去掉隔离属性,免得未公证的 dev 包被 Gatekeeper 拦下启动。
    nonisolated static func stripQuarantine(_ root: URL) {
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        removexattr(root.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        while let u = e?.nextObject() as? URL { removexattr(u.path, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }
}

/// registry/{id}/meta.json:各版本的 UI 指纹(放在版本目录外,不污染已签名的文件树)。
struct InstallMeta: Codable {
    var fingerprints: [String: String] = [:]

    static func load(_ modDir: URL) -> InstallMeta {
        (try? Data(contentsOf: modDir.appendingPathComponent("meta.json"))).flatMap { try? JSONDecoder().decode(InstallMeta.self, from: $0) } ?? InstallMeta()
    }

    func save(_ modDir: URL) {
        if let d = try? JSONEncoder().encode(self) { try? AtomicFile.write(d, to: modDir.appendingPathComponent("meta.json")) }
    }
}
