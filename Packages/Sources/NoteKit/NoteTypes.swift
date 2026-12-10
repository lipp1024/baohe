import Foundation

// 悬浮笔记的数据类型。JSON 键与 0.4.x `modules/note/core/src/note.rs` 的 serde(camelCase)输出逐一对应,
// 逻辑进程与界面共用(界面经 RPC 收到的就是这些)。

/// 一篇打开的笔记(note.load / note.rename / note.setFile / note.newInPlace 的返回)。
public struct NoteDoc: Codable, Sendable, Equatable {
    public var id: Int
    /// 文件名(含 .md)
    public var title: String
    public var markdown: String
    /// 绝对路径
    public var path: String
    public var collapsed: Bool
    public var expandedW: Int?
    public var expandedH: Int?

    public init(id: Int, title: String, markdown: String, path: String, collapsed: Bool = false, expandedW: Int? = nil, expandedH: Int? = nil) {
        self.id = id
        self.title = title
        self.markdown = markdown
        self.path = path
        self.collapsed = collapsed
        self.expandedW = expandedW
        self.expandedH = expandedH
    }
}

/// 侧栏目录树节点:目录带 children,文件为叶子(children 为空时不输出,与 serde skip_serializing_if 一致)。
public struct NoteTreeNode: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var path: String
    public var dir: Bool
    public var children: [NoteTreeNode]

    public var id: String { path }

    public init(name: String, path: String, dir: Bool, children: [NoteTreeNode] = []) {
        self.name = name
        self.path = path
        self.dir = dir
        self.children = children
    }

    enum CodingKeys: String, CodingKey { case name, path, dir, children }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        dir = try c.decodeIfPresent(Bool.self, forKey: .dir) ?? false
        children = try c.decodeIfPresent([NoteTreeNode].self, forKey: .children) ?? []
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(path, forKey: .path)
        try c.encode(dir, forKey: .dir)
        if !children.isEmpty { try c.encode(children, forKey: .children) }
    }
}

/// 全局搜索命中。
public struct NoteSearchHit: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var path: String
    public var count: Int
    public var snippet: String

    public var id: String { path }

    public init(name: String, path: String, count: Int, snippet: String) {
        self.name = name
        self.path = path
        self.count = count
        self.snippet = snippet
    }
}

/// `floating_note_frame_{id}.json`:窗口框架记忆。x/y/w/h 是 0.4.x(tao)的**物理像素、左上原点**坐标;
/// expandedW/H 是展开态尺寸(同样按物理像素写)。
public struct NoteFrame: Codable, Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    public var collapsed: Bool
    public var expandedW: Int?
    public var expandedH: Int?

    public init(x: Int, y: Int, w: Int, h: Int, collapsed: Bool = false, expandedW: Int? = nil, expandedH: Int? = nil) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.collapsed = collapsed
        self.expandedW = expandedW
        self.expandedH = expandedH
    }

    enum CodingKeys: String, CodingKey { case x, y, w, h, collapsed, expandedW, expandedH }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        x = try c.decode(Int.self, forKey: .x)
        y = try c.decode(Int.self, forKey: .y)
        w = try c.decode(Int.self, forKey: .w)
        h = try c.decode(Int.self, forKey: .h)
        collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
        expandedW = try c.decodeIfPresent(Int.self, forKey: .expandedW)
        expandedH = try c.decodeIfPresent(Int.self, forKey: .expandedH)
    }

    /// 与 serde_json::to_string 逐字节一致的紧凑 JSON(字段顺序同 Rust 结构体,None 写 null)。
    public var serdeJSON: String {
        func opt(_ v: Int?) -> String { v.map(String.init) ?? "null" }
        return "{\"x\":\(x),\"y\":\(y),\"w\":\(w),\"h\":\(h),\"collapsed\":\(collapsed),\"expandedW\":\(opt(expandedW)),\"expandedH\":\(opt(expandedH))}"
    }
}
