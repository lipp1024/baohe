import AppKit
import BaoheCore
import PBoxKit
import PBoxProto
import SwiftUI

/// 依赖装配:所有长寿服务在这里创建并互相接线。全部 @MainActor,重活一律 async 出主线程。
@MainActor
final class AppEnvironment {
    let paths: AppPaths
    let migration: LegacyMigration.State
    let settings: SettingsStore
    let screens = ScreenService()
    let wake = WakeService()
    let statusItem = StatusItemController()
    let hotkeys = HotkeyService()
    let loginItem = LoginItemService()
    let watchdog = MainThreadWatchdog()
    let panelStatus = PanelStatus()
    let power = PowerAssertion()
    let registry: ModuleRegistry
    let modules: ModuleHost
    let catalog: ModuleCatalog
    let installer: ModuleInstaller
    let market: MarketModel
    let updates: UpdateService
    let moduleUpdates: ModuleUpdateService
    let permissions = PermissionService()
    let settingsNav = SettingsNav()
    private(set) var onboarding: OnboardingModel!
    private(set) var onboardingWindow: ShellWindowController?
    private(set) var panel: PanelController!
    private(set) var settingsWindow: SettingsWindowController!
    private(set) var updateWindow: ShellWindowController!
    private(set) var moduleUpdateWindow: ShellWindowController!
    private(set) var placementWindow: ShellWindowController?

    init() {
        let bundleID = Bundle.main.bundleIdentifier ?? "app.baohe.desktop"
        paths = AppPaths.forBundleID(bundleID)
        try? FileManager.default.createDirectory(at: paths.native, withIntermediateDirectories: true)
        migration = LegacyMigration.run(paths)
        settings = SettingsStore(paths: paths)
        // 开源版:没有账号/会员/设备标识;唯一的网络出口是用户可见的 GitHub 更新源与模块目录(打包时预埋)
        catalog = ModuleCatalog.configured(shellVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0")
        registry = ModuleRegistry(paths: paths)
        modules = ModuleHost(registry: registry, settings: settings, paths: paths)
        modules.safeMode = SafeModeGuard(paths: paths)
        modules.windows = ModuleWindowManager(
            host: modules, screens: screens,
            placements: PlacementStore(paths: paths, displays: screens.displays, migrateLegacy: !migration.positionsMigrated))
        installer = ModuleInstaller(paths: paths, registry: registry, host: modules, settings: settings, catalog: catalog)
        market = MarketModel(catalog: catalog, installer: installer, registry: registry, settings: settings)
        updates = UpdateService(settings: settings)
        moduleUpdates = ModuleUpdateService(market: market, settings: settings, shellUpdate: updates)

        let actions = PanelActions(
            openSettings: { [weak self] in self?.openSettings() },
            quit: { NSApp.terminate(nil) },
            contentHeightChanged: { [weak self] h in self?.panel.contentHeightChanged(h) },
            installUpdate: { [weak self] in self?.showUpdatePrompt() })
        panel = PanelController(
            screens: screens, anchorProvider: { [weak self] in self?.statusItem.buttonAnchor },
            content: PanelRootView(settings: settings, modules: modules, status: panelStatus, actions: actions))
        settingsWindow = SettingsWindowController(screens: screens) { [unowned self] in
            AnyView(
                SettingsView(
                    settings: settings, hotkeys: hotkeys, loginItem: loginItem, modules: modules, paths: paths,
                    market: market, installer: installer,
                    trayOptions: { [weak self] in self?.trayModeOptions ?? [("baohe", "宝盒")] }, nav: settingsNav, updates: updates))
        }
        updateWindow = ShellWindowController(title: "宝盒更新", size: CGSize(width: 640, height: 430), screens: screens) { [unowned self] in
            AnyView(UpdatePromptView(updates: updates) { [weak self] in self?.updateWindow.close() })
        }
        moduleUpdateWindow = ShellWindowController(title: "模块更新", size: CGSize(width: 560, height: 440), screens: screens) { [unowned self] in
            AnyView(ModuleUpdatePromptView(service: moduleUpdates, market: market) { [weak self] in self?.moduleUpdateWindow.close() })
        }
    }

    /// 首装向导(620×540)。只在 tutorialDone == false 时自动出现。
    func showOnboarding() {
        if onboardingWindow == nil {
            onboarding = OnboardingModel(source: catalog, installer: installer, registry: registry, settings: settings, perms: permissions)
            let w = ShellWindowController(title: "欢迎使用宝盒", size: CGSize(width: 620, height: 540), screens: screens) { [unowned self] in
                AnyView(OnboardingView(model: onboarding, modules: modules, trayOptions: { [weak self] in self?.trayModeOptions ?? [] }) { [weak self] in
                    self?.market.relaunch()
                })
            }
            // 用户直接关窗 = 跳过(不再打扰)
            w.onClose = { [weak self] in
                guard let self, !self.settings.settings.tutorialDone, ProcessInfo.processInfo.environment["PBOX_SELFTEST"] == nil else { return }
                settings.update { $0.tutorialDone = true }
            }
            onboarding.restoreWindow = { [weak w] in
                guard let w, w.isVisible else { return }
                w.show()
            }
            onboarding.onFinish = { [weak self] openHotkeys in
                guard let self else { return }
                onboardingWindow?.close()
                onboardingWindow = nil
                if openHotkeys { openSettings(page: "hotkeys") } else { panel.show() }
            }
            onboardingWindow = w
        }
        onboardingWindow?.show()
    }

    func showUpdatePrompt() {
        panel.hide()
        updateWindow.show()
    }

    /// 新装模块后的单模块布局器(430×660,0.4.x PlacementWindow)
    func showPlacement(for id: String) {
        placementWindow?.close()
        let name = registry.module(id)?.manifest.name ?? id
        let w = ShellWindowController(title: "摆放「\(name)」", size: CGSize(width: 430, height: 660), screens: screens) { [unowned self] in
            AnyView(
                ScrollView {
                    PlacementPicker(mode: .single, pool: [id], settings: settings, registry: registry) { [weak self] in
                        self?.placementWindow?.close()
                    }
                    .padding(EdgeInsets(top: 40, leading: 22, bottom: 18, trailing: 22))
                }
                .scrollIndicators(.never)
                .frame(width: 430, height: 660)
                .background(.background))
        }
        placementWindow = w
        w.show()
    }

    func showModuleUpdatePrompt() {
        moduleUpdates.load()
        moduleUpdateWindow.show()
    }

    func start() {
        watchdog.start()
        Log.app.info("宝盒原生版启动,数据目录 \(self.paths.root.path, privacy: .public);v1 已装 \(self.migration.legacyInstalled.count) 个模块")

        // 模块:注册表(内置 + 磁盘)→ 卡片对账 → 补快捷键默认值 → 拉起
        registry.load()
        reconcileCards()
        seedModuleHotkeys()
        modules.onToast = { [weak self] msg in self?.panelStatus.toast = msg }
        installer.onChanged = { [weak self] in self?.modulesChanged() }
        modules.startAll()
        PasteboardService.shared.start(host: modules, appRoot: paths.root)
        CaptureService.shared.excludedWindows = { [weak self] in self.map { [$0.panel.window] } ?? [] }
        if !migration.positionsMigrated {
            var s = LegacyMigration.loadState(paths)
            s.positionsMigrated = true
            try? LegacyMigration.saveState(s, paths)
        }

        statusItem.onLeftClick = { [weak self] in self?.panel.toggle(fromStatusItem: true) }
        statusItem.menuProvider = { [weak self] in self?.makeStatusMenu() ?? NSMenu() }
        modules.onTrayFeedChanged = { [weak self] in self?.applyTrayMode() }
        applyTrayMode()

        hotkeys.onTrigger = { [weak self] action in self?.dispatchHotkey(action) }
        registerHotkeys()

        applyAppearance()
        power.set(settings.settings.moduleBool("battery", "preventSleep", default: false) && modules.isEnabled("battery"))
        settings.observe { [weak self] old, new in
            guard let self else { return }
            if old.hotkeys != new.hotkeys { registerHotkeys() }
            if old.appearance != new.appearance { applyAppearance() }
            if old.trayMode != new.trayMode { applyTrayMode() }
            if old.cards.map(\.disabled) != new.cards.map(\.disabled) || old.cards.map(\.id) != new.cards.map(\.id) {
                modules.reconcileEnabled()
                registerHotkeys()
                applyTrayMode()
            }
            power.set(new.moduleBool("battery", "preventSleep", default: false) && modules.isEnabled("battery"))
            modules.broadcastSettings()
        }

        wake.onEnvironmentChanged { [weak self] _ in
            guard let self else { return }
            screens.refresh()
            statusItem.reassert()
            panel.revalidate()
            modules.windows.revalidate()
            modules.broadcastWake()
            checkStatusItemReachable(atLaunch: false)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))  // 等菜单栏完成布局
            self?.checkStatusItemReachable(atLaunch: true)
        }

        SingleInstance.listen { [weak self] in self?.panel.show() }

        // 只有正式版接管 0.4.x 的自启;dev 版(.dev bundle id)绝不碰正式版的 LaunchAgent
        if !migration.launchAgentMigrated, Bundle.main.bundleIdentifier == "app.baohe.desktop" {
            loginItem.migrateLegacyLaunchAgent(enabled: settings.settings.launchAtLogin)
            var s = LegacyMigration.loadState(paths)
            s.launchAgentMigrated = true
            try? LegacyMigration.saveState(s, paths)
        }


        // 壳自更新 + 模块更新(各自 24h 节流;壳有新版时不弹模块更新)
        updates.onChange = { [weak self] in
            guard let self else { return }
            panelStatus.updateVersion = updates.available ? updates.info?.latestVersion : nil
            panelStatus.updating = updates.busy
        }
        updates.onPrompt = { [weak self] in self?.showUpdatePrompt() }
        moduleUpdates.onPrompt = { [weak self] in self?.showModuleUpdatePrompt() }
        market.onInstalledNew = { [weak self] id in self?.showPlacement(for: id) }
        moduleUpdates.onFinishedAll = { [weak self] in self?.moduleUpdateWindow.close() }
        if ProcessInfo.processInfo.environment["PBOX_SELFTEST"] == nil {
            updates.start()
            moduleUpdates.start()
            if !settings.settings.tutorialDone { showOnboarding() }
        }

        #if DEBUG
            SelfTest.runIfRequested(self)
        #endif
    }

    /// 退出收尾(同步,有上限 ~1.7s):释放防睡眠断言、停模块进程、落盘设置。
    func shutdown() {
        power.set(false)
        modules.stopAllBlocking()
        settings.persistNow()
    }

    // MARK: - 模块接线

    /// 安装 / 卸载 / 更新之后的统一收尾(壳侧唯一对账点之一)。
    func modulesChanged() {
        reconcileCards()
        seedModuleHotkeys()
        registerHotkeys()
        applyTrayMode()
    }

    /// v1 时代装过、但还没有原生版的模块:卡片休眠保留(回滚到 0.4.x 面板完整)。
    var dormantModules: Set<String> {
        Set(migration.legacyInstalled.keys).subtracting(registry.ids)
    }

    /// 卡片 ↔ 安装状态对账:只在启动 / 安装 / 卸载时、只在壳侧(lessons #2)。
    func reconcileCards() {
        guard let next = CardReconciler.reconcile(cards: settings.settings.cards, installed: registry.ids, dormant: dormantModules) else { return }
        settings.update { $0.cards = next }
    }

    /// manifest 声明的快捷键默认值补进 settings.hotkeys(只补缺;用户绑过的、停用的空串都不动)。
    /// 默认键缺 Cmd/Ctrl 安全主修饰键的不自动绑定(会被密码框等 secure input 吞掉)。
    func seedModuleHotkeys() {
        var missing: [String: String] = [:]
        for m in registry.modules.values {
            for hk in m.manifest.hotkeys {
                let key = "\(m.id).\(hk.action)"
                guard settings.settings.hotkeys[key] == nil else { continue }
                let def = Accelerator(hk.default).map { $0.hasSecureModifier ? $0.description : "" } ?? ""
                missing[key] = def
            }
        }
        guard !missing.isEmpty else { return }
        settings.update { s in for (k, v) in missing { s.hotkeys[k] = v } }
    }

    private func registerHotkeys() {
        hotkeys.register(settings.settings.hotkeys) { [modules] action in
            if action == "panel" { return true }
            guard let dot = action.firstIndex(of: ".") else { return false }
            // 模块停用/未装:不注册(否则按键被壳吞掉却无动作)
            return modules.isEnabled(String(action[..<dot]))
        }
    }

    private func dispatchHotkey(_ action: String) {
        if action == "panel" { return panel.toggle(fromStatusItem: false) }
        guard let dot = action.firstIndex(of: "."), let m = registry.module(String(action[..<dot])) else { return }
        let name = String(action[action.index(after: dot)...])
        guard let spec = m.manifest.hotkeys.first(where: { $0.action == name }) else { return }
        dispatchHandler(module: m.id, handler: spec.handler, action: name)
    }

    /// 快捷键 / 小图标主动作共用的 handler 派发。
    func dispatchHandler(module: String, handler: String, action: String) {
        if handler.hasPrefix("win:") {
            modules.windows.op(module: module, name: String(handler.dropFirst(4)), op: .toggle)
        } else if handler.hasPrefix("module:") {
            Task { _ = try? await modules.callProcess(module, String(handler.dropFirst(7)), .null, timeout: 10) }
        } else if handler.hasPrefix("ui:") {
            modules.ui(module)?.handle(.hotkey(String(handler.dropFirst(3))))
        } else {
            Log.hotkey.error("未知快捷键 handler \(handler, privacy: .public)")
        }
    }

    // MARK: - 动作

    /// 托盘图标被刘海/系统藏起来时:先尝试挪到时钟旁;仍不可见就主动弹出面板并提示,
    /// 绝不让用户陷入「图标没了、App 也打不开」(0.4.x 用户反馈的「托盘消失」之一)。
    /// 图标被刘海/满菜单栏挡住的处理。只有**启动时**才可能主动弹面板,且仅当用户没有设面板快捷键
    /// (否则用户永远有入口);唤醒/屏幕变化只更新面板顶部的提示条——
    /// 2026-10-06 用户反馈「每次屏幕亮起都弹面板」:唤醒时菜单栏还没排好,且菜单栏确实满了,每次都判成被挡。
    private func checkStatusItemReachable(atLaunch: Bool) {
        guard statusItem.isHiddenFromUser else {
            panelStatus.statusItemHidden = false
            return
        }
        statusItem.relocateNearClock()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(atLaunch ? 1 : 3))  // 唤醒后多等菜单栏布局稳定
            guard let self else { return }
            let hidden = self.statusItem.isHiddenFromUser
            self.panelStatus.statusItemHidden = hidden
            guard hidden, atLaunch, (self.settings.settings.hotkeys["panel"] ?? "").isEmpty else { return }
            Log.ui.error("启动时状态栏图标被遮挡且没有面板快捷键,弹出面板提示一次")
            self.panel.show()
        }
    }

    func openSettings(page: String? = nil) {
        panel.hide()
        if let page { settingsNav.page = page }
        settingsWindow.show()
    }

    private func makeStatusMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "打开面板", action: #selector(MenuTarget.openPanel), keyEquivalent: "").target = MenuTarget.shared
        m.addItem(withTitle: "设置…", action: #selector(MenuTarget.openSettings), keyEquivalent: ",").target = MenuTarget.shared
        m.addItem(.separator())
        m.addItem(withTitle: "退出宝盒", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        MenuTarget.shared.env = self
        return m
    }

    private func applyAppearance() {
        switch settings.settings.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    /// 托盘模式:模块提供的模式只有在该模块可用且已推送数据时才显示,否则回退皇冠
    /// (模块卸载/停用自动回退;未推送时绝不让皇冠冒充别的模块图标)。
    private func applyTrayMode() {
        let mode = settings.settings.trayMode
        let owner = registry.modules.values.first { $0.manifest.ownsTrayMode(mode) }
        guard let owner, modules.isEnabled(owner.id), let feed = modules.trayFeed[mode] else {
            statusItem.setDisplay(.brand)
            return
        }
        switch feed {
        case .image(let img, _): statusItem.setDisplay(.image(img))
        case .text(let t): statusItem.setDisplay(.text(t, template: Self.trayTextTemplate(mode)))
        }
    }

    /// 文本托盘的固定宽度模板(防数字跳动导致宽度抖动被系统挤掉)。
    static func trayTextTemplate(_ mode: String) -> String {
        switch mode {
        case "cpu": "CPU 88%"
        case "mem": "RAM 88%"
        case "net": "↓999K ↑999K"
        case "pomodoro": "🍅 00:00 ‖"
        default: "100%"
        }
    }

    /// 托盘模式选项:壳内置 + 已装可用模块声明的。
    var trayModeOptions: [(mode: String, label: String)] {
        var out = [(mode: "baohe", label: "宝盒")]
        for m in registry.modules.values.sorted(by: { $0.id < $1.id }) where modules.isEnabled(m.id) {
            for t in m.manifest.traySource { out.append((t.mode, "\(t.label)(\(m.manifest.name))")) }
        }
        return out
    }
}

/// NSMenu 的 target(菜单项需要 ObjC selector)。
@MainActor
final class MenuTarget: NSObject {
    static let shared = MenuTarget()
    weak var env: AppEnvironment?

    @objc func openPanel() { env?.panel.show() }
    @objc func openSettings() { env?.openSettings() }
}
