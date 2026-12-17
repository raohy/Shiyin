import Foundation
import Network
import os

/// 这台设备有没有网络（R164.2、design §109.8）：没有网络时拾音云端的说法照实说「目前没有网络」，不说忙碌中。
/// 系统的网络状态（NWPathMonitor），app 启动时开始监看；状态不是 satisfied 算没有网络，还没拿到状态前算有网络
enum NetworkStatus {
    private static let offline = OSAllocatedUnfairLock(initialState: false)
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    private static let startLock = OSAllocatedUnfairLock(initialState: ())

    /// 开始监看（重复调用没关系）
    static func start() {
        startLock.withLock {
            guard monitor == nil else { return }
            let path = NWPathMonitor()
            path.pathUpdateHandler = { update in offline.withLock { $0 = update.status != .satisfied } }
            path.start(queue: DispatchQueue(label: "com.weiwei.shiyin.network"))
            monitor = path
        }
    }

    /// 测试固定有没有网络（不看这台电脑真的网络状态）
    nonisolated(unsafe) static var testOverride: Bool?

    static var isOffline: Bool {
        if let testOverride { return testOverride }
        #if DEBUG
        // 测试不能关用户的 Wi-Fi：-debugOffline YES 当成没有网络
        if UserDefaults.standard.bool(forKey: "debugOffline") { return true }
        #endif
        start()
        return offline.withLock { $0 }
    }
}
