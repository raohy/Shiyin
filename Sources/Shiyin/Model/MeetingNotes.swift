import Foundation

/// 会议记录 v2（design §8.1）：每一条都带录音时间点（R6.4）。
/// 读取时兼容 v1：字符串数组会转成 `Item(text:, time: "")`。
struct MeetingNotes: Codable, Hashable {
    struct Item: Codable, Hashable {
        var text: String
        var time: String

        init(text: String, time: String = "") {
            self.text = text
            self.time = time
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), let string = try? single.decode(String.self) {
                self.init(text: string)
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(text: try c.decode(String.self, forKey: .text), time: TimeFormat.clean((try? c.decode(String.self, forKey: .time)) ?? ""))
        }
    }

    /// 比对待确认的题目是不是问过了用（design §88）：去掉所有空白
    static func questionKey(_ question: String) -> String {
        question.filter { !$0.isWhitespace }
    }

    /// 依回答修正的结果拿掉修正期间被确认、略过的题目（开始时有、存的时候记录里已经没有）：整份换掉时不然又跑回来
    /// （前一批还在修正时又送出，design §31.2、GitHub #41）
    mutating func dropReviewItems(resolvedBetween start: MeetingNotes, and current: MeetingNotes) {
        let now = Set(current.reviewItems.map { Self.questionKey($0.question) })
        let resolved = Set(start.reviewItems.map { Self.questionKey($0.question) }).subtracting(now)
        guard !resolved.isEmpty else { return }
        reviewItems.removeAll { resolved.contains(Self.questionKey($0.question)) }
    }

    struct Topic: Codable, Hashable {
        var title: String
        var start: String
        var points: [Item]

        init(title: String, start: String, points: [Item]) {
            self.title = title
            self.start = start
            self.points = points
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = (try? c.decode(String.self, forKey: .title)) ?? ""
            start = TimeFormat.clean((try? c.decode(String.self, forKey: .start)) ?? "")
            points = (try? c.decode([Item].self, forKey: .points)) ?? []
        }
    }

    struct ActionItem: Codable, Hashable {
        var owner: String
        var task: String
        var due: String
        var time: String

        init(owner: String, task: String, due: String, time: String = "") {
            self.owner = owner
            self.task = task
            self.due = due
            self.time = time
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            owner = (try? c.decode(String.self, forKey: .owner)) ?? ""
            task = (try? c.decode(String.self, forKey: .task)) ?? ""
            due = (try? c.decode(String.self, forKey: .due)) ?? ""
            time = TimeFormat.clean((try? c.decode(String.self, forKey: .time)) ?? "")
        }
    }

    struct CustomSection: Codable, Hashable {
        var title: String
        var items: [Item]
    }

    /// 每个人的重点（R92、design §66）：name 是逐字稿里的说话者名称
    struct Person: Codable, Hashable {
        var name: String
        var points: [Item]

        init(name: String, points: [Item]) {
            self.name = name
            self.points = points
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decode(String.self, forKey: .name)) ?? ""
            points = (try? c.decode([Item].self, forKey: .points)) ?? []
        }
    }

    struct ReviewItem: Codable, Hashable {
        var time: String
        var question: String
        /// 能用是或否回答（R32、design §27）：画面上给「是」「不是」的按钮
        var yesNo: Bool

        init(time: String, question: String, yesNo: Bool = false) {
            self.time = time
            self.question = question
            self.yesNo = yesNo
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            time = TimeFormat.clean((try? c.decode(String.self, forKey: .time)) ?? "")
            question = (try? c.decode(String.self, forKey: .question)) ?? ""
            yesNo = (try? c.decode(Bool.self, forKey: .yesNo)) ?? false
        }

        private enum CodingKeys: String, CodingKey { case time, question, yesNo }

        /// yesNo 是 false 时不写：以前的会议记录、没有是非题的会议记录存起来跟以前一字不差
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(time, forKey: .time)
            try c.encode(question, forKey: .question)
            if yesNo { try c.encode(true, forKey: .yesNo) }
        }
    }

    var title: String
    var summary: [Item]
    var decisions: [Item]
    var actionItems: [ActionItem]
    var openQuestions: [Item]
    var topics: [Topic]
    var custom: [CustomSection]
    var reviewItems: [ReviewItem]
    var people: [Person]

    init(title: String = "", summary: [Item] = [], decisions: [Item] = [], actionItems: [ActionItem] = [],
         openQuestions: [Item] = [], topics: [Topic] = [], custom: [CustomSection] = [], reviewItems: [ReviewItem] = [],
         people: [Person] = []) {
        self.title = title
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.topics = topics
        self.custom = custom
        self.reviewItems = reviewItems
        self.people = people
    }

    private enum CodingKeys: String, CodingKey { case title, summary, decisions, actionItems, openQuestions, topics, custom, reviewItems, people }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        summary = (try? c.decode([Item].self, forKey: .summary)) ?? []
        decisions = (try? c.decode([Item].self, forKey: .decisions)) ?? []
        actionItems = (try? c.decode([ActionItem].self, forKey: .actionItems)) ?? []
        openQuestions = (try? c.decode([Item].self, forKey: .openQuestions)) ?? []
        custom = (try? c.decode([CustomSection].self, forKey: .custom)) ?? []
        reviewItems = (try? c.decode([ReviewItem].self, forKey: .reviewItems)) ?? []
        topics = (try? c.decode([Topic].self, forKey: .topics)) ?? []
        people = (try? c.decode([Person].self, forKey: .people)) ?? []
    }

    /// people 是空的时不写（design §66）：以前的会议记录、没有这一段的会议记录存起来跟以前一字不差。
    /// 以前定期会议的 followUps（design §73，D177 拿掉）不读不写
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(summary, forKey: .summary)
        try c.encode(decisions, forKey: .decisions)
        try c.encode(actionItems, forKey: .actionItems)
        try c.encode(openQuestions, forKey: .openQuestions)
        try c.encode(topics, forKey: .topics)
        try c.encode(custom, forKey: .custom)
        try c.encode(reviewItems, forKey: .reviewItems)
        if !people.isEmpty { try c.encode(people, forKey: .people) }
    }

    func jsonString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(data: (try? encoder.encode(self)) ?? Data(), encoding: .utf8) ?? "{}"
    }

    var isEmpty: Bool {
        summary.isEmpty && decisions.isEmpty && actionItems.isEmpty && openQuestions.isEmpty && topics.isEmpty && custom.isEmpty && people.isEmpty
    }

    /// 全文取代：对每一个字符串值做区分大小写的单纯取代
    func replacing(_ find: String, with replacement: String) -> MeetingNotes {
        mappingText { $0.replacingOccurrences(of: find, with: replacement) }
    }

    /// 模型生成的中文记录统一成简体，供界面、心智图和导出共用（design §45.3）。
    func outputScript(_ language: MeetingLanguage) -> MeetingNotes {
        guard language.profile.transcription.simplified == true else { return self }
        return mappingText(language.outputScript)
    }

    /// 说话者改名后，会议记录里的旧名字换成新名字（design §21.6）。
    /// 旧名字是「说话者 1」这种默认名称时，后面不能接数字，「说话者 1」不会换到「说话者 10」
    func replacingSpeakerName(_ old: String, with new: String, isDefaultName: Bool) -> MeetingNotes {
        guard isDefaultName else { return replacing(old, with: new) }
        // 同一场旧会议的记录和说话者表可能使用不同的简繁字形。
        let chineseLabel = old.hasPrefix("说话者 ") || old.hasPrefix("說話者 ")  // l10n-skip
        let names = chineseLabel ? [ChineseScript.toSimplified(old), ChineseScript.toTaiwan(old)] : [old]
        let alternatives = names.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: "(?:" + alternatives + ")(?![0-9])") else {
            return replacing(old, with: new)
        }
        let template = NSRegularExpression.escapedTemplate(for: new)
        return mappingText { regex.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: template) }
    }

    /// 每一个文字字段转成简体（design §47.2）
    func simplified() -> MeetingNotes { mappingText(ChineseScript.toSimplified) }

    /// 每一个文字字段都套用 transform（时间点不变）
    private func mappingText(_ r: (String) -> String) -> MeetingNotes {
        func ri(_ i: Item) -> Item { Item(text: r(i.text), time: i.time) }
        return MeetingNotes(
            title: r(title),
            summary: summary.map(ri),
            decisions: decisions.map(ri),
            actionItems: actionItems.map { ActionItem(owner: r($0.owner), task: r($0.task), due: $0.due, time: $0.time) },
            openQuestions: openQuestions.map(ri),
            topics: topics.map { Topic(title: r($0.title), start: $0.start, points: $0.points.map(ri)) },
            custom: custom.map { CustomSection(title: r($0.title), items: $0.items.map(ri)) },
            reviewItems: reviewItems.map { ReviewItem(time: $0.time, question: r($0.question), yesNo: $0.yesNo) },
            people: people.map { Person(name: r($0.name), points: $0.points.map(ri)) })
    }

    /// 给搜索索引用的纯文字
    var plainText: String {
        var lines = [title]
        lines += summary.map(\.text) + decisions.map(\.text) + openQuestions.map(\.text)
        for person in people { lines.append(person.name); lines += person.points.map(\.text) }
        lines += actionItems.map { "\($0.owner) \($0.task) \($0.due)" }
        for topic in topics { lines.append(topic.title); lines += topic.points.map(\.text) }
        for section in custom { lines.append(section.title); lines += section.items.map(\.text) }
        lines += reviewItems.map(\.question)
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // 段落的「拷贝这一段」（R155、GitHub #53）：只有内容、每条一行，不带段落标题和时间点（同在画面上选中那些字）

    static func copyText(_ items: [Item]) -> String { items.map(\.text).joined(separator: "\n") }

    /// 待办：负责人、事项、期限用 tab 分开，贴到试算表是三栏
    static func copyText(_ items: [ActionItem]) -> String {
        items.map { "\($0.owner)\t\($0.task)\t\($0.due)" }.joined(separator: "\n")
    }

    /// 议题：名称一行、下面是它的重点，议题之间空一行
    static func copyText(_ topics: [Topic]) -> String {
        topics.map { ([$0.title] + $0.points.map(\.text)).joined(separator: "\n") }.joined(separator: "\n\n")
    }

    // 给 Claude --json-schema、Codex --output-schema、OpenAI strict json_schema、Anthropic tool input_schema。
    // 不用 $ref／$defs：不是每个服务都支持，条目的定义直接展开
    static let jsonSchema: String = {
        let items = #"{"type":"array","items":{"type":"object","additionalProperties":false,"required":["text","time"],"properties":{"text":{"type":"string"},"time":{"type":"string"}}}}"#
        return #"{"type":"object","additionalProperties":false,"required":["title","summary","people","decisions","actionItems","openQuestions","topics","custom","reviewItems"],"properties":{"title":{"type":"string"},"summary":"# + items
            + #","people":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["name","points"],"properties":{"name":{"type":"string"},"points":"# + items + #"}}}"#
            + #","decisions":"# + items
            + #","actionItems":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["owner","task","due","time"],"properties":{"owner":{"type":"string"},"task":{"type":"string"},"due":{"type":"string"},"time":{"type":"string"}}}}"#
            + #","openQuestions":"# + items
            + #","topics":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["title","start","points"],"properties":{"title":{"type":"string"},"start":{"type":"string"},"points":"# + items + #"}}}"#
            + #","custom":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["title","items"],"properties":{"title":{"type":"string"},"items":"# + items + #"}}}"#
            + #","reviewItems":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["time","question","yesNo"],"properties":{"time":{"type":"string"},"question":{"type":"string"},"yesNo":{"type":"boolean"}}}}}}"#
    }()
}

extension MeetingNotes {
    /// 一条记录的文字（待办是事项）；位置不在了是 nil（R100、design §74）
    func text(at ref: NoteItemRef) -> String? {
        switch ref {
        case .summary(let i): return summary.indices.contains(i) ? summary[i].text : nil
        case .decisions(let i): return decisions.indices.contains(i) ? decisions[i].text : nil
        case .actionItems(let i): return actionItems.indices.contains(i) ? actionItems[i].task : nil
        case .openQuestions(let i): return openQuestions.indices.contains(i) ? openQuestions[i].text : nil
        case .topicPoint(let t, let p): return topics.indices.contains(t) && topics[t].points.indices.contains(p) ? topics[t].points[p].text : nil
        case .custom(let c, let i): return custom.indices.contains(c) && custom[c].items.indices.contains(i) ? custom[c].items[i].text : nil
        case .person(let p, let i): return people.indices.contains(p) && people[p].points.indices.contains(i) ? people[p].points[i].text : nil
        }
    }

    /// 改一条记录的文字（时间点不变）
    mutating func setText(_ text: String, at ref: NoteItemRef) {
        guard self.text(at: ref) != nil else { return }
        switch ref {
        case .summary(let i): summary[i].text = text
        case .decisions(let i): decisions[i].text = text
        case .actionItems(let i): actionItems[i].task = text
        case .openQuestions(let i): openQuestions[i].text = text
        case .topicPoint(let t, let p): topics[t].points[p].text = text
        case .custom(let c, let i): custom[c].items[i].text = text
        case .person(let p, let i): people[p].points[i].text = text
        }
    }

    /// 删掉一条记录
    mutating func remove(at ref: NoteItemRef) {
        guard text(at: ref) != nil else { return }
        switch ref {
        case .summary(let i): summary.remove(at: i)
        case .decisions(let i): decisions.remove(at: i)
        case .actionItems(let i): actionItems.remove(at: i)
        case .openQuestions(let i): openQuestions.remove(at: i)
        case .topicPoint(let t, let p): topics[t].points.remove(at: p)
        case .custom(let c, let i): custom[c].items.remove(at: i)
        case .person(let p, let i): people[p].points.remove(at: i)
        }
    }
}

/// 一条记录的位置（design §31.1）：待确认的题目对应到哪一条
enum NoteItemRef: Hashable {
    case summary(Int), decisions(Int), actionItems(Int), openQuestions(Int)
    /// 第几个议题的第几个要点
    case topicPoint(Int, Int)
    /// 第几个自订段落的第几条
    case custom(Int, Int)
    /// 每个人的重点：第几个人的第几条（design §66）
    case person(Int, Int)

    /// 标准答案用的名称和排序（design-windows §4：Windows 的 ReviewLinks 跟这里比对）
    var sectionName: String {
        switch self {
        case .summary: return "summary"
        case .decisions: return "decisions"
        case .actionItems: return "actionItems"
        case .openQuestions: return "openQuestions"
        case .topicPoint: return "topicPoint"
        case .custom: return "custom"
        case .person: return "person"
        }
    }

    /// 播放器记住「正在播放哪一条」用的字符串（design §101.2）
    var anchor: String {
        switch self {
        case .summary(let i), .decisions(let i), .actionItems(let i), .openQuestions(let i): return "\(sectionName):\(i)"
        case .topicPoint(let a, let i), .custom(let a, let i), .person(let a, let i): return "\(sectionName):\(a):\(i)"
        }
    }

    var sortKey: (Int, Int, Int) {
        switch self {
        case .summary(let i): return (0, i, 0)
        case .decisions(let i): return (1, i, 0)
        case .actionItems(let i): return (2, i, 0)
        case .openQuestions(let i): return (3, i, 0)
        case .topicPoint(let t, let i): return (4, t, i)
        case .custom(let c, let i): return (5, c, i)
        case .person(let p, let i): return (6, p, i)
        }
    }
}

extension MeetingNotes {
    /// 待确认的题目对应到记录的条目（R41.1，design §31.1）：题目和条目的时间点同一秒的全标；
    /// 没有同一秒的，标时间最接近、差距 10 秒以内的一条。对不到的题目不在结果里（只在待确认标签页）。
    /// 议题的标题不算条目，只有要点算。加载会议时算一次（`MeetingDetail.reviewLinks`）
    func reviewLinks() -> [NoteItemRef: [Int]] {
        var entries: [(ref: NoteItemRef, seconds: Double)] = []
        func add(_ items: [Item], _ make: (Int) -> NoteItemRef) {
            for (i, item) in items.enumerated() {
                if let seconds = TimeFormat.seconds(item.time) { entries.append((make(i), seconds)) }
            }
        }
        add(summary) { .summary($0) }
        add(decisions) { .decisions($0) }
        for (i, item) in actionItems.enumerated() {
            if let seconds = TimeFormat.seconds(item.time) { entries.append((.actionItems(i), seconds)) }
        }
        add(openQuestions) { .openQuestions($0) }
        for (t, topic) in topics.enumerated() { add(topic.points) { .topicPoint(t, $0) } }
        for (c, section) in custom.enumerated() { add(section.items) { .custom(c, $0) } }
        for (p, person) in people.enumerated() { add(person.points) { .person(p, $0) } }

        var links: [NoteItemRef: [Int]] = [:]
        for (index, item) in reviewItems.enumerated() {
            guard let seconds = TimeFormat.seconds(item.time) else { continue }
            let exact = entries.filter { $0.seconds == seconds }
            if !exact.isEmpty {
                for entry in exact { links[entry.ref, default: []].append(index) }
            } else if let nearest = entries.min(by: { abs($0.seconds - seconds) < abs($1.seconds - seconds) }),
                      abs(nearest.seconds - seconds) <= 10 {
                links[nearest.ref, default: []].append(index)
            }
        }
        return links
    }
}

/// 时间点格式：mm:ss，超过一小时用 h:mm:ss（与逐字稿一致）
enum TimeFormat {
    /// 外面来的时间（导入的字幕档、别人给的封包、服务器、模型）先限在 0～10 亿秒，不是有限的数字当 0：
    /// Int() 遇到 inf、NaN、超过范围的值会当掉，存进数据库后每次打开、导出都当
    static func sane(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(0, seconds), 1e9) : 0
    }

    static func string(_ seconds: Double) -> String {
        // 一般的值结果不变
        let s = Int(sane(seconds))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 模型偶尔会照抄逐字稿的写法，把时间写成「[03:15]」：去掉前后的括号和空白
    static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "[]()（）【】").union(.whitespacesAndNewlines))  // l10n-skip
    }

    static func seconds(_ text: String) -> Double? {
        // 「03:15–05:20」这种范围取开头；全角冒号也接受
        let first = clean(text).replacingOccurrences(of: "：", with: ":")  // l10n-skip
            .split(whereSeparator: { "–—-~〜～ ".contains($0) }).first.map(String.init) ?? ""  // l10n-skip
        let parts = first.split(separator: ":").map { Int($0) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return Double(parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 })
    }

    /// 会议长度的口语说法，例如「9 分钟」「1 小时 5 分钟」；界面用界面语言，导出用会议语言
    /// language 是 nil 时用界面语言（画面上），简体界面转成简体（design §48.2）；导出给会议语言
    static func duration(_ seconds: Int?, language: MeetingLanguage? = nil) -> String {
        guard let seconds else { return "" }
        let l = language ?? .interface
        let minutes = max(1, Int((Double(seconds) / 60).rounded()))
        let h = minutes / 60, m = minutes % 60
        let text: String
        if minutes >= 60 {
            text = m == 0 ? l.format(zh: "%lld 小时", en: "%lld hr", ja: "%lld 時間", h)
            : l.format(zh: "%lld 小时 %lld 分钟", en: "%lld hr %lld min", ja: "%lld 時間 %lld 分", h, m)
        } else {
            text = l.format(zh: "%lld 分钟", en: "%lld min", ja: "%lld 分", minutes)
        }
        return language == nil && MeetingLanguage.simplifiedInterface ? ChineseScript.toSimplifiedUI(text) : text
    }

    /// srt 用 00:01:02,345；vtt 用 00:01:02.345
    static func subtitle(_ seconds: Double, separator: String) -> String {
        let ms = Int((sane(seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms % 3_600_000 / 60_000, ms % 60_000 / 1000, separator, ms % 1000)
    }
}

enum DateText {
    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func string(_ date: Date) -> String { formatter.string(from: date) }
    static func date(_ text: String) -> Date? { formatter.date(from: text) }

    /// 星期几：中文「星期四」、英文「Thursday」
    static func weekday(_ text: String, language: MeetingLanguage = .interface) -> String {
        guard let date = date(text) else { return "" }
        return date.formatted(Date.FormatStyle(locale: language.locale).weekday(.wide))
    }
}
