import AppKit
import SwiftUI

/// 模块 UI bundle 的入口协议。bundle 的 Info.plist `NSPrincipalClass` 指向实现它的类
/// (必须继承 NSObject,类名 `PBoxMod_<id>.Module`)。所有方法都有默认实现——
/// PBoxKit 以后加方法不会破坏已发布模块的二进制兼容。
@MainActor
public protocol PBoxModuleUI: AnyObject {
    init(context: ModuleContext)
    /// 面板卡片内容(卡片外框、标题、头部按钮由壳绘制)
    func makeCard() -> AnyView?
    /// 顶栏小图标(≤ 26pt 高)
    func makeWidget() -> AnyView?
    /// 设置页内容(壳提供标题与外框;不要再写大标题)
    func makeSettings() -> AnyView?
    /// manifest `windows[]` 声明的窗口内容
    func makeWindowContent(_ name: String) -> AnyView?
    /// 卡片头部按钮(handler=event)/ 快捷键(handler=ui:x)
    func handle(_ action: ModuleAction)
    /// 壳即将退出
    func willTerminate()
}

public extension PBoxModuleUI {
    func makeCard() -> AnyView? { nil }
    func makeWidget() -> AnyView? { nil }
    func makeSettings() -> AnyView? { nil }
    func makeWindowContent(_ name: String) -> AnyView? { nil }
    func handle(_ action: ModuleAction) {}
    func willTerminate() {}
}

public enum ModuleAction: Sendable, Hashable {
    case cardButton(String)
    case hotkey(String)
}

/// 壳侧实现的后端(模块不直接用)。
@MainActor
public protocol ModuleContextBackend: AnyObject {
    func call(module: String, method: String, params: Data?) async throws -> Data
    func service(caller: String, target: String, method: String, payload: Data?) async throws -> Data
    func isModuleAvailable(_ id: String) -> Bool
    func subscribe(module: String, event: String, handler: @escaping @MainActor (Data) -> Void) -> UUID
    func unsubscribe(_ token: UUID)
    func ownSettings(module: String) -> Data
    func maskedSettings(module: String) -> Data
    func patchOwnSettings(module: String, patch: Data) throws
    func windowOp(module: String, name: String, op: WindowOp)
    func setWindowSize(module: String, name: String, size: CGSize)
    func toast(_ message: String)
    func openURL(_ url: URL)
    func reveal(_ url: URL)
    func pickFolder(prompt: String) async -> URL?
    func capability(module: String, _ name: String) -> AnyObject?
}

@frozen
public enum WindowOp: Sendable {
    case show, hide, toggle
}

/// 模块 UI 访问壳的**唯一入口**。模块 id 由壳构造时写死(无法冒充别的模块);
/// 窗口/能力/联动全部按 manifest 校验。
@MainActor
public final class ModuleContext {
    public let moduleID: String
    public let dataDirectory: URL
    private unowned let backend: any ModuleContextBackend
    private var subscriptions: [UUID] = []

    public init(moduleID: String, dataDirectory: URL, backend: any ModuleContextBackend) {
        self.moduleID = moduleID
        self.dataDirectory = dataDirectory
        self.backend = backend
    }

    // MARK: 本模块逻辑进程

    /// 调本模块逻辑进程方法。进程握手中会排队等待并自动重试(UI 首次请求不再因握手窗口期失败)。
    public func call<R: Decodable>(_ method: String, _ params: some Encodable, as type: R.Type = R.self) async throws -> R {
        let out = try await backend.call(module: moduleID, method: method, params: JSONEncoder().encode(params))
        return try JSONDecoder().decode(R.self, from: out)
    }

    /// 无参调用。
    public func call<R: Decodable>(_ method: String, as type: R.Type = R.self) async throws -> R {
        let out = try await backend.call(module: moduleID, method: method, params: nil)
        return try JSONDecoder().decode(R.self, from: out)
    }

    /// 不关心返回值的调用。
    public func send(_ method: String, _ params: some Encodable) async throws {
        _ = try await backend.call(module: moduleID, method: method, params: JSONEncoder().encode(params))
    }

    public func send(_ method: String) async throws {
        _ = try await backend.call(module: moduleID, method: method, params: nil)
    }

    /// 订阅事件:本模块进程 `host.emit(event)`,以及壳事件
    /// `up` / `down` / `wake` / `settingsChanged` / `modulesChanged` / `cardAction`。
    /// 返回值随订阅者释放(或调 cancel)自动退订。
    @discardableResult
    public func on(_ event: String, _ handler: @escaping @MainActor (Data) -> Void) -> ModuleSubscription {
        let token = backend.subscribe(module: moduleID, event: event, handler: handler)
        subscriptions.append(token)
        return ModuleSubscription(token: token, backend: backend)
    }

    /// 带解码的订阅。
    @discardableResult
    public func on<T: Decodable>(_ event: String, as type: T.Type, _ handler: @escaping @MainActor (T) -> Void) -> ModuleSubscription {
        on(event) { data in
            if let v = try? JSONDecoder().decode(T.self, from: data) { handler(v) }
        }
    }

    // MARK: 跨模块联动

    public func service<R: Decodable>(_ target: String, _ method: String, _ payload: some Encodable, as type: R.Type = R.self) async throws -> R {
        let out = try await backend.service(caller: moduleID, target: target, method: method, payload: JSONEncoder().encode(payload))
        return try JSONDecoder().decode(R.self, from: out)
    }

    /// 联动入口按钮要跟随目标模块可用性显隐(lessons #9),配合 `on("modulesChanged")` 刷新。
    public func isModuleAvailable(_ id: String) -> Bool { backend.isModuleAvailable(id) }

    // MARK: 设置(moduleSettings[本模块])

    /// 读自己的设置(真值,含 secretKeys)。缺省字段请在模型里给默认值。
    public func settings<T: Decodable>(as type: T.Type) -> T? {
        try? JSONDecoder().decode(T.self, from: backend.ownSettings(module: moduleID))
    }

    /// 原始 JSON 对象。
    public func settingsData() -> Data { backend.ownSettings(module: moduleID) }

    /// 浅合并写入(只写给出的键)。
    public func patchSettings(_ patch: some Encodable) throws {
        try backend.patchOwnSettings(module: moduleID, patch: JSONEncoder().encode(patch))
    }

    // MARK: 窗口(只能操作 manifest 声明的)

    public func showWindow(_ name: String) { backend.windowOp(module: moduleID, name: name, op: .show) }
    public func hideWindow(_ name: String) { backend.windowOp(module: moduleID, name: name, op: .hide) }
    public func toggleWindow(_ name: String) { backend.windowOp(module: moduleID, name: name, op: .toggle) }
    public func setWindowSize(_ name: String, _ size: CGSize) { backend.setWindowSize(module: moduleID, name: name, size: size) }

    // MARK: 宿主工具

    public func toast(_ message: String) { backend.toast(message) }
    public func openURL(_ url: URL) { backend.openURL(url) }
    public func reveal(_ url: URL) { backend.reveal(url) }
    /// 选文件夹(异步 NSOpenPanel,不阻塞主线程)。
    public func pickFolder(prompt: String = "选择") async -> URL? { await backend.pickFolder(prompt: prompt) }

    /// 壳能力对象(截图、剪贴板等);manifest 未声明返回 nil。
    public func capability<T: AnyObject>(_ name: String, as type: T.Type) -> T? {
        backend.capability(module: moduleID, name) as? T
    }
}

/// 订阅凭据。释放或 cancel 时退订。
@MainActor
public final class ModuleSubscription {
    private let token: UUID
    private weak var backend: (any ModuleContextBackend)?

    init(token: UUID, backend: any ModuleContextBackend) {
        self.token = token
        self.backend = backend
    }

    public func cancel() { backend?.unsubscribe(token) }
}

/// 无参数占位。
public struct Empty: Codable, Sendable, Hashable {
    public init() {}
}

/// 接受任意 JSON 的占位类型:只关心调用成没成功、不关心返回值时用(如跨模块联动)。
public struct PBoxAny: Decodable, Sendable {
    public init(from decoder: Decoder) throws {}
}
