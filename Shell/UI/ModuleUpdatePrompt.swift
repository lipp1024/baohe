import AppKit
import BaoheCore
import Observation
import PBoxKit
import SwiftUI

/// 模块更新:后台 24h 检查一次(读写 `moduleUpdateLastCheckAt`,与 0.4.x 同键),有可更新的已装模块就弹窗。
/// 壳自身有更新待装时不弹(先更新壳,新壳可能自带新版模块要求)。
@MainActor
@Observable
final class ModuleUpdateService {
    enum RowState: Equatable { case pending, installing, done, failed }

    private(set) var items: [CatalogItem] = []
    private(set) var rows: [String: RowState] = [:]
    private(set) var running = false
    private(set) var finished = false
    @ObservationIgnored var onPrompt: () -> Void = {}
    @ObservationIgnored var onFinishedAll: () -> Void = {}

    @ObservationIgnored private let market: MarketModel
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let shellUpdate: UpdateService
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(market: MarketModel, settings: SettingsStore, shellUpdate: UpdateService) {
        self.market = market
        self.settings = settings
        self.shellUpdate = shellUpdate
    }

    /// 设置侧栏「已装模块」红点
    var hasPending: Bool { !market.updates.isEmpty }

    func start() {
        loop?.cancel()
        loop = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                guard let self else { return }
                let now = Int64(Date().timeIntervalSince1970)
                if now - self.settings.settings.moduleUpdateLastCheckAt >= 24 * 3600 {
                    await self.market.refresh(force: true)  // refresh 内部写 moduleUpdateLastCheckAt
                    self.maybePrompt()
                }
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    private func maybePrompt() {
        guard !market.updates.isEmpty, !shellUpdate.available, !running else { return }
        load()
        onPrompt()
    }

    /// 打开窗口前装载当前可更新列表
    func load() {
        guard !running else { return }
        items = market.updates
        rows = [:]
        finished = false
    }

    #if DEBUG
        func debugLoad(_ list: [CatalogItem]) {
            items = list
            rows = list.first.map { [$0.id: .done] } ?? [:]
        }
    #endif

    func updateAll() async {
        guard !running else { return }
        running = true
        for item in items {
            rows[item.id] = .installing
            await market.install(item)
            rows[item.id] = market.hasUpdate(item) ? .failed : .done
        }
        running = false
        finished = true
        if items.allSatisfy({ rows[$0.id] == .done }) {
            try? await Task.sleep(for: .milliseconds(900))
            onFinishedAll()
        }
    }
}

/// 560×440,只有「全部更新」(0.4.x:旧模块不更新会导致界面损坏,不给「稍后」;全部成功 900ms 后自动收起)。
struct ModuleUpdatePromptView: View {
    let service: ModuleUpdateService
    let market: MarketModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                PBoxIcon("bag", size: 18, stroke: 1.9).foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(
                        LinearGradient(colors: [Color(red: 1, green: 138 / 255, blue: 61 / 255), Color(red: 1, green: 94 / 255, blue: 58 / 255)], startPoint: .topLeading, endPoint: .bottomTrailing)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要更新模块").font(.system(size: 15, weight: .bold))
                    Text("\(service.items.count) 个模块有新版本,请更新以适配当前版本;即时生效,无需重启宝盒")
                        .font(.system(size: 11.5)).foregroundStyle(PBoxTheme.text3)
                }
                Spacer(minLength: 0)
            }
            ScrollView {
                VStack(spacing: 0) {
                    if service.items.isEmpty {
                        Text("全部模块均为最新版本").font(.system(size: 12)).foregroundStyle(PBoxTheme.text3).padding(.vertical, 26)
                    }
                    ForEach(Array(service.items.enumerated()), id: \.element.id) { i, item in
                        row(item)
                            .overlay(alignment: .top) { if i > 0 { Rectangle().fill(PBoxTheme.separator).frame(height: 0.5) } }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 2)
            }
            .scrollIndicators(.never)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PBoxTheme.cardBG))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PBoxTheme.cardBorder, lineWidth: 0.5))
            HStack {
                Spacer()
                if service.finished {
                    Button(action: close) {
                        Text("关闭").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(PBoxTheme.text2)
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.chip))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        Task { await service.updateAll() }
                    } label: {
                        Text(service.running ? "正在更新…" : "全部更新").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 160, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PBoxTheme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(service.running || service.items.isEmpty)
                    .opacity(service.running || service.items.isEmpty ? 0.5 : 1)
                }
            }
        }
        .padding(EdgeInsets(top: 44, leading: 22, bottom: 16, trailing: 22))
        .frame(width: 560, height: 440)
        .background(.background)
    }

    private func row(_ item: CatalogItem) -> some View {
        let st = service.rows[item.id]
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.system(size: 13, weight: .semibold))
                Text("v\(market.installedVersion(item.id) ?? "?") → v\(item.version)").font(.system(size: 11).monospacedDigit()).foregroundStyle(PBoxTheme.text2)
                if let n = item.notes, !n.isEmpty {
                    Text(n).font(.system(size: 11)).foregroundStyle(PBoxTheme.text3).lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                if st == .done { PBoxIcon("check", size: 13) }
                Text(st == .installing ? "更新中…" : st == .done ? "已更新" : st == .failed ? "失败" : "")
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(st == .done ? PBoxTheme.good : st == .failed ? PBoxTheme.bad : st == .installing ? PBoxTheme.accent : PBoxTheme.text3)
        }
        .padding(.vertical, 10)
    }
}
