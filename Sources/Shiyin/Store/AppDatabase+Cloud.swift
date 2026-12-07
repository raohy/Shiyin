import Foundation
import GRDB

/// 云端记录、iCloud 同步的本机资料（design §117.2、§124.7）：每场会议对每个账号一列 cloud_links
/// （云端的 id 和版本、要不要上传（trigger 标的 dirty）、冲突、录音）；meetings.cloud_excluded 是「不再同步这场」，
/// meetings.cloud_version 是内容版本
extension AppDatabase {
    struct CloudState: Equatable {
        var account: String
        var enabledAt: String?
        var cursor: String?
        var foldersRevision: Int
        var foldersSynced: String?
        var enabled: Bool { enabledAt != nil }
    }

    /// 一场会议在一个账号的同步状态
    struct CloudMeeting: Equatable {
        var id: Int64
        var account: String
        var cloudId: String?
        var revision: Int?
        /// 0 已同步、1 改过要上传、2 上传中
        var dirty: Int
        /// 冲突时云端的版本（云端删掉了是 -1）
        var conflict: Int?
        var audioSha: String?
        var audioLocal: String?

        var synced: Bool { revision != nil }
        var audioPending: Bool { audioLocal == AppDatabase.cloudAudioPending }
        /// 这台不留录音、要听再下载（R152、design §127）
        var audioOffloaded: Bool { audioLocal == AppDatabase.cloudAudioOffloaded }
    }

    nonisolated static let cloudAudioPending = "pending"
    nonisolated static let cloudAudioOffloaded = "offloaded"

    nonisolated private static func cloudMeeting(_ row: Row) -> CloudMeeting {
        CloudMeeting(id: row["meeting_id"], account: row["account"], cloudId: row["cloud_id"], revision: row["revision"],
                     dirty: row["dirty"], conflict: row["conflict"], audioSha: row["audio_sha"], audioLocal: row["audio_local"])
    }

    private static let linkColumns = "meeting_id, account, cloud_id, revision, dirty, conflict, audio_sha, audio_local"

    // MARK: 账号的状态

    func cloudState(_ account: String) throws -> CloudState? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM cloud_state WHERE account = ?", arguments: [account]).map {
                CloudState(account: $0["account"], enabledAt: $0["enabled_at"], cursor: $0["cursor"],
                           foldersRevision: $0["folders_revision"], foldersSynced: $0["folders_synced"])
            }
        }
    }

    /// 打开（R144.1）：since 是「这个时间以后建的会议才存上去」（只存之后的）；全部存上去是 nil（从头）
    func enableCloud(_ account: String, since: String?) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_state (account, enabled_at) VALUES (?, ?)
                ON CONFLICT(account) DO UPDATE SET enabled_at = excluded.enabled_at
                """, arguments: [account, since ?? "0000"])
        }
    }

    /// 关掉（R144.8）：不再同步；这台的会议、云端上的都留着，再打开时接着同步
    func disableCloud(_ account: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE cloud_state SET enabled_at = NULL WHERE account = ?", arguments: [account]) }
    }

    /// 云端上的全部删掉了：这台的会议不再算这个账号的（要再存上去重新打开）
    func forgetCloud(_ account: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM cloud_links WHERE account = ?", arguments: [account])
            try db.execute(sql: "DELETE FROM cloud_deletes WHERE account = ?", arguments: [account])
            try db.execute(sql: "DELETE FROM cloud_state WHERE account = ?", arguments: [account])
            // 文件夹的云端 id 别的账号还在用就留着（两边用同一个 id）
            try db.execute(sql: "UPDATE folders SET cloud_id = NULL WHERE NOT EXISTS (SELECT 1 FROM cloud_state)")
        }
    }

    func setCloudCursor(_ account: String, _ cursor: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE cloud_state SET cursor = ? WHERE account = ?", arguments: [cursor, account]) }
    }

    func setCloudFolders(_ account: String, revision: Int, synced: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE cloud_state SET folders_revision = ?, folders_synced = ? WHERE account = ?", arguments: [revision, synced, account])
        }
    }

    /// 打开之后建的会议（这个账号还没决定的、不是「不再同步这场」的）算这个账号的、要上传
    @discardableResult
    func assignCloudMeetings(_ account: String, since: String) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_links (meeting_id, account, dirty)
                SELECT id, ?, 1 FROM meetings m WHERE cloud_excluded = 0 AND created_at >= ?
                  AND NOT EXISTS (SELECT 1 FROM cloud_links l WHERE l.meeting_id = m.id AND l.account = ?)
                """, arguments: [account, since, account])
            return db.changesCount
        }
    }

    /// 这台现有、这个账号还没决定的会议（第一次打开时问要不要全部存上去）
    func unassignedMeetings(_ account: String) throws -> [Meeting] {
        try pool.read { db in
            try Meeting.fetchAll(db, sql: """
                SELECT * FROM meetings m WHERE cloud_excluded = 0
                  AND NOT EXISTS (SELECT 1 FROM cloud_links l WHERE l.meeting_id = m.id AND l.account = ?)
                """, arguments: [account])
        }
    }

    // MARK: 会议

    /// 这场在这个账号的状态（没有、整个清掉而停掉的是 nil）
    func cloudMeeting(_ id: Int64, account: String) throws -> CloudMeeting? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT \(Self.linkColumns) FROM cloud_links WHERE meeting_id = ? AND account = ? AND excluded = 0",
                             arguments: [id, account]).map(Self.cloudMeeting)
        }
    }

    /// 这场在所有账号的状态
    func cloudLinks(_ id: Int64) throws -> [CloudMeeting] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT \(Self.linkColumns) FROM cloud_links WHERE meeting_id = ? AND excluded = 0", arguments: [id])
                .map(Self.cloudMeeting)
        }
    }

    func cloudMeetings(_ account: String) throws -> [CloudMeeting] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT \(Self.linkColumns) FROM cloud_links WHERE account = ? AND excluded = 0", arguments: [account])
                .map(Self.cloudMeeting)
        }
    }

    func meetingId(cloudId: String, account: String) throws -> Int64? {
        try pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT meeting_id FROM cloud_links WHERE account = ? AND cloud_id = ? AND excluded = 0",
                               arguments: [account, cloudId])
        }
    }

    /// 别的账号用这个云端 id 的那场（同一场会议在云端记录和 iCloud 用同一个 id，design §124.7）
    func meetingId(cloudId: String) throws -> Int64? {
        try pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT meeting_id FROM cloud_links WHERE cloud_id = ? AND excluded = 0 LIMIT 1", arguments: [cloudId])
        }
    }

    /// 这场在这个账号记上云端 id（别的账号已经有这场：拉到同一个 id 时接起来，design §124.7）
    func linkCloudId(_ id: Int64, account: String, cloudId: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_links (meeting_id, account, cloud_id, dirty) VALUES (?, ?, ?, 1)
                ON CONFLICT(meeting_id, account) DO UPDATE SET cloud_id = excluded.cloud_id, excluded = 0
                """, arguments: [id, account, cloudId])
        }
    }

    /// 要上传的：改过、没有冲突、没有排队或执行中的工作（照最近改的先）。
    /// ignoringJobs：工作只是在等、不会动（iPhone 关掉云端处理时，design §124.3）也照传，让 Mac 转录
    func cloudMeetingsToPush(_ account: String, ignoringJobs: Bool = false) throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT m.id FROM cloud_links l JOIN meetings m ON m.id = l.meeting_id
                WHERE l.account = ? AND l.excluded = 0 AND l.dirty = 1 AND l.conflict IS NULL
                  AND (? OR NOT EXISTS (SELECT 1 FROM jobs j WHERE j.meeting_id = m.id AND j.status IN ('queued', 'running')))
                ORDER BY m.updated_at DESC
                """, arguments: [account, ignoringJobs])
        }
    }

    /// 开始上传：没有云端的 id 就给一个（别的账号已经有这场就用同一个，别台从两边拉到时认得是同一场，design §124.7），
    /// 标成上传中（上传中又改了 trigger 会改回 1）。回传 id 和要带的 baseRevision
    func beginCloudUpload(_ id: Int64, account: String) throws -> (cloudId: String, baseRevision: Int) {
        try pool.write { db in
            let row = try Row.fetchOne(db, sql: "SELECT cloud_id, revision FROM cloud_links WHERE meeting_id = ? AND account = ?", arguments: [id, account])
            let shared = try String.fetchOne(db, sql: """
                SELECT cloud_id FROM cloud_links l WHERE meeting_id = ? AND account <> ? AND cloud_id IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM cloud_links o WHERE o.account = ? AND o.cloud_id = l.cloud_id)
                LIMIT 1
                """, arguments: [id, account, account])
            let cloudId: String = (row?["cloud_id"] as String?) ?? shared ?? UUID().uuidString.lowercased()
            try db.execute(sql: "UPDATE cloud_links SET cloud_id = ?, dirty = 2 WHERE meeting_id = ? AND account = ?", arguments: [cloudId, id, account])
            return (cloudId, (row?["revision"] as Int?) ?? 0)
        }
    }

    /// 上传好了：记新的版本、录音；上传中没有再改才算同步好
    func finishCloudUpload(_ id: Int64, account: String, revision: Int, audioSha: String?, audioLocal: String?) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_links SET revision = ?, audio_sha = ?, audio_local = ?, conflict = NULL, conflict_version = NULL,
                    dirty = CASE WHEN dirty = 2 THEN 0 ELSE dirty END WHERE meeting_id = ? AND account = ?
                """, arguments: [revision, audioSha, audioLocal, id, account])
        }
    }

    /// 没传成（网络、服务器）：下一轮再传
    func failCloudUpload(_ id: Int64, account: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE cloud_links SET dirty = 1 WHERE meeting_id = ? AND account = ? AND dirty = 2", arguments: [id, account])
        }
    }

    /// v27 之前记的冲突（design §117.4）：清掉、维持要上传，回传清了几场（有的话调用的人从头拉一次，照时间重新比）
    func clearCloudConflicts(_ account: String) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_links SET conflict = NULL, conflict_version = NULL, dirty = 1 WHERE account = ? AND conflict IS NOT NULL
                """, arguments: [account])
            return db.changesCount
        }
    }

    /// 两台都改了、这台的比较晚（design §117.4）：版本记成云端的、维持要上传，推的时候盖掉云端的
    func keepLocalVersion(_ id: Int64, account: String, remoteRevision: Int) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_links SET revision = ?, conflict = NULL, conflict_version = NULL, dirty = 1 WHERE meeting_id = ? AND account = ?
                """, arguments: [remoteRevision, id, account])
        }
    }

    /// 从云端下载、套用好（添加或更新）：同步好了；录音的状态另外给。这场这个账号还没有 link 就建一列
    func markCloudSynced(_ id: Int64, account: String, cloudId: String, revision: Int, audioSha: String?, audioLocal: String?) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_links (meeting_id, account, cloud_id, revision, dirty, conflict, audio_sha, audio_local, excluded)
                VALUES (?, ?, ?, ?, 0, NULL, ?, ?, 0)
                ON CONFLICT(meeting_id, account) DO UPDATE SET cloud_id = excluded.cloud_id, revision = excluded.revision, dirty = 0,
                    conflict = NULL, conflict_version = NULL, audio_sha = excluded.audio_sha, audio_local = excluded.audio_local, excluded = 0
                """, arguments: [id, account, cloudId, revision, audioSha, audioLocal])
        }
    }

    /// 这场的内容版本（推的时候放 meta 的 version，design §124.7）
    func cloudVersion(_ id: Int64) throws -> String? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT cloud_version FROM meetings WHERE id = ?", arguments: [id]) }
    }

    /// 这场最后改的时间（design §117.4）：内容版本换了时 trigger 记的；v27 之前改的用 updated_at
    func cloudEditedAt(_ id: Int64) throws -> String {
        try pool.read { db in
            try String.fetchOne(db, sql: "SELECT coalesce(cloud_edited_at, updated_at) FROM meetings WHERE id = ?", arguments: [id]) ?? ""
        }
    }

    /// 套用远程的版本时：内容版本、改的时间设成远程的（套用时 trigger 换的那个盖掉）；推的时候补一个内容版本，改的时间给 updated_at。
    /// 分两句：换内容版本的那句 trigger 会把改的时间记成现在，第二句再盖掉
    func setCloudVersion(_ id: Int64, _ version: String?, editedAt: String?) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET cloud_version = ? WHERE id = ?", arguments: [version, id])
            try db.execute(sql: "UPDATE meetings SET cloud_edited_at = ? WHERE id = ?", arguments: [editedAt, id])
        }
    }

    /// 录音下载好了（design §117.3、§124.7）：换录音文件名、这一边记成同步好，在同一个交易里。下载不是新的修改：trigger 换掉的内容版本、改的时间改回来；
    /// 别的账号录音是同一份的记成有了、照原本要不要上传，不是同一份的照 trigger 标的要上传（把这份录音转过去）
    func setCloudAudioFile(_ id: Int64, file: String, account: String, cloudId: String, revision: Int, sha: String, local: String?) throws {
        try pool.write { db in
            let row = try Row.fetchOne(db, sql: "SELECT cloud_version, cloud_edited_at FROM meetings WHERE id = ?", arguments: [id])
            let before = try Row.fetchAll(db, sql: "SELECT account, dirty FROM cloud_links WHERE meeting_id = ? AND account <> ? AND audio_sha = ?",
                                          arguments: [id, account, sha])
            try db.execute(sql: "UPDATE meetings SET audio_file = ?, audio_used_at = ? WHERE id = ?", arguments: [file, Date().ISO8601Format(), id])
            try db.execute(sql: "UPDATE meetings SET cloud_version = ? WHERE id = ?", arguments: [row?["cloud_version"] as String?, id])
            try db.execute(sql: "UPDATE meetings SET cloud_edited_at = ? WHERE id = ?", arguments: [row?["cloud_edited_at"] as String?, id])
            for row in before {
                try db.execute(sql: "UPDATE cloud_links SET audio_local = ?, dirty = ? WHERE meeting_id = ? AND account = ?",
                               arguments: [local, row["dirty"] as Int, id, row["account"] as String])
            }
            try db.execute(sql: """
                UPDATE cloud_links SET cloud_id = ?, revision = ?, dirty = 0, conflict = NULL, conflict_version = NULL, audio_sha = ?, audio_local = ?
                WHERE meeting_id = ? AND account = ?
                """, arguments: [cloudId, revision, sha, local, id, account])
        }
    }

    /// 存到云端（还没同步的这场，「⋯」的「存到云端」）
    func addToCloud(_ id: Int64, account: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET cloud_excluded = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: """
                INSERT INTO cloud_links (meeting_id, account, dirty) VALUES (?, ?, 1)
                ON CONFLICT(meeting_id, account) DO UPDATE SET dirty = 1, conflict = NULL, conflict_version = NULL, excluded = 0
                """, arguments: [id, account])
        }
    }

    /// 不再同步这场（云端上删掉，这台留着）：每个账号都不同步，之后也不会自动存上去
    func excludeFromCloud(_ id: Int64) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET cloud_excluded = 1 WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM cloud_links WHERE meeting_id = ?", arguments: [id])
        }
    }

    /// 「不再同步这场」（design §117.5）：每一边云端上的那份排进删除的队列（cloud_deletes，各自那一轮删、删不成下一轮再来），
    /// 这场停止同步、之后也不会自动放上去；同一个交易
    func excludeFromCloudQueuingDeletes(_ id: Int64) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO cloud_deletes (account, cloud_id, base_revision)
                    SELECT account, cloud_id, revision FROM cloud_links
                    WHERE meeting_id = ? AND excluded = 0 AND cloud_id IS NOT NULL AND revision IS NOT NULL
                """, arguments: [id])
            try db.execute(sql: "UPDATE meetings SET cloud_excluded = 1 WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM cloud_links WHERE meeting_id = ?", arguments: [id])
        }
    }

    /// 这个账号的云端整个清掉了：这场只停这一边（别的账号照常），之后也不会自动存上去这一边
    func excludeFromCloud(_ id: Int64, account: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_links SET excluded = 1, cloud_id = NULL, revision = NULL, dirty = 0, conflict = NULL, conflict_version = NULL,
                    audio_sha = NULL, audio_local = NULL WHERE meeting_id = ? AND account = ?
                """, arguments: [id, account])
        }
    }

    /// 这场在这个账号换一个新的云端 id（云端删掉后「留着（重新上传）」）：直接给新的，不沿用别的账号的
    /// （那个 id 在这一边是删掉的，沿用会一直冲突）
    func newCloudIdentity(_ id: Int64, account: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_links SET cloud_id = ?, revision = NULL, dirty = 1, conflict = NULL, conflict_version = NULL, audio_sha = NULL,
                    audio_local = NULL WHERE meeting_id = ? AND account = ?
                """, arguments: [UUID().uuidString.lowercased(), id, account])
        }
    }

    /// 录音还没下载的（新电脑、云端换了录音）
    func cloudAudioPending(_ account: String) throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT m.id FROM cloud_links l JOIN meetings m ON m.id = l.meeting_id
                WHERE l.account = ? AND l.excluded = 0 AND l.audio_local = ? ORDER BY m.meeting_date DESC
                """, arguments: [account, Self.cloudAudioPending])
        }
    }

    // MARK: 本机只留最近的录音（R152、design §127）

    /// 可以移走录音的会议：同步中的每个账号都已经有这台的这份录音（没有要上传的、云端有录音、记的签名都一样），
    /// 会议日期和最后一次用到录音都早于 cutoff。回传会议和记的签名；调用的人再比对文件的签名
    func offloadCandidates(before cutoff: Date) throws -> [(meeting: Meeting, signature: String)] {
        let date = DateText.string(cutoff), time = cutoff.ISO8601Format()
        return try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.*, MIN(l.audio_local) AS link_signature FROM meetings m
                JOIN cloud_links l ON l.meeting_id = m.id AND l.excluded = 0
                WHERE m.audio_file <> '' AND m.cloud_excluded = 0 AND m.meeting_date < ? AND COALESCE(m.audio_used_at, m.created_at) < ?
                GROUP BY m.id
                HAVING SUM(l.dirty <> 0) = 0 AND SUM(l.audio_sha IS NULL) = 0 AND SUM(l.audio_local IS NULL) = 0
                   AND MIN(l.audio_local) = MAX(l.audio_local) AND MIN(l.audio_local) NOT IN (?, ?)
                """, arguments: [date, time, Self.cloudAudioPending, Self.cloudAudioOffloaded]).map { (try Meeting(row: $0), $0["link_signature"]) }
        }
    }

    /// 移走这场的录音。audio_file 清空会被 trigger 标成要上传、换内容版本：
    /// 这是云端已经有的那份，不用再传，同 setCloudAudioFile 还原。这之间又改了、签名不对就不动，回传 false。
    /// removing：录音档，在同一个交易里删；删不掉（文件被锁住、没有权限）时整笔退回、丢错误，不会留下数据库没记的录音档（code review）
    func setCloudAudioOffloaded(_ id: Int64, signature: String, removing file: URL? = nil) throws -> Bool {
        try pool.write { db in
            let links = try Row.fetchAll(db, sql: "SELECT dirty, audio_sha, audio_local FROM cloud_links WHERE meeting_id = ? AND excluded = 0",
                                         arguments: [id])
            guard !links.isEmpty, links.allSatisfy({ ($0["dirty"] as Int) == 0 && ($0["audio_sha"] as String?) != nil
                                                      && ($0["audio_local"] as String?) == signature }) else { return false }
            let row = try Row.fetchOne(db, sql: "SELECT cloud_version, cloud_edited_at FROM meetings WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE meetings SET audio_file = '' WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE meetings SET cloud_version = ? WHERE id = ?", arguments: [row?["cloud_version"] as String?, id])
            try db.execute(sql: "UPDATE meetings SET cloud_edited_at = ? WHERE id = ?", arguments: [row?["cloud_edited_at"] as String?, id])
            try db.execute(sql: "UPDATE cloud_links SET dirty = 0, audio_local = ? WHERE meeting_id = ? AND excluded = 0",
                           arguments: [Self.cloudAudioOffloaded, id])
            if let file, FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return true
        }
    }

    /// 这场的录音只在云端（移走了，或等着下载）
    func audioInCloud(_ id: Int64) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM cloud_links WHERE meeting_id = ? AND excluded = 0 AND audio_local IN (?, ?))",
                              arguments: [id, Self.cloudAudioOffloaded, Self.cloudAudioPending]) ?? false
        }
    }

    /// 录音只在云端的会议（id、长度、声道）：省了多少空间、删除云端上的记录前列出来
    func offloadedMeetings(_ account: String? = nil) throws -> [(id: Int64, seconds: Int, channels: String)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, COALESCE(m.duration_seconds, 0) AS seconds, m.channels FROM meetings m
                WHERE EXISTS (SELECT 1 FROM cloud_links l WHERE l.meeting_id = m.id AND l.excluded = 0 AND l.audio_local = ?
                              AND (? IS NULL OR l.account = ?))
                """, arguments: [Self.cloudAudioOffloaded, account, account]).map { ($0["id"], $0["seconds"], $0["channels"]) }
        }
    }

    /// 要听了：移走的录音改成等着下载（背景下载会照「打开的那场先」拉回来）；回传有没有要下载的
    @discardableResult
    func requestCloudAudio(_ ids: [Int64]) throws -> Bool {
        guard !ids.isEmpty else { return false }
        return try pool.write { db in
            try db.execute(sql: "UPDATE cloud_links SET audio_local = ? WHERE audio_local = ? AND meeting_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",  // l10n-skip
                           arguments: StatementArguments([Self.cloudAudioPending, Self.cloudAudioOffloaded] + ids.map { $0 as DatabaseValueConvertible }))
            return db.changesCount > 0
        }
    }

    /// 这台用到这场的录音（播放、下载回来）：本机只留最近的录音从这时候算；一天最多写一次
    func touchAudio(_ id: Int64, now: Date = Date()) throws {
        let time = now.ISO8601Format(), dayAgo = now.addingTimeInterval(-86_400).ISO8601Format()
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET audio_used_at = ? WHERE id = ? AND (audio_used_at IS NULL OR audio_used_at < ?)",
                           arguments: [time, id, dayAgo])
        }
    }

    /// 这台永久删掉的（trigger 记的），要通知云端
    func cloudDeletes(_ account: String) throws -> [(cloudId: String, baseRevision: Int)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT cloud_id, base_revision FROM cloud_deletes WHERE account = ?", arguments: [account])
                .map { ($0["cloud_id"], $0["base_revision"]) }
        }
    }

    func removeCloudDelete(_ account: String, cloudId: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM cloud_deletes WHERE account = ? AND cloud_id = ?", arguments: [account, cloudId])
        }
    }

    // MARK: 文件夹

    struct CloudFolder: Equatable { var id: Int64; var name: String; var cloudId: String?; var parentId: Int64? = nil }

    /// 自己的文件夹（推上去的清单）：我加入的共用文件夹不算（别人的，由 GET shared 决定，design §126.2）
    func cloudFolders() throws -> [CloudFolder] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, cloud_id, parent_id FROM folders WHERE shared <> 2 ORDER BY id")
                .map { CloudFolder(id: $0["id"], name: $0["name"], cloudId: $0["cloud_id"], parentId: $0["parent_id"]) }
        }
    }

    /// 推上去的文件夹清单（design §117.1、§128.4）：自己的文件夹，还没有云端 id 的先给一个（上层也要有 id）；
    /// parent 是上层的云端 id，第一层写 ""。顺序：synced（上一次同步的清单）里有的照它的顺序，新的接在后面照 id——
    /// 每台的 id 顺序不同（拉到时上层先建），照 id 排的话两台会一直互相推
    func cloudFolderList(synced: [RecordFolder] = []) throws -> [RecordFolder] {
        var folders = try cloudFolders()
        for i in folders.indices where folders[i].cloudId == nil {
            let cloudId = UUID().uuidString.lowercased()
            try setFolderCloudId(folders[i].id, cloudId)
            folders[i].cloudId = cloudId
        }
        let known = Dictionary(synced.map { ($0.id, $0.order) }, uniquingKeysWith: { first, _ in first })
        folders.sort { a, b in
            let x = known[a.cloudId!] ?? .max, y = known[b.cloudId!] ?? .max
            return x != y ? x < y : a.id < b.id
        }
        let cloudIds = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.cloudId!) })
        return folders.enumerated().map { order, folder in
            RecordFolder(id: folder.cloudId!, name: folder.name, order: order, parent: folder.parentId.flatMap { cloudIds[$0] } ?? "")
        }
    }

    /// 套用拉到的文件夹清单（design §117.3、§126.2、§128.4）。previous：上一次同步的清单里的 id（上次有、这次没有＝别台删掉的）
    /// - 新的：照 parent 建在对的上层（上层先建；parent 指到清单里没有的 id、没有这个字段的是第一层）
    /// - 已经有的：名称照清单（同一层撞名、有子文件夹不能合并的先不改）；有 parent 字段、跟本机不同时移过去
    ///   （规则不允许的不动，下一轮推的时候照本机的覆盖）；没有 parent 字段＝旧版的拾音推的，本机的层次不动
    /// - 共用文件夹的名称、位置照 GET shared，不动
    /// - 别台删掉的：这台也删（会议留着、移出文件夹）；子文件夹还在清单里的（旧版的拾音只删了上层）先移到上一层，不跟着删
    func applyCloudFolders(_ list: [RecordFolder], previous: Set<String>) throws {
        let remoteIds = Set(list.map(\.id))
        let byCloudId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 清单里的深度（绕圈的停在绕回来的地方）：上层先处理
        func remoteDepth(_ folder: RecordFolder) -> Int {
            var depth = 0
            var seen: Set<String> = [folder.id]
            var current = folder.parent
            while let parent = current, !parent.isEmpty, let next = byCloudId[parent], seen.insert(parent).inserted {
                depth += 1
                current = next.parent
            }
            return depth
        }
        let ordered = list.enumerated().map { (depth: remoteDepth($0.element), index: $0.offset, folder: $0.element) }
            .sorted { ($0.depth, $0.index) < ($1.depth, $1.index) }.map(\.folder)
        for folder in ordered {
            // 清单要的上层：nil 是没有这个字段（不动层次），.some(nil) 是第一层
            var wanted: Int64?? = nil
            if let parent = folder.parent {
                wanted = .some(parent.isEmpty || byCloudId[parent] == nil || parent == folder.id ? nil : try folderId(cloudId: parent))
            }
            if let local = try folderId(cloudId: folder.id) {
                guard try !folderIsShared(local) else { continue }
                if let wanted, try folderTree().parent(local) != wanted {
                    do { try moveFolder(local, parent: wanted) } catch is FolderError {}
                }
                if try folderName(local) != folder.name {
                    do { try renameFolder(local, to: folder.name) } catch is FolderError {}
                }
            } else {
                // 同名的是我加入的共用文件夹时不并进去（design §126.2）；上层放不下（第三层、共用的）时放第一层
                let local: Int64
                do { local = try createOwnFolder(folder.name, parent: wanted ?? nil) } catch is FolderError { local = try createOwnFolder(folder.name) }
                if try folderCloudId(local) == nil { try setFolderCloudId(local, folder.id) }
            }
        }
        // 别台删掉的文件夹：这台也删。共用的不删：还在共用就是 GET shared 说的（被移除、停止共用的这一轮已经变回一般的）
        for gone in previous.subtracting(remoteIds) {
            guard let local = try folderId(cloudId: gone), try !folderIsShared(local) else { continue }
            let tree = try folderTree()
            for child in tree.childIds(local) {
                guard let cloudId = tree.folder(child)?.cloudId, remoteIds.contains(cloudId) else { continue }
                do { try moveFolder(child, parent: tree.parent(local)) } catch is FolderError { try? moveFolder(child, parent: nil) }
            }
            try deleteFolder(local)
        }
    }

    /// 这个文件夹是不是共用的（拉到别台删掉的文件夹时，共用的不删：由 GET shared 决定）
    func folderIsShared(_ id: Int64) throws -> Bool {
        try pool.read { db in try Bool.fetchOne(db, sql: "SELECT shared <> 0 FROM folders WHERE id = ?", arguments: [id]) ?? false }
    }

    func setFolderCloudId(_ id: Int64, _ cloudId: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE folders SET cloud_id = ? WHERE id = ?", arguments: [cloudId, id]) }
    }

    func folderId(cloudId: String) throws -> Int64? {
        try pool.read { db in try Int64.fetchOne(db, sql: "SELECT id FROM folders WHERE cloud_id = ?", arguments: [cloudId]) }
    }

    func folderCloudId(_ id: Int64?) throws -> String? {
        guard let id else { return nil }
        return try pool.read { db in try String.fetchOne(db, sql: "SELECT cloud_id FROM folders WHERE id = ?", arguments: [id]) }
    }

    /// 套用云端的版本时：会议的文件夹直接设（不算用户决定的，trigger 照样会标，套用完再清）
    func setFolderForSync(_ id: Int64, folderId: Int64?) throws {
        try pool.write { db in try db.execute(sql: "UPDATE meetings SET folder_id = ? WHERE id = ?", arguments: [folderId, id]) }
    }

    /// 套用云端的版本时：垃圾桶的状态
    func setTrashedForSync(_ id: Int64, deletedAt: String?) throws {
        try pool.write { db in try db.execute(sql: "UPDATE meetings SET deleted_at = ? WHERE id = ?", arguments: [deletedAt, id]) }
    }
}
