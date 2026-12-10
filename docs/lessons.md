# 宝盒踩坑志

已经付过学费的错误，记下来不再犯。每条的结构是：症状 → 原因 → 规矩。改壳、写模块之前扫一遍。

> 编号和代码注释里的「lessons #N」一一对应。编号有空缺，是因为删掉了只和旧版（0.4.x，Tauri + Web）或已下线服务有关的条目。
> 模块开发规范见 [module-dev.md](module-dev.md)。

## 数据与渲染

1. **一张卡不能炸掉整个面板**
   - 症状：面板整窗空白，但模块进程都活着。
   - 原因：按模块 id 查元数据的表里查不到新模块，取属性时崩了，整棵视图树跟着挂掉。
   - 规矩：**任何按 id 查表的地方都要有占位兜底**（`ModuleMeta`、`UIBundleLoader` 都是这么做的）。一个模块装载失败只影响它自己，卡片显示占位。

2. **只有壳能改「卡片 ↔ 安装状态」的对账结果**
   - 症状：用户的卡片布局被清空并保存到磁盘。
   - 原因：某个窗口在注册表还没加载完时就拿空列表去对账，把卡片全过滤掉了。
   - 规矩：对账只在壳侧（`CardReconciler`），只认磁盘上的注册表，只在启动、安装、卸载三个时刻跑；其他地方一律只读。

3. **模块界面的第一次请求必须能自愈**
   - 症状：万年历格子一直空着，不会自己恢复。
   - 原因：卡片出现时模块进程还在握手，第一次请求失败，而这份数据又没有轮询兜底。
   - 规矩：**卡片三件套**——订阅 `up`（进程就绪/重启）、`wake`（唤醒）、自己的 `changed` 事件都重拉；纯事件驱动的数据要留一条重拉的路。`ctx.call` 已经会在握手期排队等待。

4. **编译通过 ≠ 功能好了**
   - 规矩：每次改动至少拿到一条端到端证据：日志里的调用、界面截图、落盘的文件。Debug 自检（`PBOX_SELFTEST`）就是为此准备的。

## 模块设计

8. **卡片只做展示，设置放设置窗口**
   - 规矩：manifest 写 `settings.page`，UI 实现 `makeSettings`，设置窗口侧栏自动出现；卡片上不放齿轮、不放表单。快捷键归快捷键页，布局归外观页。

9. **跨模块联动的入口要跟着目标模块显隐**
   - 症状：暂存柜的「记到笔记」按钮在笔记模块停用后还在，点了报错。
   - 规矩：用 `ctx.isModuleAvailable(id)` 判断显隐，订阅 `modulesChanged` 刷新。停用 = 进程真的停掉。

11. **模块设置放 `moduleSettings.<id>`，不给壳加专用字段**
   - 规矩：模块设置、快捷键、卡片按钮、菜单栏来源都写在 manifest 里，由壳统一处理；改模块不需要改壳。敏感键写进 `settings.secretKeys`，出壳前脱敏。

12. **推单色菜单栏图标一定带 `template: true`**
   - 症状：白色图标在浅色菜单栏上看不见。
   - 规矩：单色图标设 `template: true`，系统会按菜单栏颜色自动反色；只有彩色图标（比如电量）才用 `false`。一个模块可以声明多个菜单栏 mode（`traySource.modes`），壳只放行模块自己声明过的 mode。

## 原生版（macOS / AppKit / SwiftUI）

20. **菜单栏图标会被刘海挡住**
    - 症状：用户说「图标没了 / 点不开」。刘海屏上菜单栏图标太多时，放不下的会被排到刘海后面，看不见也点不到。
    - 规矩：启动时检测图标是否被挡；先尝试挪位，仍然看不见就主动弹出面板并提示用户调整。绝不能让 App 陷入「图标没了、也打不开」。

21. **Xcode 嵌入框架时会用宿主 target 的签名参数重签框架**
    - 症状：给 App 加自定义指定要求（`-r=designated…`）后，`codesign --verify --deep` 报嵌套代码被修改。
    - 规矩：自定义指定要求只在 `Tools/release.sh` 里对主包单独重签，不放进工程设置。

22. **SwiftUI 里 `Settings` 是场景类型**：壳代码引用设置模型一律写全名 `BaoheCore.Settings`。

23. **自检和调试必须用 `open` 启动 App，不要直接执行二进制**
    - 症状：电池模块自检时 App 直接崩溃（SIGABRT），没有任何输出。
    - 原因：在终端直接执行 `…/MacOS/pbox` 时，系统把蓝牙等权限的「责任进程」算成终端；终端没有对应的用途说明，系统直接杀掉进程。
    - 规矩：`open -n --env K=V "宝盒 Dev.app"`（`dev.sh` 已经这么做）。

24. **崩溃归因只看崩溃线程的栈**：崩溃报告里的已加载镜像列表包含所有模块，整份文本搜模块名会误伤无辜模块。安全模式只解析崩溃线程的栈帧。

25. **AppKit 延迟退出期间主队列不再出队**：在主队列任务里触发退出、再异步收尾，会永远卡住。退出收尾一律同步、有时间上限（并行给模块发 `mod.shutdown`，统一等 1.5 秒，剩下的强停）。

26. **bash `set -e` 下，`X=$( [ cond ] && echo y )` 在条件为假时会直接退出脚本**，没有任何报错。用显式 `if`。

28. **无边框浮窗的关闭按钮放左上角**，和 macOS 一致。用 PBoxKit 的 `PBoxCloseButton`，内容区顶部留约 22pt；带标题栏的普通窗口用系统红绿灯。

29. **面板里弹 popover 会让面板失去焦点**：面板「失焦即收起」会把 popover 一起关掉。面板的失焦判断推迟一拍：新的焦点窗口是自己的子窗口或 popover 就不收起。

30. **万年历用 6tail LunarSwift（天文算法）**。和旧实现逐日对比 4018 天：节日、节假日、调休完全一致；差异全是旧实现的错（闰月显示成「闰闰四月」、节气早一天）。

31. **会删用户文件的功能一律移到废纸篓**，不直接删除（`trashItem`）。

32. **呼出式窗口不要依赖 `NSApp.activate()`**
    - 症状：快捷键呼出窗口后拿不到键盘焦点，搜索框打不了字。macOS 14 起 `NSApp.activate()` 只是「请求」，从全局快捷键或后台触发时常被系统拒绝。
    - 规矩：用 `.nonactivatingPanel` + `canBecomeKey`，呼出用 `PBoxFocus.makeKey`（先直接 makeKey，下一拍还不是 key 再请求激活）。原来的 App 一直在前台，回车粘贴只需收窗口再 ⌘V。
    - 注意：自检里（没有用户输入、用户正在用别的 App）两条路都会被系统拒绝，`isKeyWindow` 恒为 false。这是测试环境的限制，键盘交互必须用真实快捷键手测。

33. **窗口里的键盘交互用 `NSEvent` 本地监听，不用 SwiftUI `onKeyPress`**：输入框会先吃掉方向键和回车。另外**输入法组字中（`hasMarkedText`）一律放行**，否则中文候选词的回车和方向键会被抢走。

35. **SF Symbol 会被本地化**：`textformat` 在中文系统上渲染成「格式」两个字。纯图标按钮选不会被本地化的符号，或者直接画。

36. **截图一次截全部显示器**（ScreenCaptureKit 并行，每块屏一个不激活的覆盖层）。只冻结光标所在屏再跟随换屏的做法会导致保存后覆盖层「诈尸」，已废弃。导出按原图像素，不缩水。

37. **界面图标统一用 `PBoxIcon`**（24 网格、1.6 线宽的自绘线条图标），不直接用 `Image(systemName:)`，否则风格不统一。新图标加在 `PBoxKit/IconData.swift`，保持同网格同线宽；名字不在表里时自动回退同名 SF Symbol。

38. **视觉风格保持一致，不要每个模块各搞一套**
    - 面板 = HUD 毛玻璃；卡片 = 半透明白底 + 0.5pt 描边。
    - 颜色一律用 `PBoxTheme`（text2 / text3 / accent / good / warn / bad / chip / separator，深浅色自适应），不要直接用 `.secondary`、`Color.red`。

39. **「面板不透明」先实拍再改**：面板背后多半是白色窗口，磨砂透出来也是白的。用 `PBOX_SELFTEST_GLASSLAB=1` 在面板后放彩条图，逐个材质实拍对比（需要屏幕录制权限）。

40. **唤醒、屏幕变化时绝不主动弹窗**：唤醒时菜单栏还没排好，图标看起来像被挡住，每次都会误弹面板。只在**启动时**、图标确实被挡、且用户没设面板快捷键时才弹一次。

41. **「已阻止恶意软件 · 未打开 xxx.app」通常是签名证书被吊销**，不是代码有问题
    - 症状：`open` 启动后进程悄悄消失，随后弹出「已阻止恶意软件」；直接执行二进制却能跑（绕过了 LaunchServices 的评估）。
    - 诊断：`spctl --assess -vv <app>` 显示 `CSSMERR_TP_CERT_REVOKED`；`security find-identity -v -p codesigning` 里没有这张证书。
    - 规矩：遇到这个提示先跑 `spctl --assess -vv`。换一张有效证书（`Tools/signing.local.sh`），或者先用 ad-hoc 签名。

42. **菜单栏图标左键弹出菜单而不是面板 = 给状态栏项挂了常驻 `menu`**（macOS 27 上尤其明显）
    - 做法：不挂常驻菜单、不在按钮上盖视图；`button.sendAction(on: [.leftMouseUp, .rightMouseUp])`，在 action 里看 `NSApp.currentEvent` 区分左右键；右键或 ⌃ 点击才临时挂上菜单，弹完立刻摘掉。
    - 规矩：任何时候都不要给状态栏项挂常驻 `menu`。自检项 `statusLeftClickRoutes` 守着这条。

43. **扫大文件别用 `Data.range(of:)`，`FileHandle` 读块要包 `autoreleasepool`**
    - 场景：vibeusage 要扫几个 GB 的 Claude Code / Codex 日志，旧做法（整文件读入 + 逐行查找 + 整行 JSON 解析）要 46 秒、峰值 5.4GB 内存。
    - 做法：4MB 分块 + `autoreleasepool`（否则读出的块要等扫完才释放）→ 整块 Horspool 查找命中再定位行 → 只解析需要的那一小段 → 时间戳手工解析（`ISO8601DateFormatter` 很慢）。结果 6.4 秒、317MB。

44. **壳里的 SwiftUI 小窗口：透明标题栏要 `.ignoresSafeArea()` + `sizingOptions = []`**
    - 症状：窗口顶部多出 32pt 空白。SwiftUI 把透明标题栏算作安全区把内容下推，`NSHostingController` 又按内容把窗口撑大。
    - 做法：统一用 `ShellWindowController`，根视图 `.ignoresSafeArea()`，`sizingOptions = []`，`setFrame` 定死尺寸，视图自己在顶部给红绿灯留 40pt。
    - 另外：跑自检前确认没有别的「宝盒 Dev」实例在运行。单实例机制会让新启动的自检进程直接退出，不出 report.json。

45. **actor 里跑长时间同步任务时，读请求别走 actor**
    - 症状：vibeusage 首次扫描期间，`usage.snapshot` 一直排队直到 RPC 超时，卡片一直显示「正在读取」。
    - 做法：最新结果另存一份加锁副本（`SnapshotBox`，nonisolated），只读请求直接读它；只有写请求进 actor。

46. **TextKit 2 编辑器的两个坑**（悬浮笔记）
    - TextKit 2 下 `.obliqueness` 不生效，斜体要用带斜切矩阵的字体。
    - 折叠状态由窗口尺寸推断：展开时必须先保存大尺寸窗口，再保存折叠状态，否则 `collapsed = false` 写不进去。

47. **后台 App 呼出普通层级的浮窗，要先 `orderFrontRegardless()`**
    - 症状：按快捷键后悬浮笔记「半天出不来」。
    - 原因：菜单栏 App 按快捷键时不在前台，`makeKeyAndOrderFront` 只在本 App 的窗口之间排序，不会盖过前台 App 的窗口。不激活面板照样能拿到焦点，所以「拿不到焦点再激活」的兜底也不会触发。窗口其实开了，只是压在下面。
    - 规矩：`PBoxFocus.makeKey` 已经统一先 `orderFrontRegardless()`。`.floating` 层级不受影响，所以只测「置顶」的自检抓不到。

48. **浮窗跨桌面、SwiftUI 标题栏拖动**（悬浮笔记）
    - 不置顶的浮窗要加 `.moveToActiveSpace`，并且判断「是否可见」时要加 `isOnActiveSpace`：在别的桌面上的窗口 `isVisible` 也是 true，一按快捷键反而被藏起来。
    - SwiftUI 标题里有 `onTapGesture(count: 2)` 时，背景 NSView 收不到鼠标按下，`performDrag` 不起作用。改在 `NSPanel.sendEvent` 里拦截标题栏的单击，自己跟踪：移动 3pt 以上就拖窗口，否则把按下和抬起原样转发。

## 开发环境

18. **zsh 的 glob 没有匹配时会中断整条命令**；不同命令之间工作目录不一定保持。脚本一律以 `cd "$(dirname "$0")/.."` 开头，命令用绝对路径或相对仓库根的路径。

19. **配置迁移：老配置逐字段抢救，绝不整份丢弃**。读不懂的字段原样保留，新字段一律有默认值。`settings.json` 里不认识的键原样写回。
