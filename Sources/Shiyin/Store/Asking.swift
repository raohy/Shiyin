import Foundation
import GRDB

/// 一组问答（design §21.8）：meeting_id 是 NULL 时是问所有会议
struct QuestionRecord: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "questions"
    var id: Int64?
    var meetingId: Int64?
    var scope: String = ""
    var question: String
    var answer: String          // AskPrompt.Answer 的 JSON
    var provider: String
    var createdAt: String = Clock.now()

    /// 录音中问的（design §129.2、R154）：scope 是这个字；单场是空字符串、跨会议是范围
    static let liveScope = "live"
    var isLive: Bool { scope == Self.liveScope }
    /// 会议页「提问」标签页里录音中问的，结论上方一行灰字（R154.4）
    var liveCaption: String? { isLive ? String(localized: "录音中问的") : nil }

    var decoded: AskPrompt.Answer? { try? JSONDecoder().decode(AskPrompt.Answer.self, from: Data(answer.utf8)) }

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

enum AskTarget: Equatable {
    case meeting(Int64)
    /// 录音中对这场会议提问（design §129）
    case live(Int64)
    case all

    /// 问的是哪一场会议（问所有会议没有）
    var meetingId: Int64? {
        switch self {
        case .meeting(let id), .live(let id): id
        case .all: nil
        }
    }
}

/// 提交后立即显示的问题；完成前不把空回答写入历史记录。
struct AskRequest: Identifiable {
    enum Phase {
        case preparing, keywords, searching, answering, saving, cancelled, failed(String)

        var isRunning: Bool {
            switch self {
            case .cancelled, .failed: return false
            default: return true
            }
        }

        var label: String {
            switch self {
            case .preparing: return String(localized: "正在准备会议记录和逐字稿…")
            case .keywords: return String(localized: "正在理解问题，提取搜索关键词…")
            case .searching: return String(localized: "正在查找相关会议和录音片段…")
            case .answering: return String(localized: "正在分析会议内容并生成回答…")
            case .saving: return String(localized: "正在整理回答和出处…")
            case .cancelled: return String(localized: "已取消回答，问题已保留")
            case .failed(let reason): return String(localized: "回答失败：\(reason)")
            }
        }
    }

    let id = UUID()
    let target: AskTarget
    let question: String
    let scope: AskScope
    let folder: Int64?
    let providerLabel: String
    let startedAt = Date()
    var phase: Phase = .preparing
}

/// 问所有会议的范围
enum AskScope: String, CaseIterable, Identifiable {
    case all, folder, recent
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return String(localized: "所有会议")
        case .folder: return String(localized: "目前的文件夹")
        case .recent: return String(localized: "最近 30 天")
        }
    }
}

extension AppDatabase {
    func questions(meetingId: Int64?) throws -> [QuestionRecord] {
        try pool.read { db in
            if let meetingId {
                return try QuestionRecord.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db)
            }
            return try QuestionRecord.filter(Column("meeting_id") == nil).order(Column("id")).fetchAll(db)
        }
    }

    func saveQuestion(_ record: QuestionRecord) throws {
        try pool.write { db in
            var record = record
            try record.insert(db)
        }
    }

    func deleteQuestions(meetingId: Int64?) throws {
        try pool.write { db in
            if let meetingId {
                try db.execute(sql: "DELETE FROM questions WHERE meeting_id = ?", arguments: [meetingId])
            } else {
                try db.execute(sql: "DELETE FROM questions WHERE meeting_id IS NULL")
            }
        }
    }
}

/// 对会议提问（design §21.8、R19.6、D32）：不排进工作队列，用户在等；同时只问一题
extension AppModel {
    /// 跨会议时最多带几场会议、总共多少字
    static let askMeetingLimit = 8
    static let askCharacterLimit = 40_000

    func loadMeetingQuestions(_ meetingId: Int64) {
        meetingQuestions = (try? db.questions(meetingId: meetingId)) ?? []
    }

    func loadAllQuestions() {
        allQuestions = (try? db.questions(meetingId: nil)) ?? []
    }

    func clearQuestions(meetingId: Int64?) {
        try? db.deleteQuestions(meetingId: meetingId)
        if let meetingId { loadMeetingQuestions(meetingId) } else { loadAllQuestions() }
    }

    /// 不能问时的原因（还没设置整理工具、设置为不整理、没登录…）。读观察得到的 `summarizerProblem`（设置改了、登录了、回到 app 时重算），
    /// 开着的「问所有会议」、会议页的提问、录音中的提问区才会跟着更新；原本直接读 AppSettings，画面一直写打开时的原因、「提问」禁用（2026-12-06）
    var askUnavailableReason: String? {
        switch summarizerProblem {
        case nil: return nil
        case .notChosen?: return String(localized: "还没设置整理工具，没办法提问；请到设置选择 Claude、Codex 或 API")
        case .off?: return String(localized: "整理工具设置为「不整理」，没办法提问；请到设置改成 Claude、Codex 或 API")
        case let problem?: return problem.message   // 没登录、没有 key…（R45.4）
        }
    }

    func cancelAsk() {
        guard asking != nil else { return }
        askRequest?.phase = .cancelled
        askProcess?.terminate()
        askTask?.cancel()
    }

    func retryAsk() {
        guard asking == nil, let request = askRequest else { return }
        switch request.target {
        case .meeting(let id): askMeeting(request.question, meetingId: id)
        case .live(let id):
            if recorder.isRecording && recorder.meetingId == id {
                askLive(request.question)
            } else {
                askMeeting(request.question, meetingId: id)
            }
        case .all: askAll(request.question, scope: request.scope, folder: request.folder)
        }
    }

    // MARK: 一场会议

    func askMeeting(_ question: String, meetingId: Int64? = nil) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil, let id = meetingId ?? selection, let meeting = try? db.meeting(id) else { return }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = askUnavailableReason { errorMessage = reason; return }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let language = meeting.meetingLanguage
        run(.meeting(id), question: question, providerLabel: provider.shortLabel) {
            let names = Dictionary(uniqueKeysWithValues: ((try? self.db.speakers(id)) ?? []).map { ($0.idx, $0.name) })
            let lines = ((try? self.db.segments(id)) ?? []).map { s in
                let speaker = s.speaker.map { (names[$0] ?? language.defaultSpeaker($0)) + language.text(zh: "：", en: ": ", ja: "：") } ?? ""
                return "[\(TimeFormat.string(s.start))] \(speaker)\(s.text)"
            }
            let history = ((try? self.db.questions(meetingId: id)) ?? []).suffix(3).compactMap { q in q.decoded.map { (q.question, AskPrompt.historyText($0)) } }
            let documents = ((try? self.db.documents(id)) ?? []).map(DocumentText.init)
            let screens = ((try? self.db.screens(id)) ?? []).map(ScreenText.init)
            let prompt = AskPrompt.meetingPrompt(meeting: meeting, notes: meeting.decodedNotes, lines: lines, history: history, question: question,
                                                 today: AskPrompt.today, documents: documents, screens: screens)
            let system = AskPrompt.meetingSystem(language, documents: !documents.isEmpty, screens: !screens.isEmpty)
            self.askRequest?.phase = .answering
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort,
                                                   system: system, prompt: prompt, format: AskPrompt.meetingFormat,
                                                   onStart: { self.askProcess = $0 })
            return QuestionRecord(meetingId: id, question: question,
                                  answer: Self.json(AskPrompt.validate(raw, meetingIds: nil, documentCitations: !documents.isEmpty)),
                                  provider: provider.rawValue)
        }
    }

    // MARK: 录音中（design §129、R154）

    /// 这场录音中问过的问答（录音开始、回答回来时读）
    func loadLiveQuestions() {
        guard let id = recorder.meetingId else { liveQuestions = []; return }
        liveQuestions = ((try? db.questions(meetingId: id)) ?? []).filter(\.isLive)
    }

    /// 录音中不能问的原因（R154.3）
    var liveAskUnavailableReason: String? {
        LiveAsk.unavailableReason(liveTranscription: AppSettings.liveTranscription, hasLines: recorder.hasLiveLines, provider: askUnavailableReason)
    }

    /// 录音中提问（R154.1）：用到目前为止定稿的实时逐字稿（还在变的那一句不送）、我的笔记、标记重点、参考文件、画面的文字
    /// 回发送出了没；没送出（不能问、正在问别的）时输入框的字要留着
    @discardableResult
    func askLive(_ question: String) -> Bool {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil, recorder.isRecording, let id = recorder.meetingId, let meeting = try? db.meeting(id) else { return false }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = liveAskUnavailableReason { errorMessage = reason; return false }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let lines = LiveAsk.transcript(recorder.liveLines)
        let history = liveQuestions.suffix(3).compactMap { q in q.decoded.map { (q.question, AskPrompt.historyText($0)) } }
        let documents = ((try? db.documents(id)) ?? []).map(DocumentText.init)
        let screens = ((try? db.screens(id)) ?? []).map(ScreenText.init)
        let prompt = AskPrompt.livePrompt(meeting: meeting, lines: lines, bookmarks: (try? db.bookmarks(id)) ?? [], history: history,
                                          question: question, today: AskPrompt.today, documents: documents, screens: screens)
        let system = AskPrompt.liveSystem(meeting.meetingLanguage, documents: !documents.isEmpty, screens: !screens.isEmpty)
        run(.live(id), question: question, providerLabel: provider.shortLabel) {
            self.askRequest?.phase = .answering
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort, system: system,
                                                   prompt: prompt, format: AskPrompt.meetingFormat, onStart: { self.askProcess = $0 })
            return QuestionRecord(meetingId: id, scope: QuestionRecord.liveScope, question: question,
                                  answer: Self.json(AskPrompt.validate(raw, meetingIds: nil, documentCitations: !documents.isEmpty)),
                                  provider: provider.rawValue)
        }
        return true
    }

    /// 点了录音中回答的出处（R154.2）：实时逐字稿卷到那一句、不再跟着最新，那一句亮一下
    func jumpLive(to time: String) {
        guard let seconds = TimeFormat.seconds(time), let line = LiveAsk.line(at: seconds, in: recorder.liveLines) else { return }
        liveJump = LiveJump(line: line, serial: (liveJump?.serial ?? 0) + 1)
        liveHighlight = line
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if liveHighlight == line { liveHighlight = nil }
        }
    }

    // MARK: 所有会议

    func askAll(_ question: String, scope: AskScope) {
        askAll(question, scope: scope, folder: folderFilter)
    }

    private func askAll(_ question: String, scope: AskScope, folder: Int64?) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil else { return }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = askUnavailableReason { errorMessage = reason; return }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let language = MeetingLanguage.interface
        let today = AskPrompt.today
        askPhase = .keywords
        run(.all, question: question, scope: scope, folder: folder, providerLabel: provider.shortLabel) {
            self.askRequest?.phase = .keywords
            // 1. 抽关键词；问题有时间范围时也抽日期（R139.3）
            struct Keywords: Decodable {
                var keywords: [String]
                var dateFrom: String?
                var dateTo: String?
            }
            let extracted = try await AskPrompt.generate(Keywords.self, provider: provider, model: model, thinkingEffort: effort, system: AskPrompt.keywordsSystem(language),
                                                         prompt: AskPrompt.keywordsPrompt(language, question: question, today: today),
                                                         format: AskPrompt.keywordsFormat, onStart: { self.askProcess = $0 })
            let keywords = extracted.keywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }
            let range = AskPrompt.dateRange(from: extracted.dateFrom, to: extracted.dateTo)
            try Task.checkCancellation()
            // 2. 那段期间的会议和全文搜索，挑会议和片段
            self.askRequest?.phase = .searching
            let blocks = self.askBlocks(keywords: keywords, scope: scope, folder: folder, range: range)
            self.askPhase = .answering(keywords: keywords, count: blocks.count)
            guard !blocks.isEmpty else {
                let answer = AskPrompt.Answer(answer: range == nil ? String(localized: "找不到跟这个问题有关的会议。可以换个说法，或用会议里实际讲的词再问一次。")
                                                                   : String(localized: "\(range!.lowerBound)～\(range!.upperBound) 没有会议，也找不到跟这个问题有关的会议。"),
                                              found: false, citations: [], keywords: keywords, meetingIds: [],
                                              dateFrom: range?.lowerBound, dateTo: range?.upperBound)
                return QuestionRecord(meetingId: nil, scope: scope.rawValue, question: question, answer: Self.json(answer), provider: provider.rawValue)
            }
            // 3. 回答
            self.askRequest?.phase = .answering
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort,
                                                   system: AskPrompt.allSystem(language),
                                                   prompt: AskPrompt.allPrompt(language, blocks: blocks, question: question, today: today),
                                                   format: AskPrompt.allFormat, onStart: { self.askProcess = $0 })
            var answer = AskPrompt.validate(raw, meetingIds: Set(blocks.map(\.id)))
            answer.keywords = keywords
            answer.meetingIds = blocks.map(\.id)
            answer.dateFrom = range?.lowerBound
            answer.dateTo = range?.upperBound
            return QuestionRecord(meetingId: nil, scope: scope.rawValue, question: question, answer: Self.json(answer), provider: provider.rawValue)
        }
    }

    /// 问题有时间范围（R139.3）时那段期间的会议排前面（新到旧），再补用每个关键词搜索、依命中数和日期挑的；最多 8 场。
    /// 每场带摘要、决议、待办和命中的段落（前后各一段），总长 40,000 字以内
    func askBlocks(keywords: [String], scope: AskScope, folder: Int64?, range: ClosedRange<String>? = nil) -> [AskPrompt.MeetingBlock] {
        var hits: [Int64: [SearchHit]] = [:]
        for keyword in keywords {
            for hit in (try? db.search(keyword, limit: 300)) ?? [] { hits[hit.meetingId, default: []].append(hit) }
        }
        let cutoff = DateText.string(Date().addingTimeInterval(-30 * 86_400))
        // 「目前的文件夹」包含所有子文件夹（R153.3）
        let folders = folder.map(folderScope) ?? []
        func inScope(_ meeting: Meeting) -> Bool {
            guard meeting.deletedAt == nil else { return false }
            switch scope {
            case .all: return true
            case .folder: return meeting.folderId.map(folders.contains) == true
            case .recent: return meeting.meetingDate >= cutoff
            }
        }
        let searched: [(meeting: Meeting, hits: [SearchHit])] = hits.compactMap { id, list in
            guard let meeting = try? db.meeting(id), inScope(meeting) else { return nil }
            return (meeting, list)
        }
        .sorted { a, b in a.hits.count != b.hits.count ? a.hits.count > b.hits.count : a.meeting.meetingDate > b.meeting.meetingDate }
        var candidates: [(meeting: Meeting, hits: [SearchHit])] = []
        if let range {
            // 清单里的会议没有带记录的内容：挑到的从数据库重读
            candidates = meetings.filter { range.contains($0.meeting.meetingDate) }.compactMap { try? db.meeting($0.id) }.filter(inScope)
                .sorted { $0.meetingDate != $1.meetingDate ? $0.meetingDate > $1.meetingDate : ($0.id ?? 0) > ($1.id ?? 0) }
                .map { meeting in (meeting, hits[meeting.id ?? -1] ?? []) }
        }
        let picked = Set(candidates.compactMap(\.meeting.id))
        candidates += searched.filter { !picked.contains($0.meeting.id ?? -1) }
        var blocks: [AskPrompt.MeetingBlock] = []
        var total = 0
        for (meeting, list) in candidates.prefix(Self.askMeetingLimit) {
            let id = meeting.id!
            let language = meeting.meetingLanguage
            let notes = meeting.decodedNotes
            let summary = ((notes?.summary ?? []) + (notes?.decisions ?? [])).map { $0.time.isEmpty ? $0.text : "[\($0.time)] \($0.text)" }
                + (notes?.actionItems ?? []).map { AskPrompt.actionLine($0, language: language) }
            let segments = (try? db.segments(id)) ?? []
            let names = Dictionary(uniqueKeysWithValues: ((try? db.speakers(id)) ?? []).map { ($0.idx, $0.name) })
            let index = Dictionary(segments.enumerated().compactMap { i, s in s.id.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
            var wanted = Set<Int>()
            for hit in list where hit.kind == .segment {
                if let i = index[hit.ref] { wanted.formUnion([i - 1, i, i + 1].filter { segments.indices.contains($0) }) }
            }
            let lines = wanted.sorted().map { i -> String in
                let s = segments[i]
                let speaker = s.speaker.map { (names[$0] ?? language.defaultSpeaker($0)) + language.text(zh: "：", en: ": ", ja: "：") } ?? ""
                return "[\(TimeFormat.string(s.start))] \(speaker)\(s.text)"
            }
            var block = AskPrompt.MeetingBlock(id: id, title: meeting.displayTitle, date: meeting.meetingDate, summary: summary, lines: lines)
            let size = (block.summary + block.lines).reduce(0) { $0 + $1.count }
            if total + size > Self.askCharacterLimit {
                // 放不下整场：只放到上限为止的段落
                let room = Self.askCharacterLimit - total - block.summary.reduce(0) { $0 + $1.count }
                guard room > 200 else { break }
                var used = 0
                block.lines = block.lines.prefix { used += $0.count; return used <= room }.map { $0 }
            }
            total += (block.summary + block.lines).reduce(0) { $0 + $1.count }
            blocks.append(block)
        }
        return blocks
    }

    /// 共用的流程：标记正在问、可以取消、存问答、更新画面
    private func run(_ target: AskTarget, question: String, scope: AskScope = .all, folder: Int64? = nil, providerLabel: String,
                     _ work: @escaping @MainActor () async throws -> QuestionRecord) {
        askRequest = AskRequest(target: target, question: question, scope: scope, folder: folder, providerLabel: providerLabel)
        asking = target
        askTask = Task {
            defer {
                asking = nil
                askTask = nil
                askProcess = nil
                askPhase = nil
            }
            do {
                await Task.yield()
                try Task.checkCancellation()
                // 送到云端时带这是哪一场的提问（LLMUse）；问所有会议没有会议编号
                let record = try await LLMUse.$current.withValue(LLMUse(meeting: target.meetingId, purpose: "ask")) { try await work() }
                try Task.checkCancellation()
                askRequest?.phase = .saving
                try db.saveQuestion(record)
                UsageStats.shared.asked()
                // 等回答的时候可能已经换到别场：只在还看着这一场时重读（meetingQuestions 整个 app 只有一份；回到这一场时标签页出现会再读）
                switch target {
                case .meeting(let id):
                    if selection == id { loadMeetingQuestions(id) }
                case .live(let id):
                    // 录音中问的：录音画面的清单；已经停止录音、在看这场时是会议页的「提问」标签页
                    if recorder.meetingId == id { loadLiveQuestions() }
                    if selection == id { loadMeetingQuestions(id) }
                case .all:
                    loadAllQuestions()
                }
                askRequest = nil
            } catch is CancellationError {
                askRequest?.phase = .cancelled
            } catch {
                // CLI 被结束（按了取消）时也会丢错误
                askRequest?.phase = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    private static func json(_ answer: AskPrompt.Answer) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(answer)) ?? Data(), as: UTF8.self)
    }

    /// 点了回答里的出处：打开那场会议、切到逐字稿、从那个时间点播放
    /// 问所有会议查到的那几场（R133.1）：打开那场会议，停在记录
    func openSearchedMeeting(_ id: Int64) {
        openMainWindow?()
        showTrash = false
        selection = id
        tab = .summary
    }

    func openCitation(meetingId: Int64, time: String) {
        openMainWindow?()
        showTrash = false
        selection = meetingId
        tab = .transcript
        guard let seconds = TimeFormat.seconds(time) else { return }
        player.seek(to: seconds, play: false)
        if let id = detail?.segmentId(at: seconds) { flashSegment(id) }
    }
}

/// 问所有会议的进度（R133.2、design §107）
enum AskPhase: Equatable {
    /// 请整理工具想要找什么（抽关键词）
    case keywords
    /// 用这些词找到几场，正在整理回答
    case answering(keywords: [String], count: Int)
}

/// 点了录音中回答的出处（design §129.1）：卷到哪一句；序号让同一句点第二次也卷
struct LiveJump: Equatable {
    var line: UUID
    var serial: Int
}

/// 录音中提问的规则（design §129、R154）
enum LiveAsk {
    /// 送出的实时逐字稿：只有定稿的句子（liveLines；还在变的那一句在 volatileText，不送），「[时间] 内容」
    static func transcript(_ lines: [Recorder.LiveLine]) -> [String] {
        AskPrompt.liveLines(lines.map { ($0.start, $0.text) })
    }

    /// 不能问的原因：实时逐字稿关着（而且没有句子）→ 整理工具还没设置好 → 还没有定稿的句子；可以问是 nil
    static func unavailableReason(liveTranscription: Bool, hasLines: Bool, provider: String?) -> String? {
        if !liveTranscription && !hasLines { return String(localized: "实时逐字稿关着，录完才能提问") }
        if let provider { return provider }
        if !hasLines { return String(localized: "开始说话后才能提问") }
        return nil
    }

    /// 出处的时间点对到实时逐字稿的哪一句（R154.2）：画面上的时间刚好是它的那一句优先，
    /// 再来是时间落在 start～end 里的（start 照画面上的写法取整数秒），都没有就最接近的
    static func line(at seconds: Double, in lines: [Recorder.LiveLine]) -> UUID? {
        let second = Int(TimeFormat.sane(seconds))
        if let exact = lines.first(where: { Int(TimeFormat.sane($0.start)) == second }) { return exact.id }
        if let inside = lines.last(where: { $0.start.rounded(.down) <= seconds && seconds <= $0.end }) { return inside.id }
        func distance(_ line: Recorder.LiveLine) -> Double {
            seconds < line.start ? line.start - seconds : seconds > line.end ? seconds - line.end : 0
        }
        return lines.min { distance($0) < distance($1) }?.id
    }
}
