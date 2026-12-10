import AppKit
import CoreImage.CIFilterBuiltins
import Observation
import PBoxKit
import SwiftUI

/// 文件共享(局域网 HTTP)—— UI bundle 入口。
@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: LanModel

    init(context: ModuleContext) {
        model = LanModel(ctx: context)
        super.init()
    }

    func makeCard() -> AnyView? { AnyView(LanCard(model: model)) }
    func makeSettings() -> AnyView? { AnyView(LanSettings(model: model)) }

    func handle(_ action: ModuleAction) {
        if action == .cardButton("openDir") { model.openDir() }
    }
}

struct LanCfgUI: Codable {
    var port: Int?
    var portRandom: Bool?
    var dir: String?
}

@MainActor
@Observable
final class LanModel {
    private(set) var info = LanInfo()
    private(set) var logs: [LanLog] = []
    private(set) var cfg = LanCfgUI()
    private(set) var busy = false
    @ObservationIgnored let ctx: ModuleContext

    init(ctx: ModuleContext) {
        self.ctx = ctx
        readCfg()
        ctx.on("settingsChanged") { [weak self] _ in self?.readCfg() }
        for ev in ["changed", "up", "wake"] { ctx.on(ev) { [weak self] _ in self?.load() } }
        load()
    }

    private func readCfg() { cfg = ctx.settings(as: LanCfgUI.self) ?? LanCfgUI() }

    func load() {
        Task { if let i: LanInfo = try? await ctx.call("lan.status") { info = i } }
    }

    func toggle(_ on: Bool) {
        busy = true
        Task {
            if let i: LanInfo = try? await ctx.call(on ? "lan.start" : "lan.stop") { info = i }
            busy = false
        }
    }

    func loadLogs() {
        Task { if let l: [LanLog] = try? await ctx.call("lan.logs") { logs = l.reversed() } }
    }

    func clearLogs() {
        Task {
            try? await ctx.send("lan.clearLogs")
            logs = []
        }
    }

    func openDir() {
        Task {
            if let p: String = try? await ctx.call("lan.shareDir") {
                try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
                ctx.openURL(URL(fileURLWithPath: p))
            }
        }
    }

    func pickDir() {
        Task {
            if let url = await ctx.pickFolder(prompt: "设为共享目录") {
                try? ctx.patchSettings(LanCfgUI(dir: url.path))
                readCfg()
                restartIfRunning()
            }
        }
    }

    func patch(_ c: LanCfgUI) {
        try? ctx.patchSettings(c)
        readCfg()
        restartIfRunning()
    }

    /// 端口/目录改了:正在分享就按新配置重启
    private func restartIfRunning() {
        guard info.running else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(200))  // 等设置广播到逻辑进程
            toggle(true)
        }
    }
}

/// 二维码(CoreImage 原生生成,取代 0.4.x 的 qrcode crate + SVG)
func qrImage(_ text: String) -> NSImage? {
    let f = CIFilter.qrCodeGenerator()
    f.message = Data(text.utf8)
    f.correctionLevel = "M"
    guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
    let rep = NSCIImageRep(ciImage: out)
    let img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img
}

struct LanCard: View {
    let model: LanModel
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("文件共享").font(.system(size: 12.5, weight: .semibold))
                    Text(model.info.running ? "同一 WiFi 扫码即可访问" : "开启后同一 WiFi 可访问").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text2)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Toggle("", isOn: Binding(get: { model.info.running }, set: { model.toggle($0) })).toggleStyle(.switch).labelsHidden()
                    .disabled(model.busy)
            }
            if let err = model.info.error {
                PBoxLabel(err, icon: "exclamationmark.triangle", size: 14).font(.system(size: 11)).foregroundStyle(.orange)
            }
            if model.info.running {
                HStack(alignment: .top, spacing: 12) {
                    if let img = qrImage(model.info.url) {
                        Image(nsImage: img).interpolation(.none).resizable().frame(width: 96, height: 96)
                            .padding(5).background(RoundedRectangle(cornerRadius: 8).fill(.white))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.info.url).font(.system(size: 12, weight: .medium).monospaced()).textSelection(.enabled).lineLimit(2)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.info.url, forType: .string)
                            copied = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.2))
                                copied = false
                            }
                        } label: {
                            PBoxLabel(copied ? "已复制" : "复制链接", icon: copied ? "checkmark" : "doc.on.doc", size: 14)
                        }
                        .controlSize(.small)
                        Text("手机扫码或浏览器打开").font(.system(size: 10.5)).foregroundStyle(PBoxTheme.text3)
                    }
                }
            }
        }
    }
}

struct LanSettings: View {
    let model: LanModel
    @State private var portDraft = ""

    var body: some View {
        PBoxSettingsGroup {
            PBoxSettingRow("随机端口", "每次开启分享由系统分配一个空闲端口") {
                Toggle("", isOn: Binding(get: { model.cfg.portRandom ?? false }, set: { model.patch(LanCfgUI(portRandom: $0)) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            if !(model.cfg.portRandom ?? false) {
                Divider()
                PBoxSettingRow("HTTP 端口", "同一 WiFi 下用浏览器打开(1024–65535)") {
                    TextField("8787", text: $portDraft)
                        .textFieldStyle(.roundedBorder).frame(width: 80)
                        .onSubmit {
                            if let p = Int(portDraft), (1024...65535).contains(p) { model.patch(LanCfgUI(port: p)) }
                            portDraft = String(model.cfg.port ?? 8787)
                        }
                        .onAppear { portDraft = String(model.cfg.port ?? 8787) }
                }
            }
            Divider()
            PBoxSettingRow("共享目录", (model.cfg.dir ?? "").isEmpty ? "App 默认目录" : model.cfg.dir!) {
                HStack {
                    Button("选择…") { model.pickDir() }
                    if !(model.cfg.dir ?? "").isEmpty { Button("恢复默认") { model.patch(LanCfgUI(dir: "")) } }
                }
                .controlSize(.small)
            }
        }
        PBoxSettingsGroup {
            HStack {
                Text("访问日志").font(.system(size: 13, weight: .medium))
                Text("每次重新开启分享会清空").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                Spacer()
                Button { model.loadLogs() } label: { PBoxIcon("arrow.clockwise", size: 16) }.buttonStyle(.borderless)
                Button("清空") { model.clearLogs() }.controlSize(.small).disabled(model.logs.isEmpty)
            }
            if model.logs.isEmpty {
                Text("暂无记录").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
            } else {
                ForEach(Array(model.logs.prefix(100).enumerated()), id: \.offset) { _, l in
                    HStack {
                        Text(l.time).monospacedDigit().foregroundStyle(PBoxTheme.text2)
                        Text(l.kind).foregroundStyle(l.kind == "下载" ? Color.accentColor : .secondary)
                        Text(l.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(l.ip).monospacedDigit().foregroundStyle(PBoxTheme.text2)
                    }
                    .font(.system(size: 11))
                }
            }
        }
        .task { model.loadLogs() }
    }
}
