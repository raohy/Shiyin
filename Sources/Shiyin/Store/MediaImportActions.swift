import Foundation

/// 从网址导入视频、音档（R156、design §131.5）
extension AppModel {
    /// 「从网址导入」的预览按了「导入」：建好这场会议（还没有录音）、排下载工作，选到它
    func importMedia(_ link: MediaLink, info: MediaInfo, templateId: String, language: MeetingLanguage) {
        guard AppSettings.mediaImportConsented else { return }
        let payload = MediaImport.Payload(url: link.url.absoluteString, direct: link.isDirect)
        var created: Int64?
        guard perform(.all, {
            let title = info.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let meeting = try db.insertMeeting(Meeting(
                // 直接的链接标题是文件名：同导入录音不锁，整理后换成整理工具给的标题（5.8.0 发版前的 code review）
                title: title, titleLocked: !title.isEmpty && !link.isDirect, meetingDate: info.uploadDate ?? DateText.string(Date()),
                sourceFilename: title, templateId: templateId, source: "url", sourceUrl: link.url.absoluteString,
                folderId: currentFolder, language: language.rawValue), audioExtension: nil)
            do {
                try db.enqueue(meeting.id!, kind: .download, payload: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
            } catch {
                // 排不进下载工作：收掉这场空的会议，不然侧栏留一场没有录音、也不能重新下载的（同导入录音，design §20.6）
                try? db.deleteMeeting(meeting.id!)
                throw error
            }
            created = meeting.id
        }) else { return }
        log.info("media import from \(info.site, privacy: .public)")
        runner.wake()
        showTrash = false
        selection = created
    }

    /// 撤回同意后按「重新下载」（R156.3）：弹窗重新同意、预览，按「导入」重新下载原本那一场，模板、语言照弹窗选的
    /// （弹窗一开始是这场原本的）；网址改过的话来源也跟着改
    func retryDownload(_ meetingId: Int64, link: MediaLink, templateId: String, language: MeetingLanguage) {
        guard AppSettings.mediaImportConsented else { return }
        let payload = MediaImport.Payload(url: link.url.absoluteString, direct: link.isDirect)
        guard perform(.all, {
            try db.setTemplate(meetingId, templateId: templateId)
            try db.setLanguage(meetingId, language)
            try db.setSourceUrl(meetingId, link.url.absoluteString)
            try db.enqueue(meetingId, kind: .download, payload: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
        }) else { return }
        runner.wake()
    }

    /// 撤回同意（R156.3）：排着的、下载中的下载都取消，之后要「重新下载」再同意一次
    func withdrawMediaImportConsent() {
        AppSettings.setMediaImportConsent(false)
        let meetings = Set(((try? db.activeJobs()) ?? []).filter { $0.kind == .download }.map(\.meetingId))
        meetings.forEach { runner.cancel(meetingId: $0) }
        log.info("media import consent withdrawn, \(meetings.count) downloads cancelled")
    }
}
