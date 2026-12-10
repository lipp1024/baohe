import AppKit
import BaoheCore
import Observation
import PBoxKit
import PBoxProto
import SwiftUI

/// 模块宿主:逻辑进程监管 + host.* 路由 + 模块 UI 的 ModuleContext 后端。全部在主 actor 上,
/// 进程 IO 在后台线程分帧后异步投递过来——任何路由都不阻塞读线程,也不阻塞主线程。
@MainActor
@Observable
final class ModuleHost {
    enum RunState: String {
        case stopped, starting, running, crashed
    }

    struct Status: Hashable {
        var state: RunState = .stopped
        var pid: Int32?
        var message: String?
    }

    enum TrayContent: Equatable {
        case text(String)
        case image(NSImage, key: String)
    }

    private(set) var statuses: [String: Status] = [:]
    private(set) var trayFeed: [String: TrayContent] = [:]
    /// 已成功装载的模块 UI(bundle 装载失败的不在这里,卡片显示占位)
    private(set) var uiLoaded: Set<String> = []

    @ObservationIgnored let registry: ModuleRegistry
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let paths: AppPaths
    @ObservationIgnored var windows: ModuleWindowManager!
    @ObservationIgnored var notifier = NotifyService()
    @ObservationIgnored var safeMode: SafeModeGuard!
    @ObservationIgnored var onToast: (String) -> Void = { _ in }
    @ObservationIgnored var onTrayFeedChanged: () -> Void = {}

    @ObservationIgnored private var processes: [String: ModuleProcess] = [:]
    @ObservationIgnored private var policies: [String: RestartPolicy] = [:]
    @ObservationIgnored private var restartTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var readyWaiters: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]
    @ObservationIgnored private var subscribers: [UUID: (module: String, event: String, handler: @MainActor (Data) -> Void)] = [:]
    @ObservationIgnored private(set) var uis: [String: any PBoxModuleUI] = [:]
    @ObservationIgnored private var contexts: [String: ModuleContext] = [:]
    @ObservationIgnored private var cardCache: [String: AnyView] = [:]
    @ObservationIgnored private var widgetCache: [String: AnyView] = [:]

    init(registry: ModuleRegistry, settings: SettingsStore, paths: AppPaths) {
        self.registry = registry
        self.settings = settings
        self.paths = paths
    }

    // MARK: - 生命周期

    /// 启动:装载 UI bundle(安全模式守卫)+ 拉起逻辑进程。停用的模块两者都不做。
    func startAll() {
        let ids = registry.ids.filter { !settings.settings.isModuleDisabled($0) }
        safeMode.beginLoading(ids.compactMap { registry.module($0) })
        for id in ids {
            loadUI(id)
            startProcess(id)
        }
    }

    /// 新装/热更后:装载界面(若尚未)+ 拉起进程。停用的模块什么都不做。
    func activate(_ id: String) {
        guard isEnabled(id) else { return }
        policies[id]?.reset()
        loadUI(id)
        if processes[id] == nil { startProcess(id) }
        emitToAllUI("modulesChanged", Data("{}".utf8))
    }

    /// 卸载:从宿主摘掉界面(进程内代码无法卸载,但不再被引用/渲染)与状态。
    func deactivate(_ id: String) {
        uis[id]?.willTerminate()
        uis[id] = nil
        contexts[id] = nil
        cardCache[id] = nil
        widgetCache[id] = nil
        uiLoaded.remove(id)
        statuses[id] = nil
        trayFeed = trayFeed.filter { mode, _ in registry.module(id)?.manifest.ownsTrayMode(mode) != true }
        onTrayFeedChanged()
        emitToAllUI("modulesChanged", Data("{}".utf8))
    }

    func isInstalled(_ id: String) -> Bool { registry.module(id) != nil }
    func isEnabled(_ id: String) -> Bool { isInstalled(id) && !settings.settings.isModuleDisabled(id) }

    func status(_ id: String) -> Status { statuses[id] ?? Status() }

    func ui(_ id: String) -> (any PBoxModuleUI)? { uis[id] }

    /// 卡片视图(每个模块只构造一次,面板重建时复用,模块状态不丢——0.4.x 折叠即销毁重建)。
    func cardView(_ id: String) -> AnyView? {
        if let v = cardCache[id] { return v }
        guard let v = uis[id]?.makeCard() else { return nil }
        cardCache[id] = v
        return v
    }

    func widgetView(_ id: String) -> AnyView? {
        if let v = widgetCache[id] { return v }
        guard let v = uis[id]?.makeWidget() else { return nil }
        widgetCache[id] = v
        return v
    }

    private func loadUI(_ id: String) {
        guard uis[id] == nil, let module = registry.module(id), module.uiBundle != nil else { return }
        guard !safeMode.isUIDisabled(module) else {
            Log.app.error("模块 \(id, privacy: .public) 的界面因上次崩溃被安全模式停用")
            return
        }
        let dataDir = paths.moduleData(id)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let ctx = ModuleContext(moduleID: id, dataDirectory: dataDir, backend: self)
        guard let ui = UIBundleLoader.load(module, context: ctx) else { return }
        contexts[id] = ctx
        uis[id] = ui
        uiLoaded.insert(id)
    }

    func startProcess(_ id: String) {
        guard let module = registry.module(id), let exe = module.executable, processes[id] == nil else { return }
        restartTasks[id]?.cancel()
        let proc = ModuleProcess(moduleID: id, executable: exe, logURL: paths.moduleLog(id))
        do {
            try proc.start { [weak self] event in
                Task { @MainActor in self?.handle(event, from: id, proc: proc) }
            }
            processes[id] = proc
            statuses[id] = Status(state: .starting, pid: proc.pid)
        } catch {
            statuses[id] = Status(state: .crashed, message: "无法启动:\(error.localizedDescription)")
            Log.app.error("模块 \(id, privacy: .public) 启动失败:\(error.localizedDescription, privacy: .public)")
        }
    }

    func stopProcess(_ id: String) async {
        restartTasks[id]?.cancel()
        guard let proc = processes[id] else { return }
        await proc.stop()
        processes[id] = nil
        statuses[id] = Status(state: .stopped)
        failWaiters(id, RPCError(RPC.moduleDown, "模块已停止"))
    }

    /// 用户手动重启:清零崩溃计数(0.4.x crashed 态怎么都救不回来)。
    func restart(_ id: String) async {
        policies[id]?.reset()
        await stopProcess(id)
        if isEnabled(id) { startProcess(id) }
    }

    /// 启用/停用开关变化后:停用 = 进程真停 + 窗口关;启用 = 拉起。
    func reconcileEnabled() {
        for id in registry.ids {
            if isEnabled(id) {
                if processes[id] == nil, status(id).state != .crashed {
                    policies[id]?.reset()
                    loadUI(id)
                    startProcess(id)
                }
            } else if processes[id] != nil {
                windows.closeAll(module: id)
                Task { await stopProcess(id) }
            }
        }
        emitToAllUI("modulesChanged", Data("{}".utf8))
    }

    /// 退出时同步停止全部模块:先并行通知 mod.shutdown,统一等最多 1.5s,剩下的强停。
    func stopAllBlocking() {
        for ui in uis.values { ui.willTerminate() }
        let procs = Array(processes.values)
        procs.forEach { $0.beginShutdown() }
        let deadline = Date().addingTimeInterval(1.5)
        while procs.contains(where: \.isRunning) && Date() < deadline { usleep(20_000) }
        procs.forEach { $0.forceStopIfRunning() }
    }

    // MARK: - 进程事件

    private func handle(_ event: ModuleProcess.Event, from id: String, proc: ModuleProcess) {
        guard processes[id] === proc else { return }  // 旧进程的迟到事件
        switch event {
        case .incoming(let frame):
            guard let method = frame.method else { return }
            let params = frame.params ?? .null
            Task {
                let result = await self.route(id, method, params)
                if let fid = frame.id { proc.reply(id: fid, result) }
            }
        case .exited(let status, let expected):
            processes[id] = nil
            if expected {
                statuses[id] = Status(state: .stopped)
                return
            }
            failWaiters(id, RPCError(RPC.moduleDown, "模块进程已退出"))
            emitToUI(id, "down", Data(#"{"reason":"crashed"}"#.utf8))
            var policy = policies[id] ?? RestartPolicy()
            let delay = policy.recordCrash()
            policies[id] = policy
            guard let delay else {
                statuses[id] = Status(state: .crashed, message: "短时间内多次崩溃,已停止(退出码 \(status))")
                Log.app.error("模块 \(id, privacy: .public) 频繁崩溃,放弃重启")
                return
            }
            statuses[id] = Status(state: .crashed, message: "已崩溃(退出码 \(status)),\(Int(delay)) 秒后重启")
            Log.app.error("模块 \(id, privacy: .public) 崩溃(\(status)),\(Int(delay))s 后重启")
            restartTasks[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.isEnabled(id) else { return }
                self.startProcess(id)
            }
        }
    }

    // MARK: - host.* 路由

    private func route(_ id: String, _ method: String, _ params: JSONValue) async -> Result<JSONValue, RPCError> {
        guard let module = registry.module(id) else { return .failure(RPCError(RPC.moduleDown, "模块未安装")) }
        let m = module.manifest
        func need(_ cap: String) -> RPCError? {
            m.hasCapability(cap) ? nil : RPCError(RPC.capabilityDenied, "未声明 \(cap) 能力")
        }
        switch method {
        case "host.hello":
            statuses[id] = Status(state: .running, pid: processes[id]?.pid)
            resumeWaiters(id)
            emitToUI(id, "up", Data("{}".utf8))
            return .success(helloResult(id))

        case "host.emit":
            let event = params["event"]?.stringValue ?? "event"
            let payload = (try? JSONEncoder().encode(params["payload"] ?? .null)) ?? Data("null".utf8)
            emitToUI(id, event, payload)
            return .success(.null)

        case "host.log":
            Log.app.info("[\(id, privacy: .public)] \(params["message"]?.stringValue ?? "", privacy: .public)")
            return .success(.null)

        case "host.notify":
            if let e = need(Capability.notification) { return .failure(e) }
            notifier.post(title: params["title"]?.stringValue ?? m.name, body: params["body"]?.stringValue ?? "", from: id)
            return .success(.null)

        case "host.tray.push":
            if let e = need(Capability.trayPush) { return .failure(e) }
            let mode = params["mode"]?.stringValue ?? ""
            guard m.ownsTrayMode(mode) else { return .failure(RPCError(RPC.capabilityDenied, "托盘模式 \(mode) 不属于本模块")) }
            if let icon = params["icon"], let b64 = icon["rgba"]?.stringValue, let rgba = Data(base64Encoded: b64) {
                let key = icon["key"]?.stringValue ?? UUID().uuidString
                if case .image(_, let old)? = trayFeed[mode], old == key { return .success(.null) }  // key 未变不重绘
                if let img = TrayRenderer.image(
                    rgba: rgba, width: Int(icon["w"]?.intValue ?? 0), height: Int(icon["h"]?.intValue ?? 0),
                    template: icon["template"]?.boolValue ?? false)
                {
                    trayFeed[mode] = .image(img, key: key)
                    onTrayFeedChanged()
                }
            } else if let text = params["text"]?.stringValue {
                let t = String(text.prefix(24))
                if trayFeed[mode] != .text(t) {
                    trayFeed[mode] = .text(t)
                    onTrayFeedChanged()
                }
            }
            return .success(.null)

        case "host.window.show", "host.window.hide", "host.window.toggle":
            let name = params["name"]?.stringValue ?? ""
            guard m.window(named: name) != nil else { return .failure(RPCError(RPC.capabilityDenied, "窗口 \(name) 未在 manifest 声明")) }
            let op: WindowOp = method.hasSuffix("show") ? .show : method.hasSuffix("hide") ? .hide : .toggle
            windows.op(module: id, name: name, op: op)
            return .success(.null)

        case "host.service.call":
            let target = params["target"]?.stringValue ?? ""
            let sub = params["method"]?.stringValue ?? ""
            return await serviceCall(caller: id, target: target, method: sub, payload: params["payload"] ?? .null)

        case "host.ai.config":
            if let e = need(Capability.aiConfig) { return .failure(e) }
            return .success(aiConfig())

        default:
            if let r = await CapabilityRouter.route(method, params, manifest: m, host: self) { return r }
            return .failure(RPCError(RPC.methodNotFound, "未知框架方法 \(method)"))
        }
    }

    func serviceCall(caller: String, target: String, method: String, payload: JSONValue) async -> Result<JSONValue, RPCError> {
        guard let callerM = registry.module(caller)?.manifest else { return .failure(RPCError(RPC.moduleDown, "调用方未安装")) }
        if let e = ServiceAuth.check(caller: callerM, method: method, target: registry.module(target)?.manifest, targetEnabled: isEnabled(target)) {
            return .failure(e)
        }
        do {
            return .success(try await callProcess(target, method, payload, timeout: 30))
        } catch let e as RPCError {
            return .failure(e)
        } catch {
            return .failure(RPCError(RPC.internalError, "\(error)"))
        }
    }

    // MARK: - 调模块进程(UI 与联动共用)

    func callProcess(_ id: String, _ method: String, _ params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        guard isEnabled(id) else { throw RPCError(RPC.moduleDown, "模块已停用") }
        try await waitReady(id, timeout: 8)
        guard let proc = processes[id] else { throw RPCError(RPC.moduleDown, "模块未运行") }
        return try await proc.call(method, params, timeout: timeout)
    }

    /// 握手中排队等待(UI 首次请求自愈,lessons #3);已崩溃且放弃重启的立即失败。
    private func waitReady(_ id: String, timeout: TimeInterval) async throws {
        switch status(id).state {
        case .running: return
        case .stopped where processes[id] == nil:
            throw RPCError(RPC.moduleDown, "模块未运行")
        case .crashed where restartTasks[id] == nil:
            throw RPCError(RPC.moduleDown, status(id).message ?? "模块已崩溃")
        default: break
        }
        let token = UUID()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            readyWaiters[id, default: [:]][token] = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, let c = self.readyWaiters[id]?.removeValue(forKey: token) else { return }
                c.resume(throwing: RPCError(RPC.timeout, "模块启动超时"))
            }
        }
    }

    private func resumeWaiters(_ id: String) {
        let list = readyWaiters.removeValue(forKey: id) ?? [:]
        for c in list.values { c.resume() }
    }

    private func failWaiters(_ id: String, _ e: Error) {
        let list = readyWaiters.removeValue(forKey: id) ?? [:]
        for c in list.values { c.resume(throwing: e) }
    }

    // MARK: - 广播

    func secretKeys() -> [(module: String, key: String)] {
        registry.modules.values.flatMap { m in (m.manifest.settings?.secretKeys ?? []).map { (module: m.id, key: $0) } }
    }

    func maskedSettings() -> JSONValue { SettingsCodec.masked(settings.settings, secretKeys: secretKeys()) }

    func broadcastSettings() {
        let masked = maskedSettings()
        for p in processes.values { p.notify("mod.settingsChanged", masked) }
        emitToAllUI("settingsChanged", Data("{}".utf8))
    }

    /// 唤醒/屏幕变化:逻辑进程收 mod.wake(重新采样),UI 收 wake(重拉数据)。
    /// 声明了 pasteboard.watch、在跑、且没有自行暂停(模块设置 paused)的模块
    func pasteboardWatchers() -> [String] {
        processes.keys.filter { id in
            isEnabled(id) && registry.module(id)?.manifest.hasCapability(Capability.pasteboardWatch) == true
                && !settings.settings.moduleBool(id, "paused", default: false)
        }
    }

    func notifyProcesses(_ ids: [String], _ method: String, _ params: JSONValue) {
        for id in ids { processes[id]?.notify(method, params) }
    }

    func broadcastWake() {
        for p in processes.values { p.notify("mod.wake", .null) }
        emitToAllUI("wake", Data("{}".utf8))
    }

    func emitToUI(_ module: String, _ event: String, _ payload: Data) {
        for (_, s) in subscribers where s.module == module && s.event == event { s.handler(payload) }
    }

    func emitToAllUI(_ event: String, _ payload: Data) {
        for (_, s) in subscribers where s.event == event { s.handler(payload) }
    }

    private func helloResult(_ id: String) -> JSONValue {
        let dataDir = paths.moduleData(id)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let hello = HelloResult(
            shellVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0",
            dataDir: dataDir.path, settings: maskedSettings(),
            appearance: settings.settings.appearance)  // 开源版:不下发任何本机标识
        return (try? JSONValue(encoding: hello)) ?? .null
    }

    private func aiConfig() -> JSONValue {
        let s = settings.settings
        return [
            "providers": .array(
                s.aiProviders.map {
                    [
                        "id": .string($0.id), "name": .string($0.name), "baseUrl": .string($0.baseUrl), "apiKey": .string($0.apiKey),
                        "flavor": .string($0.flavor), "models": .array($0.models.map { .string($0) }), "defaultModel": .string($0.defaultModel),
                    ]
                }),
            "defaultProvider": .string(s.effectiveAIProvider?.id ?? ""),
        ]
    }

    func toast(_ message: String) { onToast(message) }
}

// MARK: - ModuleContextBackend(模块 UI 的唯一入口)

extension ModuleHost: ModuleContextBackend {
    func call(module: String, method: String, params: Data?) async throws -> Data {
        let p = try params.map { try JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
        let out = try await callProcess(module, method, p, timeout: 60)
        return try JSONEncoder().encode(out)
    }

    func service(caller: String, target: String, method: String, payload: Data?) async throws -> Data {
        let p = try payload.map { try JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
        switch await serviceCall(caller: caller, target: target, method: method, payload: p) {
        case .success(let v): return try JSONEncoder().encode(v)
        case .failure(let e): throw e
        }
    }

    func isModuleAvailable(_ id: String) -> Bool { isEnabled(id) }

    func subscribe(module: String, event: String, handler: @escaping @MainActor (Data) -> Void) -> UUID {
        let token = UUID()
        subscribers[token] = (module, event, handler)
        return token
    }

    func unsubscribe(_ token: UUID) { subscribers[token] = nil }

    func ownSettings(module: String) -> Data {
        (try? JSONEncoder().encode(settings.settings.moduleSettings[module] ?? .object([:]))) ?? Data("{}".utf8)
    }

    func maskedSettings(module: String) -> Data {
        let masked = maskedSettings()
        return (try? JSONEncoder().encode(masked["moduleSettings"]?[module] ?? .object([:]))) ?? Data("{}".utf8)
    }

    func patchOwnSettings(module: String, patch: Data) throws {
        guard case .object(var obj) = try JSONDecoder().decode(JSONValue.self, from: patch) else {
            throw RPCError(RPC.invalidParams, "设置补丁必须是对象")
        }
        let spec = registry.module(module)?.manifest.settings
        // 脱敏哨兵 → 保留原值
        for key in spec?.secretKeys ?? [] where obj[key]?.stringValue == maskedSecret {
            obj.removeValue(forKey: key)
        }
        guard !obj.isEmpty else { return }
        settings.update { $0.patchModule(module, obj) }
    }

    func windowOp(module: String, name: String, op: WindowOp) {
        guard registry.module(module)?.manifest.window(named: name) != nil else {
            Log.app.error("模块 \(module, privacy: .public) 试图操作未声明的窗口 \(name, privacy: .public)")
            return
        }
        windows.op(module: module, name: name, op: op)
    }

    func setWindowSize(module: String, name: String, size: CGSize) {
        windows.setSize(module: module, name: name, size: size)
    }

    func openURL(_ url: URL) { NSWorkspace.shared.open(url) }

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func pickFolder(prompt: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        NSApp.activate()
        let resp = await withCheckedContinuation { (c: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            panel.begin { c.resume(returning: $0) }  // 异步,不阻塞主线程(0.4.x 用 osascript 同步等)
        }
        return resp == .OK ? panel.url : nil
    }

    func capability(module: String, _ name: String) -> AnyObject? {
        guard registry.module(module)?.manifest.hasCapability(name) == true else { return nil }
        return CapabilityRouter.uiCapability(name, host: self)
    }
}
