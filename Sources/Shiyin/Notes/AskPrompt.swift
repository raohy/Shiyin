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
        /// AI 自己的建议（R162.1）：会议里没说过的想法；旧的存档没有，是 nil
        var suggestions: [String]?
        /// 提供的内容里有没有提到
        var found: Bool
        var citations: [Citation]
        /// 跨会议：用了哪些关键词、送了哪些会议（存起来给画面显示「参考了 N 场会议」）
        var keywords: [String]?
        var meetingIds: [Int64]?
        /// 跨会议：照问题里的时间范围找的那段期间（R139.3），YYYY-MM-DD
        var dateFrom: String?
        var dateTo: String?
        /// 回答到一半按了「停止」（R161.3）：只有停止的才是 true
        var stopped: Bool?
        /// 跨会议、范围是「目前的文件夹」时问的是哪个文件夹（重新回答用原本的，不用现在选的；2026-12-15 code review）
        var folder: Int64?

        init(answer: String, points: [Point]? = nil, suggestions: [String]? = nil, found: Bool, citations: [Citation], keywords: [String]? = nil,
             meetingIds: [Int64]? = nil, dateFrom: String? = nil, dateTo: String? = nil) {
            self.answer = answer
            self.points = points
            self.suggestions = suggestions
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
            suggestions = ((try? c.decodeIfPresent([Lossy<String>].self, forKey: .suggestions)) ?? nil)?.compactMap(\.value)
            citations = ((try? c.decodeIfPresent([Lossy<Citation>].self, forKey: .citations)) ?? nil)?.compactMap(\.value) ?? []
            found = (try? c.decodeIfPresent(Bool.self, forKey: .found)) ?? !citations.isEmpty
            keywords = try? c.decodeIfPresent([String].self, forKey: .keywords)
            meetingIds = try? c.decodeIfPresent([Int64].self, forKey: .meetingIds)
            dateFrom = try? c.decodeIfPresent(String.self, forKey: .dateFrom)
            dateTo = try? c.decodeIfPresent(String.self, forKey: .dateTo)
            stopped = (try? c.decodeIfPresent(Bool.self, forKey: .stopped)) == true ? true : nil
            folder = try? c.decodeIfPresent(Int64.self, forKey: .folder)
        }

        private enum CodingKeys: String, CodingKey { case answer, points, suggestions, found, citations, keywords, meetingIds, dateFrom, dateTo, stopped, folder }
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

    /// suggestions：AI 自己的建议（R162.1、design §136.6），放在 points 后面
    static let meetingSchema = #"{"type":"object","additionalProperties":false,"required":["answer","points","suggestions","found","citations"],"properties":{"answer":{"type":"string"},"points":{"type":"array","items":"# + pointItems + #"},"suggestions":{"type":"array","items":{"type":"string"}},"found":{"type":"boolean"},"citations":{"type":"array","items":"# + citationItems + "}}}"
    static let allSchema = #"{"type":"object","additionalProperties":false,"required":["answer","points","suggestions","found","citations"],"properties":{"answer":{"type":"string"},"points":{"type":"array","items":"# + pointItems + #"},"suggestions":{"type":"array","items":{"type":"string"}},"found":{"type":"boolean"},"citations":{"type":"array","items":"# + crossCitationItems + "}}}"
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
        meetingSystemRules(l) + "\n" + adviceRules(l, from: 7)
    }

    private static func meetingSystemRules(_ l: MeetingLanguage) -> String {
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
        allSystemRules(l) + "\n" + adviceRules(l, from: 8)
    }

    private static func allSystemRules(_ l: MeetingLanguage) -> String {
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

    /// 单场、录音中、问所有会议的规则最后接的三条（R162、design §136.6）：AI 自己的建议放在 suggestions、分清楚决定和暂定、换个角度；
    /// 编号接着原本的最后一条
    static func adviceRules(_ l: MeetingLanguage, from n: Int) -> String {
        l.prompt(zh: """
        \(n). 用户请你出主意（想一句可以说的话、建议怎么做、比较做法）时，你自己的想法放在 suggestions（最多 3 条，每条一两句，可以直接拿来用）。这是唯一可以加上自己想法的地方：answer 和 points 仍然只写会议里的内容，不要把建议写成会议里说过或已经决定的事。其他问题 suggestions 是空的。
        \(n + 1). 说到决定、进度时，分清楚已经决定（或完成）的和还在讨论、暂定的，不要把还没定的写成已经决定。
        \(n + 2). 追问要求换个角度、换个说法时，沿用上一题的格式，提出跟之前的回答不同的内容。
        """, en: """
        \(n). When the user asks for your ideas (something they could say, what to do, a comparison of options), put your own ideas in "suggestions" (at most 3, one or two sentences each, ready to use). This is the only place for your own ideas: "answer" and "points" still contain only what is in the meeting, and never present a suggestion as something said or decided in the meeting. For other questions, "suggestions" is empty.
        \(n + 1). When talking about decisions or progress, keep what has been decided (or done) apart from what is still under discussion or tentative. Never present something undecided as decided.
        \(n + 2). If a follow-up asks for a different angle or different wording, keep the format of the previous answer and give something different from the earlier answers.
        """, ja: """
        \(n). ユーザーがあなたの考えを求めたとき（言えそうな一言、どうすべきかの提案、やり方の比較）は、自分の考えを suggestions に入れる（最大 3 つ、各一、二文、そのまま使える形で）。自分の考えを書けるのはここだけ：answer と points には引き続き会議の内容だけを書き、提案を会議で言われたことや決まったこととして書かない。それ以外の質問では suggestions は空にする。
        \(n + 1). 決定や進捗について答えるときは、決まった（完了した）ことと、まだ議論中・暫定のことを区別し、決まっていないことを決まったこととして書かない。
        \(n + 2). 追加の質問で別の角度や別の言い方を求められたら、前の回答の形式のまま、これまでの回答と違う内容を出す。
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
        liveSystemRules(l) + "\n" + adviceRules(l, from: 8)
    }

    private static func liveSystemRules(_ l: MeetingLanguage) -> String {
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

    /// onPartial：回答边产生边显示（design §136.1），收到到目前为止的 JSON 原文；nil 时照旧一次拿完整的
    @MainActor
    static func generate<T: Decodable>(_ type: T.Type, provider: LLMProvider, model: String,
                                       thinkingEffort: ThinkingEffort = .auto, system: String, prompt: String,
                                       format: LLMClient.OutputFormat, onStart: (Subprocess) -> Void,
                                       onPartial: (@Sendable (String) -> Void)? = nil) async throws -> T {
        let data = if let onPartial {
            try await LLMClient.streamJSON(provider: provider, model: model, thinkingEffort: thinkingEffort, system: system, prompt: prompt, format: format,
                                           onStart: onStart, onPartial: onPartial)
        } else {
            try await LLMClient.generateJSON(provider: provider, model: model, thinkingEffort: thinkingEffort, system: system, prompt: prompt, format: format, onStart: onStart)
        }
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
        result.suggestions = answer.suggestions?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return result
    }

    /// 读到一半的回答（design §136.3）：结论、重点、建议用到目前的字；出处只用结束了的（时间可能只写了一半）；
    /// found 还没出现时当成 true；再过 validate（重点指到还没来的出处时先不列）。什么都还没有时是 nil
    static func partialAnswer(_ json: String, meetingIds: Set<Int64>?, documentCitations: Bool = false) -> Answer? {
        guard let object = PartialJSON.parse(json) as? [String: Any] else { return nil }
        let answer = object["answer"] as? String ?? ""
        let points: [Point] = (object["points"] as? [Any] ?? []).compactMap { item in
            guard let point = item as? [String: Any], let text = point["text"] as? String else { return nil }
            let partial = point[PartialJSON.partialKey] as? Bool == true
            return Point(text: text, sources: partial ? [] : (point["sources"] as? [Any] ?? []).compactMap { $0 as? Int })
        }
        let suggestions = (object["suggestions"] as? [Any] ?? []).compactMap { $0 as? String }
        let citations: [Citation] = (object["citations"] as? [Any] ?? []).compactMap { item in
            guard let c = item as? [String: Any], c[PartialJSON.partialKey] as? Bool != true else { return nil }
            return Citation(meetingId: (c["meetingId"] as? Int).map(Int64.init), time: c["time"] as? String ?? "", quote: c["quote"] as? String ?? "")
        }
        guard !answer.isEmpty || !points.isEmpty || !suggestions.isEmpty else { return nil }
        let found = object["found"] as? Bool ?? true
        return validate(Answer(answer: answer, points: points, suggestions: suggestions, found: found, citations: citations),
                        meetingIds: meetingIds, documentCitations: documentCitations)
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

    /// 追问时带进提示词的上一个回答：结论接重点（「- 」开头），再来 AI 的建议（「建议：」开头，R162.3：换个角度时看得到上一次的建议）
    static func historyText(_ answer: Answer, language l: MeetingLanguage) -> String {
        let label = l.prompt(zh: "建议：", en: "Suggestion: ", ja: "提案：")
        return ([answer.answer] + (answer.points ?? []).map { "- " + $0.text } + (answer.suggestions ?? []).map { label + $0 })
            .joined(separator: "\n")
    }
}
