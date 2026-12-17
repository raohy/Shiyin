import Foundation
import os
import GRDB

/// 资料表对应（design §3）。字段名称在数据库是 snake_case。
protocol SnakeCaseRecord: Codable, FetchableRecord, MutablePersistableRecord {}

extension SnakeCaseRecord {
    static var databaseColumnDecodingStrategy: DatabaseColumnDecodingStrategy { .convertFromSnakeCase }
    static var databaseColumnEncodingStrategy: DatabaseColumnEncodingStrategy { .convertToSnakeCase }
}

enum Clock {
    /// 格式同 ISO8601DateFormatter 的默认（2026-11-17T01:02:03Z）。不要每次新建 ISO8601DateFormatter：
    /// 资料表的默认值（createdAt = Clock.now()）读每一笔都会跑一次，长会议的校正建议光建格式器就要 0.1 秒（2026-11-17 量到）
    static func now() -> String { Date().ISO8601Format() }
}

struct Meeting: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "meetings"
    var id: Int64?
    var title: String = ""
    var titleLocked: Bool = false
    var meetingDate: String
    var participants: String = ""
    var sourceFilename: String
    var audioFile: String = ""
    var durationSeconds: Int?
    var notes: String?
    var notesBy: String?
    /// 目前的会议记录是用哪个模板整理的（migration v17、design §89）：整理、草稿时记下，旧的记录是 nil
    var notesTemplate: String?
    var createdAt: String = Clock.now()
    var updatedAt: String = Clock.now()
    // v2（design §4）
    var templateId: String = "general"
    var userNotes: String = ""
    var source: String = "import"        // recording / import / package / transcript / url
    /// 从网址导入的来源网址（R156.8、design §131.6）；其他来源是空的
    var sourceUrl: String = ""
    var channels: String = "mic"         // mic / system / both
    var deletedAt: String?
    // v18（design §92、R118）：在哪个文件夹，nil 是不在文件夹；名字问 AppModel.folderName
    var folderId: Int64?
    // v3（design §16.3）
    var language: String = "zh"
    // v7（design §21.1）：1 是用实时逐字稿整理的草稿，2 是用户改过的草稿；转录引擎（breeze / japanese / system）
    var notesDraft: Int = 0
    var transcribedWith: String = ""
    // v8（design §23.2）：说话者识别至少分出几个人，nil 是自动判断
    var minSpeakers: Int?
    // v9（design §24.1）：说话者识别的自我检查分数（越大越可能把不同的人并在一起），nil 是没算过；用户按了「不用了」
    var speakerCheck: Double?
    var speakerHintDismissed: Bool = false
    // v12（design §72）：文件夹已经决定了（自动放过、自己移过、建议按了不用）。定期会议的 series_id 字段留着不用（D177）
    var folderDecided: Bool = false
    // v21（design §99.3）：导入的分享是谁分享的（显示用）、哪一个分享（再导入时找之前那份）；不是分享来的是 nil
    var sharedFrom: String?
    var sharedId: String?

    var meetingLanguage: MeetingLanguage { MeetingLanguage(rawValue: language) ?? .zh }

    /// 说话者识别的自我检查觉得可能把不同的人并在一起（design §24.5）
    var mayHaveMergedSpeakers: Bool { (speakerCheck ?? 0) >= Diarizer.Quality.hintThreshold }

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return (sourceFilename as NSString).deletingPathExtension
    }

    /// 解开的会议记录。同一场、同一份 JSON 只解一次（`NotesCache`）：清单每次重读都要每一场的待确认题数，
    /// 几百场各解一次要几十毫秒，而且都在主线程（design §118.1）
    var decodedNotes: MeetingNotes? {
        guard let notes else { return nil }
        return NotesCache.decode(notes, meetingId: id)
    }

    var audioURL: URL { Paths.audioDir.appendingPathComponent(audioFile) }
    var hasAudio: Bool { !audioFile.isEmpty && FileManager.default.fileExists(atPath: audioURL.path) }

    var participantList: [String] {
        participants.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" })  // l10n-skip
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// 「编辑会议信息」的与会者预先填的（GitHub #50）：原本填的，加上会议页上方看得到名字的说话者（默认的「说话者 N」不算），
    /// 大小写不分去掉重复。没有要加的就照原本的字符串（分隔符号不变）
    func participantsWithSpeakers(_ speakers: [String], separator: String) -> String {
        var list = participantList
        for name in speakers where !AppDatabase.isDefaultSpeakerName(name)
            && !list.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            list.append(name)
        }
        return list.count == participantList.count ? participants : list.joined(separator: separator)
    }
}

extension Meeting {
    /// 手写的读取（同 Segment）：GRDB 用 Codable 逐笔解码时每一笔都要把 30 个字段名称从 snake_case 转一次、重建对照，
    /// 会议清单每次重读都读全部的会议，2,000 场时光解码就要 130 毫秒（2026-12-15 量到，design §21.12）。
    /// 加字段时这里也要加；MeetingRowDecodingTests 检查测试资料的每个字段都不是默认值，再存进去读出来比对（漏了会失败）。
    /// 用会丢错误的 `decode(forColumn:)`：缺字段、类型转不过去时跟原本的 Codable 一样丢错误，不是让整个 app 当掉
    init(row: Row) throws {
        id = try row.decode(forColumn: "id")
        title = try row.decode(forColumn: "title")
        titleLocked = try row.decode(forColumn: "title_locked")
        meetingDate = try row.decode(forColumn: "meeting_date")
        participants = try row.decode(forColumn: "participants")
        sourceFilename = try row.decode(forColumn: "source_filename")
        audioFile = try row.decode(forColumn: "audio_file")
        durationSeconds = try row.decode(forColumn: "duration_seconds")
        notes = try row.decode(forColumn: "notes")
        notesBy = try row.decode(forColumn: "notes_by")
        notesTemplate = try row.decode(forColumn: "notes_template")
        createdAt = try row.decode(forColumn: "created_at")
        updatedAt = try row.decode(forColumn: "updated_at")
        templateId = try row.decode(forColumn: "template_id")
        userNotes = try row.decode(forColumn: "user_notes")
        source = try row.decode(forColumn: "source")
        sourceUrl = try row.decode(forColumn: "source_url")
        channels = try row.decode(forColumn: "channels")
        deletedAt = try row.decode(forColumn: "deleted_at")
        folderId = try row.decode(forColumn: "folder_id")
        language = try row.decode(forColumn: "language")
        notesDraft = try row.decode(forColumn: "notes_draft")
        transcribedWith = try row.decode(forColumn: "transcribed_with")
        minSpeakers = try row.decode(forColumn: "min_speakers")
        speakerCheck = try row.decode(forColumn: "speaker_check")
        speakerHintDismissed = try row.decode(forColumn: "speaker_hint_dismissed")
        folderDecided = try row.decode(forColumn: "folder_decided")
        sharedFrom = try row.decode(forColumn: "shared_from")
        sharedId = try row.decode(forColumn: "shared_id")
    }
}

struct Segment: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "segments"
    var id: Int64?
    var meetingId: Int64
    var seq: Int
    var start: Double
    var end: Double
    var text: String
    var lowConfidence: Bool
    var speaker: Int?
    var kind: String = "final"           // live（实时快稿）/ reviewed（音频复核稿）/ final
    var channel: Int? = nil              // 分声道转录时：0 麦克风、1 电脑声音（design §17.3）
    var speakerManual: Bool = false      // v9：用户改过这句的说话者（design §24.2）

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension Segment {
    /// 手写的读取：GRDB 用 Codable 逐笔解码时每一笔都要重建字段对照，2,000 段以上的会议光读逐字稿就要上百毫秒（design §21.12）
    init(row: Row) throws {
        id = row["id"]
        meetingId = row["meeting_id"]
        seq = row["seq"]
        start = row["start"]
        end = row["end"]
        text = row["text"]
        lowConfidence = row["low_confidence"]
        speaker = row["speaker"]
        kind = row["kind"]
        channel = row["channel"]
        speakerManual = row["speaker_manual"]
    }
}

/// 说话者名字（R5.2），没改过名字时显示「说话者 n」
struct SpeakerName: SnakeCaseRecord, Hashable {
    static let databaseTableName = "speakers"
    var meetingId: Int64
    var idx: Int
    var name: String
    // v7（design §21.1）
    var nameSource: String = "default"     // default / manual / voiceprint / suggestion
    var personId: Int64?
    var embedding: Data?                   // 声纹，Float32×256
    var speechSeconds: Double = 0
    var audioSource: String = "mix"        // mic / system / mix
    var suggestedName: String?
    var suggestionReason: String?
    var suggestionTime: String?
    // v23（design §104.1）：false 是用户说不要用这场这位说话者的声音认人（R130.2）
    var learnVoice: Bool = true
}

extension SpeakerName {
    /// v23 以前存的编辑快照（EditSnapshot，§81.3）没有 learnVoice：没有这个键当成 true，旧的快照照样还原得了（design §104.1）。
    /// 其他字段照自动产生的规则（写在 extension 里，逐栏的初始化照旧能用）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meetingId = try c.decode(Int64.self, forKey: .meetingId)
        idx = try c.decode(Int.self, forKey: .idx)
        name = try c.decode(String.self, forKey: .name)
        nameSource = try c.decode(String.self, forKey: .nameSource)
        personId = try c.decodeIfPresent(Int64.self, forKey: .personId)
        embedding = try c.decodeIfPresent(Data.self, forKey: .embedding)
        speechSeconds = try c.decode(Double.self, forKey: .speechSeconds)
        audioSource = try c.decode(String.self, forKey: .audioSource)
        suggestedName = try c.decodeIfPresent(String.self, forKey: .suggestedName)
        suggestionReason = try c.decodeIfPresent(String.self, forKey: .suggestionReason)
        suggestionTime = try c.decodeIfPresent(String.self, forKey: .suggestionTime)
        learnVoice = try c.decodeIfPresent(Bool.self, forKey: .learnVoice) ?? true
    }
}

/// 录音中按 ⌘B 标的重点（R2.4）
struct Bookmark: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "bookmarks"
    var id: Int64?
    var meetingId: Int64
    var time: Double
    var label: String = ""

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }

    /// 逐字稿的一句标成重点时的名称（R8.5）：前后空白去掉，超过 30 个字取前 30 个加「…」（同 Windows 的 Bookmark.SentenceLabel）
    nonisolated static func sentenceLabel(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 30 ? String(trimmed.prefix(30)) + "…" : trimmed
    }
}

/// 逐字稿校正建议（design §17.4、R14.4）：pending 待确认、accepted 已接受（段落文字已改）、rejected 已拒绝
struct Correction: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "corrections"
    var id: Int64?
    var meetingId: Int64
    var segmentId: Int64
    var original: String
    var suggestion: String
    var reason: String
    var status: String = "pending"
    var createdAt: String = Clock.now()

    var suggestionValue: CorrectionSuggestion {
        CorrectionSuggestion(segment: 0, original: original, suggestion: suggestion, reason: reason)
    }

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

/// 词汇表建议（design §17.5）：用户确认才加进词汇表
struct GlossarySuggestion: Hashable, Identifiable {
    enum Source { case participant, speaker, correction, title }
    var term: String
    var source: Source
    var id: String { term.lowercased() }

    var sourceLabel: String {
        switch source {
        case .participant: String(localized: "参加者")
        case .speaker: String(localized: "说话者名字")
        case .correction: String(localized: "校正过的字")
        case .title: String(localized: "会议标题")
        }
    }
}

/// 会议记录模板（R6.2、design §8.2）
struct TemplateRecord: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "templates"
    var id: String
    var name: String
    var builtin: Bool
    var definition: String
    var updatedAt: String = Clock.now()
}

/// 版本记录的一版（R115、design §89）：versionId 是 nil 的是目前的记录；origin、time 是这一版怎么来的、什么时候（最旧的一版不知道）
struct NotesHistoryEntry: Equatable {
    var versionId: Int64?
    var notes: MeetingNotes
    var templateId: String?
    var origin: String?
    var time: String?
    var isCurrent: Bool { versionId == nil }
}

struct NotesVersion: SnakeCaseRecord, Identifiable {
    static let databaseTableName = "notes_versions"
    var id: Int64?
    var meetingId: Int64
    var notes: String
    /// 换掉这一版的那次存档是什么（刷新、校稿、手动编辑…）
    var reason: String
    var createdAt: String = Clock.now()
    /// 这一版是用哪个模板整理的（migration v17、design §89）；不知道是 nil
    var templateId: String?

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

enum JobKind: String, Codable, CaseIterable {
    case transcribe, summarize, revise, compress
    case correct   // 逐字稿校正（design §17.4）
    case nameSpeakers   // 猜说话者（design §21.5）
    case rediarize   // 只重新识别说话者（design §23）
    case clean   // 精简逐字稿（design §70）
    case download   // 从网址导入：下载视频、音档的声音（design §131.5）

    /// 转录线、整理线、辅助线（design §21.2）：校正、猜说话者在辅助线，跟整理同时跑
    var lane: JobLane {
        switch self {
        case .transcribe, .compress, .rediarize: return .transcribe
        case .summarize, .revise: return .llm
        case .correct, .nameSpeakers, .clean: return .assist
        case .download: return .download
        }
    }

    /// 要用整理工具的工作（design §34）
    var usesSummarizer: Bool { self == .summarize || self == .revise || self == .correct || self == .nameSpeakers || self == .clean }

    /// 背景的辅助工作：不发通知、不改会议的状态
    var isAuxiliary: Bool { self == .compress || self == .correct || self == .nameSpeakers || self == .rediarize || self == .clean }
}

/// download：从网址导入的下载（design §131.5），不排在转录后面、也不挡转录
enum JobLane: String, CaseIterable { case transcribe, llm, assist, download }

enum JobStatus: String, Codable {
    case queued, running, done, failed, cancelled
}

struct Job: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "jobs"
    var id: Int64?
    var meetingId: Int64
    var kind: JobKind
    var status: JobStatus = .queued
    var payload: String?
    var error: String?
    var createdAt: String = Clock.now()
    var startedAt: String?
    var finishedAt: String?
    /// 执行时拾音意外结束的次数（design §20.5）
    var crashes = 0
    /// 失败的种类（Error.logSummary，design §21.9）
    var errorKind: String?
    /// 排队的顺序（migration v19、design §96.1）：大的先拿，一样的照 id；平常是 0
    var priority = 0

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

/// 文件夹（migration v18、design §92、R118）：其他地方都记 id，名字只用来显示
struct Folder: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "folders"
    var id: Int64?
    var name: String
    var createdAt: String = Clock.now()
    /// 云端记录的文件夹 id（design §117.2）；共用文件夹的 id 也是它（design §126）
    var cloudId: String? = nil
    /// 共用文件夹（migration v28、design §126.2）：0 一般、1 我建立的、2 我加入的
    var shared: Int = 0
    /// 同事放的场数（显示用，GET shared 的 meetings.others）
    var sharedOthers: Int = 0
    /// 上层（migration v29、design §128）：nil 是第一层
    var parentId: Int64? = nil

    /// 我加入的共用文件夹（不进自己的文件夹清单、不能改名）
    var isJoined: Bool { shared == 2 }

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

struct GlossaryTerm: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "glossary"
    var id: Int64?
    var term: String
    var createdAt: String = Clock.now()

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

/// 词汇表的群组（design §100.1、R126）：像标签，一个词可以在好几组
struct GlossaryGroup: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "glossary_groups"
    var id: Int64?
    var name: String
    var createdAt: String = Clock.now()

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

/// 会议的参考文件的种类（design §39.2）：PDF、幻灯片有页码
enum DocumentKind: String, Codable, CaseIterable {
    case pdf, docx, pptx, text, image

    var isPaged: Bool { self == .pdf || self == .pptx }
}

/// 会议的参考文档（design §39.1、R61）：源文件在 documents/<file>，读出来的文字每页一项
struct MeetingDocument: SnakeCaseRecord, Identifiable, Hashable {
    static let databaseTableName = "documents"
    var id: Int64?
    var meetingId: Int64
    var name: String
    var file: String = ""
    var kind: String
    var pages: String                    // JSON 字符串数组
    var ocr: Bool = false
    var createdAt: String = Clock.now()
    /// 会议中的画面（design §83.1、R109）：录音时间（秒）；nil 是一般的参考文件
    var at: Double?

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }

    var isScreen: Bool { at != nil }
    static let screenFileName = "screen.jpg"
    /// 画面识别出的文字（没有字是空字符串）
    var screenText: String { pageTexts.joined(separator: "\n") }
    var documentKind: DocumentKind { DocumentKind(rawValue: kind) ?? .text }
    var pageTexts: [String] { (try? JSONDecoder().decode([String].self, from: Data(pages.utf8))) ?? [] }
    var fileURL: URL { Paths.documentsDir.appendingPathComponent(file) }

    /// 页的文字存成 JSON（同会议记录的写法，Windows 用 SwiftJson 写出一样的字符串）
    static func encodePages(_ pages: [String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(data: (try? encoder.encode(pages)) ?? Data(), encoding: .utf8) ?? "[]"
    }
}

/// 会议记录 JSON 解开后的结果，每场会议留最近的一份（design §118.1）。JSON 一个字都没变才用留着的
enum NotesCache {
    private struct Entry {
        var json: String
        var notes: MeetingNotes?
    }

    private static let entries = OSAllocatedUnfairLock<[Int64: Entry]>(initialState: [:])
    /// 留几场：超过就整个清掉重来（用得到的马上又会放回来）
    private static let limit = 3000

    static func decode(_ json: String, meetingId: Int64?) -> MeetingNotes? {
        if let meetingId, let cached = entries.withLock({ $0[meetingId] }), cached.json == json { return cached.notes }
        let notes = json.data(using: .utf8).flatMap { try? JSONDecoder().decode(MeetingNotes.self, from: $0) }
        if let meetingId {
            entries.withLock {
                if $0.count >= limit { $0.removeAll() }
                $0[meetingId] = Entry(json: json, notes: notes)
            }
        }
        return notes
    }
}
