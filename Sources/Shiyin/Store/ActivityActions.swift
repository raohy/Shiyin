import Foundation
#if os(macOS)
import AppKit
#endif

/// 动态（R146、design §123）：拿公告的时机、点了一条要做的事
extension AppModel {
    /// 启动、回到前景、每 15 分钟拿一次公告；新的公告跳通知
    func startActivityPolling() {
        ActivityLog.shared.onNewAnnouncement = { [weak self] item in self?.notifier.announcement(item) }
        notifier.onOpenActivity = { [weak self] id in self?.openActivity(focus: id) }
        Task {
            while !Task.isCancelled {
                await ActivityLog.shared.refreshAnnouncements()
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await ActivityLog.shared.refreshAnnouncements() }
        }
    }

    /// 打开动态（点了公告的通知、推播）：focus 是要展开的那一条
    func openActivity(focus: String?) {
        openMainWindow?()
        activityFocus = focus
        showActivity = true
        Task { await ActivityLog.shared.refreshAnnouncements(force: true) }
    }

    /// 点了动态的一条：会议的打开那场、分享的打开「与我分享」那一场（公告在原地展开，不走这里）
    func openActivityItem(_ item: ActivityLog.Item) {
        if let shareId = item.shareId {
            notifier.onOpenShare?(shareId)
        } else if let id = item.meetingId, (try? db.meeting(id)) != nil {
            reveal(id)
        }
    }
}

/// iCloud 同步（R147.7、design §124.4）
extension AppModel {
    /// 导入菜单的「iCloud 同步」：还没打开时打开设置的账号页，打开了马上同步一轮
    func syncICloudNow() {
        guard ICloudSync.shared.account != nil, CloudRecords.icloud.enabled else {
            // 设置记住的页面改成账号，再打开设置窗口（同 OpenWindowAction.settings）
            UserDefaults.standard.set(SettingsPage.enterprise.rawValue, forKey: SettingsPage.storageKey)
            openWindowById?(SettingsPage.windowID)
            return
        }
        Task {
            await CloudRecords.icloud.sync()
            noticeMessage = String(localized: "已经跟 iCloud 同步")
        }
    }
}
