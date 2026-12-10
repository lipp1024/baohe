import AppKit
import BaoheCore
import CryptoKit
import Foundation
import Observation
import PBoxProto
import Security

/// 壳自更新:一键原地更新(用户 2026-12-10 选定)。
///
/// 流程:GitHub Release(GitHubReleases)→ 下载 DMG(带进度)→ sha256 校验 → `hdiutil attach` 只读挂载 →
/// 新 .app 的代码签名严格校验 + Team ID 与当前进程一致 + bundle id / 版本号核对 →
/// 拷到目标同卷的暂存位 → 卸载 DMG → 本进程退出后由 helper 脚本原子替换并重新打开。
/// 任何一步失败都回退为 0.4.x 的老办法:打开 DMG 让用户自己拖。
@MainActor
@Observable
final class UpdateService {
    enum Phase: Equatable {
        case idle
        case downloading(Double)  // 0...1;总大小未知时为 -1
        case verifying
        case installing
        case failed(String)
        case openedDMG
    }

    private(set) var info: UpdateInfo? { didSet { onChange() } }
    private(set) var phase: Phase = .idle { didSet { if phase != oldValue { onChange() } } }
    /// info / phase 变化(面板更新点跟随)
    @ObservationIgnored var onChange: () -> Void = {}
    /// 需要弹更新窗(由 AppEnvironment 观察并显示窗口)
    @ObservationIgnored var onPrompt: () -> Void = {}

    @ObservationIgnored private let source: GitHubReleases?
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private var lastPromptAt = Date.distantPast
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(settings: SettingsStore, source: GitHubReleases? = GitHubReleases.configured()) {
        self.source = source
        self.settings = settings
    }

    var available: Bool { info?.available == true }
    var busy: Bool {
        switch phase {
        case .downloading, .verifying, .installing: true
        default: false
        }
    }

    /// 打包时预埋了 GitHub 更新源才检查更新
    var configured: Bool { source != nil }
    var repo: String? { source?.repo }

    /// 更新通道:默认 stable;内测 `defaults write app.baohe.desktop updateChannel beta`(取 GitHub 预发布版)
    static var betaChannel: Bool { UserDefaults.standard.string(forKey: "updateChannel") == "beta" }

    /// 只有正式版(正式 bundle id)才原地替换;Dev 版只会打开 DMG,绝不把自己换成正式版
    var canInstallInPlace: Bool { Bundle.main.bundleIdentifier == "app.baohe.desktop" }

    /// 启动后台循环:启动 20s 后查一次(24h 节流),之后每分钟看一眼要不要自动弹窗。
    func start() {
        loop?.cancel()
        loop = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            await self?.check(force: false)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                if Int64(Date().timeIntervalSince1970) - self.settings.settings.updateLastCheckAt > 24 * 3600 {
                    await self.check(force: false)
                }
                self.maybeAutoPrompt()
            }
        }
    }

    /// 查新版本。`force` 忽略 24h 节流(设置页「检查更新」)。网络失败保持现状。
    @discardableResult
    func check(force: Bool) async -> UpdateInfo? {
        let now = Int64(Date().timeIntervalSince1970)
        if !force, now - settings.settings.updateLastCheckAt < 24 * 3600 { return info }
        do {
            guard let source else { return nil }
            let cur = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
            let fetched = try await source.check(currentVersion: cur, beta: Self.betaChannel)
            settings.update { $0.updateLastCheckAt = now }
            info = fetched.available ? fetched : nil
            if fetched.available { Log.app.info("发现新版 \(fetched.latestVersion, privacy: .public)") }
        } catch {
            Log.app.info("版本检查失败:\(error.localizedDescription, privacy: .public)")
        }
        return info
    }

    /// 自动弹窗:有新版、用户已离开 ≥300s(回来第一眼看到,不打断手头的事)、每小时最多一次。
    private func maybeAutoPrompt() {
        guard available, !busy, Date().timeIntervalSince(lastPromptAt) > 3600 else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle >= 300 else { return }
        lastPromptAt = Date()
        onPrompt()
    }

    /// 用户点了更新点 / 设置页按钮
    func prompt() {
        lastPromptAt = Date()
        onPrompt()
    }

    // MARK: - 安装

    func install() async {
        guard let info, info.available, !busy else { return }
        guard let url = URL(string: info.packageUrl), !info.packageUrl.isEmpty else {
            phase = .failed("没有可用的安装包")
            return
        }
        phase = .downloading(0)
        let dmg: URL
        do {
            dmg = try await Self.download(url) { [weak self] p in
                Task { @MainActor in if case .downloading = self?.phase { self?.phase = .downloading(p) } }
            }
        } catch {
            phase = .failed("下载失败,请稍后再试")
            Log.app.error("更新下载失败:\(error.localizedDescription, privacy: .public)")
            return
        }
        phase = .verifying
        let expected = info.sha256.lowercased()
        let target = Bundle.main.bundleURL
        let inPlace = canInstallInPlace
        let version = info.latestVersion
        let result: Result<URL, UpdateError> = await Task.detached {
            do {
                if !expected.isEmpty {
                    guard try Self.sha256(of: dmg) == expected else { throw UpdateError("安装包校验失败(sha256 不符)") }
                }
                guard inPlace else { throw UpdateError("开发版不原地替换") }
                return .success(try Self.stage(dmg: dmg, target: target, expectedVersion: version))
            } catch let e as UpdateError {
                return .failure(e)
            } catch {
                return .failure(UpdateError(error.localizedDescription))
            }
        }.value

        switch result {
        case .success(let staged):
            phase = .installing
            do {
                _ = try Self.launchSwapHelper(staged: staged, target: target, fallbackDMG: dmg)
                Log.app.info("新版已就绪,退出并替换为 \(version, privacy: .public)")
                try? await Task.sleep(for: .milliseconds(300))
                NSApp.terminate(nil)
            } catch {
                fallback(dmg, reason: error.localizedDescription)
            }
        case .failure(let e) where e.message.hasPrefix("安装包校验失败"):
            try? FileManager.default.removeItem(at: dmg)
            phase = .failed(e.message)
        case .failure(let e):
            fallback(dmg, reason: e.message)
        }
    }

    /// 回退:打开 DMG,让用户手动拖进「应用程序」(0.4.x 的做法),随后退出避免占用
    private func fallback(_ dmg: URL, reason: String) {
        Log.app.error("原地更新回退为打开安装包:\(reason, privacy: .public)")
        NSWorkspace.shared.open(dmg)
        phase = .openedDMG
        guard canInstallInPlace else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            NSApp.terminate(nil)
        }
    }

    #if DEBUG
        func debugInject(_ i: UpdateInfo?) { info = i }
    #endif

    struct UpdateError: Error {
        let message: String
        init(_ m: String) { message = m }
    }

    // MARK: - 步骤(nonisolated,可单测)

    nonisolated static func download(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let name = url.lastPathComponent.isEmpty ? "Baohe-update.dmg" : url.lastPathComponent
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("baohe-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(name)
        // async 版 download(from:) 不回调进度,只能走纯 delegate 下载任务
        return try await withCheckedThrowingContinuation { cont in
            let delegate = DownloadDelegate(dest: dest, progress: progress) { result in cont.resume(with: result) }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
            session.finishTasksAndInvalidate()
        }
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = autoreleasepool { try? h.read(upToCount: 4 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 挂载 → 校验 → 拷到 target 同目录的暂存位(同卷才能原子 rename)→ 卸载。返回暂存 .app。
    nonisolated static func stage(dmg: URL, target: URL, expectedVersion: String) throws -> URL {
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else { throw UpdateError("没有写入 \(parent.path) 的权限") }
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent("baohe-mnt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
        defer {
            _ = try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path])
            try? FileManager.default.removeItem(at: mount)
        }
        let apps = (try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)).filter { $0.pathExtension == "app" }
        guard let app = apps.first else { throw UpdateError("安装包里没有找到 App") }
        try verify(app: app, expectedVersion: expectedVersion)
        let staged = parent.appendingPathComponent(".\(target.deletingPathExtension().lastPathComponent)-update.app")
        try? FileManager.default.removeItem(at: staged)
        try run("/usr/bin/ditto", [app.path, staged.path])
        try verify(app: staged, expectedVersion: expectedVersion)  // 拷贝后再验一次,防半截拷贝
        return staged
    }

    /// 新 App:签名严格有效、Team ID 与当前进程相同、bundle id 相同、版本号与服务端一致
    nonisolated static func verify(app: URL, expectedVersion: String) throws {
        guard let team = currentTeamID() else { throw UpdateError("当前 App 没有开发者签名,无法校验新版") }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw UpdateError("无法读取新版签名") }
        var req: SecRequirement?
        let reqText = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(reqText as CFString, [], &req) == errSecSuccess, let req else { throw UpdateError("签名要求无效") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, req)
        guard status == errSecSuccess else { throw UpdateError("新版签名校验失败(\(status))") }
        guard let b = Bundle(url: app) else { throw UpdateError("新版不是有效的 App") }
        guard b.bundleIdentifier == Bundle.main.bundleIdentifier else { throw UpdateError("新版 bundle id 不符") }
        let v = b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard expectedVersion.isEmpty || v == expectedVersion else { throw UpdateError("新版版本号 \(v) 与服务端 \(expectedVersion) 不符") }
    }

    nonisolated static func currentTeamID() -> String? {
        var me: SecCode?
        var stat: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &stat) == errSecSuccess, let stat,
              SecCodeCopySigningInformation(stat, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// helper:等本进程退出 → 旧 App 挪开 → 新 App 就位 → 打开;替换失败则复原并打开 DMG。
    nonisolated static func launchSwapHelper(staged: URL, target: URL, fallbackDMG: URL, waitPID: Int32 = ProcessInfo.processInfo.processIdentifier, openCommand: String = "/usr/bin/open") throws -> Process {
        let script = """
            #!/bin/sh
            PID="$1"; NEW="$2"; TARGET="$3"; DMG="$4"; OPEN="$5"
            i=0
            while kill -0 "$PID" 2>/dev/null && [ $i -lt 150 ]; do sleep 0.2; i=$((i+1)); done
            BACKUP="$TARGET.old-$$"
            if mv "$TARGET" "$BACKUP" && mv "$NEW" "$TARGET"; then
              rm -rf "$BACKUP"
              "$OPEN" "$TARGET"
            else
              [ -d "$BACKUP" ] && [ ! -d "$TARGET" ] && mv "$BACKUP" "$TARGET"
              rm -rf "$NEW"
              "$OPEN" "$DMG"
            fi
            rm -f "$0"
            """
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("baohe-swap-\(UUID().uuidString).sh")
        try script.write(to: path, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [path.path, "\(waitPID)", staged.path, target.path, fallbackDMG.path, openCommand]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    @discardableResult
    nonisolated static func run(_ exe: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else { throw UpdateError("\((exe as NSString).lastPathComponent) 失败:\(text.prefix(200))") }
        return text
    }
}

/// 下载任务 delegate:进度回调 + 完成时把临时文件挪到 dest(必须在回调内同步挪走)
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let dest: URL
    let progress: @Sendable (Double) -> Void
    private var finish: ((Result<URL, Error>) -> Void)?
    private var moveError: Error?

    init(dest: URL, progress: @escaping @Sendable (Double) -> Void, finish: @escaping (Result<URL, Error>) -> Void) {
        self.dest = dest
        self.progress = progress
        self.finish = finish
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : -1)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            moveError = UpdateService.UpdateError("HTTP \(code)")
            return
        }
        do { try FileManager.default.moveItem(at: location, to: dest) } catch { moveError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let finish else { return }
        self.finish = nil
        if let e = error ?? moveError { finish(.failure(e)) } else { finish(.success(dest)) }
    }
}
