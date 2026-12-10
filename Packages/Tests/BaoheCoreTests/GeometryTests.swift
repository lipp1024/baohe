import CoreGraphics
import Foundation
import Testing

@testable import BaoheCore

/// 典型双屏:内建 Retina(2x,1512×982 点)为主屏;外接 1x(1920×1080 点)在左侧且更高(负坐标)。
let builtin = DisplayGeometry(
    id: 1, uuid: "BUILTIN", frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
    visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945), scale: 2, isPrimary: true)
let external = DisplayGeometry(
    id: 2, uuid: "EXT", frame: CGRect(x: -1920, y: -98, width: 1920, height: 1080),
    visibleFrame: CGRect(x: -1920, y: -98, width: 1920, height: 1055), scale: 1, isPrimary: false)
let displays = [builtin, external]

@Suite("放置几何(多屏 / 混合缩放 / 负坐标)")
struct PlacementTests {
    @Test func roundTripOnSameDisplay() throws {
        let f = CGRect(x: -1500, y: 300, width: 400, height: 300)
        let p = try #require(PlacementMath.placement(for: f, displays: displays))
        #expect(p.displayUUID == "EXT")
        let back = try #require(PlacementMath.frame(for: p, displays: displays))
        #expect(abs(back.minX - f.minX) < 0.5 && abs(back.minY - f.minY) < 0.5)
        #expect(back.size == f.size)
    }

    @Test func missingDisplayFallsBackToPrimaryInsideVisibleArea() throws {
        let p = Placement(displayUUID: "GONE", nx: 1, ny: 1, width: 3000, height: 200)
        let r = try #require(PlacementMath.frame(for: p, displays: displays))
        #expect(builtin.visibleFrame.contains(r), "必须完整落在主屏可见区")
        #expect(r.width == builtin.visibleFrame.width, "超宽窗口被缩到屏宽")
    }

    @Test func clampKeepsWindowOnScreen() {
        let r = PlacementMath.clamp(CGRect(x: 1400, y: 900, width: 300, height: 200), into: builtin.visibleFrame)
        #expect(builtin.visibleFrame.contains(r))
    }

    @Test func displayForRectPrefersLargestOverlap() {
        let straddle = CGRect(x: -100, y: 100, width: 400, height: 300)  // 大半在内建屏
        #expect(PlacementMath.display(for: straddle, in: displays)?.uuid == "BUILTIN")
        let offscreen = CGRect(x: -5000, y: 100, width: 10, height: 10)
        #expect(PlacementMath.display(for: offscreen, in: displays)?.uuid == "EXT", "都不相交取最近")
    }

    @Test func panelStaysOnButtonsScreen() {
        // 状态栏按钮在外接屏菜单栏最右侧:面板必须在外接屏内、不越界到内建屏
        let button = CGRect(x: -40, y: 957, width: 30, height: 24)
        let r = PlacementMath.panelFrame(below: button, size: CGSize(width: 360, height: 500), on: external)
        #expect(external.visibleFrame.contains(r))
        #expect(r.maxY <= button.minY)
    }

    @Test func legacyPhysicalCoordinatesMixedScale() throws {
        // 0.4.x 在内建 2x 屏存了窗口左上角物理坐标 (400, 200) → 点 (200, 100)(CG 左上原点)
        let p = try #require(PlacementMath.legacyPhysicalTopLeft(px: 400, py: 200, displays: displays))
        #expect(p == CGPoint(x: 200, y: 982 - 100))
        // 外接 1x 屏在左:CG 原点 (-1920, 982-982=0)... 其 CG y = 主屏高 - frame.maxY = 0
        let q = try #require(PlacementMath.legacyPhysicalTopLeft(px: -1000, py: 50, displays: displays))
        #expect(q == CGPoint(x: -1000, y: 982 - 50))
        #expect(PlacementMath.legacyPhysicalTopLeft(px: 99_999, py: 0, displays: displays) == nil)
    }
}

@Suite("加速键")
struct AcceleratorTests {
    @Test func parsesRecorderStrings() throws {
        let a = try #require(Accelerator("Cmd+Shift+Space"))
        #expect(a.modifiers == [.cmd, .shift])
        #expect(a.key == "Space")
        #expect(a.keyCode == 0x31)
        #expect(a.description == "Cmd+Shift+Space")
        #expect(a.displayString == "⇧⌘Space")
        #expect(Accelerator("Cmd+Shift+2")?.keyCode == 0x13)
        #expect(Accelerator("Cmd+Alt+\\")?.keyCode == 0x2A)
        #expect(Accelerator("Ctrl+F5")?.keyCode == 0x60)
        #expect(Accelerator("Cmd+ArrowUp")?.keyCode == 0x7E)
    }

    @Test func aliasesAndCase() {
        #expect(Accelerator("command+option+a") == Accelerator("Cmd+Alt+A"))
        #expect(Accelerator("CmdOrCtrl+Shift+v")?.description == "Cmd+Shift+V")
        #expect(Accelerator("Control+Return")?.description == "Ctrl+Enter")
    }

    @Test func rejectsInvalid() {
        #expect(Accelerator("") == nil, "空串 = 停用")
        #expect(Accelerator("Cmd+Shift") == nil)
        #expect(Accelerator("Cmd+Nope") == nil)
        #expect(Accelerator("A+Cmd") == nil)
    }

    @Test func secureModifier() {
        #expect(Accelerator("Cmd+Shift+A")!.hasSecureModifier)
        #expect(!Accelerator("Alt+Shift+A")!.hasSecureModifier)
    }
}
