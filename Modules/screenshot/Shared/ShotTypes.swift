import Foundation

/// 识别字符框(归一化到图片,左上原点;l = 行号)。字段与 0.4.x 相同。
struct OCRBox: Codable, Sendable, Hashable {
    var t: String
    var l: Int?
    var x: Double
    var y: Double
    var w: Double
    var h: Double
}

struct BarCode: Codable, Sendable, Hashable {
    var value: String
    var type: String
}

struct RecognizeParams: Codable, Sendable {
    var path: String
    /// ocr | qr | all
    var mode: String
}

struct RecognizeResult: Codable, Sendable, Hashable {
    var text = ""
    var lines: [String] = []
    var boxes: [OCRBox] = []
    var codes: [BarCode] = []
}

struct CustomOCRParams: Codable, Sendable {
    var path: String
    var appKey: String
    var appSecret: String
}

/// ocr.custom(有道)的回包
struct CustomOCRResponse: Codable, Sendable {
    var text: String?
    var boxes: [OCRBox]?
}

struct TextParams: Codable, Sendable {
    var text: String
    /// 目标语言(BCP-47):zh-Hans | en;缺省按原文自动判断
    var target: String?
}

struct TranslateResult: Codable, Sendable, Hashable {
    var text: String
    var target: String
    var ok: Bool
    var message: String?
}

/// translate.aiStatus:设置 → AI 模型 里的默认 Provider 是否可用于翻译
struct AIStatus: Codable, Sendable, Hashable {
    var configured: Bool
    var provider: String
    var model: String
}

/// 翻译方向:原文以中文为主 → 英文;否则 → 简体中文
enum TranslateLang {
    static func isMostlyChinese(_ text: String) -> Bool {
        var han = 0, letters = 0, kana = 0
        for u in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) {
                han += 1
            } else if (0x3040...0x30FF).contains(u.value) {
                kana += 1
            } else if u.properties.isAlphabetic {
                letters += 1
            }
        }
        // 有假名是日文;汉字占字母类字符的 30% 以上就当中文(中英混排的中文段落里常夹英文术语)
        return kana == 0 && han > 0 && Double(han) >= Double(han + letters) * 0.3
    }

    static func target(for text: String) -> String { isMostlyChinese(text) ? "en" : "zh-Hans" }
}
