import AppKit

/// 「⋯」和右键菜单的内容（R105、design §79）：每一种东西一份，自己画的菜单（FloatingMenu）用。
/// 工具列的「更多」照旧是系统菜单（ObjectActions 的 SwiftUI 版本）
extension AppModel {
    /// 侧栏的会议（一场或多选的好几场）
    func meetingMenu(_ ids: [Int64]) -> [MenuEntry] {
        if showTrash {
            return [.action(String(localized: "还原"), icon: "arrow.uturn.backward") { self.restore(ids) },
                    .action(String(localized: "永久删除…"), icon: "trash", destructive: true) { self.confirmPurge = ids }]
        }
        guard !ids.isEmpty else { return [] }
        var entries: [MenuEntry] = []
        // 先转录这场（R122、design §96.3）：有排队等转录、还不在最前面时才有，放第一项
        if let title = prioritizeTitle(ids) {
            entries.append(.action(title, icon: "arrow.up.to.line") { self.prioritizeTranscription(ids, announce: true) })
            entries.append(.divider)
        }
        if ids.count == 1, let id = ids.first {
            entries.append(.action(String(localized: "重命名…"), icon: "pencil", shortcut: "↩") { self.requestRenameMeeting(id) })
            // 编辑会议（R107.1）；编辑过的会议多一项还原，写还剩几天（R107.8）
            entries.append(.action(String(localized: "编辑会议…"), icon: "scissors") { self.requestEditMeeting(id) })
            // 分享（R125.1）
            entries.append(.action(String(localized: "分享…"), icon: "square.and.arrow.up") { self.shareTarget = ShareTarget(meetingId: id) })
            // 云端记录（R144、design §117.5）：存到云端／不再同步这场
            entries.append(contentsOf: cloudMenuEntries(id))
            if let record = try? db.editRecord(id) {
                entries.append(.action(String(localized: "还原成编辑前的样子…"), icon: "arrow.uturn.backward",
                                       shortcut: String(localized: "还有 \(record.daysLeft()) 天")) { self.requestRestoreEdit(id) })
            }
            entries.append(.divider)
        }
        entries.append(.submenu(String(localized: "移到文件夹"), icon: "folder", folderMoveEntries(ids)))
        entries.append(.divider)
        if ids.count == 1 {
            entries.append(.action(String(localized: "移到垃圾桶"), icon: "trash", shortcut: "⌘⌫", destructive: true) { self.moveToTrash(ids) })
        } else {
            // 可以还原的不确认（R160.3、D252）：不加「…」
            entries.append(.action(String(localized: "把 \(ids.count) 场会议移到垃圾桶"), icon: "trash", shortcut: "⌘⌫", destructive: true) { self.moveToTrash(ids) })
        }
        return entries
    }

    /// 「移到文件夹 ›」：所有文件夹照路径顺序、子文件夹缩进（R153.6；现在的那个打勾禁用）、新文件夹、移出
    private func folderMoveEntries(_ ids: [Int64]) -> [MenuEntry] {
        let current = commonFolder(ids)
        var entries: [MenuEntry] = folders.map { f in
            let here = current == .same(f.id)
            return .action(f.name, icon: here ? "checkmark" : "folder", enabled: !here, indent: folderIndent(f.id),
                           accessibilityName: folderPathText(f.id)) { self.moveToFolder(ids, folderId: f.id) }
        }
        if !entries.isEmpty { entries.append(.divider) }
        entries.append(.action(String(localized: "新文件夹…"), icon: "folder.badge.plus") { self.renameTarget = .newFolder(ids) })
        switch current {
        case .mixed:
            entries.append(.action(String(localized: "移出文件夹"), icon: "minus.circle") { self.moveToFolder(ids, folderId: nil) })
        case .same(let id?):
            entries.append(.action(String(localized: "移出「\(folderName(id))」"), icon: "minus.circle") { self.moveToFolder(ids, folderId: nil) })
        case .same(nil): break
        }
        return entries
    }

    /// 文件夹的「⋯」、右键、「文件夹」菜单（R100）。共用文件夹（R151、design §126.2）：一般的多「共用…」（账号有共用文件夹时），
    /// 我建立的「共用设置…」「在网页上看」「停止共用…」，我加入的不能改名、删除，换成「共用设置…」「在网页上看」「离开…」。
    /// 子文件夹（R153、design §128.3）：一般的多「添加子文件夹…」（第三层没有）、「移到…」；子文件夹、有子文件夹的「共用…」禁用
    func folderMenu(_ folder: Int64) -> [MenuEntry] {
        let sharing = folderSharing(folder)
        var entries: [MenuEntry] = []
        if sharing != 2 { entries.append(.action(String(localized: "重命名…"), icon: "pencil", shortcut: "↩") { self.renameTarget = .folder(folder) }) }
        if sharing == 0 {
            if canAddSubfolder(folder) {
                entries.append(.action(String(localized: "添加子文件夹…"), icon: "folder.badge.plus") { self.renameTarget = .newSubfolder(folder) })
            }
            entries.append(.submenu(String(localized: "移到"), icon: "arrow.right.to.line", folderMoveTargets(folder).map { target in
                .action(target.parent.map { self.folderName($0) } ?? String(localized: "第一层"),
                        icon: target.current ? "checkmark" : target.parent == nil ? "arrow.up.to.line" : "folder",
                        enabled: !target.current && target.problem == nil, indent: target.indent,
                        help: target.problem.map { AppDatabase.FolderError($0).localizedDescription },
                        accessibilityName: target.parent.map { self.folderPathText($0) }) { self.moveFolder(folder, parent: target.parent) }
            }))
        }
        if sharing != 0 {
            entries.append(.action(String(localized: "共用设置…"), icon: "person.2", shortcut: sharing == 2 ? "↩" : nil) { self.openSharing(folder) })
            if let web = sharedFolderWebURL(folder) {
                entries.append(.action(String(localized: "在网页上看"), icon: "safari") { NSWorkspace.shared.open(web) })
            }
        } else if canShareFolders {
            let can = canShareFolder(folder)
            entries.append(.action(String(localized: "共用…"), icon: "person.2", enabled: can, help: can ? nil : Self.cannotShareSubfolderText) {
                self.openSharing(folder)
            })
        }
        entries.append(.action(folderRule(folder) == nil ? String(localized: "自动加入的条件…") : String(localized: "编辑自动加入的条件…"), icon: "gearshape") {
            self.editingFolderRule = folder
        })
        entries.append(.divider)
        switch sharing {
        case 1:
            entries.append(.action(String(localized: "停止共用…"), icon: "person.2.slash", destructive: true) { self.confirmation = .stopSharingFolder(folder) })
            entries.append(.action(String(localized: "删除文件夹…"), icon: "trash", shortcut: "⌫", destructive: true) { self.confirmDeleteFolder = folder })
        case 2:
            entries.append(.action(String(localized: "离开…"), icon: "rectangle.portrait.and.arrow.right", shortcut: "⌫", destructive: true) {
                self.confirmation = .leaveFolder(folder)
            })
        default:
            entries.append(.action(String(localized: "删除文件夹…"), icon: "trash", shortcut: "⌫", destructive: true) { self.confirmDeleteFolder = folder })
        }
        return entries
    }

    func personMenu(_ person: PersonOverview) -> [MenuEntry] {
        let others = peopleOverview.filter { $0.id != person.id }
        var entries: [MenuEntry] = [.action(String(localized: "重命名…"), icon: "pencil", shortcut: "↩") {
            self.selectedPerson = person.id
            self.renameTarget = .person(person.id)
        }]
        if !others.isEmpty {
            entries.append(.submenu(String(localized: "合并到"), icon: "person.2", others.map { other in
                .action(other.name) {
                    self.renamePerson(person.id, to: other.name)
                    self.selectedPerson = other.id
                }
            }))
        }
        entries += [.divider,
                    // 同人物页的图标，标 ⌫（R160.8，同文件夹、会议的菜单）
                    .action(String(localized: "移除这个人…"), icon: "person.badge.minus", shortcut: "⌫", destructive: true) { self.confirmRemovePerson = person.id }]
        return entries
    }

    /// 人物页里的一场会议：打开
    func meetingLinkMenu(_ meeting: Meeting) -> [MenuEntry] {
        guard let id = meeting.id else { return [] }
        return [.action(String(localized: "打开这场会议"), icon: "arrow.up.forward.app") { self.openFromPersonPage(id) }]
    }

    /// 会议记录的一条：拷贝、从这里播放、编辑、删除
    func noteItemMenu(_ ref: NoteItemRef, text: String, time: String) -> [MenuEntry] {
        var entries: [MenuEntry] = [.action(String(localized: "拷贝"), icon: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }]
        if let seconds = TimeFormat.seconds(time), player.isLoaded {
            entries.append(.action(String(localized: "从这里播放"), icon: "play") { self.player.seek(to: seconds) })
        }
        entries += [.divider,
                    // 禁用时写原因（R160.7）
                    .action(String(localized: "编辑这一条"), icon: "pencil", enabled: canEditNotes, help: noteEditBlockedReason) { self.editingNoteItem = ref },
                    .action(String(localized: "删除这一条"), icon: "trash", destructive: true, enabled: canEditNotes, help: noteEditBlockedReason) { self.deleteNoteItem(ref) }]
        return entries
    }
}
