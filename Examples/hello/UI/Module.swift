import AppKit
import Observation
import PBoxKit
import SwiftUI

// 示例模块 · 界面(编译成 PBoxMod_hello.bundle,由壳在自己进程里装载)。
//
// - 入口类必须叫 Module、继承 NSObject、实现 PBoxModuleUI(Info.plist 的 NSPrincipalClass 指向它);
// - 访问壳的唯一入口是 ModuleContext(ctx):调自己的逻辑进程、订阅事件、读写自己的设置、开窗口……
// - 卡片 / 设置页 / 窗口共享同一个 @Observable 模型。

@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: HelloModel

    init(context: ModuleContext) {
        model = HelloModel(ctx: context)
        super.init()
    }

    /// 面板卡片的内容(外框、标题、头部按钮由壳画)
    func makeCard() -> AnyView? { AnyView(HelloCard(model: model)) }

    /// 设置页内容(壳提供标题和外框)
    func makeSettings() -> AnyView? { AnyView(HelloSettingsView(model: model)) }

    /// 卡片头部按钮(manifest panel.card.actions,handler 默认 event)与快捷键(handler = ui:<动作>)
    func handle(_ action: ModuleAction) {
        switch action {
        case .cardButton("reset"): model.reset()
        case .hotkey("add"): model.add()
        default: break
        }
    }
}

@MainActor
@Observable
final class HelloModel {
    private(set) var state: HelloState?
    var greetingDraft = ""
    @ObservationIgnored let ctx: ModuleContext

    init(ctx: ModuleContext) {
        self.ctx = ctx
        greetingDraft = ctx.settings(as: HelloSettings.self)?.greeting ?? ""
        // 卡片三件套:up(进程就绪/重启)、wake(系统唤醒)、自己进程 emit 的 changed —— 都重拉
        for event in ["up", "wake", "changed"] {
            ctx.on(event) { [weak self] _ in self?.load() }
        }
        load()
    }

    func load() {
        // 进程还在握手时 ctx.call 会自动排队等待,不用自己重试
        Task { if let s: HelloState = try? await ctx.call("hello.get") { state = s } }
    }

    func add() {
        Task { if let s: HelloState = try? await ctx.call("hello.add", AddParams(by: 1)) { state = s } }
    }

    func reset() {
        Task {
            if let s: HelloState = try? await ctx.call("hello.reset") { state = s }
            ctx.toast("已清零")
        }
    }

    /// 写设置:浅合并到 moduleSettings.hello,壳随后给逻辑进程发 mod.settingsChanged
    func saveGreeting() {
        try? ctx.patchSettings(HelloSettings(greeting: greetingDraft.trimmingCharacters(in: .whitespaces)))
    }
}

struct HelloCard: View {
    let model: HelloModel

    var body: some View {
        if let s = model.state {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.greeting).font(.system(size: 13, weight: .semibold))
                    // 数字用 String(...),否则 SwiftUI 会按本地化加千分位
                    Text("已点击 \(String(s.count)) 次").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                }
                Spacer()
                Button(action: model.add) {
                    PBoxLabel("计数", icon: "plus", size: 13)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(PBoxTheme.chip))
                }
                .buttonStyle(PBoxPressStyle())
            }
        } else {
            PBoxPlaceholder("连接中…")  // 体面的空态:进程没起来时不要空白
        }
    }
}

struct HelloSettingsView: View {
    @Bindable var model: HelloModel

    var body: some View {
        PBoxSettingsGroup {
            PBoxSettingRow("问候语", "显示在卡片上;留空用「\(defaultGreeting)」") {
                TextField(defaultGreeting, text: $model.greetingDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit(model.saveGreeting)
            }
        }
        Text("回车保存。快捷键在「设置 → 快捷键」里绑定;菜单栏文字在「设置 → 外观」里选择「示例计数」。")
            .font(.system(size: 11))
            .foregroundStyle(PBoxTheme.text2)
    }
}
