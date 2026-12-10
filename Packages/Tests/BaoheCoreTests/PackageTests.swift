import CryptoKit
import Foundation
import Testing

@testable import BaoheCore

@Suite(".pboxmod v2 签名与校验")
struct PackageTests {
    /// 测试用临时密钥(不是生产私钥)
    static let seed = Hex.encode(Curve25519.Signing.PrivateKey().rawRepresentation)
    static var pub: String { PBoxPackage.publicKeyHex(forSeedHex: seed)! }

    func stage(dev: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pkg-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("UI/PBoxMod_demo.bundle/Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data(#"{"schema":2,"id":"demo","version":"1.2.3","dev":\#(dev)}"#.utf8).write(to: root.appendingPathComponent("module.json"))
        try Data("ui-binary".utf8).write(to: root.appendingPathComponent("UI/PBoxMod_demo.bundle/Contents/MacOS/PBoxMod_demo"))
        try Data("core-binary".utf8).write(to: root.appendingPathComponent("bin/pbox-mod-demo"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("UI/PBoxMod_demo.bundle/Current").path, withDestinationPath: "Contents")
        return root
    }

    @Test func signThenVerify() throws {
        let root = try stage()
        try PBoxPackage.sign(root, privateKeySeedHex: Self.seed)
        let v = try PBoxPackage.verify(root, allowDev: false, publicKeyHex: Self.pub)
        #expect(v.manifest.id == "demo")
        #expect(v.signed)
    }

    @Test func productionKeyPairMatchesShell() throws {
        // 设置了 PBOX_MODULE_KEY(官方发布机):核对私钥与壳内置公钥一致
        guard let keyPath = ProcessInfo.processInfo.environment["PBOX_MODULE_KEY"] else { return }
        let keyURL = URL(fileURLWithPath: keyPath)
        guard let seed = try? String(contentsOf: keyURL, encoding: .utf8) else { return }
        #expect(PBoxPackage.publicKeyHex(forSeedHex: seed) == PBoxPackage.publicKeyHex)
    }

    @Test func tamperedFileRejected() throws {
        let root = try stage()
        try PBoxPackage.sign(root, privateKeySeedHex: Self.seed)
        try Data("evil".utf8).write(to: root.appendingPathComponent("bin/pbox-mod-demo"))
        #expect(throws: PBoxPackage.VerifyError.fileHashMismatch("bin/pbox-mod-demo")) {
            try PBoxPackage.verify(root, allowDev: false, publicKeyHex: Self.pub)
        }
    }

    @Test func extraAndMissingFilesRejected() throws {
        let root = try stage()
        try PBoxPackage.sign(root, privateKeySeedHex: Self.seed)
        try Data("x".utf8).write(to: root.appendingPathComponent("bin/extra"))
        #expect(throws: PBoxPackage.VerifyError.extraFile("bin/extra")) { try PBoxPackage.verify(root, allowDev: false, publicKeyHex: Self.pub) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("bin/extra"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("bin/pbox-mod-demo"))
        #expect(throws: PBoxPackage.VerifyError.missingFile("bin/pbox-mod-demo")) { try PBoxPackage.verify(root, allowDev: false, publicKeyHex: Self.pub) }
    }

    @Test func wrongKeyRejected() throws {
        let root = try stage()
        try PBoxPackage.sign(root, privateKeySeedHex: Self.seed)
        #expect(throws: PBoxPackage.VerifyError.signatureInvalid) { try PBoxPackage.verify(root, allowDev: false) }
    }

    @Test func versionSwapRejected() throws {
        let root = try stage()
        try PBoxPackage.sign(root, privateKeySeedHex: Self.seed)
        // 改 module.json 版本号:文件哈希先不符(module.json 也在清单里)
        try Data(#"{"schema":2,"id":"demo","version":"9.9.9"}"#.utf8).write(to: root.appendingPathComponent("module.json"))
        #expect(throws: (any Error).self) { try PBoxPackage.verify(root, allowDev: false, publicKeyHex: Self.pub) }
    }

    @Test func symlinkEscapeRejected() throws {
        let root = try stage()
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("bin/escape").path, withDestinationPath: "/etc/passwd")
        #expect(throws: PBoxPackage.VerifyError.unsafePath("bin/escape")) { try PBoxPackage.hashTree(root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("bin/escape"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("bin/dangling").path, withDestinationPath: "nowhere/x")
        #expect(throws: PBoxPackage.VerifyError.unsafePath("bin/dangling")) { try PBoxPackage.hashTree(root) }
    }

    @Test func devPackageNeedsDeveloperMode() throws {
        let root = try stage(dev: true)
        #expect(throws: PBoxPackage.VerifyError.devPackageNotAllowed) { try PBoxPackage.verify(root, allowDev: false) }
        let v = try PBoxPackage.verify(root, allowDev: true)
        #expect(!v.signed)
    }

    @Test func uiFingerprintTracksUIOnly() throws {
        let a = try stage()
        try PBoxPackage.sign(a, privateKeySeedHex: Self.seed)
        let fa = try PBoxPackage.verify(a, allowDev: false, publicKeyHex: Self.pub).uiFingerprint
        try Data("core-v2".utf8).write(to: a.appendingPathComponent("bin/pbox-mod-demo"))
        try PBoxPackage.sign(a, privateKeySeedHex: Self.seed)
        #expect(try PBoxPackage.verify(a, allowDev: false, publicKeyHex: Self.pub).uiFingerprint == fa, "只改逻辑进程,UI 指纹不变 → 可热更")
        try Data("ui-v2".utf8).write(to: a.appendingPathComponent("UI/PBoxMod_demo.bundle/Contents/MacOS/PBoxMod_demo"))
        try PBoxPackage.sign(a, privateKeySeedHex: Self.seed)
        #expect(try PBoxPackage.verify(a, allowDev: false, publicKeyHex: Self.pub).uiFingerprint != fa, "改了界面 → 下次启动生效")
    }

    @Test func v1ManifestRejected() throws {
        let root = try stage()
        try Data(#"{"schema":1,"id":"demo","version":"0.3.0"}"#.utf8).write(to: root.appendingPathComponent("module.json"))
        #expect(throws: (any Error).self) { try PBoxPackage.verify(root, allowDev: true) }
    }
}
