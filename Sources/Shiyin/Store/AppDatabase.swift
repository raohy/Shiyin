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
    let pool: DatabasePool
    /// 参考文档源文件的文件夹（design §39.1）；nil 时删除会议、文档不碰文件（标准答案的暂存数据库）
    let documentsRoot: URL?

    /// 打开数据库；有待执行的 migration 时，先把旧档备份到 backups/（N3）
    init(path: String, documentsRoot: URL? = nil) throws {
        self.documentsRoot = documentsRoot
        var config = Configuration()
        config.foreignKeysEnabled = true
        pool = try DatabasePool(path: path, configuration: config)
        let migrator = Self.migrator
        let applied = try pool.read { try migrator.appliedIdentifiers($0) }
        let pending = migrator.migrations.filter { !applied.contains($0) }
        if !applied.isEmpty && !pending.isEmpty {
            _ = try pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
            try FileManager.default.createDirectory(at: Paths.backupsDir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let backup = Paths.backupsDir.appendingPathComponent("shiyin-\(stamp)-before-\(pending[0]).sqlite")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: backup)
            log.info("database backed up before migration \(pending[0])")
        }
        try migrator.migrate(pool)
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
            pool = try DatabasePool(path: path, configuration: config)
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CANTOPEN {
            config.readonly = false
            pool = try DatabasePool(path: path, configuration: config)
        }
        let migrator = Self.migrator
        let (superseded, completed) = try pool.read { db in
            (try migrator.hasBeenSuperseded(db), try migrator.hasCompletedMigrations(db))
        }
        if superseded { throw ReadOnlyError.newerDatabase }
        if !completed { throw ReadOnlyError.needsUpgrade }
    }

    private static var migrator: DatabaseMigrator { makeMigrator() }

    /// sidebarKeys：v19 要不要换 UserDefaults 里侧栏的键（标准答案在内存里跑 migration 时不能动用户的设置）
    static func makeMigrator(sidebarKeys: Bool = true) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
            CREATE TABLE meetings (
              id               INTEGER PRIMARY KEY AUTOINCREMENT,
              title            TEXT NOT NULL DEFAULT '',
              title_locked     INTEGER NOT NULL DEFAULT 0,
              meeting_date     TEXT NOT NULL,
              participants     TEXT NOT NULL DEFAULT '',
              source_filename  TEXT NOT NULL,
              audio_file       TEXT NOT NULL,
              duration_seconds INTEGER,
              notes            TEXT,
              notes_by         TEXT,
              created_at       TEXT NOT NULL,
              updated_at       TEXT NOT NULL
            );
            CREATE TABLE segments (
              id             INTEGER PRIMARY KEY AUTOINCREMENT,
              meeting_id     INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
              seq            INTEGER NOT NULL,
              start          REAL NOT NULL,
              end            REAL NOT NULL,
              text           TEXT NOT NULL,
              low_confidence INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX segments_meeting ON segments(meeting_id, seq);
            CREATE TABLE notes_versions (
              id         INTEGER PRIMARY KEY AUTOINCREMENT,
              meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
              notes      TEXT NOT NULL,
              reason     TEXT NOT NULL,
              created_at TEXT NOT NULL
            );
            CREATE TABLE jobs (
              id          INTEGER PRIMARY KEY AUTOINCREMENT,
              meeting_id  INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
              kind        TEXT NOT NULL,
              status      TEXT NOT NULL,
              payload     TEXT,
              error       TEXT,
              created_at  TEXT NOT NULL,
              started_at  TEXT,
              finished_at TEXT
            );
            CREATE INDEX jobs_status ON jobs(status, id);
            CREATE INDEX jobs_meeting ON jobs(meeting_id, id);
            CREATE TABLE glossary (
              id         INTEGER PRIMARY KEY AUTOINCREMENT,
              term       TEXT NOT NULL UNIQUE,
              created_at TEXT NOT NULL
            );
            """)
        }
        // 第三版（design §4）
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
            ALTER TABLE meetings ADD COLUMN template_id TEXT NOT NULL DEFAULT 'general';
            ALTER TABLE meetings ADD COLUMN user_notes  TEXT NOT NULL DEFAULT '';
            ALTER TABLE meetings ADD COLUMN source      TEXT NOT NULL DEFAULT 'import';
            ALTER TABLE meetings ADD COLUMN channels    TEXT NOT NULL DEFAULT 'mic';
            ALTER TABLE meetings ADD COLUMN deleted_at  TEXT;
            ALTER TABLE meetings ADD COLUMN folder      TEXT NOT NULL DEFAULT '';
            ALTER TABLE segments ADD COLUMN speaker INTEGER;
            ALTER TABLE segments ADD COLUMN kind TEXT NOT NULL DEFAULT 'final';
            CREATE TABLE speakers (
              meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
              idx        INTEGER NOT NULL,
              name       TEXT NOT NULL,
              PRIMARY KEY (meeting_id, idx)
            );
            CREATE TABLE bookmarks (
              id         INTEGER PRIMARY KEY AUTOINCREMENT,
              meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
              time       REAL NOT NULL,
              label      TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE templates (
              id         TEXT PRIMARY KEY,
              name       TEXT NOT NULL,
              builtin    INTEGER NOT NULL,
              definition TEXT NOT NULL,
              updated_at TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE search USING fts5(meeting_id UNINDEXED, kind UNINDEXED, ref UNINDEXED, text, tokenize = 'trigram');
            """)
            // 会议记录转成 v2 格式（字符串数组 → 带时间点的条目，时间点先留空）
            for row in try Row.fetchAll(db, sql: "SELECT id, notes FROM meetings WHERE notes IS NOT NULL") {
                let id: Int64 = row["id"]
                guard let json: String = row["notes"], let notes = try? JSONDecoder().decode(MeetingNotes.self, from: Data(json.utf8))
                else { continue }
                try db.execute(sql: "UPDATE meetings SET notes = ? WHERE id = ?", arguments: [notes.jsonString(), id])
            }
            try Self.rebuildSearch(db)
        }
        // v3（design §16.3）：会议语言，旧会议都是中文
        migrator.registerMigration("v3") { db in
            try db.execute(sql: "ALTER TABLE meetings ADD COLUMN language TEXT NOT NULL DEFAULT 'zh'")
        }
        // 3.2：分声道转录记录每段来自哪个声道（design §17.3）
        migrator.registerMigration("v4") { db in
            try db.execute(sql: "ALTER TABLE segments ADD COLUMN channel INTEGER")
        }
        // 3.2：逐字稿校正建议（design §17.4），段落重新转录时一起删掉；词汇表建议被忽略的词（§17.5）
        migrator.registerMigration("v5") { db in
            try db.execute(sql: """
                CREATE TABLE corrections (
                  id         INTEGER PRIMARY KEY AUTOINCREMENT,
                  meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                  segment_id INTEGER NOT NULL REFERENCES segments(id) ON DELETE CASCADE,
                  original   TEXT NOT NULL,
                  suggestion TEXT NOT NULL,
                  reason     TEXT NOT NULL DEFAULT '',
                  status     TEXT NOT NULL DEFAULT 'pending',
                  created_at TEXT NOT NULL
                );
                CREATE INDEX corrections_meeting ON corrections(meeting_id);
                CREATE TABLE glossary_dismissed (term TEXT PRIMARY KEY COLLATE NOCASE);
                """)
        }
        // 3.4.1：工作执行时拾音意外结束的次数（design §20.5）；搜索表的 rowid 改成可以推算，重建索引（§20.11）
        migrator.registerMigration("v6") { db in
            try db.execute(sql: "ALTER TABLE jobs ADD COLUMN crashes INTEGER NOT NULL DEFAULT 0")
            try Self.rebuildSearch(db)
        }
        // 3.5（design §21.1）：草稿记录、声纹、猜说话者、提问、编辑草稿、反馈问题用的错误种类
        migrator.registerMigration("v7") { db in
            try db.execute(sql: """
                ALTER TABLE meetings ADD COLUMN notes_draft INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE meetings ADD COLUMN transcribed_with TEXT NOT NULL DEFAULT '';
                ALTER TABLE jobs ADD COLUMN error_kind TEXT;
                CREATE TABLE people (
                  id         INTEGER PRIMARY KEY AUTOINCREMENT,
                  name       TEXT NOT NULL UNIQUE COLLATE NOCASE,
                  created_at TEXT NOT NULL
                );
                ALTER TABLE speakers ADD COLUMN name_source TEXT NOT NULL DEFAULT 'default';
                ALTER TABLE speakers ADD COLUMN person_id INTEGER REFERENCES people(id) ON DELETE SET NULL;
                ALTER TABLE speakers ADD COLUMN embedding BLOB;
                ALTER TABLE speakers ADD COLUMN speech_seconds REAL NOT NULL DEFAULT 0;
                ALTER TABLE speakers ADD COLUMN audio_source TEXT NOT NULL DEFAULT 'mix';
                ALTER TABLE speakers ADD COLUMN suggested_name TEXT;
                ALTER TABLE speakers ADD COLUMN suggestion_reason TEXT;
                ALTER TABLE speakers ADD COLUMN suggestion_time TEXT;
                UPDATE speakers SET name_source = 'manual'
                  WHERE name NOT GLOB '說話者 [0-9]*' AND name NOT GLOB 'Speaker [0-9]*' AND name NOT GLOB '話者 [0-9]*';
                CREATE TABLE voiceprints (
                  id           INTEGER PRIMARY KEY AUTOINCREMENT,
                  person_id    INTEGER NOT NULL REFERENCES people(id) ON DELETE CASCADE,
                  embedding    BLOB NOT NULL,
                  audio_source TEXT NOT NULL,
                  meeting_id   INTEGER REFERENCES meetings(id) ON DELETE SET NULL,
                  speaker_idx  INTEGER,
                  created_at   TEXT NOT NULL
                );
                CREATE INDEX voiceprints_person ON voiceprints(person_id);
                CREATE TABLE questions (
                  id         INTEGER PRIMARY KEY AUTOINCREMENT,
                  meeting_id INTEGER REFERENCES meetings(id) ON DELETE CASCADE,
                  scope      TEXT NOT NULL DEFAULT '',
                  question   TEXT NOT NULL,
                  answer     TEXT NOT NULL,
                  provider   TEXT NOT NULL,
                  created_at TEXT NOT NULL
                );
                CREATE INDEX questions_meeting ON questions(meeting_id, id);
                CREATE TABLE drafts (
                  meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                  key        TEXT NOT NULL,
                  text       TEXT NOT NULL,
                  updated_at TEXT NOT NULL,
                  PRIMARY KEY (meeting_id, key)
                );
                """)
        }
        // 说话者识别至少分出几个人（design §23.2、R22.3）
        migrator.registerMigration("v8") { db in
            try db.execute(sql: "ALTER TABLE meetings ADD COLUMN min_speakers INTEGER")
        }
        // 说话者的修正、分不准的提示（design §24.1）
        migrator.registerMigration("v9") { db in
            try db.execute(sql: """
                ALTER TABLE segments ADD COLUMN speaker_manual INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE meetings ADD COLUMN speaker_check REAL;
                ALTER TABLE meetings ADD COLUMN speaker_hint_dismissed INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE speaker_undo (
                  meeting_id INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
                  snapshot   TEXT NOT NULL,
                  label      TEXT NOT NULL,
                  created_at TEXT NOT NULL
                );
                """)
        }
        // 会议的参考文档（design §39.1、R61）
        migrator.registerMigration("v10") { db in
            try db.execute(sql: """
                CREATE TABLE documents (
                  id         INTEGER PRIMARY KEY AUTOINCREMENT,
                  meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                  name       TEXT NOT NULL,
                  file       TEXT NOT NULL,
                  kind       TEXT NOT NULL,
                  pages      TEXT NOT NULL,
                  ocr        INTEGER NOT NULL DEFAULT 0,
                  created_at TEXT NOT NULL
                );
                CREATE INDEX documents_meeting ON documents(meeting_id, id);
                """)
        }
        // 会前准备与会中提问助手（Mac 第一版，design §46）。
        migrator.registerMigration("v11") { db in
            try db.execute(sql: """
                CREATE TABLE meeting_assistance (
                  meeting_id INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
                  state TEXT NOT NULL
                );
                """)
        }
        // 精简逐字稿（R96、design §70）：一句一列；句子删掉（重新转录、删除一句）时跟着删，
        // 句子的文字改了（编辑、校正、用词修正、拆句）时删掉那一句的精简版，画面上回到原文
        migrator.registerMigration("v12") { db in
            try db.execute(sql: """
                CREATE TABLE clean_lines (
                  segment_id INTEGER PRIMARY KEY REFERENCES segments(id) ON DELETE CASCADE,
                  text       TEXT NOT NULL
                );
                CREATE TRIGGER clean_lines_text AFTER UPDATE OF text ON segments
                BEGIN
                  DELETE FROM clean_lines WHERE segment_id = NEW.id;
                END;
                """)
        }
        // 文件夹自动归类、定期会议（design §72、§73；定期会议 v15 拿掉）
        migrator.registerMigration("v13") { db in
            try db.execute(sql: """
                CREATE TABLE series (
                  id             INTEGER PRIMARY KEY AUTOINCREMENT,
                  name           TEXT NOT NULL,
                  weekday        INTEGER NOT NULL,
                  minute         INTEGER,
                  interval_weeks INTEGER NOT NULL DEFAULT 1,
                  people         TEXT NOT NULL DEFAULT '[]',
                  created_at     TEXT NOT NULL
                );
                CREATE TABLE series_rejected (
                  key        TEXT PRIMARY KEY,
                  created_at TEXT NOT NULL
                );
                CREATE TABLE folder_rules (
                  folder      TEXT PRIMARY KEY,
                  keywords    TEXT NOT NULL DEFAULT '[]',
                  people      TEXT NOT NULL DEFAULT '[]',
                  template_id TEXT,
                  series_id   INTEGER REFERENCES series(id) ON DELETE SET NULL,
                  created_at  TEXT NOT NULL
                );
                ALTER TABLE meetings ADD COLUMN folder_decided INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE meetings ADD COLUMN series_id INTEGER REFERENCES series(id) ON DELETE SET NULL;
                CREATE INDEX meetings_series ON meetings(series_id);
                """)
        }
        // 文件夹自己存在，可以是空的（R104、design §78）：现有会议的文件夹、有自动加入条件的文件夹都放进去
        migrator.registerMigration("v14") { db in
            try db.execute(sql: """
                CREATE TABLE folders (
                  name       TEXT PRIMARY KEY,
                  created_at TEXT NOT NULL
                );
                INSERT OR IGNORE INTO folders (name, created_at) SELECT DISTINCT folder, ? FROM meetings WHERE folder <> '';
                INSERT OR IGNORE INTO folders (name, created_at) SELECT folder, created_at FROM folder_rules;
                """, arguments: [Clock.now()])
        }
        // 拿掉定期会议（R99、design §73、D177）：每个定期会议换成同名的文件夹，里面不在文件夹的会议移进去；
        // 文件夹条件的定期会议拿掉（条件都空了就删掉）。表、字段留着不用（拿掉有外键的字段要重建整张 meetings）
        migrator.registerMigration("v15") { db in
            var names: [Int64: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, name FROM series ORDER BY id") {
                let id: Int64 = row["id"]
                let name = (row["name"] as String? ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                names[id] = name
                try db.execute(sql: "INSERT OR IGNORE INTO folders (name, created_at) VALUES (?, ?)", arguments: [name, Clock.now()])
                try db.execute(sql: "UPDATE meetings SET folder = ?, folder_decided = 1 WHERE series_id = ? AND folder = ''",
                               arguments: [name, id])
            }
            try db.execute(sql: """
                UPDATE folder_rules SET series_id = NULL;
                DELETE FROM folder_rules WHERE keywords = '[]' AND people = '[]' AND template_id IS NULL;
                UPDATE meetings SET series_id = NULL WHERE series_id IS NOT NULL;
                DELETE FROM series;
                DELETE FROM series_rejected;
                """)
            if !names.isEmpty { Self.replaceSeriesKeys(names) }
        }
        // 编辑会议的快照（R107.8、design §81.3）：第一次编辑前的样子，最后一次编辑后留 30 天
        migrator.registerMigration("v16") { db in
            try db.execute(sql: """
                CREATE TABLE meeting_edits (
                  meeting_id  INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
                  snapshot    TEXT NOT NULL,
                  audio_file  TEXT NOT NULL,
                  split_into  TEXT NOT NULL DEFAULT '[]',
                  merged_from TEXT NOT NULL DEFAULT '[]',
                  created_at  TEXT NOT NULL,
                  edited_at   TEXT NOT NULL
                );
                """)
        }
        // 会议中的画面（R109、design §83.1）：有录音时间的文件
        migrator.registerMigration("v17") { db in
            try db.execute(sql: "ALTER TABLE documents ADD COLUMN at REAL")
        }
        // 版本记录记下用的模板（R115、design §89）
        migrator.registerMigration("v18") { db in
            try db.execute(sql: "ALTER TABLE meetings ADD COLUMN notes_template TEXT")
            try db.execute(sql: "ALTER TABLE notes_versions ADD COLUMN template_id TEXT")
        }
        // 文件夹用 id 识别（R118、design §92.1、D200）：会议、条件记 folder_id，名字只在 folders；两平台同一段 SQL
        migrator.registerMigration("v19") { db in
            try db.execute(sql: Self.folderIdsSQL)
            let ids = try Row.fetchAll(db, sql: "SELECT id, name FROM folders")
                .reduce(into: [String: Int64]()) { $0[$1["name"]] = $1["id"] }
            if sidebarKeys && !ids.isEmpty { Self.replaceFolderKeys(ids) }
        }
        // 先转录这场（design §96.1、R122）：排队的顺序，大的先、一样的照 id
        migrator.registerMigration("v20") { db in
            try db.execute(sql: Self.jobPrioritySQL)
        }
        // 词汇表的群组（design §100.1、R126）：像标签，一个词可以在好几组
        migrator.registerMigration("v21") { db in
            try db.execute(sql: Self.glossaryGroupsSQL)
        }
        // 通过企业服务器分享会议（design §99.3、R125）：导入的分享是谁分享的、这场分享过的 id
        migrator.registerMigration("v22") { db in
            try db.execute(sql: Self.meetingSharesSQL)
        }
        // 导入的是哪一个分享（design §99.3、R125.5）：再导入时找之前那份
        migrator.registerMigration("v23") { db in
            try db.execute(sql: Self.sharedIdSQL)
        }
        // 不要用这场这位说话者的声音认人（design §104.1、R130）
        migrator.registerMigration("v24") { db in
            try db.execute(sql: Self.learnVoiceSQL)
        }
        // 麦克风暂停的时段（design §90.2、R116.7）：逐字稿标示用
        migrator.registerMigration("v25") { db in
            try db.execute(sql: Self.micPausesSQL)
        }
        return migrator
    }

    /// migration v25 的 SQL（design §90.2；Windows 的 MigrationSql.V24 逐字相同）
    nonisolated static let micPausesSQL = """
        CREATE TABLE mic_pauses (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            start      REAL NOT NULL,
            end        REAL NOT NULL
        );
        CREATE INDEX mic_pauses_meeting ON mic_pauses(meeting_id);
        """

    /// 这场麦克风暂停的时段（R116.7）：整场换掉
    func setMicPauses(_ meetingId: Int64, _ pauses: [Recorder.MicPause]) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM mic_pauses WHERE meeting_id = ?", arguments: [meetingId])
            for pause in pauses {
                try db.execute(sql: "INSERT INTO mic_pauses (meeting_id, start, end) VALUES (?, ?, ?)",
                               arguments: [meetingId, pause.start, pause.end ?? pause.start])
            }
        }
    }

    func micPauses(_ meetingId: Int64) throws -> [Recorder.MicPause] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT start, end FROM mic_pauses WHERE meeting_id = ? ORDER BY start", arguments: [meetingId])
                .map { Recorder.MicPause(start: $0["start"], end: $0["end"]) }
        }
    }

    nonisolated static let learnVoiceSQL = """
        ALTER TABLE speakers ADD COLUMN learn_voice INTEGER NOT NULL DEFAULT 1;
        """

    /// migration v22 的 SQL（design §99.3；Windows 的 MigrationSql.V21 逐字相同）
    nonisolated static let meetingSharesSQL = """
        ALTER TABLE meetings ADD COLUMN shared_from TEXT;
        CREATE TABLE meeting_shares (
          meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
          server     TEXT NOT NULL,
          share_id   TEXT NOT NULL,
          created_at TEXT NOT NULL,
          PRIMARY KEY (server, share_id)
        );
        CREATE INDEX meeting_shares_meeting ON meeting_shares(meeting_id);
        """

    /// migration v23 的 SQL（design §99.3；Windows 的 MigrationSql.V22 逐字相同）
    nonisolated static let sharedIdSQL = "ALTER TABLE meetings ADD COLUMN shared_id TEXT;"

    /// migration v21 的 SQL（design §100.1；Windows 的 MigrationSql.V20 逐字相同）
    nonisolated static let glossaryGroupsSQL = """
        CREATE TABLE glossary_groups (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          name       TEXT NOT NULL UNIQUE COLLATE NOCASE,
          created_at TEXT NOT NULL
        );
        CREATE TABLE glossary_group_terms (
          group_id INTEGER NOT NULL REFERENCES glossary_groups(id) ON DELETE CASCADE,
          term_id  INTEGER NOT NULL REFERENCES glossary(id) ON DELETE CASCADE,
          PRIMARY KEY (group_id, term_id)
        );
        CREATE INDEX glossary_group_terms_term ON glossary_group_terms(term_id);
        """

    /// migration v20 的 SQL（design §96.1；Windows 的 MigrationSql.V19 逐字相同）
    nonisolated static let jobPrioritySQL = "ALTER TABLE jobs ADD COLUMN priority INTEGER NOT NULL DEFAULT 0"

    /// migration v19 的 SQL（design §92.1；Windows 的 MigrationSql.V18 逐字相同）
    nonisolated static let folderIdsSQL = """
        ALTER TABLE folders RENAME TO folders_old;
        ALTER TABLE folder_rules RENAME TO folder_rules_old;
        CREATE TABLE folders (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          name       TEXT NOT NULL UNIQUE,
          created_at TEXT NOT NULL
        );
        -- id 的顺序要两平台一样：先文件夹表，再会议用到的、条件的（照建立时间、名字）；用 NOT IN 跳过已经有的（INSERT OR IGNORE 会把 id 用掉，留下空号）
        INSERT INTO folders (name, created_at) SELECT name, created_at FROM folders_old ORDER BY created_at, name;
        INSERT INTO folders (name, created_at)
          SELECT folder, MIN(created_at) FROM meetings WHERE folder <> '' AND folder NOT IN (SELECT name FROM folders)
          GROUP BY folder ORDER BY MIN(created_at), folder;
        INSERT INTO folders (name, created_at)
          SELECT folder, created_at FROM folder_rules_old WHERE folder NOT IN (SELECT name FROM folders) ORDER BY created_at, folder;
        CREATE TABLE folder_rules (
          folder_id   INTEGER PRIMARY KEY REFERENCES folders(id) ON DELETE CASCADE,
          keywords    TEXT NOT NULL DEFAULT '[]',
          people      TEXT NOT NULL DEFAULT '[]',
          template_id TEXT,
          series_id   INTEGER REFERENCES series(id) ON DELETE SET NULL,
          created_at  TEXT NOT NULL
        );
        INSERT INTO folder_rules (folder_id, keywords, people, template_id, series_id, created_at)
          SELECT f.id, r.keywords, r.people, r.template_id, r.series_id, r.created_at FROM folder_rules_old r JOIN folders f ON f.name = r.folder;
        ALTER TABLE meetings ADD COLUMN folder_id INTEGER REFERENCES folders(id) ON DELETE SET NULL;
        UPDATE meetings SET folder_id = (SELECT id FROM folders WHERE name = meetings.folder) WHERE folder <> '';
        ALTER TABLE meetings DROP COLUMN folder;
        DROP TABLE folders_old;
        DROP TABLE folder_rules_old;
        CREATE INDEX meetings_folder ON meetings(folder_id);
        """

    /// 侧栏展开、排序的键（UserDefaults）：folder:<名称> 换成 folderid:<id>（migration v19、design §92.1）；
    /// 找不到的名字留着不动（可能是别的 SHIYIN_HOME 的文件夹），换完重复的留前面的
    nonisolated static func replaceFolderKeys(_ ids: [String: Int64]) {
        let defaults = UserDefaults.standard
        for key in [AppSettings.sidebarExpandedKey, AppSettings.sidebarOrderKey] {
            guard let list = defaults.stringArray(forKey: key), list.contains(where: { $0.hasPrefix("folder:") }) else { continue }
            var seen = Set<String>()
            let replaced = list.map { item -> String in
                guard item.hasPrefix("folder:"), let id = ids[String(item.dropFirst("folder:".count))] else { return item }
                return "folderid:\(id)"
            }.filter { seen.insert($0).inserted }
            defaults.set(replaced, forKey: key)
        }
        // 依文件夹分组时每一组的收合（group:folder-<名称> → group:folder-<id>；不在文件夹的那组 group:folder- → group:folder-none）
        if let list = defaults.stringArray(forKey: AppSettings.sidebarCollapsedKey), list.contains(where: { $0.hasPrefix("group:folder-") }) {
            let replaced = list.map { item -> String in
                guard item.hasPrefix("group:folder-") else { return item }
                let name = String(item.dropFirst("group:folder-".count))
                if name.isEmpty { return "group:folder-none" }
                return ids[name].map { "group:folder-\($0)" } ?? item
            }
            defaults.set(Array(Set(replaced)).sorted(), forKey: AppSettings.sidebarCollapsedKey)
        }
    }

    /// 侧栏展开、排序的键（UserDefaults）：series:<id> 换成 folder:<名称>（migration v15）；换完跟原本的文件夹重复时留前面的
    nonisolated static func replaceSeriesKeys(_ names: [Int64: String]) {
        let defaults = UserDefaults.standard
        for key in [AppSettings.sidebarExpandedKey, AppSettings.sidebarOrderKey] {
            guard let list = defaults.stringArray(forKey: key), list.contains(where: { $0.hasPrefix("series:") }) else { continue }
            var seen = Set<String>()
            let replaced = list.compactMap { item -> String? in
                guard item.hasPrefix("series:") else { return item }
                return Int64(item.dropFirst("series:".count)).flatMap { names[$0] }.map { "folder:" + $0 }
            }.filter { seen.insert($0).inserted }
            defaults.set(replaced, forKey: key)
        }
    }

    // MARK: 会议

    func meetingRows(trash: Bool = false) throws -> [MeetingRow] {
        try pool.read { db in
            let meetings = try Meeting
                .filter(trash ? Column("deleted_at") != nil : Column("deleted_at") == nil)
                .order(sql: "meeting_date DESC, id DESC").fetchAll(db)
            // 背景的辅助工作（压缩、逐字稿校正、猜说话者、重新识别说话者）不算会议的状态（design §21.2、§23.3）
            let auxiliary = JobKind.allCases.filter(\.isAuxiliary).map { "'\($0.rawValue)'" }.joined(separator: ", ")
            let latest = try Job.fetchAll(db, sql: "SELECT * FROM jobs WHERE id IN (SELECT MAX(id) FROM jobs WHERE kind NOT IN (\(auxiliary)) GROUP BY meeting_id)")
            let byMeeting = Dictionary(uniqueKeysWithValues: latest.map { ($0.meetingId, $0) })
            // 待确认的题数也算说话者的建议（R33.3）
            let speakerQuestions = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
                SELECT meeting_id, COUNT(*) AS n FROM speakers WHERE name_source = 'default' AND suggested_name IS NOT NULL GROUP BY meeting_id
                """).map { (Int64($0["meeting_id"] as Int64), Int($0["n"] as Int64)) })
            return meetings.map { m in
                MeetingRow(meeting: m, latestJob: byMeeting[m.id ?? 0],
                           reviewCount: (m.decodedNotes?.reviewItems.count ?? 0) + (speakerQuestions[m.id ?? 0] ?? 0))
            }
        }
    }

    func meeting(_ id: Int64) throws -> Meeting? {
        try pool.read { db in try Meeting.fetchOne(db, key: id) }
    }

    func segments(_ meetingId: Int64, kind: String = "final") throws -> [Segment] {
        try pool.read { db in
            try Segment.filter(Column("meeting_id") == meetingId && Column("kind") == kind).order(Column("seq")).fetchAll(db)
        }
    }

    /// 只读这几段（改一段文字、接受校正之后，design §21.12）
    func segments(ids: [Int64]) throws -> [Segment] {
        try pool.read { db in try Segment.filter(ids.contains(Column("id"))).fetchAll(db) }
    }

    func versionCount(_ meetingId: Int64) throws -> Int {
        try pool.read { db in try NotesVersion.filter(Column("meeting_id") == meetingId).fetchCount(db) }
    }

    func latestJob(_ meetingId: Int64) throws -> Job? {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && !JobKind.allCases.filter(\.isAuxiliary).map(\.rawValue).contains(Column("kind")))
                .order(Column("id").desc).fetchOne(db)
        }
    }

    /// 最后一次完成的转录只做到第几秒（没人说话太久而自动停止，design §35.3）；转录了全部是 nil
    func transcribedUntil(_ meetingId: Int64) throws -> Double? {
        try pool.read { db in
            let payload = try String.fetchOne(db, sql: """
                SELECT payload FROM jobs WHERE meeting_id = ? AND kind = 'transcribe' AND status = 'done' ORDER BY id DESC LIMIT 1
                """, arguments: [meetingId])
            return payload.flatMap { try? JSONDecoder().decode(TranscribePayload.self, from: Data($0.utf8)) }?.until
        }
    }

    /// 创建会议并给定录音文件名（需要先拿到 id 才能命名，所以在同一个交易里做两步）
    func insertMeeting(_ meeting: Meeting, audioExtension: String?) throws -> Meeting {
        try pool.write { db in
            var m = meeting
            try m.insert(db)
            if let audioExtension { m.audioFile = "\(m.id!).\(audioExtension)" }
            try m.update(db)
            try Self.index(db, meetingId: m.id!, kind: .title, ref: 0, text: m.displayTitle)
            return m
        }
    }

    func updateMeeting(_ meeting: Meeting) throws {
        try pool.write { db in
            var m = meeting
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: m.id!, kind: .title, ref: 0, text: m.displayTitle)
            try Self.index(db, meetingId: m.id!, kind: .userNotes, ref: 0, text: m.userNotes)
        }
    }

    /// 移进文件夹（R9.2）；folderId 是 nil 时移出文件夹
    func setFolder(_ ids: [Int64], folderId: Int64?) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            for id in ids {
                // 自己移进、移出文件夹后不再自动放、不再建议（design §72）
                try db.execute(sql: "UPDATE meetings SET folder_id = ?, folder_decided = 1, updated_at = ? WHERE id = ?", arguments: [folderId, Clock.now(), id])
            }
        }
    }

    /// 建一个文件夹（R104）：已经有这个名字就回传那一个的 id
    @discardableResult
    func createFolder(_ name: String) throws -> Int64 {
        try pool.write { db in try Self.folderId(db, creating: name) }
    }

    nonisolated static func folderId(_ db: Database, creating name: String) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM folders WHERE name = ?", arguments: [name]) { return id }
        try db.execute(sql: "INSERT INTO folders (name, created_at) VALUES (?, ?)", arguments: [name, Clock.now()])
        return db.lastInsertedRowID
    }

    /// 文件夹的名字（MCP、背景工作用；画面用 AppModel.folderName）；nil、找不到时 nil
    func folderName(_ id: Int64?) throws -> String? {
        guard let id else { return nil }
        return try pool.read { db in try String.fetchOne(db, sql: "SELECT name FROM folders WHERE id = ?", arguments: [id]) }
    }

    /// 所有文件夹（会议都移走了也还在，R104）
    func folders() throws -> [Folder] {
        try pool.read { db in try Folder.order(Column("id")).fetchAll(db) }
    }

    /// 重命名（design §92.2）：跟别的文件夹同名时合并进那一个（会议移过去；那一个没有条件就带过去，有就用它的），
    /// 回传最后留下的文件夹 id
    @discardableResult
    func renameFolder(_ id: Int64, to name: String) throws -> Int64 {
        guard !name.isEmpty else { return id }
        return try pool.write { db in
            guard let target = try Int64.fetchOne(db, sql: "SELECT id FROM folders WHERE name = ? AND id <> ?", arguments: [name, id]) else {
                try db.execute(sql: "UPDATE folders SET name = ? WHERE id = ?", arguments: [name, id])
                return id
            }
            try db.execute(sql: "UPDATE meetings SET folder_id = ?, updated_at = ? WHERE folder_id = ?", arguments: [target, Clock.now(), id])
            let targetHasRule = try Bool.fetchOne(db, sql: "SELECT 1 FROM folder_rules WHERE folder_id = ?", arguments: [target]) ?? false
            if !targetHasRule {
                try db.execute(sql: "UPDATE folder_rules SET folder_id = ? WHERE folder_id = ?", arguments: [target, id])
            }
            // 条件还挂在这个文件夹上的话跟着删（ON DELETE CASCADE）
            try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [id])
            return target
        }
    }

    /// 删除文件夹：会议留着、移回「不在文件夹」（垃圾桶里的也是），条件一起删
    func deleteFolder(_ id: Int64) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET folder_id = NULL, updated_at = ? WHERE folder_id = ?", arguments: [Clock.now(), id])
            try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [id])
        }
    }

    /// 录音中途当掉、连录音档都没有的会议（design §20.6）
    func emptyRecordingMeetings() throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM meetings WHERE source = 'recording' AND audio_file = '' AND deleted_at IS NULL")
        }
    }

    /// 永久删除（垃圾桶清除或用户确认）；参考文档的源文件一起删（design §39.1）
    func deleteMeeting(_ id: Int64) throws {
        let files = try pool.write { db -> [String] in
            let documents = try MeetingDocument.filter(Column("meeting_id") == id).fetchAll(db)
            let files = documents.map(\.file)
            // 段落、画面会跟着会议删掉（ON DELETE CASCADE），所以先删索引
            try Self.unindexSegments(db, meetingId: id)
            try Self.unindexMeeting(db, meetingId: id)
            for screen in documents where screen.isScreen {
                try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [Self.screenRowidBase + screen.id!])
            }
            _ = try Meeting.deleteOne(db, key: id)
            return files
        }
        files.forEach(removeDocumentFile)
    }

    /// 从 cut 秒分成两场（R90、design §64）：开始时间 ≥ cut 的段落、标记重点搬到新的一场，时间减 cut；说话者两边各留有段落的，
    /// 只在新的一场说话的人，声纹改指新的一场。audioExtension 是切好的录音的扩展名（两场相同，原本那场的文件名跟着换，D172）。
    /// 回传新的一场（录音文件名已经给好，文件由调用的人搬）
    func splitMeeting(_ id: Int64, at cut: Double, title: String, audioExtension: String?) throws -> Meeting? {
        try pool.write { db in try Self.splitMeeting(db, id, at: cut, title: title, audioExtension: audioExtension) }
    }

    /// 同上，在调用的人的交易里（编辑会议套用时一起分，design §81.1）
    static func splitMeeting(_ db: Database, _ id: Int64, at cut: Double, title: String, audioExtension: String?) throws -> Meeting? {
        guard var original = try Meeting.fetchOne(db, key: id) else { return nil }
        // 麦克风暂停的标示（design §90.2）：分成两场后时间对不上，拿掉
        try db.execute(sql: "DELETE FROM mic_pauses WHERE meeting_id = ?", arguments: [id])
        var meeting = original
        meeting.id = nil
        meeting.sharedId = nil   // 分出来的是自己做的，再导入时「取代」不碰它（design §99.4）
        meeting.title = title
        meeting.audioFile = ""
        meeting.notes = nil
        meeting.notesBy = nil
        meeting.notesDraft = 0
        meeting.userNotes = ""
        meeting.speakerHintDismissed = false
        meeting.durationSeconds = original.durationSeconds.map { max(0, $0 - Int(cut.rounded())) }
        let started = ISO8601DateFormatter().date(from: original.createdAt) ?? Date()
        meeting.createdAt = ISO8601DateFormatter().string(from: started.addingTimeInterval(cut))
        meeting.updatedAt = Clock.now()
        try meeting.insert(db)
        let newId = meeting.id!
        if let audioExtension {
            meeting.audioFile = "\(newId).\(audioExtension)"
            try meeting.update(db)
        }
        try index(db, meetingId: newId, kind: .title, ref: 0, text: meeting.displayTitle)

        let moved = try Segment.filter(Column("meeting_id") == id && Column("start") >= cut).order(Column("seq")).fetchAll(db).compactMap(\.id)
        for (seq, segmentId) in moved.enumerated() {
            try db.execute(sql: "UPDATE segments SET meeting_id = ?, seq = ?, start = MAX(0, start - ?), end = MAX(0, end - ?) WHERE id = ?",
                           arguments: [newId, seq, cut, cut, segmentId])
        }
        for chunk in stride(from: 0, to: moved.count, by: 500).map({ Array(moved[$0..<min($0 + 500, moved.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            try db.execute(sql: "UPDATE corrections SET meeting_id = ? WHERE segment_id IN (\(marks))", arguments: StatementArguments([newId] + chunk))
            try db.execute(sql: "UPDATE search SET meeting_id = ? WHERE rowid IN (\(marks))", arguments: StatementArguments([newId] + chunk))
        }
        try db.execute(sql: "UPDATE bookmarks SET meeting_id = ?, time = MAX(0, time - ?) WHERE meeting_id = ? AND time >= ?",
                       arguments: [newId, cut, id, cut])
        // 会议中的画面（design §83.7）：切点之后的搬到新的一场（文件在 documents/<id>/，id 不变不用搬）
        try db.execute(sql: "UPDATE documents SET meeting_id = ?, at = MAX(0, at - ?) WHERE meeting_id = ? AND at IS NOT NULL AND at >= ?",
                       arguments: [newId, cut, id, cut])
        try db.execute(sql: "UPDATE search SET meeting_id = ? WHERE rowid IN (SELECT ? + id FROM documents WHERE meeting_id = ? AND at IS NOT NULL)",
                       arguments: [newId, screenRowidBase, newId])

        func speaks(_ meetingId: Int64, _ idx: Int) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM segments WHERE meeting_id = ? AND speaker = ?)", arguments: [meetingId, idx]) ?? false
        }
        for var speaker in try SpeakerName.filter(Column("meeting_id") == id).fetchAll(db) {
            if try !speaks(id, speaker.idx), try speaks(newId, speaker.idx) {
                try db.execute(sql: "UPDATE voiceprints SET meeting_id = ? WHERE meeting_id = ? AND speaker_idx = ?", arguments: [newId, id, speaker.idx])
            }
            speaker.meetingId = newId
            try speaker.insert(db)
        }
        try removeEmptySpeakers(db, meetingId: id)
        try removeEmptySpeakers(db, meetingId: newId)

        original.durationSeconds = Int(cut.rounded())
        if let audioExtension { original.audioFile = "\(id).\(audioExtension)" }
        original.updatedAt = Clock.now()
        try original.update(db)
        // 段落换了，说话者的复原对不上（design §24.2）
        try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [id])
        return meeting
    }

    /// 这场会议有没有排队中或执行中的工作（任何种类，含压缩、校正这些辅助工作）
    func hasActiveJobs(_ meetingId: Int64) throws -> Bool {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId
                           && [JobStatus.queued.rawValue, JobStatus.running.rawValue].contains(Column("status"))).fetchCount(db) > 0
        }
    }

    /// 移到垃圾桶或还原（R9.3）
    func setTrashed(_ id: Int64, _ trashed: Bool) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET deleted_at = ? WHERE id = ?", arguments: [trashed ? Clock.now() : nil, id])
        }
    }

    func expiredTrash(olderThan days: Int) throws -> [Meeting] {
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(days) * 86_400))
        return try pool.read { db in
            try Meeting.filter(Column("deleted_at") != nil && Column("deleted_at") < cutoff).fetchAll(db)
        }
    }

    /// 只改一个字段（模板、会议语言）。不要用 updateMeeting 整列写回：画面上的 Meeting 可能是旧的（例如笔记另外存过），会把别的字段盖回去
    func setTemplate(_ id: Int64, templateId: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET template_id = ?, updated_at = ? WHERE id = ?", arguments: [templateId, Clock.now(), id])
        }
    }

    func setLanguage(_ id: Int64, _ language: MeetingLanguage) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET language = ?, updated_at = ? WHERE id = ?", arguments: [language.rawValue, Clock.now(), id])
        }
    }

    func updateInfo(_ id: Int64, title: String, date: String, participants: String) throws {
        try pool.write { db in
            guard var m = try Meeting.fetchOne(db, key: id) else { return }
            if m.title != title { m.titleLocked = true }
            m.title = title
            m.meetingDate = date
            m.participants = participants
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: id, kind: .title, ref: 0, text: m.displayTitle)
        }
    }

    // MARK: 逐字稿

    /// 「说话者 1」「Speaker 1」「話者 1」及旧版繁体默认名称。
    static func isDefaultSpeakerName(_ name: String) -> Bool {
        (try? defaultSpeakerPattern.wholeMatch(in: name)) != nil
    }

    /// 语言档里每种语言的默认说话者名称（design §41.1）：「说话者 %lld」→「说话者 \d+」，接成一个样式
    private static let defaultSpeakerPattern: Regex<AnyRegexOutput> = {
        // 兼容旧繁体标签和当前简体默认名称，避免将默认标签当成真实人名。
        let formats = LanguageProfiles.all.map(\.speaker) + ["說話者 %lld"]  // l10n-skip
        let speakers = formats.flatMap { [$0, ChineseScript.toSimplified($0)] }
        let forms = Array(Set(speakers)).sorted().map { speaker -> String in
            let parts = speaker.components(separatedBy: "%lld")
            return parts.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "\\d+")
        }
        return try! Regex("^(?:" + forms.joined(separator: "|") + ")$")
    }()

    /// 写入正式逐字稿：取代旧的正式版，并删掉实时快稿和音频复核稿（design §5.3、§52）
    /// voices：每位说话者的声纹、说话秒数、收音（design §21.4），写进 speakers
    /// transcribedWith：用哪个引擎转录的（breeze、japanese、system，design §21.17）；导入的逐字稿不写
    func saveTranscript(_ meetingId: Int64, segments: [Segment], duration: Int, speakerCount: Int,
                        voices: [Int: SpeakerVoice] = [:], transcribedWith: String? = nil) throws {
        try pool.write { db in
            try Self.unindexSegments(db, meetingId: meetingId)
            try Segment.filter(Column("meeting_id") == meetingId).deleteAll(db)
            // 逐字稿换掉了，说话者的复原资料对不上（design §24.2）
            try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [meetingId])
            for var s in segments {
                try s.insert(db)
                try Self.indexSegment(db, meetingId: meetingId, id: s.id!, text: s.text)
            }
            // 说话者：保留已改过的名字，新的编号补上默认名字（跟着会议语言）
            let language = try Meeting.fetchOne(db, key: meetingId)?.meetingLanguage ?? .zh
            let existing = try SpeakerName.filter(Column("meeting_id") == meetingId).fetchAll(db)
            // 默认名称（任何语言的「说话者 1」）不算改过，换了会议语言后要用新语言的默认名称
            let named = Dictionary(uniqueKeysWithValues: existing.filter { !Self.isDefaultSpeakerName($0.name) }.map { ($0.idx, $0) })
            try SpeakerName.filter(Column("meeting_id") == meetingId).deleteAll(db)
            for idx in stride(from: 1, through: speakerCount, by: 1) {
                var speaker = SpeakerName(meetingId: meetingId, idx: idx,
                                          name: language.defaultSpeaker(idx))
                if let old = named[idx] {
                    speaker.name = old.name
                    speaker.nameSource = old.nameSource == "default" ? "manual" : old.nameSource
                    speaker.personId = old.personId
                    speaker.learnVoice = old.learnVoice   // 「不要用这段声音」跟著名字保留（design §104.1）
                }
                if let voice = voices[idx] {
                    speaker.embedding = Voiceprint.data(voice.embedding)
                    speaker.speechSeconds = voice.seconds
                    speaker.audioSource = voice.source
                }
                try speaker.insert(db)
            }
            if var m = try Meeting.fetchOne(db, key: meetingId) {
                m.durationSeconds = duration
                if let transcribedWith { m.transcribedWith = transcribedWith }
                m.updatedAt = Clock.now()
                try m.update(db)
            }
        }
    }

    /// 录音中的实时预览段落（kind = live）
    func appendLiveSegment(_ meetingId: Int64, start: Double, end: Double, text: String) throws {
        try appendRecordingSegment(meetingId, start: start, end: end, text: text, kind: "live")
    }

    /// 复核稿单独保存，不覆盖快稿；只有这个来源能进入会中助手。
    func appendReviewedSegment(_ meetingId: Int64, start: Double, end: Double, text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try appendRecordingSegment(meetingId, start: start, end: end, text: text, kind: "reviewed")
    }

    private func appendRecordingSegment(_ meetingId: Int64, start: Double, end: Double, text: String, kind: String) throws {
        try pool.write { db in
            let seq = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(seq), -1) + 1 FROM segments WHERE meeting_id = ? AND kind = ?",
                                       arguments: [meetingId, kind]) ?? 0
            var segment = Segment(meetingId: meetingId, seq: seq, start: start, end: end, text: text, lowConfidence: false,
                                  speaker: nil, kind: kind)
            try segment.insert(db)
        }
    }

    /// 某种工作最后一次的记录（辅助工作也算；精简逐字稿失败时要说明，R96）
    func lastJob(_ meetingId: Int64, kind: JobKind) throws -> Job? {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && Column("kind") == kind.rawValue).order(Column("id").desc).fetchOne(db)
        }
    }

    /// 精简逐字稿（R96）：段落 id → 精简后的文字（空字符串是整句都是赘字）；没产生过是空的
    func cleanLines(_ meetingId: Int64) throws -> [Int64: String] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.segment_id, c.text FROM clean_lines c JOIN segments s ON s.id = c.segment_id WHERE s.meeting_id = ?
                """, arguments: [meetingId])
            return Dictionary(uniqueKeysWithValues: rows.map { (Int64.fromDatabaseValue($0[0]) ?? 0, String.fromDatabaseValue($0[1]) ?? "") })
        }
    }

    /// 存精简逐字稿：这场会议原本的精简版整份换掉；段落已经不在（整理期间被删、重新转录）的跳过
    func saveCleanLines(_ meetingId: Int64, _ lines: [Int64: String]) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM clean_lines WHERE segment_id IN (SELECT id FROM segments WHERE meeting_id = ?)", arguments: [meetingId])
            for (id, text) in lines {
                try db.execute(sql: """
                    INSERT INTO clean_lines (segment_id, text) SELECT id, ? FROM segments WHERE id = ? AND meeting_id = ?
                    """, arguments: [text, id, meetingId])
            }
        }
    }

    func updateSegmentText(_ id: Int64, text: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, id])
            try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, id])
        }
    }

    // MARK: 编辑中的草稿（design §21.15、R20.6）

    /// key：review:<题目>、review-skip:<题目>、segment:<段落 id>
    func drafts(_ meetingId: Int64) throws -> [String: String] {
        try pool.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT key, text FROM drafts WHERE meeting_id = ?", arguments: [meetingId])
                .map { ($0["key"] as String, $0["text"] as String) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// 最近改过、key 以 prefix 开头的草稿
    func latestDraft(_ meetingId: Int64, prefix: String) throws -> (key: String, text: String)? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT key, text FROM drafts WHERE meeting_id = ? AND substr(key, 1, ?) = ? ORDER BY updated_at DESC LIMIT 1",
                             arguments: [meetingId, prefix.count, prefix]).map { ($0["key"], $0["text"]) }
        }
    }

    /// 存草稿；text 是空的就删掉
    func setDraft(_ meetingId: Int64, key: String, text: String) throws {
        try pool.write { db in
            if text.isEmpty {
                try db.execute(sql: "DELETE FROM drafts WHERE meeting_id = ? AND key = ?", arguments: [meetingId, key])
            } else {
                try db.execute(sql: """
                    INSERT INTO drafts (meeting_id, key, text, updated_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT (meeting_id, key) DO UPDATE SET text = excluded.text, updated_at = excluded.updated_at
                    """, arguments: [meetingId, key, text, Clock.now()])
            }
        }
    }

    func deleteDrafts(_ meetingId: Int64, prefix: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM drafts WHERE meeting_id = ? AND substr(key, 1, ?) = ?", arguments: [meetingId, prefix.count, prefix])
        }
    }

    // MARK: 逐字稿校正（design §17.4）

    func corrections(_ meetingId: Int64) throws -> [Correction] {
        try pool.read { db in try Correction.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db) }
    }

    /// 存一次校正的结果：之前还没处理的建议换成这次的，已接受、已拒绝的保留
    func saveCorrections(_ meetingId: Int64, _ items: [Correction]) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM corrections WHERE meeting_id = ? AND status = 'pending'", arguments: [meetingId])
            for var item in items { try item.insert(db) }
        }
    }

    /// 接受：改段落文字（含搜索索引）。段落之后被改过、找不到原文时回传 false
    @discardableResult
    func acceptCorrection(_ id: Int64) throws -> Bool {
        try pool.write { db in try Self.acceptCorrection(db, id) }
    }

    /// 一次接受多则（同一个词的每一处，或全部，design §21.11）：同一个交易；回传没套用的数量（段落之后改过）
    func acceptCorrections(_ ids: [Int64]) throws -> Int {
        try pool.write { db in try ids.filter { try !Self.acceptCorrection(db, $0) }.count }
    }

    private static func acceptCorrection(_ db: Database, _ id: Int64) throws -> Bool {
        guard var correction = try Correction.fetchOne(db, key: id), correction.status == "pending",
              let segment = try Segment.fetchOne(db, key: correction.segmentId),
              let text = TranscriptCorrection.apply(correction.suggestionValue, to: segment.text) else { return false }
        try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, segment.id])
        try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, segment.id])
        correction.status = "accepted"
        try correction.update(db)
        return true
    }

    /// 还原已接受的建议：改回原文，回到待确认
    @discardableResult
    func revertCorrection(_ id: Int64) throws -> Bool {
        try pool.write { db in
            guard var correction = try Correction.fetchOne(db, key: id), correction.status == "accepted",
                  let segment = try Segment.fetchOne(db, key: correction.segmentId),
                  let text = TranscriptCorrection.revert(correction.suggestionValue, in: segment.text) else { return false }
            try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, segment.id])
            try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, segment.id])
            correction.status = "pending"
            try correction.update(db)
            return true
        }
    }

    func rejectCorrection(_ id: Int64) throws {
        try rejectCorrections([id])
    }

    func rejectCorrections(_ ids: [Int64]) throws {
        try pool.write { db in
            for id in ids {
                try db.execute(sql: "UPDATE corrections SET status = 'rejected' WHERE id = ? AND status = 'pending'", arguments: [id])
            }
        }
    }

    func speakers(_ meetingId: Int64) throws -> [SpeakerName] {
        try pool.read { db in try SpeakerName.filter(Column("meeting_id") == meetingId).order(Column("idx")).fetchAll(db) }
    }

    /// 只改名字和名字的来源，不动声纹等其他字段（design §21.1）
    func renameSpeaker(_ meetingId: Int64, idx: Int, name: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO speakers (meeting_id, idx, name, name_source) VALUES (?, ?, ?, ?)
                ON CONFLICT (meeting_id, idx) DO UPDATE SET name = excluded.name, name_source = excluded.name_source
                """, arguments: [meetingId, idx, name, Self.isDefaultSpeakerName(name) ? "default" : "manual"])
            // 改名之后不能再复原合并、改句子（复原会把名字一起换回去，跟会议记录对不上，design §24.4）
            try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [meetingId])
        }
    }

    // MARK: 重点与笔记

    // MARK: 参考文档（design §39.1、R61）

    func document(_ id: Int64) throws -> MeetingDocument? {
        try pool.read { db in try MeetingDocument.fetchOne(db, key: id) }
    }

    /// 一般的参考文件（不含会议中的画面，design §83.1）
    func documents(_ meetingId: Int64) throws -> [MeetingDocument] {
        try pool.read { db in
            try MeetingDocument.filter(Column("meeting_id") == meetingId && Column("at") == nil).order(Column("id")).fetchAll(db)
        }
    }

    // MARK: 会议中的画面（design §83.1、R109）

    /// 照时间排，同一个时间照加入的顺序
    func screens(_ meetingId: Int64) throws -> [MeetingDocument] {
        try pool.read { db in
            try MeetingDocument.filter(Column("meeting_id") == meetingId && Column("at") != nil)
                .order(Column("at"), Column("id")).fetchAll(db)
        }
    }

    /// 先插入、再用 id 填 file（documents/<id>/screen.jpg）；文字识别之后用 setScreenText 补上。
    /// 画面上的名称照时间现算（「画面 12:34」），时间改了文件名不用跟着改
    func addScreen(_ meetingId: Int64, at: Double) throws -> MeetingDocument {
        try pool.write { db in
            var screen = MeetingDocument(meetingId: meetingId, name: MeetingDocument.screenFileName, kind: DocumentKind.image.rawValue,
                                         pages: MeetingDocument.encodePages([]), ocr: true, at: max(0, at))
            try screen.insert(db)
            screen.file = "\(screen.id!)/\(MeetingDocument.screenFileName)"
            try screen.update(db)
            return screen
        }
    }

    /// 识别出的文字：写回 pages、更新搜索索引
    func setScreenText(_ id: Int64, text: String) throws {
        try pool.write { db in
            guard var screen = try MeetingDocument.fetchOne(db, key: id) else { return }
            screen.pages = MeetingDocument.encodePages(text.isEmpty ? [] : [text])
            try screen.update(db)
            try Self.indexScreen(db, screen)
        }
    }

    func setScreenTime(_ id: Int64, at: Double) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE documents SET at = ? WHERE id = ? AND at IS NOT NULL", arguments: [max(0, at), id])
        }
    }

    /// 先插入、再用 id 填 file（documents/<id>/<文件名>），同一个交易
    func addDocument(_ meetingId: Int64, name: String, kind: DocumentKind, pages: [String], ocr: Bool) throws -> MeetingDocument {
        try pool.write { db in
            var document = MeetingDocument(meetingId: meetingId, name: name, kind: kind.rawValue,
                                           pages: MeetingDocument.encodePages(pages), ocr: ocr)
            try document.insert(db)
            document.file = "\(document.id!)/\(name)"
            try document.update(db)
            return document
        }
    }

    /// 删掉一份文档，连同源文件；回传删掉的那笔
    @discardableResult
    func deleteDocument(_ id: Int64) throws -> MeetingDocument? {
        let document = try pool.write { db -> MeetingDocument? in
            guard let document = try MeetingDocument.fetchOne(db, key: id) else { return nil }
            _ = try MeetingDocument.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [Self.screenRowidBase + id])
            return document
        }
        if let document { removeDocumentFile(document.file) }
        return document
    }

    /// 源文件放在 documents/<id>/ 底下，整个文件夹删掉。标准答案的暂存数据库不碰文件（documentsRoot 是 nil）
    func removeDocumentFile(_ file: String) {
        guard let documentsRoot, let folder = file.split(separator: "/").first, Int64(folder) != nil else { return }
        try? FileManager.default.removeItem(at: documentsRoot.appendingPathComponent(String(folder), isDirectory: true))
    }

    func bookmarks(_ meetingId: Int64) throws -> [Bookmark] {
        try pool.read { db in try Bookmark.filter(Column("meeting_id") == meetingId).order(Column("time")).fetchAll(db) }
    }

    func addBookmark(_ meetingId: Int64, time: Double, label: String = "") throws {
        try pool.write { db in
            var bookmark = Bookmark(meetingId: meetingId, time: time, label: label)
            try bookmark.insert(db)
        }
    }

    func renameBookmark(_ id: Int64, label: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE bookmarks SET label = ? WHERE id = ?", arguments: [label, id]) }
    }

    func deleteBookmark(_ id: Int64) throws {
        _ = try pool.write { db in try Bookmark.deleteOne(db, key: id) }
    }

    func updateUserNotes(_ meetingId: Int64, _ text: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET user_notes = ?, updated_at = ? WHERE id = ?",
                           arguments: [text, Clock.now(), meetingId])
            try Self.index(db, meetingId: meetingId, kind: .userNotes, ref: 0, text: text)
        }
    }

    // MARK: 会议记录

    /// 写入新的会议记录，旧的那一版存进 notes_versions（R6.7）
    /// 会议记录怎么来的，决定草稿状态和要不要留版本（design §21.3）
    enum NotesSource {
        case edit        // 手动编辑、取代、略过待确认、导入：草稿被改过就标成 2（改过的草稿）
        case draft       // 用实时逐字稿整理的草稿：notes_draft = 1，不留版本
        case generated   // 正式整理：取代没改过的草稿不留版本；取代改过的草稿留一版（原因「草稿（改过）」）
        case revised     // 校稿：在草稿上校稿，结果仍然是草稿（2）
    }

    /// 回传是否取代了用户改过的草稿（画面要提示，design §21.3）
    @discardableResult
    func saveNotes(_ meetingId: Int64, notes: MeetingNotes, by provider: String?, reason: String, source: NotesSource = .edit,
                   template: String? = nil) throws -> Bool {
        try pool.write { db in try Self.saveNotes(db, meetingId, notes: notes, by: provider, reason: reason, source: source, template: template) }
    }

    /// template：整理、草稿用的模板（design §89），记在会议上；旧的那一版带着它原本的模板存进版本记录
    @discardableResult
    static func saveNotes(_ db: Database, _ meetingId: Int64, notes: MeetingNotes, by provider: String?, reason: String,
                                  source: NotesSource = .edit, template: String? = nil) throws -> Bool {
        guard var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
        let wasDraft = m.notesDraft
        var keepVersion = true
        var versionReason = reason
        switch source {
        case .edit: if wasDraft != 0 { m.notesDraft = 2 }
        case .draft:
            keepVersion = false
            m.notesDraft = 1
        case .generated:
            if wasDraft == 1 { keepVersion = false }
            if wasDraft == 2 { versionReason = String(localized: "草稿（改过）") }
            m.notesDraft = 0
        case .revised: if wasDraft != 0 { m.notesDraft = 2 }
        }
        if keepVersion, let old = m.notes {
            var version = NotesVersion(meetingId: meetingId, notes: old, reason: versionReason, templateId: m.notesTemplate)
            try version.insert(db)
        }
        if source == .generated || source == .draft { m.notesTemplate = template }
        m.notes = notes.jsonString()
        if let provider { m.notesBy = provider }
        if !m.titleLocked && !notes.title.trimmingCharacters(in: .whitespaces).isEmpty {
            m.title = notes.title.trimmingCharacters(in: .whitespaces)
        }
        m.updatedAt = Clock.now()
        try m.update(db)
        try index(db, meetingId: meetingId, kind: .notes, ref: 0, text: notes.plainText)
        try index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
        return source == .generated && wasDraft == 2
    }

    /// 版本记录（R115、design §89）：目前的在最前面，再来由新到旧。
    /// notes_versions 的一列是「被换掉的那一版」，reason、created_at 是换掉它的那次存档，
    /// 所以每一版怎么来的、什么时候，看比它旧的那一列；最旧的一版不知道（nil）
    func notesHistory(_ meetingId: Int64) throws -> [NotesHistoryEntry] {
        try pool.read { db in
            guard let meeting = try Meeting.fetchOne(db, key: meetingId), let current = meeting.decodedNotes else { return [] }
            let rows = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db)
            var entries: [NotesHistoryEntry] = []
            for (k, row) in rows.enumerated() {
                guard let notes = try? JSONDecoder().decode(MeetingNotes.self, from: Data(row.notes.utf8)) else { continue }
                entries.append(NotesHistoryEntry(versionId: row.id, notes: notes, templateId: row.templateId,
                                                 origin: k > 0 ? rows[k - 1].reason : nil, time: k > 0 ? rows[k - 1].createdAt : nil))
            }
            entries.append(NotesHistoryEntry(versionId: nil, notes: current, templateId: meeting.notesTemplate,
                                             origin: rows.last?.reason, time: rows.last?.createdAt))
            return entries.reversed()
        }
    }

    /// 改用以前的某一版（R115.3）：目前的存成一版（原因「改用以前的版本」），那一版变成目前的记录（不删，可以再换回来）；
    /// 会议的模板换成那一版的模板（模板还在的话）。回传是否换了
    @discardableResult
    func useNotesVersion(_ meetingId: Int64, versionId: Int64) throws -> Bool {
        try pool.write { db in
            guard let version = try NotesVersion.fetchOne(db, key: versionId), version.meetingId == meetingId,
                  var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
            if let old = m.notes {
                var archived = NotesVersion(meetingId: meetingId, notes: old, reason: String(localized: "改用以前的版本"), templateId: m.notesTemplate)
                try archived.insert(db)
            }
            m.notes = version.notes
            m.notesTemplate = version.templateId
            m.notesDraft = 0
            if let template = version.templateId, try TemplateRecord.fetchOne(db, key: template) != nil { m.templateId = template }
            if !m.titleLocked, let title = m.decodedNotes?.title.trimmingCharacters(in: .whitespaces), !title.isEmpty { m.title = title }
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: meetingId, kind: .notes, ref: 0, text: m.decodedNotes?.plainText ?? "")
            try Self.index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
            return true
        }
    }

    /// 已经问过的待确认题目（design §88）：版本记录（旧到新）和目前记录的题目，去掉前后空白、去重复，最多最近的 60 题
    func askedReviewQuestions(_ meetingId: Int64) throws -> [String] {
        try pool.read { db in
            let versions = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db)
            let current = try Meeting.fetchOne(db, key: meetingId)?.decodedNotes
            var seen = Set<String>()
            var asked: [String] = []
            for notes in versions.compactMap({ try? JSONDecoder().decode(MeetingNotes.self, from: Data($0.notes.utf8)) }) + [current].compactMap({ $0 }) {
                for item in notes.reviewItems {
                    let question = item.question.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !question.isEmpty, seen.insert(MeetingNotes.questionKey(question)).inserted { asked.append(question) }
                }
            }
            return Array(asked.suffix(60))
        }
    }

    /// 复原上一版：成功回传 true
    func undoNotes(_ meetingId: Int64) throws -> Bool {
        try pool.write { db in try Self.undoNotes(db, meetingId) }
    }

    static func undoNotes(_ db: Database, _ meetingId: Int64) throws -> Bool {
        guard let version = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id").desc).fetchOne(db),
              var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
        m.notes = version.notes
        m.notesTemplate = version.templateId
        m.notesDraft = 0   // 复原的是之前的某一版，不再当草稿自动更新
        if !m.titleLocked, let title = m.decodedNotes?.title, !title.isEmpty { m.title = title }
        m.updatedAt = Clock.now()
        try m.update(db)
        _ = try version.delete(db)
        try index(db, meetingId: meetingId, kind: .notes, ref: 0, text: m.decodedNotes?.plainText ?? "")
        try index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
        return true
    }

    /// 全文取代：逐字稿＋会议记录（沿用第二版）
    func replace(_ meetingId: Int64, find: String, with replacement: String) throws -> ReplaceResult {
        try pool.write { db in
            var changed = 0
            for var s in try Segment.filter(Column("meeting_id") == meetingId).fetchAll(db) where s.text.contains(find) {
                s.text = s.text.replacingOccurrences(of: find, with: replacement)
                try s.update(db)
                try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [s.text, s.id])
                changed += 1
            }
            var notesChanged = false
            if let m = try Meeting.fetchOne(db, key: meetingId), let notes = m.decodedNotes {
                let updated = notes.replacing(find, with: replacement)
                if updated != notes {
                    try Self.saveNotes(db, meetingId, notes: updated, by: nil, reason: String(localized: "取代「\(find)」→「\(replacement)」"))
                    notesChanged = true
                }
            }
            return ReplaceResult(segmentsChanged: changed, notesChanged: notesChanged)
        }
    }

    /// 只略过、不需要 LLM 的待确认题目：直接从会议记录移除
    func dismissReviewItems(_ meetingId: Int64, indexes: Set<Int>) throws {
        try resolveReviewItems(meetingId, confirmed: [], dismissed: indexes)
    }

    /// 确认（是非题回答「是」）和略过的题目直接从记录移除（R41.4、design §31.3），留一个版本；两种都没有就不动
    func resolveReviewItems(_ meetingId: Int64, confirmed: Set<Int>, dismissed: Set<Int>) throws {
        let indexes = confirmed.union(dismissed)
        guard !indexes.isEmpty else { return }
        let reason = dismissed.isEmpty ? String(localized: "确认待确认")
            : confirmed.isEmpty ? String(localized: "略过待确认") : String(localized: "确认、略过待确认")
        try pool.write { db in
            guard let m = try Meeting.fetchOne(db, key: meetingId), var notes = m.decodedNotes else { return }
            notes.reviewItems = notes.reviewItems.enumerated().filter { !indexes.contains($0.offset) }.map(\.element)
            try Self.saveNotes(db, meetingId, notes: notes, by: nil, reason: reason)
        }
    }

    // MARK: 搜索（R9.1）

    /// 搜索表的 rowid（design §20.11、D27）：段落用段落的 id；标题、会议记录、笔记用 2^50 + 会议 id × 4 + 种类，
    /// 会议中的画面用 2^51 + 文件 id（design §83.1），不会跟段落重叠。FTS5 只能用 MATCH 或 rowid 找列，用其他字段删改每次都要扫整张表，所以一律用 rowid。
    /// 添加时一定要指定 rowid：自动编号会接在最大的 rowid 后面，之后可能跟推算出来的值撞在一起
    private static let metaRowidBase: Int64 = 1 << 50
    static let screenRowidBase: Int64 = 1 << 51

    private static func searchRowid(meetingId: Int64, kind: SearchHit.Kind) -> Int64 {
        let code: Int64 = switch kind {
        case .title: 1
        case .notes: 2
        case .userNotes: 3
        case .segment, .screen: preconditionFailure("段落、画面的 rowid 用自己的 id")   // l10n-skip
        }
        return metaRowidBase + meetingId * 4 + code
    }

    static func indexSegment(_ db: Database, meetingId: Int64, id: Int64, text: String) throws {
        try db.execute(sql: "INSERT INTO search (rowid, meeting_id, kind, ref, text) VALUES (?, ?, 'segment', ?, ?)",
                       arguments: [id, meetingId, id, text])
    }

    /// 删掉这场会议所有段落的索引（段落还在数据库里的时候调用）
    static func unindexSegments(_ db: Database, meetingId: Int64) throws {
        try db.execute(sql: "DELETE FROM search WHERE rowid IN (SELECT id FROM segments WHERE meeting_id = ?)", arguments: [meetingId])
    }

    /// 删掉这场会议的标题、会议记录、笔记的索引
    static func unindexMeeting(_ db: Database, meetingId: Int64) throws {
        let ids = [SearchHit.Kind.title, .notes, .userNotes].map { searchRowid(meetingId: meetingId, kind: $0) }
        try db.execute(sql: "DELETE FROM search WHERE rowid IN (?, ?, ?)", arguments: StatementArguments(ids))
    }

    /// 画面识别出的文字（ref 是文件 id）；没有字时只删掉旧的
    static func indexScreen(_ db: Database, _ screen: MeetingDocument) throws {
        guard let id = screen.id else { return }
        try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [screenRowidBase + id])
        let text = screen.screenText
        guard screen.isScreen, !text.isEmpty else { return }
        try db.execute(sql: "INSERT INTO search (rowid, meeting_id, kind, ref, text) VALUES (?, ?, 'screen', ?, ?)",
                       arguments: [screenRowidBase + id, screen.meetingId, id, text])
    }

    /// 标题、会议记录、笔记（ref 是 0）
    static func index(_ db: Database, meetingId: Int64, kind: SearchHit.Kind, ref: Int64, text: String) throws {
        let rowid = searchRowid(meetingId: meetingId, kind: kind)
        try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [rowid])
        guard !text.isEmpty else { return }
        try db.execute(sql: "INSERT INTO search (rowid, meeting_id, kind, ref, text) VALUES (?, ?, ?, ?, ?)",
                       arguments: [rowid, meetingId, kind.rawValue, ref, text])
    }

    private static func rebuildSearch(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM search")
        try db.execute(sql: "INSERT INTO search (rowid, meeting_id, kind, ref, text) SELECT id, meeting_id, 'segment', id, text FROM segments")
        // 只读需要的字段，不要整笔解码成 Meeting：migration 里调用时，后面版本才加的字段还不存在（design §21.1）
        let rows = try Row.fetchAll(db, sql: "SELECT id, title, source_filename, user_notes, notes FROM meetings")
        for row in rows {
            let m = Meeting(id: row["id"], title: row["title"], meetingDate: "", sourceFilename: row["source_filename"],
                            notes: row["notes"], userNotes: row["user_notes"])
            try index(db, meetingId: m.id!, kind: .title, ref: 0, text: m.displayTitle)
            try index(db, meetingId: m.id!, kind: .userNotes, ref: 0, text: m.userNotes)
            if let notes = m.decodedNotes { try index(db, meetingId: m.id!, kind: .notes, ref: 0, text: notes.plainText) }
        }
        // 画面（v17 起才有 at 字段；更早的 migration 里重建时还没有）
        if try db.tableExists("documents"), try db.columns(in: "documents").contains(where: { $0.name == "at" }) {
            let rows = try Row.fetchAll(db, sql: "SELECT id, meeting_id, pages FROM documents WHERE at IS NOT NULL")
            for row in rows {
                let id: Int64 = row["id"]
                let pages: String = row["pages"]
                let text = ((try? JSONDecoder().decode([String].self, from: Data(pages.utf8))) ?? []).joined(separator: "\n")
                guard !text.isEmpty else { continue }
                try db.execute(sql: "INSERT INTO search (rowid, meeting_id, kind, ref, text) VALUES (?, ?, 'screen', ?, ?)",
                               arguments: [screenRowidBase + id, row["meeting_id"], id, text])
            }
        }
    }

    func rebuildSearchIndex() throws {
        try pool.write { try Self.rebuildSearch($0) }
    }

    /// trigram 至少要 3 个字；1～2 个字改用 LIKE
    func search(_ query: String, limit: Int = 200) throws -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return try pool.read { db in
            let rows: [Row]
            if q.count >= 3 {
                let phrase = "\"" + q.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.meeting_id, s.kind, s.ref, s.text FROM search s
                    JOIN meetings m ON m.id = s.meeting_id AND m.deleted_at IS NULL
                    WHERE search MATCH ? ORDER BY m.meeting_date DESC, s.meeting_id DESC, s.ref LIMIT ?
                    """, arguments: [phrase, limit])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.meeting_id, s.kind, s.ref, s.text FROM search s
                    JOIN meetings m ON m.id = s.meeting_id AND m.deleted_at IS NULL
                    WHERE s.text LIKE ? ESCAPE '\\' ORDER BY m.meeting_date DESC, s.meeting_id DESC, s.ref LIMIT ?
                    """, arguments: ["%" + q.replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%", limit])
            }
            return rows.compactMap { row in
                guard let kind = SearchHit.Kind(rawValue: row["kind"]) else { return nil }
                let text: String = row["text"]
                return SearchHit(meetingId: row["meeting_id"], kind: kind, ref: row["ref"], snippet: Self.snippet(text, around: q))
            }
        }
    }

    private static func snippet(_ text: String, around query: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive) else { return String(text.prefix(80)) }
        let start = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 50, limitedBy: text.endIndex) ?? text.endIndex
        return (start > text.startIndex ? "…" : "") + text[start..<end].replacingOccurrences(of: "\n", with: " ")
            + (end < text.endIndex ? "…" : "")
    }

    // MARK: 模板

    /// 内置模板依固定顺序（一般会议在最前面），自订模板接在后面依名称排序
    func templates() throws -> [TemplateRecord] {
        let order = BuiltinTemplates.all.map(\.id)
        return try pool.read { db in try TemplateRecord.fetchAll(db) }.sorted { a, b in
            switch (order.firstIndex(of: a.id), order.firstIndex(of: b.id)) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name < b.name
            }
        }
    }

    func saveTemplate(_ template: TemplateRecord) throws {
        try pool.write { db in
            var t = template
            t.updatedAt = Clock.now()
            try t.save(db)
        }
    }

    func deleteTemplate(_ id: String) throws {
        _ = try pool.write { db in try TemplateRecord.deleteOne(db, key: id) }
    }

    // MARK: 工作

    @discardableResult
    func enqueue(_ meetingId: Int64, kind: JobKind, payload: String? = nil) throws -> Job {
        #if DEBUG
        // 启动参数 -debugFailEnqueue YES：排工作失败，验证失败时不会删掉录音（design §20.6）
        if UserDefaults.standard.bool(forKey: "debugFailEnqueue") {
            throw DatabaseError(resultCode: .SQLITE_FULL, message: "debugFailEnqueue")
        }
        #endif
        return try pool.write { db in
            var job = Job(meetingId: meetingId, kind: kind, payload: payload)
            try job.insert(db)
            return job
        }
    }

    /// 这条线排队中的工作，照拿的顺序：priority 大的先，一样的照 id（design §96.1）
    private static func queued(_ lane: JobLane) -> QueryInterfaceRequest<Job> {
        let kinds = JobKind.allCases.filter { $0.lane == lane }.map(\.rawValue)
        return Job.filter(Column("status") == JobStatus.queued.rawValue && kinds.contains(Column("kind")))
            .order(Column("priority").desc, Column("id"))
    }

    /// 取出下一个排队的工作，改成 running。模型还没下载好的语言也照样转录（先用 macOS 内置识别，design §21.17）
    func claimNext(lane: JobLane) throws -> Job? {
        try pool.write { db in
            guard var job = try Self.queued(lane).fetchOne(db) else { return nil }
            job.status = .running
            job.startedAt = Clock.now()
            try job.update(db)
            return job
        }
    }

    /// 转录线排队中的工作（转录、压缩、重新识别说话者），照拿的顺序（design §96.1）
    func transcriptionQueue() throws -> [Job] {
        try pool.read { db in try Self.queued(.transcribe).fetchAll(db) }
    }

    /// 先转录这场（design §96.1、R122）：这几场会议排队中的转录排到转录线最前面，彼此照原本的先后；
    /// 执行中的不动。回传挑出的工作 id（新的顺序），没有排队的转录时是空的
    @discardableResult
    func prioritizeTranscription(_ meetingIds: [Int64]) throws -> [Int64] {
        let wanted = Set(meetingIds)
        return try pool.write { db in
            let queue = try Self.queued(.transcribe).fetchAll(db)
            let picked = queue.filter { $0.kind == .transcribe && wanted.contains($0.meetingId) }.compactMap(\.id)
            guard !picked.isEmpty else { return [] }
            let top = queue.map(\.priority).max() ?? 0
            for (i, id) in picked.enumerated() {
                try db.execute(sql: "UPDATE jobs SET priority = ? WHERE id = ?", arguments: [top + picked.count - i, id])
            }
            return picked
        }
    }

    /// 执行中的工作改回排队，排在所有排队中的工作前面：下次打开先跑它（design §96.1、R122.4）
    private static func requeue(_ db: Database) throws {
        let top = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(priority), 0) FROM jobs WHERE status = 'queued'") ?? 0
        try db.execute(sql: "UPDATE jobs SET status = 'queued', started_at = NULL, priority = ? WHERE status = 'running'", arguments: [top + 1])
    }

    /// errorKind：错误的种类（Error.logSummary），回报问题时用，不含内容（design §21.9）
    func finish(_ jobId: Int64, status: JobStatus, error: String? = nil, errorKind: String? = nil) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET status = ?, error = ?, error_kind = ?, finished_at = ? WHERE id = ?",
                           arguments: [status.rawValue, error, errorKind, Clock.now(), jobId])
        }
    }

    /// 工作的 payload 换掉（企业服务器的工作 id，design §36.3）
    func setJobPayload(_ jobId: Int64, _ payload: String?) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET payload = ? WHERE id = ?", arguments: [payload, jobId])
        }
    }

    /// app 启动时：上次没跑完的工作改回排队
    /// 启动时：还是 running 的工作表示上次执行时拾音意外结束（design §20.5、D26）。
    /// 意外结束累计 2 次就标成失败，不再自动重跑；不到 2 次才改回排队
    func requeueRunning() throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET crashes = crashes + 1 WHERE status = 'running'")
            try db.execute(sql: "UPDATE jobs SET status = 'failed', error = ?, finished_at = ? WHERE status = 'running' AND crashes >= 2",
                           arguments: [String(localized: "执行这个工作时拾音意外结束了 2 次，已经停止自动重试。可以按「重试」再试一次。"), Clock.now()])
            try Self.requeue(db)
        }
    }

    /// 正常结束拾音时：执行中的工作改回排队，下次打开从头重跑，不算意外结束（design §20.5）
    func releaseRunning() throws {
        try pool.write { db in try Self.requeue(db) }
    }

    /// 取消这场会议所有排队中、执行中的工作，回传原本执行中的工作 id
    func cancelJobs(_ meetingId: Int64) throws -> [Int64] {
        try pool.write { db in
            let running = try Int64.fetchAll(db, sql: "SELECT id FROM jobs WHERE meeting_id = ? AND status = 'running'",
                                              arguments: [meetingId])
            try db.execute(sql: """
                UPDATE jobs SET status = 'cancelled', finished_at = ?
                WHERE meeting_id = ? AND status IN ('queued', 'running')
                """, arguments: [Clock.now(), meetingId])
            return running
        }
    }

    /// 这场会议有没有排队中或执行中的某种工作
    func hasActiveJob(_ meetingId: Int64, kind: JobKind) throws -> Bool {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && Column("kind") == kind.rawValue
                           && [JobStatus.queued.rawValue, JobStatus.running.rawValue].contains(Column("status"))).fetchCount(db) > 0
        }
    }

    /// 有没有某个语言的会议在排队等转录
    func hasQueuedTranscribe(language: MeetingLanguage) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM jobs j JOIN meetings m ON m.id = j.meeting_id
                               WHERE j.status = 'queued' AND j.kind = 'transcribe' AND m.language = ?)
                """, arguments: [language.rawValue]) ?? false
        }
    }

    func jobStatus(_ jobId: Int64) throws -> JobStatus? {
        try pool.read { db in try Job.fetchOne(db, key: jobId)?.status }
    }

    func activeJobs() throws -> [Job] {
        try pool.read { db in
            try Job.filter(["queued", "running"].contains(Column("status"))).order(Column("id")).fetchAll(db)
        }
    }

    // MARK: 词汇表

    func glossary() throws -> [GlossaryTerm] {
        try pool.read { db in try GlossaryTerm.order(Column("id")).fetchAll(db) }
    }

    /// 转录排词汇用的文字（R124、design §98.2）：这场、同文件夹之前最近 5 场、之前最近 10 场（不算垃圾桶）
    func glossaryContext(_ meetingId: Int64) throws -> GlossaryContext {
        try pool.read { db in
            guard let meeting = try Meeting.fetchOne(db, key: meetingId) else { return GlossaryContext() }
            var context = GlossaryContext(meeting: try Self.glossaryText(db, meeting))
            let before = "deleted_at IS NULL AND id != ? AND (meeting_date < ? OR (meeting_date = ? AND id < ?))"
            let arguments: [any DatabaseValueConvertible] = [meetingId, meeting.meetingDate, meeting.meetingDate, meetingId]
            if let folderId = meeting.folderId {
                context.folder = try Meeting.fetchAll(db, sql: "SELECT * FROM meetings WHERE \(before) AND folder_id = ? ORDER BY meeting_date DESC, id DESC LIMIT 5",
                                                      arguments: StatementArguments(arguments + [folderId])).map { try Self.glossaryText(db, $0) }
            }
            context.recent = try Meeting.fetchAll(db, sql: "SELECT * FROM meetings WHERE \(before) ORDER BY meeting_date DESC, id DESC LIMIT 10",
                                                  arguments: StatementArguments(arguments)).map { try Self.glossaryText(db, $0) }
            return context
        }
    }

    /// 一场会议的标题、参加者、笔记、会议记录、参考文件和画面的字、实时和正式的逐字稿
    private static func glossaryText(_ db: Database, _ meeting: Meeting) throws -> String {
        var parts = [meeting.displayTitle, meeting.participants, meeting.userNotes, meeting.decodedNotes?.plainText ?? ""]
        for pages in try String.fetchAll(db, sql: "SELECT pages FROM documents WHERE meeting_id = ? ORDER BY id", arguments: [meeting.id]) {
            parts += (try? JSONDecoder().decode([String].self, from: Data(pages.utf8))) ?? []
        }
        parts += try String.fetchAll(db, sql: "SELECT text FROM segments WHERE meeting_id = ? ORDER BY kind, seq", arguments: [meeting.id])
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func addTerm(_ term: String) throws {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO glossary (term, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
        }
    }

    func deleteTerm(_ id: Int64) throws {
        _ = try pool.write { db in try GlossaryTerm.deleteOne(db, key: id) }
    }

    /// 一次加好几个（R94.1）：回传实际加进去的个数（已经有的跳过，不分大小写）。
    /// group 不是 nil 时新加的和已经有的词都放进这一组（R126.4、design §100.1）
    @discardableResult
    func addTerms(_ terms: [String], group: Int64? = nil) throws -> Int {
        try pool.write { db in
            var added = 0
            for term in terms {
                let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO glossary (term, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
                added += db.changesCount
                if let group {
                    try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT ?, id FROM glossary WHERE term = ?",
                                   arguments: [group, trimmed])
                }
            }
            return added
        }
    }

    /// 改一个词（R100）：改成已经有的词时合并（删掉这一个，群组关系搬到留下的那个，R126.7）
    func renameTerm(_ id: Int64, to term: String) throws {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try pool.write { db in
            if let other = try Int64.fetchOne(db, sql: "SELECT id FROM glossary WHERE term = ? AND id != ?", arguments: [trimmed, id]) {
                try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT group_id, ? FROM glossary_group_terms WHERE term_id = ? ORDER BY group_id",
                               arguments: [other, id])
                try db.execute(sql: "DELETE FROM glossary WHERE id = ?", arguments: [id])
            } else {
                try db.execute(sql: "UPDATE glossary SET term = ? WHERE id = ?", arguments: [trimmed, id])
            }
        }
    }

    /// 批量删除（R94.3）
    func deleteTerms(_ ids: [Int64]) throws {
        _ = try pool.write { db in try GlossaryTerm.deleteAll(db, keys: ids) }
    }

    // MARK: 分享会议（design §99.3、R125）：名单、链接、期限以服务器为准，这里只记「这场分享过」

    func recordShare(_ meetingId: Int64, server: String, shareId: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO meeting_shares (meeting_id, server, share_id, created_at) VALUES (?, ?, ?, ?)",
                           arguments: [meetingId, server, shareId, Clock.now()])
        }
    }

    /// 这场在这台服务器分享过的（新的在前）
    func shareIds(_ meetingId: Int64, server: String) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT share_id FROM meeting_shares WHERE meeting_id = ? AND server = ? ORDER BY created_at DESC, rowid DESC",
                                arguments: [meetingId, server])
        }
    }

    func forgetShare(server: String, shareId: String) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM meeting_shares WHERE server = ? AND share_id = ?", arguments: [server, shareId]) }
    }

    /// 导入的分享是谁分享的（显示用）
    /// 从这个分享导入、还不在垃圾桶里的会议（再导入时问要不要取代，R125.5）
    func meetingsFromShare(_ shareId: String) throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM meetings WHERE shared_id = ? AND deleted_at IS NULL ORDER BY id", arguments: [shareId])
        }
    }

    // MARK: 词汇表的群组（design §100.1、R126）

    func glossaryGroups() throws -> [GlossaryGroup] {
        try pool.read { db in try GlossaryGroup.order(Column("id")).fetchAll(db) }
    }

    /// 词的 id → 它在的群组 id（照群组 id 排）
    func glossaryMemberships() throws -> [Int64: [Int64]] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT term_id, group_id FROM glossary_group_terms ORDER BY term_id, group_id")
                .reduce(into: [Int64: [Int64]]()) { $0[$1["term_id"], default: []].append($1["group_id"]) }
        }
    }

    /// 转录排序用（design §100.2）：每个词在哪些群组；自己的词照完全相同的字对，公司的词没有群组
    func glossaryGroups(of terms: [String]) throws -> [[Int64]] {
        let ids = Dictionary(try glossary().compactMap { t in t.id.map { (t.term, $0) } }, uniquingKeysWith: { a, _ in a })
        let memberships = try glossaryMemberships()
        return terms.map { ids[$0].flatMap { memberships[$0] } ?? [] }
    }

    /// 同名（不分大小写）的已经有就回传那一个
    @discardableResult
    func createGlossaryGroup(_ name: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try pool.write { db in
            if let id = try Int64.fetchOne(db, sql: "SELECT id FROM glossary_groups WHERE name = ?", arguments: [trimmed]) { return id }
            try db.execute(sql: "INSERT INTO glossary_groups (name, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
            return db.lastInsertedRowID
        }
    }

    /// 跟别的群组同名（不分大小写）时合并进那一组（同 §92.2 的文件夹），回传留下的 id
    @discardableResult
    func renameGlossaryGroup(_ id: Int64, to name: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return id }
        return try pool.write { db in
            if let other = try Int64.fetchOne(db, sql: "SELECT id FROM glossary_groups WHERE name = ? AND id != ?", arguments: [trimmed, id]) {
                try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT ?, term_id FROM glossary_group_terms WHERE group_id = ? ORDER BY term_id",
                               arguments: [other, id])
                try db.execute(sql: "DELETE FROM glossary_groups WHERE id = ?", arguments: [id])
                return other
            }
            try db.execute(sql: "UPDATE glossary_groups SET name = ? WHERE id = ?", arguments: [trimmed, id])
            return id
        }
    }

    /// 删掉群组（词不删，关系跟着删）
    func deleteGlossaryGroup(_ id: Int64) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM glossary_groups WHERE id = ?", arguments: [id]) }
    }

    /// 把词加进（on）或移出一组
    func setGroup(_ groupId: Int64, terms: [Int64], on: Bool) throws {
        try pool.write { db in
            for term in terms {
                try db.execute(sql: on ? "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) VALUES (?, ?)"
                                       : "DELETE FROM glossary_group_terms WHERE group_id = ? AND term_id = ?", arguments: [groupId, term])
            }
        }
    }

    /// 词汇表建议（design §17.5、R14.5）：从参加者、改过名字的说话者、接受过的校正、中文会议标题里的英文词找。
    /// 已经在词汇表里、被忽略过的不建议；出现越多次排越前面
    func glossarySuggestions(limit: Int = 12) throws -> [GlossarySuggestion] {
        try pool.read { db in
            var found: [String: (term: String, source: GlossarySuggestion.Source, count: Int)] = [:]
            func add(_ raw: String, _ source: GlossarySuggestion.Source) {
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (2...40).contains(term.count) else { return }
                let key = term.lowercased()
                if let existing = found[key] { found[key]?.count = existing.count + 1 } else { found[key] = (term, source, 1) }
            }
            let meetings = try Meeting.filter(Column("deleted_at") == nil).fetchAll(db)
            for meeting in meetings { meeting.participantList.forEach { add($0, .participant) } }
            let names = try String.fetchAll(db, sql: """
                SELECT s.name FROM speakers s JOIN meetings m ON m.id = s.meeting_id WHERE m.deleted_at IS NULL
                """)
            for name in names where !Self.isDefaultSpeakerName(name) { add(name, .speaker) }
            let accepted = try String.fetchAll(db, sql: "SELECT suggestion FROM corrections WHERE status = 'accepted'")
            for term in accepted where term.contains(where: { $0.isASCII && $0.isLetter }) { add(term, .correction) }
            // 中文、日文会议标题里的英文词通常是产品名、项目名；英文会议的标题就不拆了
            let word = #/[A-Za-z][A-Za-z0-9.+\-]{2,}/#
            for meeting in meetings where !meeting.meetingLanguage.profile.spaced {
                for match in meeting.title.matches(of: word) { add(String(match.output), .title) }
            }
            let existing = Set(try String.fetchAll(db, sql: "SELECT term FROM glossary").map { $0.lowercased() })
            let dismissed = Set(try String.fetchAll(db, sql: "SELECT term FROM glossary_dismissed").map { $0.lowercased() })
            return found.filter { !existing.contains($0.key) && !dismissed.contains($0.key) }
                .values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.term < $1.term }
                .prefix(limit).map { GlossarySuggestion(term: $0.term, source: $0.source) }
        }
    }

    func dismissGlossarySuggestion(_ term: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO glossary_dismissed (term) VALUES (?)", arguments: [term])
        }
    }

    // MARK: 保存空间

    func setAudioFile(_ meetingId: Int64, _ filename: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET audio_file = ? WHERE id = ?", arguments: [filename, meetingId])
        }
    }
}
