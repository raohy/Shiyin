import AppKit
import CloudKit
import Foundation

/// iCloud 同步（R147、design §124.1）：开关、iCloud 账号的状态、用户的 id、这次开 app 的密钥和用量。
/// 开关和用户的 id 记在 SHIYIN_HOME/icloud-sync.json（跟着这份资料，不放共用的设置）
@MainActor @Observable
final class ICloudSync {
    static let shared = ICloudSync(file: Paths.home.appendingPathComponent("icloud-sync.json"))

    enum Status: Equatable {
        case checking
        case available
        case noAccount
        case restricted
        case temporarilyUnavailable
        /// 这个版本没有 iCloud 的权限（ad-hoc、自签的 Mac 版）
        case unsupportedBuild
        case failed(String)
    }

    nonisolated static let containerID = "iCloud.com.weiwei.shiyin"

    /// 拾音的 zone；DEBUG 可以用 SHIYIN_ICLOUD_ZONE 换一个（测试不碰用户的，design §124.6）
    nonisolated static var zoneName: String {
        #if DEBUG
        if let zone = ProcessInfo.processInfo.environment["SHIYIN_ICLOUD_ZONE"], !zone.isEmpty { return zone }
        #endif
        return "Shiyin"
    }

    /// 用户打开了 iCloud 同步
    private(set) var isOn = false
    /// iCloud 用户的 id（userRecordID 的 recordName）：上次拿到的，开 app 时不用等网络
    private(set) var user: String?
    private(set) var status: Status = .checking

    @ObservationIgnored let cache = CloudKitCache()
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var started = false
    @ObservationIgnored private var prepared = false

    init(file: URL) {
        self.file = file
        load()
    }

    /// iCloud 同步的账号（CloudRecords.icloud 的 account）：打开了、这台登录了 iCloud 才有
    var account: String? {
        guard isOn, Self.supported, let user else { return nil }
        switch status {
        case .noAccount, .restricted, .unsupportedBuild: return nil
        default: return "icloud \(user)"
        }
    }

    /// 开关能不能打开；不能的话是原因
    var blockedReason: String? {
        switch status {
        case .available: return nil
        case .checking: return String(localized: "正在确认 iCloud 账号…")
        case .noAccount: return String(localized: "这台 Mac 没有登录 iCloud：到「系统设置」登录 Apple 账号、打开 iCloud")
        case .restricted: return String(localized: "这台设备不允许使用 iCloud（家长控制、公司的管理设置）")
        case .temporarilyUnavailable: return String(localized: "iCloud 暂时不能用，稍后再试")
        case .unsupportedBuild: return String(localized: "这个版本不能用 iCloud 同步")
        case .failed(let message): return String(localized: "读不到 iCloud 账号：\(message)")
        }
    }

    // MARK: 权限、容器

    /// 有没有 iCloud 的权限：ad-hoc、自签版没有，这时一建 CKContainer 拾音就会结束，完全不碰 CloudKit（design §124.1）
    nonisolated static let supported: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) else { return false }
        return CFGetTypeID(value) == CFArrayGetTypeID() || CFGetTypeID(value) == CFStringGetTypeID()
    }()

    @ObservationIgnored private lazy var container: CKContainer? = Self.supported ? CKContainer(identifier: Self.containerID) : nil

    var store: CloudKitDatabaseStore? {
        container.map { CloudKitDatabaseStore(database: $0.privateCloudDatabase, zoneID: CKRecordZone.ID(zoneName: Self.zoneName)) }
    }

    var remote: CloudKitRecordsRemote? { store.map { CloudKitRecordsRemote(store: $0, cache: cache) } }

    // MARK: 开 app、账号

    /// 开 app 时（CloudRecords.start）：读账号、iCloud 账号换了就重读
    func start() {
        guard !started else { return }
        started = true
        guard Self.supported else {
            status = .unsupportedBuild
            return
        }
        NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { _ in
            Task { @MainActor in await ICloudSync.shared.refresh() }
        }
        Task { await refresh() }
    }

    /// 重读 iCloud 账号的状态、用户的 id；换了人是另一个账号（design §124.3）
    func refresh() async {
        guard let container else {
            status = .unsupportedBuild
            return
        }
        let before = account
        do {
            switch try await container.accountStatus() {
            case .available:
                let id = try await container.userRecordID().recordName
                if id != user {
                    user = id
                    cache.key = nil
                    cache.sizes = [:]
                    cache.complete = false
                    prepared = false
                    save()
                }
                status = .available
            case .noAccount: status = .noAccount
            case .restricted: status = .restricted
            case .temporarilyUnavailable: status = .temporarilyUnavailable
            default: status = .temporarilyUnavailable
            }
        } catch {
            log.error("icloud account check failed: \(error.logSummary, privacy: .public)")
            status = .failed(error.localizedDescription)
        }
        if isOn, status == .available { registerForNotifications() }
        if account != before { CloudRecords.icloud.accountChanged() }
    }

    /// 一轮开始前（CloudKitRecordsRemote.prepare 之前）：zone、通知的订阅，这次开 app 做一次
    func prepare() async {
        guard !prepared, let store else { return }
        do {
            try await store.prepare()
            prepared = true
        } catch {
            log.error("icloud prepare failed: \(error.logSummary, privacy: .public)")
        }
    }

    // MARK: 开关

    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        save()
        if on { registerForNotifications() }
        CloudRecords.icloud.accountChanged()
    }

    /// CloudKit 的通知（design §124.3）：打开了才登记（要 aps-environment 的权限）
    private func registerForNotifications() {
        NSApplication.shared.registerForRemoteNotifications()
    }

    /// 收到的远程通知是不是 CloudKit 的（Mac 的 AppDelegate、iPhone 的 PushAppDelegate 问）
    nonisolated static func isCloudKitNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo) != nil
    }

    // MARK: 文件

    private struct Stored: Codable {
        var on: Bool
        var user: String?
    }

    private func load() {
        guard let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        (isOn, user) = (stored.on, stored.user)
    }

    private func save() {
        do {
            try JSONEncoder().encode(Stored(on: isOn, user: user)).write(to: file, options: .atomic)
        } catch {
            log.error("icloud settings not saved: \(error.logSummary, privacy: .public)")
        }
    }
}
