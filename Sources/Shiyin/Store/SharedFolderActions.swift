import AppKit
import Foundation

/// 共用的窗口开着的文件夹（sheet(item:) 要 Identifiable）
struct SharingFolder: Identifiable, Equatable {
    let id: Int64
}

/// 移进共用文件夹、同事还看不到时的说明（design §126.2）：云端记录没打开、这几场不同步
struct SharedMovePrompt: Identifiable, Equatable {
    let ids: [Int64]
    let folderId: Int64
    var id: String { "\(folderId):\(ids)" }
}

/// 打开云端记录（R144.1 的说明），打开后接着做的事：回到共用的窗口、把移进共用文件夹的几场存上去
struct CloudEnablePrompt: Identifiable, Equatable {
    var add: [Int64] = []
    var reopenSharing: Int64?
    let id = UUID()
}

/// 子文件夹、有子文件夹的文件夹不能共用（R153.7）
struct FolderShareBlocked: LocalizedError {
    var errorDescription: String? { AppModel.cannotShareSubfolderText }
}

/// 共用文件夹的操作（R151、design §126.2）：共用、加人、移除、改名、停止共用、离开；移进共用文件夹的说明
extension AppModel {
    /// 这个账号有共用文件夹（公司的服务器、公司打开了这个模块）：没有时看不到「共用…」（R151.7）
    var canShareFolders: Bool {
        let server = EnterpriseServer.shared
        return server.kind == .company && server.account?.sharedFolders == true && server.account?.records == true
    }

    func folderRecord(_ id: Int64?) -> Folder? {
        guard let id else { return nil }
        return folderList.first { $0.id == id }
    }

    /// 0 一般、1 我建立的、2 我加入的
    func folderSharing(_ id: Int64?) -> Int { folderRecord(id)?.shared ?? 0 }

    /// 上一次同步拿到的成员、场数、网页版
    func sharedFolderInfo(_ id: Int64?) -> SharedFolders.Remote? {
        folderRecord(id)?.cloudId.flatMap { CloudRecords.server.sharedFolders[$0] }
    }

    /// 网页版的这个文件夹（同云端记录的「在网页上看」）
    func sharedFolderWebURL(_ id: Int64?) -> URL? {
        guard let folder = folderRecord(id), folder.shared != 0, let cloudId = folder.cloudId, let base = EnterpriseServer.shared.savedURL else { return nil }
        return SharedFolders.webURL(base: base, path: sharedFolderInfo(id)?.webPath ?? "/records/shared/\(cloudId)")
    }

    /// 側欄滑過去看的：「共用資料夾・王小明建立的・3 位成員」
    func sharedFolderHelp(_ id: Int64) -> String {
        guard let info = sharedFolderInfo(id) else { return String(localized: "共用文件夹") }
        let owner = info.isOwner ? String(localized: "你建立的") : String(localized: "\(info.owner.display) 建立的")
        return String(localized: "共用資料夾・\(owner)・\(info.members.count + 1) 位成員")
    }

    /// 打开共用的窗口（「共用…」「共用设置…」）；子文件夹、有子文件夹的不能共用（R153.7，菜单已经禁用，这里也挡）
    func openSharing(_ folderId: Int64) {
        if folderSharing(folderId) == 0, !canShareFolder(folderId) {
            errorMessage = Self.cannotShareSubfolderText
            return
        }
        sharingFolder = SharingFolder(id: folderId)
    }

    // MARK: 对服务器做的事

    /// 共用（R151.1）：用文件夹的云端 id 建共用文件夹、成员是选的人；里面已经同步过的会议重新推一次（带 sharedFolder）
    func shareFolder(_ id: Int64, emails: [String]) async throws {
        guard let folder = folderRecord(id) else { return }
        // 共用文件夹只能在第一层、里面没有子文件夹（R153.7）
        guard canShareFolder(id) else { throw FolderShareBlocked() }
        let cloud = CloudRecords.server
        var cloudId = try db.ensureFolderCloudId(id)
        cloud.sharedEdits += 1
        let remote: SharedFolders.Remote
        do {
            remote = try await SharedFolders.create(id: cloudId, name: folder.name, members: emails)
        } catch let failure as EnterpriseServer.Failure where failure.isTaken {
            // 这个 id 是以前加入的共用文件夹留下的（离开、被移除之后留在这台的同名文件夹）：换一个自己的再建
            cloudId = try db.renewFolderCloudId(id)
            remote = try await SharedFolders.create(id: cloudId, name: folder.name, members: emails)
        }
        try db.markFolderShared(id, account: cloud.account)
        cloud.sharedEdits += 1
        cloud.sharedFolders[cloudId] = remote
        reload()
        noticeMessage = String(localized: "已共用「\(folder.name)」给 \(remote.members.count) 位同事")
        Task { await cloud.sync() }
    }

    /// 加人（建立的人）
    func addSharedFolderMembers(_ id: Int64, emails: [String]) async throws {
        guard let cloudId = folderRecord(id)?.cloudId else { return }
        let remote = try await SharedFolders.update(id: cloudId, add: emails)
        CloudRecords.server.sharedFolders[cloudId] = remote
    }

    /// 移除一个人（建立的人）：他放的会议回到他自己的云端记录（服务器处理）
    func removeSharedFolderMember(_ id: Int64, email: String) async {
        guard let cloudId = folderRecord(id)?.cloudId else { return }
        do {
            CloudRecords.server.sharedFolders[cloudId] = try await SharedFolders.update(id: cloudId, remove: [email])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 停止共用（建立的人，确认过）：成员看不到了，大家自己的会议留在自己的拾音里。成功才把这台的文件夹变回一般的
    @discardableResult
    func stopSharingFolder(_ id: Int64, quiet: Bool = false) async -> Bool {
        guard let folder = folderRecord(id), let cloudId = folder.cloudId else { return false }
        let cloud = CloudRecords.server
        cloud.sharedEdits += 1
        do {
            try await SharedFolders.stop(id: cloudId)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        try? db.markFolderNotShared(id)
        cloud.sharedEdits += 1
        cloud.sharedFolders[cloudId] = nil
        reload()
        if !quiet { noticeMessage = String(localized: "已停止共用「\(folder.name)」") }
        return true
    }

    /// 离开（成员，确认过）：这台的文件夹变回一般的，自己放的会议留着（服务器把它们移出共用）
    func leaveSharedFolder(_ id: Int64) async {
        guard let folder = folderRecord(id), let cloudId = folder.cloudId else { return }
        let cloud = CloudRecords.server
        cloud.sharedEdits += 1
        do {
            try await SharedFolders.leave(id: cloudId)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        try? db.markFolderNotShared(id)
        cloud.sharedEdits += 1
        cloud.sharedFolders[cloudId] = nil
        reload()
        noticeMessage = String(localized: "已离开「\(folder.name)」，你放的会议留在这台电脑的同名文件夹")
    }

    /// 我建立的共用文件夹改名：先送到服务器，成功才改这台（服务器的名称就是最新的，design §126.2）
    func renameSharedFolder(_ id: Int64, to name: String) {
        guard let folder = folderRecord(id), folder.shared == 1, let cloudId = folder.cloudId else { return }
        let cloud = CloudRecords.server
        Task {
            do {
                cloud.sharedEdits += 1
                let remote = try await SharedFolders.update(id: cloudId, name: name)
                try db.setFolderName(id, name)
                cloud.sharedEdits += 1
                cloud.sharedFolders[cloudId] = remote
                reload()
            } catch {
                errorMessage = String(localized: "没有改名：\(error.localizedDescription)")
            }
        }
    }

    /// 被移除、建立的人停止共用（同步时发现的）：通知一次
    func sharedFolderStopped(_ name: String) {
        noticeMessage = String(localized: "「\(name)」已经停止共用，你放的会议留在这台电脑的同名文件夹")
        notifier.sharedFolderStopped(name)
    }

    // MARK: 移进共用文件夹（design §126.2）

    /// 这几场移进共用文件夹，同事还看不到：云端记录没打开，或有一场不同步（只存之后的、不再同步这场）
    func sharedMoveNeedsCloud(_ ids: [Int64], folderId: Int64?) -> Bool {
        guard folderSharing(folderId) != 0, CloudRecords.server.account != nil else { return false }
        let cloud = CloudRecords.server
        guard cloud.enabled else { return true }
        return ids.contains { id in cloud.status(id).map { !($0.synced || $0.dirty != 0) } ?? true }
    }

    /// 说明的「打开云端记录」／「存到云端」：先移过去，再打开云端记录（接着存这几场）或直接存上去
    func moveToSharedFolderWithCloud(_ prompt: SharedMovePrompt) {
        moveToFolder(prompt.ids, folderId: prompt.folderId, checkShared: false)
        let cloud = CloudRecords.server
        if cloud.enabled {
            prompt.ids.forEach { cloud.add($0) }
        } else {
            cloudEnablePrompt = CloudEnablePrompt(add: prompt.ids)
        }
    }

    /// 打开云端记录之后（R144.1 的流程）：把要存的几场存上去、回到共用的窗口
    func cloudEnabled(after prompt: CloudEnablePrompt) {
        let cloud = CloudRecords.server
        prompt.add.forEach { cloud.add($0) }
        if let folder = prompt.reopenSharing { openSharing(folder) }
    }

    /// 自动放进共用文件夹（条件、建议）时：同事还看不到的话提示一下（不跳弹窗，design §126.2）
    func sharedFolderHint(_ ids: [Int64], folderId: Int64?) -> String? {
        guard sharedMoveNeedsCloud(ids, folderId: folderId) else { return nil }
        // 接在「已放进「X」」后面
        return CloudRecords.server.enabled ? String(localized: "。这场不同步，要存到云端同事才看得到")
                                           : String(localized: "。要打开云端记录（这场也要同步）同事才看得到")
    }
}
