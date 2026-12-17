import Foundation

/// 重命名的弹窗要改的东西（R102、design §76）
enum RenameTarget: Identifiable, Equatable {
    case meeting(Int64)
    case folder(Int64)
    /// 新文件夹：建立后把这几场会议移进去
    case newFolder([Int64])
    /// 添加子文件夹（R153.1）：放在这个文件夹里
    case newSubfolder(Int64)
    case person(Int64)
    case bookmark(Int64)
    /// 词汇表的群组（design §100.3）；新群组建立后把这几个词加进去（空的就是只建群组）
    case glossaryGroup(Int64)
    case newGlossaryGroup([Int64])

    var id: String { "\(self)" }
}

extension AppModel {
    /// 弹窗打开时输入框里的字
    func currentName(for target: RenameTarget) -> String {
        switch target {
        case .meeting(let id):
            guard let meeting = (meetings + trash).first(where: { $0.id == id })?.meeting ?? (try? db.meeting(id)) else { return "" }
            return meeting.title.isEmpty ? meeting.displayTitle : meeting.title
        case .folder(let id): return folderName(id)
        case .newFolder, .newSubfolder: return ""
        case .person(let id):
            // 人物总览只在打开过人物列表后才有；没有时从数据库读
            return peopleOverview.first { $0.id == id }?.name ?? ((try? db.peopleSummaries()) ?? people).first { $0.id == id }?.name ?? ""
        case .bookmark(let id): return detail?.bookmarks.first { $0.id == id }?.label ?? ""
        case .glossaryGroup(let id): return glossaryGroupName(id) ?? ""
        case .newGlossaryGroup: return ""
        }
    }

    /// 改成这个名字会跟别的东西合并时，那个东西的名字（文件夹同名、人物同名大小写不分）
    func renameConflict(for target: RenameTarget, name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        switch target {
        // 名字只要同一层里不重复（R153.2）
        case .folder(let id):
            guard folderTree.folder(id) != nil else { return nil }
            return folderTree.sibling(named: name, parent: folderTree.parent(id), excluding: id) != nil ? name : nil
        case .newFolder:
            return folderTree.sibling(named: name, parent: nil) != nil ? name : nil
        case .newSubfolder(let parent):
            return folderTree.sibling(named: name, parent: parent) != nil ? name : nil
        case .glossaryGroup(let id):
            return glossaryGroups.first { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }?.name
        case .newGlossaryGroup:
            return glossaryGroups.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.name
        case .person(let id):
            let all = peopleOverview.isEmpty ? ((try? db.peopleSummaries()) ?? people).map { ($0.id, $0.name) } : peopleOverview.map { ($0.id, $0.name) }
            return all.first { $0.0 != id && $0.1.caseInsensitiveCompare(name) == .orderedSame }?.1
        default:
            return nil
        }
    }

    /// 不能用这个名字的原因（共用文件夹不能跟别的文件夹合并，design §126.2；有子文件夹的不能合并，R153.2）；可以的是 nil
    func renameBlocked(for target: RenameTarget, name: String) -> String? {
        guard case .folder(let id) = target, let other = renameConflict(for: target, name: name),
              let otherId = folderTree.sibling(named: other, parent: folderTree.parent(id), excluding: id) else { return nil }
        if folderSharing(id) != 0 || folderSharing(otherId) != 0 {
            return String(localized: "已经有「\(other)」。共用文件夹不能跟别的文件夹合并，换一个名字。")
        }
        if folderTree.hasChildren(id) || folderTree.hasChildren(otherId) {
            return AppDatabase.FolderError.cannotMerge(other).localizedDescription
        }
        return nil
    }

    /// 弹窗按「保存」（或「建立并移入」）
    func commitRename(_ target: RenameTarget, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switch target {
        case .meeting(let id):
            guard let meeting = try? db.meeting(id), name != currentName(for: target) else { return }
            let saved = perform(.all) { try db.updateInfo(id, title: name, date: meeting.meetingDate, participants: meeting.participants) }
            // 旧的标题用存的 title：还没有标题时显示的是文件名，第一次取名不建议（R163.3）
            if saved, !meeting.title.isEmpty { offerTermFix(meetingId: id, old: meeting.title, new: name) }   // R163
        case .folder(let id): renameFolder(id, to: name)
        case .newFolder(let ids):
            // 「+」建的是空的文件夹（R104），从会议的菜单建的会把会议移进去
            if ids.isEmpty { createFolder(name) } else { moveToNewFolder(ids, name: name) }
        case .newSubfolder(let parent): createFolder(name, parent: parent)
        case .person(let id):
            renamePerson(id, to: name)
            // 改成已经有的名字时合并过去，选那个人
            if sidebarMode == .people {
                selectedPerson = peopleOverview.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
            }
        case .bookmark(let id): renameBookmark(id, label: name)
        case .glossaryGroup(let id): renameGlossaryGroup(id, to: name)
        case .newGlossaryGroup(let ids):
            // 从群组那一列建的空群组：建好就看那一组
            if let id = createGlossaryGroup(name, terms: ids), ids.isEmpty { glossaryFilter = .group(id) }
        }
    }
}
