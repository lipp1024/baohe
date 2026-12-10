import Foundation
import BaoheCore
import PBoxProto

/// 模块目录 = GitHub 上的一个静态 `catalog.json`(开源后不再有官方服务器)。
/// 地址打包时预埋在 Info.plist `BaoheModuleCatalog`(如 `https://raw.githubusercontent.com/<owner>/<repo>/main/catalog.json`),
/// 为空则只有内置模块 + 本地 .pboxmod。请求不带任何本机标识。
///
/// catalog.json:
/// ```json
/// { "modules": [ { "id": "note", "name": "悬浮笔记", "hint": "…", "symbol": "note", "tint": "#ffd60a",
///   "category": "办公效率", "description": "…", "permissions": [], "version": "1.0.2", "minShell": "2.0.0",
///   "size": 123456, "notes": "更新说明", "url": "https://github.com/…/note-1.0.2.pboxmod", "sha256": "…" } ] }
/// ```
/// `url` 可写相对路径(相对 catalog.json 所在目录)。包本身仍要过 .pboxmod 的 ed25519 签名 + 代码签名校验(ModuleInstaller)。
struct ModuleCatalog: Sendable {
    let url: URL?
    let shellVersion: String

    static func configured(shellVersion: String) -> ModuleCatalog {
        let raw = ProcessInfo.processInfo.environment["PBOX_MODULE_CATALOG"]
            ?? (Bundle.main.object(forInfoDictionaryKey: "BaoheModuleCatalog") as? String) ?? ""
        let s = raw.trimmingCharacters(in: .whitespaces)
        let url = (s.isEmpty || s.hasPrefix("$(")) ? nil : URL(string: s)
        return ModuleCatalog(url: url, shellVersion: shellVersion)
    }

    var isConfigured: Bool { url != nil }

    enum CatalogError: LocalizedError {
        case notConfigured
        case network(String)
        case rejected(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "此版本未配置模块目录,只能使用内置模块或载入本地模块包"
            case .network(let m): return "无法获取模块目录:\(m)"
            case .rejected(let m): return m
            }
        }
    }

    private var session: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.httpAdditionalHeaders = ["User-Agent": "Baohe"]
        return URLSession(configuration: cfg)
    }

    /// 目录(过滤掉要求更高壳版本的条目)
    func modules() async throws -> [CatalogItem] {
        guard let url else { throw CatalogError.notConfigured }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(from: url)
        } catch {
            throw CatalogError.network(error.localizedDescription)
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw CatalogError.network("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        struct R: Decodable { var modules: [CatalogItem] }
        let items = try JSONDecoder().decode(R.self, from: data).modules
        return items.filter { ModuleID.isValid($0.id) && SemVer($0.minShell) <= SemVer(shellVersion) }
    }

    /// 下载模块包到临时文件(调用方负责删除);有 sha256 就校验
    func download(_ item: CatalogItem) async throws -> URL {
        guard let base = url else { throw CatalogError.notConfigured }
        guard let raw = item.url, let src = URL(string: raw, relativeTo: base)?.absoluteURL else {
            throw CatalogError.rejected("目录里「\(item.name)」没有下载地址")
        }
        let (tmp, resp) = try await session.download(from: src)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tmp)
            throw CatalogError.rejected("下载失败(\((resp as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(item.id)-\(UUID().uuidString).pboxmod")
        try FileManager.default.moveItem(at: tmp, to: dest)
        if let want = item.sha256?.lowercased(), !want.isEmpty {
            let got = try UpdateService.sha256(of: dest)
            guard got == want else {
                try? FileManager.default.removeItem(at: dest)
                throw CatalogError.rejected("「\(item.name)」安装包校验失败(sha256 不符)")
            }
        }
        return dest
    }
}

/// 目录条目
struct CatalogItem: Decodable, Hashable, Identifiable {
    var id: String
    var name: String
    var hint: String
    var symbol: String?
    var tint: String
    var category: String
    var description: String
    var details: String?
    var permissions: [String]
    var version: String
    var minShell: String
    var size: Int
    var notes: String?
    var url: String?
    var sha256: String?

    init(id: String, name: String, hint: String = "", symbol: String? = nil, tint: String = "#8e8e93", category: String = "",
         description: String = "", details: String? = nil, permissions: [String] = [], version: String, minShell: String = "1.0.0",
         size: Int = 0, notes: String? = nil, url: String? = nil, sha256: String? = nil) {
        self.id = id
        self.name = name
        self.hint = hint
        self.symbol = symbol
        self.tint = tint
        self.category = category
        self.description = description
        self.details = details
        self.permissions = permissions
        self.version = version
        self.minShell = minShell
        self.size = size
        self.notes = notes
        self.url = url
        self.sha256 = sha256
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        func s(_ k: K) -> String? { try? c.decode(String.self, forKey: k) }
        id = try c.decode(String.self, forKey: .id)
        name = s(.name) ?? id
        hint = s(.hint) ?? ""
        symbol = s(.symbol)
        tint = s(.tint) ?? "#8e8e93"
        category = s(.category) ?? ""
        description = s(.description) ?? ""
        details = s(.details)
        permissions = (try? c.decode([String].self, forKey: .permissions)) ?? []
        version = s(.version) ?? "0.0.0"
        minShell = s(.minShell) ?? "0.0.0"
        size = (try? c.decode(Int.self, forKey: .size)) ?? 0
        notes = s(.notes)
        url = s(.url)
        sha256 = s(.sha256)
    }

    enum K: String, CodingKey { case id, name, hint, symbol, tint, category, description, details, permissions, version, minShell, size, notes, url, sha256 }
}
