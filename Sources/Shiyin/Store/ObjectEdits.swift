import Foundation

/// 每一种东西都能直接改、删（R100、design §74）
extension AppModel {
    /// 重命名一场会议：打开重命名的弹窗（R102；日期、与会者照旧在会议页的「编辑」改）
    func requestRenameMeeting(_ id: Int64) {
        renameTarget = .meeting(id)
    }

    /// 记录能不能就地改：有记录、不在垃圾桶、没在录这场、没在整理（同「编辑」按钮）
    var canEditNotes: Bool {
        guard let detail, detail.notes != nil, detail.meeting.deletedAt == nil else { return false }
        return detailStatus?.isActive != true && recorder.meetingId != detail.meeting.id
    }

    /// 不能编辑会议记录的原因（R160.7：禁用时写原因）；能编辑时 nil
    var noteEditBlockedReason: String? {
        guard !canEditNotes, let detail else { return nil }
        if detail.meeting.deletedAt != nil { return String(localized: "垃圾桶里的会议不能编辑，先还原") }
        if recorder.meetingId == detail.meeting.id { return String(localized: "录音中不能编辑") }
        if detailStatus?.isActive == true { return String(localized: "正在处理这场会议，完成后才能编辑") }
        return nil
    }

    /// 就地改一条记录（双击、右键「编辑这一条」）：存成一个版本，同手动编辑
    func editNoteItem(_ ref: NoteItemRef, text: String) {
        editingNoteItem = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEditNotes, let id = detail?.meeting.id, var notes = detail?.notes, !trimmed.isEmpty,
              let old = notes.text(at: ref), old != trimmed else { return }
        notes.setText(trimmed, at: ref)
        saveEditedNotes(notes, meetingId: id)
        // 换掉一个词、逐字稿还有旧的写法时建议一起改（R163）
        offerTermFix(meetingId: id, old: old, new: trimmed)
    }

    /// 删除一条记录：不确认，可以用「复原上一版会议记录」还原
    func deleteNoteItem(_ ref: NoteItemRef) {
        guard canEditNotes, let id = detail?.meeting.id, var notes = detail?.notes, notes.text(at: ref) != nil else { return }
        if editingNoteItem == ref { editingNoteItem = nil }
        notes.remove(at: ref)
        saveEditedNotes(notes, meetingId: id)
        noticeMessage = String(localized: "已删除一条记录，按「编辑」旁的「复原上一版」可以还原")
    }

    func renameBookmark(_ id: Int64, label: String) {
        perform(.detail([.bookmarks])) { try db.renameBookmark(id, label: label.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func renameTerm(_ id: Int64, to term: String) { perform { try db.renameTerm(id, to: term) } }

    // MARK: 侧栏的键盘：照现在选到、亮起来的是什么

    /// Return：重命名。回传有没有处理
    func sidebarReturn() -> Bool {
        // 看着词汇表时右边不是会议，侧栏的 Return、Delete 不动看不到的那场（R129）
        guard !showTrash, sidebarMode != .glossary else { return false }
        if sidebarMode == .people {
            guard let id = selectedPerson else { return false }
            renameTarget = .person(id)
            return true
        }
        if selectedMeetings.count > 1 { return false }
        // 选到「与我分享」的一场：不能改名，也不能动到后面正在看的文件夹（R160.20）
        if selection == nil, selectedShared != nil { return false }
        if let id = selection {
            requestRenameMeeting(id)
        } else if let folder = folderFilter {
            // 我加入的共用文件夹不能改名：打开共用设置（design §126.2）
            if folderSharing(folder) == 2 { openSharing(folder) } else { renameTarget = .folder(folder) }
        } else {
            return false
        }
        return true
    }

    /// Delete：删除或移除（都先确认）
    func sidebarDelete() {
        if sidebarMode == .glossary && !showTrash { return }
        if sidebarMode == .people && !showTrash {
            if let id = selectedPerson { confirmRemovePerson = id }
            return
        }
        // 选到「与我分享」的一场：不能删到后面正在看的文件夹（R160.20）；要拿掉用右键的「从清单移除」
        if selection == nil, multiSelected.isEmpty, selectedShared != nil { return }
        let ids = multiSelected.isEmpty ? [selection].compactMap { $0 } : multiSelected
        if !ids.isEmpty {
            if showTrash {
                confirmPurge = ids
            } else {
                // 可以还原的不确认（R160.3、D252）
                moveToTrash(ids)
            }
        } else if !showTrash, let folder = folderFilter {
            // 我加入的共用文件夹：Delete 是「离开…」（design §126.2）
            if folderSharing(folder) == 2 { confirmation = .leaveFolder(folder) } else { confirmDeleteFolder = folder }
        }
    }
}
