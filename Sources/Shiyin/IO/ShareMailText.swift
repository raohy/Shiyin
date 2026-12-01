import Foundation

/// 用邮件分享导出的文件时预先填好的标题和内文（R134、design §108）：界面语言
enum ShareMailText {
    /// 官网（R134.4）：英文界面连到英文版
    static var website: String {
        MeetingLanguage.interface == .en ? "https://shiyin.weibuilds.com/en/" : "https://shiyin.weibuilds.com/"  // l10n-skip
    }

    /// 「<会议名称>（<日期>）」
    static func subject(meeting: Meeting) -> String {
        String(localized: "\(meeting.displayTitle)（\(meeting.meetingDate)）")
    }

    static func body(item: ExportItem, meeting: Meeting) -> String {
        let title = meeting.displayTitle, date = meeting.meetingDate
        switch item {
        case .package:
            let contents = meeting.hasAudio ? String(localized: "会议记录、逐字稿和录音") : String(localized: "会议记录和逐字稿")
            return String(localized: "附件是「\(title)」（\(date)）的拾音会议档。装了拾音的话直接打开，\(contents)都会导入。")
                + "\n\n" + String(localized: "还没有拾音：\(website)")
        case .notes:
            let intro = String(localized: "附件是「\(title)」（\(date)）的会议记录。")
            let summary = (meeting.decodedNotes?.summary ?? []).map(\.text).filter { !$0.isEmpty }
            guard !summary.isEmpty else { return intro }
            return intro + "\n\n" + String(localized: "摘要：") + "\n" + summary.map { "・" + $0 }.joined(separator: "\n")  // l10n-skip
        case .mindMap:
            return String(localized: "附件是「\(title)」（\(date)）的心智图。")
        case .transcript:
            return String(localized: "附件是「\(title)」（\(date)）的逐字稿。")
        case .audio:
            return String(localized: "附件是「\(title)」（\(date)）的录音。")
        }
    }
}
