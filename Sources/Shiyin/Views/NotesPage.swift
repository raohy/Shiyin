import SwiftUI

// 记录标签页：会议记录的页面、看旧版本和待确认做完的横幅（从 NotesTabs.swift 分出来，2026-12-01）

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
    /// 条列分批画到第几块（design §21.12）：换会议、换标签页时这个 view 跟着换；从编辑、心智图、人物切回条列时归零，一样分批画
    @State private var shownBlocks = 0
    /// 画完一次了：之后记录变了（多一段、看别的版本、云端更新）一律整页画。不然前面多出一段时后面的块号往后移，
    /// 已经画出来的最后一段、页脚会暂时不见，正在就地改的字也跟着不见（2026-12-15 code review）
    @State private var drawnAll = false

    var body: some View {
        if let current = editing {
            NotesEditor(notes: Binding(draft: $editing, fallback: current)) { finish($0) }
                .onDisappear { finish(true, automatically: true) }   // 切到别的标签页、别场会议：自动存，不丢掉打的字
                .holdsCloudUpdates(detail.meeting.id!, while: true)   // 编辑中别台的版本先不套用（design §117.3）
        } else if let notes = detail.notes, !notes.isEmpty, notesView == "mindMap" {
            mindMapPage(notes)
        } else if let notes = detail.notes, !notes.isEmpty, notesView == "people" {
            // 人物（R92、design §66）：条列、心智图不变，依人整理的另外一页
            ReadingColumn {
                header(notes)
                PeopleNotes(detail: detail, notes: notes)
            }
        } else if let notes = detail.notes, !notes.isEmpty {
            // 分批画（design §21.12）：长会议的记录一次排版要 0.2 秒以上，先画页眉和填满画面的前几段，其他的一块一块补上，
            // 中间让出主线程（画面、鼠标、键盘照常）。全部画完就跟一次画的一样（滚动、高度都不用估）
            let blocks = NotesBlocks(notes)
            let visible = snapshotMode || drawnAll ? .max : max(shownBlocks, blocks.initial)
            ReadingColumn {
                header(notes)
                if blocks.shows(.summary, within: visible) {
                    NotesSection(title: String(localized: "摘要"), copyText: MeetingNotes.copyText(notes.summary)) { ItemList(items: notes.summary, detail: detail) { .summary($0) } }
                }
                if blocks.shows(.decisions, within: visible) {
                    NotesSection(title: String(localized: "决议"), copyText: MeetingNotes.copyText(notes.decisions)) { ItemList(items: notes.decisions, detail: detail) { .decisions($0) } }
                }
                if blocks.shows(.actionItems, within: visible) {
                    NotesSection(title: String(localized: "待办"), copyText: MeetingNotes.copyText(notes.actionItems)) {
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
                if blocks.shows(.openQuestions, within: visible) {
                    NotesSection(title: String(localized: "未决问题"), copyText: MeetingNotes.copyText(notes.openQuestions)) { ItemList(items: notes.openQuestions, detail: detail) { .openQuestions($0) } }
                }
                if blocks.shows(.topics(0), within: visible) {
                    // 整个议题一张卡片，议题之间一条线；开始时间在议题名称那一行的最右边（design §101.1）
                    NotesSection(title: String(localized: "议题"), copyText: MeetingNotes.copyText(notes.topics)) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(notes.topics.enumerated()), id: \.offset) { t, topic in
                                if blocks.shows(NotesBlocks.topic(t), within: visible) {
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
                }
                ForEach(Array(notes.custom.enumerated()), id: \.offset) { c, section in
                    if blocks.shows(.custom(c), within: visible) {
                        NotesSection(title: section.title, copyText: MeetingNotes.copyText(section.items)) { ItemList(items: section.items, detail: detail) { .custom(c, $0) } }
                    }
                }
                if let by = detail.meeting.notesBy, visible >= blocks.count {
                    Text("由 \(LLMProvider(rawValue: by)?.shortLabel ?? by) 整理．\(templateName)")
                        .contentFont(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            // 每块之间睡一下：让主线程画出这一块、处理鼠标键盘，再补下一块；换会议、换标签页时 view 不见了就停。
            // 还没画完时记录换了（看别的版本）照新的段落重新补到底
            .task(id: blocks) {
                while !drawnAll {
                    if max(shownBlocks, blocks.initial) >= blocks.count {
                        drawnAll = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(1))
                    if Task.isCancelled { return }
                    shownBlocks = max(shownBlocks, blocks.initial) + 1
                }
            }
            .onDisappear {   // 切到编辑、心智图、人物：回来时再分批画
                shownBlocks = 0
                drawnAll = false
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
        // 段落名称用界面语言（同条列）；简体界面转成简体（design §48.2）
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
            var suffix = AttributedString("　" + time)   // l10n-skip：全形空白加時間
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
                .primaryActionStyle()
                .disabled(model.detailStatus?.isActive == true)
                // 禁用时写原因（R160.7）
                .help(model.detailStatus?.isActive == true ? String(localized: "正在处理这场会议，完成后才能改用这一版")
                      : String(localized: "这一版变成目前的会议记录，原本的留在版本记录里，可以再换回来"))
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

/// 条列分批画的块（design §21.12）：依画面上的顺序，摘要、决议、待办、未决问题各一块，议题每 4 个一块，自订段落各一块；
/// 空的段落不算（不画，也不多等一轮）。页眉、提示条一开始就画，页脚「由…整理」跟最后一块一起出现。
/// 条列加了段落要在这里加一种，画面用 `shows` 问
struct NotesBlocks: Equatable {
    enum Kind: Hashable {
        case summary, decisions, actionItems, openQuestions
        /// 第几组议题（每组 topicsPerBlock 个）
        case topics(Int)
        /// 第几个自订段落
        case custom(Int)
    }

    static let topicsPerBlock = 4
    /// 第一次画的条数：大约填满一个画面多一点（一条一到三行）
    static let initialItems = 24

    let kinds: [Kind]
    /// 第一次画几块：累积到 initialItems 条为止，至少一块
    let initial: Int
    /// 每一段在第几块（`shows` 每个议题都问一次）
    private let position: [Kind: Int]

    init(_ notes: MeetingNotes) {
        var blocks: [(kind: Kind, items: Int)] = []
        for (kind, count) in [(Kind.summary, notes.summary.count), (.decisions, notes.decisions.count),
                              (.actionItems, notes.actionItems.count), (.openQuestions, notes.openQuestions.count)] where count > 0 {
            blocks.append((kind, count))
        }
        for start in stride(from: 0, to: notes.topics.count, by: Self.topicsPerBlock) {
            let group = notes.topics[start..<min(start + Self.topicsPerBlock, notes.topics.count)]
            blocks.append((.topics(start / Self.topicsPerBlock), group.reduce(0) { $0 + 1 + $1.points.count }))   // 议题名称算一条
        }
        for (c, section) in notes.custom.enumerated() where !section.items.isEmpty {
            blocks.append((.custom(c), section.items.count))
        }
        kinds = blocks.map(\.kind)
        position = Dictionary(uniqueKeysWithValues: kinds.enumerated().map { ($1, $0) })
        var total = 0, shown = 0
        while shown < blocks.count, total < Self.initialItems {
            total += blocks[shown].items
            shown += 1
        }
        initial = max(shown, 1)
    }

    var count: Int { kinds.count }

    /// 第 t 个议题在哪一组
    static func topic(_ t: Int) -> Kind { .topics(t / topicsPerBlock) }

    /// 画到 visible 块时这一段画不画；空的段落不画
    func shows(_ kind: Kind, within visible: Int) -> Bool {
        position[kind].map { $0 < visible } ?? false
    }
}
