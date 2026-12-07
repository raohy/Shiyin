import Foundation
import GRDB

/// 共用文件夹的本机资料（R151、design §126.2）：`folders.shared`（0 一般、1 我建立的、2 我加入的）、`shared_others`（同事放的场数）。
/// 共用文件夹的 id 就是文件夹的云端 id（`folders.cloud_id`）。我加入的（2）不进自己的文件夹清单（`cloudFolders`），由 GET shared 决定
extension AppDatabase {
    /// GET shared 的一笔，套用到本机要的部分
    struct SharedFolderState: Equatable {
        var cloudId: String
        var name: String
        var isOwner: Bool
        var others: Int
        /// 名称被这台别的文件夹用掉时改用的（「项目（王小明）」）
        var fallbackName: String
    }

    /// 套用的结果
    struct SharedFolderChanges: Equatable {
        /// 不再共用的（被移除、停止共用、别台停止的）：原本的名称；通知一次
        var stopped: [String] = []
        /// 这一轮新加入的（这台第一次看到）
        var joined: [String] = []
        /// 有改到文件夹（画面要重读）
        var changed = false
    }

    /// 套用 GET shared（design §126.2），同一个交易：
    /// - 本机没有的：建一个文件夹（云端 id 是那个 uuid、shared 照 role、名称用服务器的；被别的文件夹用掉时用 fallbackName）
    /// - 已经有的：shared 照 role（管理者改建立的人时 1、2 互换）、同事放的场数、名称照服务器的
    ///   （改名都先送到服务器、成功才改这台，服务器的名称就是最新的）
    /// - 本机是共用的、服务器上没有了：变回一般的文件夹（里面自己的会议留着）
    /// - 本机一般的文件夹变成共用的（又被加回来、别台共用了）：里面已经同步过的会议在这个账号标成要上传，
    ///   带 sharedFolder 再推一次（服务器上那几场是移出共用时清掉的；内容一样，服务器不用再收档）
    /// 名称直接改那一列，不跟同名的合并（共用文件夹不能被合并掉）
    func applySharedFolders(_ remote: [SharedFolderState], account: String? = nil) throws -> SharedFolderChanges {
        try pool.write { db in
            var changes = SharedFolderChanges()
            for folder in remote {
                let role = folder.isOwner ? 1 : 2
                if let row = try Row.fetchOne(db, sql: "SELECT id, name, shared, shared_others, parent_id FROM folders WHERE cloud_id = ?",
                                              arguments: [folder.cloudId]) {
                    let id: Int64 = row["id"]
                    if (row["shared"] as Int) != role || (row["shared_others"] as Int) != folder.others {
                        try db.execute(sql: "UPDATE folders SET shared = ?, shared_others = ? WHERE id = ?", arguments: [role, folder.others, id])
                        changes.changed = true
                    }
                    if (row["shared"] as Int) == 0, let account { try Self.markFolderMeetingsForPush(db, folderId: id, account: account) }
                    // 共用文件夹只能在第一层（R153.7）：这台刚好是子文件夹时（同步还没跟上）移到第一层，名字照第一层的检查
                    let wanted = try Self.sharedFolderName(db, folder, excluding: id)
                    if wanted != (row["name"] as String) || (row["parent_id"] as Int64?) != nil {
                        try db.execute(sql: "UPDATE folders SET name = ?, parent_id = NULL WHERE id = ?", arguments: [wanted, id])
                        changes.changed = true
                    }
                    // 共用文件夹里不分层（R153.7）：这台在里面建了子文件夹（别台共用出去时还没同步过来）的，子文件夹连同里面的移到第一层，
                    // 名字在第一层撞到的加数字；里面的会议是自己的、不跟着共用
                    for child in try Row.fetchAll(db, sql: "SELECT id, name FROM folders WHERE parent_id = ? ORDER BY id", arguments: [id]) {
                        let name: String = child["name"]
                        var free = name, n = 2
                        while try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM folders WHERE parent_id IS NULL AND name = ?)", arguments: [free]) == true {
                            free = "\(name) \(n)"
                            n += 1
                        }
                        try db.execute(sql: "UPDATE folders SET name = ?, parent_id = NULL WHERE id = ?", arguments: [free, child["id"] as Int64])
                        changes.changed = true
                    }
                } else {
                    let name = try Self.sharedFolderName(db, folder, excluding: nil)
                    try db.execute(sql: "INSERT INTO folders (name, created_at, cloud_id, shared, shared_others) VALUES (?, ?, ?, ?, ?)",
                                   arguments: [name, Clock.now(), folder.cloudId, role, folder.others])
                    changes.changed = true
                    if !folder.isOwner { changes.joined.append(name) }
                }
            }
            let ids = Set(remote.map(\.cloudId))
            for row in try Row.fetchAll(db, sql: "SELECT id, name, cloud_id FROM folders WHERE shared <> 0") where !ids.contains(row["cloud_id"] as String? ?? "") {
                try db.execute(sql: "UPDATE folders SET shared = 0, shared_others = 0 WHERE id = ?", arguments: [row["id"] as Int64])
                changes.stopped.append(row["name"])
                changes.changed = true
            }
            return changes
        }
    }

    /// 我加入的文件夹在这台的名称：服务器的名称，被第一层别的文件夹用掉时用 fallbackName，再不行加数字
    /// （共用文件夹一律在第一层，名字只要第一层里不重复，design §128）
    nonisolated private static func sharedFolderName(_ db: Database, _ folder: SharedFolderState, excluding id: Int64?) throws -> String {
        func taken(_ name: String) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM folders WHERE parent_id IS NULL AND name = ? AND id IS NOT ?)",
                              arguments: [name, id]) ?? false
        }
        if try !taken(folder.name) { return folder.name }
        if try !taken(folder.fallbackName) { return folder.fallbackName }
        var n = 2
        while try taken("\(folder.fallbackName) \(n)") { n += 1 }
        return "\(folder.fallbackName) \(n)"
    }

    /// 云端记录拉到自己的文件夹、要建一个（design §117.3、§126.2、§128.4）：见 ownFolderId
    func createOwnFolder(_ name: String, parent: Int64? = nil) throws -> Int64 {
        try pool.write { db in try Self.ownFolderId(db, name, parent: parent) }
    }

    /// 自己的文件夹（云端记录拉到的、封包导入的，design §126.2、§128.4）：建在 parent 底下（nil 是第一层），同一层同名的一般文件夹就用那个。
    /// 同名的是共用文件夹（只会在第一层）时不并进去，不然自己的会议没经过确认就变成同事看得到：
    /// 我加入的那个先换一个名字（下一轮 GET shared 照 fallbackName 改）再建自己的；我共用出去的那个名字不动，自己的改用「名字 2」
    nonisolated static func ownFolderId(_ db: Database, _ name: String, parent: Int64?) throws -> Int64 {
        guard let row = try Row.fetchOne(db, sql: "SELECT id, shared FROM folders WHERE COALESCE(parent_id, 0) = ? AND name = ?",
                                         arguments: [parent ?? 0, name]) else {
            return try folderId(db, creating: name, parent: parent)
        }
        let shared: Int = row["shared"]
        guard shared != 0 else { return row["id"] }
        var n = 2
        if shared == 1 {
            // 「名字 2」已经是自己的（上一次导入建的）就用那个，是共用文件夹才往下数
            while try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM folders WHERE parent_id IS NULL AND name = ? AND shared <> 0)",
                                    arguments: ["\(name) \(n)"]) == true {
                n += 1
            }
            return try folderId(db, creating: "\(name) \(n)", parent: parent)
        }
        while try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM folders WHERE parent_id IS NULL AND name = ?)", arguments: ["\(name) \(n)"]) == true {
            n += 1
        }
        try db.execute(sql: "UPDATE folders SET name = ? WHERE id = ?", arguments: ["\(name) \(n)", row["id"] as Int64])
        return try folderId(db, creating: name, parent: parent)
    }

    /// 文件夹变成共用（我建立的）：设 shared = 1（还没有云端 id 的先给一个），里面已经同步过的会议在这个账号标成要上传，
    /// 重新推一次带 sharedFolder（design §126.2）。回传云端 id
    @discardableResult
    func markFolderShared(_ id: Int64, account: String?) throws -> String {
        try pool.write { db in
            var current = try String.fetchOne(db, sql: "SELECT cloud_id FROM folders WHERE id = ?", arguments: [id])
            if current == nil {
                current = UUID().uuidString.lowercased()
                try db.execute(sql: "UPDATE folders SET cloud_id = ? WHERE id = ?", arguments: [current, id])
            }
            try db.execute(sql: "UPDATE folders SET shared = 1 WHERE id = ?", arguments: [id])
            if let account { try Self.markFolderMeetingsForPush(db, folderId: id, account: account) }
            return current!
        }
    }

    /// 文件夹里已经同步过的会议在这个账号标成要上传（带 sharedFolder 重推）；内容版本不换
    nonisolated private static func markFolderMeetingsForPush(_ db: Database, folderId: Int64, account: String) throws {
        try db.execute(sql: """
            UPDATE cloud_links SET dirty = 1 WHERE account = ? AND excluded = 0 AND dirty = 0
              AND meeting_id IN (SELECT id FROM meetings WHERE folder_id = ?)
            """, arguments: [account, folderId])
    }

    /// 换一个新的云端 id：共用时服务器说这个 id 是别人的共用文件夹（以前加入的，离开、被移除之后留在这台的同名文件夹沿用了那个 id，
    /// design §126.2）。回传新的 id
    func renewFolderCloudId(_ id: Int64) throws -> String {
        let cloudId = UUID().uuidString.lowercased()
        try pool.write { db in try db.execute(sql: "UPDATE folders SET cloud_id = ? WHERE id = ?", arguments: [cloudId, id]) }
        return cloudId
    }

    /// 这台还没有云端 id 的文件夹先给一个（共用要用它当共用文件夹的 id）
    func ensureFolderCloudId(_ id: Int64) throws -> String {
        try pool.write { db in
            if let current = try String.fetchOne(db, sql: "SELECT cloud_id FROM folders WHERE id = ?", arguments: [id]) { return current }
            let cloudId = UUID().uuidString.lowercased()
            try db.execute(sql: "UPDATE folders SET cloud_id = ? WHERE id = ?", arguments: [cloudId, id])
            return cloudId
        }
    }

    /// 停止共用、离开、被移除：变回一般的文件夹（里面自己的会议留着）
    func markFolderNotShared(_ id: Int64) throws {
        try pool.write { db in try db.execute(sql: "UPDATE folders SET shared = 0, shared_others = 0 WHERE id = ?", arguments: [id]) }
    }

    /// 这场会议上传时要带的 sharedFolder：所在的文件夹是共用的才有（design §126.1）
    func sharedFolderCloudId(_ folderId: Int64?) throws -> String? {
        guard let folderId else { return nil }
        return try pool.read { db in
            try String.fetchOne(db, sql: "SELECT cloud_id FROM folders WHERE id = ? AND shared <> 0", arguments: [folderId])
        }
    }

    /// 本机的文件夹名称改了（我建立的共用文件夹送 PATCH 成功之后）：直接改那一列，不合并
    func setFolderName(_ id: Int64, _ name: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE folders SET name = ? WHERE id = ?", arguments: [name, id]) }
    }
}
