import AppKit
import Foundation
import GRDB
import os

/// 会议的操作：打开、改信息、垃圾桶、重试、重新转录、先转录这场（AppModel 照功能分档，2026-12-01）
extension AppModel {
    // MARK: 会议操作

    func reveal(_ id: Int64) {
        reload()
        showTrash = trash.contains { $0.id == id }
        selection = id
        expandToShow(id)
        openMainWindow?()
    }

    /// 会议链接 shiyin://open?meeting=…&t=…（design §44.5）：有时间点时切到逐字稿、从那里开始，没有时看记录
    func openMeetingLink(_ id: Int64, seconds: Double?, activate: Bool = true) {
        if activate { NSApp.activate() }
        guard (try? db.meeting(id)) != nil else {
            openMainWindow?()
            noticeMessage = String(localized: "找不到这场会议，可能已经删掉了")
            return
        }
        reveal(id)
        guard let seconds else {
            tab = .summary
            return
        }
        tab = .transcript
        player.seek(to: seconds, play: false)
        if let segment = detail?.segmentId(at: seconds) { flashSegment(segment) }
    }

    func updateInfo(title: String, date: String, participants: String) {
        guard let id = selection else { return }
        // 旧的标题用存的 title：还没有标题时画面上是文件名，第一次取名不是「换掉一个词」（R163.3）
        let oldTitle = (try? db.meeting(id))?.title
        let saved = perform(.all) { try db.updateInfo(id, title: title, date: date, participants: participants) }
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // 标题没改（只改日期、与会者）时不动已经出现的提示（同 Windows；2026-12-15 发版前的 code review）
        if saved, let oldTitle, !oldTitle.isEmpty, !newTitle.isEmpty, newTitle != oldTitle { offerTermFix(meetingId: id, old: oldTitle, new: newTitle) }   // R163
    }

    /// 改会议语言（design §16.3）：之后的转录、整理、导出都用新的语言，已经有的逐字稿和记录不会自动重做
    func setMeetingLanguage(_ language: MeetingLanguage) {
        guard let meeting = detail?.meeting, let id = meeting.id, meeting.meetingLanguage != language else { return }
        if recorder.isRecording && recorder.meetingId == id {
            // 录音中：实时逐字稿也要换语言（跟自动检测换语言同一条路，会一起更新数据库）
            recorder.switchLanguage(to: language)
            noticeMessage = String(localized: "会议语言改成 \(language.name)，实时逐字稿也跟着换了")
            return
        }
        guard perform(.all, { try db.setLanguage(id, language) }) else { return }
        noticeMessage = String(localized: "会议语言改成 \(language.name)，要重新转录或整理的话，从「更多 → 重新处理」选")
    }

    /// 录音中选「大约几个人」（design §26.2）：录完转录时用
    func setMinSpeakers(_ count: Int?) {
        guard let id = selection else { return }
        perform(.detail([.meeting])) { try db.setMinSpeakers(id, count) }
    }

    func setTemplate(_ templateId: String) {
        guard let id = detail?.meeting.id else { return }
        perform { try db.setTemplate(id, templateId: templateId) }
    }

    /// 「会议 → 移到垃圾桶…」：先记住是哪几场（多选时是全部，R88），再问要不要删
    func requestDelete() {
        let ids = multiSelected.isEmpty ? [selection].compactMap { $0 } : multiSelected
        guard !ids.isEmpty else { return }
        // 可以还原的不确认（R160.3、D252）：直接移、提示可以从垃圾桶还原
        moveToTrash(ids)
    }

    /// 照公司规定清掉旧的录音、会议（R142.2）：录音中、还有工作的会议不动；正在看的那场录音被删时停止播放
    @discardableResult
    func applyDeviceRetention(now: Date = Date()) -> CompanyPolicy.RetentionResult? {
        guard let policy = CompanyPolicy.account?.deviceRetention else { return nil }
        let skip: Set<Int64> = recorder.isRecording ? Set([recorder.meetingId].compactMap { $0 }) : []
        guard let result = try? CompanyPolicy.applyRetention(db: db, policy: policy, skip: skip, now: now) else { return nil }
        guard !result.audioRemoved.isEmpty || !result.trashed.isEmpty else { return result }
        log.info("device retention: \(result.audioRemoved.count) audio removed, \(result.trashed.count) meetings trashed")
        if let current = selection, result.audioRemoved.contains(current) || result.trashed.contains(current) { player.unload() }
        if let current = selection, result.trashed.contains(current) { selection = nil }
        reload()
        return result
    }

    func moveToTrash(_ id: Int64) { moveToTrash([id]) }

    /// 移到垃圾桶（R9.3）；多选时一起移（R88.2），正在录音的那场跳过
    func moveToTrash(_ ids: [Int64]) {
        let recording = recorder.isRecording ? recorder.meetingId : nil
        if let recording, ids.contains(recording) {
            // 只有这一场：是「不能做的原因」，底部提示就好（R160.1，不跳弹窗）；多选时其他场照样移，这句要留着让人注意到
            if ids.count == 1 { noticeMessage = String(localized: "这场会议还在录音，请先停止录音再移到垃圾桶") }
            else { errorMessage = String(localized: "还在录音的那场会议没有移到垃圾桶，请先停止录音") }
        }
        // 已经在垃圾桶里就不再处理，不然 30 天的期限会重新计算
        let targets = ids.filter { $0 != recording && (try? db.meeting($0))?.deletedAt == nil }
        guard !targets.isEmpty else { return }
        let order = meetingGroups.flatMap(\.rows).map(\.id)
        targets.forEach { runner.cancel(meetingId: $0) }
        // 没写进去（例如磁盘满了）：会议还在原处，不停止播放、不换选中、不说已经移走
        guard perform(.all, { for id in targets { try db.setTrashed(id, true) } }) else { return }
        selectedMeetings = []
        // 正在看的那场移走了：停止播放、改选侧栏的下一场（R9.3）
        if let current = selection, targets.contains(current) {
            player.unload()
            selection = MeetingNeighbor.after(current, in: order, removing: Set(targets))
        }
        noticeMessage = targets.count == 1 ? String(localized: "已移到垃圾桶，30 天内都可以还原")
                                           : String(localized: "已把 \(targets.count) 场会议移到垃圾桶，30 天内都可以还原")
    }

    func restore(_ id: Int64) { restore([id]) }

    /// 还原（多选时一起，R88）：回到会议列表，选中还原的那几场
    func restore(_ ids: [Int64]) {
        guard let first = ids.first else { return }
        perform { for id in ids { try db.setTrashed(id, false) } }
        showTrash = false
        selection = first
        if ids.count > 1 { selectedMeetings = Set(ids) }
    }

    func deletePermanently(_ id: Int64) { deletePermanently([id]) }

    /// 永久删除（垃圾桶里的「永久删除」，多选时一起，R88）
    func deletePermanently(_ ids: [Int64]) {
        let meetings = ids.compactMap { try? db.meeting($0) }.filter { !(recorder.isRecording && recorder.meetingId == $0.id) }
        guard !meetings.isEmpty else { return }
        for meeting in meetings {
            runner.cancel(meetingId: meeting.id!)
            if selection == meeting.id { player.unload() }
        }
        perform {
            for meeting in meetings {
                try db.deleteMeeting(meeting.id!)
                if meeting.hasAudio { try? FileManager.default.removeItem(at: meeting.audioURL) }
                TranscriptTranslation.removeCache(meetingId: meeting.id!)
            }
            purgeExpiredEdits()
        }
        selectedMeetings = []
    }

    /// 别台永久删掉了这场（云端记录，design §117.3）：同永久删除，但不跳确认、不通知云端（调用的人清掉 cloud_deletes）
    func deleteFromCloudSync(_ id: Int64) {
        guard let meeting = try? db.meeting(id), !(recorder.isRecording && recorder.meetingId == id) else { return }
        runner.cancel(meetingId: id)
        if selection == id { player.unload() }
        perform {
            try db.deleteMeeting(id)
            if meeting.hasAudio { try? FileManager.default.removeItem(at: meeting.audioURL) }
            TranscriptTranslation.removeCache(meetingId: id)
        }
    }

    /// 清空垃圾桶（R88.3）
    func emptyTrash() {
        deletePermanently(trash.map(\.id))
    }

    func purgeExpiredTrash() {
        for meeting in (try? db.expiredTrash(olderThan: 30)) ?? [] {
            try? db.deleteMeeting(meeting.id!)
            if meeting.hasAudio { try? FileManager.default.removeItem(at: meeting.audioURL) }
            TranscriptTranslation.removeCache(meetingId: meeting.id!)
        }
    }

    func cancelJobs() {
        guard let id = selection else { return }
        manualChecks.remove(id)
        runner.cancel(meetingId: id)
    }

    // MARK: 先转录这场（design §96.2、R122）

    /// 这场会议排在转录队伍的第几个（0 是下一个；不算正在转的那场）；没有在排队等转录是 nil
    func queuePosition(_ meetingId: Int64) -> Int? { transcribeQueue.firstIndex(of: meetingId) }

    /// 选到的会议里排队等转录的那几场；它们已经是队伍最前面那几场（按了也不会变）时是空的
    func prioritizeTargets(_ ids: [Int64]) -> [Int64] {
        let wanted = Set(ids)
        let targets = transcribeQueue.filter { wanted.contains($0) }
        return Set(transcribeQueue.prefix(targets.count)) == Set(targets) ? [] : targets
    }

    /// 菜单、多选画面的按钮上的字（design §96.3）；不能做（没有排队的、已经在最前面）是 nil
    func prioritizeTitle(_ ids: [Int64]) -> String? {
        let targets = prioritizeTargets(ids)
        if targets.isEmpty { return nil }
        if ids.count == 1 { return String(localized: "先转录这场") }
        return targets.count == ids.count ? String(localized: "先转录这 \(targets.count) 场") : String(localized: "先转录其中排队的 \(targets.count) 场")
    }

    /// 选到的会议排队中的转录排到最前面：目前正在转的不中断，转完接着转这几场。announce：菜单来的才提示（会议页那一条本身会变）
    func prioritizeTranscription(_ ids: [Int64], announce: Bool) {
        let targets = prioritizeTargets(ids)
        guard !targets.isEmpty else { return }
        do {
            try db.prioritizeTranscription(targets)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        reload()
        runner.wake()
        guard announce else { return }
        if targets.count == 1, let meeting = meetings.first(where: { $0.id == targets[0] })?.meeting {
            noticeMessage = String(localized: "「\(meeting.displayTitle)」排在下一个转录")
        } else {
            noticeMessage = String(localized: "这 \(targets.count) 场排到最前面，接着转录")
        }
    }

    func retry() {
        guard let id = selection, let job = detail?.latestJob, job.status == .failed || job.status == .cancelled else { return }
        // 整理工具还没准备好时重试也一样会失败（R46.2）：说原因
        if job.kind.usesSummarizer, let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        // 要用到录音的工作、录音只在云端（R152）：先下载
        if [.transcribe, .compress, .rediarize].contains(job.kind), let problem = cloudAudioProblem([id]) { noticeMessage = problem; return }
        // 撤回了从网址导入的同意（R156.3）：先在「从网址导入」重新同意、预览，按「导入」才重新下载这一场
        if job.kind == .download, !AppSettings.mediaImportConsented,
           let payload = try? JSONDecoder().decode(MediaImport.Payload.self, from: Data((job.payload ?? "{}").utf8)) {
            linkImport = LinkImport(text: payload.url, retrying: detail?.meeting)
            return
        }
        perform { try db.enqueue(id, kind: job.kind, payload: job.payload) }
        runner.wake()
    }

    /// 比拾音云端方案的单场上限长而转录失败的会议（R136.7）：重新排，这一次在这台电脑转（同等服务器时的「改在这台电脑转录」，只在内存）
    func retryLocally() {
        guard let id = selection, let job = detail?.latestJob, job.kind == .transcribe, job.status == .failed else { return }
        if let problem = cloudAudioProblem([id]) { noticeMessage = problem; return }
        perform {
            let queued = try db.enqueue(id, kind: .transcribe, payload: job.payload)
            if let jobId = queued.id { runner.localJobs.insert(jobId) }
        }
        runner.wake()
    }

    /// 重新转录、刷新、检查听错的字、复原上一版之前再挡一次：工具列和菜单的禁用状态可能没有更新，
    /// 不挡的话会在处理中重复排工作（多花整理工具的额度），或替垃圾桶里的会议跑
    func readyForAction(_ id: Int64) -> Bool {
        if detail?.meeting.deletedAt != nil {
            noticeMessage = String(localized: "垃圾桶里的会议要先还原才能操作")
            return false
        }
        if recorder.isRecording && recorder.meetingId == id {
            noticeMessage = String(localized: "这场会议还在录音")
            return false
        }
        // 正在套用编辑会议（接录音要几秒到几十秒）也算：这时重新转录会用旧的录音跑完，把编辑后的逐字稿盖回去
        if detailStatus?.isActive == true || applyingEdit == id {
            noticeMessage = String(localized: "这场会议还在处理中，完成后再试一次")
            return false
        }
        return true
    }

    func retranscribe() {
        guard let id = selection, readyForAction(id) else { return }
        guard detail?.meeting.hasAudio == true else {
            noticeMessage = cloudAudioProblem([id]) ?? String(localized: "这场会议没有录音，没办法重新转录")
            return
        }
        perform { try db.enqueue(id, kind: .transcribe) }
        runner.wake()
    }

    /// 「更多 → 重新识别说话者…」（design §23.4）：按下时检查能不能做（R22.4），可以才打开选人数的窗口
    func requestRediarize() {
        guard let id = selection, readyForAction(id) else { return }
        if let problem = rediarizeProblem(id) {
            noticeMessage = problem
            return
        }
        rediarizeMeetingId = id
        showRediarizeSheet = true
    }

    private func rediarizeProblem(_ id: Int64) -> String? {
        guard let detail, detail.meeting.id == id else { return nil }
        if !detail.meeting.hasAudio { return cloudAudioProblem([id]) ?? String(localized: "这场会议没有录音，没办法重新识别说话者") }
        if !detail.segments.contains(where: { $0.kind == "final" }) { return String(localized: "还没有正式逐字稿，转录完成后再试一次") }
        if detail.segments.contains(where: { $0.channel != nil }) { return String(localized: "这场会议是分声道转录的，请用「重新转录」") }
        if (try? db.hasActiveJob(id, kind: .rediarize)) == true { return String(localized: "已经在重新识别说话者了") }
        return nil
    }

    /// 选人数的窗口按「开始」（DEBUG 的 rediarize 也用这个）：记住人数（R22.3），排重新识别的工作
    func rediarize(meetingId: Int64, minSpeakers: Int?) {
        if helperResult?.meetingId == meetingId { helperResult = nil }
        perform { try db.setMinSpeakers(meetingId, minSpeakers); try db.enqueue(meetingId, kind: .rediarize) }
        runner.wake()
    }
}
