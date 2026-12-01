import SwiftUI

/// 阅读用的字段：靠左、宽度上限约 680 pt
struct ReadingColumn<Content: View>: View {
    @Environment(\.snapshotMode) private var snapshotMode
    @Environment(\.textScale) private var scale
    @ViewBuilder var content: Content

    var body: some View {
        if snapshotMode {
            column
        } else {
            ScrollView { column }
        }
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 26) {
            content
        }
        .contentFont()   // 文字大小（design §38.5）：栏宽跟着放大，一行的字数不变
        .frame(maxWidth: 680 * scale, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NotesSection<Content: View, Accessory: View>: View {
    let title: String
    /// 标题右边的按钮（「待办」的「加到提醒事项」，design §52.2）
    var accessory: Accessory
    var content: Content

    init(title: String, @ViewBuilder content: () -> Content) where Accessory == EmptyView {
        self.title = title
        self.accessory = EmptyView()
        self.content = content()
    }

    init(title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 段落标题维持宋体、小一号，内容放进卡片（design §101.1、R127.1）
            if Accessory.self == EmptyView.self {
                Text(title).contentTitleFont(16)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).contentTitleFont(16)
                    Spacer()
                    accessory
                }
            }
            NotesCard { content }
        }
    }
}

/// 记录的卡片（design §101.1）：圆角 12、浅色白底加细框、深色淡淡的亮底；内距跟着文字大小
struct NotesCard<Content: View>: View {
    @Environment(\.textScale) private var scale
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16 * scale)
            .padding(.vertical, 12 * scale)
            .background(Color.cardFill, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.cardStroke))
    }
}

/// 时间点那一栏（design §101.1、R127.2）：靠右、固定的最小宽度，没有时间点的列也留同样的宽，内容的右缘才对齐。
/// 条目的列右边有 22 pt 留给滑过才出现的「⋯」（floatingRowMenu）；没有「⋯」的列（待办表格、议题名称）`menuInset` 补同样的宽，时间点才上下对齐
struct TimeColumn: View {
    @Environment(\.textScale) private var scale
    let time: String
    var anchor: String? = nil
    var menuInset = false

    var body: some View {
        Group {
            if time.isEmpty {
                Color.clear.frame(width: 44 * scale, height: 1)
            } else {
                TimeButton(time: time, anchor: anchor)
                    .frame(minWidth: 44 * scale, alignment: .trailing)
            }
        }
        .padding(.trailing, menuInset ? 22 : 0)
    }
}

/// 从这一条的时间点开始播的那一列（design §101.2、R127.3）：淡淡的圆角底，文字的位置不动
private struct PlayingRowBackground: ViewModifier {
    let playing: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(playing ? Color.celadon.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, -6)
            .padding(.vertical, -3)
    }
}

/// 一条记录：内容加上时间点（R6.4：点时间点就跳到录音那里）。
/// `ref` 给每一条在会议记录里的位置（R41.1）：有对到待确认的题目时，时间点后面显示标记，点了在下面展开题目就地回答
struct ItemList: View {
    @Environment(AppModel.self) private var model
    let items: [MeetingNotes.Item]
    var detail: MeetingDetail? = nil
    var ref: (Int) -> NoteItemRef? = { _ in nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let ref = ref(index)
                VStack(alignment: .leading, spacing: 8) {
                    if let ref, detail != nil, model.editingNoteItem == ref {
                        // 就地改这一条（R100、design §74）
                        NoteItemEditor(ref: ref)
                    } else {
                        // 内容撑满、「？」和时间点靠右成一栏（design §101.1、R127.2）；卡片里一条一条分得开，不放圆点
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(item.text).meetingText()
                                .selectableUnlessEditable(ref != nil && detail != nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let ref, let detail { ReviewMarker(ref: ref, count: detail.reviewCount(ref)) }
                            TimeColumn(time: item.time, anchor: ref?.anchor)
                        }
                        .modifier(PlayingRowBackground(playing: ref != nil && model.player.anchor == ref?.anchor))
                        .noteItemActions(ref: detail == nil ? nil : ref, text: item.text, time: item.time)
                    }
                    if let ref, let detail, model.reviewDraft?.expanded == ref {
                        InlineReviewCard(detail: detail, indexes: detail.reviewLinks[ref] ?? [])
                    }
                }
            }
        }
        .lineSpacing(3)
    }
}

/// 待确认的标记（R41.1，design §31.2）：这一条记录有几题整理时不确定的地方，琥珀色跟侧栏的「待确认 N 题」一样。
/// 点了在那一条下面展开题目（R41.2）；同时只展开一条，再点一次收合
struct ReviewMarker: View {
    @Environment(AppModel.self) private var model
    let ref: NoteItemRef
    let count: Int

    var body: some View {
        if count > 0 {
            Button {
                if let draft = model.reviewDraft {
                    draft.expanded = draft.expanded == ref ? nil : ref
                } else {
                    model.tab = .summary
                    model.reviewExpanded = true
                }
            } label: {
                Text(count > 1 ? "\(MeetingLanguage.ui(zh: "？", en: "?"))\(count)" : MeetingLanguage.ui(zh: "？", en: "?"))
                    .contentFont(.caption2, weight: .semibold, monospacedDigit: true)
                    .foregroundStyle(Color.signal)
                    .padding(.horizontal, count > 1 ? 5 : 0)
                    .frame(minWidth: 17, minHeight: 17)
                    .background(Color.signal.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(count > 1 ? String(localized: "整理时有 \(count) 题不确定的地方，点了就能回答") : String(localized: "整理时有一题不确定的地方，点了就能回答"))
            .accessibilityLabel(String(localized: "待确认 \(count) 题"))
        }
    }
}

/// 就地回答（R41.2，design §31.2）：展开在那一条记录下面，列出对应的题目；回答跟待确认标签页是同一份草稿，
/// 「送出」的规则也一样（送目前所有已回答和略过的题目）
struct InlineReviewCard: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail
    let indexes: [Int]

    var body: some View {
        if let draft = model.reviewDraft, draft.meetingId == detail.meeting.id, let items = detail.notes?.reviewItems {
            let shown = Set(indexes.filter { items.indices.contains($0) })
            VStack(alignment: .leading, spacing: 12) {
                ForEach(shown.sorted(), id: \.self) { index in
                    ReviewQuestionRow(index: index, number: detail.reviewNumber(index), item: items[index], language: detail.meeting.meetingLanguage, draft: draft)
                }
                HStack(spacing: 12) {
                    Text("只送这一条的题目；有回答的交给整理工具依答案修正，略过的直接移除。")
                        .contentFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("收合") { draft.expanded = nil }
                        .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    // 只送这一条对到的题目（R41.2），题数也只算这几题
                    Button(draft.submitTitle(only: shown)) { model.submitReviewDraft(only: shown) }
                        .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                        .disabled(!draft.hasSomethingToSubmit(only: shown) || model.detailStatus?.isActive == true)
                }
            }
            .padding(14)
            .background(Color.signal.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .padding(.leading, 14)
        }
    }
}

/// 没有会议记录时的说明与动作
struct NotesPlaceholder: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let detail: MeetingDetail

    var body: some View {
        let status = model.detailStatus
        VStack(alignment: .leading, spacing: 12) {
            if status == .recording {
                Text("录音结束、转录完成后，会议记录会出现在这里。").foregroundStyle(.secondary)
            } else if status?.isActive == true {
                Text("转录和整理完成后，会议记录会出现在这里。").foregroundStyle(.secondary)
            } else if detail.segments.isEmpty && detail.meeting.userNotes.isEmpty {
                Text("还没有逐字稿。").foregroundStyle(.secondary)
            } else if AppSettings.needsProviderSetup {
                // 没选过整理工具、也没有 claude、codex（R35.2）：说还没设置，给打开设置的按钮（整理工具是第一个标签页）
                Text("还没设置整理工具。选好之后，就能把逐字稿整理成摘要、决议和待办；之后的会议转录完会自动整理。")
                    .foregroundStyle(.secondary)
                Button("设置整理工具") { openWindow.settings(.provider) }
            } else if AppSettings.provider != .none, let problem = model.summarizerProblem {
                // 选了整理工具但还没准备好（没登录、没有 key…，R45.4）：说原因，给修的按钮
                // 不加 fixedSize：这里不在 ScrollView 里，量最小高度时整个窗口的内容会被往上推
                Text("整理工具还没设置好：\(problem.message)")
                    .foregroundStyle(.secondary)
                Button(problem.actionTitle) {
                    switch problem.action {
                    case .openSettings: openWindow.settings(problem.settingsPage)
                    case .login(let provider): CLILogin.openLogin(provider)
                    }
                }
            } else {
                Text(AppSettings.provider == .none
                     ? "整理工具目前设置为「不整理」。要产生会议记录，请到设置选择 Claude、Codex 或 API。"
                     : "这场会议还没整理成会议记录。")
                    .foregroundStyle(.secondary)
                Button("整理成会议记录") { model.resummarize() }
                    .disabled(AppSettings.provider == .none)
            }
        }
        .padding(32)
    }
}

/// 记录标签页（R44.1，design §33.1）：待确认的条、摘要、决议、待办、未决问题、议题、自订段落，一页卷到底（顺序同导出）。
/// 可以切换成编辑模式（R6.6），一份编辑器编全部；也可以切换成心智图（R67，design §42.4）
struct NotesPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var scale
    @Environment(\.snapshotMode) private var snapshotMode
    @AppStorage(AppSettings.notesViewKey) private var notesView = "list"
    let detail: MeetingDetail
    @State private var editing: MeetingNotes?
    @State private var base: MeetingNotes?
    /// 心智图的缩放（design §65）：换会议时这个 view 跟着换，回到默认；切回条列时清掉
    @State private var mindMapZoom: Double?

    var body: some View {
        if let current = editing {
            NotesEditor(notes: Binding(draft: $editing, fallback: current)) { finish($0) }
                .onDisappear { finish(true, automatically: true) }   // 切到别的标签页、别场会议：自动存，不丢掉打的字
        } else if let notes = detail.notes, !notes.isEmpty, notesView == "mindMap" {
            mindMapPage(notes)
        } else if let notes = detail.notes, !notes.isEmpty, notesView == "people" {
            // 人物（R92、design §66）：条列、心智图不变，依人整理的另外一页
            ReadingColumn {
                header(notes)
                PeopleNotes(detail: detail, notes: notes)
            }
        } else if let notes = detail.notes, !notes.isEmpty {
            ReadingColumn {
                header(notes)
                if !notes.summary.isEmpty {
                    NotesSection(title: String(localized: "摘要")) { ItemList(items: notes.summary, detail: detail) { .summary($0) } }
                }
                if !notes.decisions.isEmpty {
                    NotesSection(title: String(localized: "决议")) { ItemList(items: notes.decisions, detail: detail) { .decisions($0) } }
                }
                if !notes.actionItems.isEmpty {
                    NotesSection(title: String(localized: "待办")) {
                        // 加到提醒事项（design §52.2、R76.1）：垃圾桶里的会议不显示
                        if detail.meeting.deletedAt == nil {
                            Button("加到提醒事项", systemImage: "checklist") { model.addActionItemsToReminders() }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .font(.callout)
                                .disabled(model.addingReminders)
                                .help("把这场会议的待办加到「提醒事项」app 的「\(Reminders.listTitle)」列表，加过的不会重复加")
                        }
                    } content: {
                        ActionItemsTable(items: notes.actionItems, detail: detail) { .actionItems($0) }
                    }
                }
                if !notes.openQuestions.isEmpty {
                    NotesSection(title: String(localized: "未决问题")) { ItemList(items: notes.openQuestions, detail: detail) { .openQuestions($0) } }
                }
                if !notes.topics.isEmpty {
                    // 整个议题一张卡片，议题之间一条线；开始时间在议题名称那一行的最右边（design §101.1）
                    NotesSection(title: String(localized: "议题")) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(notes.topics.enumerated()), id: \.offset) { t, topic in
                                if t > 0 { Divider() }
                                VStack(alignment: .leading, spacing: 9) {
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(topic.title).contentTitleFont(15)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        TimeColumn(time: topic.start, anchor: "topic:\(t)", menuInset: true)
                                    }
                                    ItemList(items: topic.points, detail: detail) { .topicPoint(t, $0) }
                                }
                            }
                        }
                    }
                }
                ForEach(Array(notes.custom.enumerated()), id: \.offset) { c, section in
                    if !section.items.isEmpty {
                        NotesSection(title: section.title) { ItemList(items: section.items, detail: detail) { .custom(c, $0) } }
                    }
                }
                if let by = detail.meeting.notesBy {
                    Text("由 \(LLMProvider(rawValue: by)?.shortLabel ?? by) 整理．\(templateName)")
                        .contentFont(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        } else {
            NotesPlaceholder(detail: detail)
        }
    }

    /// 提示条和编辑列：条列、心智图共用
    @ViewBuilder private func header(_ notes: MeetingNotes) -> some View {
        // 加入、移除文件之后还没刷新（R61.8）：提示列不跟着文字大小（R59.2）
        if let id = detail.meeting.id, model.documentsChanged.contains(id) || model.screensChanged.contains(id) {
            DocumentsBanner().environment(\.textScale, 1)
        }
        // 这场很像某个文件夹里的会议（R98.3）
        if let id = detail.meeting.id, let suggestion = model.folderSuggestion(for: detail.meeting) {
            FolderSuggestionBanner(meetingId: id, suggestion: suggestion).environment(\.textScale, 1)
        }
        if let viewing = model.viewingNotes {
            NotesVersionBanner(entry: viewing).environment(\.textScale, 1)
        } else if detail.reviewCount == 0, let id = detail.meeting.id, model.reviewFinished.contains(id), model.detailStatus?.isActive != true {
            ReviewDoneBanner(meetingId: id).environment(\.textScale, 1)
        }
        // 待确认不再是整条横幅：编辑列右边的「待确认 N」，点了在下面展开（design §102.3、R128.4）
        let showsReview = model.viewingNotes == nil && detail.reviewCount > 0
        // 看以前的版本时不能编辑、复原（R115.2）；版本记录一直可以换
        EditBar(viewMode: $notesView, disabled: model.detailStatus?.isActive == true || model.viewingNotes != nil,
                onUndo: detail.canUndoNotes && model.viewingNotes == nil ? { model.undoNotes() } : nil,
                versions: detail.canUndoNotes ? { model.notesVersionMenu() } : nil,
                review: showsReview ? (detail.reviewCount, model.reviewExpanded, {
                    withAnimation(.easeInOut(duration: 0.15)) { model.reviewExpanded.toggle() }
                }) : nil) {
            base = notes; editing = notes
        }
        if showsReview && model.reviewExpanded {
            NotesCard { ReviewTab(detail: detail, embedded: true) }
        }
    }

    /// 心智图模式（design §42.4）：上面照旧是提示条、编辑列，下面是心智图；段落名称跟着界面语言（同条列）。
    /// 整页一起上下卷（同条列）：待确认展开时很高，放在滚动外面会把整个窗口的内容往上推（2026-11-05 用户看到整个窗口空白）
    private func mindMapPage(_ notes: MeetingNotes) -> some View {
        // 段落名稱用介面語言（同條列）；簡體介面轉成簡體（design §48.2）
        let labels = MindMap.Labels(.interface, script: { MeetingLanguage.simplifiedInterface ? ChineseScript.toSimplifiedUI($0) : $0 })
        let layout = MindMap.layout(MindMap.tree(notes: notes, title: detail.meeting.displayTitle, labels: labels))
        func page(width: Double) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 26) { header(notes) }
                    .contentFont()
                    .frame(maxWidth: 680 * scale, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 24)
                    .padding(.bottom, 26)
                    .frame(maxWidth: .infinity, alignment: .leading)
                MindMapView(layout: layout, language: detail.meeting.meetingLanguage, availableWidth: width,
                            onSeek: model.player.isLoaded ? { model.player.seek(to: $0) } : nil, zoom: $mindMapZoom)
            }
        }
        return Group {
            if snapshotMode {
                page(width: 900)
            } else {
                GeometryReader { geo in
                    ScrollView(.vertical) { page(width: geo.size.width) }
                }
            }
        }
        .onDisappear { mindMapZoom = nil }   // 切回条列、编辑、换标签页时回到默认（R91.3）
    }

    private func finish(_ save: Bool, automatically: Bool = false) {
        guard let draft = editing, let id = detail.meeting.id else { return }
        editing = nil
        if save { model.finishNotesEdit(draft, base: base, meetingId: id, automatically: automatically) }
    }

    private var templateName: String {
        String(localized: "模板：") + (model.templates.first { $0.id == detail.meeting.templateId }?.displayName ?? String(localized: "一般会议"))
    }
}

/// 正在看以前的版本（R115.2、design §89）：哪一版、什么时候；「回到目前的版本」「改用这一版」
struct NotesVersionBanner: View {
    @Environment(AppModel.self) private var model
    let entry: NotesHistoryEntry

    /// 哪一版，后面接灰字的时间
    private var title: AttributedString {
        var text = AttributedString(String(localized: "正在看以前的版本：\(model.notesVersionLabel(entry))"))
        if let time = model.notesVersionTime(entry) {
            var suffix = AttributedString("　" + time)   // l10n-skip：全角空白加时间
            suffix.foregroundColor = .secondary
            text += suffix
        }
        return text
    }

    var body: some View {
        HStack(spacing: 10) {
            Label { Text(title) } icon: { Image(systemName: "clock.arrow.circlepath") }
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("回到目前的版本") { model.viewingNotes = nil }
            Button("改用这一版") { model.useViewedNotesVersion() }
                .buttonStyle(.borderedProminent)
                .disabled(model.detailStatus?.isActive == true)
                .help("这一版变成目前的会议记录，原本的留在版本记录里，可以再换回来")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.celadon.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 待确认都处理完了（R114.5、design §88）：可以接着再找不确定的地方；✕ 收起
struct ReviewDoneBanner: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64

    var body: some View {
        HStack(spacing: 10) {
            Label("待确认都处理完了", systemImage: "checkmark.circle")
            Spacer(minLength: 8)
            Button("再找不确定的地方") { model.findMoreReview() }
            Button { model.reviewFinished.remove(meetingId) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("不用了")
                .accessibilityLabel("不用了")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.celadon.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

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
                        .help("用整理工具依说话者整理每个人的重点；摘要、决议、待办这些段落不会变")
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

struct EditBar: View {
    /// list／mindMap／people；nil 不显示切换
    var viewMode: Binding<String>? = nil
    /// 转录或整理中不能编辑：工作完成时会整份写回，手动改的会被盖掉
    var disabled = false
    /// nil：没有上一版，不显示
    var onUndo: (() -> Void)? = nil
    /// 版本记录的菜单（R115.1）；nil：没有以前的版本，不显示
    var versions: (() -> [MenuEntry])? = nil
    /// 待确认（design §102.3）：题数、展开了没、点了切换；nil 不显示
    var review: (count: Int, expanded: Bool, toggle: () -> Void)? = nil
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let viewMode {
                QuietSegmentedPicker(name: String(localized: "显示方式"),
                                     options: [("list", String(localized: "条列")), ("mindMap", String(localized: "心智图")), ("people", String(localized: "人物"))],
                                     selection: viewMode)
                    .help("把会议记录切换成条列、心智图或依人物整理")
            }
            Spacer()
            if let review {
                ReviewChip(count: review.count, expanded: review.expanded, action: review.toggle)
            }
            // 只放灰色图标，滑过有说明（design §102.4、R128.5）
            if let versions {
                FloatingMenuLabelButton(title: String(localized: "版本记录"), systemImage: "clock.arrow.circlepath",
                                        help: String(localized: "看以前的版本、改用某一版（换模板整理前的记录都在这里）"), iconOnly: true, entries: versions)
            }
            if let onUndo {
                QuietIconButton(systemImage: "arrow.uturn.backward", label: String(localized: "复原上一版"),
                                help: String(localized: "换回上一版会议记录（再按一次换回更早的）"), action: onUndo)
                    .disabled(disabled)
            }
            QuietIconButton(systemImage: "pencil", label: String(localized: "编辑"),
                            help: disabled ? String(localized: "正在处理这场会议，完成后才能编辑") : String(localized: "直接修改会议记录，存档时会留一个版本"),
                            action: onEdit)
                .disabled(disabled)
        }
        .font(.body)   // 按钮不跟着文字大小（R59.2）
        .padding(.bottom, -18)
    }
}

/// 编辑列右边的「待确认 N」（design §102.3、R128.4）：「？」保留琥珀色，字是灰的；点了在编辑列下面展开待确认
struct ReviewChip: View {
    let count: Int
    let expanded: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "questionmark.circle.fill").font(.system(size: 12)).foregroundStyle(Color.signal)
                Text("待确认 \(count)").font(.callout).foregroundStyle(.secondary)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(expanded ? String(localized: "收起待确认") : String(localized: "整理时有不确定的地方，点了展开回答"))
        .accessibilityLabel(String(localized: "待确认 \(count) 题"))
        .accessibilityValue(expanded ? String(localized: "已展开") : String(localized: "已收起"))
    }
}

struct ActionItemsTable: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var scale
    let items: [MeetingNotes.ActionItem]
    var detail: MeetingDetail? = nil
    var ref: (Int) -> NoteItemRef? = { _ in nil }

    var body: some View {
        // 四栏：负责人、事项、期限、时间点（靠右，design §101.1、R127.2）
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 9) {
            GridRow {
                Text("负责人")
                Text("事项")
                Text("期限")
                Color.clear.frame(width: 1, height: 1).gridCellUnsizedAxes([.horizontal, .vertical])
            }
            .contentFont(.caption)
            .foregroundStyle(.secondary)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let ref = ref(index)
                GridRow {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        // 负责人是这场的说话者时放他的头像（design §58.2、R83.2）
                        if let idx = detail?.speakerIdx(named: item.owner) {
                            PersonAvatar(name: item.owner, color: Color.speaker(idx), isMe: idx == detail?.selfIdx)
                                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 * scale }
                        }
                        Text(item.owner.isEmpty ? String(localized: "未指定") : item.owner).meetingText()
                            .foregroundStyle(item.owner.isEmpty ? Color.signal : Color.primary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let ref, detail != nil, model.editingNoteItem == ref {
                            NoteItemEditor(ref: ref)
                        } else {
                        Text(item.task).meetingText()
                            .selectableUnlessEditable(ref != nil && detail != nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if let ref, let detail { ReviewMarker(ref: ref, count: detail.reviewCount(ref)) }
                        // 已经加到提醒事项的（design §52.2、R76.4）：完成了打勾
                        if detail != nil, let done = model.reminderStatus[Reminders.key(item.task)] {
                            Image(systemName: done ? "checkmark.circle.fill" : "checklist")
                                .foregroundStyle(done ? Color.celadon : Color.secondary)
                                .contentFont(.caption)
                                .help(done ? "已在提醒事项里完成" : "已加到提醒事项")
                        }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(PlayingRowBackground(playing: ref != nil && model.player.anchor == ref?.anchor))
                    .noteItemActions(ref: detail == nil || model.editingNoteItem == ref ? nil : ref, text: item.task, time: item.time)
                    .gridColumnAlignment(.leading)
                    Text(item.due.isEmpty ? "—" : item.due)
                        .monospacedDigit()
                        .foregroundStyle(item.due.isEmpty ? .secondary : .primary)
                    TimeColumn(time: item.time, anchor: ref?.anchor, menuInset: true)
                        .gridColumnAlignment(.trailing)
                }
                if let ref, let detail, model.reviewDraft?.expanded == ref {
                    GridRow {
                        InlineReviewCard(detail: detail, indexes: detail.reviewLinks[ref] ?? [])
                            .gridCellColumns(4)
                    }
                }
            }
        }
    }
}

extension Binding {
    /// 编辑中的草稿（可能是 nil）给编辑器用：草稿已经是 nil 时读到 fallback，写入不理会。
    /// 不能用 `Binding($editing)`：按「完成」「取消」把草稿设成 nil 时，同一次更新里编辑器的字段还会再读一次，
    /// 它会强制解开 nil 而闪退（3.2.0 的错误，3.2.1 修正）
    init(draft base: Binding<Value?>, fallback: Value) {
        self.init(get: { base.wrappedValue ?? fallback },
                  set: { if base.wrappedValue != nil { base.wrappedValue = $0 } })
    }
}

/// 手动编辑会议记录（R6.6）：每一条都是可以改的字段，可以添加、删除、上下移动；按「完成」才存成新版本
struct NotesEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var notes: MeetingNotes
    let onFinish: (Bool) -> Void
    /// 打开时有每个人的重点才显示那一段（删光了也留着，可以再添加）
    @State private var showsPeople: Bool

    init(notes: Binding<MeetingNotes>, onFinish: @escaping (Bool) -> Void) {
        _notes = notes
        self.onFinish = onFinish
        _showsPeople = State(initialValue: !notes.wrappedValue.people.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("编辑会议记录").font(.title3).fontWeight(.bold)
                Spacer()
                Button("取消") { onFinish(false) }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .keyboardShortcut(.cancelAction)
                Button("完成") { onFinish(true) }
                    .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    TextField("标题", text: $notes.title).contentTitleFont(18)
                    EditorSection(title: String(localized: "摘要")) { ItemsEditor(items: $notes.summary) }
                    EditorSection(title: String(localized: "决议")) { ItemsEditor(items: $notes.decisions) }
                    EditorSection(title: String(localized: "待办")) { ActionItemsEditor(items: $notes.actionItems) }
                    EditorSection(title: String(localized: "未决问题")) { ItemsEditor(items: $notes.openQuestions) }
                    // 议题（原「详细」标签页的编辑器，R44.1 合并成一份）
                    EditorSection(title: String(localized: "议题")) {
                        ForEach(notes.topics.indices, id: \.self) { i in
                            let topic = $notes.topics.safe(i, fallback: .init(title: "", start: "", points: []))
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    TextField("时间", text: topic.start).frame(width: 70 * scale).monospacedDigit()
                                    TextField("议题", text: topic.title).contentTitleFont(16)
                                    Button { if notes.topics.indices.contains(i) { notes.topics.remove(at: i) } } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless).help("删除这个议题")
                                }
                                ItemsEditor(items: topic.points)
                            }
                        }
                        Button("添加议题", systemImage: "plus") {
                            notes.topics.append(.init(title: "", start: "", points: []))
                        }
                        .buttonStyle(.borderless)
                        .contentFont(.callout)
                    }
                    ForEach(notes.custom.indices, id: \.self) { i in
                        let section = $notes.custom.safe(i, fallback: .init(title: "", items: []))
                        EditorSection(title: section.wrappedValue.title) { ItemsEditor(items: section.items) }
                    }
                    // 每个人的重点（R92，「人物」显示的那一段）：有这一段时才出现，原本的编辑器不变；同议题，名字栏＋重点
                    if showsPeople {
                        EditorSection(title: String(localized: "每个人的重点")) {
                            ForEach(notes.people.indices, id: \.self) { i in
                                let person = $notes.people.safe(i, fallback: .init(name: "", points: []))
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        TextField("名字", text: person.name).contentTitleFont(16)
                                        Button { if notes.people.indices.contains(i) { notes.people.remove(at: i) } } label: { Image(systemName: "trash") }
                                            .buttonStyle(.borderless).help("删除这个人的重点")
                                    }
                                    ItemsEditor(items: person.points)
                                }
                            }
                            Button("添加一个人", systemImage: "plus") {
                                notes.people.append(.init(name: "", points: []))
                            }
                            .buttonStyle(.borderless)
                            .contentFont(.callout)
                        }
                    }
                    if !notes.reviewItems.isEmpty {
                        EditorSection(title: String(localized: "待确认")) {
                            ForEach(Array(notes.reviewItems.enumerated()), id: \.offset) { index, item in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.time).monospacedDigit().foregroundStyle(.secondary)
                                    Text(item.question).meetingText()
                                    Spacer()
                                    Button { if notes.reviewItems.indices.contains(index) { notes.reviewItems.remove(at: index) } } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless).help("删除这一题")
                                }
                            }
                        }
                    }
                }
                .textFieldStyle(.sheetCompact)
                .contentFont()   // 文字大小（design §38.5）
                .frame(maxWidth: 720 * scale, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct EditorSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).contentTitleFont(16)
            content
        }
    }
}

private struct ItemsEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var items: [MeetingNotes.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { i in
                let item = $items.safe(i, fallback: .init(text: ""))
                HStack(spacing: 6) {
                    TextField("内容", text: item.text, axis: .vertical).meetingText()
                    TextField("时间", text: item.time).frame(width: 64 * scale).monospacedDigit()
                    RowButtons(index: i, count: items.count, move: { $items.move(i, to: $0) }, delete: { $items.remove(i) })
                }
            }
            Button("添加一条", systemImage: "plus") { items.append(.init(text: "")) }
                .buttonStyle(.borderless)
                .contentFont(.callout)
        }
    }
}

private struct ActionItemsEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var items: [MeetingNotes.ActionItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { i in
                let item = $items.safe(i, fallback: .init(owner: "", task: "", due: ""))
                HStack(spacing: 6) {
                    TextField("负责人", text: item.owner).frame(width: 90 * scale)
                    TextField("事项", text: item.task, axis: .vertical).meetingText()
                    TextField("yyyy-MM-dd", text: item.due).frame(width: 100 * scale).monospacedDigit()
                    TextField("时间", text: item.time).frame(width: 64 * scale).monospacedDigit()
                    RowButtons(index: i, count: items.count, move: { $items.move(i, to: $0) }, delete: { $items.remove(i) })
                }
            }
            Button("添加待办", systemImage: "plus") { items.append(.init(owner: "", task: "", due: "")) }
                .buttonStyle(.borderless)
                .contentFont(.callout)
        }
    }
}

private struct RowButtons: View {
    let index: Int
    let count: Int
    let move: (Int) -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button { move(index - 1) } label: { Image(systemName: "chevron.up") }.disabled(index == 0).help("往上移")
            Button { move(index + 1) } label: { Image(systemName: "chevron.down") }.disabled(index >= count - 1).help("往下移")
            Button(action: delete) { Image(systemName: "trash") }.help("删除")
        }
        .buttonStyle(.borderless)
    }
}

/// 编辑清单用的数组元素绑定：删掉一条之后 SwiftUI 可能还会用旧的位置读写一次，越界时读到空值、不写入，不会闪退
extension Binding where Value: MutableCollection & RangeReplaceableCollection, Value.Index == Int {
    func safe(_ index: Int, fallback: Value.Element) -> Binding<Value.Element> {
        Binding<Value.Element>(
            get: { wrappedValue.indices.contains(index) ? wrappedValue[index] : fallback },
            set: { if wrappedValue.indices.contains(index) { wrappedValue[index] = $0 } })
    }

    func remove(_ index: Int) {
        if wrappedValue.indices.contains(index) { wrappedValue.remove(at: index) }
    }

    func move(_ index: Int, to target: Int) {
        if wrappedValue.indices.contains(index) && wrappedValue.indices.contains(target) { wrappedValue.swapAt(index, target) }
    }
}
