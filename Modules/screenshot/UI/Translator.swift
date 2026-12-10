import AppKit
import NaturalLanguage
import PBoxKit
import SwiftUI
import Translation

// 系统翻译(Apple Translation 框架,本机离线、免 key)。
// - Translation 框架 macOS 15 起才有;项目最低 macOS 14 → 一律 #available 判断,14 上给出提示并建议改用 AI 模型翻译
// - 语言包没装:不在后台弹系统下载框(调用方往往是覆盖层/钉图上的小气泡),提示去截图设置里一键下载
// - macOS 26+:语言包已装时直接 TranslationSession(installedSource:target:),不需要任何视图
// - macOS 15~25:session 只能从 SwiftUI `.translationTask` 拿 → 一个透明、不吃鼠标的 1×1 宿主面板常驻承载

enum SystemTranslate {
    static var isAvailable: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    @MainActor
    static func translate(_ text: String, target: String) async -> TranslateResult {
        guard #available(macOS 15.0, *) else {
            return TranslateResult(text: "", target: target, ok: false, message: "系统翻译需要 macOS 15 或更新版本,可在截图设置里把翻译引擎改为「AI 模型」")
        }
        return await SystemTranslator.shared.translate(text, target: target)
    }

    /// 原文语言:目标是英文 → 原文是中文(简/繁);目标是中文 → NaturalLanguage 判断,判断不出按英文
    static func sourceLanguage(for text: String, target: String) -> String {
        let r = NLLanguageRecognizer()
        r.processString(text)
        let lang = r.dominantLanguage
        if target == "en" { return lang == .traditionalChinese ? "zh-Hant" : "zh-Hans" }
        guard let lang, lang != .undetermined, lang != .simplifiedChinese, lang != .traditionalChinese else { return "en" }
        return lang.rawValue
    }

    static func displayName(_ id: String) -> String {
        Locale(identifier: "zh-Hans").localizedString(forIdentifier: id) ?? id
    }
}

@available(macOS 15.0, *)
@MainActor
final class SystemTranslator {
    static let shared = SystemTranslator()

    private func fail(_ target: String, _ msg: String) -> TranslateResult { TranslateResult(text: "", target: target, ok: false, message: msg) }

    func translate(_ text: String, target: String) async -> TranslateResult {
        let srcID = SystemTranslate.sourceLanguage(for: text, target: target)
        let src = Locale.Language(identifier: srcID), tgt = Locale.Language(identifier: target)
        switch await LanguageAvailability().status(from: src, to: tgt) {
        case .installed: break
        case .supported:
            return fail(target, "系统翻译还没下载\(SystemTranslate.displayName(srcID))→\(SystemTranslate.displayName(target))语言包:到截图设置点「下载语言包」,或在 系统设置 → 通用 → 语言与地区 → 翻译语言 里下载")
        case .unsupported:
            return fail(target, "系统翻译不支持\(SystemTranslate.displayName(srcID))→\(SystemTranslate.displayName(target)),可改用「AI 模型」翻译")
        @unknown default: break
        }
        do {
            let out: String
            if #available(macOS 26.0, *) {
                out = try await TranslationSession(installedSource: src, target: tgt).translate(text).targetText
            } else {
                out = try await TranslationHost.shared.translate(text, source: src, target: tgt)
            }
            let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? fail(target, "系统翻译没有返回译文") : TranslateResult(text: t, target: target, ok: true)
        } catch {
            return fail(target, "系统翻译失败:\(error.localizedDescription)")
        }
    }
}

// MARK: - macOS 15~25:.translationTask 宿主

/// TranslationSession 不是 Sendable,但它的方法都是 nonisolated async:从主线程调用会被判成「跨隔离传递」。
/// session 只在 .translationTask 回调期间、由我们串行使用,装箱后在 nonisolated 函数里调用。
@available(macOS 15.0, *)
struct SessionBox: @unchecked Sendable {
    let session: TranslationSession

    nonisolated func translate(_ text: String) async throws -> String { try await session.translate(text).targetText }
    nonisolated func prepare() async throws { try await session.prepareTranslation() }
}

@available(macOS 15.0, *)
@MainActor
@Observable
final class TranslationJobs {
    struct Job {
        let id: UUID
        let text: String
        let source: Locale.Language
        let target: Locale.Language
    }

    var config: TranslationSession.Configuration?
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<String, Error>] = [:]

    func enqueue(_ job: Job, _ cont: CheckedContinuation<String, Error>) {
        waiting[job.id] = cont
        queue.append(job)
        kick()
    }

    /// 结束一个任务(重复调用无副作用:超时与真正完成谁先到算谁)
    func finish(_ id: UUID, _ r: Result<String, Error>) {
        waiting.removeValue(forKey: id)?.resume(with: r)
    }

    /// 让 .translationTask 为队首任务的语言对跑一次(同语言对用 invalidate() 触发重跑)
    private func kick() {
        guard let first = queue.first else { return }
        if var c = config, c.source == first.source, c.target == first.target {
            c.invalidate()
            config = c
        } else {
            config = .init(source: first.source, target: first.target)
        }
    }

    /// 在 session 里处理所有同语言对的任务;别的语言对留到下一轮
    func drain(_ session: TranslationSession) async {
        guard let c = config else { return }
        while let i = queue.firstIndex(where: { $0.source == c.source && $0.target == c.target }) {
            let job = queue.remove(at: i)
            guard waiting[job.id] != nil else { continue }  // 已超时
            do {
                let out = try await SessionBox(session: session).translate(job.text)
                finish(job.id, .success(out))
            } catch {
                finish(job.id, .failure(error))
            }
        }
        if !queue.isEmpty { kick() }
    }
}

@available(macOS 15.0, *)
private struct TranslationHostView: View {
    let jobs: TranslationJobs
    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .translationTask(jobs.config) { session in await jobs.drain(session) }
    }
}

@available(macOS 15.0, *)
@MainActor
final class TranslationHost {
    static let shared = TranslationHost()
    private let jobs = TranslationJobs()
    private var panel: NSPanel?

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.alphaValue = 0
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: TranslationHostView(jobs: jobs))
        p.orderFrontRegardless()
        panel = p
    }

    func translate(_ text: String, source: Locale.Language, target: Locale.Language) async throws -> String {
        ensurePanel()
        let id = UUID()
        let jobs = jobs
        // 兜底:20s 没回音(宿主视图没跑起来等)就报超时,不让气泡一直转
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(20))
            jobs.finish(id, .failure(CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "超时"])))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            jobs.enqueue(.init(id: id, text: text, source: source, target: target), cont)
        }
    }
}

// MARK: - 设置页:语言包状态 / 下载(下载框由系统弹在设置窗口上)

@available(macOS 15.0, *)
struct TranslationPackRow: View {
    @State private var status: LanguageAvailability.Status?
    @State private var config: TranslationSession.Configuration?
    @State private var error = ""

    private static let en = Locale.Language(identifier: "en"), zh = Locale.Language(identifier: "zh-Hans")

    var body: some View {
        PBoxSettingRow("系统翻译语言包", hint) {
            switch status {
            case .installed:
                PBoxLabel("已就绪", icon: "checkmark.circle.fill", size: 14).font(.system(size: 11)).foregroundStyle(.green)
            case .supported:
                Button("下载语言包") {
                    error = ""
                    if var c = config {
                        c.invalidate()
                        config = c
                    } else {
                        config = .init(source: Self.en, target: Self.zh)
                    }
                }
                .controlSize(.small)
            default:
                EmptyView()
            }
        }
        .translationTask(config) { session in
            do {
                try await SessionBox(session: session).prepare()
            } catch {
                self.error = "下载未完成:\(error.localizedDescription)"
            }
            await refresh()
        }
        .task { await refresh() }
    }

    private var hint: String {
        if !error.isEmpty { return error }
        switch status {
        case .installed: return "中英互译可离线使用"
        case .supported: return "中英互译需要先下载(约几百 MB,只需一次);其他语言可在 系统设置 → 通用 → 语言与地区 → 翻译语言 里下载"
        case .unsupported: return "本机不支持中英系统翻译"
        default: return "检查中…"
        }
    }

    private func refresh() async {
        let a = LanguageAvailability()
        let s1 = await a.status(from: Self.en, to: Self.zh)
        status = s1
    }
}
