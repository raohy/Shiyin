import AppKit
import Foundation
import GRDB
import Observation

/// 列表与标题列显示的状态
enum MeetingStatus: Equatable {
    case prepared
    case recording
    case queued
    case transcribing(Double?, String)
    case summarizing
    case failed(JobKind, String)
    case cancelled
    case review(Int)
    case done

    var label: String {
        switch self {
        case .prepared: return String(localized: "待录音")
        case .recording: return String(localized: "录音中")
        case .queued: return String(localized: "排队中")
        case .transcribing(_, let stage) where stage == ServerTranscriber.waitingStage:
            // 在等企业服务器（R50.5）：不接「中」、不显示百分比
            return stage
        case .transcribing(let p, let stage):
            let name = stage.isEmpty || stage == String(localized: "转录") ? String(localized: "转录中") : String(localized: "\(stage)中")
            return p.map { "\(name) \(Int($0 * 100))%" } ?? name
        case .summarizing: return String(localized: "整理中")
        case .failed(let kind, _):
            switch kind {
            case .transcribe: return String(localized: "转录失败")
            case .download: return String(localized: "下载失败")
            default: return String(localized: "整理失败")
            }
        case .cancelled: return String(localized: "已取消")
        case .review(let n): return String(localized: "待确认 \(n) 题")
        case .done: return String(localized: "完成")
        }
    }

    var isActive: Bool {
        switch self {
        case .queued, .transcribing, .summarizing, .recording: return true
        default: return false
        }
    }
}

/// 会议页的三个标签页（R44.1，design §33.1）：记录（摘要、决议、待办、未决问题、议题、自订段落，顶部一条待确认）、逐字稿（顶部可收合的我的笔记）、提问
enum DetailTab: String, CaseIterable, Identifiable {
    case summary, transcript, ask
    var id: String { rawValue }
    var label: String {
        switch self {
        case .summary: return String(localized: "记录")
        case .transcript: return String(localized: "逐字稿")
        case .ask: return String(localized: "提问")
        }
    }

    /// 4.0 以前的标签页名称（topics、review、notes）当别名：DEBUG 的 tab 命令、旧脚本。回传标签页，和要不要顺便展开待确认、我的笔记
    static func resolve(_ name: String) -> (tab: DetailTab, expandReview: Bool, expandNotes: Bool)? {
        switch name {
        case "topics": return (.summary, false, false)
        case "review": return (.summary, true, false)
        case "notes": return (.transcript, false, true)
        default: return DetailTab(rawValue: name).map { ($0, false, false) }
        }
    }
}

/// 选中中的会议的完整资料
struct MeetingDetail: Equatable {
    var meeting: Meeting
    var segments: [Segment]
    var notes: MeetingNotes?
    var versionCount: Int
    var latestJob: Job?
    var speakers: [Int: String]
    var bookmarks: [Bookmark]
    /// 逐字稿校正建议（design §17.4）
    var corrections: [Correction] = []
    /// 会议的参考文档（design §39.1）和照长度分配后每一份用了多少（§39.3，菜单显示「太长，只用前 N 页」）
    var documents: [MeetingDocument] = []
    var documentUse: [Int64: DocumentPrompt.Allocated] = [:]
    /// 会议中的画面（design §83.1），照时间排
    var screens: [MeetingDocument] = []
    /// 麦克风暂停的时段（design §90.2、R116.7）
    var micPauses: [Recorder.MicPause] = []
    /// 逐字稿标签页用的索引，加载时算一次，不要每次画面更新都重算（design §21.12）：
    /// 每段的校正（不含已忽略的）、依开始时间排好的段落
    var correctionsBySegment: [Int64: [Correction]] = [:]
    var timelineStarts: [Double] = []
    var timelineIds: [Int64] = []
    /// 段落 id → 在 segments 里的位置（找连续的同一位说话者，design §24.3）
    var segmentIndex: [Int64: Int] = [:]
    /// 说话者名字的来源（default / manual / voiceprint / suggestion），声纹带入的显示「自动」（design §21.4）
    var speakerSources: [Int: String] = [:]
    /// AI 猜的名字（design §21.5）、声纹没把握的（§21.4、R33）：还是默认名称的说话者才有
    var speakerSuggestions: [Int: SpeakerNaming.Suggestion] = [:]
    /// 每位说话者最像的几位认识的人（R33）：「是别人」的菜单、待确认的「不是」
    var speakerCandidates: [Int: [String]] = [:]
    /// 精简逐字稿（R96、design §70）：段落 id → 精简后的文字；空的是还没产生。最后一次产生失败的原因
    var cleanLines: [Int64: String] = [:]
    var cleanFailure: String?
    /// 「我」是哪一位说话者（design §58.2）
    var selfIdx: Int?
    /// 每位说话者的声音能不能拿来认人（说话够长、有声纹）、要不要拿来认人（design §104.3、R130.1）
    var speakerVoice: [Int: SpeakerVoiceState] = [:]
    /// 录音只在云端（这台移走了、或等着下载，R152、design §127）
    var audioInCloud = false

    /// 名字（不分大小写）是这场哪一位说话者：待办的负责人放头像用（design §58.2）
    func speakerIdx(named name: String) -> Int? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return speakers.first { $0.value.caseInsensitiveCompare(trimmed) == .orderedSame }?.key
    }
    /// 看以前的某一版会议记录时，画面用的副本（R115.2、design §89）：记录换成那一版，不带待确认的标记、说话者的建议
    func showingNotesVersion(_ notes: MeetingNotes) -> MeetingDetail {
        var copy = self
        copy.notes = notes
        copy.reviewLinks = [:]
        copy.revisingReviewItems = []
        copy.speakerSuggestions = [:]
        return copy
    }

    /// 待确认的题数：会议记录的待确认＋说话者的建议（R33.3），不算正在依回答修正的题目（R41.3）
    var reviewCount: Int { (notes?.reviewItems.count ?? 0) - revisingReviewItems.count + speakerSuggestions.count }
    /// 可以复原的说话者调整（合并、改句子）的说明，没有就是 nil；显示在改名小窗口和逐字稿右键菜单（R44.4）
    var speakerUndoLabel: String? = nil
    /// 有上一版会议记录可以复原（R44.4）：记录标签页的编辑列才显示「复原上一版」
    var canUndoNotes: Bool { versionCount > 0 }
    /// 最后几分钟没人说话、没有转录（design §35.3、R48.3）：自动停止的录音，录音比转录的范围长 1 分钟以上才有
    var untranscribedMinutes: Int? = nil
    /// 待确认的题目对应到哪一条记录（R41.1，design §31.1）：加载时算一次，会议记录换了就重算（`linkReviewItems`）
    var reviewLinks: [NoteItemRef: [Int]] = [:]
    /// 送去依回答修正、整理工具还没改好的题号（R41.3、design §31.2；GitHub #32）：题目要等改完才从记录移除，
    /// 这段期间待确认条不列、不标记、不算题数；工作失败或取消就再出现
    var revisingReviewItems: Set<Int> = []
    /// 排队中、进行中的依回答修正送了哪些题目（`AppDatabase.revisingQuestions`，可能好几批，GitHub #41）
    var revisingQuestions: Set<String> = []
    /// 正在依回答修正（排队中或进行中）：这时送出的回答排在后面接着改，不挡（design §31.2、GitHub #41）
    var isRevising: Bool { !revisingQuestions.isEmpty }

    /// 这一条记录对到几题待确认
    func reviewCount(_ ref: NoteItemRef) -> Int { reviewLinks[ref]?.count ?? 0 }

    /// 画面上的题号：跳过修正中的题目，待确认条和卡片一致
    func reviewNumber(_ index: Int) -> Int { index + 1 - revisingReviewItems.filter { $0 < index }.count }

    /// 会议记录或最新的工作换了就重算（加载时、记录更新时）
    mutating func linkReviewItems() {
        revisingReviewItems = []
        if !revisingQuestions.isEmpty, let items = notes?.reviewItems {
            revisingReviewItems = Set(items.indices.filter { revisingQuestions.contains(items[$0].question) })
        }
        let hidden = revisingReviewItems
        reviewLinks = (notes?.reviewLinks() ?? [:]).compactMapValues { indexes in
            let shown = indexes.filter { !hidden.contains($0) }
            return shown.isEmpty ? nil : shown
        }
    }

    mutating func loadDocuments(_ rows: [MeetingDocument]) {
        documents = rows
        let allocated = DocumentPrompt.allocate(rows.map(DocumentText.init))
        documentUse = Dictionary(uniqueKeysWithValues: zip(rows, allocated).compactMap { row, use in row.id.map { ($0, use) } })
    }

    mutating func loadSpeakers(_ rows: [SpeakerName]) {
        speakers = Dictionary(uniqueKeysWithValues: rows.map { ($0.idx, $0.name) })
        speakerSources = Dictionary(uniqueKeysWithValues: rows.map { ($0.idx, $0.nameSource) })
        speakerVoice = Dictionary(uniqueKeysWithValues: rows.map {
            ($0.idx, SpeakerVoiceState(learnable: $0.embedding != nil && $0.speechSeconds >= AppDatabase.voiceprintMinimumSeconds, learn: $0.learnVoice))
        })
        speakerSuggestions = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard row.nameSource == "default", let name = row.suggestedName else { return nil }
            return (row.idx, SpeakerNaming.Suggestion(speaker: row.idx, name: name, reason: row.suggestionReason ?? "",
                                                      time: row.suggestionTime ?? ""))
        })
    }

    mutating func buildIndexes() {
        correctionsBySegment = Dictionary(grouping: corrections.filter { $0.status != "rejected" }, by: \.segmentId)
        let ordered = segments.compactMap { s in s.id.map { (start: s.start, id: $0) } }.sorted { $0.start < $1.start }
        timelineStarts = ordered.map(\.start)
        timelineIds = ordered.map(\.id)
        segmentIndex = Dictionary(segments.enumerated().compactMap { i, s in s.id.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
    }

    /// 跟这段同一位说话者、在逐字稿里前后连在一起的段落（「这段连续的话是谁说的」，design §24.3）
    func speakerRun(around id: Int64) -> [Int64] {
        guard let i = segmentIndex[id], let speaker = segments[i].speaker else { return [id] }
        var low = i, high = i
        while low > 0, segments[low - 1].speaker == speaker { low -= 1 }
        while high + 1 < segments.count, segments[high + 1].speaker == speaker { high += 1 }
        return segments[low...high].compactMap(\.id)
    }

    /// 说话者可能分得不够的提示（design §24.5）：自我检查觉得可能把人并在一起、用户没选过人数、没按过「不用了」
    var showsSpeakerHint: Bool {
        meeting.mayHaveMergedSpeakers && meeting.minSpeakers == nil && !meeting.speakerHintDismissed
            && segments.contains { $0.kind == "final" && $0.channel == nil }
    }

    /// 播放到 time 时的段落：开始时间不晚于 time + 0.05 的最后一段（二分搜索）
    func segmentId(at time: Double) -> Int64? { segmentId(startingBy: time + 0.05) }

    /// 重点标记落在哪一句（R8.5、design §74）：开始时间不晚于标记时间的最后一段，不加播放用的 0.05 秒。
    /// 「标记重点」存的是那一句的开始时间；在很短的句子前面拆开时，后半句的开头可能离前半句不到 0.05 秒，加了会算到后半句
    func bookmarkSegmentId(at time: Double) -> Int64? { segmentId(startingBy: time) }

    private func segmentId(startingBy limit: Double) -> Int64? {
        var low = 0, high = timelineStarts.count
        while low < high {
            let mid = (low + high) / 2
            if timelineStarts[mid] <= limit { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? timelineIds[low - 1] : nil
    }

    /// 待确认的校正依「原文 → 建议」分组，处数多的在前；组内依逐字稿的顺序（design §21.11、R20.2）
    var correctionGroups: [[Correction]] {
        let pending = corrections.filter { $0.status == "pending" }
        let order = Dictionary(segments.enumerated().compactMap { i, s in s.id.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        return Dictionary(grouping: pending) { "\($0.original)\u{1F}\($0.suggestion)" }.values
            .map { $0.sorted { (order[$0.segmentId] ?? 0) < (order[$1.segmentId] ?? 0) } }
            .sorted { $0.count != $1.count ? $0.count > $1.count : (order[$0[0].segmentId] ?? 0) < (order[$1[0].segmentId] ?? 0) }
    }

    func speakerName(_ idx: Int?) -> String? {
        guard let idx else { return nil }
        return speakers[idx] ?? meeting.meetingLanguage.defaultSpeaker(idx)  // l10n-skip
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let db: AppDatabase
    let runner: JobRunner
    let coach: MeetingCoach
    let models = ModelStore()
    let player = Player()
    let recorder = Recorder()
    /// 实时逐字稿翻译（design §106、R132）
    let liveTranslator = LiveTranslator()
    /// 会议页逐字稿的翻译（design §106.6、R132.9）：看的那一场
    let transcriptTranslation = TranscriptTranslation()
    let notifier = Notifier()
    let updater = Updater()

    var environment: EnvironmentStatus
    /// 整理工具准备好了没（design §34.1）：会议页的提示、失败横幅跟着变。只在值真的变了才设（重排整个窗口很贵，§21.12）
    private(set) var summarizerProblem: SummarizerProblem?
    @ObservationIgnored private var summarizerObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var summarizerRefreshedAt = Date.distantPast
    @ObservationIgnored private var summarizerRefreshPending = false
    /// 上一次记「录音用过」的那场和时间（player.onPlay；design §127）
    @ObservationIgnored private var lastAudioTouch: (id: Int64, at: Date)?
    /// 员工端的资料保留（R142.2）：启动后 10 秒、之后每 6 小时
    @ObservationIgnored private var retentionTask: Task<Void, Never>?
    var meetings: [MeetingRow] = [] {
        // 文件夹建议只用 id、文件夹、标题：工作换阶段（latestJob）、待确认的题数变了不算
        didSet { if !FolderSuggester.sameInputs(oldValue, meetings) { folderSuggestionInputs &+= 1 } }
    }
    var trash: [MeetingRow] = []
    var showTrash = false { didSet { if oldValue != showTrash { selectedMeetings = [] } } }
    var selection: Int64? {
        didSet {
            // 程序换到多选以外的会议（还原、录音停止后跳到那场）时，多选换成那一场
            if selectedMeetings.count > 1, selection.map({ !selectedMeetings.contains($0) }) ?? true { selectedMeetings = [] }
            if oldValue != selection {
                // 选了会议就不是看「与我分享」的预览（design §99.4）
                if selection != nil { selectedShared = nil }
                // 重命名说话者的弹窗是这一场的（R160.2）：换了会议（例如录音停止后跳到新的那场）就收起来，不会改到别场
                renamingSpeaker = nil
                // 「一起改逐字稿」的建议是那一场的（R163.4）
                if termFix?.meetingId != selection { termFix = nil }
                if helperResult?.meetingId != selection { helperResult = nil }
                reviewExpanded = false
                userNotesExpanded = false
                reviewFinished = []
                viewingNotes = nil
                reloadDetailAfterMouseUp()
            }
        }
    }
    @ObservationIgnored private var pendingDetailReload: Timer?
    #if DEBUG
    /// 验证用：当成左键按着（`mousehold on|off`）
    @ObservationIgnored var debugMouseHeld = false
    /// 验证用：当成滑过议题带的第几段（`topichover <第几段|off>`，design §87）
    var debugTopicHover: Int?
    #endif

    /// 侧栏的列按下去就选中，接着可能是拖动：按着鼠标时先不换右边的会议页，放开才加载（design §77）。
    /// 长会议加载、重画要 0.3 秒左右，主线程卡住时拖动会顿一下、拖不太动（2026-11-17 用户回报）。
    /// 计时器排在一般模式：拖动中（事件追踪模式）不会跑，放开后才换
    private func reloadDetailAfterMouseUp() {
        pendingDetailReload?.invalidate()
        pendingDetailReload = nil
        guard leftMouseHeld else { reloadDetail(); return }
        pendingDetailReload = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.leftMouseHeld else { return }
                timer.invalidate()
                self.pendingDetailReload = nil
                self.reloadDetail()
            }
        }
    }

    private var leftMouseHeld: Bool {
        #if DEBUG
        if debugMouseHeld { return true }
        #endif
        return NSEvent.pressedMouseButtons & 1 != 0
    }
    /// 会议列表的多选（R88、design §62）：两场以上时右边显示「已选中 N 场会议」；`selection` 照旧是目前这场
    var selectedMeetings: Set<Int64> = []
    /// 列表绑的选中：选了两场以上是多选，不然是 `selection`
    var listSelection: Set<Int64> {
        get { selectedMeetings.count > 1 ? selectedMeetings : Set([selection].compactMap { $0 }) }
        set {
            selectedMeetings = newValue
            if newValue.count <= 1 { selection = newValue.first }
        }
    }
    /// ⇧ 点击的起点：上一次（没按 ⇧）点的那场（design §77）
    @ObservationIgnored var selectionAnchor: Int64?
    /// 选了两场以上时的那几场（列表的顺序），不然是空的
    var multiSelected: [Int64] {
        selectedMeetings.count > 1 ? filteredMeetings.map(\.id).filter { selectedMeetings.contains($0) } : []
    }
    var detail: MeetingDetail?
    var meetingAssistance: MeetingAssistance?
    var showPreparationSheet = false
    var preparationMeetingId: Int64?
    /// 字幕窗口现在开着（R132.7、design §106.5）
    var subtitlesVisible = false
    /// 待确认的回答（design §31.2）：待确认标签页和记录旁的就地回答共用；换会议就换一份（`syncReviewDraft`）
    var reviewDraft: ReviewDraft?
    var tab: DetailTab = .summary
    /// 记录顶部「还有 N 题待确认」、逐字稿顶部「我的笔记」展开了没（design §33.1）：只记这次选中期间，换会议就收起
    var reviewExpanded = false
    var userNotesExpanded = false
    /// 这次选中期间送出过待确认的会议（R114.5、design §88）：题目都处理完时记录顶部显示「再找不确定的地方」，换会议就清掉
    var reviewFinished: Set<Int64> = []
    /// 正在看以前的哪一版会议记录（R115.2、design §89）：nil 是目前的；换会议、记录变了就回到目前的
    var viewingNotes: NotesHistoryEntry?
    /// 正在读取的参考文件：会议 id → 文件名（design §39.4）
    var readingDocuments: [Int64: [String]] = [:]
    /// 已经有会议记录、之后才加入或移除文档的会议（R61.8）：记录标签页顶部提示刷新。只记在内存
    var documentsChanged: Set<Int64> = []
    /// 会议中的画面（design §83）：同上，画面加入、删除、改时间后
    var screensChanged: Set<Int64> = []
    /// 正在文字识别的画面（文件 id）
    var readingScreens: Set<Int64> = []
    /// 用快捷键截屏后，菜单列图标换成相机 1 秒
    var screenFlash = false
    /// 截屏失败的原因（没有权限、要重新打开拾音）：录音画面的提示列、录音岛显示；下次截成功就清掉
    var screenshotProblem: ScreenShot.Failure?
    /// 搜索结果点到的画面：逐字稿卷过去、亮一下
    var highlightScreen: Int64?
    /// 要改时间的画面（弹窗）
    var movingScreen: Int64?
    /// 放大（Quick Look）：目前这张、可以 ← → 的全部
    var screenPreview: URL?
    var screenPreviewItems: [URL] = []
    var filter = ""
    /// 列表的排序、分组（R97、design §71）：记住；筛选只记这次，换筛选时取消多选
    var meetingSort = MeetingSort(rawValue: UserDefaults.standard.string(forKey: AppSettings.meetingSortKey) ?? "") ?? .dateDesc {
        didSet { UserDefaults.standard.set(meetingSort.rawValue, forKey: AppSettings.meetingSortKey) }
    }
    var meetingGrouping = MeetingGrouping(rawValue: UserDefaults.standard.string(forKey: AppSettings.meetingGroupingKey) ?? "") ?? .none {
        didSet { UserDefaults.standard.set(meetingGrouping.rawValue, forKey: AppSettings.meetingGroupingKey) }
    }
    var meetingFilter = MeetingFilter() { didSet { if oldValue != meetingFilter { selectedMeetings = [] } } }
    /// 侧栏的收合（R101、design §75）：收起来的段落、在原地展开的文件夹；记住
    var sidebarCollapsed = Set(UserDefaults.standard.stringArray(forKey: AppSettings.sidebarCollapsedKey) ?? []) {
        didSet { if oldValue != sidebarCollapsed { UserDefaults.standard.set(sidebarCollapsed.sorted(), forKey: AppSettings.sidebarCollapsedKey) } }
    }
    var sidebarExpanded = Set(UserDefaults.standard.stringArray(forKey: AppSettings.sidebarExpandedKey) ?? []) {
        didSet { if oldValue != sidebarExpanded { UserDefaults.standard.set(sidebarExpanded.sorted(), forKey: AppSettings.sidebarExpandedKey) } }
    }
    /// 文件夹拖动排好的顺序（R103.2、design §77），键同 sidebarExpanded
    var sidebarOrder = UserDefaults.standard.stringArray(forKey: AppSettings.sidebarOrderKey) ?? [] {
        didSet { if oldValue != sidebarOrder { UserDefaults.standard.set(sidebarOrder, forKey: AppSettings.sidebarOrderKey) } }
    }
    /// 从 Finder 拖到文件夹上的文件要导入到哪个文件夹（R103.3）：逐字稿、封包当下就用，录音等导入的对话框按下去才用
    var importFolderOverride: Int64?
    var pendingImportFolder: Int64?
    /// 每场会议连到哪些人物（「有谁参加」筛选），跟人物总览一起读
    var meetingPeople: [Int64: Set<Int64>] = [:] { didSet { folderSuggestionInputs &+= 1 } }
    /// 文件夹建议（folderSuggestion）用到的资料（会议清单的 id／文件夹／标题、谁参加、文件夹）变了几次，和记住的那一次结果。
    /// 会议页每次重画都会问，2,000 场时重算一次要 50 毫秒（2026-12-15 量到，design §21.12）。
    /// 版本号要让画面观察：用记住的结果时画面读的就只有它，不观察的话之后会议放进文件夹、文件夹删掉时提示条不会更新
    /// （2026-12-15 code review）；它只在这几个属性的 didSet 改，不在画面重画时改。记住的结果在重画时写入，不让画面观察
    var folderSuggestionInputs = 0
    @ObservationIgnored var folderSuggestionMemo: (key: FolderSuggestionKey, value: FolderSuggestion?)?
    /// 侧栏目前只看的文件夹（id，R118）；nil 是所有会议（R9.2）
    var folderFilter: Int64? {
        didSet { if oldValue != folderFilter { selectedMeetings = [] } }
    }
    /// 文件夹的自动加入条件（R98、design §72）；正在编辑哪个文件夹的条件
    var folderRules: [FolderRule] = []
    /// 所有文件夹（R104：空的也在；R118：其他地方都记 id，名字问 folderName）
    var folderList: [Folder] = [] {
        didSet { if oldValue != folderList { folderTree = FolderTree(folderList); folderSuggestionInputs &+= 1 } }
    }
    /// 文件夹的层次（R153、design §128），跟着 folderList 换；操作在 FolderActions.swift
    private(set) var folderTree = FolderTree()
    var editingFolderRule: Int64?
    /// 共用文件夹（R151、design §126.2）：共用的窗口开着的文件夹；移进共用文件夹、云端记录没打开或这场不同步时的说明；
    /// 打开云端记录的说明（共用、移进共用文件夹时接 R144.1 的流程，打开后接着做的事）
    var sharingFolder: SharingFolder?
    var sharedMovePrompt: SharedMovePrompt?
    var cloudEnablePrompt: CloudEnablePrompt?
    /// 重命名的弹窗（R102、design §76）：会议、文件夹、新文件夹、人物、标记都用这一个
    var renameTarget: RenameTarget?
    var glossary: [GlossaryTerm] = []
    /// 词汇表的群组（design §100、R126）：群组、词的 id → 群组的 id
    var glossaryGroups: [GlossaryGroup] = []
    var glossaryMemberships: [Int64: [Int64]] = [:]
    /// 设置的词汇表看哪一组（不记住；DEBUG 的 glossaryfilter 也改这里）
    var glossaryFilter: GlossaryFilter = .all
    /// 词汇页「找或添加」框里的字、选到的词（R138.2、R138.4；换页回来照旧）
    var glossaryQuery = ""
    var glossarySelection: Set<Int64> = []
    var glossarySuggestions: [GlossarySuggestion] = []
    /// 分享会议（design §99.4、R125）：与我分享、侧栏选到的那一场、分享窗口开着的会议、会议页的「已分享给 N 人」、上传下载的进度
    var sharedWithMe: [EnterpriseShares.SharedItem] = []
    var selectedShared: String?
    var shareTarget: ShareTarget?
    /// 「从网址导入」的弹窗（R135）：不是 nil 时打开
    var linkImport: LinkImport?
    /// 旧用户的「账号」弹窗（R136.4）
    var showAccountSheet = false
    var shareDetails: [Int64: EnterpriseShares.Detail] = [:]
    var shareProgress: Double?
    var shareBusy = false
    /// 分享、更新内容的上传（分享窗口的「取消」停掉它）
    var shareTask: Task<Void, Never>?
    /// 导出对话框打开时先选好的项目（分享窗口的「用文件分享…」选封包）
    var exportInitialItem: ExportItem?
    /// 公司词汇表（R53）：设置页显示、建议的新词要排除
    var companyGlossary: [String] = CompanyGlossary.terms
    var templates: [TemplateRecord] = []

    /// 全文搜索（SearchStore；下面三个是它的别名，画面照原本的名字用）
    @ObservationIgnored let search: SearchStore
    var searchQuery: String {
        get { search.query }
        set { search.query = newValue }
    }
    var searchResults: [SearchHit] { search.results }
    var searchedQuery: String { search.searchedQuery }
    /// 搜索结果点进来时要高亮的逐字稿段落
    var highlightSegment: Int64?
    /// 逐字稿要进入拆成两句的模式（design §46.2）：右键菜单、DEBUG 的 splitmode 设，逐字稿标签页接手后清掉
    var splitRequest: Int64?
    /// 编辑会议的画面（R107、design §81.5）打开的那场
    var editingMeeting: Int64?
    /// 正在重命名的说话者（目前这场会议的编号，R160.2、design §135.2）：页眉、「+N」、逐字稿、右键都设这个，主窗口打开同一个弹窗
    var renamingSpeaker: Int?
    /// 人物页的「录一段我的声音…」（R160.10）：设置的「说话者」页看到就打开录声音的弹窗
    var requestEnrollVoice = false
    /// 正在套用编辑、分成两场、还原的那场（录音接档要几秒）
    var applyingEdit: Int64?
    /// 正在等用户确认的事（R106、design §80、§120.1）：同时只有一件。各种确认的名字（confirmDeleteFolder、confirmPurge…）
    /// 是它的别名，在 Confirmations.swift
    var confirmation: Confirmation?
    /// 会议页「用拾音云端整理」正在确认的那场（R148.2、design §125.1）：确认弹窗由预留位置自己开（要用画面的登录工作阶段）
    var cloudOfferRequest: Int64?
    /// 「用拾音云端整理」的登录（R148.3）：放在这里，登录中换了会议、预留位置重建，状态和登录完要做的事都还在
    @ObservationIgnored let cloudOfferSignIn = AccountSignIn()

    var pendingImport: [URL] = []
    var showImportSheet = false
    var showFileImporter = false
    var showExportSheet = false
    /// 重新识别说话者的小窗口（design §23.4）和它要处理的会议
    var showRediarizeSheet = false
    var rediarizeMeetingId: Int64?
    /// 导出对话框要导出的会议：打开时记下，对话框开着时选中的会议换了也不变（design §20.9、R18.9）
    var exportMeetingId: Int64?
    var queuedCount = 0
    /// 排队等转录的会议 id，照转录的顺序（design §96.2）
    var transcribeQueue: [Int64] = []
    var errorMessage: String?
    var noticeMessage: String?
    /// 背景的辅助工作做完的结果（没有找到可能听错的字、重新识别说话者分出几位）：留在会议页原本显示「正在…」的那一行，
    /// 按「知道了」才收起（GitHub #67：3 秒的提示一下就不见，以为 AI 没反应）；换会议、再做一次时收起
    var helperResult: HelperResult?
    /// 手动按「检查可能听错的字」的会议：转录完自动跑的检查没找到时不留结果（每场都要按「知道了」太吵），照旧用提示
    @ObservationIgnored var manualChecks: Set<Int64> = []
    /// 在记录、标题改字之后，建议一起改逐字稿（R163、design §137）；这场会议的提示条读它（Store/TermFix.swift）
    var termFix: TermFixOffer?
    /// 「一起改…」打开的用词修正，错误写法、正确写法带好
    var replacePrefill: ReplacePrefill?
    /// 目前这场会议的待办哪些在提醒事项里：item 键 → 完成了没（design §52.2）
    var reminderStatus: [String: Bool] = [:]
    var addingReminders = false
    /// 第二版留下的 Python 环境、mlx 模型（R10.5）
    var legacyBytes: Int64 = 0
    /// 正在重建搜索索引（设置页的按钮先关掉）
    var rebuildingSearch = false

    // 下面几样的操作在别的档（extension 不能放状态）
    /// 用全域快捷键标记重点后，菜单列图标换成星号 1 秒（design §21.10；RecordingActions.swift）
    var bookmarkFlash = false
    /// 「指定时间…」的弹窗（design §84）：从菜单列、「文件」菜单打开时先打开主窗口（RecordingActions.swift）
    var showStopTimerSheet = false
    /// 正在导入的文件数，侧边栏下方显示（design §21.13、R20.4；Importing.swift）
    var importingCount = 0
    /// 检测在线会议（design §21.7；MeetingDetection.swift）
    @ObservationIgnored let meetingDetector = MeetingDetector()
    /// 会议结束的倒数（R95）：时间到时还在录同一场、会议 app 没有又开始用麦克风，就停止并转录
    @ObservationIgnored var meetingEndTask: Task<Void, Never>?
    var meetingEndDeadline: Date?
    /// 因为会议结束而自动停止的那场（动态的「录音完成」写原因，design §123.1）
    @ObservationIgnored var meetingEndStopped: Int64?
    /// 动态（铃铛，design §123.4）：打开着、要展开的那一条（点了公告的通知）
    var showActivity = false
    var activityFocus: String?

    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored var openWindowById: ((String) -> Void)?

    private init() {
        do {
            try Paths.ensureDirectories()
            db = try AppDatabase(path: Paths.database.path, documentsRoot: Paths.documentsDir)
            // migration v15 可能把侧栏的键换过（定期会议换成文件夹，design §73）：重读
            sidebarExpanded = Set(UserDefaults.standard.stringArray(forKey: AppSettings.sidebarExpandedKey) ?? [])
            sidebarOrder = UserDefaults.standard.stringArray(forKey: AppSettings.sidebarOrderKey) ?? []
        } catch {
            // 迁移在交易里进行，失败时原本的资料不会被改到（N3）；说明清楚后结束，不要直接闪退
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(localized: "拾音没办法打开数据库")
            let reason = (error as? DatabaseError)?.message ?? error.localizedDescription
            log.error("open database failed: \(reason, privacy: .public)")
            alert.informativeText = String(localized: "原因：\(reason)\n\n你的资料没有被改动。升级前的备份在：\(Paths.backupsDir.path)\n请把这个消息截屏给维护拾音的人。")
            alert.addButton(withTitle: String(localized: "结束拾音"))
            alert.runModal()
            exit(1)
        }
        runner = JobRunner(db: db)
        coach = MeetingCoach(db: db)
        search = SearchStore(db: db)
        environment = EnvironmentStatus(items: [])
        coach.canAnalyze = { [weak self] id in
            self?.recorder.isRecording == true && self?.recorder.meetingId == id && self?.recorder.isPaused == false
        }
        coach.onChange = { [weak self] id in self?.reloadAssistance(id) }
        runner.onChange = { [weak self] in self?.reload() }
        // 服务层不直接找 AppModel（design §119.3）：要别的服务帮忙的事用回呼，在这里接起来
        runner.onModelNeeded = { [weak self] in self?.models.autoStartTranscription(for: $0) }
        runner.onServerFallback = { [weak self] in self?.notifier.serverFallback(meeting: $0) }
        models.onInstalled = { [weak self] _ in self?.runner.wake() }
        recorder.onLanguageModelNeeded = { [weak self] in self?.models.autoStart(.languageDetection) }
        EnterpriseServer.shared.onServerTranscriptionOff = { [weak self] in self?.setServerTranscription(false) }
        EnterpriseJoin.onJoined = { [weak self] llm in self?.applyEnterpriseDefaults(llm: llm) }
        runner.onFinished = { [weak self] job, error in self?.jobFinished(job, error: error) }
        player.onPlay = { [weak self] in
            guard let self, let id = selection, detail?.meeting.id == id else { return }
            // 一直点时间点时每一下都会来：同一场一小时内记过就不再写数据库（只记到哪一天，§127）
            let now = Date()
            if let last = lastAudioTouch, last.id == id, now.timeIntervalSince(last.at) < 3600 { return }
            lastAudioTouch = (id, now)
            try? db.touchAudio(id, now: now)
        }
        runner.onOrganized = { [weak self] id, folder in self?.organized(id, folderId: folder) }
        runner.canStartTranscription = { [weak self] in
            guard let self else { return true }
            return self.recorder.finishingLiveCount == 0 && !self.recorder.isUsingQwenLive
        }
        recorder.onLiveFinished = { [weak self] id, duration in
            self?.enqueueDraftNotes(meetingId: id, duration: duration)
            self?.runner.wake()
        }
        runner.onRediarized = { [weak self] id, result in
            guard let self, self.selection == id else { return }
            if self.helperResult?.meetingId == id { self.helperResult = nil }
            switch result {
            case .success(let count):
                self.helperResult = HelperResult(meetingId: id, text: String(localized: "已重新识别说话者：分出 \(count) 位。名字请再确认一下；会议记录要更新的话，请刷新会议记录。"))
            case .failure(let error):
                if !(error is CancellationError) { self.errorMessage = String(localized: "重新识别说话者失败：\(error.localizedDescription)") }
            }
        }
        runner.onCorrected = { [weak self] id, result in
            guard let self else { return }
            let manual = self.manualChecks.remove(id) != nil
            guard self.selection == id else { return }
            if self.helperResult?.meetingId == id { self.helperResult = nil }
            switch result {
            case .success(let count):
                // 找到的话逐字稿上方有一直在的那一条（design §17.4），提示一下就好；没找到要留着（GitHub #67）
                if count > 0 {
                    self.noticeMessage = String(localized: "找到 \(count) 个可能听错的地方，标在逐字稿上")
                } else if manual {
                    self.helperResult = HelperResult(meetingId: id, text: String(localized: "没有找到可能听错的字"))
                } else {
                    self.noticeMessage = String(localized: "没有找到可能听错的字")
                }
            case .failure(let error):
                self.errorMessage = String(localized: "检查可能听错的字失败：\(error.localizedDescription)")
            }
        }
        runner.onMoreReview = { [weak self] id, count in
            guard let self, self.selection == id else { return }
            if count > 0 {
                self.noticeMessage = String(localized: "多找到 \(count) 个不确定的地方")
                self.reviewExpanded = true
            } else {
                self.noticeMessage = String(localized: "没有找到其他不确定的地方")
            }
        }
        runner.onEditedDraftReplaced = { [weak self] id in
            guard let self, self.selection == id else { return }
            self.noticeMessage = String(localized: "正式版的会议记录好了；你改过的草稿留在版本记录里，按记录标签页「编辑」旁的「复原上一版」可以找回")
        }
        runner.onAudioReplaced = { [weak self] id in
            guard let self, self.selection == id else { return }
            // 录音压缩成 m4a 后换文件：接着原本的位置，正在播的继续播
            let (time, playing) = (self.player.currentTime, self.player.isPlaying)
            self.player.unload()
            self.reloadDetail(forceAudio: true)
            if time > 0 || playing { self.player.seek(to: time, play: playing) }
        }
        recorder.onFinished = { [weak self] result in self?.recordingFinished(result) }
        recorder.onLiveFinal = { [weak self] id, start, end, text in
            guard let self else { return }
            try? self.db.appendLiveSegment(id, start: start, end: end, text: text)
            if self.recorder.isRecording && self.recorder.meetingId == id {
                self.liveTranslator.enqueue(self.recorder.liveLines)
            }
        }
        recorder.onReviewed = { [weak self] id, start, end, text in
            try self?.db.appendReviewedSegment(id, start: start, end: end, text: text)
        }
        recorder.onLiveDisplayChanged = { [weak self] in
            guard let self else { return }
            self.liveTranslator.enqueue(self.recorder.liveLines)
        }
        recorder.onLanguageChange = { [weak self] id, language in
            guard let self else { return }
            self.perform { try self.db.setLanguage(id, language) }
            // 换了会议语言（R16）：已经翻好的句子留着
            Task { await self.liveTranslator.start(language: language, enabled: AppSettings.liveTranslation, keepTranslations: true) }
        }
        notifier.onOpen = { [weak self] id in self?.reveal(id) }
        notifier.isRecording = { [weak self] in self?.recorder.isRecording == true }
    }

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        notifier.activate()
        // 与我分享（design §99.4）：启动、回到前景、每 15 分钟查一次
        startSharePolling()
        // 动态的公告（design §123.2）：同上
        startActivityPolling()
        // 检测在线会议、提醒录音（design §21.7、R19.4）
        meetingDetector.isRecording = { [weak self] in self?.recorder.isRecording ?? false }
        meetingDetector.onPrompt = { [weak self] in self?.showMeetingPrompt($0) }
        notifier.onMeetingAction = { [weak self] action, bundle in self?.handleMeetingAction(action, bundle: bundle) }
        notifier.onIdleAction = { [weak self] action in
            guard let self else { return }
            if action == "stop" { self.recorder.stop() } else if action == "continue" { self.recorder.continueAfterIdle() }
        }
        // 定时停止倒数的通知按钮（R110.3）
        notifier.onStopTimerAction = { [weak self] action in
            guard let self else { return }
            if action == "stop" { self.recorder.stop() } else if action == "continue" { self.continueAfterStopTimer() }
        }
        meetingDetector.start()
        // 拾音云端的说法要知道这台设备有没有网络（R164.2）
        NetworkStatus.start()
        BuiltinTemplates.seed(db)
        // 本地 MCP 的启动档指到目前这份拾音（design §44.3）：搬家、更新后 AI 工具的设置不用动
        if AppSettings.mcpEnabled { _ = try? MCPSetup.installLauncher() }
        // claude、codex 的登录状态（design §34.1）：没登录时不自动整理
        Task { await CLILogin.refreshIfStale() }
        // 企业服务器：公司在后台加了模型、改了设置，不用重新登录（R51.5）
        Task {
            await EnterpriseServer.shared.refreshInfo()
            refreshSummarizerProblem()
        }
        // 云端记录（R144、design §117.3）、iCloud 同步（R147、design §124）：打开了才同步
        CloudRecords.all.forEach { $0.start(model: self) }
        // 公司规定的资料保留（R142.2、design §114.3）
        retentionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                self?.applyDeviceRetention()
                // 本机只留最近的录音（R152、design §127）：同一个计时
                self?.offloadLocalAudio()
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
        refreshSummarizerProblem()
        // 设置（整理工具、模型、网址）、key、登录状态、暂停变了就重算
        summarizerObservers.append(NotificationCenter.default.addObserver(forName: .summarizerStateChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.refreshSummarizerProblem() }
        })
        summarizerObservers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.settingsChanged() }
        })
        summarizerObservers.append(NotificationCenter.default.addObserver(forName: .companyGlossaryChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                AppModel.shared.companyGlossary = CompanyGlossary.terms
                AppModel.shared.reload()
            }
        })
        cleanUpPreviousRun()
        purgeExpiredTrash()
        purgeExpiredEdits()
        recoverRecordings()
        runner.start()
        // AI 工具（本地 MCP）在另一个程序改了数据库（design §133.4）
        MCPChangeNotice.observe { AppModel.shared.externalChange() }
        // 语言检测模型很小（60 MB），开着自动检测就先下载好
        if AppSettings.autoDetectLanguage { models.autoStart(.languageDetection) }
        GlobalHotKey.shared.onPress = { [weak self] in self?.toggleRecording() }
        GlobalHotKey.shared.onBookmark = { [weak self] in self?.bookmarkFromHotKey() }
        GlobalHotKey.shared.onScreenshot = { [weak self] in self?.captureScreen() }
        GlobalHotKey.shared.onSubtitle = { [weak self] in self?.toggleSubtitles() }
        GlobalHotKey.shared.onMic = { [weak self] in self?.micFromHotKey() }
        recorder.onStarted = { [weak self] in
            GlobalHotKey.shared.setBookmarkEnabled(AppSettings.bookmarkHotKey)
            if let self, let id = self.recorder.meetingId { self.coach.begin(id) }
            GlobalHotKey.shared.setScreenshotEnabled(AppSettings.screenshotHotKey)
            GlobalHotKey.shared.setSubtitleEnabled(AppSettings.subtitleHotKey)
            GlobalHotKey.shared.setMicEnabled(AppSettings.micHotKey)
            self?.recordingStartedTranslation()
            // 一开始先暂停麦克风（R116.8）：提示一次，怕忘了打开
            if self?.recorder.micPaused == true {
                self?.noticeMessage = AppSettings.micHotKey
                    ? String(localized: "麦克风先暂停了：要说话时按麦克风图标或 \(GlobalHotKey.micDisplay) 继续录")
                    : String(localized: "麦克风先暂停了：要说话时按麦克风图标继续录")
            }
            // 录音中提问（design §129.1）：右栏回到「我的笔记」，提问区列这场的问答
            self?.recordingSideTab = .notes
            self?.liveJump = nil
            self?.liveHighlight = nil
            self?.loadLiveQuestions()
        }
        recorder.onVolatileText = { [weak self] text in self?.liveTranslator.noteVolatile(text) }
        recorder.onLevelHint = { [weak self] hint in self?.levelHintAppeared(hint) }
        recorder.microphoneUser = { [weak self] in self?.meetingDetector.microphoneUser() }
        recorder.onMicHint = { [weak self] hint in self?.micHintAppeared(hint) }
        // 忘了停止录音（design §35、R48）：提醒一出现就送通知（人多半不在电脑前）
        recorder.onIdlePrompt = { [weak self] in
            guard let self, let id = self.recorder.meetingId, !RecordingIsland.isEnabled else { return }
            self.notifier.idlePrompt(meetingId: id)
        }
        // 定时停止的时间到了，开始倒数（R110.3）
        recorder.onStopTimerDue = { [weak self] in self?.showStopTimerPrompt() }
        GlobalHotKey.shared.setEnabled(AppSettings.globalHotKey)
        updater.scheduleAutomaticChecks()
        UsageStats.shared.touch()
        UsageStats.shared.scheduleAutomaticSends()
        refreshEnvironment()
        // 第二版留下的文件夹有多大（设置页才看得到）：几 GB 的 Python 环境一个档一个档算要一阵子，不挡启动
        Task { [weak self] in
            let bytes = await Task.detached(priority: .utility) { Paths.legacyItems.reduce(0) { $0 + AppModel.directorySize($1) } }.value
            if bytes > 0 { self?.legacyBytes = bytes }
        }
        reload()
    }

    // MARK: 读取

    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    /// AI 工具（本地 MCP）在另一个程序改了数据库（design §133.4）：重新加载（云端记录跟着排同步）；
    /// 正在看的那场被移到垃圾桶了（没在看垃圾桶）就停止播放、取消选中
    func externalChange() {
        reload()
        if let id = selection, !showTrash, (try? db.meeting(id))?.deletedAt != nil {
            player.unload()
            selection = nil
        }
    }

    func reload() {
        #if DEBUG
        DebugMetrics.bump("reloadList")
        let started = Date()
        defer { DebugMetrics.time("reloadList", since: started) }
        #endif
        // 资料改过了：云端记录 30 秒后、iCloud 5 秒后同步（没打开时什么都不做）
        CloudRecords.all.forEach { $0.changed() }
        do {
            // 值真的变了才设（@Observable 设了就通知，不比较）：工作队列每换一个阶段都会来重读，
            // 大部分时候清单、词汇、模板都没变，设了会让侧栏和每一列白白重算（design §118.1）
            assign(\.meetings, try db.meetingRows())
            assign(\.trash, try db.meetingRows(trash: true))
            assign(\.glossary, try db.glossary())
            assign(\.glossaryGroups, try db.glossaryGroups())
            assign(\.glossaryMemberships, try db.glossaryMemberships())
            // 公司已经有的词不再建议（R53.3）
            assign(\.glossarySuggestions, try db.glossarySuggestions().filter { !CompanyGlossary.contains($0.term) })
            assign(\.templates, try db.templates())
            assign(\.meetingPeople, try db.meetingPeople())
            // 人物的清单跟着（转录完声纹自动认出人、猜出名字之后侧栏「人物」的数字要对）
            assign(\.peopleOverview, try db.peopleOverview())
            assign(\.folderRules, try db.folderRules())
            assign(\.folderList, try db.folders())
            // 一次查完：排队中的数量、转录线的顺序（同 claimNext：priority 大的先，再照 id）
            let queued = try db.activeJobs().filter { $0.status == .queued }
            assign(\.queuedCount, queued.count)
            assign(\.transcribeQueue, queued.filter { $0.kind == .transcribe }
                .sorted { $0.priority != $1.priority ? $0.priority > $1.priority : ($0.id ?? 0) < ($1.id ?? 0) }
                .map(\.meetingId))
        } catch {
            errorMessage = error.localizedDescription
        }
        if let selection, !meetings.contains(where: { $0.id == selection }), !trash.contains(where: { $0.id == selection }) {
            self.selection = nil
        }
        // 看的文件夹被删掉、合并掉了：回到所有会议
        if let folderFilter, !folderList.contains(where: { $0.id == folderFilter }) { self.folderFilter = nil }
        reloadDetail()
    }

    /// 这场会议是用 macOS 内置识别（模型下载好之前）或 Breeze 转的，现在目前引擎的模型下载好了，可以重新转录（design §21.17、§32.6）
    func canUpgradeTranscript(_ meeting: Meeting) -> Bool {
        guard !AppSettings.useSystemTranscriber, !AppSettings.usesEnterpriseTranscription, meeting.hasAudio, meeting.deletedAt == nil,
              models.isInstalled(transcriptionFor: meeting.meetingLanguage) else { return false }
        let older = ModelStore.transcription(for: meeting.meetingLanguage) == .qwen ? ["system", "breeze"] : ["system"]
        return older.contains(meeting.transcribedWith)
    }

    // MARK: 更新（R10.6）

    /// 从菜单检查：结果一定要让用户看到
    func checkForUpdatesFromMenu() async {
        await updater.check(userInitiated: true)
        switch updater.state {
        case .upToDate: noticeMessage = String(localized: "已是最新版本（\(Updater.currentVersion)）")
        case .failed(let reason): errorMessage = String(localized: "检查更新失败：\(reason)")
        case .available: openMainWindow?()
        default: break
        }
    }

    func reloadDetail(forceAudio: Bool = false) {
        #if DEBUG
        DebugMetrics.bump("reloadDetail")
        let started = Date()
        defer { DebugMetrics.time("reloadDetail", since: started) }
        #endif
        func clear() {
            detail = nil
            meetingAssistance = nil
            syncReviewDraft()
            player.unload()
        }
        guard let id = selection else { return clear() }
        // 会议本身、逐字稿读不到（数据库忙、解不开）不能当成「没有」：画面会变成没有逐字稿，让人以为资料不见了而去按重新转录
        //（那会真的盖掉原本的逐字稿和手动的修改）。留着画面上原本的、说出错误；换到别场时读不到就空白，不显示上一场
        let meeting: Meeting?, segments: [Segment]
        do {
            meeting = try db.meeting(id)
            segments = meeting == nil ? [] : try db.segments(id)
        } catch {
            log.error("reload detail failed: \(error.logSummary, privacy: .public)")
            errorMessage = error.localizedDescription
            if detail?.meeting.id != id { clear() }
            return
        }
        guard let meeting else { return clear() }
        let previous = detail?.meeting
        reloadAssistance(id)
        let speakerRows = (try? db.speakers(id)) ?? []
        var loaded = MeetingDetail(
            meeting: meeting, segments: segments, notes: meeting.decodedNotes,
            versionCount: (try? db.versionCount(id)) ?? 0, latestJob: try? db.latestJob(id),
            speakers: Dictionary(uniqueKeysWithValues: speakerRows.map { ($0.idx, $0.name) }),
            bookmarks: (try? db.bookmarks(id)) ?? [], corrections: (try? db.corrections(id)) ?? [])
        loaded.loadSpeakers(speakerRows)
        loaded.loadDocuments((try? db.documents(id)) ?? [])
        loaded.screens = (try? db.screens(id)) ?? []
        loaded.micPauses = (try? db.micPauses(id)) ?? []
        loaded.speakerCandidates = (try? db.voiceprintCandidates(id)) ?? [:]
        loaded.cleanLines = TranscriptCleanup.stripEchoes((try? db.cleanLines(id)) ?? [:], segments: segments, names: loaded.speakers,
                                                          language: meeting.meetingLanguage)
        loaded.cleanFailure = ((try? db.lastJob(id, kind: .clean)) ?? nil).flatMap { $0.status == .failed ? ($0.error ?? "") : nil }
        // 「我」（R80）：连到有 enroll 声纹的那个人的说话者，头像加一圈青瓷绿（design §58.2）
        if let me = (try? db.enrollment()) ?? nil { loaded.selfIdx = speakerRows.first { $0.personId == me.personId }?.idx }
        loaded.speakerUndoLabel = try? db.speakerUndoLabel(id)
        loaded.audioInCloud = !meeting.hasAudio && (try? db.audioInCloud(id)) == true
        if let until = try? db.transcribedUntil(id), let duration = meeting.durationSeconds, Double(duration) - until >= 60 {
            loaded.untranscribedMinutes = Int(((Double(duration) - until) / 60).rounded())
        }
        loaded.buildIndexes()
        loaded.revisingQuestions = (try? db.revisingQuestions(id)) ?? []
        loaded.linkReviewItems()
        // 记录变了（整理完、改用某一版、编辑）：回到目前的版本（R115.6）
        if viewingNotes != nil, previous?.id != meeting.id || detail?.notes != loaded.notes { viewingNotes = nil }
        // 没变就不设：整份重读常常只是别场的工作换了阶段，设了这一场的每个标签页都要重算
        if detail != loaded { detail = loaded }
        syncReviewDraft()
        if previous?.id != meeting.id { refreshReminderStatus() }
        if forceAudio || previous?.id != meeting.id || previous?.audioFile != meeting.audioFile {
            if meeting.hasAudio { player.load(meeting.audioURL, mixChannels: meeting.channels == "both") } else { player.unload() }
        }
    }

    /// 列表上的会议：文件夹、筛选（垃圾桶不筛选）、排序（R97、design §71）
    var filteredMeetings: [MeetingRow] {
        var source = showTrash ? trash : meetings
        if listShowsOthersOnly { source = source.filter { $0.meeting.folderId == nil } }
        // 看某个文件夹：包含所有子文件夹的会议（R153.3）
        if !showTrash, let folderFilter {
            let scope = folderScope(folderFilter)
            source = source.filter { $0.meeting.folderId.map(scope.contains) == true }
        }
        if !showTrash, meetingFilter.isActive { source = source.filter { matches($0, meetingFilter) } }
        let keyword = filter.trimmingCharacters(in: .whitespaces)
        if !keyword.isEmpty { source = source.filter { $0.meeting.displayTitle.localizedCaseInsensitiveContains(keyword) } }
        return sorted(source)
    }

    func status(_ row: MeetingRow) -> MeetingStatus {
        if row.meeting.source == "prepared" { return .prepared }
        return status(meetingId: row.id, latestJob: row.latestJob, reviewCount: row.reviewCount)
    }

    func status(meetingId: Int64, latestJob: Job?, reviewCount: Int) -> MeetingStatus {
        if recorder.meetingId == meetingId { return .recording }
        if let running = runner.runningJob(for: meetingId) {
            // 从网址导入的下载同转录显示进度（「下载中 45%」，design §131.5）
            return [.transcribe, .download].contains(running.job.kind) ? .transcribing(running.shownProgress, running.stage) : .summarizing
        }
        if let job = latestJob {
            switch job.status {
            case .queued, .running: return .queued
            case .failed: return .failed(job.kind, job.error ?? "")
            case .cancelled where job.kind == .transcribe || job.kind == .download: return .cancelled
            default: break
            }
        }
        return reviewCount > 0 ? .review(reviewCount) : .done
    }

    var detailStatus: MeetingStatus? {
        guard let detail else { return nil }
        if detail.meeting.source == "prepared" { return .prepared }
        return status(meetingId: detail.meeting.id!, latestJob: detail.latestJob, reviewCount: detail.reviewCount)
    }

    func refreshEnvironment() {
        models.refresh()
        environment = EnvironmentStatus.check(models: models)
        // 登录、退出登录、换账号之后：云端记录的状态重算，打开着就马上同步一次
        CloudRecords.server.accountChanged()
        // 动态的公告：拿新的服务器的、拿掉原本那台的（design §123.2）
        ActivityLog.shared.accountChanged()
    }

    // MARK: 编辑中的草稿（design §21.15、R20.6）：会议内容，存在数据库，不放 UserDefaults

    func drafts(_ meetingId: Int64) -> [String: String] { (try? db.drafts(meetingId)) ?? [:] }

    func latestDraft(_ meetingId: Int64, prefix: String) -> (key: String, text: String)? {
        try? db.latestDraft(meetingId, prefix: prefix)
    }

    func saveDraft(_ meetingId: Int64, key: String, text: String) {
        do { try db.setDraft(meetingId, key: key, text: text) } catch { log.error("save draft failed: \(error.localizedDescription)") }
    }

    func deleteDrafts(_ meetingId: Int64, prefix: String) {
        try? db.deleteDrafts(meetingId, prefix: prefix)
    }

    #if DEBUG
    /// shiyinctl editsegment：等于点那一段开始编辑（逐字稿标签页看到就开始）
    var debugEditSegment: Int64?
    /// shiyinctl settingsaction：等于在设置的整理工具页按「选择」（pickmodel）或粘贴 key 按「保存 key」（savekey）
    var debugSettingsAction: [String]?
    #endif

    /// 卷到这一段并暂时加底色。先清掉再设，同一段点第二次也会卷过去；几秒后拿掉底色，不要一直留着
    func flashSegment(_ id: Int64) {
        highlightSegment = nil
        Task { @MainActor in
            highlightSegment = id
            try? await Task.sleep(for: .seconds(6))
            if highlightSegment == id { highlightSegment = nil }
        }
    }

    // MARK: 对会议提问的状态（design §21.8；流程在 Asking.swift）

    /// 正在问哪里：一场会议或所有会议
    var asking: AskTarget?
    /// 问所有会议问到哪一步（R133.2、design §107）：想要找什么、找到几场正在回答
    var askPhase: AskPhase?
    /// 目前会议的问答记录、问所有会议的问答记录
    var meetingQuestions: [QuestionRecord] = []
    var allQuestions: [QuestionRecord] = []
    @ObservationIgnored var askTask: Task<Void, Never>?
    @ObservationIgnored var askProcess: Subprocess?
    /// 正在回答的那一题和一半的回答（design §136.4）：只有正在回答的那一块读它，出字时清单、录音画面不重排
    let askStream = AskStream()
    /// 正在进行的这一次提问（停止时怎么存）
    @ObservationIgnored var askRun: AskRun?
    /// 回答失败的那一题（R161.4）：留在画面上、可以重试；不存进问答记录
    var askFailure: AskFailure?
    /// 还没出字就停止的那一题（R161.3）：输入框看到是自己的就把问题放回去
    var askRestore: AskRestore?
    #if DEBUG
    /// -debugCaptureClipboard YES 时拷贝不写进剪贴板，存在这里（design §136.7；DEBUG 的拷贝会盖掉用户的剪贴板）
    @ObservationIgnored var debugClipboard: String?
    #endif
    /// 录音中提问（design §129、R154）：这场录音中问过的问答（录音开始、回答回来时才变，录音画面的提问区只看这个）
    var liveQuestions: [QuestionRecord] = []
    /// 录音画面右栏目前的标签页（我的笔记｜提问）：跟着这场录音，录音开始时回到笔记
    var recordingSideTab: RecordingSideTab = .notes
    /// 点了录音中回答的出处：实时逐字稿卷到的那一句、亮一下的那一句（点的时候才变）
    var liveJump: LiveJump?
    var liveHighlight: UUID?

    // MARK: 认识的人（设置页，design §21.4）

    var people: [PersonSummary] = []
    /// 侧栏是会议还是人物、选了哪个人、人物列表（design §60.2）。不记在设置：每次打开拾音都从会议开始
    var sidebarMode: SidebarMode = .meetings
    var selectedPerson: Int64?
    var peopleOverview: [PersonOverview] = []
    /// 每一种东西都能直接改、删（R100、design §74）：正在就地改的那一条记录
    var editingNoteItem: NoteItemRef?

    func reloadPeople() {
        people = (try? db.peopleSummaries()) ?? []
        reloadPeopleOverview()
    }

    func renamePerson(_ id: Int64, to name: String) {
        perform { try db.renamePerson(id, to: name) }
        reloadPeople()
    }

    func deletePerson(_ id: Int64) {
        perform { try db.deletePerson(id) }
        reloadPeople()
    }

    func deleteAllPeople() {
        perform { try db.deleteAllPeople() }
        reloadPeople()
    }

    func updateUserNotes(_ text: String) {
        guard let id = selection ?? recorder.meetingId else { return }
        perform { try db.updateUserNotes(id, text) }
    }

    /// 笔记编辑器存档（design §20.4）：画面上是同一场会议时只更新它的笔记，不整份重新读取。
    /// 编辑器切标签页后重新出现时，读到的就是刚存的内容，不会用旧的盖回去
    func saveUserNotes(_ id: Int64, _ text: String) {
        do {
            try db.updateUserNotes(id, text)
            if detail?.meeting.id == id { detail?.meeting.userNotes = text }
        } catch {
            log.error("save user notes failed: \(error.localizedDescription)")
        }
    }

    func addBookmark(at time: Double, meetingId: Int64? = nil, label: String = "") {
        guard let id = meetingId ?? selection else { return }
        perform(.detail([.bookmarks])) { try db.addBookmark(id, time: time, label: label) }
    }

    func deleteBookmark(_ id: Int64) {
        perform(.detail([.bookmarks])) { try db.deleteBookmark(id) }
    }

    func replace(find: String, with replacement: String, addToGlossary: Bool) -> ReplaceResult? {
        guard let id = selection, !find.isEmpty, find != replacement else { return nil }
        var result: ReplaceResult?
        perform {
            result = try db.replace(id, find: find, with: replacement)
            if addToGlossary { try db.addTerm(replacement) }
        }
        return result
    }

    func addTerm(_ term: String) { perform { try db.addTerm(term) } }
    func dismissGlossarySuggestion(_ term: String) { perform { try db.dismissGlossarySuggestion(term) } }
    func deleteTerm(_ id: Int64) { perform { try db.deleteTerm(id) } }

    /// 添加词汇（R94.1）：一次粘贴好几个时用换行、逗号、顿号、分号分开，已经有的跳过。
    /// 看着某一组时新加的和已经有的都放进这一组（R126.4）
    func addTerms(_ text: String, group: Int64? = nil) {
        let terms = GlossaryInput.split(text)
        guard !terms.isEmpty else { return }
        var added = 0
        guard perform(.all, { added = try db.addTerms(terms, group: group) }) else { return }
        if let group, let name = glossaryGroupName(group) {
            noticeMessage = added == terms.count ? String(localized: "已加入 \(added) 个词汇到「\(name)」")
                : String(localized: "已把 \(terms.count) 个词汇放进「\(name)」，其中 \(added) 个是新加的")
        } else if terms.count == 1 && added == 0 {
            noticeMessage = String(localized: "「\(terms[0])」已经在词汇表里了")
        } else if terms.count > 1 {
            noticeMessage = added == terms.count ? String(localized: "已加入 \(added) 个词汇")
                : String(localized: "已加入 \(added) 个词汇，\(terms.count - added) 个已经有了")
        }
    }

    // MARK: 词汇表的群组（design §100.3、R126）

    enum GlossaryFilter: Hashable { case all, ungrouped, group(Int64) }

    func glossaryGroupName(_ id: Int64) -> String? { glossaryGroups.first { $0.id == id }?.name }

    @discardableResult
    func createGlossaryGroup(_ name: String, terms: [Int64] = []) -> Int64? {
        var id: Int64?
        perform {
            id = try db.createGlossaryGroup(name)
            if let id, !terms.isEmpty { try db.setGroup(id, terms: terms, on: true) }
        }
        return id
    }

    /// 改成已经有的名字时合并过去；看着这一组时改看留下的那一组
    @discardableResult
    func renameGlossaryGroup(_ id: Int64, to name: String) -> Int64 {
        var kept = id
        perform { kept = try db.renameGlossaryGroup(id, to: name) }
        if glossaryFilter == .group(id) { glossaryFilter = .group(kept) }
        return kept
    }

    func deleteGlossaryGroup(_ id: Int64) {
        perform { try db.deleteGlossaryGroup(id) }
        if glossaryFilter == .group(id) { glossaryFilter = .all }
    }

    func setGroup(_ id: Int64, terms: [Int64], on: Bool) { perform { try db.setGroup(id, terms: terms, on: on) } }

    /// 词汇表导出成文字档（R117.1、design §91）：只有自己的词，顺序同画面；看着某一组时只有那一组（R126.4）
    func exportGlossary(to url: URL, terms: [GlossaryTerm]? = nil) {
        let terms = (terms ?? glossary).map(\.term)
        do {
            try GlossaryFile.export(terms).write(to: url, atomically: true, encoding: .utf8)
            noticeMessage = String(localized: "已导出 \(terms.count) 个词汇")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 从文字档导入词汇（R117.2、R117.3）：一律合并，已经有的跳过，不删原本的；看着某一组时都放进这一组（R126.4）
    func importGlossary(from url: URL, group: Int64? = nil) {
        let data: Data
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= GlossaryFile.maxBytes else {
                errorMessage = String(localized: "文件太大：词汇表的文字档通常只有几 KB")
                return
            }
            data = try Data(contentsOf: url)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard let text = GlossaryFile.decode(data) else {
            errorMessage = String(localized: "读不懂这个文件的文字编码，请另存成 UTF-8 的文字档再导入")
            return
        }
        let terms = GlossaryFile.terms(fromFile: text)
        guard !terms.isEmpty else {
            errorMessage = String(localized: "文件里没有词汇")
            return
        }
        var added = 0
        guard perform(.all, { added = try db.addTerms(terms, group: group) }) else { return }
        if let group, let name = glossaryGroupName(group) {
            noticeMessage = added == terms.count ? String(localized: "已从文件加入 \(added) 个词汇到「\(name)」")
                : String(localized: "已从文件把 \(terms.count) 个词汇放进「\(name)」，其中 \(added) 个是新加的")
            return
        }
        noticeMessage = added == 0 ? String(localized: "文件里的 \(terms.count) 个词汇都已经在词汇表里了")
            : added == terms.count ? String(localized: "已从文件加入 \(added) 个词汇")
            : String(localized: "已从文件加入 \(added) 个词汇，\(terms.count - added) 个已经有了")
    }

    func deleteTerms(_ ids: [Int64]) { perform { try db.deleteTerms(ids) } }

    func saveTemplate(_ template: TemplateRecord) { perform { try db.saveTemplate(template) } }
    func deleteTemplate(_ id: String) { perform { try db.deleteTemplate(id) } }

    // MARK: 搜索（R9.1）

    func openSearchHit(_ hit: SearchHit) {
        showTrash = false
        selection = hit.meetingId
        switch hit.kind {
        case .segment:
            tab = .transcript
            flashSegment(hit.ref)
            if let segment = detail?.segments.first(where: { $0.id == hit.ref }) { player.seek(to: segment.start, play: false) }
        case .notes, .title: tab = .summary
        case .userNotes: tab = .transcript; userNotesExpanded = true
        case .screen:
            // 会议中的画面（design §83.1）：逐字稿卷到那张、跳到那个时间
            tab = .transcript
            flashScreen(hit.ref)
            if let screen = detail?.screens.first(where: { $0.id == hit.ref }), let at = screen.at { player.seek(to: at, play: false) }
        }
    }

    // MARK: 第二版留下的文件（R10.5）

    /// 重建搜索索引（设置「高级」）：整张表重写，逐字稿多了要好几秒，在背景做
    func rebuildSearchIndex() {
        guard !rebuildingSearch else { return }
        rebuildingSearch = true
        let db = self.db
        Task {
            defer { rebuildingSearch = false }
            do {
                try await Task.detached(priority: .userInitiated) { try db.rebuildSearchIndex() }.value
                noticeMessage = String(localized: "搜索索引已重建")
            } catch {
                errorMessage = error.localizedDescription
                log.error("rebuild search index failed: \(error.logSummary, privacy: .public)")
            }
        }
    }

    func deleteLegacyItems() {
        for url in Paths.legacyItems { try? FileManager.default.removeItem(at: url) }
        legacyBytes = 0
        noticeMessage = String(localized: "已删除第二版的 Python 环境和旧模型")
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: 内部

    /// 操作完要重读什么（design §21.12）：全部（会议列表和目前的会议），或只重读目前这场会议的某几样
    enum ReloadScope {
        case all
        case detail(DetailParts)
        /// 只重读改到的这几段（长会议整份重读要几十毫秒），以及其他几样
        case segments([Int64], DetailParts = [])
    }

    struct DetailParts: OptionSet {
        let rawValue: Int
        static let speakers = DetailParts(rawValue: 1 << 0)
        static let bookmarks = DetailParts(rawValue: 1 << 1)
        static let segments = DetailParts(rawValue: 1 << 2)
        static let corrections = DetailParts(rawValue: 1 << 3)
        static let meeting = DetailParts(rawValue: 1 << 4)   // 会议本身、会议记录、版本数
        static let documents = DetailParts(rawValue: 1 << 5)
    }

    /// 做一件会改资料的事、重读画面。失败时显示错误、回传 false：后面要显示「已经…」、改选中的调用端先看结果，
    /// 不然写不进去（磁盘满了）时会同时跳出错误和成功的消息
    @discardableResult
    func perform(_ scope: ReloadScope = .all, _ work: () throws -> Void) -> Bool {
        #if DEBUG
        let started = Date()
        defer { DebugMetrics.recordPerform(Date().timeIntervalSince(started) * 1000) }
        #endif
        var succeeded = true
        do { try work() } catch {
            succeeded = false
            errorMessage = error.localizedDescription
            log.error("perform failed: \(error.logSummary, privacy: .public)")
        }
        switch scope {
        case .all: reload()
        case .detail(let parts): reloadDetail(parts)
        case .segments(let ids, let parts): reloadDetail(parts, segmentIds: ids)
        }
        return succeeded
    }

    /// 只重读目前这场会议的某几样（segmentIds：只换掉这几段）；目前没有显示这场会议时整个重读
    func reloadDetail(_ parts: DetailParts, segmentIds: [Int64] = []) {
        guard let id = selection, var updated = detail, updated.meeting.id == id else { return reloadDetail() }
        if !segmentIds.isEmpty, let fresh = try? db.segments(ids: segmentIds) {
            let index = Dictionary(updated.segments.enumerated().compactMap { i, s in s.id.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
            for segment in fresh { if let id = segment.id, let i = index[id] { updated.segments[i] = segment } }
            // 改了文字的句子，精简版被触发器删掉了（R96）：拿掉画面上的那几句，回到原文
            if !updated.cleanLines.isEmpty { segmentIds.forEach { updated.cleanLines[$0] = nil } }
        }
        #if DEBUG
        DebugMetrics.bump("reloadDetailParts")
        #endif
        if parts.contains(.speakers) {
            updated.loadSpeakers((try? db.speakers(id)) ?? [])
            updated.speakerCandidates = (try? db.voiceprintCandidates(id)) ?? [:]
            updated.speakerUndoLabel = try? db.speakerUndoLabel(id)
        }
        if parts.contains(.bookmarks) { updated.bookmarks = (try? db.bookmarks(id)) ?? [] }
        if parts.contains(.segments) {
            updated.segments = (try? db.segments(id)) ?? []
            updated.cleanLines = TranscriptCleanup.stripEchoes((try? db.cleanLines(id)) ?? [:], segments: updated.segments, names: updated.speakers,
                                                               language: updated.meeting.meetingLanguage)
        }
        if parts.contains(.corrections) { updated.corrections = (try? db.corrections(id)) ?? [] }
        if parts.contains(.documents) {
            updated.loadDocuments((try? db.documents(id)) ?? [])
            updated.screens = (try? db.screens(id)) ?? []
        }
        if parts.contains(.meeting), let meeting = try? db.meeting(id) {
            updated.meeting = meeting
            updated.notes = meeting.decodedNotes
            updated.versionCount = (try? db.versionCount(id)) ?? 0
            updated.linkReviewItems()
        }
        if !parts.isDisjoint(with: [.segments, .corrections]) || !segmentIds.isEmpty { updated.buildIndexes() }
        detail = updated
        syncReviewDraft()
        // 侧栏那一列的「待确认 N 题」算了说话者的建议和记录的题目（R33.3），人物的清单看说话者的名字：这两样变了要跟着换，
        // 不然套用、略过建议或改名之后，侧栏的题数、「有待确认」的筛选、人物都停在旧的，要等别的操作整份重读
        if !parts.isDisjoint(with: [.speakers, .meeting]) { refreshRow(id) }
        if parts.contains(.speakers) { reloadPeopleOverview() }
    }

    /// 重查清单上的一列换掉（值真的变了才设）
    private func refreshRow(_ id: Int64) {
        guard let row = try? db.meetingRow(id) else { return }
        if let i = meetings.firstIndex(where: { $0.id == id }) {
            if meetings[i] != row { meetings[i] = row }
        } else if let i = trash.firstIndex(where: { $0.id == id }), trash[i] != row {
            trash[i] = row
        }
    }

    /// 待确认的回答跟着目前的会议（design §31.2）：换会议就换一份（旧的先存），题目或说话者的建议变了就同步
    private func syncReviewDraft() {
        guard let detail, let id = detail.meeting.id else {
            reviewDraft?.flush()
            reviewDraft = nil
            return
        }
        if reviewDraft?.meetingId != id {
            reviewDraft?.flush()
            reviewDraft = ReviewDraft(meetingId: id, model: self)
        }
        reviewDraft?.sync(items: detail.notes?.reviewItems ?? [], suggestions: detail.speakerSuggestions)
    }

    /// 送出待确认的回答（待确认标签页和就地回答共用，R41.2）：先送整理工具要处理的题目（题目文字可能有说话者的名字，
    /// 改名后会变），失败时全部留着；再处理说话者的题目（design §27）
    func submitReviewDraft(only indexes: Set<Int>? = nil) {
        guard let draft = reviewDraft, detail?.meeting.id == draft.meetingId else { return }
        if let indexes {
            // 卡片只送这一条对到的题目（R41.2），说话者题目不算，其他题目的回答留着
            let answers = draft.answers.filter { indexes.contains($0.key) }
            let dismissed = draft.dismissed.intersection(indexes)
            guard !answers.isEmpty || !dismissed.isEmpty, submitReview(answers: answers, dismissed: dismissed) else { return }
            draft.clear(indexes: indexes)
            return
        }
        if draft.answeredCount > 0 || !draft.dismissed.isEmpty {
            guard submitReview(answers: draft.answers, dismissed: draft.dismissed) else { return }
        }
        answerSpeakerQuestions(draft.speakerAnswers, skipped: draft.speakerSkipped)
        draft.clear()
    }

    private func jobFinished(_ job: Job, error: Error?) {
        // 重新转录完：上次检查、重新识别的结果已经不是这份逐字稿的了
        if job.kind == .transcribe, helperResult?.meetingId == job.meetingId { helperResult = nil }
        // 用了云端的方案（转录的分钟、整理的次数）：设置页的用量跟着更新（design §109.3）
        if EnterpriseServer.shared.kind == .cloud { Task { await EnterpriseServer.shared.refreshCloudAccount(force: true) } }
        guard let meeting = try? db.meeting(job.meetingId) else { return }
        notifier.jobFinished(job, meeting: meeting, error: error)
    }
}

extension AppModel {
    /// 登录企业服务器后默认转录、整理都用它（R49.3）：设置页的登录、加入链接共用
    /// 转录改用服务器（公司或云端）、改回这台电脑（R136.6）：改用服务器前记住原本的本机引擎，改回时用它。
    /// 引导、弹窗的「转录」菜单和设置页的开关共用
    func setServerTranscription(_ on: Bool) {
        let defaults = UserDefaults.standard
        let engine = defaults.string(forKey: AppSettings.transcriptionEngineKey) ?? "breeze"
        if on {
            if engine != "server" { defaults.set(engine, forKey: "accountLocalEngine") }  // l10n-skip
            defaults.set("server", forKey: AppSettings.transcriptionEngineKey)
        } else {
            let local = defaults.string(forKey: "accountLocalEngine") ?? "breeze"  // l10n-skip
            defaults.set(local == "server" ? "breeze" : local, forKey: AppSettings.transcriptionEngineKey)
        }
        runner.wake()
        refreshEnvironment()
    }

    func applyEnterpriseDefaults(llm: Bool) {
        // 记住登录前的设置：取消「用企业服务器转录／整理」时改回去（ServerUseToggles）
        let defaults = UserDefaults.standard
        if let engine = defaults.string(forKey: AppSettings.transcriptionEngineKey), engine != "server" { defaults.set(engine, forKey: "accountLocalEngine") }
        if llm, let provider = defaults.string(forKey: AppSettings.providerKey), provider != LLMProvider.enterprise.rawValue {
            defaults.set(provider, forKey: "accountPreviousProvider")
        }
        // 公司关掉服务器转录时转录留在这台电脑（R50.9）
        if EnterpriseServer.shared.transcribes { defaults.set("server", forKey: AppSettings.transcriptionEngineKey) }
        if llm { defaults.set(LLMProvider.enterprise.rawValue, forKey: AppSettings.providerKey) }
        runner.wake()
        refreshEnvironment()
        NotificationCenter.default.post(name: .summarizerStateChanged, object: nil)
    }

    /// 旧用户更新后跳一次「账号」弹窗（R136.4、R136.8、design §109.3）：完成过引导、没登录、不在录音，而且还没跳过
    /// （或跳的时候云端还没开放、现在开放了，再跳一次）；已经登录公司服务器的人直接记成跳过了。打开时就记，当掉也不会一直跳
    func promptAccountIfNeeded() {
        let defaults = UserDefaults.standard
        let shown = defaults.bool(forKey: AppSettings.accountPromptShownKey)
        let sawCloud = defaults.bool(forKey: AppSettings.accountPromptCloudKey)
        guard defaults.bool(forKey: "hasCompletedOnboarding"), !shown || (!sawCloud && CloudService.isAvailable) else { return }
        if EnterpriseServer.shared.kind != .none { Self.markAccountPrompt(); return }
        guard !recorder.isRecording, !showAccountSheet else { return }
        Self.markAccountPrompt()
        Task { @MainActor in
            // 主窗口先出来
            try? await Task.sleep(for: .seconds(1))
            guard !self.recorder.isRecording else { defaults.set(false, forKey: AppSettings.accountPromptShownKey); return }
            self.showAccountSheet = true
        }
    }

    /// 账号那一步看过了（旧用户的弹窗、走完引导）：记下当时云端开放了没，开放后没看过的再跳一次（R136.8）
    static func markAccountPrompt() {
        UserDefaults.standard.set(true, forKey: AppSettings.accountPromptShownKey)
        UserDefaults.standard.set(CloudService.isAvailable, forKey: AppSettings.accountPromptCloudKey)
    }

    /// 「升级方案…」（R136.5、R136.7）：云端给的方案页；还没拿到账号资料时用云端网址的 /pricing
    func openCloudPricing() {
        let server = EnterpriseServer.shared
        NSWorkspace.shared.open(server.cloudAccount?.pricingURL ?? (server.savedURL ?? CloudService.url).appending(path: "pricing"))
    }

    /// 「管理账号…」：云端的账号页（名字、密码、两步骤验证、付款、删除账号）
    func openCloudAccountPage() {
        let server = EnterpriseServer.shared
        NSWorkspace.shared.open(server.cloudAccount?.accountURL ?? (server.savedURL ?? CloudService.url).appending(path: "account"))
    }

    func refreshSummarizerProblem() {
        summarizerRefreshedAt = Date()
        let problem = AppSettings.summarizerProblem
        if problem != summarizerProblem { summarizerProblem = problem }
    }

    /// UserDefaults 有任何一个键写入（design §118.3）：整理工具「准备好了没」可能要重算，但这个通知连窗口位置、侧栏展开、
    /// 使用统计的写入都会来，每次都去查钥匙串、找 CLI 太多。单独的一次马上算（设置页改了要立刻反应），
    /// 0.3 秒内接着来的合成最后一次
    private func settingsChanged() {
        let wait = 0.3 - Date().timeIntervalSince(summarizerRefreshedAt)
        if wait <= 0 { return refreshSummarizerProblem() }
        guard !summarizerRefreshPending else { return }
        summarizerRefreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.summarizerRefreshPending = false
            self?.refreshSummarizerProblem()
        }
    }
}

extension Notification.Name {
    /// 拾音要结束了：画面上还开着的编辑器马上存草稿（design §21.15）
    static let flushDrafts = Notification.Name("com.weiwei.shiyin.flushDrafts")
    /// 整理工具的登录状态、key、暂停变了（design §34.1）
    static let summarizerStateChanged = Notification.Name("com.weiwei.shiyin.summarizerStateChanged")
}
