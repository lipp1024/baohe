# 宝盒模块开发指南

这份文档写给人，也写给 AI 编程助手：每个字段、每个接口都和源码一致。可直接运行的完整示例在 [`Examples/hello`](../Examples/hello)。

> **给 AI 的速读**
> 1. 一个模块 = `module.json` + UI bundle（`UI/`，在壳进程里加载，入口类 `Module: NSObject, PBoxModuleUI`）+ 逻辑进程（`Core/`，独立命令行程序，`ModuleRuntime.run`）+ 两边共用的类型（`Shared/`）。
> 2. UI 和逻辑进程之间只走 RPC：UI 用 `ctx.call("<id>.xxx", params)`，进程用 `Router.on("<id>.xxx")`；进程主动推送用 `host.emit("changed")`，UI 用 `ctx.on("changed")` 接。
> 3. 新建模块：`bash Tools/new_module.sh <id> "显示名"`（从 `Examples/hello` 复制、改名、注册进 `project.yml`），再 `bash Tools/dev.sh`，就能在「宝盒 Dev」里看到。
> 4. 要用壳的能力（通知、菜单栏文字等），先在 `capabilities` 里声明，否则调用返回 `-32001`。
> 5. 第 12 节「规矩」里的每一条都对应真实出过的 bug，写代码前先看一遍。

---

## 目录

1. [架构](#1-架构)
2. [五分钟上手](#2-五分钟上手)
3. [目录结构与命名](#3-目录结构与命名)
4. [module.json 清单](#4-modulejson-清单)
5. [逻辑进程（Core）](#5-逻辑进程core)
6. [界面（UI）](#6-界面ui)
7. [壳能力（capabilities）](#7-壳能力capabilities)
8. [设置](#8-设置)
9. [跨模块联动（services）](#9-跨模块联动services)
10. [菜单栏、快捷键、窗口](#10-菜单栏快捷键窗口)
11. [调试](#11-调试)
12. [规矩（必读）](#12-规矩必读)
13. [打包与分发](#13-打包与分发)
14. [常见问题](#14-常见问题)

---

## 1. 架构

```
┌──────────────────────── 宝盒进程（壳）────────────────────────┐
│ 菜单栏图标 · 面板 · 窗口 · 快捷键 · 设置 · 需要系统授权的能力   │
│                                                              │
│   ┌──────────── 模块 UI bundle（PBoxMod_<id>.bundle）──────┐  │
│   │ Module: PBoxModuleUI  →  卡片 / 小图标 / 设置页 / 窗口   │  │
│   │          │ ModuleContext（ctx）：访问壳的唯一入口        │  │
│   └──────────┼───────────────────────────────────────────┘  │
└──────────────┼───────────────────────────────────────────────┘
               │ NDJSON JSON-RPC 2.0（stdin/stdout，一行一帧）
┌──────────────┴──────── 模块逻辑进程（pbox-mod-<id>）─────────┐
│ ModuleRuntime.run { Router } · 业务逻辑 · 数据读写 · 后台任务   │
└───────────────────────────────────────────────────────────────┘
```

- **壳**只是容器：负责菜单栏、面板、窗口、快捷键，以及需要系统授权的能力（截屏、蓝牙、剪贴板），授权都记在宝盒名下。
- **逻辑进程**放业务逻辑。它是独立进程，崩溃了壳会自动重启它，不影响面板和其他模块。
- **UI bundle** 由壳用 `NSBundle` 装载进自己的进程，界面用 SwiftUI 写。它不直接碰壳的内部，一切经 `ModuleContext`，模块 id 在构造时就定死了，不能冒充别的模块。
- 两者共用 `Shared/` 里的 Codable 类型，这就是 RPC 的接口定义。

一个模块也可以只有其中一半：没有 `process` 就是纯界面模块，没有 `ui` 就是纯后台模块。

## 2. 五分钟上手

```bash
bash Tools/new_module.sh demo "演示"    # 生成 Modules/demo 并注册进 project.yml
bash Tools/dev.sh                       # 编译全部并启动「宝盒 Dev」
```

点菜单栏的「宝盒 Dev」，面板里就有「演示」的卡片了。之后改 `Modules/demo` 下的代码，重新跑 `dev.sh` 就能看到效果；Debug 版直接从 `Modules/` 和编译产物加载模块，不用打包安装。

`new_module.sh` 做了这几件事，想手动做也可以照着来：

1. 把 `Examples/hello` 复制到 `Modules/<id>`，把所有 `hello`（清单 id、RPC 方法前缀、设置键、菜单栏 mode、产物名）换成新 id。
2. 在 `project.yml` 的 `targets:` 里加两个模板实例，并加进 `schemes.Baohe.build.targets`：

```yaml
targets:
  PBoxMod_demo:
    templates: [ModuleUI]
    templateAttributes: { moduleId: demo }
  pbox-mod-demo:
    templates: [ModuleCore]
    templateAttributes: { moduleId: demo }

schemes:
  Baohe:
    build:
      targets:
        PBoxMod_demo: all
        pbox-mod-demo: all
```

> **内置还是不内置**：再把 `PBoxMod_<id>`（`copy: { destination: plugins }`）和 `pbox-mod-<id>`（`copy: { destination: wrapper, subpath: Contents/Helpers }`）加进 `Baohe` target 的 `dependencies`，它就成了**内置模块**，打进正式 App，照着已有模块抄即可。自己的第三方模块不需要内置：Debug 版能发现就够开发了，分发时打成 `.pboxmod` 包（第 13 节）。

## 3. 目录结构与命名

```
Modules/<id>/
├── module.json          模块清单
├── Core/main.swift      逻辑进程 → 产物 pbox-mod-<id>
├── UI/Module.swift      界面 → 产物 PBoxMod_<id>.bundle，入口类必须叫 Module
└── Shared/*.swift       两边共用的类型（可选，两个 target 都会编进去）
```

| 东西 | 规则 |
|---|---|
| 模块 id | 小写字母开头，只含小写字母和数字，最长 64。壳也接受 `-` 和 `_`，但 id 会拼进 Swift 模块名 `PBoxMod_<id>`，带 `-` 编不过，所以**只用字母数字**。 |
| RPC 方法名 | 建议 `<id>.<动作>`，如 `hello.get`。`mod.*` 和 `host.*` 是保留前缀。 |
| 事件名 | 随意，惯例用 `changed` 表示「数据变了，请重拉」。 |
| 数据目录 | `~/Library/Application Support/<bundle id>/modules/<id>/`，进程用 `ctx.dataDirectory`，UI 用 `ctx.dataDirectory`，同一个目录。 |
| 设置 | `settings.json` 的 `moduleSettings.<id>` 对象（第 8 节）。 |
| 快捷键键名 | `<id>.<action>`，存在 `settings.json` 的 `hotkeys` 里。 |
| 日志 | 进程的 stderr 写到 `~/Library/Logs/<bundle id>/modules/<id>.log`。 |

Debug 版的 bundle id 是 `app.baohe.desktop.dev`，正式版是 `app.baohe.desktop`，两者数据完全分开。

## 4. module.json 清单

解码很宽容：缺的字段都有默认值，多出来的字段会被忽略。完整字段：

```jsonc
{
  "schema": 2,                         // 固定 2
  "id": "hello",                       // 必填，见第 3 节
  "name": "示例模块",                   // 显示名
  "hint": "计数器 · 模块开发示例",        // 一句话副标题
  "symbol": "sparkles",                // 图标：PBoxKit 内置图标名，或任意 SF Symbol 名
  "tint": "#ff9f0a",                   // 主题色
  "version": "1.0.0",                  // 必填，语义化版本
  "minShell": "1.0.0",                 // 需要的最低宝盒版本
  "process": { "exec": "bin/pbox-mod-hello", "keepAlive": true, "rpc": 1 },
  "ui": { "bundle": "UI/PBoxMod_hello.bundle", "kitMin": "1.0", "rpc": 1 },
  "capabilities": ["notification", "tray.push"],
  "panel": {
    "card": {
      "defaultVisible": true,
      "actions": [{ "id": "reset", "symbol": "undo", "label": "清零" }]
    },
    "widget": {}
  },
  "windows": [],
  "hotkeys": [{ "action": "add", "default": "", "label": "计数 +1", "handler": "ui:add" }],
  "traySource": { "mode": "hello", "label": "示例计数" },
  "settings": { "page": true, "secretKeys": [] },
  "services": { "provides": [{ "method": "hello.add", "label": "计数 +N" }], "uses": [] },
  "defaultDisplay": "card",
  "permissions": ["notifications"],
  "category": "示例",
  "description": "模块市场里的详细介绍"
}
```

| 字段 | 默认 | 说明 |
|---|---|---|
| `process.exec` | — | 包内相对路径，固定写 `bin/pbox-mod-<id>` |
| `process.keepAlive` | `true` | 进程退出后自动重启 |
| `process.rpc` / `ui.rpc` | `1` | 协议版本；两边相同时才允许单独热更进程 |
| `ui.bundle` | — | 固定写 `UI/PBoxMod_<id>.bundle` |
| `ui.kitMin` | `"1.0"` | 需要的最低 PBoxKit 版本 |
| `capabilities` | `[]` | 要用的壳能力，见第 7 节 |
| `panel.card` | 无 | 有它才在面板里出卡片 |
| `panel.card.defaultVisible` | `true` | 首次安装时卡片是否显示 |
| `panel.card.actions` | `[]` | 卡片头部按钮，最多 3 个，见下表 |
| `panel.widget` | 无 | 写 `{}` 表示提供顶栏小图标（`makeWidget`） |
| `windows` | `[]` | 独立窗口，见第 10 节 |
| `hotkeys` | `[]` | 全局快捷键，见第 10 节 |
| `traySource` | 无 | 菜单栏文字/图标的来源；写法二选一：`{mode,label}` 或 `{modes:[{mode,label},…]}` |
| `settings.page` | `true` | 是否在设置窗口侧栏出现本模块的设置页（还需要 UI 实现 `makeSettings`） |
| `settings.secretKeys` | `[]` | 本模块设置里的敏感键，出壳前脱敏，见第 8 节 |
| `services` | 空 | 跨模块联动，见第 9 节 |
| `defaultDisplay` | `"card"` | 首次安装默认怎么展示：`card` / `hotkey` 等，只影响初始布局 |
| `permissions` | `[]` | 展示给用户看的权限说明（如 `notifications`、`bluetooth`），不做强制 |
| `category` | `""` | 市场分类 |
| `dev` | `false` | 打包脚本 `--dev` 时自动写入，不要手写 |

卡片头部按钮（`panel.card.actions[]`）：

| 字段 | 说明 |
|---|---|
| `id` | 按钮 id |
| `symbol` / `onSymbol` | 图标 / 开启态图标 |
| `label` / `onLabel` | 悬停提示 / 开启态提示 |
| `handler` | `event`（默认）：调 UI 的 `handle(.cardButton(id))`，同时发 `cardAction` 事件<br>`toggle:<设置键>`：壳直接翻转 `moduleSettings.<id>.<设置键>` 这个布尔值，并按它显示开关态<br>`win:<窗口名>`：显示/隐藏该窗口 |
| `showWhen` | 填一个设置键：该键为真时才显示按钮 |

## 5. 逻辑进程（Core）

### 5.1 骨架

```swift
import Foundation
import PBoxModuleRuntime
import PBoxProto

ModuleRuntime.run(id: "hello", version: "1.0.0") { ctx in
    // 到这里时握手已完成
    let store = Store(dir: ctx.dataDirectory)

    var r = Router()
    r.on("hello.get") { _, _ in try JSONValue(encoding: await store.state) }
    r.on("hello.add", params: AddParams.self) { p, host in
        let s = try await store.add(p.by)
        host.emit("changed")
        return s
    }
    r.on("mod.settingsChanged") { settings, _ in .null }
    r.on("mod.wake") { _, _ in .null }
    return r
}
```

`ModuleRuntime.run` 永不返回。它负责握手、读写帧、按方法名分发；父进程（宝盒）消失、stdin 关闭或收到 `mod.shutdown` 时自动退出，不留孤儿进程。

`ctx`（`ModuleRuntime.Context`）：

| 成员 | 说明 |
|---|---|
| `ctx.hello.shellVersion` | 宝盒版本 |
| `ctx.hello.dataDir` / `ctx.dataDirectory` | 本模块数据目录（壳保证已存在） |
| `ctx.hello.settings` | 整份设置的**脱敏**快照（`JSONValue`），自己的设置在 `["moduleSettings"]?["<id>"]` |
| `ctx.hello.appearance` | `system` / `light` / `dark` |
| `ctx.host` | `HostLink`，调壳能力、发事件 |

### 5.2 Router

```swift
// 原始版：参数和返回值都是 JSONValue
r.on("x.raw") { params, host in
    let n = params["n"]?.intValue ?? 0
    return .int(n * 2)
}

// Codable 便捷版：参数解析失败自动回 invalidParams（-32602）
r.on("x.typed", params: AddParams.self) { p, host in
    try await doSomething(p)     // 返回任意 Encodable
}
```

- 每个请求在独立 `Task` 里处理，可能并发，共享状态用 `actor` 保护。
- handler 抛出 `RPCError(code, message)` 会原样回给调用方，其他错误映射为 `-32603`。
- 没注册的方法回 `-32601`。

`JSONValue` 常用法：`v["key"]`、`v[0]`、`.stringValue`、`.intValue`、`.doubleValue`、`.boolValue`、`try v.decode(T.self)`、`try JSONValue(encoding: x)`。整数保持整数，不会变成 `1.0`。

### 5.3 HostLink（`host`）

| 方法 | 说明 | 需要的能力 |
|---|---|---|
| `host.emit(event, payload)` | 推事件给本模块 UI（UI 用 `ctx.on(event)` 接） | — |
| `host.log(message)` | 写日志（stderr → 模块日志文件） | — |
| `await host.notify(title:body:)` | 系统通知 | `notification` |
| `host.trayText(mode:, text)` | 推菜单栏文字（最多 24 字） | `tray.push` |
| `host.trayIcon(mode:rgba:width:height:key:template:)` | 推菜单栏自绘图标（RGBA，按 2x 绘制；`key` 不变壳就不重绘） | `tray.push` |
| `try await host.service(target, method, payload)` | 调别的模块（第 9 节） | `services.uses` |
| `try await host.call(method, params, timeout:)` | 调任意 `host.*` 方法（下表） | 视方法而定 |

`host.call` 可用的壳方法：

| 方法 | 参数 → 返回 | 能力 |
|---|---|---|
| `host.notify` | `{title, body}` | `notification` |
| `host.tray.push` | `{mode, text}` 或 `{mode, icon:{rgba(base64), w, h, key, template}}` | `tray.push`，且 `mode` 必须属于本模块 `traySource` |
| `host.window.show` / `.hide` / `.toggle` | `{name}`，窗口必须在 manifest 声明 | — |
| `host.service.call` | `{target, method, payload}` | `services.uses` |
| `host.ai.config` | → `{providers:[{id,name,baseUrl,apiKey,flavor,models,defaultModel}], defaultProvider}`（真实 key） | `ai.config` |
| `host.ble.batteries` | → 蓝牙外设电量列表 | `ble.battery` |
| `host.hid.logitechBatteries` | → 罗技 HID++ 设备电量 | `hid.logitech` |
| `host.pasteboard.write` | `{kind: "text"/"image"/"file", text?, path?, record?}` | `pasteboard.write` |
| `host.pasteboard.pasteInto` | 把剪贴板内容粘贴到之前的前台 App | `pasteboard.pasteInto` |

### 5.4 壳发给进程的通知

这些是通知（没有 id），handler 的返回值会被忽略，返回 `.null` 即可：

| 方法 | 何时 | 参数 |
|---|---|---|
| `mod.settingsChanged` | 任何设置变化后 | 整份脱敏设置 |
| `mod.wake` | 系统唤醒、屏幕变化 | `null` |
| `pb.changed` | 系统剪贴板变化（需 `pasteboard.watch`；本模块设置 `paused` 为真时不发） | 内容描述，图片走临时文件路径 |
| `mod.shutdown` | 壳要求退出（运行时自动处理） | — |

快捷键 `handler` 为 `module:<方法>` 时，按下快捷键壳会调用进程的 `<方法>`（参数 `null`，返回值忽略）。

### 5.5 协议细节（一般用不到）

- 帧格式：JSON-RPC 2.0，一行一帧，UTF-8，单帧上限 8 MB。大数据（图片、文件）**传路径不传字节**。
- 启动后进程先发 `host.hello {module, version, proto: 1}`，壳回 `{shellVersion, dataDir, settings, appearance, extras}`。握手完成前到达的请求会排队，不会丢。
- 默认超时：进程调壳 10 秒；UI 调进程由壳控制（等进程就绪最多 8 秒）；跨模块调用 30 秒。

错误码：

| 码 | 含义 |
|---|---|
| `-32601` | 方法不存在 |
| `-32602` | 参数无法解析 |
| `-32603` | 内部错误 |
| `-32001` | 调用了未在 `capabilities` 声明的能力 |
| `-32002` | 目标模块未运行 / 已崩溃 / 已停用 |
| `-32003` | 超时 |
| `-32004` | 联动调用未在 `services.uses` / `provides` 声明 |
| `-32005` | 对端进程退出，等待中的调用被取消 |

### 5.6 持久化

```swift
try atomicWrite(data, to: ctx.dataDirectory.appendingPathComponent("state.json"))
```

`atomicWrite` 先写同目录临时文件、`fsync` 再 `rename`，断电、崩溃、磁盘满都不会留下半截 JSON。**所有持久化都用它。**

## 6. 界面（UI）

### 6.1 入口类

```swift
import PBoxKit
import SwiftUI

@MainActor
final class Module: NSObject, PBoxModuleUI {
    let model: HelloModel
    init(context: ModuleContext) { model = HelloModel(ctx: context); super.init() }

    func makeCard() -> AnyView? { AnyView(HelloCard(model: model)) }        // 面板卡片
    func makeWidget() -> AnyView? { nil }                                   // 顶栏小图标（≤ 26pt 高）
    func makeSettings() -> AnyView? { AnyView(HelloSettingsView(model: model)) }
    func makeWindowContent(_ name: String) -> AnyView? { nil }              // manifest windows[] 的内容
    func handle(_ action: ModuleAction) { }                                 // .cardButton(id) / .hotkey(action)
    func willTerminate() { }                                                // 壳即将退出：同步落盘
}
```

- 类名必须是 `Module`（`Info.plist` 的 `NSPrincipalClass` = `PBoxMod_<id>.Module`，工程模板已配好）。
- 所有方法都有默认实现，只写用得到的。
- 卡片的外框、标题、头部按钮都由壳画，`makeCard` 只返回内容；设置页同理，不要再写大标题。

### 6.2 ModuleContext（`ctx`）

| 分类 | API |
|---|---|
| 调本模块进程 | `try await ctx.call("m", params, as: T.self)`、`try await ctx.call("m", as: T.self)`、`try await ctx.send("m", params)` |
| 订阅事件 | `ctx.on("event") { data in }`、`ctx.on("event", as: T.self) { v in }` |
| 跨模块 | `try await ctx.service("target", "method", payload, as: T.self)`、`ctx.isModuleAvailable("id")` |
| 设置 | `ctx.settings(as: T.self)`（真值，含 secretKeys）、`ctx.settingsData()`、`try ctx.patchSettings(patch)`（浅合并） |
| 窗口 | `ctx.showWindow(name)`、`hideWindow`、`toggleWindow`、`setWindowSize(name, size)` |
| 宿主工具 | `ctx.toast("…")`、`ctx.openURL(url)`、`ctx.reveal(fileURL)`、`await ctx.pickFolder(prompt:)` |
| 壳能力对象 | `ctx.capability("capture", as: AnyObject.self) as? PBoxCaptureService` |
| 其他 | `ctx.moduleID`、`ctx.dataDirectory` |

`ctx.call` 在进程还在握手时会排队等待，UI 第一次请求不用自己重试。

UI 能收到的事件：

| 事件 | 来源 |
|---|---|
| 自定义（如 `changed`） | 本模块进程 `host.emit` |
| `up` | 进程握手完成（首次启动、崩溃重启后） |
| `down` | 进程崩溃退出（payload `{"reason":"crashed"}`） |
| `wake` | 系统唤醒、屏幕变化 |
| `settingsChanged` | 任何设置变化 |
| `modulesChanged` | 有模块安装、卸载、启停 |
| `cardAction` | 卡片头部按钮被点（payload 是按钮 id 的 JSON 字符串） |
| `windowShown` / `windowHidden` | 本模块窗口显示/隐藏（SwiftUI 的 `onDisappear` 不可靠，用这个启停动画和轮询） |

### 6.3 推荐写法：一个 @Observable 模型

```swift
@MainActor
@Observable
final class HelloModel {
    private(set) var state: HelloState?
    @ObservationIgnored let ctx: ModuleContext

    init(ctx: ModuleContext) {
        self.ctx = ctx
        for event in ["up", "wake", "changed"] {
            ctx.on(event) { [weak self] _ in self?.load() }
        }
        load()
    }

    func load() {
        Task { if let s: HelloState = try? await ctx.call("hello.get") { state = s } }
    }
}
```

卡片、小图标、设置页、窗口都用这一个模型。订阅 `up`、`wake`、`changed` 三个事件；数据会随时间变化的模块，再加一个轮询兜底。

### 6.4 PBoxKit 组件

| 组件 | 用途 |
|---|---|
| `PBoxTheme` | 颜色：`text2` `text3` `accent` `good` `warn` `bad` `chip` `hover` `separator` `cardBG` …；`PBoxTheme.color(hex:)` |
| `PBoxIcon(name, size:)` | 统一风格的线条图标；名字不在内置表里时回退同名 SF Symbol |
| `PBoxLabel(title, icon:, size:)` | 图标 + 文字 |
| `PBoxPlaceholder(text, symbol:)` | 空态/加载态 |
| `PBoxMeter` | 进度条 |
| `PBoxSettingsGroup { }` / `PBoxSettingRow(title, subtitle) { 控件 }` | 设置页分组和行 |
| `PBoxCloseButton` | 窗口左上角关闭按钮 |
| `PBoxPressStyle()` | 按钮按下缩放效果 |
| `PBoxMotion.spring()` / `.quick` / `.collapse`、`.pboxAnimation(_:value:)` | 统一动效，自动尊重「减少动态效果」 |
| `PBoxFormat.bytes` / `.rate` / `.duration` / `.compact` | 数字格式化 |
| `PBoxFocus.makeKey(window)` | 让自己持有的浮窗拿到键盘焦点并提到最前 |

内置图标名：`activity arrow arrowDown arrowUp bag battery bell bolt calendar camera check chevron chevronDown chevronLeft chevronUp chip clipboard columns copy cpu crown doc download dropper eye eyeOff flip folder gauge grid grip hdd headphones info keyboard link lock minus moon moonOff mosaic mouse network note pause paw pencil photo pin pinOff play plug plus power qr refresh rotate save scan scissors search settings share sidebar sparkles square star sticks text timer trackpad translate trash tray undo wifi window x xmark`。

## 7. 壳能力（capabilities）

需要系统授权或越过模块边界的事，都由壳代办，模块必须先声明：

| 能力 | 提供什么 |
|---|---|
| `notification` | `host.notify` 系统通知（归属宝盒，首次自动申请授权） |
| `tray.push` | `host.tray.push` 推菜单栏文字/图标（只能推自己 `traySource` 里的 mode） |
| `ai.config` | `host.ai.config` 读用户在「设置 → AI 模型」里配置的服务（含真实 key） |
| `ble.battery` | `host.ble.batteries` 蓝牙外设电量（蓝牙授权归宝盒） |
| `hid.logitech` | `host.hid.logitechBatteries` 罗技 HID++ 电量（需用户授予输入监控） |
| `pasteboard.write` | `host.pasteboard.write` 写剪贴板 |
| `pasteboard.pasteInto` | `host.pasteboard.pasteInto` 粘贴到前台 App |
| `pasteboard.watch` | 进程收 `pb.changed` 剪贴板变化通知 |
| `capture` | UI 侧 `ctx.capability("capture")` 拿到 `PBoxCaptureService`（截屏、窗口列表；需要屏幕录制授权） |
| `floatImage`、`power.assertion` | 保留名字，暂未开放 |

未声明就调用，返回 `-32001`。

## 8. 设置

- 每个模块的设置是 `settings.json` 里 `moduleSettings.<id>` 这个对象，键名自定。
- UI 读：`ctx.settings(as: MySettings.self)`。模型里**每个字段都做成可选**，缺省值写在代码里，老设置里没有的字段也能解码。
- UI 写：`try ctx.patchSettings(["key": value])`，只合并给出的键。写完壳会给进程发 `mod.settingsChanged`、给所有 UI 发 `settingsChanged`。
- 进程读：`ctx.hello.settings` 和 `mod.settingsChanged` 的参数都是整份设置，取 `["moduleSettings"]?["<id>"]`。
- **敏感信息**（API key、密码）的键名写进 `settings.secretKeys`：发给逻辑进程和其他模块的设置里，这些键会变成哨兵值 `__masked__`，只有本模块 UI 的 `ctx.settings` 能读到真值。UI 拿到真值后作为 RPC 参数传给自己的进程即可（截图模块的有道 OCR 就是这么做的）。
- 卡片头部的 `toggle:<键>` 按钮和设置页共用同一个键。

## 9. 跨模块联动（services）

提供方在 manifest 声明：

```json
"services": { "provides": [{ "method": "note.createFromText", "label": "追加文本到今日笔记" }] }
```

并在逻辑进程里正常注册 `r.on("note.createFromText")`。

调用方声明要用：

```json
"services": { "uses": ["note.createFromText"] }
```

然后从 UI 调 `try await ctx.service("note", "note.createFromText", payload, as: PBoxAny.self)`，或从进程调 `try await host.service("note", "note.createFromText", payload)`。

- 壳会检查：调用方 `uses` 里有、目标 `provides` 里有、目标已启用、不能调自己；任何一条不满足返回 `-32004` 或 `-32002`。
- 联动入口（比如「记到笔记」按钮）要跟着目标模块是否可用显隐：用 `ctx.isModuleAvailable("note")` 判断，订阅 `modulesChanged` 刷新。

## 10. 菜单栏、快捷键、窗口

### 菜单栏（traySource）

```json
"traySource": { "modes": [ { "mode": "cpu", "label": "CPU" }, { "mode": "mem", "label": "内存" } ] }
```

用户在「设置 → 外观 → 菜单栏显示」里选择某个 mode 后，菜单栏显示该模块最近推送的内容。进程里定期推：`host.trayText(mode: "cpu", "CPU 23%")`。没被选中时推了也不显示，不用自己判断。

### 快捷键（hotkeys）

```json
"hotkeys": [{ "action": "toggle", "default": "Cmd+Shift+N", "label": "悬浮笔记", "handler": "ui:toggle", "primary": true }]
```

| `handler` | 按下时 |
|---|---|
| `ui:<动作>` | 调 UI 的 `handle(.hotkey("<动作>"))` |
| `win:<窗口名>` | 显示/隐藏 manifest 声明的窗口 |
| `module:<方法>` | 调用逻辑进程的 `<方法>`（参数 `null`） |

- 键名存为 `<id>.<action>`，用户可在「设置 → 快捷键」修改。
- `default` 格式如 `Cmd+Shift+N`、`Ctrl+Alt+Space`；空字符串表示默认不绑定。
- 默认键里**没有 Cmd 或 Ctrl 的不会自动绑定**（会被密码框等安全输入吞掉）。
- `primary: true` 表示在设置页里优先展示。

### 窗口（windows）

```json
"windows": [{
  "name": "float", "title": "番茄钟", "width": 220, "height": 134,
  "style": { "kind": "panel", "material": "hudWindow", "level": "floating", "activates": false,
             "remember": "position", "spaces": "all", "resizable": false, "shadow": true,
             "clear": false, "transient": false }
}]
```

| style 字段 | 默认 | 可选值 |
|---|---|---|
| `kind` | `panel` | `panel`（无边框毛玻璃浮窗）/ `window`（带标题栏的普通窗口） |
| `material` | `hudWindow` | `hudWindow` / `popover` / `menu` / `sidebar` |
| `level` | `floating` | `floating` / `normal` / `statusBar` |
| `activates` | `true` | 显示时是否拿键盘焦点；`false` 适合不打扰的浮窗 |
| `remember` | `position` | `frame`（位置+尺寸）/ `position` / `none` |
| `spaces` | `all` | `all`（所有桌面和全屏 App）/ `active` |
| `resizable` / `shadow` | `false` / `true` | |
| `clear` | `false` | 透明无底，内容自绘形状 |
| `transient` | `false` | 失去焦点自动隐藏（呼出—选择—消失型） |

- 窗口第一次 show 时才创建，隐藏用 `orderOut`；内容来自 `makeWindowContent(name)`。
- 显隐时 UI 收到 `windowShown` / `windowHidden`，据此启停动画和轮询。
- 需要多开、复杂交互的窗口（如悬浮笔记），可以在 UI bundle 里自己持有 `NSPanel`，参考 `Modules/note/UI/NoteWindow.swift`。

## 11. 调试

```bash
bash Tools/dev.sh              # 编译全部并启动「宝盒 Dev」
bash Tools/dev.sh --logs       # 启动后跟随日志
tail -f ~/Library/Logs/app.baohe.desktop.dev/modules/<id>.log    # 某个模块进程的 stderr
```

- **Debug 版自动发现模块**：`Modules/*/module.json`、`Examples/*/module.json`，再找同目录下编出来的 `PBoxMod_<id>.bundle` 和 `pbox-mod-<id>`，两样都在就当已安装。想测真实的安装链路，启动时加环境变量 `PBOX_NO_DEV_MODULES=1`。
- **壳日志**：`log stream --predicate 'subsystem BEGINSWITH "app.baohe"'`。
- **自检**：不需要屏幕录制权限，输出 `report.json` 和每个模块卡片、设置页的截图：

```bash
open -n --env PBOX_SELFTEST=/tmp/st --env PBOX_SELFTEST_MODULES=hello \
  "build/DerivedData/Build/Products/Debug/宝盒 Dev.app"
```

  自检会对每个模块检查：已安装、进程在跑、UI 已加载，并渲染卡片和设置页 PNG。要让它额外调一个方法验证总线，在 `Shell/Diagnostics/SelfTest.swift` 的 `SelfTestProbes.method` 里加一行 `"<id>": "<id>.get"`。模块还可以处理 `.hotkey("__selftest")`（`#if DEBUG`）跑自己的端到端测试，参考笔记和截图模块。

> 自检和调试都要用 `open` 启动 App。直接在终端执行 `.app/Contents/MacOS/pbox` 的话，系统会把蓝牙、屏幕录制等授权算到终端头上；缺用途说明时还会直接崩溃且没有任何输出。

## 12. 规矩（必读）

每一条都来自真实的 bug，详细经过见 [lessons.md](lessons.md)。

**逻辑进程**
1. **请求路径不做慢事**。扫描、网络、子进程放后台 Task，结果进缓存，做完 `host.emit("changed")`；请求只读缓存。否则 UI 会超时，菜单栏面板会卡。
2. **长任务别占着 actor**。actor 里跑长时间同步任务时，读请求会排在它后面等到超时。读路径用单独的快照盒子（加锁的缓存）。
3. **stdout 只属于协议**。不要 `print`；日志用 `host.log` 或写 stderr。
4. **持久化一律 `atomicWrite`**；删用户文件移到废纸篓，不要直接删。
5. **大数据传路径**，不要把图片字节塞进 JSON。

**界面**

6. **卡片三件套**：订阅 `up`、`wake`、`changed` 都重拉数据，会变的数据再加轮询兜底。只靠一次性推送的界面，唤醒或进程重启后会一直显示旧数据。
7. **一定要有空态**。进程没就绪、数据为空时显示 `PBoxPlaceholder`，不要空白或崩溃。
8. **数字用 `String(n)` 或 `Text(verbatim:)`**，否则端口 `3000` 会显示成 `3,000`。
9. **联动入口跟着目标模块显隐**（`isModuleAvailable` + `modulesChanged`）。
10. **自己持有的浮窗**：用 `PBoxFocus.makeKey` 呼出（会先提到最前，再给焦点）；不置顶的窗口加 `.moveToActiveSpace`，判断「是否可见」时要加上 `isOnActiveSpace`。
11. **SwiftUI 的 `onDisappear` 不可靠**，窗口显隐看 `windowShown` / `windowHidden`。
12. **关闭按钮放左上角**（`PBoxCloseButton`），符合 macOS 习惯。

**兼容**

13. **设置字段全部可选**，新增字段给默认值；不要改已发布模块的设置键名和数据格式。
14. **模块 id 一旦发布就不要改**，数据目录、快捷键、设置都按它存。

## 13. 打包与分发

### 13.1 .pboxmod 包格式

`.pboxmod` 就是 zip，解开是：

```
module.json
UI/PBoxMod_<id>.bundle/…     代码签名
bin/pbox-mod-<id>            代码签名，通用二进制（arm64 + x86_64）
resources/…                  可选
SIGNATURE                    {"format":2,"manifestB64":"…","sig":"…"}
```

`manifestB64` 解码后是 `{"id","version","files":{相对路径: sha256}}`，`sig` 是对这段原始字节的 ed25519 签名。安装时会校验：文件不多、不少、哈希一致；拒绝 `..`、绝对路径和指向包外的符号链接。

### 13.2 打包

```bash
bash Tools/build_module.sh <id> --dev    # 开发者包：ad-hoc 签名，无 ed25519 签名，manifest 带 dev:true
bash Tools/build_module.sh <id>          # 正式包：需要 PBOX_TEAM_ID 和 PBOX_MODULE_KEY（见 Tools/signing.example.sh）
```

产物在 `dist/modules/<id>-<version>.pboxmod`（开发者包带 `-dev` 后缀）。

### 13.3 信任模型

| 包 | 能否安装 |
|---|---|
| 正式包：`SIGNATURE` 能用宝盒内置公钥（`PBoxPackage.publicKeyHex`）验过，且两个二进制的代码签名和宝盒本身是同一个开发团队 | 直接安装 |
| 开发者包（`dev: true`，没有 `SIGNATURE`） | 只能在**开发者模式**下安装（「设置 → 模块市场 → 开发者模式」，再点「载入本地模块…」）；Debug 版始终允许 |
| 其他（签名对不上、被改过的包） | 拒绝 |

所以第三方模块的分发方式是：发布 `--dev` 包，让用户开启开发者模式后从本地载入。模块和宝盒拥有同等权限，只装信任的来源。

> 自己发行宝盒（fork）时，用自己的 ed25519 密钥对：私钥给 `build_module.sh`（`PBOX_MODULE_KEY`），公钥换掉 `Packages/Sources/BaoheCore/PBoxPackage.swift` 里的 `publicKeyHex`。私钥是 32 字节种子的 hex。

### 13.4 在线模块目录（可选）

打包宝盒时可以写入一个模块目录地址（`PBOX_MODULE_CATALOG`），通常是 GitHub 上的一个静态 `catalog.json`：

```json
{
  "modules": [{
    "id": "note", "name": "悬浮笔记", "hint": "…", "symbol": "note", "tint": "#ffd60a",
    "category": "办公效率", "description": "…", "permissions": [],
    "version": "1.0.2", "minShell": "1.0.0", "size": 123456, "notes": "更新说明",
    "url": "note-1.0.2.pboxmod", "sha256": "…"
  }]
}
```

- `url` 可以是相对路径（相对 `catalog.json` 所在目录）。
- `minShell` 高于当前宝盒版本的条目会被过滤。
- 填了 `sha256` 就会校验下载内容；下载的包仍要过 13.3 的签名校验。
- 版本号高于内置版本时显示为「可更新」。

### 13.5 更新怎么生效

- 新版本的 UI 部分（`UI/` 目录内容）没变：立即切换，并热重启逻辑进程。
- UI 变了且界面已经装载：标记为待生效，**下次启动宝盒时**切换（进程里已加载的 Swift 代码无法安全卸载）。
- 上一个版本目录会保留。新 UI bundle 启动 30 秒内崩溃时，安全模式会根据崩溃线程的栈找出是哪个模块，并停用它的界面。

## 14. 常见问题

**卡片一直显示「连接中」/ 空白**
看模块日志 `~/Library/Logs/app.baohe.desktop.dev/modules/<id>.log`。常见原因：进程启动就崩了（日志里有错误）；方法名拼错（UI 收到 `-32601`）；返回类型和 UI 解码的类型对不上（`try?` 吞掉了错误，临时改成 `do/catch` 打印）。

**Debug 版里看不到我的模块**
确认：`module.json` 里的 `id` 和目录名一致；`project.yml` 两个 target 都加了、也加进了 scheme；编译产物目录里有 `PBoxMod_<id>.bundle` 和 `pbox-mod-<id>`；没有设置 `PBOX_NO_DEV_MODULES=1`。

**调用壳能力返回 -32001**
`capabilities` 里没声明，或推菜单栏时 `mode` 不在本模块的 `traySource` 里。

**设置改了进程没反应**
进程里要注册 `mod.settingsChanged` 并重新读取。注意进程拿到的设置是脱敏的，secretKeys 里的值是 `__masked__`。

**快捷键没生效**
默认键没有 Cmd/Ctrl 的不会自动绑定；也可能和别的应用冲突，在「设置 → 快捷键」里查看和重新录制。

**每次编译都要重新授权屏幕录制**
ad-hoc 签名每次都会变。在 `Tools/signing.local.sh` 里配置固定的签名证书（见 `Tools/signing.example.sh`）。
