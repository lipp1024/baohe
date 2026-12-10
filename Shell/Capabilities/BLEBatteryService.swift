@preconcurrency import CoreBluetooth
import Foundation
import PBoxProto

/// 已连接 BLE 外设的标准 GATT 电量(服务 180F / 特征 2A19)。罗技 MX 等设备暴露该服务但 macOS
/// 不主动读——CoreBluetooth 直连读一次。0.4.x 是单独的 Swift 边车进程,原生版直接进程内读,
/// 「蓝牙」授权归属宝盒。单次读取 6s 兜底;并发请求合并为一次。
@MainActor
final class BLEBatteryService {
    static let shared = BLEBatteryService()
    /// 首装向导期间不碰蓝牙(授权框抢焦点会让向导窗口消失)
    var suppressed = false
    private var inflight: Task<JSONValue, Never>?
    private var last: (at: Date, value: JSONValue)?

    func batteries() async -> JSONValue {
        if suppressed { return [] }
        if let last, Date().timeIntervalSince(last.at) < 15 { return last.value }  // 电池模块每分钟轮询,15s 内复用
        if let inflight { return await inflight.value }
        let t = Task { @MainActor () -> JSONValue in
            let r = await BLEBatteryReader().read()
            return .array(r.map { ["name": .string($0.name), "percent": .int(Int64($0.percent))] })
        }
        inflight = t
        let v = await t.value
        inflight = nil
        last = (Date(), v)
        return v
    }
}

private final class BLEBatteryReader: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private var central: CBCentralManager?
    private var results: [(name: String, percent: Int)] = []
    private var pending = Set<UUID>()
    private var retained: [CBPeripheral] = []
    private var continuation: CheckedContinuation<[(name: String, percent: Int)], Never>?
    private let svc = CBUUID(string: "180F")
    private let chr = CBUUID(string: "2A19")
    private let queue = DispatchQueue(label: "baohe.ble")

    func read() async -> [(name: String, percent: Int)] {
        await withCheckedContinuation { c in
            queue.async {
                self.continuation = c
                self.central = CBCentralManager(delegate: self, queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 6) { self.finish() }
            }
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            let list = c.retrieveConnectedPeripherals(withServices: [svc])
            if list.isEmpty { return finish() }
            for p in list {
                retained.append(p)
                pending.insert(p.identifier)
                p.delegate = self
                c.connect(p)
            }
        case .unauthorized, .unsupported, .poweredOff:
            finish()
        default:
            break
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([svc]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { done(p) }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == svc }) else { return done(p) }
        p.discoverCharacteristics([chr], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let ch = s.characteristics?.first(where: { $0.uuid == chr }) else { return done(p) }
        p.readValue(for: ch)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let b = ch.value?.first, b > 0, b <= 100 { results.append((p.name ?? "蓝牙设备", Int(b))) }
        done(p)
    }

    private func done(_ p: CBPeripheral) {
        pending.remove(p.identifier)
        central?.cancelPeripheralConnection(p)
        if pending.isEmpty { finish() }
    }

    private func finish() {
        guard let c = continuation else { return }
        continuation = nil
        for p in retained { central?.cancelPeripheralConnection(p) }
        c.resume(returning: results)
    }
}
