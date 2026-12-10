import Foundation
import PBoxProto
import Testing

@testable import BaoheCore

@Suite("settings.json 兼容(移植 settings.rs migrate_tests + 新增回滚/透传)")
struct SettingsTests {
    @Test func tolerantParseRescuesGoodFields() {
        // lanPort 类型坏 + cards 混入坏条目;其余字段完整保留
        let text = """
            {
              "appearance": "dark",
              "lanPort": "not-a-number",
              "clipboardRetentionDays": 30,
              "hotkeys": {"panel": "Cmd+Shift+Space"},
              "cards": [
                {"id": "calendar", "visible": true, "collapsed": false, "disabled": false, "widget": false},
                {"id": 42},
                {"id": "clipboard", "visible": false, "collapsed": false, "disabled": false, "widget": true}
              ]
            }
            """
        let (s, report) = SettingsCodec.load(text: text)
        #expect(s.appearance == "dark")
        #expect(s.moduleSettings["clipboard"]?["retentionDays"] == .int(30))
        #expect(s.moduleSettings["lanshare"]?["port"] == .int(8787), "坏旧字段回 serde 默认")
        #expect(s.cards.count == 2)
        #expect(s.cards.contains { $0.id == "clipboard" && $0.widget })
        #expect(report.dropped.contains("lanPort"))
    }

    @Test func garbageFallsBackToFreshInstall() {
        let (s, report) = SettingsCodec.load(text: "not json at all")
        #expect(s.appearance == "system")
        #expect(report.unreadable)
        // 全新安装默认:保留期 1 天、截图浮窗关
        #expect(s.moduleSettings["clipboard"]?["retentionDays"] == .int(1))
        #expect(s.moduleSettings["screenshot"]?["float"] == .bool(false))
    }

    @Test func missingFileIsFreshInstall() {
        let (s, _) = SettingsCodec.load(text: nil)
        #expect(s.hotkeys == ["panel": "Cmd+Shift+Space"])
        #expect(s.cards.isEmpty)
        #expect(s.trayMode == "calendar")
    }

    @Test func existingFileMissingLegacyKeysUsesSerdeDefaults() {
        // 文件存在但缺旧字段:serde 默认(保留期 0 = 永久、截图浮窗开)——与 Rust 行为一致
        let (s, _) = SettingsCodec.load(text: #"{"appearance":"light"}"#)
        #expect(s.moduleSettings["clipboard"]?["retentionDays"] == .int(0))
        #expect(s.moduleSettings["screenshot"]?["float"] == .bool(true))
    }

    @Test func migrationNeverOverwritesExistingModuleSettings() {
        let text = #"{"preventSleep": true, "moduleSettings": {"battery": {"preventSleep": false, "custom": 7}}}"#
        let (s, _) = SettingsCodec.load(text: text)
        #expect(s.moduleSettings["battery"]?["preventSleep"] == .bool(false), "已有值不覆盖")
        #expect(s.moduleSettings["battery"]?["custom"] == .int(7))
        #expect(s.moduleSettings["battery"]?["refreshSec"] == .int(60), "缺的补齐")
    }

    @Test func legacyDisplayMigration() {
        let text = #"{"cards":[{"id":"battery","visible":true,"display":"widget"},{"id":"note","visible":true,"display":"hotkey"},{"id":"calendar","visible":true,"display":"card"}]}"#
        let (s, _) = SettingsCodec.load(text: text)
        #expect(s.cards[0] == CardPref(id: "battery", visible: false, widget: true))
        #expect(s.cards[1] == CardPref(id: "note", visible: false))
        #expect(s.cards[2] == CardPref(id: "calendar", visible: true))
    }

    @Test func legacyAIKeyBecomesProvider() {
        let text = #"{"aiKey":"sk-1","aiBaseUrl":"https://api.anthropic.com","aiModel":""}"#
        let (s, _) = SettingsCodec.load(text: text, newID: { "fixed-id" })
        #expect(s.aiProviders.count == 1)
        #expect(s.aiProviders[0].apiKey == "sk-1")
        #expect(s.aiProviders[0].flavor == "anthropic")
        #expect(s.aiProviders[0].defaultModel == "claude-haiku-4-5-20251001")
        #expect(s.aiDefaultProvider == "fixed-id")
    }

    @Test func hotkeyRenameKeepsEmptyStringAsDisabled() {
        let text = #"{"hotkeys":{"screenshot":"","clipboard":"Cmd+Shift+V","note.toggle":"Cmd+Shift+N","note":"Cmd+Alt+N"}}"#
        let (s, _) = SettingsCodec.load(text: text)
        #expect(s.hotkeys["screenshot.take"] == "", "空串 = 用户停用,必须保留")
        #expect(s.hotkeys["clipboard.toggleHistory"] == "Cmd+Shift+V")
        #expect(s.hotkeys["note.toggle"] == "Cmd+Shift+N", "新键已有值不被旧键覆盖")
        #expect(s.hotkeys["note"] == nil)
        #expect(s.hotkeys["panel"] == "Cmd+Shift+Space")
    }

    @Test func unknownKeysRoundTripAndLegacyKeysAreConsumed() throws {
        let text = #"{"appearance":"dark","futureField":{"x":[1,2.5]},"lanPort":9000,"serverBaseUrl":"http://x"}"#
        let (s, _) = SettingsCodec.load(text: text)
        let out = try JSONDecoder().decode(JSONValue.self, from: SettingsCodec.encode(s))
        #expect(out["futureField"] == .object(["x": .array([.int(1), .double(2.5)])]))
        #expect(out["lanPort"] == nil, "旧字段被消费,不再写出(与 0.4.x 一致)")
        #expect(out["serverBaseUrl"] == nil)
        #expect(out["moduleSettings"]?["lanshare"]?["port"] == .int(9000))
    }

    @Test func writtenFileReloadsIdentically() throws {
        var s = Settings()
        s.cards = [CardPref(id: "calendar", visible: true), CardPref(id: "petisland", collapsed: true)]
        s.hotkeys["screenshot.take"] = ""
        s.moduleSettings["petisland"] = .object(["lanCfg": .object(["port": .int(1)])])
        s.aiProviders = [AIProvider(id: "p", name: "A", apiKey: "k", models: ["m1"])]
        let text = String(decoding: try SettingsCodec.encode(s), as: UTF8.self)
        let (back, report) = SettingsCodec.load(text: text)
        #expect(report.dropped.isEmpty)
        #expect(back.cards == s.cards)
        #expect(back.hotkeys == s.hotkeys)
        #expect(back.aiProviders == s.aiProviders)
        #expect(back.moduleSettings["petisland"] == s.moduleSettings["petisland"])
    }

    @Test func integersStayIntegersForRustReaders() throws {
        var s = Settings()
        s.moduleSettings["sysmon"] = .object(["refreshSec": .int(2)])
        s.updateLastCheckAt = 1_760_000_000
        let text = String(decoding: try SettingsCodec.encode(s), as: UTF8.self)
        #expect(text.contains("\"refreshSec\" : 2") || text.contains("\"refreshSec\":2"))
        #expect(!text.contains("2.0"))
    }

    @Test func maskedHidesSecretsButKeepsShape() {
        var s = Settings()
        s.aiProviders = [AIProvider(id: "p1", baseUrl: "https://api.example.com", apiKey: "sk-secret"), AIProvider(id: "p2")]
        s.moduleSettings["screenshot"] = .object(["youdaoSecret": "abc", "youdaoKey": "pub"])
        let v = SettingsCodec.masked(s, secretKeys: [("screenshot", "youdaoSecret")])
        let ps = v["aiProviders"]?.arrayValue ?? []
        #expect(ps.count == 2)
        #expect(ps[0]["apiKey"] == .string(maskedSecret))
        #expect(ps[0]["baseUrl"] == "https://api.example.com")
        #expect(ps[1]["apiKey"] == "", "空 key 不加哨兵")
        #expect(v["moduleSettings"]?["screenshot"]?["youdaoSecret"] == .string(maskedSecret))
        #expect(v["moduleSettings"]?["screenshot"]?["youdaoKey"] == "pub")
        #expect(!v.compactString().contains("sk-secret"))
        #expect(!v.compactString().contains("abc"))
    }

    @Test func savingMaskedCopyRestoresAllSecrets() {
        // 0.4.x bug:脱敏副本回存会把模块 secretKeys 冲成哨兵。原生版两类密钥都恢复。
        var current = Settings()
        current.aiProviders = [AIProvider(id: "p1", apiKey: "sk-real")]
        current.moduleSettings["screenshot"] = .object(["youdaoSecret": "real-secret", "ocrMode": "offline"])
        let keys = [(module: "screenshot", key: "youdaoSecret")]
        let maskedCopy = SettingsCodec.load(text: String(decoding: try! JSONEncoder().encode(SettingsCodec.masked(current, secretKeys: keys)), as: UTF8.self)).0
        var edited = maskedCopy
        edited.appearance = "dark"
        let saved = SettingsCodec.restoringSecrets(edited, current: current, secretKeys: keys)
        #expect(saved.aiProviders[0].apiKey == "sk-real")
        #expect(saved.moduleSettings["screenshot"]?["youdaoSecret"] == "real-secret")
        #expect(saved.appearance == "dark")
    }
}

@Suite("卡片对账(移植 reconcile tests + 休眠卡片)")
struct CardReconcilerTests {
    func pref(_ id: String, _ visible: Bool) -> CardPref { CardPref(id: id, visible: visible) }

    @Test func keepsPrefsAndOrder() {
        #expect(CardReconciler.reconcile(cards: [pref("calendar", true), pref("battery", false)], installed: ["battery", "calendar"]) == nil)
    }

    @Test func appendsNewAsUnplaced() {
        let next = CardReconciler.reconcile(cards: [pref("calendar", true)], installed: ["calendar", "vibeusage"])!
        #expect(next.map(\.id) == ["calendar", "vibeusage"])
        #expect(next[0].visible)
        #expect(!next[1].visible && !next[1].widget)
    }

    @Test func removesUninstalledOnly() {
        let next = CardReconciler.reconcile(cards: [pref("calendar", true), pref("screenshot", true)], installed: ["calendar"])!
        #expect(next.map(\.id) == ["calendar"])
    }

    @Test func dormantCardsSurvive() {
        let cards = [pref("petisland", true), pref("calendar", true)]
        #expect(CardReconciler.reconcile(cards: cards, installed: ["calendar"], dormant: ["petisland"]) == nil)
    }

    @Test func deduplicates() {
        let next = CardReconciler.reconcile(cards: [pref("a", true), pref("a", false)], installed: ["a"])!
        #expect(next == [pref("a", true)])
    }
}

@Suite("本机真实数据(只读;文件不存在则跳过)")
struct RealDataTests {
    static let real = AppPaths.forBundleID("app.baohe.desktop").settings

    @Test(.enabled(if: FileManager.default.fileExists(atPath: real.path)))
    func realSettingsParseWithoutDrops() throws {
        let text = try String(contentsOf: Self.real, encoding: .utf8)
        let (s, report) = SettingsCodec.load(text: text)
        #expect(report.dropped.isEmpty, "真实配置不应有字段被丢:\(report.dropped)")
        #expect(!report.unreadable)
        // 写出再读回,语义不变
        let (back, r2) = SettingsCodec.load(text: String(decoding: try SettingsCodec.encode(s), as: UTF8.self))
        #expect(r2.dropped.isEmpty)
        #expect(back == s)
    }
}

/// 回滚安全:原生版写出的 settings.json 必须能被 0.4.8 的 serde **快路径**直接解析(不触发 tolerant 兜底)。
/// 夹具由本测试生成并与编码器保持同步;Rust 侧测试 `swift_written_settings_parse_fast_path`
/// (apps/shell/src-tauri/src/settings.rs)读同一文件验证。
@Suite("回滚夹具")
struct RollbackFixtureTests {
    static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/swift_written_settings.json")
    }

    static func sample() -> Settings {
        var s = Settings()
        s.cards = [CardPref(id: "calendar", visible: true), CardPref(id: "petisland", collapsed: true, disabled: true, widget: true)]
        s.appearance = "dark"
        s.trayMode = "battery"
        s.launchAtLogin = true
        s.hotkeys = ["panel": "", "screenshot.take": "Cmd+Shift+A", "clipboard.toggleHistory": "Cmd+Shift+V"]
        s.aiProviders = [AIProvider(id: "p1", name: "Anthropic", baseUrl: "https://api.anthropic.com", apiKey: "sk-x", flavor: "anthropic", models: ["m1", "m2"], defaultModel: "m1")]
        s.aiDefaultProvider = "p1"
        s.updateLastCheckAt = 1_760_000_000
        s.moduleUpdateLastCheckAt = 1_760_000_001
        s.tutorialDone = true
        s.developerMode = true
        s.lastAppVersion = "1.0.0"
        s.moduleSettings = [
            "sysmon": ["refreshSec": 2],
            "screenshot": ["float": false, "borderWidth": 3, "tools": ["mosaic": false], "youdaoSecret": "s"],
            "petisland": ["lanCfg": ["port": 9, "ratio": 0.5]],
        ]
        s.extras = ["futureKey": ["x": 1]]
        return s
    }

    @Test func fixtureMatchesEncoder() throws {
        let encoded = try SettingsCodec.encode(Self.sample())
        if ProcessInfo.processInfo.environment["UPDATE_FIXTURES"] == "1" {
            try encoded.write(to: Self.fixtureURL)
        }
        let onDisk = try Data(contentsOf: Self.fixtureURL)
        #expect(onDisk == encoded, "编码器变了:UPDATE_FIXTURES=1 swift test 重新生成并跑 Rust 侧回滚测试")
    }
}
