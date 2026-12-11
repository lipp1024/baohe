# 宝盒 Baohe

macOS 菜单栏百宝箱：点一下菜单栏图标，弹出一块卡片面板，常用小工具都在里面。原生 Swift 编写（AppKit + SwiftUI），开源，没有账号、付费和埋点。

<p align="center"><img src="docs/images/panel.png" width="600" alt="面板(浅色 / 深色)"></p>

| 悬浮笔记 | 截图标注 |
|---|---|
| <img src="docs/images/note.png" width="420" alt="悬浮笔记"> | <img src="docs/images/screenshot.png" width="420" alt="截图标注"> |

<p align="center"><img src="docs/images/onboarding.png" width="520" alt="首次运行向导"></p>

## 下载安装

到 [Releases](https://github.com/lipp1024/baohe/releases/latest) 下载 `Baohe_<版本>_universal.dmg`，拖进「应用程序」即可。安装包已签名并经过 Apple 公证，Apple 芯片和 Intel 都能用。之后有新版本，App 里会提示一键更新。

## 内置模块

| 模块 | 说明 |
|---|---|
| 截图 | 截图 · 标注 · 钉图 · 离线 OCR（Vision）· 翻译（系统翻译 / 自填 AI）· 二维码 |
| 剪贴板 | 历史记录 · 搜索 · 回填 |
| 悬浮笔记 | Markdown 随手记，所见即所得，窗口可置顶、折叠、多开 |
| 万年历 | 农历 · 节气 · 节假日 · 待办 |
| 暂存柜 | 文件临时暂存，拖入拖出 |
| 系统监控 | CPU · 内存 · 磁盘 · 网络 |
| 电池 | 本机与蓝牙外设电量 |
| 番茄钟 | 专注计时，多轮循环与休息提醒 |
| 文件共享 | 局域网 HTTP 文件共享 |
| vibe coding 用量 | Claude Code / Codex 用量监控与提醒 |

所有模块都内置在 App 里，在「设置 → 模块状态」里开关。每个模块都是独立进程，一个模块崩溃不影响面板和其他模块。

需要联网的功能只有这些，并且都可以不用：
- 检查更新：GitHub Release（仓库地址打包时写入，没写就不检查）
- 节假日数据：GitHub 公开数据源 [holiday-cn](https://github.com/NateScarlet/holiday-cn)，拉不到就用内置数据
- 有道 OCR、AI 翻译：只在你自己填了 key 后才会调用

## 系统要求

- macOS 14 及以上（系统翻译需要 macOS 15+）
- 编译需要 Xcode 16+（Swift 6）和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)：`brew install xcodegen`

## 编译运行

```bash
bash Tools/dev.sh             # 生成工程 → 编译 Debug → 启动「宝盒 Dev」
bash Tools/dev.sh --no-run    # 只编译
cd Packages && swift test     # 纯逻辑单元测试（秒级）
```

- Debug 版的 bundle id 是 `app.baohe.desktop.dev`，名字是「宝盒 Dev」，数据目录和正式版分开。
- 没有 Apple 开发证书也能编译：`dev.sh` 会自动改用 ad-hoc 签名。ad-hoc 签名每次编译都会变，屏幕录制等权限可能要重新勾选。
- Debug 版直接从 `Modules/` 和编译产物加载模块，改完模块重新编译就能看到效果。

### 自检

Debug 版内置端到端自检，不需要屏幕录制权限，会输出 `report.json` 和各界面的渲染截图：

```bash
open -n --env PBOX_SELFTEST=/tmp/baohe-selftest "build/DerivedData/Build/Products/Debug/宝盒 Dev.app"
# 只测部分模块：加 --env PBOX_SELFTEST_MODULES=note,calendar
```

自检必须用 `open` 启动。直接执行 `.app/Contents/MacOS/pbox` 的话，系统会把权限算到终端头上。

## 目录结构

```
project.yml          XcodeGen 工程描述（Baohe.xcodeproj 不入库，由 xcodegen generate 生成）
Shell/               壳：菜单栏图标、面板、模块宿主、快捷键、设置、更新
PBoxKit/             模块 UI SDK（framework：主题、图标、动效、模块上下文接口）
Packages/            纯逻辑 SPM 包，不依赖 AppKit
  PBoxProto          模块协议：manifest、NDJSON RPC 帧
  BaoheCore          设置编解码与迁移、卡片对账、几何、快捷键串、模块包校验
  PBoxModuleRuntime  模块逻辑进程运行时
  NoteKit            悬浮笔记存储
Modules/<id>/        各模块：module.json + UI（bundle）+ Core（逻辑进程）
Examples/hello/      示例模块（只在 Debug 版里加载，不打进正式 App）
docs/                模块开发指南、踩坑志
Tools/               dev.sh / new_module.sh / release.sh / build_module.sh / gallery.sh
```

## 写模块

```bash
bash Tools/new_module.sh demo "演示"   # 从示例生成 Modules/demo 并注册进工程
bash Tools/dev.sh                      # 面板里就有「演示」卡片了
```

一个模块由三部分组成：
- `module.json`：模块清单
- UI bundle：在壳进程里加载，提供卡片、窗口和设置页
- 逻辑进程：独立进程，和壳之间用 NDJSON RPC 通信

文档：
- [模块开发指南](docs/module-dev.md)：清单字段、RPC 协议、界面 SDK、壳能力、调试、打包分发，人和 AI 都能照着写
- [示例模块 Examples/hello](Examples/hello)：一个计数器，演示卡片、设置、快捷键、菜单栏文字、通知、持久化
- [踩坑志](docs/lessons.md)：踩过的坑和对应的规矩
- [AGENTS.md](AGENTS.md)：给 AI 编程助手的项目说明

## 打包发布

```bash
PBOX_UPDATE_REPO=owner/repo bash Tools/release.sh --notarize
PBOX_UPDATE_REPO=owner/repo bash Tools/release.sh --notarize --publish stable --notes notes.md
```

| 环境变量 | 作用 |
|---|---|
| `PBOX_UPDATE_REPO` | App 检查更新用的 GitHub 仓库（`owner/repo`），从它的 Release 下载 `Baohe_<版本>_universal.dmg` |
| `PBOX_MODULE_CATALOG` | 可选，在线模块目录 `catalog.json` 的地址 |
| `PBOX_SIGN_IDENTITY` / `PBOX_TEAM_ID` | 换成你自己的 Developer ID 签名身份和团队 |

- 发布需要 [gh](https://cli.github.com/)。
- 更新包下载后会校验 sha256 和代码签名，还要求 Team ID 和当前 App 一致，都通过后才原地替换。

## 许可证

[MIT](LICENSE)
