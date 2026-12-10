import BaoheCore
import Foundation

// pboxsign —— .pboxmod v2 签名/校验工具(打包脚本用)。
//   pboxsign sign <暂存目录> --key <tools/module_key.txt>
//   pboxsign verify <暂存目录>
//   pboxsign pubkey --key <私钥文件>          # 打印对应公钥(核对是否与壳内置一致)

let args = Array(CommandLine.arguments.dropFirst())

func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("❌ \(msg)\n".utf8))
    exit(1)
}

func readKey() -> String {
    guard let path = value("--key") else { fail("缺少 --key <私钥文件>") }
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { fail("读不到私钥文件 \(path)") }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

switch args.first {
case "sign":
    guard args.count >= 2 else { fail("用法:pboxsign sign <目录> --key <私钥>") }
    let dir = URL(fileURLWithPath: args[1], isDirectory: true)
    let seed = readKey()
    guard PBoxPackage.publicKeyHex(forSeedHex: seed) == PBoxPackage.publicKeyHex else {
        fail("私钥与壳内置的模块公钥不匹配(签出来的包装不上)")
    }
    do {
        try PBoxPackage.sign(dir, privateKeySeedHex: seed)
        _ = try PBoxPackage.verify(dir, allowDev: false)
        print("✅ 已签名并自检通过:\(dir.path)")
    } catch {
        fail("签名失败:\(error)")
    }
case "verify":
    guard args.count >= 2 else { fail("用法:pboxsign verify <目录>") }
    do {
        let v = try PBoxPackage.verify(URL(fileURLWithPath: args[1], isDirectory: true), allowDev: true)
        print("✅ \(v.manifest.id)@\(v.manifest.version) \(v.signed ? "官方签名" : "dev 包(未签名)") ui=\(v.uiFingerprint.prefix(12))")
    } catch {
        fail("\(error)")
    }
case "pubkey":
    print(PBoxPackage.publicKeyHex(forSeedHex: readKey()) ?? "私钥无效")
default:
    fail("用法:pboxsign sign|verify|pubkey …")
}
