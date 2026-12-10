import CryptoKit
import Foundation
import ImageIO
import PBoxModuleRuntime
import PBoxProto
import Vision

// 宝盒模块:截图(逻辑进程)。只做「脑」:Vision 文字/二维码识别(0.4.x 的 pbox-vision 边车并入)、
// 有道 OCR(用户自填凭据)、AI 翻译(用户在 设置 → AI 模型 里配的 Provider,经 host.ai.config 取真实 key)。
// 系统翻译(Translation 框架)在 UI bundle 里做;截屏/覆盖层/标注/钉图也都在 UI bundle(进程内,授权归宝盒)。

func loadImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

/// 逐字符框(截图划词需要字符级精度);拿不到框的字符(空格等)均分插进前后字符的间隙。
/// 与 0.4.x tools/vision/main.swift 逐行同算法。
func recognize(_ path: String, mode: String) -> RecognizeResult {
    guard let cg = loadImage(path) else { return RecognizeResult() }
    var out = RecognizeResult()
    var requests: [VNRequest] = []
    let textReq = VNRecognizeTextRequest()
    textReq.recognitionLevel = .accurate
    textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    textReq.usesLanguageCorrection = true
    let barReq = VNDetectBarcodesRequest()
    if mode == "ocr" || mode == "all" { requests.append(textReq) }
    if mode == "qr" || mode == "all" { requests.append(barReq) }
    guard (try? VNImageRequestHandler(cgImage: cg).perform(requests)) != nil else { return out }

    if requests.contains(textReq) {
        for (li, o) in (textReq.results ?? []).enumerated() {
            guard let top = o.topCandidates(1).first else { continue }
            let s = top.string
            out.lines.append(s)
            var emitted = 0
            var pending: [String] = []
            var lastRect: CGRect?
            func flush(upTo next: CGRect?) {
                guard !pending.isEmpty else { return }
                guard let prev = lastRect else {
                    pending = []  // 行首悬空白丢弃
                    return
                }
                let gapL = prev.maxX
                let gapR = next?.minX ?? (gapL + 0.006 * CGFloat(pending.count))
                let w = max(0.0008, (gapR - gapL) / CGFloat(pending.count))
                for (k, ch) in pending.enumerated() {
                    out.boxes.append(OCRBox(t: ch, l: li, x: gapL + w * CGFloat(k), y: 1 - prev.maxY, w: w, h: prev.height))
                    emitted += 1
                }
                pending = []
            }
            var idx = s.startIndex
            while idx < s.endIndex {
                let next = s.index(after: idx)
                let ch = String(s[idx..<next])
                if let r = (try? top.boundingBox(for: idx..<next))?.boundingBox, r.width > 0, r.height > 0 {
                    flush(upTo: r)
                    out.boxes.append(OCRBox(t: ch, l: li, x: r.minX, y: 1 - r.maxY, w: r.width, h: r.height))
                    lastRect = r
                    emitted += 1
                } else {
                    pending.append(ch)
                }
                idx = next
            }
            flush(upTo: nil)
            if emitted == 0 {  // 拿不到字符级坐标 → 退回整行框
                let b = o.boundingBox
                out.boxes.append(OCRBox(t: s, l: li, x: b.minX, y: 1 - b.maxY, w: b.width, h: b.height))
            }
        }
        out.text = out.lines.joined(separator: "\n")
    }
    if requests.contains(barReq) {
        out.codes = (barReq.results ?? []).compactMap { o in o.payloadStringValue.map { BarCode(value: $0, type: o.symbology.rawValue) } }
    }
    return out
}

// MARK: - 有道 OCR(自填凭据)

nonisolated(unsafe) var saltSeq = 0

func youdaoOCR(_ p: CustomOCRParams) async throws -> CustomOCRResponse {
    let key = p.appKey.trimmingCharacters(in: .whitespaces), secret = p.appSecret.trimmingCharacters(in: .whitespaces)
    guard !key.isEmpty, !secret.isEmpty else { throw RPCError(RPC.internalError, "未配置有道凭据") }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: p.path)) else { throw RPCError(RPC.invalidParams, "读不到图片") }
    let img = data.base64EncodedString()
    let n = img.count
    let input = n > 20 ? "\(img.prefix(10))\(n)\(img.suffix(10))" : img
    let curtime = String(Int(Date().timeIntervalSince1970))
    saltSeq += 1
    let salt = "\(UInt64(Date().timeIntervalSince1970 * 1e9))-\(saltSeq)"
    let sign = SHA256.hash(data: Data((key + input + salt + curtime + secret).utf8)).map { String(format: "%02x", $0) }.joined()
    let form: [(String, String)] = [
        ("img", img), ("langType", "auto"), ("detectType", "10012"), ("imageType", "1"), ("docType", "json"),
        ("appKey", key), ("salt", salt), ("sign", sign), ("signType", "v3"), ("curtime", curtime),
    ]
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let body = form.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
    var req = URLRequest(url: URL(string: "https://openapi.youdao.com/ocrapi")!, timeoutInterval: 20)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = Data(body.utf8)
    let (respData, _) = try await URLSession.shared.data(for: req)
    let json = try JSONDecoder().decode(JSONValue.self, from: respData)
    let code = json["errorCode"]?.stringValue ?? "?"
    guard code == "0" else { throw RPCError(RPC.internalError, "有道 OCR 失败(errorCode=\(code))") }
    // 图片尺寸用于把有道的像素框归一化;读不到就不出 boxes
    var W = 0.0, H = 0.0
    if let src = CGImageSourceCreateWithData(data as CFData, nil), let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
        W = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        H = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
    }
    var lines: [String] = []
    var boxes: [OCRBox] = []
    for region in json["Result"]?["regions"]?.arrayValue ?? [] {
        for line in region["lines"]?.arrayValue ?? [] {
            let li = lines.count
            lines.append(line["text"]?.stringValue ?? "")
            guard W > 0, H > 0 else { continue }
            for word in line["words"]?.arrayValue ?? [] {
                let nums = (word["boundingBox"]?.stringValue ?? "").split(separator: ",").compactMap { Double($0) }
                guard nums.count >= 8 else { continue }
                boxes.append(
                    OCRBox(
                        t: word["word"]?.stringValue ?? "", l: li, x: nums[0] / W, y: nums[1] / H, w: abs(nums[2] - nums[0]) / W,
                        h: abs(nums[7] - nums[1]) / H))
            }
        }
    }
    return CustomOCRResponse(text: lines.joined(separator: "\n"), boxes: boxes.isEmpty ? nil : boxes)
}

// MARK: - AI 翻译(设置 → AI 模型 的默认 Provider;OpenAI 兼容 / Anthropic 两种协议)

struct AIProviderCfg: Sendable {
    var name: String
    var baseUrl: String
    var apiKey: String
    var model: String
    var anthropic: Bool

    /// host.ai.config 的回包:{providers:[{id,name,baseUrl,apiKey,flavor,models,defaultModel}], defaultProvider}
    static func pick(_ cfg: JSONValue) -> AIProviderCfg? {
        let list = cfg["providers"]?.arrayValue ?? []
        let def = cfg["defaultProvider"]?.stringValue ?? ""
        guard let p = list.first(where: { $0["id"]?.stringValue == def }) ?? list.first else { return nil }
        let base = (p["baseUrl"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = (p["apiKey"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        var model = (p["defaultModel"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if model.isEmpty { model = p["models"]?.arrayValue?.first?.stringValue ?? "" }
        guard !base.isEmpty, !key.isEmpty, !model.isEmpty else { return nil }
        let flavor = p["flavor"]?.stringValue ?? ""
        // flavor 空 = 自动:Base URL 含 anthropic 才走 Messages API,其余(含各家中转站)按 OpenAI 兼容
        let anthropic = flavor == "anthropic" || (flavor.isEmpty && base.lowercased().contains("anthropic"))
        return AIProviderCfg(name: p["name"]?.stringValue ?? "", baseUrl: base, apiKey: key, model: model, anthropic: anthropic)
    }

    /// {base}/v1/<path>;base 已以 /v1 结尾就不重复
    func endpoint(_ path: String) -> URL? {
        URL(string: baseUrl.hasSuffix("/v1") ? "\(baseUrl)/\(path)" : "\(baseUrl)/v1/\(path)")
    }

    func request(system: String, user: String) throws -> URLRequest {
        guard let url = endpoint(anthropic ? "messages" : "chat/completions") else { throw RPCError(RPC.invalidParams, "Base URL 无效") }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: JSONValue
        if anthropic {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": .string(model), "max_tokens": 4096, "system": .string(system),
                "messages": [["role": "user", "content": .string(user)]],
            ]
        } else {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            body = [
                "model": .string(model), "temperature": 0.2,
                "messages": [["role": "system", "content": .string(system)], ["role": "user", "content": .string(user)]],
            ]
        }
        req.httpBody = try JSONEncoder().encode(body)
        return req
    }

    /// 从回包里取文本(OpenAI:choices[0].message.content;Anthropic:content[].text)
    func text(from json: JSONValue) -> String? {
        if anthropic {
            let parts = (json["content"]?.arrayValue ?? []).compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            return parts.isEmpty ? nil : parts.joined()
        }
        return json["choices"]?.arrayValue?.first?["message"]?["content"]?.stringValue
    }

    /// 错误信息:两家都是 {error:{message}}
    static func errorMessage(_ json: JSONValue?) -> String? {
        json?["error"]?["message"]?.stringValue ?? json?["error"]?.stringValue
    }
}

func aiTranslate(_ text: String, target: String, provider p: AIProviderCfg) async -> TranslateResult {
    let lang = target == "en" ? "English" : "Simplified Chinese (简体中文)"
    let system = """
        You are a professional translation engine. Translate the user's text into \(lang). \
        Keep the original line breaks, numbers, code and URLs. Output only the translation, without any explanation, notes or quotes.
        """
    guard let req = try? p.request(system: system, user: text) else {
        return TranslateResult(text: "", target: target, ok: false, message: "AI 模型的 Base URL 无效")
    }
    do {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard (200..<300).contains(code) else {
            let msg = AIProviderCfg.errorMessage(json).map { "(\($0.prefix(120)))" } ?? ""
            return TranslateResult(text: "", target: target, ok: false, message: "AI 服务返回 \(code)\(msg)")
        }
        guard let out = json.flatMap(p.text(from:))?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else {
            return TranslateResult(text: "", target: target, ok: false, message: "AI 回包里没有译文(接口不兼容?)")
        }
        return TranslateResult(text: out, target: target, ok: true)
    } catch {
        return TranslateResult(text: "", target: target, ok: false, message: "连不上 AI 服务")
    }
}

ModuleRuntime.run(id: "screenshot", version: "1.0.1") { ctx in
    let host = ctx.host

    @Sendable func aiProvider() async -> AIProviderCfg? {
        guard let cfg = try? await host.call("host.ai.config") else { return nil }
        return AIProviderCfg.pick(cfg)
    }

    var r = Router()
    r.on("vision.recognize", params: RecognizeParams.self) { p, _ in
        await Task.detached(priority: .userInitiated) { recognize(p.path, mode: p.mode) }.value
    }
    r.on("ocr.custom", params: CustomOCRParams.self) { p, _ in try await youdaoOCR(p) }
    // AI 翻译(系统翻译走 UI 侧 Translation 框架,不经过这里)
    r.on("translate.text", params: TextParams.self) { p, _ in
        let target = p.target ?? TranslateLang.target(for: p.text)
        guard let provider = await aiProvider() else {
            return TranslateResult(text: "", target: target, ok: false, message: "还没配置 AI 模型:请到 设置 → AI 模型 添加 Provider")
        }
        return await aiTranslate(p.text, target: target, provider: provider)
    }
    r.on("translate.aiStatus") { _, _ in
        let p = await aiProvider()
        return try JSONValue(encoding: AIStatus(configured: p != nil, provider: p?.name ?? "", model: p?.model ?? ""))
    }
    for m in ["mod.settingsChanged", "mod.wake"] { r.on(m) { _, _ in .null } }
    return r
}
