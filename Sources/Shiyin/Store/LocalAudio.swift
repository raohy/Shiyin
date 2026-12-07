import Foundation

/// 本机只留最近的录音（R152、design §127）：云端（云端记录、iCloud）已经有一份的录音，超过天数、也这么久没用到的，
/// 这台就不留；要听、要用到录音时再从云端下载
extension AppModel {
    /// 跑一次（启动后、之后每 6 小时同资料保留；改了设置时）。回传移走了哪几场
    @discardableResult
    func offloadLocalAudio(now: Date = Date()) -> [Int64] {
        let days = AppSettings.localAudioDays
        guard days > 0, let candidates = try? db.offloadCandidates(before: now.addingTimeInterval(-Double(days) * 86_400)) else { return [] }
        var busy = (try? db.meetingsWithPendingJobs()) ?? []
        if recorder.isRecording, let recording = recorder.meetingId { busy.insert(recording) }
        var removed: [Int64] = []
        for (meeting, signature) in candidates {
            // 正在编辑、正在播的那场不动；文件的签名要跟云端记的一样（云端那份就是这个档）
            guard let id = meeting.id, !busy.contains(id), editingMeeting != id, applyingEdit != id,
                  !(selection == id && player.isPlaying),
                  CloudAudio.signature(meeting.audioURL) == signature,
                  (try? db.setCloudAudioOffloaded(id, signature: signature, removing: meeting.audioURL)) == true else { continue }
            removed.append(id)
        }
        guard !removed.isEmpty else { return removed }
        log.info("local audio: kept \(removed.count) recordings only in the cloud")
        CloudRecords.all.forEach { $0.refreshCounts() }
        reload()
        if let current = selection, removed.contains(current) { reloadDetail(forceAudio: true) }
        return removed
    }

    /// 要听了（会议页的「下载」、要用到录音的动作）：改成等着下载，打开的那一边马上同步一轮（打开的那场排第一）。
    /// 那个账号没登录、同步没打开的不改（改了也下载不到）
    func downloadCloudAudio(_ ids: [Int64]) {
        let reachable = ids.filter { !CloudRecords.anyStatus($0).isEmpty }
        guard (try? db.requestCloudAudio(reachable)) == true else { return }
        CloudRecords.all.forEach { $0.refreshCounts() }
        if let current = selection, ids.contains(current) { reloadDetail() }
        for channel in CloudRecords.all where channel.enabled { Task { await channel.sync() } }
    }

    /// 要用到录音的动作（编辑会议、重新转录、重新识别说话者）：录音只在云端时先开始下载、回传要显示的说明；有录音是 nil
    func cloudAudioProblem(_ ids: [Int64]) -> String? {
        let inCloud = ids.filter { (try? db.audioInCloud($0)) == true }
        guard !inCloud.isEmpty else { return nil }
        guard inCloud.allSatisfy({ !CloudRecords.anyStatus($0).isEmpty }) else { return CloudRecordsText.audioNeedsSignIn }
        downloadCloudAudio(inCloud)
        return String(localized: "录音在云端，正在下载，好了再试一次")
    }
}
