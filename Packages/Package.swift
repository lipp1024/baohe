// swift-tools-version: 6.0
// 宝盒原生版的纯逻辑包:协议(PBoxProto)、壳核心逻辑(BaoheCore)、模块逻辑进程运行时(PBoxModuleRuntime)。
// 全部不依赖 AppKit,`swift test` 秒级跑完;壳与模块经 xcodegen 以本地包引用。
import PackageDescription

let package = Package(
    name: "BaohePackages",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PBoxProto", targets: ["PBoxProto"]),
        .library(name: "BaoheCore", targets: ["BaoheCore"]),
        .library(name: "PBoxModuleRuntime", targets: ["PBoxModuleRuntime"]),
        // 悬浮笔记:存储(与 0.4.x 逐字节兼容)+ Markdown 增量解析/样式分段(纯逻辑,界面与逻辑进程共用)
        .library(name: "NoteKit", targets: ["NoteKit"]),
        .executable(name: "pboxsign", targets: ["pboxsign"]),
    ],
    targets: [
        .target(name: "PBoxProto"),
        .target(name: "BaoheCore", dependencies: ["PBoxProto"]),
        .target(name: "PBoxModuleRuntime", dependencies: ["PBoxProto"]),
        .target(name: "NoteKit"),
        // .pboxmod v2 签名/校验工具(打包脚本用)
        .executableTarget(name: "pboxsign", dependencies: ["BaoheCore"]),
        // 测试夹具:最小模块进程,供 ModuleProcess 端到端测试
        .executableTarget(name: "pbox-mod-echo", dependencies: ["PBoxModuleRuntime", "PBoxProto"]),
        .testTarget(name: "PBoxProtoTests", dependencies: ["PBoxProto"]),
        .testTarget(name: "NoteKitTests", dependencies: ["NoteKit"]),
        .testTarget(
            name: "BaoheCoreTests",
            dependencies: ["BaoheCore", "pbox-mod-echo"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
