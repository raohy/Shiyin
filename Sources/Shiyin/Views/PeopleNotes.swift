import SwiftUI

// 记录标签页的「人物」（从 NotesTabs.swift 分出来，2026-12-01）

/// 右上角的「编辑」按钮；有上一版时旁边多一颗「复原上一版」（R44.4，原本在「更多」）；左边是「条列｜心智图」（R67）
/// 人物（R92、design §66）：每个人一张：头像、名字、说了多久，重点（时间点、待确认的标记）、负责的待办。
/// 这场的记录还没有每个人的重点时说明原因；有两位以上说话者时可以只补上这一段（其他段落不动）
struct PeopleNotes: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail
    let notes: MeetingNotes

    var body: some View {
        if notes.people.contains(where: { !$0.points.isEmpty }) {
            let spoken = spokenSeconds
            let total = spoken.values.reduce(0, +)
            VStack(alignment: .leading, spacing: 16) {
                // 每个人一张卡片（design §101.1）
                ForEach(Array(notes.people.enumerated()), id: \.offset) { p, person in
                    if !person.points.isEmpty { NotesCard { card(p, person, spoken: spoken, total: total) } }
                }
            }
            .padding(.top, 10)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if detail.speakers.count < 2 {
                    Text("这场会议只有一位说话者（或没有识别说话者），没有依人物整理的重点。").foregroundStyle(.secondary)
                } else {
                    Text("这场的会议记录还没有每个人的重点。").foregroundStyle(.secondary)
                    Button("产生每个人的重点", systemImage: "person.2") { model.generatePeopleNotes() }
                        .disabled(model.detailStatus?.isActive == true)
                        .help(model.detailStatus?.isActive == true ? String(localized: "正在处理这场会议，完成后才能产生")
                              : String(localized: "用整理工具依说话者整理每个人的重点；摘要、决议、待办这些段落不会变"))
                }
            }
            .contentFont()
            .padding(.top, 10)
        }
    }

    private func card(_ p: Int, _ person: MeetingNotes.Person, spoken: [Int: Double], total: Double) -> some View {
        let idx = speakerIdx(person.name)
        let owned = notes.actionItems.enumerated().filter { owns($0.element.owner, person.name) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PersonAvatar(name: person.name, color: idx.map(Color.speaker) ?? Color.person(person.name),
                             size: 30, isMe: idx != nil && idx == detail.selfIdx)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name).contentTitleFont(16)
                    if let idx, let seconds = spoken[idx], total > 0 {
                        Text("说了 \(TimeFormat.duration(Int(seconds.rounded())))（\(Int((seconds / total * 100).rounded()))%）")
                            .contentFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ItemList(items: person.points, detail: detail) { .person(p, $0) }
            if !owned.isEmpty {
                Text("负责的待办").contentFont(.callout).foregroundStyle(.secondary).padding(.top, 4)
                ItemList(items: owned.map { MeetingNotes.Item(text: dueText($0.element), time: $0.element.time) }, detail: detail) {
                    .actionItems(owned[$0].offset)
                }
            }
        }
    }

    /// 每位说话者在正式逐字稿里说了几秒
    private var spokenSeconds: [Int: Double] {
        var seconds: [Int: Double] = [:]
        for s in detail.segments where s.kind == "final" {
            if let idx = s.speaker { seconds[idx, default: 0] += max(0, s.end - s.start) }
        }
        return seconds
    }

    /// 名字对到哪一位说话者（不分大小写、去头尾空白）；对不到是 nil，头像照名字算颜色（同人物页）
    private func speakerIdx(_ name: String) -> Int? {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.speakers.first { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(target) == .orderedSame }?.key
    }

    /// 负责人跟名字一样或包含名字（不分大小写，同人物页的待办，R85.3）
    private func owns(_ owner: String, _ name: String) -> Bool {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !target.isEmpty && owner.range(of: target, options: .caseInsensitive) != nil
    }

    private func dueText(_ item: MeetingNotes.ActionItem) -> String {
        item.due.isEmpty ? item.task : String(localized: "\(item.task)（期限 \(item.due)）")
    }
}
