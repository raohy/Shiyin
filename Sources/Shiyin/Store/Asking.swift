import AppKit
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

    func question(id: Int64) throws -> QuestionRecord? {
        try pool.read { db in try QuestionRecord.fetchOne(db, key: id) }
    }

    /// 重新回答（R161.5）：同一个 id 换掉回答，清单里的位置不变；回答中那一题被删掉（清除问答记录）时新加一题，回答不会不见
    func replaceQuestion(id: Int64, with record: QuestionRecord) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE questions SET scope = ?, answer = ?, provider = ?, created_at = ? WHERE id = ?",
                           arguments: [record.scope, record.answer, record.provider, record.createdAt, id])
            if db.changesCount == 0 {
                var fresh = record
                try fresh.insert(db)
            }
        }
    }

    func deleteQuestion(id: Int64) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM questions WHERE id = ?", arguments: [id]) }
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

    /// 取消时保留原问题和搜索范围，供原地重试。已出字时用停止保留部分回答。
    func cancelAsk() {
        guard let context = askRun else { return }
        interruptAsk(context)
        askFailure = AskFailure(request: context.request, phase: .cancelled)
    }

    private func interruptAsk(_ context: AskRun) {
        askProcess?.terminate()
        askTask?.cancel()
        endAsk(context)
    }

    // MARK: 一场会议

    /// meetingId：没给是目前选的那一场；replacing：重新回答时换掉哪一题（R161.5）
    func askMeeting(_ question: String, meetingId: Int64? = nil, replacing: Int64? = nil) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil, let id = meetingId ?? selection, let meeting = try? db.meeting(id) else { return }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = askUnavailableReason { errorMessage = reason; return }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let language = meeting.meetingLanguage
        let request = AskRequest(target: .meeting(id), question: question, provider: provider, replacing: replacing)
        run(request, record: { answer in
            QuestionRecord(meetingId: id, question: question, answer: Self.json(answer), provider: provider.rawValue)
        }) { context in
            let names = Dictionary(uniqueKeysWithValues: ((try? self.db.speakers(id)) ?? []).map { ($0.idx, $0.name) })
            let lines = ((try? self.db.segments(id)) ?? []).map { s in
                let speaker = s.speaker.map { (names[$0] ?? language.defaultSpeaker($0)) + language.text(zh: "：", en: ": ", ja: "：") } ?? ""
                return "[\(TimeFormat.string(s.start))] \(speaker)\(s.text)"
            }
            // 追问用的之前的问答：重新回答时只取这一题前面的
            let earlier = ((try? self.db.questions(meetingId: id)) ?? []).filter { q in replacing.map { (q.id ?? 0) < $0 } ?? true }
            let history = earlier.suffix(3).compactMap { q in q.decoded.map { (q.question, AskPrompt.historyText($0, language: language)) } }
            let documents = ((try? self.db.documents(id)) ?? []).map(DocumentText.init)
            let screens = ((try? self.db.screens(id)) ?? []).map(ScreenText.init)
            let prompt = AskPrompt.meetingPrompt(meeting: meeting, notes: meeting.decodedNotes, lines: lines, history: history, question: question,
                                                 today: AskPrompt.today, documents: documents, screens: screens)
            let system = AskPrompt.meetingSystem(language, documents: !documents.isEmpty, screens: !screens.isEmpty)
            self.askStream.updatePhase(.answering)
            context.documentCitations = !documents.isEmpty
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort, system: system,
                                                   prompt: prompt, format: AskPrompt.meetingFormat, onStart: { self.askProcess = $0 },
                                                   onPartial: self.askPartial(context))
            return AskPrompt.validate(raw, meetingIds: nil, documentCitations: !documents.isEmpty)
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
    func askLive(_ question: String, replacing: Int64? = nil) -> Bool {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil, recorder.isRecording, let id = recorder.meetingId, let meeting = try? db.meeting(id) else { return false }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = liveAskUnavailableReason { errorMessage = reason; return false }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let lines = LiveAsk.transcript(recorder.liveLines)
        let earlier = liveQuestions.filter { q in replacing.map { (q.id ?? 0) < $0 } ?? true }
        let history = earlier.suffix(3).compactMap { q in q.decoded.map { (q.question, AskPrompt.historyText($0, language: meeting.meetingLanguage)) } }
        let documents = ((try? db.documents(id)) ?? []).map(DocumentText.init)
        let screens = ((try? db.screens(id)) ?? []).map(ScreenText.init)
        let prompt = AskPrompt.livePrompt(meeting: meeting, lines: lines, bookmarks: (try? db.bookmarks(id)) ?? [], history: history,
                                          question: question, today: AskPrompt.today, documents: documents, screens: screens)
        let system = AskPrompt.liveSystem(meeting.meetingLanguage, documents: !documents.isEmpty, screens: !screens.isEmpty)
        let request = AskRequest(target: .live(id), question: question, provider: provider, replacing: replacing)
        run(request, record: { answer in
            QuestionRecord(meetingId: id, scope: QuestionRecord.liveScope, question: question, answer: Self.json(answer), provider: provider.rawValue)
        }) { context in
            self.askStream.updatePhase(.answering)
            context.documentCitations = !documents.isEmpty
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort, system: system,
                                                   prompt: prompt, format: AskPrompt.meetingFormat, onStart: { self.askProcess = $0 },
                                                   onPartial: self.askPartial(context))
            return AskPrompt.validate(raw, meetingIds: nil, documentCitations: !documents.isEmpty)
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

    /// fixedFolder：重新回答、重试时用原本的文件夹（nil 用现在选的）
    func askAll(_ question: String, scope: AskScope, folder fixedFolder: Int64? = nil, replacing: Int64? = nil) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, asking == nil else { return }
        refreshSummarizerProblem()   // 送出前照当下的设置再算一次
        if let reason = askUnavailableReason { errorMessage = reason; return }
        let provider = AppSettings.provider, model = AppSettings.model, effort = AppSettings.thinkingEffort
        let language = MeetingLanguage.interface
        let folder = fixedFolder ?? folderFilter
        let today = AskPrompt.today
        askPhase = .keywords
        let request = AskRequest(target: .all, question: question, provider: provider, scope: scope, folder: scope == .folder ? folder : nil,
                                 replacing: replacing)
        run(request, record: { answer in
            var answer = answer
            answer.folder = scope == .folder ? folder : nil
            return QuestionRecord(meetingId: nil, scope: scope.rawValue, question: question, answer: Self.json(answer), provider: provider.rawValue)
        }) { context in
            self.askStream.updatePhase(.keywords)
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
            self.askStream.updatePhase(.searching)
            let blocks = self.askBlocks(keywords: keywords, scope: scope, folder: folder, range: range)
            self.askStream.updatePhase(.answering)
            self.askPhase = .answering(keywords: keywords, count: blocks.count)
            // 存成一题之前补上用了哪些词、送了哪些会议、哪段期间（停止时也补）
            let ids = blocks.map(\.id)
            context.meetingIds = Set(ids)
            context.complete = { answer in
                answer.keywords = keywords
                answer.meetingIds = ids
                answer.dateFrom = range?.lowerBound
                answer.dateTo = range?.upperBound
            }
            guard !blocks.isEmpty else {
                return AskPrompt.Answer(answer: range == nil ? String(localized: "找不到跟这个问题有关的会议。可以换个说法，或用会议里实际讲的词再问一次。")
                                                             : String(localized: "\(range!.lowerBound)～\(range!.upperBound) 没有会议，也找不到跟这个问题有关的会议。"),
                                        found: false, citations: [])
            }
            // 3. 回答（边产生边显示，design §136.4）
            let raw = try await AskPrompt.generate(AskPrompt.Answer.self, provider: provider, model: model, thinkingEffort: effort, system: AskPrompt.allSystem(language),
                                                   prompt: AskPrompt.allPrompt(language, blocks: blocks, question: question, today: today),
                                                   format: AskPrompt.allFormat, onStart: { self.askProcess = $0 },
                                                   onPartial: self.askPartial(context))
            return AskPrompt.validate(raw, meetingIds: Set(ids))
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

    /// 共用的流程：标记正在问、可以停止、存问答（重新回答时换掉那一题）、更新画面；失败时留下这一题可以重试（R161.4）。
    /// record：把回答存成一题；work：问、回传 validate 过的回答
    private func run(_ request: AskRequest, record: @escaping @MainActor (AskPrompt.Answer) -> QuestionRecord,
                     work: @escaping @MainActor (AskRun) async throws -> AskPrompt.Answer) {
        let context = AskRun(request: request, record: record)
        askRun = context
        asking = request.target
        askFailure = nil
        askRestore = nil
        askStream.start(request)
        askTask = Task {
            defer {
                // 停止后马上又问了别的：那一题的状态不能清掉
                if askRun === context { endAsk(context) } else { context.throttle?.close() }
            }
            do {
                await Task.yield()
                try Task.checkCancellation()
                // 送到云端时带这是哪一场的提问（LLMUse）；问所有会议没有会议编号
                var answer = try await LLMUse.$current.withValue(LLMUse(meeting: request.target.meetingId, purpose: "ask")) { try await work(context) }
                guard !Task.isCancelled, askRun === context else { return }
                askStream.updatePhase(.saving)
                context.complete(&answer)
                saveAnswer(context.record(answer), for: request)
                UsageStats.shared.asked()
            } catch is CancellationError {
            } catch {
                // CLI 被结束（按了停止）时也会丢错误
                if !Task.isCancelled && askRun === context { askFailure = AskFailure(request: request, phase: .failed(error.localizedDescription)) }
            }
        }
    }

    /// 给 AskPrompt.generate 的 onPartial（design §136.4）：节流后在主线程读一半的回答，只有还在问这一题时才更新
    func askPartial(_ context: AskRun) -> @Sendable (String) -> Void {
        let throttle = LLMStreamThrottle { [weak self, weak context] text in
            guard let self, let context, self.askRun === context else { return }
            self.askStream.draft = AskPrompt.partialAnswer(text, meetingIds: context.meetingIds, documentCitations: context.documentCitations)
        }
        context.throttle = throttle
        return throttle.onPartial
    }

    /// 存一题，重读看得到的清单：等回答的时候可能已经换到别场，只在还看着这一场时重读（meetingQuestions 整个 app 只有一份；回到这一场时标签页出现会再读）
    private func saveAnswer(_ record: QuestionRecord, for request: AskRequest) {
        do {
            if let id = request.replacing { try db.replaceQuestion(id: id, with: record) } else { try db.saveQuestion(record) }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        reloadQuestions(meetingId: record.meetingId)
    }

    private func reloadQuestions(meetingId: Int64?) {
        guard let meetingId else { loadAllQuestions(); return }
        // 录音中问的：录音画面的清单；已经停止录音、在看这场时是会议页的「提问」标签页
        if recorder.meetingId == meetingId { loadLiveQuestions() }
        if selection == meetingId { loadMeetingQuestions(meetingId) }
    }

    // MARK: 停止、重试、重新回答、删除、拷贝（R161.3～R161.5）

    /// 「停止」：已经出现的内容存成一题、标「已停止」；还没出字时不留，问题放回输入框。
    /// 重新回答中停止：原本的回答留着、写到一半的不存（成功才换掉，R161.5；2026-12-15 发版前的 code review）
    func stopAsk() {
        guard let context = askRun else { return }
        let draft = askStream.draft
        interruptAsk(context)
        guard context.request.replacing == nil else { return }
        if var answer = draft, !answer.answer.isEmpty || !(answer.points ?? []).isEmpty || !(answer.suggestions ?? []).isEmpty {
            answer.stopped = true
            context.complete(&answer)
            saveAnswer(context.record(answer), for: context.request)
        } else {
            askRestore = AskRestore(target: context.request.target, question: context.request.question)
        }
    }

    /// 一题结束（答完、失败、停止）时清掉进行中的状态；正常结束和停止共用，加新的状态时只改这里
    private func endAsk(_ context: AskRun) {
        context.throttle?.close()
        askRun = nil
        asking = nil
        askPhase = nil
        askTask = nil
        askProcess = nil
        askStream.finish()
    }

    /// 失败的那一题按「重试」
    func retryAsk() {
        guard let failure = askFailure, asking == nil else { return }
        let request = failure.request
        switch request.target {
        case .meeting(let id): askMeeting(request.question, meetingId: id, replacing: request.replacing)
        // 录音中问的：还在录这场时照旧用实时逐字稿；已经停止录音（在会议页的提问标签页按重试）时改用这场的逐字稿问（同 reanswer）
        case .live(let id):
            if recorder.isRecording, recorder.meetingId == id { askLive(request.question, replacing: request.replacing) }
            else { askMeeting(request.question, meetingId: id, replacing: request.replacing) }
        case .all: askAll(request.question, scope: request.scope, folder: request.folder, replacing: request.replacing)
        }
    }

    /// 同一题再问一次，成功后换掉原本的回答。还在录这场而且是录音中问的用实时逐字稿，其他用正式逐字稿（存成一般的提问）；
    /// 问所有会议用原本的范围和文件夹（记在回答里；旧的记录没记时用现在选的），那个文件夹删掉了、或没选文件夹时用所有会议
    func reanswer(_ record: QuestionRecord) {
        guard asking == nil, let id = record.id else { return }
        if let meetingId = record.meetingId {
            if record.isLive, recorder.isRecording, recorder.meetingId == meetingId { askLive(record.question, replacing: id) }
            else { askMeeting(record.question, meetingId: meetingId, replacing: id) }
        } else {
            var scope = AskScope(rawValue: record.scope) ?? .all
            var folder: Int64?
            if scope == .folder {
                folder = record.decoded?.folder ?? folderFilter
                if folderTree.folder(folder) == nil { scope = .all; folder = nil }
            }
            askAll(record.question, scope: scope, folder: folder, replacing: id)
        }
    }

    /// 这一题不能重新回答、删除的原因（正在回答、整理工具不能用）；可以是 nil
    var questionActionBlocked: String? {
        if asking != nil { return String(localized: "正在回答上一个问题") }
        return askUnavailableReason
    }

    func deleteQuestion(_ record: QuestionRecord) {
        guard let id = record.id, askStream.request?.replacing != id else { return }
        try? db.deleteQuestion(id: id)
        reloadQuestions(meetingId: record.meetingId)
    }

    /// 只在主动关闭或发起下一题时清除。视图重建时保留原问题和重试范围。
    func clearAskFailure(_ target: AskTarget) {
        if askFailure?.request.target == target { askFailure = nil }
    }

    /// 拷贝回答（纯文字，界面语言）
    func copyAnswer(_ record: QuestionRecord) {
        guard let answer = record.decoded else { return }
        let content = AnswerContent(answer, meetingTitle: { id in self.meetings.first { $0.id == id }?.meeting.displayTitle },
                                    meetingDate: { id in self.meetings.first { $0.id == id }?.meeting.meetingDate })
        copyText(content.plainText)
    }

    func copyText(_ text: String) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "debugCaptureClipboard") { debugClipboard = text; return }
        #endif
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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

    /// 常用的问题（R162.4）：按钮上的短名字、送出的问题
    static var quickQuestions: [(label: String, question: String)] {
        [(String(localized: "刚刚在讲什么"), String(localized: "最近几分钟在讨论什么？重点是什么？")),
         (String(localized: "决定了什么"), String(localized: "到目前为止决定了什么？还有什么还没定案？")),
         (String(localized: "帮我想一句回复"), String(localized: "针对刚刚的讨论，帮我想一句现在可以说的回复。")),
         (String(localized: "我可以问什么"), String(localized: "有哪些地方还没讲清楚、我可以提出来问？"))]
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

/// 正在问的那一题（design §136.4）
struct AskRequest: Equatable {
    enum Phase: Equatable {
        case preparing, keywords, searching, answering, saving, cancelled, failed(String)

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

    var phase: Phase = .preparing
    var target: AskTarget
    var question: String
    var provider: LLMProvider
    /// 问所有会议的范围；范围是「目前的文件夹」时是哪个文件夹（重试用同一个）
    var scope: AskScope = .all
    var folder: Int64?
    /// 重新回答：换掉哪一题（问答的 id）
    var replacing: Int64?
    var startedAt = Date()
}

/// 回答失败的那一题（R161.4）
struct AskFailure: Equatable {
    var request: AskRequest
    var message: String { request.phase.label }

    init(request: AskRequest, phase: AskRequest.Phase) {
        self.request = request
        self.request.phase = phase
    }
}

/// 还没出字就停止的那一题（R161.3）：问题放回输入框
struct AskRestore: Equatable {
    var target: AskTarget
    var question: String
}

/// 正在回答的那一块读的（design §136.4）：出字时只有它重画
@Observable @MainActor
final class AskStream {
    private(set) var request: AskRequest?

    func updatePhase(_ phase: AskRequest.Phase) { request?.phase = phase }
    /// 一半的回答（节流后才设）；还没出字是 nil
    var draft: AskPrompt.Answer?

    func start(_ request: AskRequest) {
        self.request = request
        draft = nil
    }

    func finish() {
        request = nil
        draft = nil
    }
}

/// 一次提问进行中的东西（design §136.4）：节流、验证出处要的、停止时怎么存
@MainActor
final class AskRun {
    let request: AskRequest
    let record: (AskPrompt.Answer) -> QuestionRecord
    /// 验证出处用：问所有会议是送出的会议；单场 nil
    var meetingIds: Set<Int64>?
    var documentCitations = false
    /// 存成一题之前补上的（问所有会议的关键词、找到的会议、日期）
    var complete: (inout AskPrompt.Answer) -> Void = { _ in }
    var throttle: LLMStreamThrottle?

    init(request: AskRequest, record: @escaping (AskPrompt.Answer) -> QuestionRecord) {
        self.request = request
        self.record = record
    }
}
