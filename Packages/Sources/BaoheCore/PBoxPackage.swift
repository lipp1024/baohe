import CryptoKit
import Foundation
import PBoxProto

/// .pboxmod v2:zip 包,解开后为
/// ```
/// module.json
/// UI/PBoxMod_<id>.bundle/…     (codesign)
/// bin/pbox-mod-<id>            (codesign,通用二进制)
/// resources/…                  (可选)
/// SIGNATURE                    {"format":2,"manifestB64":"…","sig":"…"}
/// ```
/// `manifestB64` 解码后的原文 = `{"id","version","files":{相对路径: sha256hex}}`,ed25519 直接签这段**原始字节**
/// (v1 签的是各端重新序列化的 JSON,Rust/Python/Swift 排序规则不同,非 ASCII 键易不一致)。
/// 文件清单双向一致:不多、不少、不改;拒绝 `..`、绝对路径与指向包外的符号链接。
public enum PBoxPackage {
    /// 模块签名公钥(与 0.4.x 相同,私钥 tools/module_key.txt 不入库)
    public static let publicKeyHex = "26ca77af8ff2c1ff61a979667f438cdecd519e4776a0191d591bdf82fabb683a"
    public static let signatureFile = "SIGNATURE"

    public struct SignedManifest: Codable, Sendable, Hashable {
        public var id: String
        public var version: String
        public var files: [String: String]
    }

    struct SignatureEnvelope: Codable {
        var format: Int
        var manifestB64: String
        var sig: String
    }

    public enum VerifyError: Error, Equatable, CustomStringConvertible {
        case missingSignature
        case badSignatureFormat
        case signatureInvalid
        case manifestMismatch(String)
        case fileHashMismatch(String)
        case extraFile(String)
        case missingFile(String)
        case unsafePath(String)
        case badModuleJSON(String)
        case devPackageNotAllowed

        public var description: String {
            switch self {
            case .missingSignature: "缺少签名"
            case .badSignatureFormat: "签名格式无效"
            case .signatureInvalid: "签名校验失败(包被篡改或不是官方签名)"
            case .manifestMismatch(let m): "清单不一致:\(m)"
            case .fileHashMismatch(let f): "文件被修改:\(f)"
            case .extraFile(let f): "包内有清单外的文件:\(f)"
            case .missingFile(let f): "缺少文件:\(f)"
            case .unsafePath(let f): "不安全的路径:\(f)"
            case .badModuleJSON(let m): "module.json 无效:\(m)"
            case .devPackageNotAllowed: "未签名的开发包需要开启开发者模式"
            }
        }
    }

    // MARK: - 文件树

    /// 列出包内全部文件(相对路径 → sha256),不含 SIGNATURE。符号链接只允许指向包内。
    public static func hashTree(_ root: URL) throws -> [String: String] {
        let fm = FileManager.default
        // realpath:Foundation 的 resolvingSymlinksInPath 会剥掉 /private 前缀,与枚举出的路径对不上
        let rootPath = canonical(root.path)
        let base = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let e = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey], options: []) else {
            return [:]
        }
        var out: [String: String] = [:]
        for case let url as URL in e {
            guard url.path.hasPrefix(rootPath + "/") else { throw VerifyError.unsafePath(url.path) }
            let rel = String(url.path.dropFirst(rootPath.count + 1))
            guard !rel.isEmpty, rel != signatureFile else { continue }
            guard !rel.split(separator: "/").contains(".."), !rel.hasPrefix("/") else { throw VerifyError.unsafePath(rel) }
            let rv = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            if rv.isSymbolicLink == true {
                // 悬空链接(目标不存在)一律拒绝:无法证明它指向包内
                guard let dest = realpathOrNil(url.path), dest == rootPath || dest.hasPrefix(rootPath + "/") else {
                    throw VerifyError.unsafePath(rel)
                }
                // 符号链接本身按「链接目标串」入清单(bundle 的 Versions/Current 等)
                let target = try fm.destinationOfSymbolicLink(atPath: url.path)
                out[rel] = "link:" + target
                continue
            }
            guard rv.isRegularFile == true else { continue }
            out[rel] = try sha256(of: url)
        }
        return out
    }

    /// realpath(3);目标不存在时退回原路径(视为包外,由调用方拒绝)
    static func canonical(_ path: String) -> String { realpathOrNil(path) ?? path }

    static func realpathOrNil(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    public static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 签名(打包工具用)

    public static func sign(_ root: URL, privateKeySeedHex: String) throws {
        guard let seed = Hex.decode(privateKeySeedHex.trimmingCharacters(in: .whitespacesAndNewlines)), seed.count == 32 else {
            throw VerifyError.badSignatureFormat
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let manifest = try readModuleJSON(root)
        let signed = SignedManifest(id: manifest.id, version: manifest.version, files: try hashTree(root))
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = try enc.encode(signed)
        let sig = try key.signature(for: raw)
        let env = SignatureEnvelope(format: 2, manifestB64: raw.base64EncodedString(), sig: sig.base64EncodedString())
        try enc.encode(env).write(to: root.appendingPathComponent(signatureFile))
    }

    public static func publicKeyHex(forSeedHex seedHex: String) -> String? {
        guard let seed = Hex.decode(seedHex.trimmingCharacters(in: .whitespacesAndNewlines)),
            let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        else { return nil }
        return Hex.encode(key.publicKey.rawRepresentation)
    }

    // MARK: - 校验(安装器用)

    public struct Verified: Sendable {
        public var manifest: ModuleManifest
        /// false = 开发者模式放行的未签名 dev 包
        public var signed: Bool
        /// UI 子树的指纹(更新时判断界面是否变化 → 是否需要下次启动生效)
        public var uiFingerprint: String
    }

    public static func verify(_ root: URL, allowDev: Bool, publicKeyHex: String = publicKeyHex) throws -> Verified {
        let manifest = try readModuleJSON(root)
        let tree = try hashTree(root)
        if manifest.dev {
            guard allowDev else { throw VerifyError.devPackageNotAllowed }
            return Verified(manifest: manifest, signed: false, uiFingerprint: fingerprint(tree, prefix: "UI/"))
        }
        let sigURL = root.appendingPathComponent(signatureFile)
        guard let data = try? Data(contentsOf: sigURL) else { throw VerifyError.missingSignature }
        guard let env = try? JSONDecoder().decode(SignatureEnvelope.self, from: data), env.format == 2,
            let raw = Data(base64Encoded: env.manifestB64), let sig = Data(base64Encoded: env.sig),
            let keyBytes = Hex.decode(publicKeyHex), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes)
        else { throw VerifyError.badSignatureFormat }
        guard pub.isValidSignature(sig, for: raw) else { throw VerifyError.signatureInvalid }
        guard let signed = try? JSONDecoder().decode(SignedManifest.self, from: raw) else { throw VerifyError.badSignatureFormat }
        guard signed.id == manifest.id else { throw VerifyError.manifestMismatch("id \(signed.id) ≠ \(manifest.id)") }
        guard signed.version == manifest.version else { throw VerifyError.manifestMismatch("version \(signed.version) ≠ \(manifest.version)") }
        for (path, hash) in signed.files {
            guard let actual = tree[path] else { throw VerifyError.missingFile(path) }
            guard actual == hash else { throw VerifyError.fileHashMismatch(path) }
        }
        if let extra = tree.keys.first(where: { signed.files[$0] == nil }) { throw VerifyError.extraFile(extra) }
        return Verified(manifest: manifest, signed: true, uiFingerprint: fingerprint(tree, prefix: "UI/"))
    }

    static func readModuleJSON(_ root: URL) throws -> ModuleManifest {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("module.json")) else {
            throw VerifyError.badModuleJSON("缺少 module.json")
        }
        do {
            let m = try JSONDecoder().decode(ModuleManifest.self, from: data)
            guard ModuleID.isValid(m.id) else { throw VerifyError.badModuleJSON("非法 id \(m.id)") }
            guard m.schema >= 2 else { throw VerifyError.badModuleJSON("不是原生版模块(schema \(m.schema))") }
            guard !m.version.isEmpty, m.version.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" || $0.isLetter }) else {
                throw VerifyError.badModuleJSON("非法版本号 \(m.version)")
            }
            return m
        } catch let e as VerifyError {
            throw e
        } catch {
            throw VerifyError.badModuleJSON("\(error)")
        }
    }

    static func fingerprint(_ tree: [String: String], prefix: String) -> String {
        let lines = tree.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
