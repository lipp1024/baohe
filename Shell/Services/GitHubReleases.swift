import Foundation
import PBoxProto

/// 壳更新源 = GitHub Release(开源后不再有官方服务器)。
/// 仓库地址打包时预埋在 Info.plist `BaoheUpdateRepo`(`owner/repo` 或 `https://github.com/owner/repo`),为空则不检查更新。
/// 不带任何本机标识:只是匿名 GET GitHub 公共 API。
struct GitHubReleases: Sendable {
    let repo: String  // owner/repo

    /// Info.plist 里预埋的仓库;`PBOX_UPDATE_REPO` 环境变量可临时覆盖(调试用)
    static func configured() -> GitHubReleases? {
        let raw = ProcessInfo.processInfo.environment["PBOX_UPDATE_REPO"]
            ?? (Bundle.main.object(forInfoDictionaryKey: "BaoheUpdateRepo") as? String) ?? ""
        guard let repo = normalize(raw) else { return nil }
        return GitHubReleases(repo: repo)
    }

    /// `https://github.com/a/b(.git)(/releases…)` / `github.com/a/b` / `a/b` → `a/b`
    static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("$(") else { return nil }
        for p in ["https://", "http://", "www.", "github.com/"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        if s.hasPrefix("github.com/") { s.removeFirst("github.com/".count) }
        let parts = s.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var name = parts[1]
        if name.hasSuffix(".git") { name.removeLast(4) }
        let ok = { (x: String) in !x.isEmpty && x.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } }
        guard ok(owner), ok(name) else { return nil }
        return "\(owner)/\(name)"
    }

    struct Release: Decodable {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: String
            var size: Int64
            var digest: String?
        }

        var tag_name: String
        var name: String?
        var body: String?
        var draft: Bool
        var prerelease: Bool
        var published_at: String?
        var assets: [Asset]

        /// tag `v2.0.1` / `2.0.1` / `baohe-2.0.1` → `2.0.1`
        var version: String {
            let t = tag_name.trimmingCharacters(in: .whitespaces)
            if let r = t.range(of: #"\d+\.\d+(\.\d+)?"#, options: .regularExpression) { return String(t[r]) }
            return t
        }
    }

    /// 最新可用版本:stable 走 `releases/latest`(GitHub 自动排除草稿/预发布);beta 取列表里最新的(含预发布)
    func latest(beta: Bool) async throws -> Release? {
        let session = URLSession(configuration: .ephemeral)
        func get(_ path: String) async throws -> Data? {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/\(path)")!, timeoutInterval: 20)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("Baohe-Updater", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return nil }  // 还没有任何 release
            if code == 403 || code == 429 { throw RateLimited() }
            guard code == 200 else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "GitHub 返回 \(code)"]) }
            return data
        }
        if beta {
            guard let data = try await get("releases?per_page=10") else { return nil }
            let list = try JSONDecoder().decode([Release].self, from: data).filter { !$0.draft }
            return list.max { SemVer($0.version) < SemVer($1.version) }
        }
        do {
            guard let data = try await get("releases/latest") else { return nil }
            return try JSONDecoder().decode(Release.self, from: data)
        } catch is RateLimited {
            return try await latestViaRedirect()
        }
    }

    struct RateLimited: Error {}

    /// API 被限流(匿名 60 次/小时/IP,公司网络常见)时的兜底:
    /// `github.com/<repo>/releases/latest` 会 302 到 `/releases/tag/<tag>`,安装包按 release.sh 约定命名。
    /// 拿不到 sha256 → 只靠下载后的签名 + Team ID 校验(UpdateService.verify)。
    private func latestViaRedirect() async throws -> Release? {
        let delegate = NoRedirect()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: URL(string: "https://github.com/\(repo)/releases/latest")!, timeoutInterval: 20)
        req.httpMethod = "HEAD"
        let (_, resp) = try await session.data(for: req)
        guard let loc = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let r = loc.range(of: "/releases/tag/") else { return nil }
        let tag = String(loc[r.upperBound...]).removingPercentEncoding ?? String(loc[r.upperBound...])
        var rel = Release(tag_name: tag, name: tag, body: "", draft: false, prerelease: false, published_at: nil, assets: [])
        let v = rel.version
        rel.assets = [.init(name: "Baohe_\(v)_universal.dmg",
                            browser_download_url: "https://github.com/\(repo)/releases/download/\(tag)/Baohe_\(v)_universal.dmg",
                            size: 0, digest: nil)]
        return rel
    }

    /// 选安装包:.dmg 优先 universal,其次本机架构(arm64/aarch64 或 x86_64/intel),最后任意 dmg
    static func pickAsset(_ assets: [Release.Asset]) -> Release.Asset? {
        let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        #if arch(arm64)
            let mine = ["arm64", "aarch64", "apple"]
            let other = ["x86_64", "x64", "intel"]
        #else
            let mine = ["x86_64", "x64", "intel"]
            let other = ["arm64", "aarch64", "apple"]
        #endif
        let lower = { (a: Release.Asset) in a.name.lowercased() }
        return dmgs.first { lower($0).contains("universal") }
            ?? dmgs.first { a in mine.contains { lower(a).contains($0) } }
            ?? dmgs.first { a in !other.contains { lower(a).contains($0) } }
    }

        /// 转成更新弹窗用的 UpdateInfo(sha256 取 GitHub 资产自带的 `digest: sha256:…`)
    func check(currentVersion: String, beta: Bool) async throws -> UpdateInfo {
        var info = UpdateInfo()
        info.currentVersion = currentVersion
        guard let rel = try await latest(beta: beta) else { return info }
        info.version = rel.version
        info.latestVersion = rel.version
        info.notes = rel.body ?? ""
        info.description = info.notes
        if let asset = Self.pickAsset(rel.assets) {
            info.packageUrl = asset.browser_download_url
            info.sizeBytes = asset.size
            if let d = asset.digest, d.lowercased().hasPrefix("sha256:") { info.sha256 = String(d.dropFirst(7)).lowercased() }
        }
        info.available = SemVer(rel.version) > SemVer(currentVersion) && !info.packageUrl.isEmpty
        info.releases = [.init(version: rel.version, notes: info.notes, description: info.notes, mandatory: false)]
        return info
    }
}

/// 更新信息(更新弹窗 / 面板更新点用;字段沿用 0.4.x `UpdateInfo`)。
struct UpdateInfo: Decodable, Equatable, Sendable {
    struct Release: Decodable, Equatable, Sendable, Identifiable {
        var version = ""
        var notes = ""
        var description = ""
        var mandatory = false
        var id: String { version }

        init(version: String = "", notes: String = "", description: String = "", mandatory: Bool = false) {
            self.version = version
            self.notes = notes
            self.description = description
            self.mandatory = mandatory
        }

        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: K.self)
            version = (try? c.decode(String.self, forKey: .version)) ?? ""
            notes = (try? c.decode(String.self, forKey: .notes)) ?? ""
            description = (try? c.decode(String.self, forKey: .description)) ?? ""
            mandatory = (try? c.decode(Bool.self, forKey: .mandatory)) ?? false
        }

        /// 更新说明逐行(空则「暂无更新说明」)
        var lines: [String] {
            let raw = (description.isEmpty ? notes : description).trimmingCharacters(in: .whitespacesAndNewlines)
            let out = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return out.isEmpty ? ["暂无更新说明"] : out
        }

        enum K: String, CodingKey { case version, notes, description, mandatory }
    }

    var available = false
    var currentVersion = ""
    var version = ""
    var latestVersion = ""
    var notes = ""
    var description = ""
    var mandatory = false
    var packageUrl = ""
    var sha256 = ""
    var sizeBytes: Int64 = 0
    var releases: [Release] = []

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        func s(_ k: K) -> String { (try? c.decode(String.self, forKey: k)) ?? "" }
        available = (try? c.decode(Bool.self, forKey: .available)) ?? false
        currentVersion = s(.currentVersion)
        version = s(.version)
        latestVersion = s(.latestVersion)
        notes = s(.notes)
        description = s(.description)
        mandatory = (try? c.decode(Bool.self, forKey: .mandatory)) ?? false
        packageUrl = s(.packageUrl)
        sha256 = s(.sha256)
        sizeBytes = (try? c.decode(Int64.self, forKey: .sizeBytes)) ?? 0
        releases = (try? c.decode([Release].self, forKey: .releases)) ?? []
    }

    /// 补齐缺省字段(0.4.x `check()` 同款);服务端说有更新但版本并不更高时视为无更新
    mutating func normalize(current: String) {
        if currentVersion.isEmpty { currentVersion = current }
        if latestVersion.isEmpty { latestVersion = version }
        if description.isEmpty { description = notes }
        if available && !(SemVer(latestVersion) > SemVer(current)) { available = false }
        if releases.isEmpty && available {
            releases = [Release(version: latestVersion, notes: notes, description: description, mandatory: mandatory)]
        }
        releases = releases.filter { !$0.version.isEmpty || !$0.notes.isEmpty || !$0.description.isEmpty }
    }

    enum K: String, CodingKey {
        case available, currentVersion, version, latestVersion, notes, description, mandatory, packageUrl, sha256, sizeBytes, releases
    }
}

/// 不跟随重定向(只要 Location 头)
private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}
