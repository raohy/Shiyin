import Foundation
import ImageIO

/// 送给整理工具的一张会议中的画面（design §83.5）：时间、识别出的文字、图档（送图片本身时用）
struct ScreenText: Equatable {
    var at: Double
    var text: String
    var file: URL?

    init(at: Double, text: String, file: URL? = nil) {
        self.at = at
        self.text = text
        self.file = file
    }

    init(_ document: MeetingDocument) {
        self.init(at: document.at ?? 0, text: document.screenText, file: document.fileURL)
    }
}

/// 送给整理工具的一张图片：前面那一句说明（「[12:34] 的画面」）和 JPEG
struct LLMImage: Equatable, Sendable {
    var label: String
    var jpeg: Data
}

/// 会议中的画面（design §83.5、R109.6、R109.7、D188）：提示词里的区块、整理和提问多的规则、要送的图片
enum ScreenPrompt {
    /// 每张、全部最多几个字（跟参考文件的 40,000 分开算）
    static let perScreen = 1_500
    static let limit = 20_000
    /// 一次最多送几张图片、长边缩到多少（每张大约 1,600 token）
    static let maxImages = 20
    static let imagePixels = 1568

    // MARK: 提示词里的区块（放在重点标记之后、参考文件之前）

    static func block(_ screens: [ScreenText], language: MeetingLanguage) -> String {
        var lines = [language.prompt(zh: "会议中的画面（[时间] 是加入画面时的录音时间）：",
                                   en: "Screens shown during the meeting ([time] is the recording time when the screen was added):",
                                   ja: "会議中の画面（[時刻] は画面を追加したときの録音時刻）：")]  // l10n-skip
        var used = 0
        for screen in screens {
            lines.append("[\(TimeFormat.string(screen.at))]")
            let text = screen.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                lines.append(language.prompt(zh: "（没有识别出文字）", en: "(no text recognized)", ja: "（文字は認識されませんでした）"))  // l10n-skip
                continue
            }
            let budget = min(perScreen, limit - used)
            if budget <= 0 {
                lines.append(language.prompt(zh: "（文字太长，没有放进来）", en: "(text too long; not included)", ja: "（文字が長すぎるため省略）"))  // l10n-skip
                continue
            }
            let cut = String(text.prefix(budget))
            used += cut.count
            lines.append(cut.count < text.count ? cut + "…" : cut)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: 规则（有画面时才接在原本的规则后面；编号接着前面最后一条）

    static func notesRules(_ language: MeetingLanguage, start n: Int) -> String {
        language.prompt(zh: """
        \(n). 「会议中的画面」是会议当时屏幕上的内容（分享的演示文稿、表格、照片），[时间] 是那时候的录音时间；有附上图片时，图片前面的「[12:34] 的画面」说明是哪一张。用它看懂当时在讨论什么，补上正确的数字、名称、专有名词。
        \(n + 1). 记录以会议中实际讨论的内容为准。画面上有、但会议没有讨论的，不要写进记录；会议中的说法跟画面不一致时，照会议中的说法写，并列进 reviewItems 请用户确认。
        \(n + 2). 记录用到画面上的信息时，在该条的句尾注明「（12:34 的画面）」；time 仍填逐字稿里讨论到它的时间点。
        """, en: """
        \(n). "Screens shown during the meeting" are what was on screen at the time (shared slides, tables, photos); [time] is the recording time then. When images are attached, the text "Screen at [12:34]" before each image tells which one it is. Use them to understand what was being discussed and to get numbers, names and terms right.
        \(n + 1). The notes follow what was actually discussed in the meeting. Do not include content that is only on a screen and was not discussed; if what was said differs from a screen, write what was said and add it to reviewItems for the user to confirm.
        \(n + 2). When an item uses information from a screen, add "(screen at 12:34)" at the end of that item; time is still when it was discussed in the transcript.
        """, ja: """
        \(n). 「会議中の画面」は会議中に画面に映っていた内容（共有されたスライド、表、写真）で、[時刻] はそのときの録音時刻である。画像が添付されている場合、画像の前の「[12:34] の画面」がどの画面かを示す。議論の内容を理解し、数字・名前・専門用語を正しく書くために使う。
        \(n + 1). 議事録は会議で実際に議論された内容を基準とする。画面にあっても会議で議論されなかった内容は書かない。会議での発言と画面の内容が食い違う場合は、発言どおりに書き、reviewItems に入れてユーザーに確認してもらう。
        \(n + 2). 画面の情報を使った項目には、文末に「（12:34 の画面）」と書く。time は引き続き文字起こしで議論された時刻を入れる。
        """)
    }

    /// 对一场会议提问：接在最后一条后面
    static func askRule(_ language: MeetingLanguage, number n: Int) -> String {
        language.prompt(zh: """
        \(n). 「会议中的画面」是会议当时屏幕上的内容（[时间] 是录音时间），也可以用来回答；用到时写出时间，例如「12:34 的画面」，citations 的 time 填那个时间。
        """, en: """
        \(n). "Screens shown during the meeting" are what was on screen at the time ([time] is the recording time) and can also be used to answer; when you use one, mention its time, for example "the screen at 12:34", and use that time in the citation.
        """, ja: """
        \(n). 「会議中の画面」は会議中に画面に映っていた内容（[時刻] は録音時刻）で、回答に使ってもよい。使う場合は「12:34 の画面」のように時刻を書き、citations の time にその時刻を入れる。
        """)
    }

    /// 规则的编号接着前面最后一条（「12. …」这种行开头的最大数字 + 1）
    static func nextRuleNumber(after text: String) -> Int {
        var last = 0
        for line in text.split(separator: "\n") {
            let digits = line.drop { $0 == " " }.prefix { $0.isNumber }
            if let n = Int(digits), line.drop(while: { $0 == " " }).dropFirst(digits.count).first == "." { last = max(last, n) }
        }
        return last + 1
    }

    // MARK: 图片（D188）

    static func imageLabel(_ at: Double, language: MeetingLanguage) -> String {
        let time = TimeFormat.string(at)
        return language.prompt(zh: "[\(time)] 的画面", en: "Screen at [\(time)]", ja: "[\(time)] の画面")  // l10n-skip
    }

    /// 最多 maxImages 张：超过时照时间平均挑（第一张、最后一张一定在）
    static func pick(_ screens: [ScreenText]) -> [ScreenText] {
        guard screens.count > maxImages else { return screens }
        let n = screens.count
        return (0..<maxImages).map { screens[Int((Double($0) * Double(n - 1) / Double(maxImages - 1)).rounded())] }
    }

    /// 读图档、缩到 imagePixels、JPEG 0.8；读不到的略过（文字照样送）
    static func images(_ screens: [ScreenText], language: MeetingLanguage) -> [LLMImage] {
        pick(screens).compactMap { screen in
            guard let file = screen.file, let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: imagePixels]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let jpeg = ScreenImages.jpeg(image, maxPixels: imagePixels, quality: 0.8) else { return nil }
            return LLMImage(label: imageLabel(screen.at, language: language), jpeg: jpeg)
        }
    }
}

extension LLMError {
    /// 模型不能看图时 API、CLI 回的错误（design §83.5）：只看「失败」「格式不对」这两种，消息提到 image、vision、图片
    var rejectsImages: Bool {
        let message: String
        switch self {
        case .failed(let text, _), .badOutput(let text): message = text.lowercased()
        default: return false
        }
        return ["image", "vision", "multimodal", "图片", "圖片"].contains { message.contains($0) }  // l10n-skip
    }
}
