import CloudKit
import Foundation

/// 会议的双向同步，两个各跑各的、可以一起开（design §124.7）：
/// `server` 是云端记录（R144、design §117，登录的公司服务器、拾音云端打开了云端记录时）；
/// `icloud` 是 iCloud 同步（R147、design §124，用户的 iCloud）。每场会议对每个账号一列同步状态（cloud_links）。
/// 一轮：通知云端这台删掉的 → 共用文件夹（云端记录这一边，design §126.2）→ 文件夹 → 拉别台的变更 → 推这台改过的 → 下载还没有的录音。同一时间只有一轮；
/// 打开拾音、打开开关、每 5 分钟（iCloud 60 秒）、这台改了东西后 30 秒（iCloud 5 秒）、收到 iCloud 的通知时跑。log 只写场数、字节、HTTP 状态
@MainActor @Observable
final class CloudRecords {
    enum Channel { case server, icloud }

    static let server = CloudRecords(.server)
    static let icloud = CloudRecords(.icloud)
    static var all: [CloudRecords] { [icloud, server] }

    let channel: Channel

    init(_ channel: Channel) { self.channel = channel }

    enum Phase: Equatable {
        case idle
        case syncing(done: Int, total: Int)
        /// 云端的空间满了（R144.5）
        case full(used: Int64, quota: Int64)
        case failed(String)
    }

    /// 空间满了、或方案没有空间（上限 0）
    var isFull: Bool { if case .full = phase { true } else { false } }

    struct Counts: Equatable { var synced = 0, pending = 0 }
    struct Usage: Equatable { var count: Int; var used: Int64; var quota: Int64? }

    private(set) var phase: Phase = .idle
    private(set) var counts = Counts()
    private(set) var usage: Usage?
    private(set) var lastSynced: Date?
    /// 一直失败、跳过的会议（侧栏列出来）：上传的是这台的 id，下载的是云端的 id
    private(set) var skipped: Set<Int64> = []
    private(set) var skippedRemote: Set<String> = []
    /// 每次同步、改了状态就加一：画面读它，每场的云朵跟着更新
    private(set) var tick = 0
    /// 共用文件夹（design §126.2，只有云端记录这一边）：上一次 GET shared 拿到的，云端 id → 成员、场数、网页版；共用的窗口读它
    var sharedFolders: [String: SharedFolders.Remote] = [:]
    /// 这台共用、停止、离开、改了成员就加一：同步拿 GET shared 的时候刚好改了，那次的清单可能是旧的，不套用
    @ObservationIgnored var sharedEdits = 0

    @ObservationIgnored private var running = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var failures: [Int64: Int] = [:]
    @ObservationIgnored private var remoteFailures: [String: Int] = [:]
    /// 下载录音失败的次数（解不开、写不进来）：三次之后那场跳过（列在 skipped），其他场照样下载
    @ObservationIgnored private var audioFailures: [Int64: Int] = [:]
    /// 推的时候别台先存了、已经再跑过一轮的（同一场只多跑一次，design §117.4）
    @ObservationIgnored private var retried: Set<Int64> = []
    /// 开着的编辑器（token → 会议 id）、因为编辑中先不套用的会议
    @ObservationIgnored private var editors: [UUID: Int64] = [:]
    @ObservationIgnored private var held: Set<Int64> = []
    @ObservationIgnored private weak var model: AppModel?

    nonisolated static let interval: Duration = .seconds(300)
    nonisolated static let debounce: Duration = .seconds(30)
    /// iCloud（design §124.3）：别台改了有通知，定时的只是补漏；这台改了很快送出
    nonisolated static let icloudInterval: Duration = .seconds(60)
    nonisolated static let icloudDebounce: Duration = .seconds(5)

    private var server: EnterpriseServer { .shared }

    /// 这个账号的代号：iCloud 是「icloud <iCloud 用户的 id>」（打开了、这台登录了 iCloud 才有）；
    /// 云端记录是登录的服务器（「服务器网址 邮箱」，可以用云端记录才有）
    var account: String? {
        switch channel {
        case .icloud: return ICloudSync.shared.account
        case .server:
            guard let url = server.savedURL, let account = server.account, account.records == true else { return nil }
            return Self.accountKey(url, email: account.email)
        }
    }

    /// 远程（design §124.1）
    var remote: RecordsRemote {
        if channel == .icloud, let remote = ICloudSync.shared.remote { return remote }
        return ServerRecordsRemote()
    }

    /// 这个是 iCloud 同步
    var usesICloud: Bool { channel == .icloud }

    nonisolated static func accountKey(_ url: URL, email: String) -> String {
        url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() + " " + email.lowercased()
    }

    /// 这个账号有没有打开云端记录（读 tick：登录、打开、每一轮之后画面跟着重算）
    var enabled: Bool {
        _ = tick
        return isEnabled
    }

    /// 开关和这个账号每场的同步状态记在内存（refreshCounts 读一次）：画面重算时不查数据库（design §118.3）
    @ObservationIgnored private var isEnabled = false
    @ObservationIgnored private var statuses: [Int64: AppDatabase.CloudMeeting] = [:]

    func start(model: AppModel) {
        self.model = model
        if channel == .icloud { ICloudSync.shared.start() }
        refreshCounts()
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: self?.usesICloud == true ? Self.icloudInterval : Self.interval)
            }
        }
    }

    /// 回到前景（design §124.3）：iCloud 马上同步一轮；云端记录上一轮超过 5 分钟才跑（每点一下 app 都打服务器太频繁）
    func becameActive() {
        guard enabled else { return }
        if channel == .server, let lastSynced, Date().timeIntervalSince(lastSynced) < 300 { return }
        Task { await sync() }
    }

    /// 登录、退出登录、换账号（AppModel.refreshEnvironment 叫）
    func accountChanged() {
        refreshCounts()
        guard enabled else { return }
        soon?.cancel()
        Task { await sync() }
    }

    /// 这台改了东西（AppModel.reload 叫）：30 秒后同步，连续改只跑一次
    func changed() {
        refreshCounts()   // 改了东西：trigger 标了要上传，云朵、侧栏跟着变
        guard enabled else { return }
        soon?.cancel()
        let wait = usesICloud ? Self.icloudDebounce : Self.debounce
        soon = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            // 同步另外开一个 Task：套用别台的变更时 reload() 又会叫 changed()、取消 soon，只能取消等待，不能中断正在跑的这一轮
            Task { await self?.sync() }
        }
    }

    // MARK: 开关（R144.1、R144.8）

    /// all：这台现有的也存上去；否则只存之后建的
    /// 侧栏的「重试」：跳过的那几场再试一次（下载的从头拉变更）
    func retrySkipped() {
        (skipped, skippedRemote, failures, remoteFailures, audioFailures) = ([], [], [:], [:], [:])
        Task { await sync() }
    }

    func enable(all: Bool) {
        guard let account, let model else { return }
        try? model.db.enableCloud(account, since: all ? nil : Clock.now())
        (skipped, skippedRemote, failures, remoteFailures, audioFailures) = ([], [], [:], [:], [:])
        refreshCounts()
        Task { await sync() }
    }

    func disable() {
        guard let account, let model else { return }
        try? model.db.disableCloud(account)
        phase = .idle
        refreshCounts()
    }

    /// 删除云端上的全部（这台的不删）
    func deleteRemote() async throws {
        guard let account, let model else { return }
        // 等正在跑的那一轮结束、删完之前不开新的一轮：不然那一轮会拉到刚写的「整个清掉」，把这台的会议当成别台清掉的、
        // 标成不再同步，重新打开时就不会放回去
        while running { try await Task.sleep(for: .milliseconds(200)) }
        running = true
        defer {
            running = false
            again = false
        }
        try await remote.deleteAll()
        try model.db.forgetCloud(account)
        usage = nil
        lastSynced = nil
        phase = .idle
        refreshCounts()
        model.reload()
    }

    /// 这台的会议有几场、多大（第一次打开时问要不要全部存上去）
    func unassignedSummary() -> (count: Int, bytes: Int64) {
        guard let model, let account, let meetings = try? model.db.unassignedMeetings(account) else { return (0, 0) }
        let bytes = meetings.reduce(Int64(0)) { total, m in
            total + (m.hasAudio ? Int64((try? m.audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) / 4 : 0)
        }
        return (meetings.count, bytes)
    }

    /// 重读开关、每场的状态、场数；跟原本一样就不通知画面
    func refreshCounts() {
        var enabled = false
        var statuses: [Int64: AppDatabase.CloudMeeting] = [:]
        if let account, let model {
            enabled = (try? model.db.cloudState(account))?.enabled == true
            for m in (try? model.db.cloudMeetings(account)) ?? [] { statuses[m.id] = m }
        }
        let values = Array(statuses.values)
        let counts = Counts(synced: values.filter { $0.revision != nil && $0.dirty == 0 }.count,
                            pending: values.filter { $0.dirty != 0 }.count)
        guard enabled != isEnabled || statuses != self.statuses || counts != self.counts else { return }
        (isEnabled, self.statuses) = (enabled, statuses)
        if counts != self.counts { self.counts = counts }
        tick += 1
    }

    /// 录音只在云端的会议（这一边；本机只留最近的录音，R152）：画面用，读内存里的状态
    var offloadedIds: [Int64] {
        _ = tick
        return isEnabled ? statuses.values.filter(\.audioOffloaded).map(\.id) : []
    }

    /// 这场的同步状态（画面用）：云端记录打开、这场算这个账号的才有
    func status(_ id: Int64) -> AppDatabase.CloudMeeting? {
        _ = tick
        return isEnabled ? statuses[id] : nil
    }

    // MARK: 一场会议

    /// 「⋯」的「存到云端」：放到这一边（打开的每一边都叫，design §124.7）
    func add(_ id: Int64) {
        guard enabled, let account, let model else { return }
        try? model.db.addToCloud(id, account: account)
        changed()
        refreshCounts()
    }

    /// 「不再同步这场」：这台留着、之后也不会自动放上去；每一边云端上的那份排进删除的队列（cloud_deletes），在各自的那一轮删
    /// （一边连不上就下一轮再删，不会因为另一边删了一半，下一轮又用新的 id 推回去）
    static func exclude(_ id: Int64) async throws {
        guard let model = server.model ?? icloud.model else { return }
        // 录音只在云端（R152.6）：菜单那里跳确认前就挡了（excludeBlocked），这里是确认期间又变了的时候
        if excludeBlocked(id, model: model) { return }
        try model.db.excludeFromCloudQueuingDeletes(id)
        all.forEach { $0.refreshCounts() }
        model.reload()
        for channel in all where channel.enabled { Task { await channel.sync() } }
    }

    /// 「不再同步这场」做不了：录音只在云端（R152.6），云端那份删了录音就没了。开始下载、说明「先下载回来」，回传 true。
    /// 菜单在跳确认之前先问：不然读完「云端上的这场会删掉」按了「不再同步」才说要先下载（code review 2026-12-07）
    static func excludeBlocked(_ id: Int64, model: AppModel) -> Bool {
        guard let problem = model.cloudAudioProblem([id]) else { return false }
        model.noticeMessage = problem == CloudRecordsText.audioNeedsSignIn ? problem
            : String(localized: "这场的录音只在云端，先下载回来，好了再选「不再同步这场」")
        return true
    }

    /// 这场在打开的任何一边（画面用：云朵、删除的说明）
    static func anyStatus(_ id: Int64) -> [AppDatabase.CloudMeeting] { all.compactMap { $0.status(id) } }

    /// 这场的录音在等云端下载（新电脑、别台换了录音）：从哪一边（iCloud 先）；会议页在播放条的位置写「正在从…下载录音…」（design §117.3、§124.3）
    static func downloadingAudio(_ id: Int64?) -> CloudRecords? {
        guard let id else { return nil }
        return all.first { $0.status(id)?.audioPending == true }
    }

    // MARK: 一轮

    func sync() async {
        guard let account, let model, enabled else { return }
        if running { again = true; return }
        running = true
        defer {
            running = false
            refreshCounts()
            if again { again = false; Task { await sync() } }
        }
        do {
            try await round(account: account, model: model)
            if case .full = phase {} else { phase = .idle }
            lastSynced = Date()
        } catch is CancellationError {
            phase = .idle
        } catch {
            log.error("cloud sync failed: \(error.logSummary, privacy: .public)")
            // 服务器的错误（Failure）已经照云端、公司写好；服务器的回应解不开，拾音云端用中性的说法（R164）；
            // 这台电脑上的错误（磁盘、数据库、密钥）照实说，不是云端的问题、再试也不会好
            phase = .failed(error is DecodingError ? EnterpriseServer.named(error.localizedDescription, cloud: EnterpriseServer.cloudBusy)
                            : error.localizedDescription)
        }
    }

    private func round(account: String, model: AppModel) async throws {
        let db = model.db
        guard let state = try db.cloudState(account), let since = state.enabledAt else { return }
        try db.assignCloudMeetings(account, since: since)
        // v27 之前记的冲突：清掉、从头拉一次，照时间重新比（design §117.4）
        if try db.clearCloudConflicts(account) > 0 { try db.setCloudCursor(account, "0") }
        if usesICloud { await ICloudSync.shared.prepare() }
        let remote = self.remote
        await remote.prepare()
        try await pushDeletes(account, db: db)
        // 共用文件夹在拉文件夹之前套用（design §126.2）：被移除、停止共用的先变回一般的，我加入的不会被当成别台删掉的文件夹
        try await pullShared(model: model)
        try await pullFolders(account, model: model)
        try await pull(account, model: model)
        try await pushFolders(account, db: db)
        try await push(account, model: model)
        try await downloadAudio(account, model: model)
        await refreshUsage()
    }

    // MARK: 删除

    private func pushDeletes(_ account: String, db: AppDatabase) async throws {
        for (cloudId, base) in try db.cloudDeletes(account) {
            // 删之前别台又改了：下一轮拉下来当成新的一场（不默默丢掉别台的修改）
            try await remote.delete(cloudId, base: base)
            try db.removeCloudDelete(account, cloudId: cloudId)
        }
    }

    // MARK: 共用文件夹（design §126.2）

    /// GET shared：公司的服务器、账号有共用文件夹时才拿（iCloud、拾音云端没有）
    private func pullShared(model: AppModel) async throws {
        guard channel == .server, server.kind == .company, server.account?.sharedFolders == true else { return }
        let edits = sharedEdits
        guard let list = try await SharedFolders.list() else { return }
        // 拿的时候这台刚好共用、停止、离开了：这次的清单可能是旧的（会把刚共用的文件夹变回一般的），下一轮再套用
        guard edits == sharedEdits else {
            again = true
            return
        }
        try applyShared(list, model: model)
    }

    // MARK: 文件夹

    private typealias FolderJSON = RecordFolder

    private static func canonical(_ folders: [FolderJSON]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(folders.sorted { $0.id < $1.id })) ?? Data(), as: UTF8.self)
    }

    private func pullFolders(_ account: String, model: AppModel) async throws {
        let db = model.db
        let reply = try await remote.folders()
        guard let state = try db.cloudState(account), reply.revision != state.foldersRevision else { return }
        if reply.revision == 0 {
            // 云端的文件夹整份没了（别台按了「删除云端上的记录」、管理者删除）：这台的文件夹留着，不是别台删掉了；接着重新传上去
            try db.setCloudFolders(account, revision: 0, synced: "")
            return
        }
        let previous = Set(((try? JSONDecoder().decode([FolderJSON].self, from: Data((state.foldersSynced ?? "[]").utf8))) ?? []).map(\.id))
        // 层次照清单的 parent（design §128.4）；旧版推的（没有 parent）本机的层次不动。有改到就重读（侧栏的名称、层次）
        let before = try db.folders()
        try db.applyCloudFolders(reply.folders, previous: previous)
        if try db.folders() != before { model.reload() }
        try db.setCloudFolders(account, revision: reply.revision, synced: Self.canonical(reply.folders))
    }

    private func pushFolders(_ account: String, db: AppDatabase) async throws {
        guard let state = try db.cloudState(account) else { return }
        // 每个文件夹带上层的云端 id，第一层 ""（design §128.4）；顺序沿用上一次同步的清单
        let synced = (try? JSONDecoder().decode([FolderJSON].self, from: Data((state.foldersSynced ?? "[]").utf8))) ?? []
        let list = try db.cloudFolderList(synced: synced)
        let canonical = Self.canonical(list)
        guard canonical != state.foldersSynced else { return }
        // 别台先改了（nil）：下一轮先拉下来再推
        guard let revision = try await remote.putFolders(list, base: state.foldersRevision) else { return }
        try db.setCloudFolders(account, revision: revision, synced: canonical)
    }

    // MARK: 拉

    private func pull(_ account: String, model: AppModel) async throws {
        let db = model.db
        var cursor = try db.cloudState(account)?.cursor ?? "0"
        // 有没套用的那笔（跳过的、编辑中先不套用的）之后 cursor 就不往前存：下一轮、重开拾音时重列，套用过的看版本略过，
        // 不会把那一场忘掉（design §117.3）
        var persist = true
        let remote = self.remote
        while true {
            let (all, next, more) = try await remote.changes(since: cursor)
            // 已经套用过的先滤掉（自己刚推上去的也会在变更里，不滤的话每一轮侧栏都在「同步中」；服务器的照样，design §124.3）
            let records = try all.filter { try needsApply($0, account: account, db: db) }
            for (index, record) in records.enumerated() {
                if skippedRemote.contains(record.id) { persist = false; continue }
                phase = .syncing(done: index, total: records.count)
                do {
                    if try await !apply(record, account: account, model: model) { persist = false }
                    remoteFailures[record.id] = nil
                } catch is RecordsRemoteNotReady {
                    // 远程的这场刚好在换（录音、内容换了）：下一轮再来，不算失败
                    persist = false
                } catch let error where Self.stopsRound(error) {
                    throw error   // 连接、服务器、iCloud 暂时的问题：整轮停下来，cursor 不前进
                } catch {
                    // 这一笔本身有问题（封包打不开、写不进数据库）：三次之后跳过，其他的照样同步（design §117.3）
                    remoteFailures[record.id, default: 0] += 1
                    guard remoteFailures[record.id]! >= 3 else { throw error }
                    skippedRemote.insert(record.id)
                    persist = false
                    log.error("cloud pull skipped a record: \(error.logSummary, privacy: .public)")
                }
            }
            if persist { try db.setCloudCursor(account, next) }
            cursor = next
            if !more { break }
        }
    }

    /// 连接、服务器、iCloud 暂时的问题：整轮停下来，不算哪一场的错（design §117.3、§124.3）。
    /// 其他（封包打不开、录音解不开、写不进数据库）才是那一场本身的问题，三次之后跳过
    nonisolated static func stopsRound(_ error: Error) -> Bool {
        if error is EnterpriseServer.Failure || error is URLError || error is CancellationError { return true }
        guard let error = error as? CKError else { return false }
        switch error.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
             .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
            return true
        default:
            return false
        }
    }

    /// 这一笔有没有事要做（同 apply 开头略过的那两种）：没有这场的墓碑、这台已经是这个版本或更新的
    private func needsApply(_ record: RemoteRecord, account: String, db: AppDatabase) throws -> Bool {
        let local = try db.meetingId(cloudId: record.id, account: account)
        if record.deleted { return local != nil }
        if let local, let revision = try db.cloudMeeting(local, account: account)?.revision, revision >= record.revision { return false }
        return true
    }

    /// 一笔别台的变更（design §117.3 的 1）。回传 false：这一笔先不套用（编辑器开着），之后再来
    private func apply(_ record: RemoteRecord, account: String, model: AppModel) async throws -> Bool {
        let db = model.db
        var local = try db.meetingId(cloudId: record.id, account: account)
        // 这一边还没有、别的账号有同一个 id：同一场会议（另一边先拉到了，design §124.7），接在那一场上，不另外建一场
        let ownLink = local != nil
        if local == nil, !record.deleted { local = try db.meetingId(cloudId: record.id) }
        let cloud = try local.flatMap { try db.cloudMeeting($0, account: account) }
        if record.deleted {
            guard ownLink, let local, let cloud else { return true }
            if record.purged {
                // 云端整个清掉了：这台的会议留着，只停这一边（之后不会自动存上去这一边，别的账号照常）
                try db.excludeFromCloud(local, account: account)
                try db.removeCloudDelete(account, cloudId: record.id)
                model.reload()
            } else if cloud.dirty == 0 {
                model.deleteFromCloudSync(local)
                try db.removeCloudDelete(account, cloudId: record.id)
            } else {
                // 别台永久删除、这台改过（design §117.4）：改过的留着，用新的云端 id 重新存上去
                try db.newCloudIdentity(local, account: account)
            }
            return true
        }
        if ownLink, let cloud, let revision = cloud.revision, revision >= record.revision { return true }   // 自己传上去的、已经套用过的
        let version = record.meta["version"] as? String
        let editedAt = record.meta["editedAt"] as? String
        let audioLocal = try audioLocal(record, local: local, cloud: ownLink ? cloud : nil, db: db)
        if let local, let version, version == (try db.cloudVersion(local)) {
            // 同一份内容（从另一边先到了、两台都开着云端记录和 iCloud，design §124.7）：不算冲突、不用下载，记成同步到这个版本
            try db.markCloudSynced(local, account: account, cloudId: record.id, revision: record.revision, audioSha: record.audioSha,
                                   audioLocal: audioLocal)
            return true
        }
        // 这台有没有还没传的修改：这一边的 link 改过；接上别的账号那场时，看那场别的账号有没有改过
        let edited: Bool
        if let local, ownLink, let cloud {
            edited = cloud.dirty != 0
        } else if let local {
            edited = try db.cloudLinks(local).contains { $0.account != account && $0.dirty != 0 }
        } else {
            edited = false
        }
        // 两台都改了：整场以最后改的为准（design §117.4、D239）。这台的比较晚：记成从云端这一版改的，这一轮推上去盖掉；
        // 云端的比较晚：照下面套用，这台那次的修改不要了
        if let local, edited,
           try !Self.remoteIsLater(editedAt: editedAt, version: version, localEditedAt: db.cloudEditedAt(local), localVersion: db.cloudVersion(local)) {
            if !ownLink { try db.linkCloudId(local, account: account, cloudId: record.id) }
            try db.keepLocalVersion(local, account: account, remoteRevision: record.revision)
            return true
        }
        // 编辑器开着的那场先不套用：编辑器里是旧的内容，存的时候会把刚套用的盖掉；关掉后（setEditing）再同步一次
        if let local, isEditing(local, model: model) {
            held.insert(local)
            return false
        }
        let file = try await remote.content(record.id, revision: record.revision)
        defer { try? FileManager.default.removeItem(at: file) }
        let folder = try (record.meta["folderId"] as? String).flatMap { try db.folderId(cloudId: $0) }
        let trashedAt = record.meta["trashedAt"] as? String
        // 内容、文件夹、垃圾桶、云端的版本在同一个交易里写（design §117.3）：中途失败、app 被结束都是整个没做，下一轮重来，
        // 不会留下套用一半、被当成这台改过的假冲突。内容版本设成远程的；trigger 把另一边（有开的话）标成要上传，转过去（design §124.7）
        let (cloudId, revision, audioSha) = (record.id, record.revision, record.audioSha)
        let id: Int64
        if let local {
            try await Task.detached {
                try MeetingPackage.apply(file, into: local, db: db) {
                    try db.setFolderForSync(local, folderId: folder)
                    try db.setTrashedForSync(local, deletedAt: trashedAt)
                    try db.markCloudSynced(local, account: account, cloudId: cloudId, revision: revision, audioSha: audioSha, audioLocal: audioLocal)
                    try db.setCloudVersion(local, version, editedAt: editedAt)
                }
            }.value
            id = local
        } else {
            id = try await Task.detached {
                try MeetingPackage.importPackage(file, db: db, folder: folder, folderFromPackage: false) { id in
                    try db.setFolderForSync(id, folderId: folder)
                    try db.setTrashedForSync(id, deletedAt: trashedAt)
                    try db.markCloudSynced(id, account: account, cloudId: cloudId, revision: revision, audioSha: audioSha, audioLocal: audioLocal)
                    try db.setCloudVersion(id, version, editedAt: editedAt)
                }
            }.value.id!
        }
        model.reload()
        if model.selection == id { model.reloadDetail() }
        return true
    }

    /// 两台都改了时云端的是不是比较晚（design §117.4）：比改的时间，一样时比内容版本（两台各自比，结果一样）；
    /// 云端没带时间的（旧版推的）当成比较早
    nonisolated static func remoteIsLater(editedAt: String?, version: String?, localEditedAt: String, localVersion: String?) -> Bool {
        (editedAt ?? "", version ?? "") > (localEditedAt, localVersion ?? "")
    }

    /// 这一笔的录音在这台的状态：跟这一边上次的一样就照旧；这场别的账号有同一份（sha 一样）就用那份；不然排着下载
    private func audioLocal(_ record: RemoteRecord, local: Int64?, cloud: AppDatabase.CloudMeeting?, db: AppDatabase) throws -> String? {
        guard let sha = record.audioSha else { return nil }
        if sha == cloud?.audioSha { return cloud?.audioLocal }
        if let local, let same = try db.cloudLinks(local).first(where: { $0.audioSha == sha && $0.audioLocal != nil && !$0.audioPending }) {
            return same.audioLocal
        }
        return AppDatabase.cloudAudioPending
    }

    // MARK: 编辑器开着的那场先不套用（design §117.3）

    /// 会议记录的编辑、逐字稿改一段开着（id 有值）、关掉（nil）。关掉时有先不套用的就马上同步一次
    func setEditing(_ token: UUID, _ id: Int64?) {
        let before = editors[token]
        editors[token] = id
        guard let before, before != id, held.contains(before), let model, !isEditing(before, model: model) else { return }
        held.remove(before)
        Task { await sync() }
    }

    /// 编辑会议的画面开着、正在套用编辑，或会议记录、逐字稿的编辑器开着
    private func isEditing(_ id: Int64, model: AppModel) -> Bool {
        editors.values.contains(id) || model.editingMeeting == id || model.applyingEdit == id
    }

    // MARK: 推

    private func push(_ account: String, model: AppModel) async throws {
        let db = model.db
        let ids = try db.cloudMeetingsToPush(account).filter { id in
            !(model.recorder.isRecording && model.recorder.meetingId == id) && !skipped.contains(id)
        }
        // 拾音云端的方案没有空间（R144.10）：不打包、不转录音就知道传不上去；升级后账号资料的上限变了，下一轮接着传
        if !ids.isEmpty, let used = remote.noSpace() {
            phase = .full(used: used, quota: 0)
            return
        }
        for (index, id) in ids.enumerated() {
            try Task.checkCancellation()
            phase = .syncing(done: index, total: ids.count)
            do {
                try await push(id, account: account, model: model)
                failures[id] = nil
            } catch let failure as EnterpriseServer.Failure {
                try? db.failCloudUpload(id, account: account)
                if case .server(let kind, _) = failure, kind == "too_large" { return }
                // 共用文件夹已经不是成员（拿 GET shared 之后才被移除）：这场留着要上传，马上再一轮（先套用 GET shared，
                // 文件夹变回一般的，就不带 sharedFolder；同一场只多跑一次），其他场照传（design §126.1）
                if case .server(let kind, _) = failure, kind == "not_member" {
                    if retried.insert(id).inserted { again = true }
                    log.info("cloud push: not a member of the shared folder any more")
                    continue
                }
                throw failure
            } catch let error where Self.stopsRound(error) {
                // 取消、连不上、iCloud 暂时不能用：整轮停下来，不算这场的错（离线几分钟不会把会议都跳过）
                try? db.failCloudUpload(id, account: account)
                throw error
            } catch {
                // 这场本身有问题（封包打不开、录音转不了）：三次之后跳过，其他场照传
                try? db.failCloudUpload(id, account: account)
                failures[id, default: 0] += 1
                if failures[id]! >= 3 { skipped.insert(id) }
                log.error("cloud push skipped a meeting: \(error.logSummary, privacy: .public)")
            }
        }
    }

    private func push(_ id: Int64, account: String, model: AppModel) async throws {
        let db = model.db
        guard let cloud = try db.cloudMeeting(id, account: account) else { return }
        let bundle = try model.exportBundle(meetingId: id)
        let meeting = bundle.meeting
        let (cloudId, baseRevision) = try db.beginCloudUpload(id, account: account)
        let temp = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let content = temp.appendingPathComponent("content.shiyin")
        try await Task.detached { try MeetingPackage.export(bundle, to: content, includeAudio: false) }.value

        // 录音：这台的档跟上次传的一样就沿用；这台没有录音（被资料保留删了）也沿用云端的
        var audio = RecordAudio.none
        var audioSha = cloud.audioSha, audioLocal = cloud.audioLocal
        if meeting.hasAudio, FileManager.default.fileExists(atPath: meeting.audioURL.path), let signature = CloudAudio.signature(meeting.audioURL) {
            if signature == cloud.audioLocal, cloud.audioSha != nil {
                audio = .keep
            } else if let same = try db.cloudLinks(id).first(where: { $0.audioLocal == signature && $0.audioSha != nil }), let sha = same.audioSha,
                      try CloudAudio.sha256(meeting.audioURL) == sha {
                // 这台的录音就是另一边下载来的那份（压缩过的 AAC）：直接用，不重新压缩（design §124.7）。
                // 要比过内容：另一边是这台自己上传的话，那边记的 sha 是压缩后的档，跟这台的源文件（WAV、原本的 m4a）不一样
                let bytes = Int64((try meeting.audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                audio = .file(CloudAudio.Encoded(url: meeting.audioURL, bytes: bytes, sha256: sha, channels: CloudAudio.channels(meeting.audioURL)))
                (audioSha, audioLocal) = (sha, signature)
            } else {
                let encoded = try await CloudAudio.encode(meeting.audioURL, to: temp.appendingPathComponent("audio.m4a"))
                audio = .file(encoded)
                (audioSha, audioLocal) = (encoded.sha256, signature)
            }
        } else if cloud.audioSha != nil {
            audio = .keep
        }
        var meta: [String: Any] = [
            "title": meeting.displayTitle, "meetingDate": meeting.meetingDate, "language": meeting.language, "createdAt": meeting.createdAt,
            "folderId": try db.folderCloudId(meeting.folderId) ?? NSNull(), "trashedAt": meeting.deletedAt ?? NSNull(),
        ]
        if let duration = meeting.durationSeconds { meta["durationSeconds"] = duration }
        // 内容版本：同一份修改从两边到时认得出来（design §124.7）。还没有的（没改过、旧版拉下来的）先给一个：
        // 不带的话另一台从两边拉到时认不出是同一份，会互相再推一次
        var version = try db.cloudVersion(id)
        if version == nil {
            version = UUID().uuidString.lowercased()
            try db.setCloudVersion(id, version, editedAt: meeting.updatedAt)
        }
        meta["version"] = version
        // 改的时间：两台都改了时以最后改的为准（design §117.4）
        meta["editedAt"] = try db.cloudEditedAt(id)
        // 所在的文件夹是共用的：带 sharedFolder（design §126.1，只有服务器）
        let sharedFolder = channel == .server ? try db.sharedFolderCloudId(meeting.folderId) : nil
        switch try await remote.put(cloudId, base: baseRevision, meta: meta, content: content, audio: audio, sharedFolder: sharedFolder) {
        case .done(let revision):
            try db.finishCloudUpload(id, account: account, revision: revision, audioSha: audioSha, audioLocal: audioLocal)
            retried.remove(id)
        case .conflict(let remote):
            if remote < 0 {
                // 云端已经删了、这台改过（design §117.4）：改过的留着，用新的云端 id 重新存上去
                try db.newCloudIdentity(id, account: account)
            } else {
                // 拉完到推之间别台先存了：维持要上传，再一轮拉下来比时间
                try db.failCloudUpload(id, account: account)
            }
            if retried.insert(id).inserted { again = true }
        case .full(let used, let quota, let message):
            phase = .full(used: used, quota: quota)
            throw EnterpriseServer.Failure.server(kind: "too_large", message: message)
        }
    }

    // MARK: 下载

    /// 还没有的录音（新电脑、云端换了录音）：一场一场下载，打开的那场先（design §117.3）
    private func downloadAudio(_ account: String, model: AppModel) async throws {
        let db = model.db
        var pending = try db.cloudAudioPending(account)
        if let selected = model.selection, let index = pending.firstIndex(of: selected) { pending.insert(pending.remove(at: index), at: 0) }
        for id in pending where !skipped.contains(id) {
            try Task.checkCancellation()
            do {
                try await downloadAudio(id, account: account, model: model)
                audioFailures[id] = nil
            } catch is RecordsRemoteNotReady {
                continue   // 云端的这场刚好在换录音、还没传完：这场下一轮再来，其他场照样下载、这一轮不算失败
            } catch let error where Self.stopsRound(error) {
                throw error
            } catch {
                // 这场的录音本身有问题（解不开、写不进来）：三次之后跳过（列在侧栏），其他场照样下载
                audioFailures[id, default: 0] += 1
                if audioFailures[id]! >= 3 { skipped.insert(id) }
                log.error("cloud audio download skipped a meeting: \(error.logSummary, privacy: .public)")
            }
        }
    }

    private func downloadAudio(_ id: Int64, account: String, model: AppModel) async throws {
        let db = model.db
        guard let cloud = try db.cloudMeeting(id, account: account), let cloudId = cloud.cloudId, let revision = cloud.revision,
              let sha = cloud.audioSha, cloud.dirty == 0, var meeting = try db.meeting(id) else { return }
        let file = try await remote.audio(cloudId, revision: revision, sha: sha)
        let old = meeting.hasAudio ? meeting.audioURL : nil
        meeting.audioFile = "\(id).m4a"
        if FileManager.default.fileExists(atPath: meeting.audioURL.path) { try FileManager.default.removeItem(at: meeting.audioURL) }
        try FileManager.default.moveItem(at: file, to: meeting.audioURL)
        if let old, old != meeting.audioURL { try? FileManager.default.removeItem(at: old) }
        // 换了录音文件名会被 trigger 标成改过：这是云端的那份，这一边不用再传（别的账号没有这份的转过去）
        try db.setCloudAudioFile(id, file: meeting.audioFile, account: account, cloudId: cloudId, revision: revision, sha: sha,
                                 local: CloudAudio.signature(meeting.audioURL))
        if model.selection == id { model.reloadDetail(forceAudio: true) }
        #if os(macOS)
        // iPhone 关掉云端处理时录的（R147.4、design §124.3）：只有实时逐字稿、还没正式转录，就在这台转录、之后照常整理
        if try db.segments(id).isEmpty, try !db.activeJobs().contains(where: { $0.meetingId == id }) {
            _ = try db.enqueue(id, kind: .transcribe)
            model.runner.wake()
            log.info("cloud: queued transcription for a synced recording")
        }
        #endif
    }

    private func refreshUsage() async {
        guard let usage = await remote.usage() else { return }
        self.usage = usage
        if case .full = phase, let quota = usage.quota, usage.used < quota { phase = .idle }
    }

    #if DEBUG
    /// shiyinctl cloud state：账号、开关、阶段、每场的同步状态（标题给测试比对用，DEBUG 才有）
    func debugState(_ model: AppModel) -> [String: Any] {
        var state: [String: Any] = ["account": account ?? NSNull(), "enabled": enabled, "synced": counts.synced, "pending": counts.pending,
                                    "running": running, "skipped": skipped.sorted(), "skippedRemote": skippedRemote.sorted()]
        switch phase {
        case .idle: state["phase"] = "idle"
        case .syncing(let done, let total): state["phase"] = "syncing \(done)/\(total)"
        case .full(let used, let quota): state["phase"] = "full \(used)/\(quota)"
        case .failed(let message): state["phase"] = "failed: \(message)"
        }
        if let usage { state["usage"] = ["count": usage.count, "used": usage.used, "quota": usage.quota ?? -1] }
        if let account, let meetings = try? model.db.cloudMeetings(account) {
            state["meetings"] = meetings.map { m -> [String: Any] in
                let meeting = try? model.db.meeting(m.id)
                return ["id": m.id, "title": meeting?.displayTitle ?? "", "cloudId": m.cloudId ?? "", "revision": m.revision ?? -1, "dirty": m.dirty,
                        "conflict": m.conflict ?? NSNull(), "audioSha": m.audioSha ?? "", "audioLocal": m.audioLocal ?? "",
                        "hasAudio": meeting?.hasAudio ?? false, "trashed": meeting?.deletedAt != nil, "folder": (try? model.db.folderName(meeting?.folderId)) ?? ""]
            }
        }
        return state
    }
    #endif
}
