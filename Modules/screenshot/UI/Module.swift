import AppKit
import Observation
import PBoxKit
import SwiftUI
import UniformTypeIdentifiers

/// 截图 —— UI bundle 入口。覆盖层、标注、钉图都在进程内(屏幕录制授权归宝盒);识别与 AI 翻译在逻辑进程,系统翻译在这里(Translator.swift)。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: ShotModel

    init(context: ModuleContext) {
        model = ShotModel(ctx: context)
        super.init()
    }

    func makeSettings() -> AnyView? { AnyView(ShotSettings(model: model)) }
    func makeWindowContent(_ name: String) -> AnyView? { name == "ocrpad" ? AnyView(OcrPad(model: model)) : nil }

    func handle(_ action: ModuleAction) {
        switch action {
        case .hotkey("take"), .hotkey("primary"): model.capture.begin(ocr: false)
        case .hotkey("quickOcr"): model.capture.begin(ocr: true)
        #if DEBUG
            case .hotkey("__selftest"): ShotSelfTest.run(model)
        #endif
        default: break
        }
    }

    func willTerminate() {
        model.capture.cancel()
        model.pins.closeAll()
    }
}

/// moduleSettings.screenshot(键名与类型与 0.4.x 相同;borderWidth 必须是整数)
struct ShotCfg: Codable {
    var float: Bool?
    var autoCopy: Bool?
    /// none | desktop | pictures | downloads | 绝对路径
    var saveDir: String?
    var border: Bool?
    var borderWidth: Int?
    var tools: [String: Bool]?
    /// offline | custom(旧版的 online 已下线,读取时按 offline)
    var ocrMode: String?
    var youdaoKey: String?
    var youdaoSecret: String?
    /// 翻译引擎:system(系统 Translation 框架,默认)| ai(设置 → AI 模型 的默认 Provider)
    var translateEngine: String?
}

@MainActor
@Observable
final class ShotModel {
    private(set) var cfg = ShotCfg()
    /// 设置 → AI 模型 是否配好(设置页打开时刷新;nil = 还没查)
    private(set) var aiStatus: AIStatus?
    let ocr = OcrState()
    @ObservationIgnored let ctx: ModuleContext
    @ObservationIgnored private(set) lazy var capture = CaptureController(model: self)
    @ObservationIgnored private(set) lazy var pins = PinManager(model: self)
    @ObservationIgnored let tmpDir: URL

    init(ctx: ModuleContext) {
        self.ctx = ctx
        tmpDir = ctx.dataDirectory.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.removeItem(at: tmpDir)  // 0.4.x 的临时文件从不清理,攒满 $TMPDIR
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.readCfg() }
        ctx.on("wake") { [weak self] _ in self?.pins.revalidate() }
    }

    private func readCfg() {
        cfg = ctx.settings(as: ShotCfg.self) ?? ShotCfg()
    }

    func patch(_ c: ShotCfg) {
        try? ctx.patchSettings(c)
        readCfg()
    }

    var floatMode: Bool { cfg.float ?? true }
    var autoCopy: Bool { cfg.autoCopy ?? true }
    var hiddenTools: Set<String> { Set((cfg.tools ?? [:]).filter { !$0.value }.map(\.key)) }
    /// 识别方式:只认 custom(有道),其余(含旧版的 online)一律离线
    var ocrMode: String { cfg.ocrMode == "custom" ? "custom" : "offline" }
    var translateEngine: String { cfg.translateEngine == "ai" ? "ai" : "system" }

    var service: PBoxCaptureService? { ctx.capability("capture", as: AnyObject.self) as? PBoxCaptureService }

    // MARK: - 输出

    static func png(_ img: CGImage) -> Data? {
        let data = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, img, nil)
        return CGImageDestinationFinalize(d) ? data as Data : nil
    }

    static var stamp: String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }

    /// 写系统剪贴板(不标记 internal → 剪贴板模块照常记入历史,与 0.4.x 相同)
    func copy(_ img: CGImage, silent: Bool = false) {
        guard let data = Self.png(img) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: .png)
        if !silent { ShotHUD.show("已复制到剪贴板") }
    }

    func copyText(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// 自动落盘目录(saveDir;none/空 = 不落盘;自定义目录不存在也不落)
    var autoSaveDir: URL? {
        let fm = FileManager.default
        switch cfg.saveDir ?? "none" {
        case "", "none": return nil
        case "desktop": return fm.urls(for: .desktopDirectory, in: .userDomainMask).first
        case "downloads": return fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
        case "pictures": return fm.urls(for: .picturesDirectory, in: .userDomainMask).first
        case let p:
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue ? URL(fileURLWithPath: p, isDirectory: true) : nil
        }
    }

    @discardableResult
    func autoSave(_ img: CGImage) -> URL? {
        guard let dir = autoSaveDir, let data = Self.png(img) else { return nil }
        let url = dir.appendingPathComponent("截图 \(Self.stamp).png")
        return (try? data.write(to: url)) != nil ? url : nil
    }

    /// 另存为(异步面板,不阻塞主线程;0.4.x 是 runModal)
    func saveWithPanel(_ img: CGImage) {
        let p = NSSavePanel()
        p.nameFieldStringValue = "截图 \(Self.stamp).png"
        p.allowedContentTypes = [.png]
        p.canCreateDirectories = true
        p.message = "保存截图"
        p.directoryURL = autoSaveDir
        NSApp.activate()
        p.begin { resp in
            guard resp == .OK, let url = p.url, let data = Self.png(img) else { return }
            if (try? data.write(to: url)) != nil {
                ShotHUD.show("已保存")
            } else {
                ShotHUD.show("保存失败")
            }
        }
        p.orderFrontRegardless()
    }

    func tmpPNG(_ img: CGImage) -> URL? {
        guard let data = Self.png(img) else { return nil }
        let url = tmpDir.appendingPathComponent("shot_\(UUID().uuidString).png")
        return (try? data.write(to: url)) != nil ? url : nil
    }

    // MARK: - 识别

    /// 按设置的 OCR 方式识别;有道失败一律回退离线(与 0.4.x 相同)
    func recognizeText(_ img: CGImage) async -> (String, [OCRBox]) {
        guard let url = tmpPNG(img) else { return ("", []) }
        defer { try? FileManager.default.removeItem(at: url) }
        if ocrMode == "custom" {
            let key = cfg.youdaoKey ?? "", secret = cfg.youdaoSecret ?? ""
            if key.isEmpty || secret.isEmpty {
                ShotHUD.show("请先在设置填写有道凭据,已转离线")
            } else if let r: CustomOCRResponse = try? await ctx.call("ocr.custom", CustomOCRParams(path: url.path, appKey: key, appSecret: secret)),
                let t = r.text
            {
                return (t, r.boxes ?? [])
            } else {
                ShotHUD.show("有道 OCR 失败,已转离线")
            }
        }
        let r: RecognizeResult? = try? await ctx.call("vision.recognize", RecognizeParams(path: url.path, mode: "ocr"))
        return (r?.text ?? "", r?.boxes ?? [])
    }

    func detectCodes(_ img: CGImage) async -> [BarCode] {
        guard let url = tmpPNG(img) else { return [] }
        defer { try? FileManager.default.removeItem(at: url) }
        let r: RecognizeResult? = try? await ctx.call("vision.recognize", RecognizeParams(path: url.path, mode: "qr"))
        return r?.codes ?? []
    }

    /// 识别并打开 OCR 结果窗
    func ocrToPad(_ img: CGImage) {
        ocr.begin()
        ctx.showWindow("ocrpad")
        Task {
            let (text, boxes) = await recognizeText(img)
            ocr.finish(text: text, boxes: boxes)
        }
    }

    /// 翻译:原文以中文为主 → 英文,否则 → 简体中文。引擎按设置:系统翻译(本机)或 AI 模型(逻辑进程代发请求)
    func translate(_ text: String) async -> TranslateResult {
        let target = TranslateLang.target(for: text)
        if translateEngine == "ai" {
            return (try? await ctx.call("translate.text", TextParams(text: text, target: target)))
                ?? TranslateResult(text: "", target: target, ok: false, message: "AI 翻译暂不可用")
        }
        return await SystemTranslate.translate(text, target: target)
    }

    func refreshAIStatus() async {
        aiStatus = try? await ctx.call("translate.aiStatus", as: AIStatus.self)
    }
}

// MARK: - 屏幕提示(覆盖层/钉图上没有面板,toast 要自己画)

@MainActor
enum ShotHUD {
    private static var panel: NSPanel?
    private static var hideTask: Task<Void, Never>?

    static func show(_ text: String, on screen: NSScreen? = nil) {
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel = p
            return p
        }()
        let host = NSHostingView(
            rootView: Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.78))))
        let size = host.fittingSize
        let s = screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let vf = s?.visibleFrame ?? .zero
        p.contentView = host
        p.setFrame(CGRect(x: vf.midX - size.width / 2, y: vf.minY + 80, width: size.width, height: size.height), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            p.orderOut(nil)
        }
    }
}

// MARK: - 设置

struct ShotSettings: View {
    let model: ShotModel
    @State private var hasPermission = true
    @State private var secretDraft = ""

    var body: some View {
        let c = model.cfg
        PBoxSettingsGroup {
            PBoxSettingRow("屏幕录制权限", hasPermission ? "已授权" : "截图需要「屏幕录制」权限,授权后重新截图即可") {
                if hasPermission {
                    PBoxLabel("已授权", icon: "checkmark.circle.fill", size: 14).font(.system(size: 11)).foregroundStyle(.green)
                } else {
                    Button("去授权") {
                        model.service?.requestPermission()
                    }
                    .controlSize(.small)
                }
            }
        }
        PBoxSettingsGroup {
            PBoxSettingRow("截图后钉在桌面", "开:截完弹出可标注的悬浮图;关:在截图界面里直接标注") {
                Toggle("", isOn: Binding(get: { model.floatMode }, set: { on in model.patch(ShotCfg(float: on, autoCopy: on ? nil : true)) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            Divider()
            PBoxSettingRow("截图后自动复制", model.floatMode ? nil : "在截图界面里标注时,完成即复制") {
                Toggle("", isOn: Binding(get: { model.floatMode ? model.autoCopy : true }, set: { model.patch(ShotCfg(autoCopy: $0)) }))
                    .toggleStyle(.switch).labelsHidden().disabled(!model.floatMode)
            }
            Divider()
            PBoxSettingRow("自动保存到", saveDirHint) {
                Picker("", selection: Binding(get: { saveDirTag }, set: { v in
                    if v == "custom" {
                        Task { if let u = await model.ctx.pickFolder(prompt: "截图保存到这里") { model.patch(ShotCfg(saveDir: u.path)) } }
                    } else {
                        model.patch(ShotCfg(saveDir: v))
                    }
                })) {
                    Text("不保存").tag("none")
                    Text("桌面").tag("desktop")
                    Text("图片").tag("pictures")
                    Text("下载").tag("downloads")
                    Text("自定义…").tag("custom")
                }
                .labelsHidden().frame(width: 120)
            }
            if model.floatMode {
                Divider()
                PBoxSettingRow("钉图边框", "悬浮图四周的白色描边") {
                    HStack {
                        if c.border ?? true {
                            Stepper("\(c.borderWidth ?? 2) px", value: Binding(get: { c.borderWidth ?? 2 }, set: { model.patch(ShotCfg(borderWidth: $0)) }), in: 0...8)
                                .font(.system(size: 11))
                        }
                        Toggle("", isOn: Binding(get: { c.border ?? true }, set: { model.patch(ShotCfg(border: $0)) })).toggleStyle(.switch).labelsHidden()
                    }
                }
            }
        }
        PBoxSettingsGroup {
            PBoxSettingRow("文字识别方式", ocrHint) {
                Picker("", selection: Binding(get: { model.ocrMode }, set: { model.patch(ShotCfg(ocrMode: $0)) })) {
                    Text("离线").tag("offline")
                    Text("有道(自填)").tag("custom")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 180)
            }
            if model.ocrMode == "custom" {
                Divider()
                PBoxSettingRow("有道应用 ID", nil) {
                    TextField("appKey", text: Binding(get: { c.youdaoKey ?? "" }, set: { model.patch(ShotCfg(youdaoKey: $0)) }))
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                }
                Divider()
                PBoxSettingRow("有道密钥", "只存本机") {
                    SecureField("appSecret", text: Binding(get: { c.youdaoSecret ?? "" }, set: { model.patch(ShotCfg(youdaoSecret: $0)) }))
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                }
            }
        }
        PBoxSettingsGroup {
            PBoxSettingRow("翻译引擎", translateHint) {
                Picker("", selection: Binding(get: { model.translateEngine }, set: { v in
                    // 没配 Provider 不让切到 AI(切回系统翻译总是允许)
                    if v == "ai" && model.aiStatus?.configured != true {
                        model.ctx.toast("请先到「设置 → AI 模型」添加 Provider")
                        return
                    }
                    model.patch(ShotCfg(translateEngine: v))
                })) {
                    Text("系统翻译").tag("system")
                    Text("AI 模型").tag("ai").selectionDisabled(model.aiStatus?.configured != true && model.translateEngine != "ai")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 180)
            }
            if model.translateEngine == "system" {
                if #available(macOS 15.0, *) {
                    Divider()
                    TranslationPackRow()
                }
            }
        }
        PBoxSettingsGroup {
            HStack {
                Text("工具条").font(.system(size: 13, weight: .medium))
                Text("勾选要在工具条上显示的按钮").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                Spacer()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), spacing: 8) {
                ForEach(ToolItem.customizable, id: \.self) { item in
                    Toggle(isOn: Binding(get: { !model.hiddenTools.contains(item.rawValue) }, set: { on in
                        var t = c.tools ?? [:]
                        t[item.rawValue] = on
                        model.patch(ShotCfg(tools: t))
                    })) {
                        PBoxLabel(item == .dropper ? "取色" : item.label, icon: item.symbol, size: 14).font(.system(size: 11.5))
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
        Text("快捷键:⌘⇧2 截图、⌘⇧O 快速识别文字(可在「快捷键」页修改)。截图界面:拖拽框选,悬停窗口点击整窗截取,Esc 取消。")
            .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            .task {
                hasPermission = model.service?.hasPermission ?? false
                await model.refreshAIStatus()
            }
    }

    private var saveDirTag: String {
        let v = model.cfg.saveDir ?? "none"
        return ["", "none", "desktop", "pictures", "downloads"].contains(v) ? (v.isEmpty ? "none" : v) : "custom"
    }

    private var saveDirHint: String {
        let v = model.cfg.saveDir ?? "none"
        if saveDirTag == "custom" { return v }
        return model.floatMode ? "钉图模式下截完即保存一份 PNG" : "仅钉图模式下自动保存;标注界面可点「保存」"
    }

    private var ocrHint: String {
        model.ocrMode == "custom" ? "用你自己的有道智云凭据,直连有道;失败时自动转离线" : "本机 Vision 识别,不联网"
    }

    /// 选中文字 → 气泡「翻译」、OCR 结果窗「翻译」都走这里选的引擎;原文是中文译成英文,否则译成中文
    private var translateHint: String {
        let ai = model.aiStatus
        if model.translateEngine == "ai" {
            guard let ai else { return "使用「设置 → AI 模型」里的默认 Provider" }
            return ai.configured
                ? "使用 \(ai.provider.isEmpty ? "默认 Provider" : ai.provider) · \(ai.model);截图里选中的文字会发送给该服务"
                : "还没配置 AI 模型:请到「设置 → AI 模型」添加 Provider,未配置前翻译会失败"
        }
        let sys = SystemTranslate.isAvailable ? "本机离线翻译,不联网" : "系统翻译需要 macOS 15 或更新版本"
        return ai?.configured == false ? "\(sys)。「AI 模型」需先在「设置 → AI 模型」添加 Provider" : sys
    }
}
