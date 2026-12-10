import Foundation
import PBoxModuleRuntime
import PBoxProto

// 宝盒模块:番茄钟(逻辑进程)。逐行对照 0.4.x modules/pomodoro/core/src/main.rs。
// 工作/休息阶段、单轮/多轮;1s tick 到点推进阶段并按提醒方式通知/广播 flash;
// 任务与历史持久化在 data_dir(config.json / task.json / history.json,格式不变),
// 壳重启后以 endsAt 墙钟续跑。新增:菜单栏倒计时(托盘文本源 pomodoro)。

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

let historyCap = 300

actor Engine {
    let host: HostLink
    let dir: URL
    private(set) var config: PomoConfig
    private var timer: PomoTimer?
    private var history: [PomoHistoryItem]

    init(host: HostLink, dir: URL) {
        self.host = host
        self.dir = dir
        func read<T: Decodable>(_ name: String) -> T? {
            (try? Data(contentsOf: dir.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        config = read("config.json") ?? PomoConfig()
        timer = read("task.json")
        history = read("history.json") ?? []
    }

    // MARK: 持久化

    private func write<T: Encodable>(_ name: String, _ v: T) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? e.encode(v) { try? atomicWrite(data, to: dir.appendingPathComponent(name)) }
    }

    private func saveTask() {
        if let t = timer { write("task.json", t) } else { try? FileManager.default.removeItem(at: dir.appendingPathComponent("task.json")) }
    }

    private func record(_ t: PomoTimer, _ outcome: String) {
        history.insert(
            PomoHistoryItem(
                label: t.label, mode: t.mode, workMin: t.workMin, restMin: t.restMin, roundsPlanned: t.rounds,
                roundsDone: t.doneRounds, startedAt: t.startedAt, finishedAt: nowMs(), outcome: outcome), at: 0)
        if history.count > historyCap { history.removeLast(history.count - historyCap) }
        write("history.json", history)
    }

    // MARK: 快照

    func snapshot() -> PomoSnapshot {
        guard let t = timer else { return PomoSnapshot(reminder: config.reminder, config: config) }
        return PomoSnapshot(
            active: true, label: t.label, mode: t.mode, phase: t.phase, round: t.round, rounds: t.rounds,
            doneRounds: t.doneRounds, paused: t.paused, endsAt: t.endsAt, remainingMs: t.remainingMs,
            phaseTotalMs: t.phaseTotalMs, reminder: t.reminder, config: config)
    }

    // MARK: 推进

    /// 阶段结束提醒(按 reminder)+ 广播,所有 UI 重拉快照换色/换文案。
    private func remind(_ kind: String, _ reminder: String, _ title: String, _ body: String) async {
        if reminder == "notify" || reminder == "both" { await host.notify(title: title, body: body) }
        if reminder == "visual" || reminder == "both" {
            host.emit("flash", ["kind": .string(kind), "title": .string(title), "body": .string(body)])
        }
        host.emit("changed")
    }

    private func advance(_ t: inout PomoTimer) async {
        let now = nowMs()
        switch t.phase {
        case "work":
            t.doneRounds += 1
            if t.round >= t.rounds {
                t.phase = "done"
                t.paused = false
                await remind("done", t.reminder, "🍅 番茄钟完成", "「\(t.label)」\(t.rounds) 轮全部完成,辛苦啦!")
            } else if t.mode == "multi" && t.restMin > 0 {
                t.phase = "rest"
                t.endsAt = now + Int64(t.restMin) * 60_000
                await remind("rest", t.reminder, "☕ 休息一下", "第 \(t.round) 轮完成,休息 \(t.restMin) 分钟")
            } else {
                t.round += 1
                t.phase = "work"
                t.endsAt = now + Int64(t.workMin) * 60_000
                await remind("work", t.reminder, "🍅 开始下一轮", "第 \(t.round) / \(t.rounds) 轮,专注 \(t.workMin) 分钟")
            }
        case "rest":
            t.round += 1
            t.phase = "work"
            t.endsAt = now + Int64(t.workMin) * 60_000
            await remind("work", t.reminder, "🍅 回到专注", "第 \(t.round) / \(t.rounds) 轮,专注 \(t.workMin) 分钟")
        default:
            break
        }
    }

    /// 1s tick:到点推进;顺带推菜单栏倒计时。
    func tick() async {
        if var t = timer, !t.paused, t.phase != "done", nowMs() >= t.endsAt {
            await advance(&t)
            timer = t
            if t.phase == "done" { record(t, "completed") }
            saveTask()
        }
        let s = snapshot()
        host.trayText(mode: "pomodoro", s.active && s.phase != "done" ? "🍅 \(mmss(s.remaining()))\(s.paused ? " ‖" : "")" : "🍅")
    }

    // MARK: 操作

    func start(_ p: PomoStart) -> PomoSnapshot {
        if let prev = timer, prev.phase != "done" { record(prev, "stopped") }
        let mode = p.mode == "multi" ? "multi" : "single"
        let work = min(max(p.workMin ?? config.workMin, 1), 600)
        let rest = min(max(p.restMin ?? config.restMin, 0), 600)
        let rounds = mode == "multi" ? min(max(p.rounds ?? config.rounds, 1), 99) : 1
        let reminder = ["notify", "visual", "both"].contains(p.reminder ?? "") ? p.reminder! : config.reminder
        let label = (p.label ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? "专注" : String((p.label ?? "").prefix(40))
        let now = nowMs()
        timer = PomoTimer(
            label: label, mode: mode, workMin: work, restMin: rest, rounds: rounds, reminder: reminder, round: 1, phase: "work",
            paused: false, endsAt: now + Int64(work) * 60_000, remainingMs: Int64(work) * 60_000, startedAt: now, doneRounds: 0)
        saveTask()
        host.emit("changed")
        return snapshot()
    }

    /// 再来一轮:沿用上一个任务的参数
    func restart() -> PomoSnapshot {
        guard let prev = timer else { return snapshot() }
        if prev.phase != "done" { record(prev, "stopped") }
        let now = nowMs()
        var t = prev
        t.round = 1
        t.phase = "work"
        t.paused = false
        t.endsAt = now + Int64(prev.workMin) * 60_000
        t.remainingMs = Int64(prev.workMin) * 60_000
        t.startedAt = now
        t.doneRounds = 0
        timer = t
        saveTask()
        host.emit("changed")
        return snapshot()
    }

    func pause() -> PomoSnapshot {
        if var t = timer, !t.paused, t.phase != "done" {
            t.remainingMs = max(0, t.endsAt - nowMs())
            t.paused = true
            timer = t
            saveTask()
            host.emit("changed")
        }
        return snapshot()
    }

    func resume() -> PomoSnapshot {
        if var t = timer, t.paused, t.phase != "done" {
            t.endsAt = nowMs() + max(0, t.remainingMs)
            t.paused = false
            timer = t
            saveTask()
            host.emit("changed")
        }
        return snapshot()
    }

    func skip() async -> PomoSnapshot {
        if var t = timer, t.phase != "done" {
            t.paused = false
            await advance(&t)
            timer = t
            if t.phase == "done" { record(t, "completed") }
            saveTask()
        }
        return snapshot()
    }

    func stop() -> PomoSnapshot {
        if let t = timer, t.phase != "done" { record(t, "stopped") }
        timer = nil
        saveTask()
        host.emit("changed")
        return snapshot()
    }

    func setDefaults(_ p: PomoConfigPatch) -> PomoSnapshot {
        if let v = p.workMin { config.workMin = min(max(v, 1), 600) }
        if let v = p.restMin { config.restMin = min(max(v, 0), 600) }
        if let v = p.rounds { config.rounds = min(max(v, 1), 99) }
        if let v = p.reminder, ["notify", "visual", "both"].contains(v) { config.reminder = v }
        if let v = p.autoFloat { config.autoFloat = v }
        write("config.json", config)
        host.emit("changed")
        return snapshot()
    }

    func historyItems() -> PomoHistory { PomoHistory(items: history) }

    func clearHistory() -> PomoHistory {
        history = []
        write("history.json", history)
        return PomoHistory(items: [])
    }
}

ModuleRuntime.run(id: "pomodoro", version: "1.0.1") { ctx in
    let eng = Engine(host: ctx.host, dir: ctx.dataDirectory)
    Task.detached {
        while true {
            await eng.tick()
            try? await Task.sleep(for: .seconds(1))
        }
    }
    var r = Router()
    r.on("pomo.snapshot") { _, _ in try JSONValue(encoding: await eng.snapshot()) }
    r.on("pomo.start", params: PomoStart.self) { p, _ in await eng.start(p) }
    r.on("pomo.restart") { _, _ in try JSONValue(encoding: await eng.restart()) }
    r.on("pomo.pause") { _, _ in try JSONValue(encoding: await eng.pause()) }
    r.on("pomo.resume") { _, _ in try JSONValue(encoding: await eng.resume()) }
    r.on("pomo.skip") { _, _ in try JSONValue(encoding: await eng.skip()) }
    r.on("pomo.stop") { _, _ in try JSONValue(encoding: await eng.stop()) }
    r.on("pomo.setDefaults", params: PomoConfigPatch.self) { p, _ in await eng.setDefaults(p) }
    r.on("pomo.history") { _, _ in try JSONValue(encoding: await eng.historyItems()) }
    r.on("pomo.clearHistory") { _, _ in try JSONValue(encoding: await eng.clearHistory()) }
    for m in ["mod.settingsChanged", "mod.wake"] { r.on(m) { _, _ in .null } }
    return r
}
