import Foundation

/// 文件夹自动归类（R98、design §72）
extension AppModel {
    // MARK: 文件夹的条件

    func folderRule(_ folderId: Int64) -> FolderRule? { folderRules.first { $0.folderId == folderId } }

    /// 保存条件（都空时移除）；applyNow：现在不在文件夹里的会议也套用
    func saveFolderRule(_ rule: FolderRule, applyNow: Bool) {
        perform {
            try db.saveFolderRule(rule)
            guard applyNow && !rule.isEmpty else { return }
            let ids = try db.meetingsMatching(rule)
            guard !ids.isEmpty else { return }
            try db.setFolder(ids, folderId: rule.folderId)
            noticeMessage = String(localized: "已把 \(ids.count) 场会议放进「\(folderPathText(rule.folderId))」") + (sharedFolderHint(ids, folderId: rule.folderId) ?? "")
        }
    }

    /// 侧栏滑过去看的条件：「标题包含 周会、sync；陈家豪、王小明都参加；模板：一对一」
    func folderRuleSummary(_ rule: FolderRule) -> String {
        let separator = MeetingLanguage.ui(zh: "、", en: ", ")
        var parts: [String] = []
        if !rule.keywords.isEmpty { parts.append(String(localized: "标题包含 \(rule.keywords.joined(separator: separator))")) }
        let names = rule.people.compactMap { id in peopleOverview.first { $0.id == id }?.name }
        if !names.isEmpty { parts.append(String(localized: "\(names.joined(separator: separator)) 都参加")) }
        if let id = rule.templateId, let template = templates.first(where: { $0.id == id }) {
            parts.append(String(localized: "模板：\(template.displayName)"))
        }
        let joined = parts.joined(separator: MeetingLanguage.ui(zh: "；", en: "; "))
        return String(localized: "自动加入：\(joined)")
    }

    // MARK: 建议放进文件夹（R98.3）

    /// 会议不在文件夹、还没决定过、已经有会议记录、不在录音中、不在垃圾桶时，跟各个文件夹比
    func folderSuggestion(for meeting: Meeting) -> FolderSuggestion? {
        guard let id = meeting.id, meeting.folderId == nil, !meeting.folderDecided, meeting.deletedAt == nil,
              meeting.notes != nil, recorder.meetingId != id else { return nil }
        // 同一场、同一个标题、会议清单和文件夹都没变：用记住的结果（会议页每次重画都会问）
        let key = FolderSuggestionKey(meetingId: id, title: meeting.displayTitle, inputs: folderSuggestionInputs)
        if let memo = folderSuggestionMemo, memo.key == key { return memo.value }
        let input = FolderSuggester.Input(id: id, folderId: nil, folder: "", title: meeting.displayTitle, people: meetingPeople[id] ?? [])
        let others = meetings.map { FolderSuggester.Input(id: $0.id, folderId: $0.meeting.folderId, folder: folderPathText($0.meeting.folderId), title: $0.meeting.displayTitle,
                                                          people: meetingPeople[$0.id] ?? []) }
        let value = FolderSuggester.best(for: input, among: others)
        folderSuggestionMemo = (key, value)
        return value
    }

    func folderSuggestionText(_ suggestion: FolderSuggestion) -> String {
        switch suggestion.reason {
        case .people(let ids):
            let names = ids.compactMap { id in peopleOverview.first { $0.id == id }?.name }
            let shown = names.prefix(3).joined(separator: MeetingLanguage.ui(zh: "、", en: ", "))
            return String(localized: "这场很像「\(suggestion.folder)」里的会议：\(shown) 都参加（\(suggestion.count) 场）")
        case .title(let word):
            return String(localized: "这场很像「\(suggestion.folder)」里的会议：标题都有「\(word)」（\(suggestion.count) 场）")
        }
    }

    func acceptFolderSuggestion(_ meetingId: Int64, folderId: Int64) {
        moveToFolder([meetingId], folderId: folderId)
    }

    /// 「不用」：之后不再建议这场
    func dismissFolderSuggestion(_ meetingId: Int64) {
        perform { try db.setFolderDecided(meetingId) }
    }

    // MARK: 自动（转录完、整理完）

    func organized(_ meetingId: Int64, folderId: Int64?) {
        reload()
        let title = (try? db.meeting(meetingId))?.displayTitle ?? ""
        // 共用文件夹、同事还看不到时提示一下（自动放的不跳弹窗，design §126.2）
        if let folderId { noticeMessage = String(localized: "「\(title)」已放进「\(folderPathText(folderId))」") + (sharedFolderHint([meetingId], folderId: folderId) ?? "") }
    }
}

/// 记住的文件夹建议是哪一场、哪个标题、哪一版的资料算的
struct FolderSuggestionKey: Equatable {
    var meetingId: Int64
    var title: String
    var inputs: Int
}
