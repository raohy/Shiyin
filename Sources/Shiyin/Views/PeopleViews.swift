import SwiftUI

/// 侧栏的一个人（design §60.2、R85.1）：头像、名字、一起开过几场和最近一场
struct PersonRow: View {
    let person: PersonOverview

    var body: some View {
        HStack(spacing: 10) {
            PersonAvatar(name: person.name, color: Color.person(person.name), size: 26, isMe: person.isMe, scales: false)
            VStack(alignment: .leading, spacing: 1) {
                Text(person.isMe ? String(localized: "\(person.name)（我）") : person.name).lineLimit(1)
                Text(PersonPage.summaryLine(person)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 人物页（design §60.2、R85.2）：一起开过的会议、他负责的待办，在这里改名、合并、删除声音特征
struct PersonPage: View {
    @Environment(AppModel.self) private var model
    let person: PersonOverview
    @State private var meetings: [PersonMeeting] = []
    @State private var items: [PersonActionItem] = []

    var body: some View {
        ReadingColumn {
            header
            NotesSection(title: String(localized: "负责的待办")) {
                if !items.isEmpty {
                    Button("加到提醒事项", systemImage: "checklist") { model.addPersonItemsToReminders(items) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .font(.callout)
                        .disabled(model.addingReminders)
                        .help("把这些待办加到「提醒事项」app 的「\(Reminders.listTitle)」列表，加过的不会重复加")
                }
            } content: {
                if items.isEmpty {
                    Text("会议记录里还没有这个人负责的待办。").foregroundStyle(.secondary)
                } else {
                    itemsGrid
                }
            }
            NotesSection(title: MeetingLanguage.ui(zh: "会议", en: "Meetings")) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(meetings) { entry in
                        Button { model.openFromPersonPage(entry.id) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 14) {
                                Text(entry.meeting.meetingDate).monospacedDigit().foregroundStyle(.secondary)
                                Text(entry.meeting.displayTitle).meetingText().lineLimit(1)
                                Spacer(minLength: 12)
                                Text(Self.spoke(entry.seconds)).font(.callout).foregroundStyle(.secondary)
                                // 这场的声音拿来认他（R130.4）
                                Image(systemName: "waveform")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .opacity(entry.usesVoice ? 1 : 0)
                                    .help("用这场的声音认得他")
                                    .accessibilityHidden(!entry.usesVoice)
                                    .accessibilityLabel(Text("用这场的声音认得他"))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("打开这场会议")
                        .floatingRowMenu { meetingMenu(entry) }
                    }
                }
            }
        }
        // 文字按钮、菜单用一般的字色（R128.6，同会议页）
        .tint(Color.primary)
        .navigationTitle(person.name)
        // 改名、合并、删除放在工具列右上角的「更多」，跟会议页同一个位置
        .toolbar {
            ToolbarItem(placement: .primaryAction) { moreMenu }
                .sharedBackgroundVisibility(.hidden)
            SettingsToolbarItem()
        }
        .task(id: person) { load() }
    }

    /// 头像、名字、摘要；改名、合并、删除收在右边的「更多」（同会议页的「更多」，破坏性的动作不跟其他并排）
    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            PersonAvatar(name: person.name, color: Color.person(person.name), size: 52, isMe: person.isMe, scales: false)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(person.name).contentTitleFont(26).textSelection(.enabled).lineLimit(1)
                    QuietIconButton(systemImage: "pencil", label: String(localized: "重命名")) { model.renameTarget = .person(person.id) }
                    if person.isMe {
                        Text("我").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Text(Self.summaryLine(person, long: true) + Self.voiceLine(person)).font(.callout).foregroundStyle(.secondary)
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 4)
    }

    /// 标题下面看得到的动作（R100）：合并到、移除这个人；重命名是名字旁的铅笔，右上角「更多」照旧
    private var actions: some View {
        let others = model.peopleOverview.filter { $0.id != person.id }
        return HStack(spacing: 16) {
            if !others.isEmpty {
                // 自己画的菜单（R105.5）；滑过的淡底多出来的内距往左收，字跟上面的说明对齐
                FloatingMenuDropdown(String(localized: "合并到"), systemImage: "arrow.triangle.merge", help: String(localized: "同一个人被记成两个名字时，合并成一个")) {
                    others.map { other in
                        .action(other.name) {
                            model.renamePerson(person.id, to: other.name)
                            model.selectedPerson = other.id
                        }
                    }
                }
                .padding(.leading, -6)
            }
            Button("移除这个人…", systemImage: "person.badge.minus", role: .destructive) { model.confirmRemovePerson = person.id }
                .foregroundStyle(.red)
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.top, 4)
    }

    private var moreMenu: some View {
        Menu {
            PersonMenuItems(person: person)
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        .accessibilityLabel(Text("更多"))
        .help("重命名、跟另一个名字合并（同一个人被记成两个名字时）、移除这个人")
    }

    /// 他负责的待办：事项、期限、哪一场会议和时间点（点了打开那场、从那里播放）
    private var itemsGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 9) {
            GridRow {
                Text("事项")
                Text("期限")
                Text("会议")
            }
            .contentFont(.caption)
            .foregroundStyle(.secondary)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(items) { entry in
                GridRow {
                    Text(entry.item.task).meetingText().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.item.due.isEmpty ? "—" : entry.item.due).monospacedDigit()
                        .foregroundStyle(entry.item.due.isEmpty ? .secondary : .primary)
                    Button {
                        model.openFromPersonPage(entry.meeting.id ?? 0, seconds: TimeFormat.seconds(entry.item.time))
                    } label: {
                        HStack(spacing: 6) {
                            Text(entry.meeting.displayTitle).lineLimit(1)
                            if !entry.item.time.isEmpty { Text(entry.item.time).monospacedDigit().foregroundStyle(.secondary) }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .help("打开这场会议，从这里开始播放")
                }
            }
        }
    }

    private func load() {
        meetings = (try? model.db.personMeetings(person.id)) ?? []
        items = (try? model.db.personActionItems(person.name)) ?? []
    }

    /// 「N 場會議・最近 <日期>」；人物頁上方用長的寫法
    static func summaryLine(_ person: PersonOverview, long: Bool = false) -> String {
        guard let date = person.lastMeetingDate else {
            return person.isMe ? String(localized: "录过你的声音，还没有一起开过会议") : String(localized: "还没有一起开过会议")
        }
        return long ? String(localized: "一起开过 \(person.meetingCount) 场会议，最近 \(date)")
            : String(localized: "\(person.meetingCount) 場會議・最近 \(date)")
    }

    /// 「・用 M 場的聲音認得他」（R130.5）；錄過我的聲音的加「和錄的聲音」
    static func voiceLine(_ person: PersonOverview) -> String {
        switch (person.voiceMeetings, person.isMe) {
        case (0, false): return ""
        case (0, true): return String(localized: "・用錄的聲音認得他")
        case (let n, false): return String(localized: "・用 \(n) 場的聲音認得他")
        case (let n, true): return String(localized: "・用 \(n) 場的聲音和錄的聲音認得他")
        }
    }

    /// 会议列的右键和「⋯」（R130.4）：用／不要用这场的声音认他、打开这场会议
    private func meetingMenu(_ entry: PersonMeeting) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        if AppSettings.voiceprints {
            if entry.usesVoice {
                entries.append(.action(String(localized: "不要用这场的声音认他"), icon: "waveform.slash") {
                    model.setMeetingVoice(personId: person.id, meeting: entry.meeting, on: false)
                    load()
                })
            } else if entry.canUseVoice {
                entries.append(.action(String(localized: "用这场的声音认他"), icon: "waveform") {
                    model.setMeetingVoice(personId: person.id, meeting: entry.meeting, on: true)
                    load()
                })
            }
            if !entries.isEmpty { entries.append(.divider) }
        }
        return entries + model.meetingLinkMenu(entry.meeting)
    }

    static func spoke(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 1 ? String(localized: "说了不到 1 分钟") : String(localized: "说了 \(minutes) 分钟")
    }
}

/// 一个人的动作（R85.7）：人物页的「更多」和侧栏人物列的右键菜单共用
struct PersonMenuItems: View {
    @Environment(AppModel.self) private var model
    let person: PersonOverview

    var body: some View {
        Group {
            let others = model.peopleOverview.filter { $0.id != person.id }
            Button("重命名…", systemImage: "pencil") {
                model.selectedPerson = person.id
                model.renameTarget = .person(person.id)
            }
            if !others.isEmpty {
                Menu("合并到", systemImage: "person.2") {
                    ForEach(others) { other in
                        Button(other.name) {
                            model.renamePerson(person.id, to: other.name)
                            model.selectedPerson = other.id
                        }
                    }
                }
            }
            Divider()
            DestructiveMenuButton(String(localized: "移除这个人…"), systemImage: "person.crop.circle.badge.minus") { model.confirmRemovePerson = person.id }
        }
        .menuIcons()
    }
}

/// 人物模式、还没选人时的右边（design §60.2）；还没有人时说明怎么认人、可以直接录自己的声音（R160.10，同「还没有会议」）
struct PeopleEmptyView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.peopleOverview.isEmpty {
            ContentUnavailableView {
                Label("还没有认识的人", systemImage: "person.2")
            } description: {
                // 说明的宽度只放得下约 13 个字：自己在逗号后换行（同「还没有会议」）
                Text("在逐字稿点「说话者 1」改成名字，\n拾音就会记住他的声音。\n先录一段自己的声音，\n第一场会议就认得你。")
            } actions: {
                Button("录一段我的声音…") {
                    model.requestEnrollVoice = true
                    openWindow.settings(.speakers)
                }
                .disabled(!AppSettings.voiceprints || model.recorder.isRecording)
                .help(!AppSettings.voiceprints ? String(localized: "先到「设置 → 说话者」打开「记住说话者的声音」")
                      : model.recorder.isRecording ? String(localized: "录音中不能录（麦克风在用）") : "")
            }
        } else {
            ContentUnavailableView("选一个人", systemImage: "person.2", description: Text("看一起开过的会议和负责的待办。"))
        }
    }
}
