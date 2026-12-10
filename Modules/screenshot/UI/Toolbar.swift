import AppKit
import Observation
import PBoxKit
import SwiftUI

/// 工具条按钮(id 与 0.4.x `moduleSettings.screenshot.tools` 的键相同,自定义显隐沿用)
enum ToolItem: String, CaseIterable, Sendable {
    case copy, dropper, qr, flip, rotate, mosaic, rect, arrow, text, undo, save, ocr, pin, done

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .dropper: "eyedropper"
        case .qr: "qrcode"
        case .flip: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        case .rotate: "rotate.right"
        case .mosaic: "checkerboard.rectangle"
        case .rect: "rectangle"
        case .arrow: "arrow.up.right"
        case .text: "textformat"
        case .undo: "arrow.uturn.backward"
        case .save: "square.and.arrow.down"
        case .ocr: "text.viewfinder"
        case .pin: "pin"
        case .done: "checkmark"
        }
    }

    var label: String {
        switch self {
        case .copy: "复制"
        case .dropper: "取色(松手复制 HEX,按住 ⌥ 复制 rgb)"
        case .qr: "二维码"
        case .flip: "水平镜像"
        case .rotate: "顺时针旋转"
        case .mosaic: "马赛克"
        case .rect: "矩形"
        case .arrow: "箭头"
        case .text: "文字"
        case .undo: "撤销 ⌘Z"
        case .save: "保存 ⌘S"
        case .ocr: "文字识别"
        case .pin: "钉在桌面"
        case .done: "完成并复制 ↩"
        }
    }

    /// 可在设置里自定义隐藏的(完成 / 钉图固定显示)
    static let customizable: [ToolItem] = [.copy, .dropper, .qr, .flip, .rotate, .mosaic, .rect, .arrow, .text, .undo, .save, .ocr]

    var tool: ShotTool? {
        switch self {
        case .dropper: .dropper
        case .mosaic: .mosaic
        case .rect: .rect
        case .arrow: .arrow
        case .text: .text
        default: nil
        }
    }
}

/// 覆盖层内联 / 钉图两种布局(与 0.4.x 顺序相同)
let inlineGroups: [[ToolItem]] = [[.dropper, .qr], [.flip], [.mosaic, .rect, .arrow, .text], [.ocr, .pin], [.undo, .save]]
let pinGroups: [[ToolItem]] = [[.copy, .dropper, .qr], [.flip, .rotate], [.mosaic, .rect, .arrow, .text], [.undo, .save], [.ocr]]

@MainActor
@Observable
final class ToolbarState {
    var tool: ShotTool = .none
    var canUndo = false
    var colorIndex = 0
    var fontSize: CGFloat = 24
    var codes: [BarCode]?
    var hidden: Set<String> = []

    func visible(_ item: ToolItem) -> Bool { !hidden.contains(item.rawValue) }
}

struct ShotToolbar: View {
    let state: ToolbarState
    let groups: [[ToolItem]]
    let action: (ToolItem) -> Void
    var onColor: (Int) -> Void = { _ in }
    var onSize: (CGFloat) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                let shown = groups.map { $0.filter(state.visible) }.filter { !$0.isEmpty }
                ForEach(Array(shown.enumerated()), id: \.offset) { gi, group in
                    if gi > 0 { Rectangle().fill(Color.white.opacity(0.18)).frame(width: 0.5, height: 17).padding(.horizontal, 3) }
                    ForEach(group, id: \.self) { item in button(item) }
                }
                Rectangle().fill(Color.white.opacity(0.18)).frame(width: 0.5, height: 17).padding(.horizontal, 3)
                button(.done)
            }
            .padding(4)
            .background(bar)
            if [ShotTool.text, .rect, .arrow].contains(state.tool) {
                HStack(spacing: 6) {
                    ForEach(Array(shotPalette.enumerated()), id: \.offset) { i, c in
                        Circle().fill(Color(nsColor: c.1)).frame(width: 15, height: 15)
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: state.colorIndex == i ? 2 : 0.5))
                            .onTapGesture { onColor(i) }
                            .help(c.0)
                    }
                    if state.tool == .text {
                        Picker("", selection: Binding(get: { Int(state.fontSize) }, set: { onSize(CGFloat($0)) })) {
                            ForEach(8...32, id: \.self) { Text("\($0) px").tag($0) }
                        }
                        .labelsHidden().frame(width: 76).controlSize(.small)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(bar)
            }
        }
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }

    private var bar: some View {
        RoundedRectangle(cornerRadius: 9).fill(Color(red: 32 / 255, green: 32 / 255, blue: 34 / 255))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.white.opacity(0.13), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.38), radius: 15, y: 12)
    }

    @ViewBuilder
    private func button(_ item: ToolItem) -> some View {
        let active = item.tool != nil && item.tool == state.tool
        let disabled = (item == .undo && !state.canUndo)
        ToolButton(item: item, active: active, disabled: disabled) { action(item) }
            .popover(
                isPresented: Binding(get: { item == .qr && state.codes != nil }, set: { if !$0 { state.codes = nil } }),
                arrowEdge: .bottom
            ) { QRList(codes: state.codes ?? []) }
    }
}

struct ToolButton: View {
    let item: ToolItem
    let active: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Group {
                // SF Symbol「textformat」在中文系统里会本地化成「格式」两个字,用 Georgia 粗体 T(0.4.x 同款)
                if item == .text { Text("T").font(.custom("Georgia-Bold", size: 15)) } else { PBoxIcon(item.symbol, size: 16) }
            }
                .font(.system(size: 13, weight: item == .done ? .bold : .regular))
                .foregroundStyle(item == .done ? Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255) : .white)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7).fill(
                        active ? Color(red: 10 / 255, green: 132 / 255, blue: 1).opacity(0.92) : Color.white.opacity(hover ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .onHover { hover = $0 }
        .help(item.label)
    }
}

struct QRList: View {
    let codes: [BarCode]
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if codes.isEmpty {
                Text("没有识别到二维码").font(.system(size: 12)).foregroundStyle(PBoxTheme.text2)
            }
            ForEach(codes, id: \.self) { c in
                HStack(spacing: 8) {
                    Text(c.value).font(.system(size: 12)).textSelection(.enabled).lineLimit(3).frame(maxWidth: 280, alignment: .leading)
                    Button(copied == c.value ? "已复制" : "复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c.value, forType: .string)
                        copied = c.value
                    }
                    .controlSize(.small)
                    if let u = URL(string: c.value), u.scheme?.hasPrefix("http") == true {
                        Button("打开") { NSWorkspace.shared.open(u) }.controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
    }
}
