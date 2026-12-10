import AppKit
import PBoxKit
import SwiftUI
import VisionKit

// 钉图 / 截图覆盖层共用的两个浮层(数值照搬 0.4.x Screenshot.svelte / Capture.svelte 的 .sel-pop / .swatch):
// - 选中文字 → 「复制 | 翻译」气泡(翻译引擎见截图设置:系统翻译 / AI 模型)
// - 取色 → 色块 + 可点的 HEX / RGB 复制按钮
// 文字层用系统 Live Text(VisionKit ImageAnalysisOverlayView),取代 0.4.x 逐字 span 的自制方案。

/// 0.4.x 浮层底色 rgba(40,40,42,.96) + 0.5 白 12% 描边 + 圆角 9 + 阴影
private struct PopChrome: ViewModifier {
    var radius: CGFloat = 9
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius).fill(Color(red: 40 / 255, green: 40 / 255, blue: 42 / 255).opacity(0.96)))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.4), radius: 9, y: 6)
            .padding(12)  // 给阴影留位(宿主视图透明)
            .environment(\.colorScheme, .dark)
    }
}

/// 浮层上的按钮:悬停白 14% 底
private struct PopButton<L: View>: View {
    var disabled = false
    var radius: CGFloat = 6
    let action: () -> Void
    @ViewBuilder let label: () -> L
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            label()
                .background(RoundedRectangle(cornerRadius: radius).fill(hover && !disabled ? Color.white.opacity(0.14) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover { hover = $0 }
    }
}

// MARK: - 取色色块

struct PickedColor: Equatable {
    var r: Int
    var g: Int
    var b: Int
    var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
    var rgb: String { "rgb(\(r), \(g), \(b))" }
    var color: Color { Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255) }
}

/// .swatch:30×30 色块(圆角 6、白 25% 描边)+ HEX(12 半粗等宽)/ RGB(11 常规 #c8c8cc)两个可点按钮
struct ColorSwatchView: View {
    let c: PickedColor
    let copy: (String, String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6).fill(c.color)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                PopButton(radius: 4, action: { copy(c.hex, "已复制 \(c.hex)") }) {
                    Text(verbatim: c.hex).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                }
                .help("复制 HEX")
                PopButton(radius: 4, action: { copy(c.rgb, "已复制 RGB") }) {
                    Text(verbatim: "\(c.r), \(c.g), \(c.b)").font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(red: 200 / 255, green: 200 / 255, blue: 204 / 255))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                }
                .help("复制 RGB")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .modifier(PopChrome())
    }
}

// MARK: - 选中文字气泡

/// .sel-pop:「⧉ 复制 | 翻译」;翻译后显示译文(可选中、最高 80)+ 蓝色「复制译文」
struct SelectionBubbleView: View {
    let translated: String?
    let translating: Bool
    let copy: () -> Void
    let translate: () -> Void
    let copyTranslation: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            if let t = translated {
                VStack(alignment: .leading, spacing: 2) {
                    // 译文定宽 216 折行;长文(约 4 行以上)限高 80 可滚动(0.4.x .tr max-height:80)
                    let body = Text(t).font(.system(size: 12)).foregroundStyle(.white).textSelection(.enabled)
                        .frame(width: 216, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                    if t.count > 72 {
                        ScrollView { body }.frame(width: 232, height: 80)
                    } else {
                        body
                    }
                    PopButton(action: copyTranslation) {
                        Text("复制译文").font(.system(size: 12, weight: .medium)).foregroundStyle(Color(red: 10 / 255, green: 132 / 255, blue: 1))
                            .fixedSize()
                            .padding(.horizontal, 11).padding(.vertical, 5)
                    }
                }
            } else {
                PopButton(action: copy) {
                    HStack(spacing: 4) {
                        PBoxIcon("copy", size: 13)
                        Text("复制")
                    }
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .fixedSize()
                    .padding(.horizontal, 11).padding(.vertical, 5)
                }
                Rectangle().fill(Color.white.opacity(0.18)).frame(width: 0.5, height: 16)
                PopButton(disabled: translating, action: translate) {
                    Text(translating ? "翻译中…" : "翻译").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 11).padding(.vertical, 5)
                }
                .help("翻译(中文译成英文,其他译成中文)")
            }
        }
        .padding(4)
        .modifier(PopChrome())
    }
}

// MARK: - 浮层宿主(放在不裁剪的容器视图里,按锚点定位并夹在容器内)

@MainActor
final class PopHost<V: View> {
    private(set) var host: NSHostingView<V>?
    private weak var container: NSView?
    private var anchor: CGPoint = .zero
    private var above = true

    var isShown: Bool { host?.superview != nil }

    /// anchor:容器坐标;above = 放在锚点上方(气泡),否则右下(色块,0.4.x +16/+16)
    func show(_ view: V, in container: NSView, at anchor: CGPoint, above: Bool) {
        self.container = container
        self.anchor = anchor
        self.above = above
        if let h = host, h.superview === container {
            h.rootView = view
        } else {
            host?.removeFromSuperview()
            let h = NSHostingView(rootView: view)
            container.addSubview(h)
            host = h
        }
        place()
    }

    func update(_ view: V) {
        guard let h = host, h.superview != nil else { return }
        h.rootView = view
        place()
    }

    func hide() {
        host?.removeFromSuperview()
        host = nil
    }

    private func place() {
        guard let h = host, let c = container else { return }
        let s = h.fittingSize
        let b = c.bounds
        let pad: CGFloat = 12  // PopChrome 的阴影边距
        var x: CGFloat, y: CGFloat
        if above {
            x = anchor.x - s.width / 2
            y = c.isFlipped ? anchor.y - 14 - s.height + pad : anchor.y + 14 - pad
        } else {
            x = anchor.x + 16 - pad
            y = c.isFlipped ? anchor.y + 16 - pad : anchor.y - 16 - s.height + pad
        }
        x = min(max(x, b.minX - pad + 4), b.maxX - s.width + pad - 4)
        y = min(max(y, b.minY - pad + 4), b.maxY - s.height + pad - 4)
        h.frame = CGRect(x: x, y: y, width: s.width, height: s.height)
    }
}

/// 取色色块宿主
@MainActor
final class SwatchPresenter {
    private let pop = PopHost<ColorSwatchView>()
    private(set) var current: PickedColor?
    var onCopy: ((String, String) -> Void)?

    var isShown: Bool { pop.isShown }

    func show(_ c: PickedColor, in container: NSView, at p: CGPoint) {
        current = c
        pop.show(ColorSwatchView(c: c) { [weak self] v, label in self?.onCopy?(v, label) }, in: container, at: p, above: false)
    }

    func hide() {
        current = nil
        pop.hide()
    }
}

// MARK: - Live Text 文字层

/// 包一层 ImageAnalysisOverlayView:
/// - 只在点到文字/可交互项(或已有选区时)才吃鼠标,别处穿透给下层(覆盖层调选区 / 钉图拖窗口)
/// - 选区变化 → 松开鼠标后在鼠标处上方弹「复制 | 翻译」气泡
@MainActor
final class LiveTextLayer: NSView, ImageAnalysisOverlayViewDelegate {
    let live = ImageAnalysisOverlayView()
    private weak var model: ShotModel?
    /// 气泡放进这个容器(不裁剪);nil = 自己
    weak var bubbleContainer: NSView?
    private let bubble = PopHost<SelectionBubbleView>()
    private var bubbleText = ""
    private var translated: String?
    private var translating = false
    private var analysisTask: Task<Void, Never>?
    private var waitTask: Task<Void, Never>?
    private var gen = 0
    /// 最近一次分析出的全文(自检用)
    var recognizedText: String { live.analysis?.transcript ?? "" }
    var hasActiveTextSelection: Bool { live.hasActiveTextSelection }

    init(model: ShotModel) {
        self.model = model
        super.init(frame: .zero)
        live.preferredInteractionTypes = .automatic
        live.delegate = self
        live.autoresizingMask = [.width, .height]
        addSubview(live)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        live.frame = bounds
    }

    override var isHidden: Bool {
        didSet { if isHidden { reset() } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        let p = live.convert(point, from: superview)
        guard live.hasActiveTextSelection || live.hasInteractiveItem(at: p) else { return nil }
        return super.hitTest(point)
    }

    /// 分析图片(250ms 去抖;换图/翻转/旋转后重跑)
    func analyze(_ img: CGImage) {
        analysisTask?.cancel()
        reset()
        live.analysis = nil
        guard ImageAnalyzer.isSupported else { return }
        analysisTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let cfg = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            guard let a = try? await ImageAnalyzer().analyze(img, orientation: .up, configuration: cfg), !Task.isCancelled else { return }
            live.analysis = a
        }
    }

    /// 自检:等分析完成
    func waitForAnalysis(timeout: Double = 6) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if live.analysis != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func reset() {
        if live.hasActiveTextSelection { live.resetSelection() }
        hideBubble()
    }

    // MARK: 气泡

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        gen += 1
        let g = gen
        waitTask?.cancel()
        guard overlayView.hasActiveTextSelection, !overlayView.selectedText.isEmpty else { return hideBubble() }
        // 拖选中途不弹,松开鼠标再在鼠标处弹(与 0.4.x mouseup 后弹出一致)
        waitTask = Task {
            while NSEvent.pressedMouseButtons & 1 != 0 {
                try? await Task.sleep(for: .milliseconds(40))
                if Task.isCancelled { return }
            }
            guard g == gen, live.hasActiveTextSelection, let win = window else { return }
            let text = live.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let mouse = win.convertPoint(fromScreen: NSEvent.mouseLocation)
            showBubble(text, at: mouse)
        }
    }

    /// 自检也直接调:anchor 是窗口坐标
    func showBubble(_ text: String, at windowPoint: CGPoint) {
        let c = bubbleContainer ?? self
        bubbleText = text
        translated = nil
        translating = false
        bubble.show(bubbleView(), in: c, at: c.convert(windowPoint, from: nil), above: true)
    }

    func hideBubble() {
        bubble.hide()
        translated = nil
        translating = false
    }

    var bubbleShown: Bool { bubble.isShown }

    #if DEBUG
        /// 自检:直接看译文态的样子(不走翻译引擎)
        func debugShowTranslated(_ t: String) {
            translated = t
            bubble.update(bubbleView())
        }
    #endif

    private func bubbleView() -> SelectionBubbleView {
        SelectionBubbleView(
            translated: translated, translating: translating,
            copy: { [weak self] in
                guard let self else { return }
                model?.copyText(bubbleText)
                ShotHUD.show("已复制文字")
                reset()
            },
            translate: { [weak self] in self?.translate() },
            copyTranslation: { [weak self] in
                guard let self else { return }
                model?.copyText(translated ?? "")
                ShotHUD.show("已复制译文")
                reset()
            })
    }

    private func translate() {
        guard let model, !translating else { return }
        translating = true
        bubble.update(bubbleView())
        let text = bubbleText
        Task {
            let t = await model.translate(text)
            guard bubble.isShown, bubbleText == text else { return }
            translating = false
            translated = t.ok ? t.text : "翻译失败\(t.message.map { ":\($0)" } ?? "")"
            bubble.update(bubbleView())
        }
    }
}
