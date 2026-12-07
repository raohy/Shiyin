import Foundation

/// 正在等用户确认的事（R106、design §80、§120.1）。原本是十个各自的旗标，可以同时设好几个、照写死的顺序挑一个显示；
/// 现在是一个值，同时只有一件，新的盖掉旧的
enum Confirmation: Equatable {
    /// 删除文件夹（R100、design §74）
    case deleteFolder(Int64)
    /// 移除一个人（R85.7、design §60.2）
    case removePerson(Int64)
    /// 垃圾桶里「永久删除」（多选时是好几场，R88）
    case purge([Int64])
    /// 「清空垃圾桶…」（R88.3）
    case emptyTrash
    /// 词汇页删除好几个词、删除群组（R138、design §110）
    case deleteTerms([Int64])
    case deleteGlossaryGroup(Int64)
    /// 「从这里分成两场…」的段落（R90、design §64）
    case splitMeeting(Int64)
    /// 「还原成编辑前的样子…」的那场（R107.8）
    case restoreEdit(Int64)
    /// 删除会议中的画面
    case deleteScreen(Int64)
    /// 移到垃圾桶：哪几场在 AppModel.deleteTargets（按下的时候就决定）
    case trash
    /// 「不再同步这场…」（云端记录，R144、design §117.5）
    case cloudExclude(Int64)
    /// 共用文件夹（R151.2、design §126.2）：建立的人「停止共用…」、成员「离开…」
    case stopSharingFolder(Int64)
    case leaveFolder(Int64)
}

/// 主窗口依 `confirmation` 显示同一种确认弹窗
extension AppModel {
    var activeConfirmation: ConfirmRequest? {
        switch confirmation {
        case nil: return nil
        case .deleteFolder(let folder):
            // 子文件夹一起删，会议算所有层的（R153.5）
            let scope = folderScope(folder)
            let count = meetings.filter { $0.meeting.folderId.map(scope.contains) == true }.count
            let subfolders = scope.count - 1
            // 我建立的共用文件夹：一起停止共用（停成功才删，design §126.2）
            let shared = folderSharing(folder) == 1
            let stop = shared ? String(localized: "也会停止共用，成员看不到了。") : ""
            let children = subfolders > 0 ? String(localized: "里面的 \(subfolders) 个子文件夹也会删掉。") : ""
            return ConfirmRequest(id: "folder:\(folder)", title: String(localized: "删除文件夹「\(folderName(folder))」？"),
                                  message: stop + children + (count > 0 ? String(localized: "里面的 \(count) 场会议会留着，移到「不在文件夹」。自动加入的条件也会删掉。")
                                                                        : String(localized: "自动加入的条件也会删掉。")),
                                  confirmTitle: String(localized: "删除文件夹")) {
                guard shared else { return self.deleteFolder(folder) }
                Task { if await self.stopSharingFolder(folder, quiet: true) { self.deleteFolder(folder) } }
            }
        case .stopSharingFolder(let folder):
            return ConfirmRequest(id: "stopSharing:\(folder)", title: String(localized: "停止共用「\(folderName(folder))」？"),
                                  message: String(localized: "成员看不到这个文件夹了，大家自己的会议留在自己的拾音里。文件夹和你的会议留在这台电脑。"),
                                  confirmTitle: String(localized: "停止共用")) { Task { await self.stopSharingFolder(folder) } }
        case .leaveFolder(let folder):
            let owner = sharedFolderInfo(folder)?.owner.display ?? ""
            return ConfirmRequest(id: "leaveFolder:\(folder)", title: String(localized: "离开「\(folderName(folder))」？"),
                                  message: owner.isEmpty ? String(localized: "你看不到同事放的会议了；你放的会议留在这台电脑的同名文件夹，同事看不到。")
                                                         : String(localized: "你看不到同事放的会议了；你放的会议留在这台电脑的同名文件夹，同事看不到。要再加入请 \(owner) 加你。"),
                                  confirmTitle: String(localized: "离开")) { Task { await self.leaveSharedFolder(folder) } }
        case .removePerson(let id):
            let name = peopleOverview.first { $0.id == id }?.name ?? ""
            return ConfirmRequest(id: "person:\(id)", title: String(localized: "移除「\(name)」？"),
                                  message: String(localized: "会从「人物」拿掉，也会删掉他的声音特征。会议里已经带入的名字会留着，之后的会议不会再自动认出他。"),
                                  confirmTitle: String(localized: "移除")) {
                if self.selectedPerson == id { self.selectedPerson = nil }
                self.deletePerson(id)
            }
        case .purge(let ids):
            return ConfirmRequest(id: "purge:\(ids)", title: ids.count > 1 ? String(localized: "永久删除 \(ids.count) 场会议？")
                                                                         : String(localized: "永久删除这场会议？"),
                                  message: cloudDeleteMessage(ids),
                                  confirmTitle: String(localized: "永久删除")) { self.deletePermanently(ids) }
        case .emptyTrash:
            return ConfirmRequest(id: "emptyTrash", title: String(localized: "永久删除垃圾桶里的 \(trash.count) 场会议？"),
                                  message: cloudDeleteMessage(trash.map(\.id)),
                                  confirmTitle: String(localized: "清空垃圾桶")) { self.emptyTrash() }
        case .deleteTerms(let ids):
            return ConfirmRequest(id: "terms:\(ids)", title: String(localized: "删除 \(ids.count) 个词汇？"),
                                  message: String(localized: "删掉的词不能复原，之后的转录、整理不会再用到它们。"),
                                  confirmTitle: String(localized: "删除")) {
                self.deleteTerms(ids)
                self.glossarySelection.subtract(ids)
            }
        case .deleteGlossaryGroup(let id):
            let count = glossaryMemberships.values.count { $0.contains(id) }
            return ConfirmRequest(id: "glossaryGroup:\(id)", title: String(localized: "删除群组「\(glossaryGroupName(id) ?? "")」？"),
                                  message: String(localized: "里面的 \(count) 个词汇不会被删除。"),
                                  confirmTitle: String(localized: "删除群组")) {
                if self.glossaryFilter == .group(id) { self.glossaryFilter = .all }
                self.deleteGlossaryGroup(id)
            }
        case .splitMeeting(let segment):
            let time = detail?.segments.first { $0.id == segment }.map { TimeFormat.string($0.start) } ?? ""
            return ConfirmRequest(id: "split:\(segment)", title: String(localized: "从 \(time) 这句开始分成另一场会议？"),
                                  message: String(localized: "这句和之后的逐字稿、录音、标记重点、画面变成新的一场，前面的留在这场；我的笔记、参考文件、提问留在这场。两场都要刷新会议记录。30 天内可以从「更多」还原。"),
                                  confirmTitle: String(localized: "分成两场"), destructive: false) { self.splitMeeting(at: segment) }
        case .restoreEdit(let id):
            return ConfirmRequest(id: "restoreEdit:\(id)", title: String(localized: "还原成编辑前的样子？"), message: restoreEditMessage(id),
                                  confirmTitle: String(localized: "还原"), destructive: false) { self.restoreMeetingEdit(id) }
        case .cloudExclude(let id):
            return ConfirmRequest(id: "cloudExclude:\(id)", title: String(localized: "不再同步这场？"),
                                  message: String(localized: "云端上的这场会删掉，其他设备和网页上看不到；这台电脑的会留着，之后也不会自动存上去。"),
                                  confirmTitle: String(localized: "不再同步")) {
                Task {
                    do { try await CloudRecords.exclude(id) } catch { self.errorMessage = error.localizedDescription }
                }
            }
        case .deleteScreen(let id):
            // 那张画面已经不在了（换了会议、被删了）：不显示
            guard let at = detail?.screens.first(where: { $0.id == id })?.at else { return nil }
            return ConfirmRequest(id: "screen:\(id)", title: String(localized: "删除 \(TimeFormat.string(at)) 的画面？"),
                                  message: String(localized: "图片和识别出的文字都会删掉。已经整理好的会议记录要刷新才会拿掉这张的内容。"),
                                  confirmTitle: String(localized: "删除")) { self.deleteScreen(id) }
        case .trash:
            let ids = deleteTargets
            return ConfirmRequest(id: "trash:\(ids)", title: ids.count > 1 ? String(localized: "把 \(ids.count) 场会议移到垃圾桶？")
                                                                         : String(localized: "把这场会议移到垃圾桶？"),
                                  message: String(localized: "30 天内都可以从垃圾桶还原。"),
                                  confirmTitle: String(localized: "移到垃圾桶")) { self.moveToTrash(ids) }
        }
    }

    /// 确认弹窗关掉（取消或做完）
    func clearConfirmations() {
        if confirmation != nil { confirmation = nil }
    }

    // MARK: 各种确认的别名（画面、菜单、DEBUG 的命令照原本的名字读写）

    /// 设成有值：换成这件确认；设成 nil：目前是这一种才清掉
    private func setConfirmation(_ new: Confirmation?, isCurrent: Bool) {
        if let new { confirmation = new } else if isCurrent { confirmation = nil }
    }

    var confirmDeleteFolder: Int64? {
        get { if case .deleteFolder(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .deleteFolder($0) }, isCurrent: confirmDeleteFolder != nil) }
    }
    var confirmRemovePerson: Int64? {
        get { if case .removePerson(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .removePerson($0) }, isCurrent: confirmRemovePerson != nil) }
    }
    var confirmPurge: [Int64]? {
        get { if case .purge(let ids) = confirmation { ids } else { nil } }
        set { setConfirmation(newValue.map { .purge($0) }, isCurrent: confirmPurge != nil) }
    }
    var confirmEmptyTrash: Bool {
        get { confirmation == .emptyTrash }
        set { setConfirmation(newValue ? .emptyTrash : nil, isCurrent: confirmEmptyTrash) }
    }
    var confirmDeleteTerms: [Int64]? {
        get { if case .deleteTerms(let ids) = confirmation { ids } else { nil } }
        set { setConfirmation(newValue.map { .deleteTerms($0) }, isCurrent: confirmDeleteTerms != nil) }
    }
    var confirmDeleteGlossaryGroup: Int64? {
        get { if case .deleteGlossaryGroup(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .deleteGlossaryGroup($0) }, isCurrent: confirmDeleteGlossaryGroup != nil) }
    }
    var splitMeetingRequest: Int64? {
        get { if case .splitMeeting(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .splitMeeting($0) }, isCurrent: splitMeetingRequest != nil) }
    }
    var confirmRestoreEdit: Int64? {
        get { if case .restoreEdit(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .restoreEdit($0) }, isCurrent: confirmRestoreEdit != nil) }
    }
    var confirmDeleteScreen: Int64? {
        get { if case .deleteScreen(let id) = confirmation { id } else { nil } }
        set { setConfirmation(newValue.map { .deleteScreen($0) }, isCurrent: confirmDeleteScreen != nil) }
    }
    var confirmDelete: Bool {
        get { confirmation == .trash }
        set { setConfirmation(newValue ? .trash : nil, isCurrent: confirmDelete) }
    }
}

extension AppModel {
    /// 永久删除的说明：有存到云端的多一句（R144.3：其他设备、网页上也会删掉）
    func cloudDeleteMessage(_ ids: [Int64]) -> String {
        let base = String(localized: "会议记录、逐字稿和录音都会删掉，没办法还原。")
        let synced = ids.contains { id in CloudRecords.anyStatus(id).contains { $0.synced } }
        return synced ? CloudRecordsText.sentences(base, String(localized: "存到云端的也会从其他设备和网页上删掉。")) : base
    }
}
