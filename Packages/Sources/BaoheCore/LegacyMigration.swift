import Foundation

/// 0.4.x → 原生版的首次启动迁移。每步幂等,进度记在 `$A/native/migration.json`。
/// 铁律:0.4.x 的文件一律**只读**(registry/ 一个字节都不动——0.4.8 的 reconcile_cards
/// 见空安装集会清空卡片,改名会让回滚后面板被清空);需要的变换写到 `$A/native/`。
public enum LegacyMigration {
    public struct State: Codable, Hashable, Sendable {
        public var schema = 1
        /// 备份目录(相对 $A);nil = 尚未备份
        public var backupDir: String?
        /// 0.4.x registry 里已装的模块:id → current 版本
        public var legacyInstalled: [String: String] = [:]
        /// 0.4.x 用户卸载过的模块(墓碑)
        public var legacyRemoved: [String] = []
        /// 已转换进 placements 的旧坐标文件
        public var positionsMigrated = false
        /// 旧 LaunchAgent 自启已清理并切到 SMAppService
        public var launchAgentMigrated = false
        public var firstNativeLaunchAt: Date?

        public init() {}
    }

    public static func loadState(_ paths: AppPaths) -> State {
        guard let data = try? Data(contentsOf: paths.migrationState),
            let s = try? JSONDecoder.iso.decode(State.self, from: data)
        else { return State() }
        return s
    }

    public static func saveState(_ s: State, _ paths: AppPaths) throws {
        try AtomicFile.write(try JSONEncoder.iso.encode(s), to: paths.migrationState)
    }

    /// 首次启动:备份 0.4.x 的关键小文件 + 记录 v1 已装集合。返回更新后的状态。
    public static func run(_ paths: AppPaths, now: Date = Date()) -> State {
        var s = loadState(paths)
        if s.firstNativeLaunchAt == nil {
            // 存盘是秒级 ISO8601,内存值同样取整,前后一致
            s.firstNativeLaunchAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        }
        if s.backupDir == nil, let dir = backup(paths, now: now) {
            s.backupDir = dir
        }
        let scan = scanLegacyRegistry(paths)
        // 只增不减:v1 集合是历史事实,后续不会再变(0.4.x 不再运行)
        s.legacyInstalled.merge(scan.installed) { old, _ in old }
        s.legacyRemoved = Array(Set(s.legacyRemoved).union(scan.removed)).sorted()
        try? saveState(s, paths)
        return s
    }

    static let backedUpFiles = [
        "settings.json", "license.key", "entitlements.json", "machine.id", "module_win_pos.json", "shelf_pos.json",
    ]

    /// 拷贝(不移动)关键小文件到 `$A/backup/0.4.x-<时间>/`。没有任何旧文件(全新安装)返回 nil。
    static func backup(_ paths: AppPaths, now: Date) -> String? {
        let fm = FileManager.default
        let existing = backedUpFiles.filter { fm.fileExists(atPath: paths.root.appendingPathComponent($0).path) }
        guard !existing.isEmpty else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let name = "backup/0.4.x-\(f.string(from: now))"
        let dir = paths.root.appendingPathComponent(name, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in existing {
                try fm.copyItem(at: paths.root.appendingPathComponent(file), to: dir.appendingPathComponent(file))
            }
            return name
        } catch {
            return nil
        }
    }

    /// 只读扫描 0.4.x registry:`registry/{id}/current` 指针 + `.removed-{id}` 墓碑。
    public static func scanLegacyRegistry(_ paths: AppPaths) -> (installed: [String: String], removed: [String]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: paths.legacyRegistry.path) else { return ([:], []) }
        var installed: [String: String] = [:]
        var removed: [String] = []
        for name in names {
            if name.hasPrefix(".removed-") {
                removed.append(String(name.dropFirst(".removed-".count)))
                continue
            }
            guard !name.hasPrefix("."), ModuleID.isValid(name) else { continue }
            let current = paths.legacyRegistry.appendingPathComponent("\(name)/current")
            guard let v = try? String(contentsOf: current, encoding: .utf8) else { continue }
            let version = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.isEmpty { installed[name] = version }
        }
        return (installed, removed.sorted())
    }
}

/// 模块 id 校验:只允许小写字母数字与 `-`/`_`,首字符字母。任何拼路径的地方先过这里
/// (0.4.x 的 module_uninstall 未校验 id,`..` 可删掉整个数据目录)。
public enum ModuleID {
    public static func isValid(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.count <= 64, CharacterSet.lowercaseLetters.contains(first), first.isASCII
        else { return false }
        return id.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.lowercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0) || $0 == "-" || $0 == "_")
        }
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
