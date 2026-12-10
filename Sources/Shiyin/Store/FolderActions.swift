import AppKit
import Foundation
import GRDB
import os

/// 文件夹的操作（R9.2、R153；AppModel 照功能分档，2026-12-01。条件、自动加入在 OrganizeActions.swift，层次的规则在 FolderTree）
extension AppModel {
    // MARK: 文件夹（R9.2）

    /// 现有的文件夹（文件夹表里的每一个，R104 的空文件夹也在）和各自的场数（只算直接放在这一层的，不含垃圾桶），
    /// 照完整路径排序（子文件夹接在上层后面，R153.6）
    var folders: [(id: Int64, name: String, count: Int)] {
        let counts = Dictionary(grouping: meetings.compactMap(\.meeting.folderId), by: { $0 }).mapValues(\.count)
        return folderTree.sortedByPath().compactMap { id in folderTree.folder(id).map { (id: id, name: $0.name, count: counts[id] ?? 0) } }
    }

    /// 文件夹的名字（R118：只用来显示）；nil、找不到是空字符串
    func folderName(_ id: Int64?) -> String {
        guard let id else { return "" }
        return folderTree.folder(id)?.name ?? ""
    }

    /// 完整路径「产品 / 客户 / 2026-12」（R153.6）：说明、依文件夹分组的组名、会议页的文件夹；nil、找不到是空字符串
    func folderPathText(_ id: Int64?) -> String { folderTree.pathText(id) }

    /// 第一层是 0（缩进用）
    func folderIndent(_ id: Int64) -> Int { folderTree.depth(id) - 1 }

    /// 看某个文件夹时包含的范围：自己和所有子孙（R153.3）
    func folderScope(_ id: Int64) -> Set<Int64> { folderTree.subtree(id) }

    /// 新会议要放进的文件夹：正在看某个文件夹时就放那里（文件拖到文件夹上是 importFolderOverride，照拖的地方）。
    /// 看着共用文件夹时不放：放进去同事就看得到，要自己移进去、经过移进共用文件夹的说明（R151.2，2026-12-07 code review 后用户选的）
    var currentFolder: Int64? {
        if let importFolderOverride { return importFolderOverride }
        guard !showTrash, let folderFilter, folderSharing(folderFilter) == 0 else { return nil }
        return folderFilter
    }

    func moveToFolder(_ id: Int64, folderId: Int64?) { moveToFolder([id], folderId: folderId) }

    /// 建一个空的文件夹（R104，「文件夹」标题的「+」、⇧⌘N；R153.1 的「添加子文件夹…」带 parent）；回传新文件夹的 id。
    /// 同一层已经有这个名字、上层不能再分层（第三层、共用文件夹）时不建
    @discardableResult
    func createFolder(_ name: String, parent: Int64? = nil) -> Int64? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, folderTree.sibling(named: name, parent: parent) == nil, folderTree.canCreate(under: parent) else { return nil }
        var id: Int64?
        guard perform(.all, { id = try db.createFolder(name, parent: parent) }) else { return nil }
        noticeMessage = String(localized: "已建立文件夹「\(folderPathText(id))」")
        if let parent { setRow(Self.folderKey(parent), expanded: true) }
        return id
    }

    /// 「新文件夹…」建好后把会议移进去（R102）：建在第一层，同名的就用那个
    func moveToNewFolder(_ ids: [Int64], name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var id: Int64?
        perform { id = try db.createFolder(name) }
        if let id { moveToFolder(ids, folderId: id) }
    }

    /// 移到文件夹（R9.2）；folderId 是 nil 时移出文件夹。多选时一起移（R88），已经在那里的跳过。
    /// 移进共用文件夹、同事还看不到（云端记录没打开、这场不同步）时先说明（design §126.2），checkShared 是 false 时不问
    func moveToFolder(_ ids: [Int64], folderId: Int64?, checkShared: Bool = true) {
        let name = folderPathText(folderId)
        let targets = ids.filter { (try? db.meeting($0))?.folderId != folderId }
        if checkShared, !targets.isEmpty, sharedMoveNeedsCloud(targets, folderId: folderId), let folderId {
            sharedMovePrompt = SharedMovePrompt(ids: targets, folderId: folderId)
            return
        }
        if targets.isEmpty {
            if ids.count == 1 {
                noticeMessage = name.isEmpty ? String(localized: "这场会议没有在任何文件夹里") : String(localized: "这场会议已经在「\(name)」")
            } else {
                noticeMessage = name.isEmpty ? String(localized: "这些会议都没有在文件夹里") : String(localized: "这些会议都已经在「\(name)」")
            }
            return
        }
        guard perform(.all, { try db.setFolder(targets, folderId: folderId) }) else { return }
        if targets.count == 1 {
            noticeMessage = name.isEmpty ? String(localized: "已移出文件夹") : String(localized: "已移到「\(name)」")
        } else {
            noticeMessage = name.isEmpty ? String(localized: "已把 \(targets.count) 场会议移出文件夹") : String(localized: "已把 \(targets.count) 场会议移到「\(name)」")
        }
    }

    /// 这几场会议所在的文件夹：都一样时是 `.same(文件夹 id，nil 是都不在文件夹)`，不一样时是 `.mixed`
    func commonFolder(_ ids: [Int64]) -> CommonFolder {
        let folders = Set((showTrash ? trash : meetings).filter { ids.contains($0.id) }.map(\.meeting.folderId))
        return folders.count == 1 ? .same(folders.first!) : .mixed
    }

    /// 重命名（R118：只改文件夹那一笔）；改成同一层已经有的名字时合并进那一个（design §92.2），有子文件夹的不合并（R153.2）。
    /// 共用文件夹：我建立的先改服务器的名称、不合并；我加入的不能改（design §126.2）
    func renameFolder(_ id: Int64, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != folderName(id) else { return }
        switch folderSharing(id) {
        case 1: return renameSharedFolder(id, to: name)
        case 2: return
        default: break
        }
        let wasFiltering = folderFilter == id
        var kept = id
        perform { kept = try db.renameFolder(id, to: name) }
        guard kept != id else { return }
        // 合并：看的是原本那个时换成留下的那个；侧栏拿掉原本那个（留下的那个照旧的位置）
        if wasFiltering { folderFilter = kept }
        setRow(Self.folderKey(id), expanded: false)
        sidebarOrder.removeAll { $0 == Self.folderKey(id) }
    }

    /// 删除文件夹（R153.5）：子文件夹一起删，所有层的会议留着、移回「不在文件夹」，条件一起删
    func deleteFolder(_ id: Int64) {
        var removed: [Int64] = [id]
        perform { removed = try db.deleteFolder(id) }
        let keys = Set(removed.map(Self.folderKey))
        if let folderFilter, removed.contains(folderFilter) { self.folderFilter = nil }
        for key in keys { setRow(key, expanded: false) }
        sidebarOrder.removeAll { keys.contains($0) }
    }

    // MARK: 子文件夹（R153、design §128）

    /// 「添加子文件夹…」：一般的文件夹、不是第三层（共用文件夹没有）
    func canAddSubfolder(_ id: Int64) -> Bool { folderTree.canCreate(under: id) }

    /// 「共用…」：第一层、里面没有子文件夹（R153.7）
    func canShareFolder(_ id: Int64) -> Bool { folderTree.canShare(id) }

    /// 不能共用的说明（滑过「共用…」看）
    nonisolated static var cannotShareSubfolderText: String { String(localized: "子文件夹、有子文件夹的文件夹不能共用") }

    /// 移动文件夹（R153.4）：parent 是 nil 时回到第一层。不行的（界面不列或禁用）说明原因、不做
    func moveFolder(_ id: Int64, parent: Int64?) {
        if let problem = folderTree.moveProblem(id, to: parent) {
            errorMessage = AppDatabase.FolderError(problem).localizedDescription
            return
        }
        guard folderTree.parent(id) != parent else { return }
        guard perform(.all, { try db.moveFolder(id, parent: parent) }) else { return }
        if let parent { setRow(Self.folderKey(parent), expanded: true) }
        noticeMessage = parent == nil ? String(localized: "已把「\(folderName(id))」移到第一层")
                                      : String(localized: "已把「\(folderName(id))」移到「\(folderPathText(parent))」")
    }

    /// 「移到…」的位置（R153.4、design §128.3）：「第一层」和照路径顺序的文件夹（缩进）；放不进去的（放完超过三层、那一层有同名的）
    /// 禁用、说明原因，自己、自己的子孙、共用文件夹、第三层不列；现在的位置打勾禁用（规则在 FolderTree.moveTargets）
    func folderMoveTargets(_ id: Int64) -> [FolderTree.MoveTarget] { folderTree.moveTargets(id) }
}
