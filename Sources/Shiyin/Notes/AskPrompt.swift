import Foundation

/// 对会议提问（design §21.8、R19.6、D32）：单场用会议记录和逐字稿回答；跨会议先抽搜索关键词，再用全文搜索找到的片段回答
enum AskPrompt {
    struct Citation: Codable, Hashable {
        /// 跨会议时是哪一场会议；单场时没有
        var meetingId: Int64?
        var time: String
        var quote: String

        init(meetingId: Int64? = nil, time: String, quote: String) {
            self.meetingId = meetingId
            self.time = time
            self.quote = quote
        }

        /// 模型不一定照 schema 填（design §21.8）：time、quote 没有或是 null 时当成空字符串，之后由 validate 丢掉用不到的
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            meetingId = try? c.decodeIfPresent(Int64.self, forKey: .meetingId)
            time = (try? c.decodeIfPresent(String.self, forKey: .time)) ?? ""
            quote = (try? c.decodeIfPresent(String.self, forKey: .quote)) ?? ""
        }

        private enum CodingKeys: String, CodingKey { case meetingId, time, quote }
    }

    /// 重点（R139.1、design §111）：一句话，sources 是依据的 citations 的序号（从 1 开始）
    struct Point: Codable, Hashable {
        var text: String
        var sources: [Int]

        init(text: String, sources: [Int]) {
            self.text = text
            self.sources = sources
        }

        /// 模型不一定照 schema 填：text 没有是空字符串（之后由 validate 丢掉），sources 里不是整数的略过
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
            sources = ((try? c.decodeIfPresent([Lossy<Int>].self, forKey: .sources)) ?? nil)?.compactMap(\.value) ?? []
        }

        private enum CodingKeys: String, CodingKey { case text, sources }
    }

    struct Answer: Codable, Hashable {
        /// 结论：一两句直接回答（旧的存档是整段回答，可能有「- 」列点）
        var answer: String
        /// 重点（R139.1）；旧的存档没有，是 nil
        var points: [Point]?
        /// 提供的内容里有没有提到
        var found: Bool
        var citations: [Citation]
        /// 跨会议：用了哪些关键词、送了哪些会议（存起来给画面显示「参考了 N 场会议」）
        var keywords: [String]?
        var meetingIds: [Int64]?
        /// 跨会议：照问题里的时间范围找的那段期间（R139.3），YYYY-MM-DD
        var dateFrom: String?
        var dateTo: String?

        init(answer: String, points: [Point]? = nil, found: Bool, citations: [Citation], keywords: [String]? = nil, meetingIds: [Int64]? = nil,
             dateFrom: String? = nil, dateTo: String? = nil) {
            self.answer = answer
            self.points = points
            self.found = found
            self.citations = citations
            self.keywords = keywords
            self.meetingIds = meetingIds
            self.dateFrom = dateFrom
            self.dateTo = dateTo
        }

        /// 只有 answer 一定要有（design §21.8）：found 没有时看有没有出处，citations 没有是空的，不是对象的出处略过
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            answer = try c.decode(String.self, forKey: .answer)
            points = ((try? c.decodeIfPresent([Lossy<Point>].self, forKey: .points)) ?? nil)?.compactMap(\.value)
            citations = ((try? c.decodeIfPresent([Lossy<Citation>].self, forKey: .citations)) ?? nil)?.compactMap(\.value) ?? []
            found = (try? c.decodeIfPresent(Bool.self, forKey: .found)) ?? !citations.isEmpty
            keywords = try? c.decodeIfPresent([String].self, forKey: .keywords)
            meetingIds = try? c.decodeIfPresent([Int64].self, forKey: .meetingIds)
            dateFrom = try? c.decodeIfPresent(String.self, forKey: .dateFrom)
            dateTo = try? c.decodeIfPresent(String.self, forKey: .dateTo)
        }

        private enum CodingKeys: String, CodingKey { case answer, points, found, citations, keywords, meetingIds, dateFrom, dateTo }
    }

    /// 数组里解不了的项目变成 nil，不让整个数组失败
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    /// 跨会议时一场会议的资料：会议记录的摘要、决议，加上搜索命中的段落（前后各一段）
    struct MeetingBlock {
        var id: Int64
        var title: String
        var date: String
        var summary: [String]
        var lines: [String]      // [时间] 说话者：内容
    }

    // MARK: 输出格式

    private static let pointItems = #"{"type":"object","additionalProperties":false,"required":["text","sources"],"properties":{"text":{"type":"string"},"sources":{"type":"array","items":{"type":"integer"}}}}"#
    private static let citationItems = #"{"type":"object","additionalProperties":false,"required":["time","quote"],"properties":{"time":{"type":"string"},"quote":{"type":"string"}}}"#
    private static let crossCitationItems = #"{"type":"object","additionalProperties":false,"required":["meetingId","time","quote"],"properties":{"meetingId":{"type":"integer"},"time":{"type":"string"},"quote":{"type":"string"}}}"#

    static let meetingSchema = #"{"type":"object","additionalProperties":false,"required":["answer","points","found","citations"],"properties":{"answer":{"type":"string"},"points":{"type":"array","items":"# + pointItems + #"},"found":{"type":"boolean"},"citations":{"type":"array","items":"# + citationItems + "}}}"
    static let allSchema = #"{"type":"object","additionalProperties":false,"required":["answer","points","found","citations"],"properties":{"answer":{"type":"string"},"points":{"type":"array","items":"# + pointItems + #"},"found":{"type":"boolean"},"citations":{"type":"array","items":"# + crossCitationItems + "}}}"
    static let keywordsSchema = #"{"type":"object","additionalProperties":false,"required":["keywords","dateFrom","dateTo"],"properties":{"keywords":{"type":"array","items":{"type":"string"}},"dateFrom":{"type":"string"},"dateTo":{"type":"string"}}}"#

    /// 工具说明是给模型看的，不是界面文字
    static let meetingFormat = LLMClient.OutputFormat(schema: meetingSchema, toolName: "save_answer", toolDescription: "Save the answer to the question")
    static let allFormat = LLMClient.OutputFormat(schema: allSchema, toolName: "save_answer", toolDescription: "Save the answer to the question")
    static let keywordsFormat = LLMClient.OutputFormat(schema: keywordsSchema, toolName: "save_search_keywords",
                                                      toolDescription: "Save the search keywords for the question")

    // MARK: 提示词（中文、英文、日文各一份）

    /// documents：有参考文件时加一条（design §39.3、R61.6）
    static func meetingSystem(_ l: MeetingLanguage, documents: Bool = false, screens: Bool = false) -> String {
        var text = meetingSystemBase(l)
        if documents { text += "\n" + DocumentPrompt.askRule(l, number: ScreenPrompt.nextRuleNumber(after: text)) }
        // 会议中的画面（design §83.5、R109.7）：只带文字，不送图片
        if screens { text += "\n" + ScreenPrompt.askRule(l, number: ScreenPrompt.nextRuleNumber(after: text)) }
        return text
    }

    private static func meetingSystemBase(_ l: MeetingLanguage) -> String {
        l.prompt(zh: """
        你是会议助理，只根据提供的这场会议的内容（会议记录和逐字稿）回答用户的问题。

        规则：
        1. 只用提供的内容回答，不要推测，也不要补充外部知识。内容里没有提到，就说这场会议没有提到，found 填 false。
        2. answer 是结论：用一两句话直接回答问题，不要列点。
        3. points 是支持结论的重点：每点一句（40 字以内），最多 6 点；sources 填这一点依据的 citations 序号（第一个是 1）。答案很简单、一句就说完时，points 可以是空的。
        4. 每个重点都要有依据，放在 citations：time 照逐字稿的 [mm:ss] 或 [h:mm:ss] 写，quote 是那一段的原文（节录，60 字以内）。
        5. 问题提到时间（上周、昨天、这个月…）时，照提供的今天日期算，回答里写出实际的日期。
        6. 用提问的语言回答；中文回答一律用简体中文（大陆用语），citations 的 quote 保留原文。
        """, en: """
        You are a meeting assistant. Answer the user's question using only the content provided from this meeting (the meeting notes and transcript).

        Rules:
        1. Use only the provided content. Do not guess or add outside knowledge. If the content does not mention it, say the meeting did not cover it and set "found" to false.
        2. "answer" is the conclusion: answer the question directly in one or two sentences, without a list.
        3. "points" are the key points behind the conclusion: one sentence each (at most 25 words), at most 6 points; "sources" lists the numbers of the citations each point is based on (the first citation is 1). If the answer is simple and fits in one sentence, "points" can be empty.
        4. Back every point with a citation: "time" as written in the transcript ([mm:ss] or [h:mm:ss]), "quote" the original words of that segment (an excerpt, at most 30 words).
        5. If the question mentions a time (last week, yesterday, this month…), work it out from the date given as today and state the actual dates in the answer.
        6. Answer in the language of the question.
        """, ja: """
        あなたは会議アシスタントです。提供されたこの会議の内容（議事録と文字起こし）だけに基づいて、ユーザーの質問に答えてください。

        ルール：
        1. 提供された内容だけで答える。推測や外部の知識の補足はしない。内容に出てこない場合は、この会議では触れられていないと答え、found を false にする。
        2. answer は結論：質問に一、二文で直接答える。箇条書きにしない。
        3. points は結論を支える要点：一点一文（40 字以内）、最大 6 点。sources にはその要点の根拠になる citations の番号を入れる（最初が 1）。答えが簡単で一文で済む場合、points は空でもよい。
        4. 要点ごとに根拠を citations に入れる：time は文字起こしの [mm:ss] または [h:mm:ss] のとおり、quote はその段落の原文（抜粋、60 字以内）。
        5. 質問に時期（先週、昨日、今月…）が出てきたら、与えられた今日の日付をもとに考え、回答に実際の日付を書く。
        6. 質問と同じ言語で答える。
        """)
    }

    static func allSystem(_ l: MeetingLanguage) -> String {
        l.prompt(zh: """
        你是会议助理，只根据提供的几场会议的片段回答用户的问题。每场会议有编号、标题、日期、会议记录的摘要，以及跟问题有关的逐字稿片段。

        规则：
        1. 只用提供的内容回答，不要推测，也不要补充外部知识。都没有提到，就说找不到相关的内容，found 填 false。
        2. answer 是结论：用一两句话直接回答问题，不要列点。
        3. points 是支持结论的重点：每点一句（40 字以内），最多 6 点，不同会议的内容要说清楚是哪一场；sources 填这一点依据的 citations 序号（第一个是 1）。答案很简单、一句就说完时，points 可以是空的。
        4. 每个重点都要有依据，放在 citations：meetingId 是那场会议的编号，time 照逐字稿片段的 [mm:ss] 或 [h:mm:ss] 写，quote 是原文（节录，60 字以内）。
        5. 会议的编号只放在 citations；answer 和 points 提到会议时写标题或日期，不要写编号。
        6. 问题提到时间范围（上周、昨天、这个月…）时，照提供的今天日期算，回答里写出实际的日期范围；那段期间没有会议就直接说。
        7. 用提问的语言回答；中文回答一律用简体中文（大陆用语），citations 的 quote 保留原文。
        """, en: """
        You are a meeting assistant. Answer the user's question using only the excerpts provided from several meetings. Each meeting has an ID, title, date, a summary from its notes, and transcript excerpts related to the question.

        Rules:
        1. Use only the provided content. Do not guess or add outside knowledge. If none of it is relevant, say nothing related was found and set "found" to false.
        2. "answer" is the conclusion: answer the question directly in one or two sentences, without a list.
        3. "points" are the key points behind the conclusion: one sentence each (at most 25 words), at most 6 points, making clear which meeting each comes from; "sources" lists the numbers of the citations each point is based on (the first citation is 1). If the answer is simple and fits in one sentence, "points" can be empty.
        4. Back every point with a citation: "meetingId" is the meeting's ID, "time" as written in the excerpt ([mm:ss] or [h:mm:ss]), "quote" the original words (an excerpt, at most 30 words).
        5. Meeting IDs go only in the citations. In "answer" and "points", refer to a meeting by its title or date, never by its ID.
        6. If the question mentions a time range (last week, yesterday, this month…), work it out from the date given as today and state the actual dates in the answer. If there were no meetings in that period, say so.
        7. Answer in the language of the question.
        """, ja: """
        あなたは会議アシスタントです。提供された複数の会議の抜粋だけに基づいて、ユーザーの質問に答えてください。各会議には番号、タイトル、日付、議事録の要約、質問に関係する文字起こしの抜粋があります。

        ルール：
        1. 提供された内容だけで答える。推測や外部の知識の補足はしない。関係する内容がなければ、見つからなかったと答え、found を false にする。
        2. answer は結論：質問に一、二文で直接答える。箇条書きにしない。
        3. points は結論を支える要点：一点一文（40 字以内）、最大 6 点。どの会議の内容かをはっきりさせる。sources にはその要点の根拠になる citations の番号を入れる（最初が 1）。答えが簡単で一文で済む場合、points は空でもよい。
        4. 要点ごとに根拠を citations に入れる：meetingId はその会議の番号、time は抜粋の [mm:ss] または [h:mm:ss] のとおり、quote は原文（抜粋、60 字以内）。
        5. 会議の番号は citations にだけ入れる。answer と points で会議に触れるときはタイトルか日付で書き、番号は書かない。
        6. 質問に期間（先週、昨日、今月…）が出てきたら、与えられた今日の日付をもとに考え、回答に実際の日付の範囲を書く。その期間に会議がなければ、そう答える。
        7. 質問と同じ言語で答える。
        """)
    }

    static func keywordsSystem(_ l: MeetingLanguage) -> String {
        l.prompt(zh: """
        把用户对会议的问题，转成用来全文搜索会议逐字稿的关键词。

        规则：
        1. 3～8 个关键词，最重要的放前面。
        2. 包含同义词、常见的说法、中英文写法、简称（例如「寄信」也列「邮件」「mail」「SendGrid」）。
        3. 每个关键词是一个词或短语，至少 2 个字，不要整句、不要「会议」「讨论」这种每场都有的词。
        4. 问题有时间范围（上周、昨天、这个月、10 月…）时，照提供的今天日期填 dateFrom、dateTo（YYYY-MM-DD，含头尾）；没有就填空字符串。「上周」这种时间的说法不要当成关键词。
        """, en: """
        Turn the user's question about their meetings into keywords for a full-text search of meeting transcripts.

        Rules:
        1. 3 to 8 keywords, most important first.
        2. Include synonyms, common phrasings, spellings in other languages and abbreviations (for "email", also list "mail", "SendGrid").
        3. Each keyword is a word or short phrase of at least 2 characters. No full sentences, and no words every meeting has, like "meeting" or "discuss".
        4. If the question refers to a time range (last week, yesterday, this month, October…), fill "dateFrom" and "dateTo" (YYYY-MM-DD, inclusive) based on the date given as today; otherwise use empty strings. Do not use time words such as "last week" as keywords.
        """, ja: """
        会議についてのユーザーの質問を、会議の文字起こしを全文検索するためのキーワードに変換してください。

        ルール：
        1. キーワードは 3～8 個、重要なものから並べる。
        2. 同義語、よく使う言い方、英語・日本語の表記、略称も入れる（「メール送信」なら「メール」「mail」「SendGrid」も）。
        3. 各キーワードは語か短いフレーズで 2 文字以上。文全体や、「会議」「議論」のようにどの会議にもある語は入れない。
        4. 質問に期間（先週、昨日、今月、10 月…）があるときは、与えられた今日の日付をもとに dateFrom、dateTo（YYYY-MM-DD、両端を含む）を入れる。ないときは空文字列。「先週」のような時間の言葉はキーワードにしない。
        """)
    }

    /// 提示词最前面一行今天的日期（R139.3）：「今天：2026-11-29（星期日）」；today 是 YYYY-MM-DD
    static func todayLine(_ today: String, _ l: MeetingLanguage) -> String {
        let weekday = DateText.weekday(today, language: l)
        return l.prompt(zh: "今天：\(today)（\(weekday)）", en: "Today: \(today) (\(weekday))", ja: "今日：\(today)（\(weekday)）")
    }

    /// 今天（YYYY-MM-DD）；DEBUG 的 -debugToday 2026-11-29 固定（验证日期范围，design §111）
    static var today: String {
        #if DEBUG
        if let fixed = UserDefaults.standard.string(forKey: "debugToday"), DateText.date(fixed) != nil { return fixed }
        #endif
        return DateText.string(Date())
    }

    static func meetingPrompt(meeting: Meeting, notes: MeetingNotes?, lines: [String], history: [(question: String, answer: String)],
                              question: String, today: String, documents: [DocumentText] = [], screens: [ScreenText] = []) -> String {
        let l = meeting.meetingLanguage
        let colon = l.prompt(zh: "：", en: ": ", ja: "：")
        var out: [String] = [todayLine(today, l), ""]
        out.append(l.prompt(zh: "会议标题", en: "Meeting title", ja: "会議タイトル") + colon + meeting.displayTitle)
        out.append(l.prompt(zh: "会议日期", en: "Meeting date", ja: "会議の日付") + colon + meeting.meetingDate)
        if !meeting.participantList.isEmpty {
            out.append(l.prompt(zh: "参加者", en: "Participants", ja: "参加者") + colon + meeting.participantList.joined(separator: l.prompt(zh: "、", en: ", ", ja: "、")))
        }
        if let notes {
            out.append("")
            out.append(l.prompt(zh: "会议记录（JSON）", en: "Meeting notes (JSON)", ja: "議事録（JSON）") + colon)
            out.append(notes.jsonString())
        }
        if !screens.isEmpty {
            out.append("")
            out.append(ScreenPrompt.block(screens, language: l))
        }
        if !documents.isEmpty {
            out.append("")
            out.append(DocumentPrompt.block(documents, language: l))
        }
        out.append("")
        out.append(l.prompt(zh: "逐字稿（[时间] 说话者：内容）", en: "Transcript ([time] speaker: text)", ja: "文字起こし（[時刻] 話者：内容）") + colon)
        out += lines
        if !history.isEmpty {
            out.append("")
            out.append(l.prompt(zh: "之前的问答（追问时参考）", en: "Earlier questions and answers (for follow-ups)", ja: "これまでの質問と回答（追加の質問の参考）") + colon)
            for item in history {
                out.append("Q" + colon + item.question)
                out.append("A" + colon + item.answer)
            }
        }
        out.append("")
        out.append(l.prompt(zh: "问题", en: "Question", ja: "質問") + colon + question)
        return out.joined(separator: "\n")
    }

    static func allPrompt(_ l: MeetingLanguage, blocks: [MeetingBlock], question: String, today: String) -> String {
        let colon = l.prompt(zh: "：", en: ": ", ja: "：")
        var out: [String] = [todayLine(today, l), ""]
        for block in blocks {
            out.append(l.prompt(zh: "【会议 \(block.id)】", en: "[Meeting \(block.id)]", ja: "【会議 \(block.id)】") + " \(block.title)（\(block.date)）")
            if !block.summary.isEmpty {
                out.append(l.prompt(zh: "摘要、决议与待办", en: "Summary, decisions and action items", ja: "要約・決定事項・ToDo") + colon)
                out += block.summary.map { "- " + $0 }
            }
            if !block.lines.isEmpty {
                out.append(l.prompt(zh: "逐字稿片段", en: "Transcript excerpts", ja: "文字起こしの抜粋") + colon)
                out += block.lines
            }
            out.append("")
        }
        out.append(l.prompt(zh: "问题", en: "Question", ja: "質問") + colon + question)
        return out.joined(separator: "\n")
    }

    static func keywordsPrompt(_ l: MeetingLanguage, question: String, today: String) -> String {
        todayLine(today, l) + "\n" + l.prompt(zh: "问题：", en: "Question: ", ja: "質問：") + question
    }

    // MARK: 录音中提问（design §129、R154）

    /// 录音中提问：单场的版本，开头和规则 1 改成「到目前为止」，加一条说明实时逐字稿（规则 7）；参考文件、画面的规则照单场接在后面
    static func liveSystem(_ l: MeetingLanguage, documents: Bool = false, screens: Bool = false) -> String {
        var text = liveSystemBase(l)
        if documents { text += "\n" + DocumentPrompt.askRule(l, number: ScreenPrompt.nextRuleNumber(after: text)) }
        if screens { text += "\n" + ScreenPrompt.askRule(l, number: ScreenPrompt.nextRuleNumber(after: text)) }
        return text
    }

    private static func liveSystemBase(_ l: MeetingLanguage) -> String {
        l.prompt(zh: """
        你是会议助理，这场会议还在进行中。只根据提供的这场会议到目前为止的内容（实时逐字稿和用户的笔记）回答用户的问题。

        规则：
        1. 只用提供的内容回答，不要推测，也不要补充外部知识。内容里没有提到，就说到目前为止还没提到，found 填 false。
        2. answer 是结论：用一两句话直接回答问题，不要列点。
        3. points 是支持结论的重点：每点一句（40 字以内），最多 6 点；sources 填这一点依据的 citations 序号（第一个是 1）。答案很简单、一句就说完时，points 可以是空的。
        4. 每个重点都要有依据，放在 citations：time 照逐字稿的 [mm:ss] 或 [h:mm:ss] 写，quote 是那一段的原文（节录，60 字以内）。
        5. 问题提到时间（上周、昨天、这个月…）时，照提供的今天日期算，回答里写出实际的日期。
        6. 用提问的语言回答；中文回答一律用简体中文（大陆用语），citations 的 quote 保留原文。
        7. 逐字稿是会议进行中的实时识别，可能有错字、没有分说话者，会议还没结束：只根据目前为止的内容回答；问到谁说的，就说逐字稿没有分说话者，不要猜。
        """, en: """
        You are a meeting assistant, and this meeting is still in progress. Answer the user's question using only the content provided from this meeting so far (the live transcript and the user's notes).

        Rules:
        1. Use only the provided content. Do not guess or add outside knowledge. If the content does not mention it, say it has not come up so far and set "found" to false.
        2. "answer" is the conclusion: answer the question directly in one or two sentences, without a list.
        3. "points" are the key points behind the conclusion: one sentence each (at most 25 words), at most 6 points; "sources" lists the numbers of the citations each point is based on (the first citation is 1). If the answer is simple and fits in one sentence, "points" can be empty.
        4. Back every point with a citation: "time" as written in the transcript ([mm:ss] or [h:mm:ss]), "quote" the original words of that segment (an excerpt, at most 30 words).
        5. If the question mentions a time (last week, yesterday, this month…), work it out from the date given as today and state the actual dates in the answer.
        6. Answer in the language of the question.
        7. The transcript is live speech recognition from a meeting that has not ended: it may contain recognition errors and does not identify speakers. Answer only from what has been said so far; if asked who said something, say the transcript does not identify speakers, and do not guess.
        """, ja: """
        あなたは会議アシスタントです。この会議はまだ進行中です。提供されたこの会議のここまでの内容（リアルタイムの文字起こしとユーザーのメモ）だけに基づいて、ユーザーの質問に答えてください。

        ルール：
        1. 提供された内容だけで答える。推測や外部の知識の補足はしない。内容に出てこない場合は、ここまでではまだ触れられていないと答え、found を false にする。
        2. answer は結論：質問に一、二文で直接答える。箇条書きにしない。
        3. points は結論を支える要点：一点一文（40 字以内）、最大 6 点。sources にはその要点の根拠になる citations の番号を入れる（最初が 1）。答えが簡単で一文で済む場合、points は空でもよい。
        4. 要点ごとに根拠を citations に入れる：time は文字起こしの [mm:ss] または [h:mm:ss] のとおり、quote はその段落の原文（抜粋、60 字以内）。
        5. 質問に時期（先週、昨日、今月…）が出てきたら、与えられた今日の日付をもとに考え、回答に実際の日付を書く。
        6. 質問と同じ言語で答える。
        7. 文字起こしは会議中のリアルタイム認識で、誤字があることがあり、話者は区別されておらず、会議はまだ終わっていない。ここまでの内容だけに基づいて答える。誰が言ったかを聞かれたら、文字起こしでは話者が区別されていないと答え、推測しない。
        """)
    }

    /// 实时逐字稿的句子（已经定稿的）：「[时间] 内容」，没有说话者；时间从录音开始算。前后空白去掉、空的句子不送
    static func liveLines(_ lines: [(start: Double, text: String)]) -> [String] {
        lines.compactMap { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : "[\(TimeFormat.string(line.start))] \(text)"
        }
    }

    /// 录音中提问的内容（design §129.2）：没有会议记录；带用户的笔记、标记重点、到目前为止的实时逐字稿
    static func livePrompt(meeting: Meeting, lines: [String], bookmarks: [Bookmark], history: [(question: String, answer: String)],
                           question: String, today: String, documents: [DocumentText] = [], screens: [ScreenText] = []) -> String {
        let l = meeting.meetingLanguage
        let colon = l.prompt(zh: "：", en: ": ", ja: "：")
        let separator = l.prompt(zh: "、", en: ", ", ja: "、")
        var out: [String] = [todayLine(today, l), ""]
        let title = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { out.append(l.prompt(zh: "会议标题", en: "Meeting title", ja: "会議タイトル") + colon + title) }
        out.append(l.prompt(zh: "会议日期", en: "Meeting date", ja: "会議の日付") + colon + meeting.meetingDate)
        let profile = l.profile
        out.append(l.prompt(zh: "会议语言", en: "Meeting language", ja: "会議の言語") + colon
                   + l.prompt(zh: profile.uiName.zh, en: profile.uiName.en, ja: profile.name))
        if !meeting.participantList.isEmpty {
            out.append(l.prompt(zh: "参加者", en: "Participants", ja: "参加者") + colon + meeting.participantList.joined(separator: separator))
        }
        let notes = meeting.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            out.append("")
            out.append(l.prompt(zh: "用户笔记（[时间] 是做笔记时的录音时间）", en: "User notes ([time] is the recording time when the note was taken)",
                                ja: "ユーザーのメモ（[時刻] はメモを取ったときの録音時刻）") + colon)  // l10n-skip
            out.append(notes)
        }
        if !bookmarks.isEmpty {
            out.append("")
            out.append(l.prompt(zh: "重点标记", en: "Bookmarks", ja: "ブックマーク") + colon
                       + bookmarks.map { TimeFormat.string($0.time) + ($0.label.isEmpty ? "" : " \($0.label)") }.joined(separator: separator))
        }
        if !screens.isEmpty {
            out.append("")
            out.append(ScreenPrompt.block(screens, language: l))
        }
        if !documents.isEmpty {
            out.append("")
            out.append(DocumentPrompt.block(documents, language: l))
        }
        out.append("")
        out.append(l.prompt(zh: "实时逐字稿（[时间] 内容；会议进行中，还没分说话者）", en: "Live transcript ([time] text; the meeting is in progress, no speaker labels)",
                            ja: "リアルタイムの文字起こし（[時刻] 内容。会議中で、話者は区別されていない）") + colon)  // l10n-skip
        out += lines
        if !history.isEmpty {
            out.append("")
            out.append(l.prompt(zh: "之前的问答（追问时参考）", en: "Earlier questions and answers (for follow-ups)", ja: "これまでの質問と回答（追加の質問の参考）") + colon)
            for item in history {
                out.append("Q" + colon + item.question)
                out.append("A" + colon + item.answer)
            }
        }
        out.append("")
        out.append(l.prompt(zh: "问题", en: "Question", ja: "質問") + colon + question)
        return out.joined(separator: "\n")
    }

    // MARK: 送出

    @MainActor
    static func generate<T: Decodable>(_ type: T.Type, provider: LLMProvider, model: String,
                                       thinkingEffort: ThinkingEffort = .auto, system: String, prompt: String,
                                       format: LLMClient.OutputFormat, onStart: (Subprocess) -> Void) async throws -> T {
        let data = try await LLMClient.generateJSON(provider: provider, model: model, thinkingEffort: thinkingEffort,
                                                  system: system, prompt: prompt, format: format, onStart: onStart)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw LLMError.badAnswer(error.localizedDescription + provider.badOutputHint) }
    }

    /// 丢掉不能用的出处：时间格式不对、跨会议时不是提供的会议
    /// documentCitations：这场会议有参考文件，time 是空的引用是文件的出处，留着（design §39.3）
    /// 同一段原文（同一场、同一个时间、同样的字）只留第一个；重点的 sources 跟着换成留下来的序号，指到被丢掉的出处的拿掉（R139.1）
    static func validate(_ answer: Answer, meetingIds: Set<Int64>?, documentCitations: Bool = false) -> Answer {
        var result = answer
        result.answer = answer.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        var kept: [Citation] = []
        var renumber: [Int: Int] = [:]   // 原本的序号 → 留下来的序号（都从 1 开始）
        for (index, original) in answer.citations.enumerated() {
            var c = original
            c.time = TimeFormat.clean(c.time)
            c.quote = c.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            let fromDocument = documentCitations && meetingIds == nil && c.time.isEmpty && !c.quote.isEmpty
            guard fromDocument || TimeFormat.seconds(c.time) != nil else { continue }
            if let meetingIds {
                guard let id = c.meetingId, meetingIds.contains(id) else { continue }
            } else {
                c.meetingId = nil
            }
            if let same = kept.firstIndex(of: c) {
                renumber[index + 1] = same + 1
            } else {
                kept.append(c)
                renumber[index + 1] = kept.count
            }
        }
        result.citations = kept
        result.points = answer.points?.compactMap { point in
            let text = point.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var sources: [Int] = []
            for n in point.sources { if let m = renumber[n], !sources.contains(m) { sources.append(m) } }
            return Point(text: text, sources: sources)
        }
        return result
    }

    /// 跨会议的会议资料里的一条待办（R139.3：「上周要做什么」要看得到待办）
    static func actionLine(_ item: MeetingNotes.ActionItem, language l: MeetingLanguage) -> String {
        let owner = item.owner.trimmingCharacters(in: .whitespaces)
        let colon = l.prompt(zh: "：", en: ": ", ja: "：")
        let task = item.task.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        var text = l.prompt(zh: "待办", en: "Action item", ja: "ToDo") + colon + (owner.isEmpty ? "" : owner + colon) + task
        if !item.due.isEmpty { text += l.prompt(zh: "（期限 \(item.due)）", en: " (due \(item.due))", ja: "（期限 \(item.due)）") }
        return item.time.isEmpty ? text : "[\(item.time)] \(text)"
    }

    /// 抽出来的日期范围：两个都是日期才算，重新写成 YYYY-MM-DD（模型可能回没补零的「2026-2-3」，照字符串比会对不上会议日期）；颠倒了就对调
    static func dateRange(from: String?, to: String?) -> ClosedRange<String>? {
        guard let fromDate = from.flatMap({ DateText.date($0.trimmingCharacters(in: .whitespaces)) }),
              let toDate = to.flatMap({ DateText.date($0.trimmingCharacters(in: .whitespaces)) }) else { return nil }
        let (a, b) = (DateText.string(fromDate), DateText.string(toDate))
        return min(a, b)...max(a, b)
    }

    /// 追问时带进提示词的上一个回答：结论接重点（「- 」开头）
    static func historyText(_ answer: Answer) -> String {
        ([answer.answer] + (answer.points ?? []).map { "- " + $0.text }).joined(separator: "\n")
    }
}
