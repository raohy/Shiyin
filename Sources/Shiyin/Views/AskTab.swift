import SwiftUI

/// 对这场会议提问（design §21.8、R19.6）：回答附上录音时间点，点了跳过去；问答记录留在会议里
struct AskTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.snapshotMode) private var snapshotMode
    @Environment(\.textScale) private var scale
    let detail: MeetingDetail
    @State private var question = ""

    /// 正在问这场：会议页问的，或录音中问、停止录音后才回来的（design §129.1）
    private var asking: Bool { model.asking == .meeting(detail.meeting.id!) || model.asking == .live(detail.meeting.id!) }
    private var request: AskRequest? {
        model.askRequest?.target.meetingId == detail.meeting.id! ? model.askRequest : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if snapshotMode {
                // 截屏画不出 ScrollView 的内容（DEBUG 的 snapshot），直接排出来
                list
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView { list }
                        .onChange(of: model.meetingQuestions.count) { _, _ in
                            if let last = model.meetingQuestions.last?.id { withAnimation { proxy.scrollTo(last, anchor: .top) } }
                        }
                        .onChange(of: request?.id) { _, id in
                            if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
                        }
                        .onAppear {
                            if let id = request?.id { proxy.scrollTo(id, anchor: .top) }
                        }
                }
            }
            Divider()
            AskInputBar(question: $question, placeholder: String(localized: "问这场会议，例如：谁负责寄信的部分？"),
                        busy: model.asking != nil, onClear: model.meetingQuestions.isEmpty ? nil : {
                            model.clearQuestions(meetingId: detail.meeting.id)
                        }) {
                model.askMeeting(question)
                if asking { question = "" }
            }
        }
        .onAppear { model.loadMeetingQuestions(detail.meeting.id!) }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.meetingAssistance != nil {
                MeetingAssistancePanel(meeting: detail.meeting, recording: false)
                Divider()
            }
            if model.meetingQuestions.isEmpty && request == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("问这场会议").font(.songti(18))
                    Text("例如：「谁负责寄信的部分？」「最后决定的上线日期是哪一天？」回答只根据这场会议的会议记录和逐字稿，每一点都附上时间，点了就能听原话。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(model.meetingQuestions) { record in
                // 录音中问的（R154.4）：结论上方一行灰字
                QuestionView(record: record, caption: record.liveCaption) { time in
                    if let seconds = TimeFormat.seconds(time) { model.player.seek(to: seconds) }
                }
                .id(record.id)
            }
            if let request {
                AskRequestView(request: request).id(request.id)
            }
        }
        .contentFont()   // 文字大小（design §38.5）
        .padding(.horizontal, 32)
        .padding(.vertical, 20)
        .frame(maxWidth: 760 * scale, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    .disabled(busy)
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

/// 问题先显示在问答列表里，回答完成后由整组问答替换。
struct AskRequestView: View {
    @Environment(AppModel.self) private var model
    let request: AskRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.question).fontWeight(.semibold).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 10) {
                if request.phase.isRunning { ProgressView().controlSize(.small) }
                Text(request.phase.label).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if request.target == .all, request.phase.isRunning,
               case .answering(let keywords, let count) = model.askPhase {
                Text("用\(SearchTrail.wordList(keywords))找到 \(count) 场会议")
                    .contentFont(.caption).foregroundStyle(.secondary)
            }
            if request.phase.isRunning {
                TimelineView(.periodic(from: request.startedAt, by: 1)) { context in
                    Text("使用 \(request.providerLabel) · 已用时 \(TimeFormat.string(max(0, context.date.timeIntervalSince(request.startedAt))))")
                        .contentFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                HStack {
                    Text("完成后会在这里显示完整回答和出处。")
                        .contentFont(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("取消") { model.cancelAsk() }.buttonStyle(.link)
                }
            } else {
                HStack(spacing: 14) {
                    Button("重试") { model.retryAsk() }.buttonStyle(.link)
                    Button("关闭") { model.askRequest = nil }.buttonStyle(.link)
                }
                .disabled(model.asking != nil)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// 一组问答（R139、design §111）：问题，回答分结论、重点（后面接来源的序号）、来源（跨会议照会议分组）；
/// 问所有会议的最下面是「查了什么」（R133.1）
struct QuestionView: View {
    @Environment(AppModel.self) private var model
    let record: QuestionRecord
    var meetingTitle: ((Int64) -> String?)? = nil
    /// 结论上方一行灰字：录音中的「根据实时逐字稿…」、录完之后的「录音中问的」（design §129.1）
    var caption: String? = nil
    let onCitation: (String) -> Void
    var onMeetingCitation: ((Int64, String) -> Void)? = nil

    var body: some View {
        let answer = record.decoded
        VStack(alignment: .leading, spacing: 10) {
            Text(record.question).fontWeight(.semibold).textSelection(.enabled)
            if let caption {
                Text(caption).contentFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let answer {
                let content = AnswerContent(answer, meetingTitle: meetingTitle) { id in model.meetings.first { $0.id == id }?.meeting.meetingDate }
                // 结论
                if !content.conclusion.isEmpty {
                    Text(Self.markdown(content.conclusion))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(answer.found ? .primary : .secondary)
                }
                if !content.points.isEmpty { pointsView(content) }
                if !content.note.isEmpty {
                    Text(Self.markdown(content.note)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if !content.groups.isEmpty { sourcesView(content) }
                // 问所有会议：用哪些词、哪段期间找到哪几场（R133.1、R139.4）；没存关键词的旧问答、单场的提问不显示
                if record.meetingId == nil, let keywords = answer.keywords, !keywords.isEmpty || answer.dateFrom != nil {
                    SearchTrail(keywords: keywords, meetingIds: answer.meetingIds ?? [], dateFrom: answer.dateFrom, dateTo: answer.dateTo)
                        .padding(.top, 2)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    /// 重点：「•」、一句话、右边依据的来源序号（点了同点那个来源）
    private func pointsView(_ content: AnswerContent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(String(localized: "重点"))
            ForEach(Array(content.points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(.secondary)
                    Text(Self.markdown(point.text)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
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

    /// 回答常用 **粗体**：解析行内的 Markdown
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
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
    private var request: AskRequest? { model.askRequest?.target == .all ? model.askRequest : nil }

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
                        if model.allQuestions.isEmpty && request == nil {
                            Text("例如：「上个月跟客户谈过哪些价格？」「寄信的机制最后怎么决定的？」拾音会先找出相关的会议片段，再请整理工具回答，回答附上是哪一场会议、哪个时间点。")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(model.allQuestions) { record in
                            QuestionView(record: record, meetingTitle: { id in
                                model.meetings.first { $0.id == id }?.meeting.displayTitle
                            }, onCitation: { _ in }, onMeetingCitation: { id, time in model.openCitation(meetingId: id, time: time) })
                            .id(record.id)
                        }
                        if let request {
                            AskRequestView(request: request).id(request.id)
                        }
                    }
                    .contentFont()   // 文字大小（design §38.5）
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.allQuestions.count) { _, _ in
                    if let last = model.allQuestions.last?.id { withAnimation { proxy.scrollTo(last, anchor: .top) } }
                }
                .onChange(of: request?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
                }
                .onAppear {
                    if let id = request?.id { proxy.scrollTo(id, anchor: .top) }
                }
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
        .onAppear { model.loadAllQuestions() }
    }
}
