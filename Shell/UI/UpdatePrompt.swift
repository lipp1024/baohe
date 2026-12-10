import AppKit
import PBoxKit
import SwiftUI

/// 壳的独立小窗(更新 / 模块更新 / 向导 / 布局器共用):固定尺寸、透明标题栏、居中到光标所在屏、复用同一窗口。
@MainActor
final class ShellWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let size: CGSize
    private let title: String
    private let screens: ScreenService
    private let makeView: () -> AnyView
    var onClose: () -> Void = {}

    init(title: String, size: CGSize, screens: ScreenService, makeView: @escaping () -> AnyView) {
        self.title = title
        self.size = size
        self.screens = screens
        self.makeView = makeView
    }

    var isVisible: Bool { window?.isVisible == true }
    var nsWindow: NSWindow? { window }

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.title = title
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.isMovableByWindowBackground = true
            w.delegate = self
            // 透明标题栏的区域也归内容(各视图自己留出红绿灯的位置,与 0.4.x Overlay 标题栏一致);
            // 不让 SwiftUI 按安全区把内容下推、也不让它反过来撑大窗口
            let host = NSHostingController(rootView: AnyView(makeView().ignoresSafeArea()))
            host.sizingOptions = []
            w.contentViewController = host
            w.setFrame(CGRect(origin: .zero, size: size), display: false)
            window = w
        }
        guard let window else { return }
        if !window.isVisible || window.screen == nil {
            let vf = screens.cursorScreen.visibleFrame
            window.setFrameOrigin(CGPoint(x: vf.midX - window.frame.width / 2, y: vf.midY - window.frame.height / 2 + 40))
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.performClose(nil) }

    func windowWillClose(_ notification: Notification) { onClose() }
}

/// 壳更新弹窗 640×430(样式照 0.4.x `UpdatePrompt.svelte`:左侧说明、右侧 190pt 操作栏)。
struct UpdatePromptView: View {
    let updates: UpdateService
    let close: () -> Void

    var body: some View {
        let info = updates.info
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                PBoxIcon("download", size: 18, stroke: 1.9)
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255), Color(red: 10 / 255, green: 132 / 255, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .shadow(color: PBoxTheme.accent.opacity(0.22), radius: 12, y: 10)
                Text("宝盒有新版本").font(.system(size: 24, weight: .bold)).padding(.top, 16).padding(.bottom, 8)
                HStack(spacing: 9) {
                    Text(info?.currentVersion.isEmpty == false ? info!.currentVersion : "当前版本")
                    PBoxIcon("arrow", size: 15)
                    Text(info?.latestVersion.isEmpty == false ? info!.latestVersion : "新版本").fontWeight(.semibold).foregroundStyle(.primary)
                }
                .font(.system(size: 13)).foregroundStyle(PBoxTheme.text2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        let releases = info?.releases ?? []
                        if releases.isEmpty {
                            Text("暂无更新说明").foregroundStyle(PBoxTheme.text3).padding(.vertical, 18)
                        }
                        ForEach(Array(releases.enumerated()), id: \.offset) { i, r in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text("v\(r.version)").font(.system(size: 13, weight: .bold))
                                    if r.mandatory { Chip("重要更新") }
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(r.lines, id: \.self) { line in
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text("•")
                                            Text(line).fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                                .font(.system(size: 13)).foregroundStyle(PBoxTheme.text2).lineSpacing(4)
                            }
                            .padding(.top, i == 0 ? 0 : 14).padding(.bottom, 15)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .top) { if i > 0 { Rectangle().fill(PBoxTheme.separator).frame(height: 1) } }
                        }
                    }
                    .padding(.trailing, 4)
                }
                .scrollIndicators(.never)
                .padding(.top, 22)
            }
            .padding(EdgeInsets(top: 30, leading: 30, bottom: 26, trailing: 30))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(alignment: .topLeading) {
                RadialGradient(colors: [PBoxTheme.accent.opacity(0.13), .clear], center: UnitPoint(x: 0.16, y: 0.08), startRadius: 0, endRadius: 220)
            }

            side(info)
                .frame(width: 190)
                .frame(maxHeight: .infinity)
                .background(PBoxTheme.chip.opacity(0.5))
                .overlay(alignment: .leading) { Rectangle().fill(PBoxTheme.separator).frame(width: 1) }
        }
        .frame(width: 640, height: 430)
        .background(.background)
    }

    private func side(_ info: UpdateInfo?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("建议现在更新").font(.system(size: 14, weight: .bold))
                Text(updates.canInstallInPlace ? "下载并校验后自动替换,宝盒会重新打开;你的设置和数据不受影响。" : "下载完成后会打开安装包,把宝盒拖进「应用程序」覆盖即可。")
                    .font(.system(size: 11)).foregroundStyle(PBoxTheme.text2).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if let size = info?.sizeBytes, size > 0 { Chip(PBoxFormat.bytes(Double(size))) }
                if info?.mandatory == true { Chip("必须更新") }
            }
            VStack(spacing: 12) {
                Button {
                    Task { await updates.install() }
                } label: {
                    HStack(spacing: 7) {
                        PBoxIcon(updates.busy ? "arrowDown" : "download", size: 16)
                        Text(primaryTitle)
                    }
                    .frame(maxWidth: .infinity).frame(height: 34)
                    .foregroundStyle(.white)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.accent))
                    .shadow(color: PBoxTheme.accent.opacity(0.22), radius: 10, y: 8)
                }
                .buttonStyle(.plain)
                .disabled(updates.busy || info?.packageUrl.isEmpty != false)
                .opacity(updates.busy || info?.packageUrl.isEmpty != false ? 0.45 : 1)
                if case .downloading(let p) = updates.phase, p >= 0 {
                    PBoxMeter(p, tint: PBoxTheme.accent)
                }
                Button(action: close) {
                    Text("稍后").frame(maxWidth: .infinity).frame(height: 34)
                        .foregroundStyle(PBoxTheme.text2)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.chip))
                }
                .buttonStyle(.plain)
                .disabled(updates.busy)
                .opacity(updates.busy ? 0.45 : 1)
                Text(statusText).font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
                    .multilineTextAlignment(.center).frame(minHeight: 17)
            }
            .font(.system(size: 13, weight: .semibold))
        }
        .padding(EdgeInsets(top: 28, leading: 20, bottom: 22, trailing: 20))
    }

    private var primaryTitle: String {
        switch updates.phase {
        case .downloading: "下载中"
        case .verifying: "校验中"
        case .installing: "正在安装"
        default: updates.canInstallInPlace ? "立即更新" : "下载更新"
        }
    }

    private var statusText: String {
        switch updates.phase {
        case .idle: ""
        case .downloading(let p): p >= 0 ? "正在下载… \(Int(p * 100))%" : "正在下载…"
        case .verifying: "正在校验安装包…"
        case .installing: "即将重新打开宝盒"
        case .failed(let m): m
        case .openedDMG: "安装包已打开,宝盒即将退出"
        }
    }
}

/// 小胶囊标签(0.4.x `.release span / .meta span`)
struct Chip: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(PBoxTheme.chip))
    }
}
