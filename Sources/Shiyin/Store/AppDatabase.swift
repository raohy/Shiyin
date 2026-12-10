import Foundation
import GRDB

/// 列表用：会议加上推算状态所需的资料
struct MeetingRow: Identifiable, Hashable {
    var meeting: Meeting
    var latestJob: Job?
    var reviewCount: Int
    var id: Int64 { meeting.id ?? 0 }
}

struct ReplaceResult {
    var segmentsChanged: Int
    var notesChanged: Bool
}

/// 全文搜索的一笔结果（R9.1）
struct SearchHit: Identifiable, Hashable {
    enum Kind: String { case title, segment, notes, userNotes = "user_notes", screen }
    var meetingId: Int64
    var kind: Kind
    var ref: Int64            // segment 的 id；screen 是文件 id；其他种类是 0
    var snippet: String
    var id: String { "\(meetingId)-\(kind.rawValue)-\(ref)" }
}

final class AppDatabase: @unchecked Sendable {
    /// 数据库本身。读写一律经过 pool（下面），不直接用它
    private let storage: DatabasePool
    /// 读写的入口：平常就是 GRDB 的 read、write（各自一个交易）；在 transaction { } 里面改用那一个交易
    var pool: Access { Access(database: self) }

    struct Access {
        fileprivate let database: AppDatabase

        func read<T>(_ value: (Database) throws -> T) throws -> T {
            if let db = database.current { return try value(db) }
            return try database.storage.read(value)
        }

        func write<T>(_ updates: (Database) throws -> T) throws -> T {
            if let db = database.current { return try updates(db) }
            return try database.storage.write(updates)
        }
    }

    /// 这条线程正在 transaction { } 里的话，是那个交易的连接（每个数据库各记各的）
    private let transactionKey = "com.weiwei.shiyin.transaction." + UUID().uuidString   // l10n-skip
    private var current: Database? { Thread.current.threadDictionary[transactionKey] as? Database }

    /// 把好几个各自一个交易的方法凑成一个交易（云端记录套用别台的版本，design §117.3）：body 里面（同一条线程、同步地）调用这个数据库的
    /// 方法，读写都在同一个交易里，丢错就整个退回。body 里不要做慢的事（其他写入会等它），不能跨线程
    func transaction<T>(_ body: () throws -> T) throws -> T {
        if current != nil { return try body() }
        let key = transactionKey
        return try storage.write { db in
            let thread = Thread.current
            thread.threadDictionary[key] = db
            defer { thread.threadDictionary.removeObject(forKey: key) }
            return try body()
        }
    }

    /// 参考文件源文件的文件夹（design §39.1）；nil 时删除会议、文件不碰文件（标准答案的暂存数据库）
    let documentsRoot: URL?

    /// 打开数据库；有待执行的 migration 时，先把旧档备份到 backups/（N3）
    init(path: String, documentsRoot: URL? = nil) throws {
        self.documentsRoot = documentsRoot
        var config = Configuration()
        config.foreignKeysEnabled = true
        // AI 工具（MCP）可能同时在另一个程序写入：等一下再写，不要马上失败（design §133.3）
        config.busyMode = .timeout(5)
        storage = try DatabasePool(path: path, configuration: config)
        let migrator = Self.migrator
        let applied = try pool.read { try migrator.appliedIdentifiers($0) }
        let pending = migrator.migrations.filter { !applied.contains($0) }
        if !applied.isEmpty && !pending.isEmpty {
            _ = try storage.writeWithoutTransaction { try $0.checkpoint(.truncate) }
            try FileManager.default.createDirectory(at: Paths.backupsDir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let backup = Paths.backupsDir.appendingPathComponent("shiyin-\(stamp)-before-\(pending[0]).sqlite")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: backup)
            log.info("database backed up before migration \(pending[0])")
            Self.pruneBackups(in: Paths.backupsDir)
        }
        try migrator.migrate(storage)
    }

    /// 升级前的备份只留最近几份（design §118.4）：每一份都是整个数据库，每次有新 migration 的更新就多一份，一直留着会越占越多。
    /// 文件名开头是时间（`shiyin-<ISO 时间>-before-…`），照文件名排就是照时间排；不是这个样子的文件不动
    static let backupsKept = 3

    static func pruneBackups(in folder: URL) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("shiyin-") && $0.contains("-before-") && $0.hasSuffix(".sqlite") }.sorted()
        for name in names.dropLast(backupsKept) {
            do { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            catch { log.error("remove old backup failed: \(error.logSummary, privacy: .public)") }
        }
    }

    enum ReadOnlyError: Error {
        /// 还有没跑的 migration：更新后还没开过拾音
        case needsUpgrade
        /// 数据库比这版程序新
        case newerDatabase
    }

    /// 只读（本地 MCP，design §44.1）：不跑 migration、不备份；数据库的版本跟这版程序不同就丢出错误。
    /// 旁边没有 -wal、-shm（拾音上次正常关闭）时唯读连接打不开（SQLite 14），改用一般连接：一样只读，SQLite 自己建那两个档
    init(readOnlyPath path: String) throws {
        documentsRoot = nil
        var config = Configuration()
        config.readonly = true
        do {
            storage = try DatabasePool(path: path, configuration: config)
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CANTOPEN {
            config.readonly = false
            storage = try DatabasePool(path: path, configuration: config)
        }
        try Self.checkVersion(storage)
    }

    /// 可以写、但不跑 migration、不备份（本地 MCP 的修改工具，design §133.3）：检查同 readOnlyPath；
    /// app 可能同时开着，写入时等一下再写
    init(writablePath path: String) throws {
        documentsRoot = nil
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        storage = try DatabasePool(path: path, configuration: config)
        try Self.checkVersion(storage)
    }

    /// 数据库的版本跟这版程序相同：比较新就是 newerDatabase，还有没跑的 migration 就是 needsUpgrade
    private static func checkVersion(_ pool: DatabasePool) throws {
        let migrator = Self.migrator
        let (superseded, completed) = try pool.read { db in
            (try migrator.hasBeenSuperseded(db), try migrator.hasCompletedMigrations(db))
        }
        if superseded { throw ReadOnlyError.newerDatabase }
        if !completed { throw ReadOnlyError.needsUpgrade }
    }

    // MARK: 保存空间

    func setAudioFile(_ meetingId: Int64, _ filename: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET audio_file = ? WHERE id = ?", arguments: [filename, meetingId])
        }
    }
}
