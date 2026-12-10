import Foundation

/// 卡片偏好 ↔ 安装状态对账(壳侧唯一写入点,窗口一律只读;见 lessons #2)。
///
/// 与 0.4.x `reconcile_cards_list` 的差别:原生版有「休眠」卡片——`known` 里是 v1 时代装过、
/// 但还没有原生版本的模块 id(仓库外模块、尚未移植的模块)。它们的偏好原样保留、只是不显示,
/// 回滚到 0.4.x 时面板依旧完整。
public enum CardReconciler {
    /// - Parameters:
    ///   - installed: 当前原生版已装的模块 id(按安装顺序)
    ///   - dormant: 需保留但不运行的模块 id(v1 已装、无原生版)
    /// - Returns: 有变化时返回新数组,无变化返回 nil
    public static func reconcile(cards: [CardPref], installed: [String], dormant: Set<String> = []) -> [CardPref]? {
        var next: [CardPref] = []
        next.reserveCapacity(cards.count)
        var seen = Set<String>()
        for c in cards where (installed.contains(c.id) || dormant.contains(c.id)) && !seen.contains(c.id) {
            next.append(c)
            seen.insert(c.id)
        }
        var changed = next.count != cards.count
        for id in installed where !seen.contains(id) {
            next.append(CardPref(id: id))
            seen.insert(id)
            changed = true
        }
        return changed ? next : nil
    }
}
