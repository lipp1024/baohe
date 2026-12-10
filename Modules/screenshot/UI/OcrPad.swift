import AppKit
import Observation
import PBoxKit
import SwiftUI

// MARK: - 排版(0.4.x layout.ts 逐行移植;方案参考 Umi-OCR)

struct OcrLine {
    var text: String
    var x, y, w, h: Double
    var boxes: [OCRBox]
}

enum OcrScheme: String, CaseIterable {
    case multiPara = "multi-para", multiAlways = "multi-always", multiNone = "multi-none"
    case singlePara = "single-para", singleAlways = "single-always", singleNone = "single-none"
    case singleIndent = "single-indent", raw

    var label: String {
        switch self {
        case .multiPara: "多栏 · 按自然段换行"
        case .multiAlways: "多栏 · 总是换行"
        case .multiNone: "多栏 · 无换行"
        case .singlePara: "单栏 · 按自然段换行"
        case .singleAlways: "单栏 · 总是换行"
        case .singleNone: "单栏 · 无换行"
        case .singleIndent: "单栏 · 保留缩进(代码)"
        case .raw: "不做处理(原始输出)"
        }
    }
}

enum OcrLayout {
    static func median(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        return a.sorted()[a.count / 2]
    }

    /// 字符框按行号聚行(无行号按 y 近邻),行内按 x 排
    static func buildLines(_ boxes: [OCRBox]) -> [OcrLine] {
        guard !boxes.isEmpty else { return [] }
        var groups: [Int: [OCRBox]] = [:]
        var order: [Int] = []
        func push(_ k: Int, _ b: OCRBox) {
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(b)
        }
        if boxes.contains(where: { $0.l != nil }) {
            for b in boxes { push(b.l ?? -1, b) }
        } else {
            let sorted = boxes.sorted { $0.y < $1.y }
            let medH = median(sorted.map(\.h)).nonZero(0.02)
            var li = 0
            var lastY = -1.0
            for b in sorted {
                let cy = b.y + b.h / 2
                if lastY < 0 || abs(cy - lastY) > medH * 0.6 { li += 1 }
                lastY = cy
                push(li, b)
            }
        }
        return order.compactMap { k -> OcrLine? in
            guard let g0 = groups[k] else { return nil }
            let g = g0.sorted { $0.x < $1.x }
            let x = g.map(\.x).min()!, y = g.map(\.y).min()!
            let right = g.map { $0.x + $0.w }.max()!, bottom = g.map { $0.y + $0.h }.max()!
            return OcrLine(text: g.map(\.t).joined(), x: x, y: y, w: right - x, h: bottom - y, boxes: g)
        }
        .sorted { $0.y < $1.y }
    }

    /// 按 x 区间聚列(多栏),列内按 y,列间左 → 右
    static func columns(_ lines: [OcrLine]) -> [[OcrLine]] {
        var cols: [(lo: Double, hi: Double, items: [OcrLine])] = []
        for ln in lines.sorted(by: { $0.x < $1.x }) {
            let lo = ln.x, hi = ln.x + ln.w
            if let i = cols.firstIndex(where: { min(hi, $0.hi) - max(lo, $0.lo) > (hi - lo) * 0.35 }) {
                cols[i].lo = min(cols[i].lo, lo)
                cols[i].hi = max(cols[i].hi, hi)
                cols[i].items.append(ln)
            } else {
                cols.append((lo, hi, [ln]))
            }
        }
        return cols.sorted { $0.lo < $1.lo }.map { $0.items.sorted { $0.y < $1.y } }
    }

    /// 中日韩直接拼,拉丁词间补空格
    static func joinText(_ a: String, _ b: String) -> String {
        func isWord(_ c: Character?) -> Bool { c.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false }
        return !a.isEmpty && isWord(a.last) && isWord(b.first) ? a + " " + b : a + b
    }

    /// 按自然段:上一行写满且下一行不缩进不空行 → 续行
    static func segmentJoin(_ col: [OcrLine]) -> String {
        guard let first = col.first else { return "" }
        let right = col.map { $0.x + $0.w }.max()!, left = col.map(\.x).min()!
        let medH = median(col.map(\.h)).nonZero(0.02)
        var out = first.text
        for i in 1..<col.count {
            let prev = col[i - 1], cur = col[i]
            let prevFull = prev.x + prev.w >= right - medH * 0.85
            let indented = cur.x > left + medH * 0.85
            let bigGap = cur.y - (prev.y + prev.h) > medH * 0.9
            out = !prevFull || indented || bigGap ? out + "\n" + cur.text : joinText(out, cur.text)
        }
        return out
    }

    /// 保留缩进(代码截图):按 x 偏移补行首空格,字间大间隙补空格
    static func indentText(_ lines: [OcrLine]) -> String {
        guard !lines.isEmpty else { return "" }
        let left = lines.map(\.x).min()!
        let cw = median(lines.flatMap { $0.boxes.map(\.w) }).nonZero(0.01)
        return lines.sorted { $0.y < $1.y }.map { ln in
            var s = String(repeating: " ", count: max(0, Int(((ln.x - left) / cw).rounded())))
            let bs = ln.boxes.sorted { $0.x < $1.x }
            for (i, b) in bs.enumerated() {
                if i > 0 {
                    let gap = b.x - (bs[i - 1].x + bs[i - 1].w)
                    if gap > cw * 0.6 { s += String(repeating: " ", count: Int((gap / cw).rounded())) }
                }
                s += b.t
            }
            return s
        }
        .joined(separator: "\n")
    }

    static func apply(_ lines: [OcrLine], _ scheme: OcrScheme) -> String {
        guard !lines.isEmpty else { return "" }
        if scheme == .raw { return lines.map(\.text).joined(separator: "\n") }
        if scheme == .singleIndent { return indentText(lines) }
        let cols = scheme.rawValue.hasPrefix("multi") ? columns(lines) : [lines.sorted { $0.y < $1.y }]
        return cols.map { col in
            if scheme.rawValue.hasSuffix("always") { return col.map(\.text).joined(separator: "\n") }
            if scheme.rawValue.hasSuffix("none") { return col.dropFirst().reduce(col.first?.text ?? "") { joinText($0, $1.text) } }
            return segmentJoin(col)
        }
        .joined(separator: "\n\n")
    }
}

extension Double {
    fileprivate func nonZero(_ fallback: Double) -> Double { self == 0 ? fallback : self }
}

// MARK: - 状态

@MainActor
@Observable
final class OcrState {
    private(set) var busy = false
    private(set) var lines: [OcrLine] = []
    private(set) var raw = ""
    var scheme: OcrScheme = .multiPara
    var text = ""
    private(set) var edited = false
    var translation: TranslateResult?
    var translating = false

    func begin() {
        busy = true
        lines = []
        raw = ""
        text = ""
        edited = false
        translation = nil
    }

    func finish(text: String, boxes: [OCRBox]) {
        busy = false
        raw = text
        lines = OcrLayout.buildLines(boxes)
        relayout()
    }

    /// 切方案会覆盖手动编辑(与 0.4.x 相同)
    func relayout() {
        text = lines.isEmpty ? raw : OcrLayout.apply(lines, scheme)
        edited = false
    }

    func userEdited() { edited = true }
}

// MARK: - 窗口

struct OcrPad: View {
    let model: ShotModel
    @State private var copied = false

    var body: some View {
        let s = model.ocr
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PBoxCloseButton { model.ctx.hideWindow("ocrpad") }.padding(.top, -6)
                Text("OCR 结果").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Picker("", selection: Binding(get: { s.scheme }, set: { s.scheme = $0; s.relayout() })) {
                    ForEach(OcrScheme.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden().frame(width: 170).controlSize(.small)
                Button {
                    model.copyText(s.text)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    PBoxIcon(copied ? "checkmark" : "doc.on.doc", size: 16)
                }
                .buttonStyle(.borderless).help("复制全部").disabled(s.text.isEmpty)
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            Divider().opacity(0.5)
            ZStack(alignment: .topLeading) {
                TextEditor(text: Binding(get: { s.text }, set: { s.text = $0; s.userEdited() }))
                    .font(.system(size: 13.5))
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                if s.text.isEmpty {
                    Text(s.busy ? "识别中…" : "(未识别到文字)").font(.system(size: 13.5)).foregroundStyle(PBoxTheme.text3).padding(.horizontal, 14).padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            if let t = s.translation {
                Divider().opacity(0.5)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if t.ok {
                            Text(t.text).font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            Button("复制译文") { model.copyText(t.text) }.buttonStyle(.borderless).foregroundStyle(Color(red: 10 / 255, green: 132 / 255, blue: 1))
                        } else {
                            Text("翻译失败:\(t.message ?? "未知错误")").font(.system(size: 12)).foregroundStyle(.orange)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 150)
            }
            Divider().opacity(0.5)
            HStack {
                Text("\(s.text.count) 字\(s.edited ? " · 已编辑" : "")").font(.system(size: 11)).foregroundStyle(PBoxTheme.text2)
                Spacer()
                if s.translating { ProgressView().controlSize(.small) }
                Button {
                    s.translating = true
                    Task {
                        s.translation = await model.translate(s.text)
                        s.translating = false
                    }
                } label: {
                    PBoxLabel("翻译", icon: "character.bubble", size: 14)
                }
                .controlSize(.small)
                .disabled(s.text.isEmpty || s.translating)
                .help("中文译成英文,其他译成中文")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
        }
    }
}
