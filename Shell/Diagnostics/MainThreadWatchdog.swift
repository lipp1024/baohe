import Foundation

/// 主线程卡顿哨兵:后台线程每 100ms 往主队列投一个心跳,主线程超过阈值没回应就记日志。
/// 「主线程零阻塞」是托盘可靠响应的前提(0.4.x 托盘点不开的头号根因就是主线程被同步命令堵住)。
final class MainThreadWatchdog: @unchecked Sendable {
    private let threshold: TimeInterval
    private let queue = DispatchQueue(label: "baohe.watchdog", qos: .utility)
    private var lastPong = Date()
    private var reportedStall = false
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    init(threshold: TimeInterval = 0.25) {
        self.threshold = threshold
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        lock.lock()
        let since = Date().timeIntervalSince(lastPong)
        let alreadyReported = reportedStall
        if since > threshold && !alreadyReported { reportedStall = true }
        lock.unlock()
        if since > threshold && !alreadyReported {
            Log.watchdog.error("主线程卡顿 \(Int(since * 1000), privacy: .public)ms")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stalled = Date().timeIntervalSince(self.lastPong)
            if self.reportedStall {
                Log.watchdog.error("主线程恢复,累计卡顿约 \(Int(stalled * 1000), privacy: .public)ms")
            }
            self.lastPong = Date()
            self.reportedStall = false
            self.lock.unlock()
        }
    }
}
