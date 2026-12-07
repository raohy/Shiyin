import Foundation
import GRDB

/// 文件夹（R9.2、R104、R118、R153；design §92、§128）：名字只在同一层里不重复，最多三层。
/// 层次的规则在 FolderTree（纯逻辑），这里在同一个交易里读整份文件夹再检查（文件夹不多）
extension AppDatabase {
    /// 第一层是 1，最多 3（design §128.2）
    static let maxFolderDepth = FolderTree.maxDepth

    /// 文件夹的操作不行的原因（界面不给这些选项；数据库这一层也挡）
    enum FolderError: LocalizedError, Equatable {
        case notFound
        /// 上层已经是第三层、放完超过三层
        case tooDeep
        /// 上层是共用文件夹、自己是共用文件夹（共用文件夹只能在第一层、里面不分层，R153.7）
        case shared
        /// 放进自己或自己的子文件夹
        case intoItself
        /// 新的那一层已经有同名的（移动不合并）
        case nameTaken(String)
        /// 改名撞到同一层的文件夹，两个里面任一个有子文件夹（R153.2）
        case cannotMerge(String)

        init(_ problem: FolderTree.MoveProblem) {
            switch problem {
            case .intoItself: self = .intoItself
            case .tooDeep: self = .tooDeep
            case .nameTaken(let name): self = .nameTaken(name)
            case .shared: self = .shared
            case .notFound: self = .notFound
            }
        }

        var errorDescription: String? {
            switch self {
            case .notFound: return String(localized: "找不到这个文件夹")
            case .tooDeep: return String(localized: "文件夹最多三层")
            case .shared: return String(localized: "共用文件夹只能在第一层，里面不能有子文件夹")
            case .intoItself: return String(localized: "不能放进自己或自己的子文件夹")
            case .nameTaken(let name): return String(localized: "那里已经有「\(name)」")
            case .cannotMerge(let name): return String(localized: "已经有「\(name)」。有子文件夹的文件夹不能合并，换一个名字。")
            }
        }
    }

    /// 整份文件夹的层次（在交易里读）
    nonisolated static func folderTree(_ db: Database) throws -> FolderTree {
        FolderTree(try Folder.fetchAll(db))
    }

    func folderTree() throws -> FolderTree {
        try pool.read { db in try Self.folderTree(db) }
    }

    /// 建一个文件夹（R104、R153.1）：同一层已经有这个名字就回传那一个的 id。
    /// parent 是第三层、共用文件夹时不能建（丢 FolderError）
    @discardableResult
    func createFolder(_ name: String, parent: Int64? = nil) throws -> Int64 {
        try pool.write { db in try Self.folderId(db, creating: name, parent: parent) }
    }

    nonisolated static func folderId(_ db: Database, creating name: String, parent: Int64? = nil) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM folders WHERE COALESCE(parent_id, 0) = ? AND name = ?", arguments: [parent ?? 0, name]) {
            return id
        }
        if let parent {
            let tree = try folderTree(db)
            guard let folder = tree.folder(parent) else { throw FolderError.notFound }
            guard folder.shared == 0 else { throw FolderError.shared }
            guard tree.depth(parent) < maxFolderDepth else { throw FolderError.tooDeep }
        }
        try db.execute(sql: "INSERT INTO folders (name, created_at, parent_id) VALUES (?, ?, ?)", arguments: [name, Clock.now(), parent])
        return db.lastInsertedRowID
    }

    /// 照路径一层一层找、没有就建（封包导入，R153.8、design §128.4）：每一层照「同一层同名就用那个」，同名的是共用文件夹时不放进去
    /// （ownFolderId：封包不能不经确认就把会议放进共用文件夹）；超过三层的放在第三层。空的路径是 nil
    func folderId(creatingPath path: [String]) throws -> Int64? {
        let names = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return nil }
        return try pool.write { db in
            var parent: Int64?
            for name in names.prefix(Self.maxFolderDepth) {
                parent = try Self.ownFolderId(db, name, parent: parent)
            }
            return parent
        }
    }

    /// 文件夹的名字（MCP、背景工作用；画面用 AppModel.folderName）；nil、找不到时 nil
    func folderName(_ id: Int64?) throws -> String? {
        guard let id else { return nil }
        return try pool.read { db in try String.fetchOne(db, sql: "SELECT name FROM folders WHERE id = ?", arguments: [id]) }
    }

    /// 名称数组：第一层到这一层（design §128.2）；nil、找不到是空的
    func folderPath(_ id: Int64?) throws -> [String] {
        guard id != nil else { return [] }
        return try folderTree().path(id)
    }

    /// 所有子孙（不含自己）
    func folderDescendants(_ id: Int64) throws -> [Int64] { try folderTree().descendants(id) }

    /// 第一层是 1
    func folderDepth(_ id: Int64) throws -> Int { try folderTree().depth(id) }

    /// 子树的高度（自己算 1）
    func folderHeight(_ id: Int64) throws -> Int { try folderTree().height(id) }

    /// 所有文件夹（会议都移走了也还在，R104）
    func folders() throws -> [Folder] {
        try pool.read { db in try Folder.order(Column("id")).fetchAll(db) }
    }

    /// 移动文件夹（R153.4、design §128.2）：parent 是 nil 时回到第一层。不改名、不改会议。
    /// 放进自己或子孙、放完超过三层、新的那一层已经有同名的、共用文件夹，丢 FolderError
    func moveFolder(_ id: Int64, parent: Int64?) throws {
        try pool.write { db in
            let tree = try Self.folderTree(db)
            if let problem = tree.moveProblem(id, to: parent) { throw FolderError(problem) }
            guard tree.parent(id) != parent else { return }
            try db.execute(sql: "UPDATE folders SET parent_id = ? WHERE id = ?", arguments: [parent, id])
        }
    }

    /// 重命名（design §92.2、§128.2）：跟同一层的文件夹同名时合并进那一个（会议移过去；那一个没有条件就带过去，有就用它的），
    /// 回传最后留下的文件夹 id。两个里面任一个有子文件夹时不合并，丢 FolderError.cannotMerge；
    /// 同名的是共用文件夹时不合并（自己的会议会变成同事看得到；界面先挡了，这里挡云端记录拉到的别台改名，design §126.2），丢 FolderError.nameTaken
    @discardableResult
    func renameFolder(_ id: Int64, to name: String) throws -> Int64 {
        guard !name.isEmpty else { return id }
        return try pool.write { db in
            let parent = try Int64.fetchOne(db, sql: "SELECT parent_id FROM folders WHERE id = ?", arguments: [id])
            guard let target = try Int64.fetchOne(db, sql: "SELECT id FROM folders WHERE COALESCE(parent_id, 0) = ? AND name = ? AND id <> ?",
                                                  arguments: [parent ?? 0, name, id]) else {
                try db.execute(sql: "UPDATE folders SET name = ? WHERE id = ?", arguments: [name, id])
                return id
            }
            if try Int.fetchOne(db, sql: "SELECT shared FROM folders WHERE id = ?", arguments: [target]) != 0 {
                throw FolderError.nameTaken(name)
            }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM folders WHERE parent_id IN (?, ?))", arguments: [id, target]) == true {
                throw FolderError.cannotMerge(name)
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

    /// 删除文件夹（R153.5）：子孙跟着删，所有层的会议留着、移回「不在文件夹」（垃圾桶里的也是），条件一起删。
    /// 回传删掉的文件夹 id（自己在最前面，再来是子孙）
    @discardableResult
    func deleteFolder(_ id: Int64) throws -> [Int64] {
        try pool.write { db in
            let ids = [id] + (try Self.folderTree(db).descendants(id))
            for folder in ids {
                try db.execute(sql: "UPDATE meetings SET folder_id = NULL, updated_at = ? WHERE folder_id = ?", arguments: [Clock.now(), folder])
            }
            // 子孙照 parent_id 的 ON DELETE CASCADE 也会删，这里直接全部删（不靠外键有没有开）
            for folder in ids.reversed() {
                try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [folder])
            }
            return ids
        }
    }
}
