import Foundation

/// 要确认的事（R106、design §80）：原本各自的状态（confirmDeleteFolder 这些）照旧，主窗口依目前设了哪一个显示同一种确认弹窗
extension AppModel {
    var activeConfirmation: ConfirmRequest? {
        if let folder = confirmDeleteFolder {
            let count = meetings.filter { $0.meeting.folderId == folder }.count
            return ConfirmRequest(id: "folder:\(folder)", title: String(localized: "删除文件夹「\(folderName(folder))」？"),
                                  message: count > 0 ? String(localized: "里面的 \(count) 场会议会留着，移到「不在文件夹」。自动加入的条件也会删掉。")
                                                     : String(localized: "自动加入的条件也会删掉。"),
                                  confirmTitle: String(localized: "删除文件夹")) { self.deleteFolder(folder) }
        }
        if let id = confirmRemovePerson {
            let name = peopleOverview.first { $0.id == id }?.name ?? ""
            return ConfirmRequest(id: "person:\(id)", title: String(localized: "移除「\(name)」？"),
                                  message: String(localized: "会从「人物」拿掉，也会删掉他的声音特征。会议里已经带入的名字会留着，之后的会议不会再自动认出他。"),
                                  confirmTitle: String(localized: "移除")) {
                if self.selectedPerson == id { self.selectedPerson = nil }
                self.deletePerson(id)
            }
        }
        if let ids = confirmPurge {
            return ConfirmRequest(id: "purge:\(ids)", title: ids.count > 1 ? String(localized: "永久删除 \(ids.count) 场会议？")
                                                                         : String(localized: "永久删除这场会议？"),
                                  message: String(localized: "会议记录、逐字稿和录音都会删掉，没办法还原。"),
                                  confirmTitle: String(localized: "永久删除")) { self.deletePermanently(ids) }
        }
        if confirmEmptyTrash {
            return ConfirmRequest(id: "emptyTrash", title: String(localized: "永久删除垃圾桶里的 \(trash.count) 场会议？"),
                                  message: String(localized: "会议记录、逐字稿和录音都会删掉，没办法还原。"),
                                  confirmTitle: String(localized: "清空垃圾桶")) { self.emptyTrash() }
        }
        if let ids = confirmDeleteTerms {
            return ConfirmRequest(id: "terms:\(ids)", title: String(localized: "删除 \(ids.count) 个词汇？"),
                                  message: String(localized: "删掉的词不能复原，之后的转录、整理不会再用到它们。"),
                                  confirmTitle: String(localized: "删除")) {
                self.deleteTerms(ids)
                self.glossarySelection.subtract(ids)
            }
        }
        if let id = confirmDeleteGlossaryGroup {
            let count = glossaryMemberships.values.count { $0.contains(id) }
            return ConfirmRequest(id: "glossaryGroup:\(id)", title: String(localized: "删除群组「\(glossaryGroupName(id) ?? "")」？"),
                                  message: String(localized: "里面的 \(count) 个词汇不会被删除。"),
                                  confirmTitle: String(localized: "删除群组")) {
                if self.glossaryFilter == .group(id) { self.glossaryFilter = .all }
                self.deleteGlossaryGroup(id)
            }
        }
        if let segment = splitMeetingRequest {
            let time = detail?.segments.first { $0.id == segment }.map { TimeFormat.string($0.start) } ?? ""
            return ConfirmRequest(id: "split:\(segment)", title: String(localized: "从 \(time) 这句开始分成另一场会议？"),
                                  message: String(localized: "这句和之后的逐字稿、录音、标记重点、画面变成新的一场，前面的留在这场；我的笔记、参考文件、提问留在这场。两场都要刷新会议记录。30 天内可以从「更多」还原。"),
                                  confirmTitle: String(localized: "分成两场"), destructive: false) { self.splitMeeting(at: segment) }
        }
        if let id = confirmRestoreEdit {
            return ConfirmRequest(id: "restoreEdit:\(id)", title: String(localized: "还原成编辑前的样子？"), message: restoreEditMessage(id),
                                  confirmTitle: String(localized: "还原"), destructive: false) { self.restoreMeetingEdit(id) }
        }
        if let id = confirmDeleteScreen, let at = detail?.screens.first(where: { $0.id == id })?.at {
            return ConfirmRequest(id: "screen:\(id)", title: String(localized: "删除 \(TimeFormat.string(at)) 的画面？"),
                                  message: String(localized: "图片和识别出的文字都会删掉。已经整理好的会议记录要刷新才会拿掉这张的内容。"),
                                  confirmTitle: String(localized: "删除")) { self.deleteScreen(id) }
        }
        if confirmDelete {
            let ids = deleteTargets
            return ConfirmRequest(id: "trash:\(ids)", title: ids.count > 1 ? String(localized: "把 \(ids.count) 场会议移到垃圾桶？")
                                                                         : String(localized: "把这场会议移到垃圾桶？"),
                                  message: String(localized: "30 天内都可以从垃圾桶还原。"),
                                  confirmTitle: String(localized: "移到垃圾桶")) { self.moveToTrash(ids) }
        }
        return nil
    }

    /// 确认弹窗关掉（取消或做完）
    func clearConfirmations() {
        if confirmDeleteFolder != nil { confirmDeleteFolder = nil }
        if confirmRemovePerson != nil { confirmRemovePerson = nil }
        if confirmPurge != nil { confirmPurge = nil }
        if confirmEmptyTrash { confirmEmptyTrash = false }
        if splitMeetingRequest != nil { splitMeetingRequest = nil }
        if confirmRestoreEdit != nil { confirmRestoreEdit = nil }
        if confirmDelete { confirmDelete = false }
        if confirmDeleteScreen != nil { confirmDeleteScreen = nil }
        if confirmDeleteTerms != nil { confirmDeleteTerms = nil }
        if confirmDeleteGlossaryGroup != nil { confirmDeleteGlossaryGroup = nil }
    }
}
