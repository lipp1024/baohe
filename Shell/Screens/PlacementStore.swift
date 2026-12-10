import AppKit
import BaoheCore

/// 窗口位置记忆:`$A/native/placements.json`,键如 "mod-{module}-{window}"。
/// 存「显示器 UUID + 归一化位置 + 点尺寸」,换分辨率/换排列/拔插后仍落在可见区。
/// 首次启动把 0.4.x 的 `module_win_pos.json`(物理像素)换算进来(原文件只读保留)。
@MainActor
final class PlacementStore {
    private let url: URL
    private var map: [String: Placement] = [:]
    /// 0.4.x 迁来的窗口左上角(点坐标),窗口首次显示且无新记录时使用一次
    private var legacyTopLefts: [String: CGPoint] = [:]
    private var saveTask: Task<Void, Never>?

    init(paths: AppPaths, displays: [DisplayGeometry], migrateLegacy: Bool) {
        url = paths.placements
        if let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: Placement].self, from: d) {
            map = m
        }
        if migrateLegacy { importLegacy(paths: paths, displays: displays) }
    }

    func frame(for key: String, size: CGSize, displays: [DisplayGeometry]) -> CGRect? {
        if var p = map[key] {
            if size != .zero, p.width <= 0 || p.height <= 0 {
                p.width = size.width
                p.height = size.height
            }
            return PlacementMath.frame(for: p, displays: displays)
        }
        if let tl = legacyTopLefts.removeValue(forKey: key) {
            let r = CGRect(x: tl.x, y: tl.y - size.height, width: size.width, height: size.height)
            if let d = PlacementMath.display(for: r, in: displays) { return PlacementMath.clamp(r, into: d.visibleFrame) }
        }
        return nil
    }

    func save(_ key: String, frame: CGRect, displays: [DisplayGeometry]) {
        guard let p = PlacementMath.placement(for: frame, displays: displays) else { return }
        map[key] = p
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled, let data = try? JSONEncoder().encode(self.map) else { return }
            try? AtomicFile.write(data, to: self.url)
        }
    }

    private func importLegacy(paths: AppPaths, displays: [DisplayGeometry]) {
        var sources: [String: [Double]] = [:]
        if let d = try? Data(contentsOf: paths.legacyWindowPositions), let m = try? JSONDecoder().decode([String: [Double]].self, from: d) {
            sources = m
        }
        if let d = try? Data(contentsOf: paths.legacyShelfPosition), let xy = try? JSONDecoder().decode([Double].self, from: d) {
            sources["mod-shelf-shelf"] = xy
        }
        for (key, xy) in sources where xy.count == 2 && map[key] == nil {
            if let p = PlacementMath.legacyPhysicalTopLeft(px: xy[0], py: xy[1], displays: displays) {
                legacyTopLefts[key] = p
            }
        }
    }
}
