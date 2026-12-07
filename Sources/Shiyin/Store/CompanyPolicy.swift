import Foundation
import GRDB

/// 照公司服务器的设置做（R142、design §114）：公司规定的文字、员工端的资料保留、导出浮水印的文字。
/// 只看登录公司服务器的账号（拾音云端、没登录时什么都不做）
enum CompanyPolicy {
    /// 现在套用的账号：公司的服务器才算
    @MainActor static var account: EnterpriseServer.Account? {
        guard let account = EnterpriseServer.shared.account, account.cloud != true else { return nil }
        return account
    }

    /// 账号页「公司规定」的每一条（R142.3）
    static func lines(_ account: EnterpriseServer.Account) -> [String] {
        guard account.cloud != true else { return [] }
        var lines: [String] = []
        if let days = account.deviceRetention?.audioDays, days > 0 {
            lines.append(String(localized: "录音保留 \(days) 天，之后自动删除录音档"))
        }
        if let days = account.deviceRetention?.meetingDays, days > 0 {
            lines.append(String(localized: "会议保留 \(days) 天，之后移到垃圾桶"))
        }
        if account.watermark != nil { lines.append(String(localized: "导出的 PDF、Word 会加上浮水印")) }
        return lines
    }

    // MARK: 员工端的资料保留（R142.2、design §114.3）

    /// 会议的日期（当天的 0 点）；没有日期的用建立的时间
    static func date(_ meeting: Meeting) -> Date? { DateText.date(meeting.meetingDate) ?? ISO8601DateFormatter().date(from: meeting.createdAt) }

    /// 会议日期超过 days 天了没（会议日期 + days 天 ≤ now）
    static func older(_ meeting: Meeting, than days: Int, now: Date) -> Bool {
        guard let date = date(meeting) else { return false }
        return date.addingTimeInterval(Double(days) * 86_400) <= now
    }

    /// 录音还剩几天会被删（0 是今天）；没有规定、没有录音是 nil
    static func audioDaysLeft(_ meeting: Meeting, policy: EnterpriseServer.DeviceRetention?, now: Date = Date()) -> Int? {
        guard let days = policy?.audioDays, days > 0, !meeting.audioFile.isEmpty, let date = date(meeting) else { return nil }
        let deadline = date.addingTimeInterval(Double(days) * 86_400)
        return max(0, Int((deadline.timeIntervalSince(now) / 86_400).rounded(.up)))
    }

    struct RetentionResult: Equatable {
        var audioRemoved: [Int64] = []
        var trashed: [Int64] = []
    }

    /// 照天数处理：超过 audioDays 的删录音档（逐字稿、记录留着；编辑前的快照有录音，一起删），超过 meetingDays 的移到垃圾桶。
    /// skip：录音中、有转录或整理工作还没完成的会议
    static func applyRetention(db: AppDatabase, policy: EnterpriseServer.DeviceRetention, skip: Set<Int64>, now: Date = Date()) throws -> RetentionResult {
        var result = RetentionResult()
        let busy = skip.union(try db.meetingsWithPendingJobs())
        let meetings = try db.meetingsNotTrashed()
        if let days = policy.meetingDays, days > 0 {
            for meeting in meetings where older(meeting, than: days, now: now) {
                // 录音中的会议（source 是 recording、还没有录音档）不动
                guard let id = meeting.id, !busy.contains(id), !(meeting.source == "recording" && meeting.audioFile.isEmpty) else { continue }
                try db.setTrashed(id, true)
                result.trashed.append(id)
            }
        }
        // 录音的规则也管垃圾桶里的会议：不然移到垃圾桶的录音还会多留 30 天
        if let days = policy.audioDays, days > 0 {
            for meeting in try db.meetingsIncludingTrash() where older(meeting, than: days, now: now) {
                guard let id = meeting.id, !busy.contains(id), !meeting.audioFile.isEmpty else { continue }
                try? FileManager.default.removeItem(at: meeting.audioURL)
                if let edit = try db.editRecord(id) {
                    if !edit.audioFile.isEmpty { try? FileManager.default.removeItem(at: Paths.audioDir.appendingPathComponent(edit.audioFile)) }
                    try db.deleteEditRecord(id)
                }
                try db.clearAudio(id)
                result.audioRemoved.append(id)
            }
        }
        return result
    }

    // MARK: 导出浮水印（R142.4、design §114.4）

    /// 浮水印的字：模板换成公司名称、自己的名字、邮箱、导出时间（本机时区）
    static func watermarkText(_ template: String, company: String, name: String, email: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return template.replacingOccurrences(of: "{company}", with: company)
            .replacingOccurrences(of: "{name}", with: name.isEmpty ? email : name)
            .replacingOccurrences(of: "{email}", with: email)
            .replacingOccurrences(of: "{time}", with: formatter.string(from: date))
    }

    /// 这次导出要加的浮水印（公司打开时）；没有是 nil
    struct Mark: Equatable {
        var text: String
        var diagonal: Bool
    }

    @MainActor static func watermark(date: Date = Date()) -> Mark? {
        guard let account, let mark = account.watermark else { return nil }
        return Mark(text: watermarkText(mark.text, company: account.companyName, name: account.name, email: account.email, date: date),
                    diagonal: mark.diagonal != false)
    }
}

extension AppDatabase {
    /// 有转录、整理工作还没完成的会议（资料保留不动它们）
    func meetingsWithPendingJobs() throws -> Set<Int64> {
        try pool.read { db in Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT meeting_id FROM jobs WHERE status IN ('queued', 'running')")) }
    }

    /// 不在垃圾桶里的会议
    func meetingsNotTrashed() throws -> [Meeting] {
        try pool.read { db in try Meeting.filter(Column("deleted_at") == nil).fetchAll(db) }
    }

    func meetingsIncludingTrash() throws -> [Meeting] {
        try pool.read { db in try Meeting.fetchAll(db) }
    }

    #if DEBUG
    func debugSetMeetingDate(_ id: Int64, _ date: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE meetings SET meeting_date = ? WHERE id = ?", arguments: [date, id]) }
    }
    #endif

    /// 录音档删掉之后：会议变成没有录音（同导入纯文字的会议，没有播放器）
    func clearAudio(_ id: Int64) throws {
        try pool.write { db in try db.execute(sql: "UPDATE meetings SET audio_file = '' WHERE id = ?", arguments: [id]) }
    }
}
