import Foundation
import UserNotifications

/// 系统通知（design §10、R12）。没有授权就不发，其他功能不受影响。
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((Int64) -> Void)?
    /// 检测到会议的通知按钮（design §21.7）：动作（start、mute、stop、continue）、哪个 app
    var onMeetingAction: ((String, String) -> Void)?
    /// 忘了停止录音的通知按钮（design §35.2）：stop、continue
    var onIdleAction: ((String) -> Void)?
    /// 定时停止倒数的通知按钮（design §84）：stop、continue
    var onStopTimerAction: ((String) -> Void)?
    /// 正在录音：其他通知不出声（D243：用喇叭时提示音会被麦克风录进会议）。AppModel 设
    var isRecording: () -> Bool = { false }
    #if DEBUG
    /// 验证用：最近要发的通知内容（没有通知权限时也记录）
    private(set) var recent: [[String: Any]] = []
    /// 验证用：最近发的通知有没有声音（D243：录音中只有录音的提示出声），新的在前
    private(set) var sounds: [String] = []
    #endif

    func activate() {
        UNUserNotificationCenter.current().delegate = self
        let start = UNNotificationCategory(identifier: "MEETING_START", actions: [
            UNNotificationAction(identifier: "start", title: String(localized: "开始录音"), options: []),
            UNNotificationAction(identifier: "mute", title: String(localized: "不要再提醒这个 app"), options: []),
        ], intentIdentifiers: [])
        let stop = UNNotificationCategory(identifier: "MEETING_STOP", actions: [
            UNNotificationAction(identifier: "stop", title: String(localized: "停止并转录"), options: []),
            UNNotificationAction(identifier: "continue", title: String(localized: "继续录"), options: []),
        ], intentIdentifiers: [])
        let idle = UNNotificationCategory(identifier: "IDLE_PROMPT", actions: [
            UNNotificationAction(identifier: "stop", title: String(localized: "停止录音"), options: []),
            UNNotificationAction(identifier: "continue", title: String(localized: "继续录"), options: []),
        ], intentIdentifiers: [])
        let stopTimer = UNNotificationCategory(identifier: "STOP_TIMER", actions: [
            UNNotificationAction(identifier: "stop", title: String(localized: "停止并转录"), options: []),
            UNNotificationAction(identifier: "continue", title: String(localized: "继续录"), options: []),
        ], intentIdentifiers: [])
        UNUserNotificationCenter.current().setNotificationCategories([start, stop, idle, stopTimer])
    }

    func isAuthorized() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    /// 检测到会议（design §21.7）
    func meetingPrompt(_ prompt: MeetingDetector.Prompt) {
        let content = UNMutableNotificationContent()
        switch prompt {
        case .start(let app):
            content.title = String(localized: "\(app.name) 正在开会")
            content.body = String(localized: "要开始录音吗？")
            content.categoryIdentifier = "MEETING_START"
            content.userInfo = ["bundle": app.bundleID]
        case .stop(let app):
            content.title = String(localized: "会议好像结束了")
            content.body = AppSettings.autoStopOnMeetingEnd ? String(localized: "\(AppSettings.meetingEndCountdown) 秒后自动停止录音并转录")
                                                            : String(localized: "要停止录音并转录吗？")
            content.categoryIdentifier = "MEETING_STOP"
            content.userInfo = ["bundle": app.bundleID]
        }
        content.sound = .default
        post(content, recordingPrompt: true)
    }

    /// 收音提醒（R42.1、design §31.5）：内容跟录音画面同一句，点了打开录音中的会议
    /// `kind` 是提示的种类（silent、quiet、noisy、bluetooth），只给 DEBUG 的记录
    func levelHint(_ text: String, kind: String, meetingId: Int64) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "收音提醒")
        content.body = text
        content.categoryIdentifier = "LEVEL_HINT"
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId)]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId, "hint": kind]] + recent).prefix(10))
        #endif
        post(content, recordingPrompt: true)
    }

    /// 录音中很久没人说话（R48.1）：按钮「停止录音」「继续录」，点通知本身打开录音中的会议
    func idlePrompt(meetingId: Int64) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "好像没人在说话了")
        content.body = String(localized: "要停止录音吗？再 15 分钟没人说话会自动停止。")
        content.categoryIdentifier = "IDLE_PROMPT"
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId), "idle": true]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId, "idle": "prompt"]] + recent).prefix(10))
        #endif
        post(content, recordingPrompt: true)
    }

    /// 没人说话太久，自动停止了（R48.2）：点了打开那场会议
    func idleStopped(meetingId: Int64, title: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "已自动停止录音")
        content.body = String(localized: "\(title)：30 分钟没有人说话")
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId)]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId, "idle": "stopped"]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 会议结束、倒数完自动停止录音（R95、design §69）
    func meetingEndStopped(meetingId: Int64, title: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "会议结束，已自动停止录音")
        content.body = title
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId)]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 定时停止的时间到了、开始倒数（R110.3、design §84）：按钮「停止并转录」「继续录」，点通知本身打开录音中的会议
    func stopTimerPrompt(meetingId: Int64, seconds: Int) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "已到设置的时间")
        content.body = String(localized: "\(seconds) 秒后自动停止录音并转录")
        content.categoryIdentifier = "STOP_TIMER"
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId), "stopTimer": true]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId, "timer": "countdown"]] + recent).prefix(10))
        #endif
        post(content, recordingPrompt: true)
    }

    /// 倒数完、自动停止了（R110.4、design §84）
    func timerStopped(meetingId: Int64, title: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "已到设置的时间，自动停止录音")
        content.body = title
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meetingId)]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meetingId, "timer": "stopped"]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 有人通过企业服务器分享了会议（R125.5）：点了打开「与我分享」的那一场
    var onOpenShare: ((String) -> Void)?

    func sharedMeeting(_ item: EnterpriseShares.SharedItem) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(item.from.display)分享了「\(item.title)」给你")
        content.body = item.importedVersion == nil ? String(localized: "在侧栏的「与我分享」导入") : String(localized: "分享的内容更新了，可以再导入一次")
        content.sound = .default
        content.userInfo = ["shareId": item.id]
        ActivityLog.shared.shared(id: item.id, title: item.title, from: item.from.display, updated: item.importedVersion != nil)
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "shareId": item.id]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 共用文件夹不再共用（被移除、建立的人停止共用，design §126.2）：通知一次；点了打开拾音
    func sharedFolderStopped(_ name: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "「\(name)」已经停止共用")
        content.body = String(localized: "你放的会议留在这台电脑的同名文件夹")
        content.sound = .default
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "sharedFolder": name]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 企业服务器连不上太久，自动改在这台电脑转录（R93、design §67）
    func serverFallback(meeting: Meeting) {
        let content = UNMutableNotificationContent()
        // 拾音云端用中性的说法；没有网络时照实说（R164）
        content.title = EnterpriseServer.named(String(localized: "企业服务器连不上，已改在这台电脑转录"),
                                               cloud: NetworkStatus.isOffline ? String(localized: "目前没有网络，已改在这台电脑转录") : String(localized: "拾音云端忙碌中，已改在这台电脑转录"))
        content.body = meeting.displayTitle
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meeting.id ?? 0)]
        ActivityLog.shared.serverFallback(meetingId: meeting.id ?? 0, title: meeting.displayTitle)
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meeting.id ?? 0]] + recent).prefix(10))
        #endif
        post(content)
    }

    func jobFinished(_ job: Job, meeting: Meeting, error: Error?) {
        let content = UNMutableNotificationContent()
        let title = meeting.displayTitle
        // 动态（design §123.1）：同一件事，字在显示时组
        let activity = ActivityLog.shared
        let id = meeting.id ?? 0
        // 从网址导入的下载（R156.7）：下载完接着转录，转录完才通知；失败才发
        if job.kind == .download && error == nil { return }
        if let error {
            content.title = job.kind == .transcribe ? String(localized: "转录失败")
                : job.kind == .download ? String(localized: "下载失败") : String(localized: "整理失败")
            // 只取第一行（design §40.2）：额度用完的第二行是 CLI 的原文，放不下就不要挤进来
            let firstLine = error.localizedDescription.split(whereSeparator: \.isNewline).first.map(String.init) ?? error.localizedDescription
            content.body = String(localized: "\(title)：\(String(firstLine.prefix(60)))")
            activity.jobFinished(job.kind == .transcribe ? .transcribeFailed : job.kind == .download ? .downloadFailed : .summarizeFailed,
                                 meetingId: id, title: title, detail: String(firstLine.prefix(60)))
        } else if job.kind == .transcribe {
            content.title = String(localized: "转录完成")
            content.body = title
            activity.jobFinished(.transcribed, meetingId: id, title: title)
        } else if job.kind == .summarize, let payload = job.payload,
                  (try? JSONDecoder().decode(SummarizePayload.self, from: Data(payload.utf8)))?.draft == true {
            content.title = String(localized: "会议记录草稿好了")
            content.body = String(localized: "\(title)（正式转录完成后会自动更新）")
            activity.jobFinished(.draft, meetingId: id, title: title)
        } else {
            let count = meeting.decodedNotes?.reviewItems.count ?? 0
            content.title = String(localized: "会议记录整理好了")
            content.body = count > 0 ? String(localized: "\(title)，有 \(count) 题待确认") : title
            activity.jobFinished(.summarized, meetingId: id, title: title, detail: count > 0 ? String(count) : nil)
        }
        content.sound = .default
        content.userInfo = ["meetingId": NSNumber(value: meeting.id ?? 0)]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "meetingId": meeting.id ?? 0]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// 服务器的新公告（design §123.2）：点了打开动态、展开那一则
    var onOpenActivity: ((String) -> Void)?

    func announcement(_ item: ActivityLog.Item) {
        guard let announcement = item.announcement else { return }
        let content = UNMutableNotificationContent()
        content.title = announcement.shownTitle
        content.body = announcement.summary
        content.sound = .default
        content.userInfo = ["activity": item.id]
        #if DEBUG
        recent = Array(([["title": content.title, "body": content.body, "activity": item.id]] + recent).prefix(10))
        #endif
        post(content)
    }

    /// recordingPrompt：叫正在录的人注意这场录音的提示（会议结束了、收音、忘了停止、定时停止），录音中照样出声；
    /// 其他的（别场转录完成、分享、公告…）录音中不出声，横幅照常（D243，code review 2026-12-07）
    private func post(_ content: UNMutableNotificationContent, recordingPrompt: Bool = false) {
        if !recordingPrompt && isRecording() { content.sound = nil }
        #if DEBUG
        sounds = Array(([content.sound == nil ? "silent" : "sound"] + sounds).prefix(10))
        // -debugNoNotifications YES：测试版不跳系统通知、不问权限（不打扰用户；要发的内容看 recent、state 的 notifications）
        if UserDefaults.standard.bool(forKey: "debugNoNotifications") { return }
        #endif
        let center = UNUserNotificationCenter.current()
        Task {
            var settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
                settings = await center.notificationSettings()
            }
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            do { try await center.add(request) } catch { log.error("notification failed: \(error.localizedDescription)") }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["meetingId"] as? NSNumber)?.int64Value
        let bundle = response.notification.request.content.userInfo["bundle"] as? String
        let idle = response.notification.request.content.userInfo["idle"] as? Bool ?? false
        let stopTimer = response.notification.request.content.userInfo["stopTimer"] as? Bool ?? false
        let shareId = response.notification.request.content.userInfo["shareId"] as? String
        let activity = response.notification.request.content.userInfo["activity"] as? String
        let action = response.actionIdentifier
        Task { @MainActor in
            let button = action != UNNotificationDefaultActionIdentifier && action != UNNotificationDismissActionIdentifier
            if let bundle, button {
                self.onMeetingAction?(action, bundle)
            } else if idle, button {
                self.onIdleAction?(action)
            } else if stopTimer, button {
                self.onStopTimerAction?(action)
            } else if let shareId {
                self.onOpenShare?(shareId)
            } else if let activity {
                self.onOpenActivity?(activity)
            } else if let id, id > 0 { self.onOpen?(id) }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
