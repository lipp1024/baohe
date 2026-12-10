import Foundation
import NoteKit
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:悬浮笔记(逻辑进程)。数据格式与 0.4.x 完全一致(见 NoteKit/NoteStore):
// dataDir/notes/ 下 note_names.json、floating_note_frame_{id}.json;笔记 .md 与 images/ 在存储目录
// (设置 saveDir 或元数据目录)。
// 窗口编排在 UI bundle(多窗口 NSPanel),这里只管文件。

func saveDir(_ settings: JSONValue) -> String {
    settings["moduleSettings"]?["note"]?["saveDir"]?.stringValue ?? ""
}

/// 参数里的窗口 → 笔记编号(`win` 是 0.4.x 的 label;也接受 `id` 整数)
func id(_ p: JSONValue) -> Int {
    if let w = p["win"]?.stringValue { return NoteLabel.id(w) }
    if let i = p["id"]?.intValue { return max(1, Int(i)) }
    return 1
}

func str(_ p: JSONValue, _ k: String) throws -> String {
    guard let s = p[k]?.stringValue else { throw RPCError(RPC.invalidParams, "缺少 \(k)") }
    return s
}

func enc<T: Encodable>(_ v: T) throws -> JSONValue { try JSONValue(encoding: v) }

ModuleRuntime.run(id: "note", version: "1.0.1") { ctx in
    let (dataDir, isolated): (URL, Bool) = {
        #if DEBUG
            // 自检实例与别的开发实例共用 Dev 数据目录:自检时笔记落到自检输出目录,不碰真实笔记
            let env = ProcessInfo.processInfo.environment
            if let st = env["PBOX_SELFTEST"], !st.isEmpty, (env["PBOX_SELFTEST_MODULES"] ?? "").split(separator: ",").contains("note") {
                return (URL(fileURLWithPath: st).appendingPathComponent("note-data", isDirectory: true), true)
            }
        #endif
        return (ctx.dataDirectory, false)
    }()
    let store = NoteStore(dataDir: dataDir, saveDir: isolated ? "" : saveDir(ctx.hello.settings))
    let host = ctx.host
    host.log("就绪:存储目录 \(store.storageDir.path)")

    var r = Router()

    // ----- 笔记数据 -----
    let load: Router.Handler = { p, _ in
        let i = id(p)
        return try enc(store.load(i))
    }
    r.on("note.load", load)
    r.on("note.read", load)

    let write: Router.Handler = { p, _ in
        let md = try str(p, "markdown")
        if let path = p["path"]?.stringValue, !path.isEmpty { return .bool(store.write(path: path, markdown: md)) }
        store.save(id(p), markdown: md)
        return .bool(true)
    }
    r.on("note.save", write)
    r.on("note.write", write)

    r.on("note.saveImage") { p, _ in
        guard let d = NoteStore.decodeDataURL(try str(p, "dataUrl")) else { return .null }
        return store.saveImage(id(p), data: d.data, ext: d.ext, notePath: p["notePath"]?.stringValue).map { .string($0) } ?? .null
    }
    r.on("note.rename") { p, _ in
        try enc(store.rename(id(p), name: try str(p, "name")))
    }
    r.on("note.saveUiState") { p, _ in
        store.saveUIState(
            id(p), collapsed: p["collapsed"]?.boolValue ?? false,
            expandedW: p["expandedW"]?.intValue.map { Int($0) }, expandedH: p["expandedH"]?.intValue.map { Int($0) })
        return .null
    }
    r.on("note.openDir") { _, _ in
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [store.storageDir.path]
        try? proc.run()
        return .null
    }
    r.on("note.tree") { _, _ in try enc(store.tree()) }
    r.on("note.delete") { p, _ in
        let path = try str(p, "path")
        return .bool(store.delete(path: path))
    }
    let create: Router.Handler = { p, _ in
        try enc(store.newInPlace(id(p)))
    }
    r.on("note.newInPlace", create)
    r.on("note.create", create)
    r.on("note.renameFile") { p, _ in
        store.renameFile(path: try str(p, "path"), name: try str(p, "name")).map { .string($0) } ?? .null
    }
    r.on("note.search") { p, _ in
        try enc(store.search(p["query"]?.stringValue ?? ""))
    }

    // ----- 窗口编排用(UI 调) -----
    r.on("note.storageDir") { _, _ in .string(store.storageDir.path) }
    r.on("note.setFile") { p, _ in
        guard let doc = store.setFile(id(p), path: try str(p, "path")) else { return .null }
        return try enc(doc)
    }
    r.on("note.frameGet") { p, _ in
        guard let f = store.loadFrame(id(p)) else { return .null }
        return try enc(f)
    }
    r.on("note.frameChanged") { p, _ in
        if let x = p["x"]?.intValue, let y = p["y"]?.intValue, let w = p["w"]?.intValue, let h = p["h"]?.intValue {
            store.frameChanged(id(p), x: Int(x), y: Int(y), w: Int(w), h: Int(h))
        }
        return .null
    }

    // ----- 联动服务(manifest services.provides) -----
    r.on("note.createFromText") { p, host in
        let text = try str(p, "text")
        let source = p["source"]?.stringValue ?? "联动"
        let path = store.appendText(text, source: source)
        host.log("联动追加文本(来自\(source))")
        // 让界面显示窗口 1 并重载(日历 / 暂存柜「记到笔记」后直接看到)
        host.emit("open", ["id": 1, "path": .string(path)])
        return ["ok": true]
    }

    // ----- 框架生命周期 -----
    r.on("mod.settingsChanged") { p, _ in
        if !isolated { store.saveDir = saveDir(p) }
        return .null
    }
    r.on("mod.wake") { _, _ in .null }
    return r
}
