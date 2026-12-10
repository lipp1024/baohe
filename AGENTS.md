# AGENTS.md

给 AI 编程助手的项目说明。人类读者看 [README](README.md) 即可。

## 项目

宝盒：macOS 菜单栏工具箱，Swift 6（AppKit + SwiftUI），macOS 14+。壳 + 若干模块，模块 = UI bundle（壳进程内加载）+ 逻辑进程（独立进程，NDJSON JSON-RPC over stdio）。

## 先读

- 写或改模块：[docs/module-dev.md](docs/module-dev.md)（清单字段、RPC、ModuleContext、壳能力、调试、打包），示例 [Examples/hello](Examples/hello)。
- 改壳或模块之前：[docs/lessons.md](docs/lessons.md)。代码注释里的「lessons #N」指这里的第 N 条。

## 命令

```bash
bash Tools/new_module.sh <id> "显示名"   # 新建模块(复制示例 + 注册进 project.yml)
bash Tools/dev.sh                        # xcodegen + 编译 Debug + 启动「宝盒 Dev」(会先关掉已在运行的 Dev 实例)
bash Tools/dev.sh --no-run               # 只编译
cd Packages && swift test                # 纯逻辑单元测试
open -n --env PBOX_SELFTEST=/tmp/st --env PBOX_SELFTEST_MODULES=<id,...> "build/DerivedData/Build/Products/Debug/宝盒 Dev.app"
                                         # 端到端自检 → /tmp/st/report.json + 截图;failures 为空才算过
```

- `Baohe.xcodeproj` 由 `project.yml` 生成，不入库；改工程只改 `project.yml`。
- 编译日志：`build/last-build.log`。模块进程日志：`~/Library/Logs/app.baohe.desktop.dev/modules/<id>.log`。

## 约定

- 新模块放 `Modules/<id>/`：`module.json`、`Core/`（逻辑进程）、`UI/`（入口类 `Module: NSObject, PBoxModuleUI`）、`Shared/`（两边共用的 Codable 类型）。id 只用小写字母和数字。
- RPC 方法名 `<id>.<动作>`；`mod.*`、`host.*` 是保留前缀。
- 逻辑进程：请求路径不做慢事；stdout 只给协议，日志用 `host.log`；持久化一律 `atomicWrite`。
- 界面：颜色用 `PBoxTheme`，图标用 `PBoxIcon`，空态用 `PBoxPlaceholder`；订阅 `up` / `wake` / `changed` 重拉数据。
- 设置字段全部可选并给默认值；`settings.json` 必须保持向后兼容，不认识的键原样写回。
- 用壳能力先在 manifest `capabilities` 里声明。
- 启动 App 一律用 `open`，不要直接执行 `.app/Contents/MacOS/pbox`。
- Release 版（bundle id `app.baohe.desktop`）会读写用户的真实数据，不要在用户机器上随手运行；开发用 Debug 版（`app.baohe.desktop.dev`，数据隔离）。

## 不要提交

- 签名配置 `Tools/signing.local.sh`（模板是 `signing.example.sh`）、模块私钥、`build/`、`dist/`、`*.xcodeproj`。
- 任何团队号、证书名、本机绝对路径、个人信息。
