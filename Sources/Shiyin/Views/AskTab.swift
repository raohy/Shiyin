import SwiftUI

/// 对这场会议提问（design §21.8、R19.6）：回答附上录音时间点，点了跳过去；问答记录留在会议里
struct AskTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.snapshotMode) private var snapshotMode
    @Environment(\.textScale) private var scale
    let detail: MeetingDetail
    @State private var question = ""
    @State private var follow = AskFollow()

    /// 正在问这场：会议页问的，或录音中问、停止录音后才回来的（design §129.1）
    private var asking: Bool { model.asking == .meeting(detail.meeting.id!) || model.asking == .live(detail.meeting.id!) }

    var body: some View {
        VStack(spacing: 0) {
            if snapshotMode {
                // 截屏画不出 ScrollView 的内容（DEBUG 的 snapshot），直接排出来
                list(nil)
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView { list(proxy) }
                        .onChange(of: model.meetingQuestions.count) { old, new in
                            // 新的一题存好时卷到它（删除一题时不卷）
                            if new > old, let last = model.meetingQuestions.last?.id { withAnimation { proxy.scrollTo(last, anchor: .top) } }
                        }
                        .followingAsk(follow, asking: asking && model.askStream.request?.replacing == nil, proxy: proxy)
                }
            }
            Divider()
            AskInputBar(question: $question, placeholder: String(localized: "问这场会议，例如：谁负责寄信的部分？"),
                        busy: model.asking != nil, onClear: model.meetingQuestions.isEmpty ? nil : {
                            model.clearQuestions(meetingId: detail.meeting.id)
                        }) {
                model.askMeeting(question)
                if model.asking == .meeting(detail.meeting.id!) { question = "" }
            }
        }
        .onAppear {
            model.loadMeetingQuestions(detail.meeting.id!)
            restoreQuestion()
        }
        .onChange(of: model.askRestore) { _, _ in restoreQuestion() }
    }

    /// 还没出字就停止的那一题：问题放回输入框（R161.3）
    private func restoreQuestion() {
        // 这场的；录音中问的那题在停止录音后、还没出字就按了停止（会议页的卡片），也放回这里
        let id = detail.meeting.id!
        guard let restore = model.askRestore, restore.target == .meeting(id) || restore.target == .live(id) else { return }
        question = restore.question
        model.askRestore = nil
    }

    /// 这场失败的那一题（R161.4）：有的话不显示空白时的介绍（2026-12-15 发版前的 code review）
    private var failure: AskFailure? {
        guard let failure = model.askFailure, failure.request.replacing == nil, let id = detail.meeting.id,
              failure.request.target == .meeting(id) || failure.request.target == .live(id) else { return nil }
        return failure
    }

    private func list(_ proxy: ScrollViewProxy?) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.meetingAssistance != nil {
                MeetingAssistancePanel(meeting: detail.meeting, recording: false)
            }
            if model.meetingQuestions.isEmpty && !asking && failure == nil {
                VStack(alignment: .leading, spacing: 10) {
                    Text("问这场会议").font(.songti(18))
                    Text("回答只根据这场会议的会议记录和逐字稿，每一点都附上时间，点了就能听原话。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // 例子做成可以点的问题（R160.10）
                    AskSuggestions(questions: AskSuggestions.forMeeting(detail.notes)) { model.askMeeting($0) }
                }
            }
            ForEach(model.meetingQuestions) { record in
                // 录音中问的（R154.4）：结论上方一行灰字
                QuestionView(record: record, isLast: record.id == model.meetingQuestions.last?.id, caption: record.liveCaption) { time in
                    seek(time)
                }
                .id(record.id)
            }
            // 新问的那一题（重新回答的画在原本的位置）、失败的那一题（R161.1、R161.4）
            if asking, model.askStream.request?.replacing == nil {
                StreamingQuestionView(onCitation: seek, onGrow: { if follow.following { proxy?.scrollTo("asking", anchor: .top) } }).id("asking")
            } else if let failure {
                FailedQuestionView(failure: failure).id("failure")
            }
        }
        .contentFont()   // 文字大小（design §38.5）
        .padding(.horizontal, 32)
        .padding(.vertical, 20)
        .frame(maxWidth: 760 * scale, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func seek(_ time: String) {
        if let seconds = TimeFormat.seconds(time) { model.player.seek(to: seconds) }
    }
}

/// 提问的输入列（单场和所有会议共用）
struct AskInputBar: View {
    @Environment(AppModel.self) private var model
    @Binding var question: String
    let placeholder: String
    let busy: Bool
    var onClear: (() -> Void)?
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reason = model.askUnavailableReason {
                Label(reason, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.signal)
            }
            HStack(spacing: 10) {
                TextField(placeholder, text: $question, axis: .vertical)
                    .textFieldStyle(.sheet)
                    .lineLimit(1...4)
                    .onSubmit(submit)
                Button("提问", action: submit)
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .disabled(busy || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.askUnavailableReason != nil)
                if let onClear {
                    // 自己画的菜单（R105.5）：「⋯」不加圈，同其他地方的「⋯」
                    FloatingMenuDropdown(name: String(localized: "更多"), chevron: false, help: String(localized: "更多"), entries: {
                        [.action(String(localized: "清除问答记录"), icon: "trash", destructive: true, onClear)]
                    }) {
                        Image(systemName: "ellipsis").frame(width: 18, height: 18)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 12)
    }

    private func submit() {
        guard !busy, model.askUnavailableReason == nil, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onSubmit()
    }
}

/// 一组问答（R139、design §111、§136.5）：问题、回答（AnswerBody）、底列的动作（拷贝、重新回答、⋯）；右键同一份菜单
struct QuestionView: View {
    @Environment(AppModel.self) private var model
    let record: QuestionRecord
    /// 最新的一题底列一直显示，其他的滑过才显示（R161.5）
    var isLast = false
    var meetingTitle: ((Int64) -> String?)? = nil
    /// 结论上方一行灰字：录音中的「根据实时逐字稿…」、录完之后的「录音中问的」（design §129.1）
    var caption: String? = nil
    let onCitation: (String) -> Void
    var onMeetingCitation: ((Int64, String) -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        let answer = record.decoded
        // 正在重新回答这一题：这个位置画正在回答的卡片（旧的回答先不显示）
        if let id = record.id, model.askStream.request?.replacing == id {
            StreamingQuestionView(caption: caption, meetingTitle: meetingTitle, onCitation: onCitation, onMeetingCitation: onMeetingCitation)
        } else if let failure = model.askFailure, failure.request.replacing != nil, failure.request.replacing == record.id {
            FailedQuestionView(failure: failure)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                QuestionHeader(question: record.question, caption: caption)
                if let answer {
                    AnswerBody(answer: answer, crossMeeting: record.meetingId == nil, meetingTitle: meetingTitle,
                               onCitation: onCitation, onMeetingCitation: onMeetingCitation)
                }
                QuestionActions(record: record, stopped: answer?.stopped == true, visible: isLast || hovering)
            }
            .questionCard()
            .onHover { hovering = $0 }
            .floatingContextMenu { QuestionActions.entries(record, model: model) }
        }
    }

    /// 回答常用 **粗体**：解析行内的 Markdown。回答到一半时粗体可能还没写完（只有开头的「**」），先补上结尾，不然会看到「**」
    static func markdown(_ text: String) -> AttributedString {
        var text = text
        if text.components(separatedBy: "**").count % 2 == 0 { text += "**" }
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// 卡片的问题和灰字说明
private struct QuestionHeader: View {
    let question: String
    let caption: String?

    var body: some View {
        Text(question).fontWeight(.semibold).textSelection(.enabled)
        if let caption {
            Text(caption).contentFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// 问答卡片的底（design §111）
    func questionCard() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// 回答的内容（R139、R162、design §111、§136.5）：结论、重点（后面接来源的序号）、AI 的建议、来源（跨会议照会议分组）；
/// 问所有会议的最下面是「查了什么」（R133.1）。正在回答的一半的回答也用这个
struct AnswerBody: View {
    @Environment(AppModel.self) private var model
    let answer: AskPrompt.Answer
    /// 问所有会议的回答：出处照会议分组、最下面「查了什么」
    let crossMeeting: Bool
    var meetingTitle: ((Int64) -> String?)? = nil
    let onCitation: (String) -> Void
    var onMeetingCitation: ((Int64, String) -> Void)? = nil

    var body: some View {
        let content = AnswerContent(answer, meetingTitle: meetingTitle) { id in model.meetings.first { $0.id == id }?.meeting.meetingDate }
        // 结论
        if !content.conclusion.isEmpty {
            Text(QuestionView.markdown(content.conclusion))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(answer.found ? .primary : .secondary)
        }
        if !content.points.isEmpty { pointsView(content) }
        if !content.note.isEmpty {
            Text(QuestionView.markdown(content.note)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        if !content.suggestions.isEmpty { suggestionsView(content) }
        if !content.groups.isEmpty { sourcesView(content) }
        // 问所有会议：用哪些词、哪段期间找到哪几场（R133.1、R139.4）；没存关键词的旧问答、单场的提问不显示
        if crossMeeting, let keywords = answer.keywords, !keywords.isEmpty || answer.dateFrom != nil {
            SearchTrail(keywords: keywords, meetingIds: answer.meetingIds ?? [], dateFrom: answer.dateFrom, dateTo: answer.dateTo)
                .padding(.top, 2)
        }
    }

    /// 重点：「•」、一句话、右边依据的来源序号（点了同点那个来源）
    private func pointsView(_ content: AnswerContent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(String(localized: "重点"))
            ForEach(Array(content.points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(.secondary)
                    Text(QuestionView.markdown(point.text)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 10)
                    HStack(spacing: 2) {
                        ForEach(point.sources, id: \.self) { n in
                            if let source = content.source(n) { numberButton(source) }
                        }
                    }
                }
            }
        }
    }

    /// AI 的建议（R162.1、R162.5）：会议里没说过的想法，每条可以单独拷贝
    private func suggestionsView(_ content: AnswerContent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(String(localized: "AI 的建议"))
                .help(String(localized: "这些是 AI 依会议内容提出的想法，不是会议里说过或决定的事"))
            ForEach(Array(content.suggestions.enumerated()), id: \.offset) { _, suggestion in
                SuggestionRow(text: suggestion)
            }
        }
    }

    private func numberButton(_ source: AnswerContent.Source) -> some View {
        Button { open(source) } label: { Text(AnswerContent.circled(source.number)).monospacedDigit() }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(source.citation.time.isEmpty ? String(localized: "出自这场会议的参考文件") : String(localized: "从 \(source.citation.time) 开始"))
    }

    /// 来源：跨会议照会议分组（会议名字和日期，点了打开那场），下面每个「① 时间 原文」，点了跳到那一刻
    private func sourcesView(_ content: AnswerContent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(String(localized: "来源"))
            ForEach(content.groups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    if let id = group.meetingId { groupHeader(id: id, group: group) }
                    ForEach(group.sources, id: \.number) { source in sourceRow(source, indented: group.meetingId != nil) }
                }
            }
        }
        .contentFont(.callout)
        .foregroundStyle(.secondary)
    }

    private func groupHeader(id: Int64, group: AnswerContent.Group) -> some View {
        Button { model.openSearchedMeeting(id) } label: {
            HStack(spacing: 0) {
                Text(group.title).foregroundStyle(.primary).lineLimit(1).meetingText()
                if !group.date.isEmpty { Text(" · \(group.date)").monospacedDigit() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开这场会议")
    }

    private func sourceRow(_ source: AnswerContent.Source, indented: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if source.citation.time.isEmpty {
                // 参考文件的出处（design §39.3）：没有录音的时间点，quote 开头写了文件名称和页数
                Label(AnswerContent.circled(source.number), systemImage: "paperclip")
                    .labelStyle(.titleAndIcon)
                    .help("出自这场会议的参考文件")
            } else {
                Button { open(source) } label: { Text("\(AnswerContent.circled(source.number)) \(source.citation.time)").monospacedDigit() }
                    .buttonStyle(.plain)
                    .help(source.citation.meetingId == nil ? String(localized: "从 \(source.citation.time) 开始播放")
                                                          : String(localized: "打开这场会议，从 \(source.citation.time) 开始"))
            }
            Text(source.citation.quote).lineLimit(2).meetingText()
        }
        .padding(.leading, indented ? 12 : 0)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).contentFont(.callout).foregroundStyle(.secondary).padding(.top, 2)
    }

    private func open(_ source: AnswerContent.Source) {
        guard !source.citation.time.isEmpty else { return }
        if let id = source.citation.meetingId, let onMeetingCitation { onMeetingCitation(id, source.citation.time) }
        else { onCitation(source.citation.time) }
    }
}

/// AI 的一条建议：灰色灯泡、字、右边拷贝这一条（按了换打勾 1.5 秒）
private struct SuggestionRow: View {
    @Environment(AppModel.self) private var model
    let text: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "lightbulb").font(.system(size: 11, weight: .light)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(QuestionView.markdown(text)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 10)
            QuietIconButton(systemImage: copied ? "checkmark" : "doc.on.doc", label: String(localized: "拷贝这一条建议"), size: 11) {
                model.copyText(String(QuestionView.markdown(text).characters))
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
            .padding(.vertical, -4)   // 按钮比字高，不要把这一列撑得比重点的列高
        }
    }
}

/// 卡片底列（R161.5）：停止过的写「已停止」，再来拷贝回答、重新回答、「⋯」；看不到时透明、位置留着
struct QuestionActions: View {
    @Environment(AppModel.self) private var model
    let record: QuestionRecord
    let stopped: Bool
    let visible: Bool
    @State private var copied = false

    var body: some View {
        let blocked = model.questionActionBlocked
        HStack(spacing: 2) {
            if stopped {
                Text("已停止").contentFont(.caption).foregroundStyle(.secondary).padding(.trailing, 6)
            }
            Group {
                QuietIconButton(systemImage: copied ? "checkmark" : "doc.on.doc", label: String(localized: "拷贝回答"), size: 13) {
                    model.copyAnswer(record)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
                QuietIconButton(systemImage: "arrow.clockwise", label: String(localized: "重新回答"), help: blocked ?? String(localized: "重新回答"),
                                size: 13) { model.reanswer(record) }
                    .disabled(blocked != nil)
                FloatingMenuDropdown(name: String(localized: "更多"), chevron: false, help: String(localized: "更多"), entries: {
                    Self.entries(record, model: model)
                }) {
                    Image(systemName: "ellipsis").font(.system(size: 13, weight: .light)).frame(width: 24, height: 24)
                }
                .foregroundStyle(.secondary)
            }
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
        }
        .padding(.top, -2)
    }

    /// 「⋯」和右键同一份（R100）
    static func entries(_ record: QuestionRecord, model: AppModel) -> [MenuEntry] {
        let blocked = model.questionActionBlocked
        return [
            .action(String(localized: "拷贝回答"), icon: "doc.on.doc") { model.copyAnswer(record) },
            .action(String(localized: "拷贝问题"), icon: "text.quote") { model.copyText(record.question) },
            .action(String(localized: "重新回答"), icon: "arrow.clockwise", enabled: blocked == nil, help: blocked) { model.reanswer(record) },
            .divider,
            .action(String(localized: "删除这一题"), icon: "trash", destructive: true) { model.deleteQuestion(record) },
        ]
    }
}

/// 正在回答的卡片（R161.1、R161.2、design §136.5）：问题、一半的回答、底列的进度和「停止」。只有这一块读 askStream，出字时清单不重排
struct StreamingQuestionView: View {
    @Environment(AppModel.self) private var model
    var caption: String? = nil
    var meetingTitle: ((Int64) -> String?)? = nil
    var onCitation: (String) -> Void = { _ in }
    var onMeetingCitation: ((Int64, String) -> Void)? = nil
    /// 一半的回答变长时（清单跟着卷，AskFollow）
    var onGrow: (() -> Void)? = nil

    var body: some View {
        #if DEBUG
        let _ = DebugMetrics.bump("streamingQuestionBody")
        #endif
        if let request = model.askStream.request {
            VStack(alignment: .leading, spacing: 10) {
                QuestionHeader(question: request.question, caption: caption)
                if let draft = model.askStream.draft {
                    AnswerBody(answer: draft, crossMeeting: request.target == .all, meetingTitle: meetingTitle,
                               onCitation: onCitation, onMeetingCitation: onMeetingCitation)
                }
                AskingStatus(request: request, writing: model.askStream.draft != nil)
            }
            .questionCard()
            .onChange(of: model.askStream.draft) { _, _ in onGrow?() }
        }
    }
}

/// 回答出字时清单要不要跟着卷（design §136.5）：开始问时跟，用户自己滚动过就不跟。不是 @Observable，改它不会让画面重算
final class AskFollow {
    var following = true
}

extension View {
    /// 正在回答的卡片出字时跟着卷：卡片顶端卷到画面最上面为止（还不够高时卷到最下面）；用户滚动过就不跟
    func followingAsk(_ follow: AskFollow, asking: Bool, proxy: ScrollViewProxy) -> some View {
        onScrollPhaseChange { _, phase in
            if phase == .interacting { follow.following = false }
        }
        .onChange(of: asking) { _, now in
            guard now else { return }
            follow.following = true
            withAnimation { proxy.scrollTo("asking", anchor: .top) }
        }
    }
}

/// 正在回答的那一行（R161.2）：小的转圈、正在做什么和秒数、「停止」
private struct AskingStatus: View {
    @Environment(AppModel.self) private var model
    let request: AskRequest
    /// 已经出字时可以停止并保留部分回答。
    let writing: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(writing ? String(localized: "正在回答…") : phase)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: request.startedAt, by: 1)) { context in
                    Text("使用 \(request.provider.shortLabel) · 已用时 \(TimeFormat.string(max(0, context.date.timeIntervalSince(request.startedAt))))")
                        .contentFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 8)
            if writing || request.replacing != nil {
                Button("停止") { model.stopAsk() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .help(request.replacing == nil ? String(localized: "停止回答，已经出现的内容会留下来") : String(localized: "停止回答"))
            } else {
                Button("取消") { model.cancelAsk() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
            }
        }
        .contentFont(.callout)
    }

    private var phase: String {
        let tool = request.provider.shortLabel
        // 问所有会议问到哪一步（R133.2）
        if request.target == .all {
            if case .answering(let keywords, let count) = model.askPhase {
                return count == 0 ? String(localized: "用\(SearchTrail.wordList(keywords))找过，没有相关的会议")
                    : String(localized: "用\(SearchTrail.wordList(keywords))找到 \(count) 场会议，正在用 \(tool) 整理回答…")
            }
            return request.phase.label
        }
        return request.phase.label
    }
}

/// 回答失败的那一题（R161.4）：问题、原因、「重试」
struct FailedQuestionView: View {
    @Environment(AppModel.self) private var model
    let failure: AskFailure

    var body: some View {
        let blocked = model.questionActionBlocked
        VStack(alignment: .leading, spacing: 10) {
            Text(failure.request.question).fontWeight(.semibold).textSelection(.enabled)
            Label(failure.message, systemImage: "exclamationmark.triangle")
                .contentFont(.callout)
                .foregroundStyle(Color.signal)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("重试") { model.retryAsk() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .disabled(blocked != nil)
                    .help(blocked ?? String(localized: "再问一次"))
                Button("关闭") { model.clearAskFailure(failure.request.target) }.buttonStyle(.link)
                Spacer()
            }
        }
        .questionCard()
    }
}

/// 画面上的回答（design §111）：结论、重点、照会议分组的来源。旧的存档（没有 points）从 answer 切出「- 」列点；
/// 回答里的「【会议 N】」换成那场的标题（R139.2、R139.6）
struct AnswerContent {
    struct Point { var text: String; var sources: [Int] }
    struct Source { var number: Int; var citation: AskPrompt.Citation }
    struct Group: Identifiable {
        var meetingId: Int64?
        var title: String
        var date: String
        var sources: [Source]
        var id: String { meetingId.map(String.init) ?? "-" }
    }

    var conclusion: String
    var points: [Point]
    /// 旧的存档里列点后面的字（例如「要更精确的日期请再问一次」），放在重点下面
    var note = ""
    /// AI 的建议（R162.1）
    var suggestions: [String] = []
    var groups: [Group]
    private var byNumber: [Int: Source]

    init(_ answer: AskPrompt.Answer, meetingTitle: ((Int64) -> String?)?, meetingDate: @escaping (Int64) -> String? = { _ in nil }) {
        let titles: (Int64) -> String? = { id in meetingTitle?(id) }
        if let points = answer.points {
            conclusion = Self.replacingMeetingNumbers(answer.answer, titles: titles)
            self.points = points.map { Point(text: Self.replacingMeetingNumbers($0.text, titles: titles), sources: $0.sources) }
        } else {
            // 旧的存档：「- 」「• 」「* 」开头的行是列点，其他是结论
            var lines: [String] = [], after: [String] = [], bullets: [Point] = []
            for line in answer.answer.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let marker = ["- ", "• ", "* ", "・"].first(where: { trimmed.hasPrefix($0) }) {
                    bullets.append(Point(text: Self.replacingMeetingNumbers(String(trimmed.dropFirst(marker.count)), titles: titles), sources: []))
                } else if !trimmed.isEmpty {
                    if bullets.isEmpty { lines.append(trimmed) } else { after.append(trimmed) }
                }
            }
            conclusion = Self.replacingMeetingNumbers(lines.joined(separator: "\n"), titles: titles)
            points = bullets
            note = Self.replacingMeetingNumbers(after.joined(separator: "\n"), titles: titles)
        }
        suggestions = (answer.suggestions ?? []).map { Self.replacingMeetingNumbers($0, titles: titles) }
        // 同一段原文只列一次（新的存档 validate 已经去重；旧的在这里去）
        var seen: [AskPrompt.Citation] = []
        var groups: [Group] = []
        var byNumber: [Int: Source] = [:]
        for citation in answer.citations where !seen.contains(citation) {
            seen.append(citation)
            let source = Source(number: seen.count, citation: citation)
            byNumber[source.number] = source
            if let i = groups.firstIndex(where: { $0.meetingId == citation.meetingId }) {
                groups[i].sources.append(source)
            } else {
                let id = citation.meetingId
                groups.append(Group(meetingId: id, title: id.flatMap(titles) ?? String(localized: "会议"),
                                    date: id.flatMap(meetingDate) ?? "",
                                    sources: [source]))
            }
        }
        self.groups = groups
        self.byNumber = byNumber
    }

    func source(_ n: Int) -> Source? { byNumber[n] }

    /// 拷贝回答的纯文字（R161.5、design §136.4）：结论；重点；AI 的建议；来源（跨会议每组前面一行标题和日期）。没有的段落不写
    var plainText: String {
        func plain(_ text: String) -> String { String(QuestionView.markdown(text).characters) }
        var parts: [String] = []
        if !conclusion.isEmpty { parts.append(plain(conclusion)) }
        if !points.isEmpty {
            parts.append(([String(localized: "重点")] + points.map { point in
                "• " + plain(point.text) + (point.sources.isEmpty ? "" : " " + point.sources.map(Self.circled).joined())
            }).joined(separator: "\n"))
        }
        if !note.isEmpty { parts.append(plain(note)) }
        if !suggestions.isEmpty { parts.append(([String(localized: "AI 的建议")] + suggestions.map { "• " + plain($0) }).joined(separator: "\n")) }
        if !groups.isEmpty {
            var lines = [String(localized: "来源")]
            for group in groups {
                if group.meetingId != nil {
                    lines.append(group.date.isEmpty ? group.title : group.title + MeetingLanguage.ui(zh: "（\(group.date)）", en: " (\(group.date))"))
                }
                for source in group.sources {
                    let time = source.citation.time.isEmpty ? "" : source.citation.time + " "
                    lines.append("\(Self.circled(source.number)) \(time)\(source.citation.quote)")
                }
            }
            parts.append(lines.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    /// ①～⑳，21 以上写 (21)
    static func circled(_ n: Int) -> String {
        guard (1...20).contains(n), let scalar = Unicode.Scalar(0x2460 + n - 1) else { return "(\(n))" }
        return String(Character(scalar))
    }

    /// 「【会议 74】」「[Meeting 74]」「【会议 74】」：后面已经接着那场的标题就拿掉，不然换成标题；找不到标题的不动
    static func replacingMeetingNumbers(_ text: String, titles: (Int64) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"【會議\s*(\d+)】|【会議\s*(\d+)】|【会议\s*(\d+)】|\[Meeting\s*(\d+)\]"#) else { return text }   // l10n-skip
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(match.range, in: result) else { continue }
            let digits = (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: result).map { String(result[$0]) } }.first
            guard let digits, let id = Int64(digits), let title = titles(id) else { continue }
            let after = result[whole.upperBound...].trimmingCharacters(in: .whitespaces)
            let replacement = after.hasPrefix(String(title.prefix(8))) ? "" : MeetingLanguage.ui(zh: "「\(title)」", en: "“\(title)”")
            result.replaceSubrange(whole, with: replacement)
            if replacement.isEmpty, result[whole.lowerBound...].hasPrefix(" ") { result.remove(at: whole.lowerBound) }
        }
        return result
    }
}

/// 问所有会议的回答上方（R133.1、design §107）：用哪些词找到几场会议；点「N 场会议」展开清单，点一场打开它。
/// 已经删掉、在垃圾桶的不算
struct SearchTrail: View {
    @Environment(AppModel.self) private var model
    let keywords: [String]
    let meetingIds: [Int64]
    /// 照问题里的时间范围找的那段期间（R139.3）
    var dateFrom: String? = nil
    var dateTo: String? = nil
    @State private var expanded = false

    /// 「2026-11-16～2026-11-22 和「A」「B」」：日期范围接关键词
    private var basis: String {
        let range = dateFrom.map { from in dateTo.map { from == $0 ? from : "\(from)～\($0)" } ?? from }   // l10n-skip
        let words = keywords.isEmpty ? nil : Self.wordList(keywords)
        // 中文的日期前后空一格（「用 2026-11-16～2026-11-22 和「A」」），英文不用
        return [range.map { MeetingLanguage.ui(zh: " \($0) ", en: $0) }, words].compactMap { $0 }.joined(separator: MeetingLanguage.ui(zh: "和", en: " and "))
    }

    /// 「A」「B」（英文 “A”, “B”）；最多列 5 个，多的写「等 N 个词」
    static func wordList(_ keywords: [String]) -> String {
        let shown = keywords.prefix(5).map { MeetingLanguage.ui(zh: "「\($0)」", en: "“\($0)”") }
            .joined(separator: MeetingLanguage.ui(zh: "", en: ", "))
        return keywords.count > 5 ? shown + String(localized: "等 \(keywords.count) 个词") : shown
    }

    var body: some View {
        let rows = meetingIds.compactMap { id in model.meetings.first { $0.id == id } }
        VStack(alignment: .leading, spacing: 6) {
            if rows.isEmpty {
                // 当时找到的会议后来都删掉了，不要写成没找到
                Text(meetingIds.isEmpty ? String(localized: "用\(basis)找过，没有相关的会议")
                     : String(localized: "用\(basis)找到的会议都已经删除"))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("用\(basis)找到")
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 3) {
                            Text("\(rows.count) 场会议").underline()
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? String(localized: "收起") : String(localized: "列出这几场会议"))
                    .accessibilityValue(expanded ? String(localized: "已展开") : String(localized: "已收起"))
                }
                if expanded {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { row in
                            Button { model.openSearchedMeeting(row.id) } label: {
                                HStack(spacing: 10) {
                                    Text(row.meeting.meetingDate).monospacedDigit()
                                    Text(row.meeting.displayTitle).foregroundStyle(.primary).lineLimit(1).meetingText()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("打开这场会议")
                        }
                    }
                    .padding(.leading, 12)
                }
            }
        }
        .contentFont(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 问所有会议（design §21.8）：独立的窗口，可以一边看会议一边问；出处点了打开那场会议
struct AskAllView: View {
    @Environment(AppModel.self) private var model
    @State private var question = ""
    @State private var scope: AskScope = .all
    @State private var follow = AskFollow()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("问所有会议").font(.songti(20))
                Spacer()
                // 范围（R139.4）：不用青瓷绿的分段控制
                Text("范围").foregroundStyle(.secondary)
                QuietSegmentedPicker(options: AskScope.allCases.filter { $0 != .folder || model.folderFilter != nil }.map { ($0, $0.label) },
                                     selection: $scope)
                    .accessibilityLabel(Text("范围"))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if model.allQuestions.isEmpty && model.asking != .all && !(model.askFailure.map { $0.request.replacing == nil && $0.request.target == .all } ?? false) {
                            Text("拾音会先找出相关的会议片段，再请整理工具回答，回答附上是哪一场会议、哪个时间点。")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            // 例子做成可以点的问题（R160.10）
                            AskSuggestions(questions: AskSuggestions.forAll) { model.askAll($0, scope: scope) }
                        }
                        ForEach(model.allQuestions) { record in
                            QuestionView(record: record, isLast: record.id == model.allQuestions.last?.id, meetingTitle: meetingTitle,
                                         onCitation: { _ in }, onMeetingCitation: openCitation)
                            .id(record.id)
                        }
                        // 新问的那一题（重新回答的画在原本的位置）、失败的那一题（R161.1、R161.4）
                        if model.asking == .all, model.askStream.request?.replacing == nil {
                            StreamingQuestionView(meetingTitle: meetingTitle, onMeetingCitation: openCitation,
                                                  onGrow: { if follow.following { proxy.scrollTo("asking", anchor: .top) } }).id("asking")
                        } else if let failure = model.askFailure, failure.request.replacing == nil, failure.request.target == .all {
                            FailedQuestionView(failure: failure).id("failure")
                        }
                    }
                    .contentFont()   // 文字大小（design §38.5）
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.allQuestions.count) { old, new in
                    if new > old, let last = model.allQuestions.last?.id { withAnimation { proxy.scrollTo(last, anchor: .top) } }
                }
                .followingAsk(follow, asking: model.asking == .all && model.askStream.request?.replacing == nil, proxy: proxy)
            }
            Divider()
            AskInputBar(question: $question, placeholder: String(localized: "问所有会议，例如：寄信的机制最后怎么决定的？"),
                        busy: model.asking != nil, onClear: model.allQuestions.isEmpty ? nil : { model.clearQuestions(meetingId: nil) }) {
                model.askAll(question, scope: scope)
                if model.asking == .all { question = "" }
            }
        }
        .frame(minWidth: 560, minHeight: 480)
        .contentTextScale()
        .onAppear {
            model.loadAllQuestions()
            restoreQuestion()
        }
        .onChange(of: model.askRestore) { _, _ in restoreQuestion() }
    }

    private func meetingTitle(_ id: Int64) -> String? { model.meetings.first { $0.id == id }?.meeting.displayTitle }
    private func openCitation(_ id: Int64, _ time: String) { model.openCitation(meetingId: id, time: time) }

    /// 还没出字就停止的那一题：问题放回输入框（R161.3）
    private func restoreQuestion() {
        guard let restore = model.askRestore, restore.target == .all else { return }
        question = restore.question
        model.askRestore = nil
    }
}


/// 提问页空白时可以点的例子（R160.10、design §135.4）：点了直接问
struct AskSuggestions: View {
    @Environment(AppModel.self) private var model
    let questions: [String]
    let ask: (String) -> Void

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(questions, id: \.self) { question in
                // 同「提问」按钮：整理工具不能用、正在回答时禁用并写原因（R160.7）
                let blocked = model.askUnavailableReason ?? (model.asking != nil ? String(localized: "正在回答上一个问题") : nil)
                Button(question) { ask(question) }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .disabled(blocked != nil)
                    .help(blocked ?? String(localized: "问这一题"))
            }
        }
    }

    /// 这场会议：依记录里有的段落挑，最多 3 个
    static func forMeeting(_ notes: MeetingNotes?) -> [String] {
        var list = [String(localized: "这场会议的重点是什么？")]
        if notes?.actionItems.isEmpty == false { list.append(String(localized: "谁负责什么？期限是哪一天？")) }
        if notes?.decisions.isEmpty == false { list.append(String(localized: "做了哪些决定？为什么？")) }
        if list.count < 3, notes?.openQuestions.isEmpty == false { list.append(String(localized: "还有哪些问题没有结论？")) }
        return Array(list.prefix(3))
    }

    static var forAll: [String] {
        [String(localized: "最近一周有哪些待办？"), String(localized: "最近一个月做了哪些决定？"), String(localized: "哪些问题一直没有结论？")]
    }
}
