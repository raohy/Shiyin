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
    /// 「拷贝这一段」的文字（R155）：给了的话滑过段落时标题旁出现拷贝图标，标题右键也有
    var copyText: String?
    /// 标题右边的按钮（「待办」的「加到提醒事项」，design §52.2）
    var accessory: Accessory
    var content: Content
    @State private var hovering = false

    init(title: String, copyText: String? = nil, @ViewBuilder content: () -> Content) where Accessory == EmptyView {
        self.title = title
        self.copyText = copyText
        self.accessory = EmptyView()
        self.content = content()
    }

    init(title: String, copyText: String? = nil, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.copyText = copyText
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let copyText {
                // 标题的右键（R155）：整行都收得到
                titleRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .floatingContextMenu { [.action(String(localized: "拷贝这一段"), icon: "doc.on.doc") { Self.copy(copyText) }] }
            } else {
                titleRow
            }
            NotesCard { content }
        }
        .onHover { hovering = $0 }
    }

    /// 段落标题维持宋体、小一号，内容放进卡片（design §101.1、R127.1）
    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).contentTitleFont(16)
            if let copyText {
                // 滑过整个段落才出现，不抢标题（R155）；看不到时也留着位置，标题列的高度不跳
                QuietIconButton(systemImage: "doc.on.doc", label: String(localized: "拷贝这一段"), size: 13) { Self.copy(copyText) }
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .opacity(hovering ? 1 : 0)
            }
            if Accessory.self != EmptyView.self {
                Spacer()
                accessory
            }
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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
                    // 回答「是」不送整理工具（R41.4、GitHub #52）
                    Text(shown.contains { items[$0].yesNo }
                         ? "只送这一条的题目；打字的回答、「不是」加答案交给整理工具修正，回答「是」和略过的直接移除。"
                         : "只送这一条的题目；有回答的交给整理工具依答案修正，略过的直接移除。")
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
                        .help(model.detailStatus?.isActive == true ? String(localized: "正在处理这场会议，完成后才能送出")
                              : draft.hasSomethingToSubmit(only: shown) ? "" : String(localized: "先回答至少一题"))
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
                // 拾音云端开放、没登录公司时多一条不用设置的路（R148、design §125.1）
                if CloudService.isAvailable, EnterpriseServer.shared.kind != .company, let id = detail.meeting.id {
                    CloudSummarizeOffer(meetingId: id)
                } else {
                    Button("设置整理工具") { openWindow.settings(.provider) }
                }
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
                                help: disabled ? String(localized: "正在处理这场会议，完成后才能复原")
                                    : String(localized: "换回上一版会议记录（再按一次换回更早的）"), action: onUndo)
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
                    .accessibilityHidden(true)   // 按钮本身念「待确认 N 题」，图标不另外念（原本念图标的英文名字）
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
                                .accessibilityLabel(Text(done ? "已在提醒事项里完成" : "已加到提醒事项"))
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
