import Foundation

/// 精简逐字稿（R96、design §70）：请整理工具去掉赘字、重复、说到一半改口的部分，一句一句对回原本的段落。
/// 不改意思、不摘要、不合并或拆开句子；整句都是赘字时给空字符串（画面上不显示那一句）
enum TranscriptCleanup {
    /// 每次送出的句数（同校正，design §17.4）
    static let chunkSize = 120

    /// 只送每一句的文字，不送说话者的名字（GitHub #42）：一句一句去赘字用不到是谁说的，模型看不到名字就不会把名字写回来
    struct Context {
        var language: MeetingLanguage
        var segments: [String]
        /// 这场存的是简体（R71 的「中文的字」选简体）：比较时不分繁简
        var simplified = false
    }

    /// 精简只能删字、补标点：结果里不是从原文来的字最多几个（design §70）。0：一个字都不能加，多一个「不」意思就反了；
    /// 模型顺手改了错字的那一句也照原文（宁可少精简一句，不显示改过意思的句子）
    static let maxAdded = 0

    struct Line: Codable, Hashable {
        /// 句子在整份逐字稿里的位置（从 0 开始）
        var segment: Int
        var text: String
    }

    static let jsonSchema = """
    {"type":"object","additionalProperties":false,"required":["lines"],"properties":{"lines":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["segment","text"],"properties":{"segment":{"type":"integer"},"text":{"type":"string"}}}}}}
    """

    /// 工具说明是给模型看的，不是界面文字
    static let format = LLMClient.OutputFormat(schema: jsonSchema, toolName: "save_clean_transcript",
                                               toolDescription: "Save the cleaned-up transcript lines")

    // MARK: 提示词（中文、英文、日文各一份，design §16.5、§18.4）

    /// 共用别的语言那份的精调语言（粤语）最后接一段逐字稿的说明（同校正，design §41.2）
    static func system(_ language: MeetingLanguage) -> String {
        let text = language.prompt(zh: systemChinese, en: systemEnglish, ja: systemJapanese)
        guard let note = language.profile.transcriptNote?.correction else { return text }
        return text + "\n\n" + note
    }

    private static let systemChinese = """
    你是会议逐字稿的编辑。逐字稿是语音识别自动产生的口语，你的工作是把每一句整理成好读的版本。

    规则：
    1. 去掉赘字和口头禅（嗯、呃、啊、那个、就是、然后、对对对这类没有意思的用法）、重复的字词、说到一半改口的部分（只留改口后的说法）。
    2. 不改意思、不摘要、不补没说的内容、不翻译；专有名词、人名、数字、日期照原文。每一句独立整理，不要把两句合并或把一句拆开。
    3. 可以补上或整理标点，让句子通顺。
    4. segment 填句首的编号；整句都是赘字（例如「嗯。」「对对对。」）时 text 给空字符串。
    5. 只回传有改的句子；不用改的句子不要列。
    """

    private static let systemEnglish = """
    You edit meeting transcripts. The transcript is spoken language produced by speech recognition; make each line easy to read.

    Rules:
    1. Remove filler words and verbal tics (um, uh, like, you know, I mean, so, when they carry no meaning), repeated words, and false starts (keep only what the speaker settled on).
    2. Do not change the meaning, summarize, add anything that wasn't said, or translate; keep names, numbers and dates as they are. Clean each line on its own; do not merge lines or split a line.
    3. You may add or fix punctuation so the line reads well.
    4. Put the number at the start of the line in "segment". If the whole line is filler (for example "Um." or "Yeah, yeah."), set "text" to an empty string.
    5. Return only the lines you changed; leave out lines that need no changes.
    """

    private static let systemJapanese = """
    あなたは会議の文字起こしの編集者です。文字起こしは音声認識で作られた話し言葉です。各行を読みやすく整えてください。

    ルール：
    1. フィラーや口癖（えー、あのー、えっと、まあ、なんか など意味のない使い方）、繰り返し、言い直しの前半（言い直した後だけを残す）を取り除く。
    2. 意味を変えない。要約しない。言っていない内容を足さない。翻訳しない。固有名詞、人名、数字、日付は原文のまま。各行は独立して整え、行をまとめたり分けたりしない。
    3. 読みやすくなるように句読点を補ったり整えたりしてよい。
    4. segment には行頭の番号を入れる。行全体がフィラー（例：「えー。」「はいはい。」）なら text は空文字列にする。
    5. 変更した行だけを返し、変更のない行は含めない。
    """

    static func prompt(_ c: Context, range: Range<Int>) -> String {
        let l = c.language
        var lines = [l.prompt(zh: "逐字稿（每行开头的数字是句子编号，segment 字段填这个数字）：",
                              en: "Transcript (the number at the start of each line is the line number; put it in the \"segment\" field):",
                              ja: "文字起こし（各行の先頭の数字は行番号。segment 欄にこの数字を入れる）：")]  // l10n-skip
        for i in range { lines.append("[\(i)] \(c.segments[i])") }
        return lines.joined(separator: "\n")
    }

    // MARK: 送出与验证

    /// 分段送出，回传「第几句 → 精简后的文字」（只有改过的句子；空字符串是整句都是赘字）；onProgress 回报 0～1
    @MainActor
    static func clean(_ context: Context, provider: LLMProvider, model: String,
                      thinkingEffort: ThinkingEffort = .auto,
                      onStart: (Subprocess) -> Void, onProgress: (Double) -> Void) async throws -> [Int: String] {
        var result: [Int: String] = [:]
        let count = context.segments.count
        var start = 0
        while start < count {
            let range = start..<min(start + chunkSize, count)
            let data = try await LLMClient.generateJSON(provider: provider, model: model, thinkingEffort: thinkingEffort,
                                                        system: system(context.language),
                                                        prompt: prompt(context, range: range), format: format, onStart: onStart)
            struct Output: Decodable { var lines: [Line] }
            let output: Output
            do { output = try JSONDecoder().decode(Output.self, from: data) }
            catch { throw LLMError.badOutput(error.localizedDescription + provider.badOutputHint) }
            for line in validate(output.lines, context: context, range: range) { result[line.segment] = line.text }
            start = range.upperBound
            onProgress(Double(start) / Double(count))
        }
        return result
    }

    /// 丢掉不能用的句子：编号不在这一批、同一句重复（留第一个）、跟原文一样、比原文长太多、加了原文没有的字（模型在补字、改写、翻译，
    /// 那一句照原文）。模型的输出管不住，不合格就不用，不去猜它做了什么再修；只有我们自己放在行首的编号被照抄时先拿掉。
    /// 简体的会议（context.simplified）比较时不分繁简（R71）：存的是简体、提示词是繁体，模型常照繁体写回来，只差字形不算改字
    /// （存的时候照设置转）。繁体的会议照字比：「周」改成「周」也是改字
    static func validate(_ raw: [Line], context: Context, range: Range<Int>) -> [Line] {
        var seen = Set<Int>()
        return raw.compactMap { item in
            guard range.contains(item.segment), seen.insert(item.segment).inserted else { return nil }
            let original = context.segments[item.segment]
            let text = stripEcho(item.text.trimmingCharacters(in: .whitespacesAndNewlines), speaker: nil, original: original)
            let (a, b) = context.simplified ? (ChineseScript.toSimplified(text), ChineseScript.toSimplified(original)) : (text, original)
            guard a != b, text.count <= original.count + max(10, original.count / 5),
                  addedCount(a, original: b) <= maxAdded else { return nil }
            return Line(segment: item.segment, text: text)
        }
    }

    /// 结果里有几个字不是从原文来的：只看字母、数字（标点、空白、符号不算，英文不分大小写），照顺序对（最长共同子序列）。
    /// 去赘字、删掉改口的前半、补标点都是 0；补了原文没有的词、换了说法、翻成别的语言就会有
    static func addedCount(_ cleaned: String, original: String) -> Int {
        let a = letters(cleaned), b = letters(original)
        guard !a.isEmpty, !b.isEmpty else { return a.count }
        var previous = [Int](repeating: 0, count: b.count + 1), current = previous
        for x in a {
            for (j, y) in b.enumerated() { current[j + 1] = x == y ? previous[j] + 1 : max(previous[j + 1], current[j]) }
            swap(&previous, &current)
        }
        return a.count - previous[b.count]
    }

    /// 字母、数字、附加符号的 Unicode 纯量；先做 NFKC（全角半角、组合字符的写法不同不算改字），A～Z 换成小写
    private static func letters(_ text: String) -> [UInt32] {
        text.precomposedStringWithCompatibilityMapping.unicodeScalars.compactMap { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber:
                return (65...90).contains(scalar.value) ? scalar.value + 32 : scalar.value
            default: return nil
            }
        }
    }

    /// 开头的「[数字]」、「说话者＋冒号」拿掉；原文本来就这样开头的不动。冒号全角半角都算，后面的空白一起拿掉。
    /// 两个用途：行首的编号是我们自己加的，模型照抄时拿掉（validate）；5.5.3 以前连说话者的名字一起送，模型有时把名字写回来
    /// （GitHub #42），那时存下来的精简版读出来时拿掉（stripEchoes）
    static func stripEcho(_ text: String, speaker: String?, original: String) -> String {
        let blank: (Character) -> Bool = { $0 == " " || $0 == "\u{3000}" || $0 == "\t" }
        // 开头是「[数字]」的话回传后面的；不是就 nil
        func afterNumber(_ s: Substring) -> Substring? {
            guard s.hasPrefix("["), let close = s.firstIndex(of: "]") else { return nil }
            let digits = s[s.index(after: s.startIndex)..<close]
            guard !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
            return s[s.index(after: close)...].drop(while: blank)
        }
        // 开头是「说话者＋冒号」的话回传后面的
        func afterSpeaker(_ s: Substring) -> Substring? {
            guard let speaker, !speaker.isEmpty, s.hasPrefix(speaker) else { return nil }
            let after = s.dropFirst(speaker.count).drop(while: blank)
            guard let colon = after.first, colon == "：" || colon == ":" else { return nil }  // l10n-skip
            return after.dropFirst().drop(while: blank)
        }
        var rest = Substring(text)
        if let after = afterNumber(rest), afterNumber(Substring(original)) == nil { rest = after }
        if let after = afterSpeaker(rest), afterSpeaker(Substring(original)) == nil { rest = after }
        return String(rest)
    }

    /// 已经存下来的精简版（修正前产生的）读出来时也拿掉照抄的行首。names：说话者编号 → 名字（没取名的用默认的「说话者 N」）；
    /// 旧记录可能包含繁体的默认标签。用户自定义的姓名只尝试原名和简体写法。
    static func stripEchoes(_ lines: [Int64: String], segments: [Segment], names: [Int: String], language: MeetingLanguage) -> [Int64: String] {
        guard !lines.isEmpty else { return lines }
        var result = lines
        // 每个说话者的两种写法只算一次（一场会议只有几个人，段落可能有几千句）
        var spellings: [Int: (String, String)] = [:]
        for segment in segments {
            guard let id = segment.id, let text = lines[id], !text.isEmpty, let idx = segment.speaker else { continue }
            let (name, alternate) = spellings[idx] ?? {
                let name = names[idx] ?? language.defaultSpeaker(idx)
                let alternate = names[idx] == nil && language.profile.transcription.simplified == true
                    ? ChineseScript.toTaiwan(name) : ChineseScript.toSimplified(name)
                let pair = (name, alternate)
                spellings[idx] = pair
                return pair
            }()
            var cleaned = stripEcho(text, speaker: name, original: segment.text)
            if cleaned == text { cleaned = stripEcho(text, speaker: alternate, original: segment.text) }
            if cleaned != text { result[id] = cleaned }
        }
        return result
    }
}
