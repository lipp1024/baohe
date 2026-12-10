import AppKit
import SwiftUI

public extension View {
    /// 盖住整个所在窗口(面板)的居中对话框:暗色遮罩 + 居中内容,点遮罩 / Esc 关闭。
    /// 0.4.x 抽签结果就是这种「整面板居中」样式;popover 只能锚在某个视图边上,位置不对。
    /// 实现为宿主窗口的子窗口:随面板移动;面板「失焦即收起」会忽略自己的子窗口(lessons #29)。
    func pboxDialog<C: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> C) -> some View {
        background(DialogAnchor(isPresented: isPresented, content: { AnyView(content()) }))
    }
}

private struct DialogAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let content: () -> AnyView

    func makeCoordinator() -> DialogCoordinator { DialogCoordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ v: NSView, context: Context) {
        let c = context.coordinator
        c.dismiss = { isPresented = false }
        if isPresented {
            let build = content
            // 第一次布局时视图可能还没进窗口,下一拍再挂
            DispatchQueue.main.async { if let w = v.window { c.show(over: w, content: build()) } }
        } else {
            c.close()
        }
    }

    static func dismantleNSView(_ v: NSView, coordinator: DialogCoordinator) { coordinator.close() }
}

@MainActor
final class DialogCoordinator {
    var dismiss: () -> Void = {}
    private var panel: DialogPanel?
    private var hosting: NSHostingView<DialogChrome>?

    func show(over host: NSWindow, content: AnyView) {
        let chrome = DialogChrome(content: content, radius: 13) { [weak self] in self?.dismiss() }
        if let hosting {
            hosting.rootView = chrome
            return
        }
        let p = DialogPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = host.level
        p.collectionBehavior = host.collectionBehavior
        p.onCancel = { [weak self] in self?.dismiss() }
        let h = NSHostingView(rootView: chrome)
        p.contentView = h
        host.addChildWindow(p, ordered: .above)
        p.setFrame(host.frame, display: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
        hosting = h
    }

    func close() {
        guard let p = panel else { return }
        p.parent?.removeChildWindow(p)
        p.orderOut(nil)
        panel = nil
        hosting = nil
    }
}

final class DialogPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// 遮罩 + 卡片外观(0.4.x .fdlg:浮层底色、16 圆角、大阴影、弹入动画)
struct DialogChrome: View {
    let content: AnyView
    let radius: CGFloat
    let onDismiss: () -> Void
    @State private var shown = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.black.opacity(shown ? 0.28 : 0))
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)
            content
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PBoxTheme.popBG))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.4), radius: 24, y: 16)
                .scaleEffect(shown ? 1 : 0.94)
                .offset(y: shown ? 0 : 12)
                .opacity(shown ? 1 : 0)
        }
        .onAppear { withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) { shown = true } }
    }
}
