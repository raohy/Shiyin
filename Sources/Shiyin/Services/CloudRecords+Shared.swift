import Foundation

/// 共用文件夹的同步（R151、design §126.2）：每一轮在拉文件夹之前拿 GET shared（CloudRecords.pullShared），这里套用
extension CloudRecords {
    func applyShared(_ list: [SharedFolders.Remote], model: AppModel) throws {
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if byId != sharedFolders { sharedFolders = byId }
        let changes = try model.db.applySharedFolders(list.map {
            AppDatabase.SharedFolderState(cloudId: $0.id, name: $0.name, isOwner: $0.isOwner, others: $0.others, fallbackName: Self.fallbackName($0))
        }, account: account)
        if !changes.joined.isEmpty { log.info("shared folders: joined \(changes.joined.count, privacy: .public)") }
        if changes.changed { model.reload() }
        // 被移除、停止共用：文件夹变回一般的，通知一次（名称不写进 log）
        for name in changes.stopped { model.sharedFolderStopped(name) }
    }

    /// 我加入的文件夹的名称被这台别的文件夹用掉时：「项目（王小明）」
    static func fallbackName(_ folder: SharedFolders.Remote) -> String {
        let owner = folder.owner.display
        guard !owner.isEmpty else { return MeetingLanguage.ui(zh: "\(folder.name)（共用）", en: "\(folder.name) (shared)") }  // l10n-skip
        return MeetingLanguage.ui(zh: "\(folder.name)（\(owner)）", en: "\(folder.name) (\(owner))")  // l10n-skip
    }
}
