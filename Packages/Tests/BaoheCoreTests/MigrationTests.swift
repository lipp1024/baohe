import Foundation
import Testing

@testable import BaoheCore

@Suite("首次启动迁移(老数据只读)")
struct MigrationTests {
    func makeLegacyRoot() throws -> AppPaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("baohe-mig-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(root: root, logs: root.appendingPathComponent("logs"))
        let fm = FileManager.default
        try fm.createDirectory(at: paths.legacyRegistry.appendingPathComponent("calendar/0.3.6"), withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.legacyRegistry.appendingPathComponent("petisland/0.2.0"), withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.legacyRegistry.appendingPathComponent("broken"), withIntermediateDirectories: true)
        try Data("0.3.6\n".utf8).write(to: paths.legacyRegistry.appendingPathComponent("calendar/current"))
        try Data("0.2.0".utf8).write(to: paths.legacyRegistry.appendingPathComponent("petisland/current"))
        try Data("user-removed".utf8).write(to: paths.legacyRegistry.appendingPathComponent(".removed-spaces"))
        try Data(#"{"appearance":"dark"}"#.utf8).write(to: paths.settings)
        try Data("machine-1".utf8).write(to: paths.root.appendingPathComponent("machine.id"))
        return paths
    }

    /// 目录树所有文件的 (相对路径, 内容) 快照
    func snapshot(_ dir: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        while let u = e?.nextObject() as? URL {
            if let d = try? Data(contentsOf: u), !u.hasDirectoryPath {
                out[u.path.replacingOccurrences(of: dir.path, with: "")] = d
            }
        }
        return out
    }

    @Test func scansRegistryWithoutTouchingIt() throws {
        let paths = try makeLegacyRoot()
        let before = snapshot(paths.legacyRegistry)
        let s = LegacyMigration.run(paths)
        #expect(s.legacyInstalled == ["calendar": "0.3.6", "petisland": "0.2.0"])
        #expect(s.legacyRemoved == ["spaces"])
        #expect(snapshot(paths.legacyRegistry) == before, "registry/ 必须一个字节都不动")
    }

    @Test func backsUpOnceAndIsIdempotent() throws {
        let paths = try makeLegacyRoot()
        let s1 = LegacyMigration.run(paths)
        let dir = try #require(s1.backupDir)
        let backup = paths.root.appendingPathComponent(dir)
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("settings.json").path))
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("machine.id").path))
        let s2 = LegacyMigration.run(paths, now: Date().addingTimeInterval(60))
        #expect(s2.backupDir == dir, "第二次启动不再备份")
        #expect(s2.firstNativeLaunchAt == s1.firstNativeLaunchAt)
    }

    @Test func freshInstallHasNoBackup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("baohe-fresh-\(UUID().uuidString)")
        let s = LegacyMigration.run(AppPaths(root: root, logs: root))
        #expect(s.backupDir == nil)
        #expect(s.legacyInstalled.isEmpty)
    }

    @Test func moduleIDValidation() {
        #expect(ModuleID.isValid("calendar"))
        #expect(ModuleID.isValid("pet-pal_2"))
        #expect(!ModuleID.isValid(".."))
        #expect(!ModuleID.isValid("a/b"))
        #expect(!ModuleID.isValid("Calendar"))
        #expect(!ModuleID.isValid(""))
        #expect(!ModuleID.isValid("1abc"))
        #expect(!ModuleID.isValid("日历"))
    }
}
