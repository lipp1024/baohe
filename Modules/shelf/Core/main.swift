import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:文件暂存柜(逻辑进程)。引用式暂存(不复制文件),列表在 data_dir/shelf.json(格式与 0.4.x 相同)。
// 清空并删除原文件时**移到废纸篓**(0.4.x 是永久删除,误操作无法找回)。

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

actor ShelfStore {
    let url: URL
    private var seq = 0

    init(dir: URL) {
        url = dir.appendingPathComponent("shelf.json")
    }

    private func load() -> [ShelfItem] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([ShelfItem].self, from: $0) } ?? []
    }

    private func save(_ items: [ShelfItem]) {
        if let d = try? JSONEncoder().encode(items) { try? atomicWrite(d, to: url) }
    }

    func add(_ paths: [String]) -> [ShelfItem] {
        var items = load()
        let fm = FileManager.default
        for p in paths where !items.contains(where: { $0.path == p }) {  // 同一路径不重复
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            let u = URL(fileURLWithPath: p)
            let size = isDir.boolValue ? 0 : (((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0)
            seq += 1
            items.insert(
                ShelfItem(id: "\(nowMs())_\(seq)", name: u.lastPathComponent, path: p, size: size,
                          ext: isDir.boolValue ? "folder" : u.pathExtension.lowercased(), isDir: isDir.boolValue, added: nowMs()),
                at: 0)  // 新加入排最前
        }
        save(items)
        return items
    }

    /// 原文件已不在则顺手清掉记录
    func list() -> [ShelfItem] {
        let items = load()
        let alive = items.filter { FileManager.default.fileExists(atPath: $0.path) }
        if alive.count != items.count { save(alive) }
        return alive
    }

    /// 移除单项:只去记录,不动原文件
    func remove(_ id: String) -> [ShelfItem] {
        let items = load().filter { $0.id != id }
        save(items)
        return items
    }

    func clear(_ mode: String) -> [ShelfItem] {
        if mode == "delete" {
            for it in load() { try? FileManager.default.trashItem(at: URL(fileURLWithPath: it.path), resultingItemURL: nil) }
        }
        save([])
        return []
    }
}

/// 一次性收编 0.2.7 旧数据($A 根下 shelf.json):复制不搬移,幂等。
func adoptLegacy(_ dir: URL) {
    let fm = FileManager.default
    let marker = dir.appendingPathComponent(".legacy_adopted")
    guard !fm.fileExists(atPath: marker.path) else { return }
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let appData = dir.deletingLastPathComponent().deletingLastPathComponent()
    for name in ["shelf.json", "shelf_pos.json"] {
        let src = appData.appendingPathComponent(name), dst = dir.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) { try? fm.copyItem(at: src, to: dst) }
    }
    try? Data("ok".utf8).write(to: marker)
}

ModuleRuntime.run(id: "shelf", version: "1.0.1") { ctx in
    adoptLegacy(ctx.dataDirectory)
    let store = ShelfStore(dir: ctx.dataDirectory)
    var r = Router()
    r.on("shelf.add", params: ShelfPaths.self) { p, _ in await store.add(p.paths) }
    r.on("shelf.list") { _, _ in try JSONValue(encoding: await store.list()) }
    r.on("shelf.remove", params: ShelfID.self) { p, _ in await store.remove(p.id) }
    r.on("shelf.clear", params: ShelfClear.self) { p, _ in await store.clear(p.mode) }
    for m in ["mod.settingsChanged", "mod.wake"] { r.on(m) { _, _ in .null } }
    return r
}
