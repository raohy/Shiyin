import AppKit
import Foundation
import GRDB
import os

/// 录音的操作：开始、停止、定时停止、录完之后、快捷键、换麦克风（R1、R2；AppModel 照功能分档，2026-12-01）
extension AppModel {
    // MARK: 录音（R1、R2）

    func toggleRecording() {
        if recorder.isRecording { recorder.stop() } else { startRecording() }
    }

    func startRecording() {
        guard !recorder.isRecording, !recorder.isAskingPermission else { return }
        MeetingPromptPanel.shared.close()
        RecordingIsland.shared.closePrompt()
        #if DEBUG
        // 启动参数 -debugRecordFile <音档>：开始录音改用模拟录音，验证时不要真的用用户的麦克风录（design §21.7）
        if let file = UserDefaults.standard.string(forKey: "debugRecordFile") {
            startSimulatedRecording(file: URL(fileURLWithPath: file), speed: 1, both: false)
            return
        }
        #endif
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let now = Date()
        do {
            let meeting: Meeting
            if var prepared = try selectedPreparedMeeting() {
                prepared.source = "recording"
                prepared.channels = AppSettings.recordSource
                prepared.meetingDate = DateText.string(now)
                try db.updateMeeting(prepared)
                meeting = prepared
            } else {
                meeting = try db.insertMeeting(Meeting(
                    meetingDate: DateText.string(now), sourceFilename: String(localized: "录音 \(formatter.string(from: now))"),
                    templateId: AppSettings.defaultTemplate, source: "recording", channels: AppSettings.recordSource,
                    folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                    audioExtension: nil)
            }
            recorder.start(meetingId: meeting.id!, language: meeting.meetingLanguage)
            reload()
            showTrash = false
            selection = meeting.id
            tab = .transcript
        } catch {
            errorMessage = String(localized: "没办法开始录音：\(error.localizedDescription)")
        }
    }

    /// 定时停止（design §84、R110）：从现在起几分钟后
    func setStopTimer(minutes: Int) {
        setStopTimer(Date().addingTimeInterval(TimeInterval(minutes * 60)))
    }

    /// 设置、取消（nil）定时停止；倒数中改了时间也收起倒数的提醒
    func setStopTimer(_ date: Date?) {
        recorder.setStopTimer(date)
        closeStopTimerPrompt()
    }

    /// 倒数中的「继续录」（R110.3）：取消定时，照常录下去
    func continueAfterStopTimer() { setStopTimer(nil) }

    /// 时间到了、开始倒数（R110.3、design §84）：分流同 showMeetingPrompt。录音岛打开时由岛倒数；
    /// 岛关掉时有通知权限用通知（带按钮），没有用右上角的小窗口（不倒数）
    func showStopTimerPrompt() {
        guard let deadline = recorder.stopCountdown, let meetingId = recorder.meetingId else { return }
        let actions: [(id: String, title: String, action: () -> Void)] = [
            ("continue", String(localized: "继续录"), { [weak self] in self?.continueAfterStopTimer() }),
            ("stop", String(localized: "停止并转录"), { [weak self] in self?.recorder.stop() }),
        ]
        let countdown: (Int) -> String = { String(localized: "已到设置的时间，\($0) 秒后停止录音") }
        let seconds = Int(Recorder.stopCountdownSeconds)
        if RecordingIsland.isEnabled {
            RecordingIsland.shared.showPrompt(nil, actions: actions, message: countdown(seconds), deadline: deadline, countdown: countdown)
            return
        }
        Task {
            if await notifier.isAuthorized() {
                notifier.stopTimerPrompt(meetingId: meetingId, seconds: seconds)
            } else if recorder.stopCountdown != nil {
                MeetingPromptPanel.shared.show(nil, actions: actions, message: countdown(seconds))
            }
        }
    }

    /// 收起岛上、小窗口里定时停止的提醒（会议 app 的提醒不动）
    private func closeStopTimerPrompt() {
        if let prompt = RecordingIsland.shared.state.prompt, prompt.prompt == nil { RecordingIsland.shared.closePrompt() }
        if MeetingPromptPanel.shared.showsStopTimer { MeetingPromptPanel.shared.close() }
    }

    func openStopTimerSheet() {
        guard recorder.isRecording else { return }
        openMainWindow?()
        showStopTimerSheet = true
    }

    #if DEBUG
    /// 只在 DEBUG：用音频档模拟录音（shiyinctl record-sim）
    func startSimulatedRecording(file: URL, speed: Double, both: Bool, systemSilent: Bool = false, stereo: Bool = false, systemOnly: Bool = false) {
        guard !recorder.isRecording else { return }
        let meeting: Meeting
        do {
            if var prepared = try selectedPreparedMeeting() {
                prepared.source = "recording"
                prepared.channels = both ? "both" : systemOnly ? "system" : "mic"
                try db.updateMeeting(prepared)
                meeting = prepared
            } else {
                meeting = try db.insertMeeting(Meeting(
                    meetingDate: DateText.string(Date()), sourceFilename: String(localized: "模拟录音"), source: "recording",
                    channels: both ? "both" : systemOnly ? "system" : "mic", folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                    audioExtension: nil)
            }
        } catch { errorMessage = error.localizedDescription; return }
        recorder.startSimulated(meetingId: meeting.id!, file: file, speed: speed, both: both, systemSilent: systemSilent, stereo: stereo,
                                systemOnly: systemOnly, language: meeting.meetingLanguage)
        reload()
        selection = meeting.id
    }
    #endif

    /// 录音结束：把录音档接到会议上并排转录（R2.5）
    func recordingFinished(_ result: Recorder.Result) {
        coach.stop()
        defer { meetingEndStopped = nil }
        MeetingPromptPanel.shared.close()   // 还开着的「要停止录音吗？」不用了
        closeStopTimerPrompt()   // 定时停止的倒数（按了停止、倒数完）
        GlobalHotKey.shared.setBookmarkEnabled(false)   // 不录音时不占用 ⌃⌥⌘B、⌃⌥⌘S、⌃⌥⌘T
        GlobalHotKey.shared.setScreenshotEnabled(false)
        GlobalHotKey.shared.setSubtitleEnabled(false)
        GlobalHotKey.shared.setMicEnabled(false)
        // 麦克风暂停的时段（R116.7）：逐字稿标示用
        if !result.micPauses.isEmpty { try? db.setMicPauses(result.meetingId, result.micPauses) }
        liveTranslator.stop()
        syncSubtitles()
        do {
            if let error = result.error {
                errorMessage = error
                UsageStats.shared.failed(.recording)
            }
            guard var meeting = try db.meeting(result.meetingId) else { return }
            // 只有文件本身确实几乎是空的（不到 0.5 秒的音频）才当作没录到东西；
            // 不能只看 duration，万一计算出错会把整场录音删掉
            let bytes = (result.file.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int }) ?? 0
            guard let file = result.file, bytes > 44 + Int(CaptureFormat.sampleRate) else {
                if let file = result.file { try? FileManager.default.removeItem(at: file) }
                try preservePreparationOrDelete(result.meetingId)
                reload()
                return
            }
            let destination = Paths.audioDir.appendingPathComponent("\(result.meetingId).wav")
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            let original = meeting
            do {
                meeting.audioFile = destination.lastPathComponent
                if result.duration > 0 { meeting.durationSeconds = Int(result.duration.rounded()) }
                try db.updateMeeting(meeting)
                // 没人说话太久而自动停止：只转录到最后说话后 15 秒（design §35.3、R48.3）
                let until = result.idleSince.map { $0 + 15 }.flatMap { $0 < result.duration ? $0 : nil }
                let payload = until.flatMap { try? JSONEncoder().encode(TranscribePayload(until: $0)) }.map { String(decoding: $0, as: UTF8.self) }
                try db.enqueue(result.meetingId, kind: .transcribe, payload: payload)
                if result.idleSince != nil { notifier.idleStopped(meetingId: result.meetingId, title: meeting.displayTitle) }
                if result.scheduled { notifier.timerStopped(meetingId: result.meetingId, title: meeting.displayTitle) }
                // 动态（design §123.1）：自动停止的写原因
                let reason = result.idleSince != nil ? "idle" : result.scheduled ? "timer" : meetingEndStopped == result.meetingId ? "meetingEnd" : nil
                ActivityLog.shared.recorded(meetingId: result.meetingId, title: meeting.displayTitle, reason: reason)
                UsageStats.shared.recorded(seconds: result.duration)
            } catch {
                // 数据库写不进去（磁盘满时常一起发生）：搬回 recording/，下次打开由复原流程接回（design §20.3）。
                // 会议已经改到一半的话改回去，不要指向搬走的文件
                try? FileManager.default.moveItem(at: destination, to: file)
                try? db.updateMeeting(original)
                throw error
            }
            runner.wake()
            reload()
            selection = result.meetingId
        } catch {
            errorMessage = String(localized: "录音存档失败：\(error.localizedDescription)（文件还在 \(result.file?.path ?? "")）")
        }
    }

    /// 草稿记录（design §21.3、R19.1）：实时识别收尾后，录音够长、实时逐字稿够多、会自动整理时，
    /// 转录的同时先用实时逐字稿整理一份草稿
    func enqueueDraftNotes(meetingId: Int64, duration: Double) {
        guard duration >= Self.draftMinimumSeconds, AppSettings.autoSummarize, AppSettings.summarizerReady,
              let meeting = try? db.meeting(meetingId), meeting.hasAudio, meeting.notes == nil,
              let live = try? db.segments(meetingId, kind: "live"),
              live.reduce(0, { $0 + $1.text.count }) >= 100 else { return }
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(draft: true))) ?? Data(), as: UTF8.self)
        do {
            try db.enqueue(meetingId, kind: .summarize, payload: payload)
            runner.wake()
        } catch { log.error("enqueue draft notes failed: \(error.localizedDescription)") }
    }

    /// 录音太短就不整理草稿：转录很快，等正式版就好
    static var draftMinimumSeconds: Double {
        #if DEBUG
        // 启动参数 -debugDraftMinimumSeconds 10：验证时不用真的录 3 分钟
        if UserDefaults.standard.object(forKey: "debugDraftMinimumSeconds") != nil {
            return UserDefaults.standard.double(forKey: "debugDraftMinimumSeconds")
        }
        #endif
        return 180
    }

    /// 启动时处理上次没正常结束的录音（R1.5）
    func recoverRecordings() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.recordingDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "wav" {
            do {
                try WAVRepair.repair(file)
                // 文件名是 <会议id>-<uuid>.wav；找不到会议就建一场新的
                let id = Int64(file.deletingPathExtension().lastPathComponent.split(separator: "-").first ?? "")
                if let id, var meeting = try db.meeting(id) {
                    let destination = Paths.audioDir.appendingPathComponent("\(id).wav")
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: file, to: destination)
                    let original = meeting
                    do {
                        meeting.audioFile = destination.lastPathComponent
                        if meeting.title.isEmpty { meeting.title = String(localized: "复原的录音") }
                        try db.updateMeeting(meeting)
                        try db.enqueue(id, kind: .transcribe)
                    } catch {
                        // 搬回 recording/、会议改回去，下次打开再试（design §20.6）
                        try? FileManager.default.moveItem(at: destination, to: file)
                        try? db.updateMeeting(original)
                        throw error
                    }
                } else {
                    try Importer.importFile(file, options: ImportOptions(title: String(localized: "复原的录音"), sourceName: String(localized: "复原的录音.wav")),
                                            db: db, move: true)
                }
                noticeMessage = String(localized: "找到上次没有正常结束的录音，已经复原并开始转录。")
            } catch {
                log.error("recover recording failed: \(error.localizedDescription)")
            }
        }
        // 录音中途当掉、连录音档都没有的空会议（design §20.6）。直接查数据库（这时 meetings 还没加载）；
        // recording/ 里还有录音档的会议是这次没复原成功的，留着下次再试
        let remaining = Set(((try? FileManager.default.contentsOfDirectory(at: Paths.recordingDir, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { Int64($0.deletingPathExtension().lastPathComponent.split(separator: "-").first ?? "") })
        for id in (try? db.emptyRecordingMeetings()) ?? [] where !remaining.contains(id) && recorder.meetingId != id {
            try? db.deleteMeeting(id)
        }
    }

    func cleanUpPreviousRun() {
        if let leftovers = try? FileManager.default.contentsOfDirectory(at: Paths.tmpDir, includingPropertiesForKeys: nil) {
            leftovers.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    /// ⌃⌥⌘B：在其他 app 里标记重点，菜单列图标换成星号 1 秒。录音中拾音不出声：用喇叭时提示音会被录进去（GitHub #47、D243）
    func bookmarkFromHotKey() {
        guard recorder.isRecording, let id = recorder.meetingId else { return }
        addBookmark(at: recorder.elapsed, meetingId: id)
        bookmarkFlash = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            bookmarkFlash = false
        }
    }

    /// ⌃⌥⌘M（R116.6、design §90.1）：在别的 app 里暂停或继续录麦克风，菜单列、录音岛看得到暂停中；只有一个音源时不做事。
    /// 不出声（同标记重点，D243）
    func micFromHotKey() {
        guard recorder.isRecording, recorder.canPauseMic else { return }
        recorder.setMicPaused(!recorder.micPaused)
    }

    var menuBarSymbol: String {
        if bookmarkFlash { return "star.circle.fill" }
        if screenFlash { return "camera.circle.fill" }
        // 收音提醒还在时换成警示的样子（R42.2），按「知道了」或提示消失就换回来。
        // 图标同提示列（mic.badge.exclamationmark 不是系统有的 SF Symbol，4.1～4.8.1 菜单列在这时是空白的）
        if recorder.isRecording {
            if let hint = recorder.levelHint { return hint.symbol }
            if recorder.micHint != nil || recorder.idlePrompt { return "mic.badge.xmark" }
            // 麦克风暂停中（R116.6）：在别的 app 里也看得到
            return recorder.micPaused ? "mic.slash.circle.fill" : "record.circle.fill"
        }
        if runner.isBusy || queuedCount > 0 { return "waveform.circle.fill" }
        return "waveform"
    }

    /// 收音提醒第一次出现（R42.1、design §31.5）：拾音不是最前面的 app、或主窗口没开时送通知，点了打开录音中的会议。
    /// 每场每种最多一次由 Recorder 管；拾音在前面时只有录音画面和菜单列的提示
    func levelHintAppeared(_ hint: Recorder.LevelHint) {
        // 录音岛打开时提醒在岛上，不另外送通知（design §57.2、R81.4）
        guard let id = recorder.meetingId, !mainWindowInFront, !RecordingIsland.isEnabled else { return }
        notifier.levelHint(recorder.text(for: hint), kind: hint.rawValue, meetingId: id)
    }

    /// 用蓝牙耳机的麦克风录现场会议（design §38.4、R58.3）：通知的规则同收音提醒
    func micHintAppeared(_ hint: Recorder.MicHint) {
        guard let id = recorder.meetingId, !mainWindowInFront, !RecordingIsland.isEnabled else { return }
        notifier.levelHint(hint.text, kind: "bluetooth", meetingId: id)
    }

    private var mainWindowInFront: Bool {
        NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }
    }

    /// 换麦克风（design §38.2、§38.3、R58）：录音中就接着用新的这支录；没在录音时只改设置。提示让人知道选到了
    func switchMicrophone(_ uid: String) {
        let monitor = MicrophoneMonitor.shared
        recorder.switchMicrophone(uid: uid)
        let name = monitor.resolve(uid)?.name ?? ""
        if recorder.isRecording {
            noticeMessage = uid.isEmpty ? String(localized: "已改用系统默认的麦克风（\(name)），之后的录音也用系统默认")
                : String(localized: "已改用 \(name)，之后的录音也用这支")
        } else {
            noticeMessage = uid.isEmpty ? String(localized: "之后的录音用系统默认的麦克风（\(name)）")
                : String(localized: "之后的录音用 \(name)")
        }
    }
}
