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
        case .failed(let kind, _): return kind == .transcribe ? String(localized: "转录失败") : String(localized: "整理失败")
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

    /// 这一条记录对到几题待确认
    func reviewCount(_ ref: NoteItemRef) -> Int { reviewLinks[ref]?.count ?? 0 }

    /// 画面上的题号：跳过修正中的题目，待确认条和卡片一致
    func reviewNumber(_ index: Int) -> Int { index + 1 - revisingReviewItems.filter { $0 < index }.count }

    /// 会议记录或最新的工作换了就重算（加载时、记录更新时）
    mutating func linkReviewItems() {
        revisingReviewItems = []
        if let job = latestJob, job.kind == .revise, job.status == .queued || job.status == .running, let items = notes?.reviewItems,
           let payload = try? JSONDecoder().decode(RevisePayload.self, from: Data((job.payload ?? "{}").utf8)) {
            let asked = Set(payload.answers.map(\.question))
            revisingReviewItems = Set(items.indices.filter { asked.contains(items[$0].question) })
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
    func segmentId(at time: Double) -> Int64? {
        var low = 0, high = timelineStarts.count
        while low < high {
            let mid = (low + high) / 2
            if timelineStarts[mid] <= time + 0.05 { low = mid + 1 } else { high = mid }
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
    var meetings: [MeetingRow] = []
    var trash: [MeetingRow] = []
    var showTrash = false { didSet { if oldValue != showTrash { selectedMeetings = [] } } }
    var selection: Int64? {
        didSet {
            // 程序换到多选以外的会议（还原、录音停止后跳到那场）时，多选换成那一场
            if selectedMeetings.count > 1, selection.map({ !selectedMeetings.contains($0) }) ?? true { selectedMeetings = [] }
            if oldValue != selection {
                // 选了会议就不是看「与我分享」的预览（design §99.4）
                if selection != nil { selectedShared = nil }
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
    /// 要删除的画面（确认弹窗）、要改时间的画面（弹窗）
    var confirmDeleteScreen: Int64?
    /// 词汇页（R138、design §110）：删除好几个词、删除群组的确认
    var confirmDeleteTerms: [Int64]?
    var confirmDeleteGlossaryGroup: Int64?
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
    var meetingPeople: [Int64: Set<Int64>] = [:]
    /// 侧栏目前只看的文件夹（id，R118）；nil 是所有会议（R9.2）
    var folderFilter: Int64? {
        didSet { if oldValue != folderFilter { selectedMeetings = [] } }
    }
    /// 文件夹的自动加入条件（R98、design §72）；正在编辑哪个文件夹的条件
    var folderRules: [FolderRule] = []
    /// 所有文件夹（R104：空的也在；R118：其他地方都记 id，名字问 folderName）
    var folderList: [Folder] = []
    var editingFolderRule: Int64?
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
    /// 「从链接导入」的弹窗（R135）：不是 nil 时打开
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

    var searchQuery = "" { didSet { runSearch() } }
    var searchResults: [SearchHit] = []
    /// 搜索结果点进来时要高亮的逐字稿段落
    var highlightSegment: Int64?
    /// 逐字稿要进入拆成两句的模式（design §46.2）：右键菜单、DEBUG 的 splitmode 设，逐字稿标签页接手后清掉
    var splitRequest: Int64?
    /// 「从这里分成两场…」要确认的段落（R90、design §64）
    var splitMeetingRequest: Int64?
    /// 编辑会议的画面（R107、design §81.5）打开的那场
    var editingMeeting: Int64?
    /// 正在套用编辑、分成两场、还原的那场（录音接档要几秒）
    var applyingEdit: Int64?
    /// 「还原成编辑前的样子…」要确认的那场（R107.8）
    var confirmRestoreEdit: Int64?

    var pendingImport: [URL] = []
    var showImportSheet = false
    var showFileImporter = false
    var showExportSheet = false
    /// 重新识别说话者的小窗口（design §23.4）和它要处理的会议
    var showRediarizeSheet = false
    var rediarizeMeetingId: Int64?
    /// 导出对话框要导出的会议：打开时记下，对话框开着时选中的会议换了也不变（design §20.9、R18.9）
    var exportMeetingId: Int64?
    var confirmDelete = false
    /// 垃圾桶里「永久删除」要确认的会议（多选时是好几场，R88）
    var confirmPurge: [Int64]?
    /// 「清空垃圾桶…」的确认（R88.3）
    var confirmEmptyTrash = false
    /// 确认对话框要删的会议：按下 ⌘⌫ 时就决定，不然确认前选中的会议变了（例如录音停止后跳到那场）会删到别场
    var deleteTargets: [Int64] = []
    var queuedCount = 0
    /// 排队等转录的会议 id，照转录的顺序（design §96.2）
    var transcribeQueue: [Int64] = []
    var errorMessage: String?
    var noticeMessage: String?
    /// 目前这场会议的待办哪些在提醒事项里：item 键 → 完成了没（design §52.2）
    var reminderStatus: [String: Bool] = [:]
    var addingReminders = false
    /// 第二版留下的 Python 环境、mlx 模型（R10.5）
    var legacyBytes: Int64 = 0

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
        environment = EnvironmentStatus(items: [])
        coach.canAnalyze = { [weak self] id in
            self?.recorder.isRecording == true && self?.recorder.meetingId == id && self?.recorder.isPaused == false
        }
        coach.onChange = { [weak self] id in self?.reloadAssistance(id) }
        runner.onChange = { [weak self] in self?.reload() }
        runner.onFinished = { [weak self] job, error in self?.jobFinished(job, error: error) }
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
            switch result {
            case .success(let count):
                self.noticeMessage = String(localized: "已重新识别说话者：分出 \(count) 位。名字请再确认一下；会议记录要更新的话，请刷新会议记录。")
            case .failure(let error):
                if !(error is CancellationError) { self.errorMessage = String(localized: "重新识别说话者失败：\(error.localizedDescription)") }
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
    }

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        notifier.activate()
        // 与我分享（design §99.4）：启动、回到前景、每 15 分钟查一次
        startSharePolling()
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
        refreshSummarizerProblem()
        // 设置（整理工具、模型、网址）、key、登录状态、暂停变了就重算
        for name in [UserDefaults.didChangeNotification, .summarizerStateChanged] {
            summarizerObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppModel.shared.refreshSummarizerProblem() }
            })
        }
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
        legacyBytes = Paths.legacyItems.reduce(0) { $0 + Self.directorySize($1) }
        reload()
    }

    // MARK: 读取

    func reload() {
        #if DEBUG
        DebugMetrics.bump("reloadList")
        #endif
        do {
            meetings = try db.meetingRows()
            trash = try db.meetingRows(trash: true)
            glossary = try db.glossary()
            glossaryGroups = try db.glossaryGroups()
            glossaryMemberships = try db.glossaryMemberships()
            // 公司已经有的词不再建议（R53.3）
            glossarySuggestions = try db.glossarySuggestions().filter { !CompanyGlossary.contains($0.term) }
            templates = try db.templates()
            meetingPeople = try db.meetingPeople()
            folderRules = try db.folderRules()
            folderList = try db.folders()
            // 一次查完：排队中的数量、转录线的顺序（同 claimNext：priority 大的先，再照 id）
            let queued = try db.activeJobs().filter { $0.status == .queued }
            queuedCount = queued.count
            let queue = queued.filter { $0.kind == .transcribe }
                .sorted { $0.priority != $1.priority ? $0.priority > $1.priority : ($0.id ?? 0) < ($1.id ?? 0) }
                .map(\.meetingId)
            if queue != transcribeQueue { transcribeQueue = queue }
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

    // MARK: 文件夹（R9.2）

    /// 现有的文件夹（文件夹表里的每一个，R104 的空文件夹也在）和各自的场数（不含垃圾桶），依名称排序
    var folders: [(id: Int64, name: String, count: Int)] {
        let counts = Dictionary(grouping: meetings.compactMap(\.meeting.folderId), by: { $0 }).mapValues(\.count)
        return folderList.compactMap { f in f.id.map { (id: $0, name: f.name, count: counts[$0] ?? 0) } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 文件夹的名字（R118：只用来显示）；nil、找不到是空字符串
    func folderName(_ id: Int64?) -> String {
        guard let id else { return "" }
        return folderList.first { $0.id == id }?.name ?? ""
    }

    /// 新会议要放进的文件夹：正在看某个文件夹时就放那里
    var currentFolder: Int64? { importFolderOverride ?? (showTrash ? nil : folderFilter) }

    func moveToFolder(_ id: Int64, folderId: Int64?) { moveToFolder([id], folderId: folderId) }

    /// 建一个空的文件夹（R104，「文件夹」标题的「+」、⇧⌘N）；回传新文件夹的 id
    @discardableResult
    func createFolder(_ name: String) -> Int64? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !folders.contains(where: { $0.name == name }) else { return nil }
        var id: Int64?
        perform { id = try db.createFolder(name) }
        noticeMessage = String(localized: "已建立文件夹「\(name)」")
        return id
    }

    /// 「新文件夹…」建好后把会议移进去（R102）
    func moveToNewFolder(_ ids: [Int64], name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var id: Int64?
        perform { id = try db.createFolder(name) }
        if let id { moveToFolder(ids, folderId: id) }
    }

    /// 移到文件夹（R9.2）；folderId 是 nil 时移出文件夹。多选时一起移（R88），已经在那里的跳过
    func moveToFolder(_ ids: [Int64], folderId: Int64?) {
        let name = folderName(folderId)
        let targets = ids.filter { (try? db.meeting($0))?.folderId != folderId }
        if targets.isEmpty {
            if ids.count == 1 {
                noticeMessage = name.isEmpty ? String(localized: "这场会议没有在任何文件夹里") : String(localized: "这场会议已经在「\(name)」")
            } else {
                noticeMessage = name.isEmpty ? String(localized: "这些会议都没有在文件夹里") : String(localized: "这些会议都已经在「\(name)」")
            }
            return
        }
        perform { try db.setFolder(targets, folderId: folderId) }
        if targets.count == 1 {
            noticeMessage = name.isEmpty ? String(localized: "已移出文件夹") : String(localized: "已移到「\(name)」")
        } else {
            noticeMessage = name.isEmpty ? String(localized: "已把 \(targets.count) 场会议移出文件夹") : String(localized: "已把 \(targets.count) 场会议移到「\(name)」")
        }
    }

    /// 这几场会议所在的文件夹：都一样时是 `.same(文件夹 id，nil 是都不在文件夹)`，不一样时是 `.mixed`
    func commonFolder(_ ids: [Int64]) -> CommonFolder {
        let folders = Set((showTrash ? trash : meetings).filter { ids.contains($0.id) }.map(\.meeting.folderId))
        return folders.count == 1 ? .same(folders.first!) : .mixed
    }

    /// 重命名（R118：只改文件夹那一笔）；改成已经有的名字时合并进那一个（design §92.2）
    func renameFolder(_ id: Int64, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != folderName(id) else { return }
        let wasFiltering = folderFilter == id
        var kept = id
        perform { kept = try db.renameFolder(id, to: name) }
        guard kept != id else { return }
        // 合并：看的是原本那个时换成留下的那个；侧栏拿掉原本那个（留下的那个照旧的位置）
        if wasFiltering { folderFilter = kept }
        setRow(Self.folderKey(id), expanded: false)
        sidebarOrder.removeAll { $0 == Self.folderKey(id) }
    }

    /// 删除文件夹：会议留着，移回「不在文件夹」，条件一起删
    func deleteFolder(_ id: Int64) {
        perform { try db.deleteFolder(id) }
        if folderFilter == id { folderFilter = nil }
        setRow(Self.folderKey(id), expanded: false)
        sidebarOrder.removeAll { $0 == Self.folderKey(id) }
    }

    func reloadDetail(forceAudio: Bool = false) {
        #if DEBUG
        DebugMetrics.bump("reloadDetail")
        let started = Date()
        defer { DebugMetrics.time("reloadDetail", since: started) }
        #endif
        guard let id = selection, let meeting = try? db.meeting(id) else {
            detail = nil
            meetingAssistance = nil
            syncReviewDraft()
            player.unload()
            return
        }
        let previous = detail?.meeting
        reloadAssistance(id)
        let speakerRows = (try? db.speakers(id)) ?? []
        var loaded = MeetingDetail(
            meeting: meeting, segments: (try? db.segments(id)) ?? [], notes: meeting.decodedNotes,
            versionCount: (try? db.versionCount(id)) ?? 0, latestJob: try? db.latestJob(id),
            speakers: Dictionary(uniqueKeysWithValues: speakerRows.map { ($0.idx, $0.name) }),
            bookmarks: (try? db.bookmarks(id)) ?? [], corrections: (try? db.corrections(id)) ?? [])
        loaded.loadSpeakers(speakerRows)
        loaded.loadDocuments((try? db.documents(id)) ?? [])
        loaded.screens = (try? db.screens(id)) ?? []
        loaded.micPauses = (try? db.micPauses(id)) ?? []
        loaded.speakerCandidates = (try? db.voiceprintCandidates(id)) ?? [:]
        loaded.cleanLines = (try? db.cleanLines(id)) ?? [:]
        loaded.cleanFailure = ((try? db.lastJob(id, kind: .clean)) ?? nil).flatMap { $0.status == .failed ? ($0.error ?? "") : nil }
        // 「我」（R80）：连到有 enroll 声纹的那个人的说话者，头像加一圈青瓷绿（design §58.2）
        if let me = (try? db.enrollment()) ?? nil { loaded.selfIdx = speakerRows.first { $0.personId == me.personId }?.idx }
        loaded.speakerUndoLabel = try? db.speakerUndoLabel(id)
        if let until = try? db.transcribedUntil(id), let duration = meeting.durationSeconds, Double(duration) - until >= 60 {
            loaded.untranscribedMinutes = Int(((Double(duration) - until) / 60).rounded())
        }
        loaded.buildIndexes()
        loaded.linkReviewItems()
        // 记录变了（整理完、改用某一版、编辑）：回到目前的版本（R115.6）
        if viewingNotes != nil, previous?.id != meeting.id || detail?.notes != loaded.notes { viewingNotes = nil }
        detail = loaded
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
        if !showTrash, let folderFilter { source = source.filter { $0.meeting.folderId == folderFilter } }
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
            return running.job.kind == .transcribe ? .transcribing(running.progress, running.stage) : .summarizing
        }
        if let job = latestJob {
            switch job.status {
            case .queued, .running: return .queued
            case .failed: return .failed(job.kind, job.error ?? "")
            case .cancelled where job.kind == .transcribe: return .cancelled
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

    /// 用全域快捷键标记重点后，菜单列图标换成星号 1 秒（design §21.10）
    var bookmarkFlash = false

    /// ⌃⌥⌘B：在其他 app 里标记重点，有音效和菜单列图标的反馈
    func bookmarkFromHotKey() {
        guard recorder.isRecording, let id = recorder.meetingId else { return }
        addBookmark(at: recorder.elapsed, meetingId: id)
        NSSound(named: "Tink")?.play()
        bookmarkFlash = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            bookmarkFlash = false
        }
    }

    /// ⌃⌥⌘M（R116.6、design §90.1）：在别的 app 里暂停或继续录麦克风；只有一个音源时响一声错误提示
    func micFromHotKey() {
        guard recorder.isRecording else { return }
        guard recorder.canPauseMic else { NSSound.beep(); return }
        recorder.setMicPaused(!recorder.micPaused)
        NSSound(named: "Pop")?.play()
    }

    var menuBarSymbol: String {
        if bookmarkFlash { return "star.circle.fill" }
        if screenFlash { return "camera.circle.fill" }
        // 收音提醒还在时换成警示的样子（R42.2），按「知道了」或提示消失就换回来。
        // 图标同提示列（mic.badge.exclamationmark 不是系统有的 SF Symbol，4.1～4.8.1 菜单列在这时是空白的）
        if recorder.isRecording {
            if let hint = recorder.levelHint { return hint.symbol }
            if recorder.micHint != nil || recorder.idlePrompt { return "mic.badge.xmark" }
            // 麦克风暂停中（R116.6）：在别的 app 里也看得到
            return recorder.micPaused ? "mic.slash.circle.fill" : "record.circle.fill"
        }
        if runner.isBusy || queuedCount > 0 { return "waveform.circle.fill" }
        return "waveform"
    }

    /// 收音提醒第一次出现（R42.1、design §31.5）：拾音不是最前面的 app、或主窗口没开时送通知，点了打开录音中的会议。
    /// 每场每种最多一次由 Recorder 管；拾音在前面时只有录音画面和菜单列的提示
    private func levelHintAppeared(_ hint: Recorder.LevelHint) {
        // 录音岛打开时提醒在岛上，不另外送通知（design §57.2、R81.4）
        guard let id = recorder.meetingId, !mainWindowInFront, !RecordingIsland.isEnabled else { return }
        notifier.levelHint(recorder.text(for: hint), kind: hint.rawValue, meetingId: id)
    }

    /// 用蓝牙耳机的麦克风录现场会议（design §38.4、R58.3）：通知的规则同收音提醒
    private func micHintAppeared(_ hint: Recorder.MicHint) {
        guard let id = recorder.meetingId, !mainWindowInFront, !RecordingIsland.isEnabled else { return }
        notifier.levelHint(hint.text, kind: "bluetooth", meetingId: id)
    }

    private var mainWindowInFront: Bool {
        NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }
    }

    /// 换麦克风（design §38.2、§38.3、R58）：录音中就接着用新的这支录；没在录音时只改设置。提示让人知道选到了
    func switchMicrophone(_ uid: String) {
        let monitor = MicrophoneMonitor.shared
        recorder.switchMicrophone(uid: uid)
        let name = monitor.resolve(uid)?.name ?? ""
        if recorder.isRecording {
            noticeMessage = uid.isEmpty ? String(localized: "已改用系统默认的麦克风（\(name)），之后的录音也用系统默认")
                : String(localized: "已改用 \(name)，之后的录音也用这支")
        } else {
            noticeMessage = uid.isEmpty ? String(localized: "之后的录音用系统默认的麦克风（\(name)）")
                : String(localized: "之后的录音用 \(name)")
        }
    }

    func refreshEnvironment() {
        models.refresh()
        environment = EnvironmentStatus.check(models: models)
    }

    // MARK: 导入（R3）

    func requestImport(_ urls: [URL]) {
        // 文档加到选中中的会议（R61.1、R61.3）；其他照旧导入
        let documents = urls.filter(DocumentReader.isDroppedDocument)
        if !documents.isEmpty { addDroppedDocuments(documents) }
        let urls = urls.filter { !DocumentReader.isDroppedDocument($0) }
        guard !urls.isEmpty else { return }
        let packages = urls.filter { $0.pathExtension.lowercased() == "shiyin" }
        let transcripts = urls.filter { ["srt", "vtt", "txt"].contains($0.pathExtension.lowercased()) }
        let markdown = urls.filter { ["md", "markdown"].contains($0.pathExtension.lowercased()) }
        packages.forEach(importPackage)
        transcripts.forEach { importTranscript($0) }
        if !markdown.isEmpty { importMarkdownNotes(markdown) }
        let media = urls.filter(Self.isMedia)
        guard !media.isEmpty else {
            if packages.isEmpty && transcripts.isEmpty && markdown.isEmpty { errorMessage = String(localized: "只能导入录音、视频、逐字稿（srt、vtt、txt）、Markdown 或 .shiyin 档") }
            return
        }
        pendingImport = media
        showImportSheet = true
    }

    func confirmImport(_ options: ImportOptions) {
        let urls = pendingImport
        pendingImport = []
        showImportSheet = false
        var options = options
        if let folder = pendingImportFolder, options.folderId == nil { options.folderId = folder }
        pendingImportFolder = nil
        importFiles(urls, options: urls.count == 1 ? options : ImportOptions(participants: options.participants, templateId: options.templateId,
                                                                              folderId: options.folderId, language: options.language))
    }

    /// 从 Dock 或 Finder 导入：不跳对话框，直接用默认值
    func importDirectly(_ urls: [URL]) {
        let other = urls.filter { !Self.isMedia($0) }
        if !other.isEmpty { requestImport(other) }
        importFiles(urls.filter(Self.isMedia), options: ImportOptions())
        openMainWindow?()
    }

    /// 正在导入的文件数，侧边栏下方显示（design §21.13、R20.4）
    var importingCount = 0

    /// 复制文件在背景做，大文件（或从外接硬盘复制）时不卡住画面（design §21.13、R20.4）
    private func importFiles(_ urls: [URL], options: ImportOptions) {
        guard !urls.isEmpty else { return }
        var options = options
        if options.folderId == nil { options.folderId = currentFolder }
        let db = db
        importingCount += urls.count
        Task {
            var last: Meeting?
            var failures: [String] = []
            for url in urls {
                do {
                    last = try await Task.detached(priority: .userInitiated) { [options] in
                        try Importer.importFile(url, options: options, db: db)
                    }.value
                    runner.wake()
                    reload()
                } catch { failures.append(error.localizedDescription) }
                importingCount -= 1
            }
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
            if let last { showTrash = false; selection = last.id }
        }
    }

    static func isMedia(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType else {
            return ["m4a", "mp3", "wav", "aac", "flac", "mp4", "mov", "caf", "aiff", "aif", "m4v"].contains(url.pathExtension.lowercased())
        }
        return Importer.contentTypes.contains { type.conforms(to: $0) }
    }

    // MARK: 录音（R1、R2）

    func toggleRecording() {
        if recorder.isRecording { recorder.stop() } else { startRecording() }
    }

    func startRecording() {
        guard !recorder.isRecording else { return }
        MeetingPromptPanel.shared.close()
        RecordingIsland.shared.closePrompt()
        #if DEBUG
        // 启动参数 -debugRecordFile <音档>：开始录音改用模拟录音，验证时不要真的用用户的麦克风录（design §21.7）
        if let file = UserDefaults.standard.string(forKey: "debugRecordFile") {
            startSimulatedRecording(file: URL(fileURLWithPath: file), speed: 1, both: false)
            return
        }
        #endif
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let now = Date()
        do {
            let meeting: Meeting
            if var prepared = try selectedPreparedMeeting() {
                prepared.source = "recording"
                prepared.channels = AppSettings.recordSource
                prepared.meetingDate = DateText.string(now)
                try db.updateMeeting(prepared)
                meeting = prepared
            } else {
                meeting = try db.insertMeeting(Meeting(
                    meetingDate: DateText.string(now), sourceFilename: String(localized: "录音 \(formatter.string(from: now))"),
                    templateId: AppSettings.defaultTemplate, source: "recording", channels: AppSettings.recordSource,
                    folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                    audioExtension: nil)
            }
            recorder.start(meetingId: meeting.id!, language: meeting.meetingLanguage)
            reload()
            showTrash = false
            selection = meeting.id
            tab = .transcript
        } catch {
            errorMessage = String(localized: "没办法开始录音：\(error.localizedDescription)")
        }
    }

    /// 定时停止（design §84、R110）：从现在起几分钟后
    func setStopTimer(minutes: Int) {
        setStopTimer(Date().addingTimeInterval(TimeInterval(minutes * 60)))
    }

    /// 设置、取消（nil）定时停止；倒数中改了时间也收起倒数的提醒
    func setStopTimer(_ date: Date?) {
        recorder.setStopTimer(date)
        closeStopTimerPrompt()
    }

    /// 倒数中的「继续录」（R110.3）：取消定时，照常录下去
    func continueAfterStopTimer() { setStopTimer(nil) }

    /// 时间到了、开始倒数（R110.3、design §84）：分流同 showMeetingPrompt。录音岛打开时由岛倒数；
    /// 岛关掉时有通知权限用通知（带按钮），没有用右上角的小窗口（不倒数）
    private func showStopTimerPrompt() {
        guard let deadline = recorder.stopCountdown, let meetingId = recorder.meetingId else { return }
        let actions: [(id: String, title: String, action: () -> Void)] = [
            ("continue", String(localized: "继续录"), { [weak self] in self?.continueAfterStopTimer() }),
            ("stop", String(localized: "停止并转录"), { [weak self] in self?.recorder.stop() }),
        ]
        let countdown: (Int) -> String = { String(localized: "已到设置的时间，\($0) 秒后停止录音") }
        let seconds = Int(Recorder.stopCountdownSeconds)
        if RecordingIsland.isEnabled {
            RecordingIsland.shared.showPrompt(nil, actions: actions, message: countdown(seconds), deadline: deadline, countdown: countdown)
            return
        }
        Task {
            if await notifier.isAuthorized() {
                notifier.stopTimerPrompt(meetingId: meetingId, seconds: seconds)
            } else if recorder.stopCountdown != nil {
                MeetingPromptPanel.shared.show(nil, actions: actions, message: countdown(seconds))
            }
        }
    }

    /// 收起岛上、小窗口里定时停止的提醒（会议 app 的提醒不动）
    private func closeStopTimerPrompt() {
        if let prompt = RecordingIsland.shared.state.prompt, prompt.prompt == nil { RecordingIsland.shared.closePrompt() }
        if MeetingPromptPanel.shared.showsStopTimer { MeetingPromptPanel.shared.close() }
    }

    /// 「指定时间…」的弹窗（design §84）：从菜单列、「文件」菜单打开时先打开主窗口
    var showStopTimerSheet = false

    func openStopTimerSheet() {
        guard recorder.isRecording else { return }
        openMainWindow?()
        showStopTimerSheet = true
    }

    #if DEBUG
    /// 只在 DEBUG：用音频档模拟录音（shiyinctl record-sim）
    func startSimulatedRecording(file: URL, speed: Double, both: Bool, systemSilent: Bool = false, stereo: Bool = false, systemOnly: Bool = false) {
        guard !recorder.isRecording else { return }
        let meeting: Meeting
        do {
            if var prepared = try selectedPreparedMeeting() {
                prepared.source = "recording"
                prepared.channels = both ? "both" : systemOnly ? "system" : "mic"
                try db.updateMeeting(prepared)
                meeting = prepared
            } else {
                meeting = try db.insertMeeting(Meeting(
                    meetingDate: DateText.string(Date()), sourceFilename: String(localized: "模拟录音"), source: "recording",
                    channels: both ? "both" : systemOnly ? "system" : "mic", folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                    audioExtension: nil)
            }
        } catch { errorMessage = error.localizedDescription; return }
        recorder.startSimulated(meetingId: meeting.id!, file: file, speed: speed, both: both, systemSilent: systemSilent, stereo: stereo, systemOnly: systemOnly, language: meeting.meetingLanguage)
        reload()
        selection = meeting.id
    }
    #endif

    /// 录音结束：把录音档接到会议上并排转录（R2.5）
    private func recordingFinished(_ result: Recorder.Result) {
        coach.stop()
        MeetingPromptPanel.shared.close()   // 还开着的「要停止录音吗？」不用了
        closeStopTimerPrompt()   // 定时停止的倒数（按了停止、倒数完）
        GlobalHotKey.shared.setBookmarkEnabled(false)   // 不录音时不占用 ⌃⌥⌘B、⌃⌥⌘S、⌃⌥⌘T
        GlobalHotKey.shared.setScreenshotEnabled(false)
        GlobalHotKey.shared.setSubtitleEnabled(false)
        GlobalHotKey.shared.setMicEnabled(false)
        // 麦克风暂停的时段（R116.7）：逐字稿标示用
        if !result.micPauses.isEmpty { try? db.setMicPauses(result.meetingId, result.micPauses) }
        liveTranslator.stop()
        syncSubtitles()
        do {
            if let error = result.error {
                errorMessage = error
                UsageStats.shared.failed(.recording)
            }
            guard var meeting = try db.meeting(result.meetingId) else { return }
            // 只有文件本身确实几乎是空的（不到 0.5 秒的音频）才当作没录到东西；
            // 不能只看 duration，万一计算出错会把整场录音删掉
            let bytes = (result.file.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int }) ?? 0
            guard let file = result.file, bytes > 44 + Int(CaptureFormat.sampleRate) else {
                if let file = result.file { try? FileManager.default.removeItem(at: file) }
                try preservePreparationOrDelete(result.meetingId)
                reload()
                return
            }
            let destination = Paths.audioDir.appendingPathComponent("\(result.meetingId).wav")
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            let original = meeting
            do {
                meeting.audioFile = destination.lastPathComponent
                if result.duration > 0 { meeting.durationSeconds = Int(result.duration.rounded()) }
                try db.updateMeeting(meeting)
                // 没人说话太久而自动停止：只转录到最后说话后 15 秒（design §35.3、R48.3）
                let until = result.idleSince.map { $0 + 15 }.flatMap { $0 < result.duration ? $0 : nil }
                let payload = until.flatMap { try? JSONEncoder().encode(TranscribePayload(until: $0)) }.map { String(decoding: $0, as: UTF8.self) }
                try db.enqueue(result.meetingId, kind: .transcribe, payload: payload)
                if result.idleSince != nil { notifier.idleStopped(meetingId: result.meetingId, title: meeting.displayTitle) }
                if result.scheduled { notifier.timerStopped(meetingId: result.meetingId, title: meeting.displayTitle) }
                UsageStats.shared.recorded(seconds: result.duration)
            } catch {
                // 数据库写不进去（磁盘满时常一起发生）：搬回 recording/，下次打开由复原流程接回（design §20.3）。
                // 会议已经改到一半的话改回去，不要指向搬走的文件
                try? FileManager.default.moveItem(at: destination, to: file)
                try? db.updateMeeting(original)
                throw error
            }
            runner.wake()
            reload()
            selection = result.meetingId
        } catch {
            errorMessage = String(localized: "录音存档失败：\(error.localizedDescription)（文件还在 \(result.file?.path ?? "")）")
        }
    }

    /// 草稿记录（design §21.3、R19.1）：实时识别收尾后，录音够长、实时逐字稿够多、会自动整理时，
    /// 转录的同时先用实时逐字稿整理一份草稿
    private func enqueueDraftNotes(meetingId: Int64, duration: Double) {
        guard duration >= Self.draftMinimumSeconds, AppSettings.autoSummarize, AppSettings.summarizerReady,
              let meeting = try? db.meeting(meetingId), meeting.hasAudio, meeting.notes == nil,
              let live = try? db.segments(meetingId, kind: "live"),
              live.reduce(0, { $0 + $1.text.count }) >= 100 else { return }
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(draft: true))) ?? Data(), as: UTF8.self)
        do {
            try db.enqueue(meetingId, kind: .summarize, payload: payload)
            runner.wake()
        } catch { log.error("enqueue draft notes failed: \(error.localizedDescription)") }
    }

    /// 录音太短就不整理草稿：转录很快，等正式版就好
    static var draftMinimumSeconds: Double {
        #if DEBUG
        // 启动参数 -debugDraftMinimumSeconds 10：验证时不用真的录 3 分钟
        if UserDefaults.standard.object(forKey: "debugDraftMinimumSeconds") != nil {
            return UserDefaults.standard.double(forKey: "debugDraftMinimumSeconds")
        }
        #endif
        return 180
    }

    /// 启动时处理上次没正常结束的录音（R1.5）
    private func recoverRecordings() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.recordingDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "wav" {
            do {
                try WAVRepair.repair(file)
                // 文件名是 <会议id>-<uuid>.wav；找不到会议就建一场新的
                let id = Int64(file.deletingPathExtension().lastPathComponent.split(separator: "-").first ?? "")
                if let id, var meeting = try db.meeting(id) {
                    let destination = Paths.audioDir.appendingPathComponent("\(id).wav")
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: file, to: destination)
                    let original = meeting
                    do {
                        meeting.audioFile = destination.lastPathComponent
                        if meeting.title.isEmpty { meeting.title = String(localized: "复原的录音") }
                        try db.updateMeeting(meeting)
                        try db.enqueue(id, kind: .transcribe)
                    } catch {
                        // 搬回 recording/、会议改回去，下次打开再试（design §20.6）
                        try? FileManager.default.moveItem(at: destination, to: file)
                        try? db.updateMeeting(original)
                        throw error
                    }
                } else {
                    try Importer.importFile(file, options: ImportOptions(title: String(localized: "复原的录音"), sourceName: String(localized: "复原的录音.wav")),
                                            db: db, move: true)
                }
                noticeMessage = String(localized: "找到上次没有正常结束的录音，已经复原并开始转录。")
            } catch {
                log.error("recover recording failed: \(error.localizedDescription)")
            }
        }
        // 录音中途当掉、连录音档都没有的空会议（design §20.6）。直接查数据库（这时 meetings 还没加载）；
        // recording/ 里还有录音档的会议是这次没复原成功的，留着下次再试
        let remaining = Set(((try? FileManager.default.contentsOfDirectory(at: Paths.recordingDir, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { Int64($0.deletingPathExtension().lastPathComponent.split(separator: "-").first ?? "") })
        for id in (try? db.emptyRecordingMeetings()) ?? [] where !remaining.contains(id) && recorder.meetingId != id {
            try? preservePreparationOrDelete(id)
        }
    }

    private func cleanUpPreviousRun() {
        if let leftovers = try? FileManager.default.contentsOfDirectory(at: Paths.tmpDir, includingPropertiesForKeys: nil) {
            leftovers.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    // MARK: 会议操作

    func reveal(_ id: Int64) {
        reload()
        showTrash = trash.contains { $0.id == id }
        selection = id
        expandToShow(id)
        openMainWindow?()
    }

    /// 会议链接 shiyin://open?meeting=…&t=…（design §44.5）：有时间点时切到逐字稿、从那里开始，没有时看记录
    func openMeetingLink(_ id: Int64, seconds: Double?, activate: Bool = true) {
        if activate { NSApp.activate() }
        guard (try? db.meeting(id)) != nil else {
            openMainWindow?()
            noticeMessage = String(localized: "找不到这场会议，可能已经删掉了")
            return
        }
        reveal(id)
        guard let seconds else {
            tab = .summary
            return
        }
        tab = .transcript
        player.seek(to: seconds, play: false)
        if let segment = detail?.segmentId(at: seconds) { flashSegment(segment) }
    }

    func updateInfo(title: String, date: String, participants: String) {
        guard let id = selection else { return }
        perform { try db.updateInfo(id, title: title, date: date, participants: participants) }
    }

    /// 改会议语言（design §16.3）：之后的转录、整理、导出都用新的语言，已经有的逐字稿和记录不会自动重做
    func setMeetingLanguage(_ language: MeetingLanguage) {
        guard let meeting = detail?.meeting, let id = meeting.id, meeting.meetingLanguage != language else { return }
        if recorder.isRecording && recorder.meetingId == id {
            // 录音中：实时逐字稿也要换语言（跟自动检测换语言同一条路，会一起更新数据库）
            recorder.switchLanguage(to: language)
            noticeMessage = String(localized: "会议语言改成 \(language.name)，实时逐字稿也跟着换了")
            return
        }
        perform { try db.setLanguage(id, language) }
        noticeMessage = String(localized: "会议语言改成 \(language.name)，要重新转录或整理的话，从「更多 → 重新处理」选")
    }

    /// 录音中选「大约几个人」（design §26.2）：录完转录时用
    func setMinSpeakers(_ count: Int?) {
        guard let id = selection else { return }
        perform(.detail([.meeting])) { try db.setMinSpeakers(id, count) }
    }

    func setTemplate(_ templateId: String) {
        guard let id = detail?.meeting.id else { return }
        perform { try db.setTemplate(id, templateId: templateId) }
    }

    /// 「会议 → 移到垃圾桶…」：先记住是哪几场（多选时是全部，R88），再问要不要删
    func requestDelete() {
        let ids = multiSelected.isEmpty ? [selection].compactMap { $0 } : multiSelected
        guard !ids.isEmpty else { return }
        deleteTargets = ids
        confirmDelete = true
    }

    func moveToTrash(_ id: Int64) { moveToTrash([id]) }

    /// 移到垃圾桶（R9.3）；多选时一起移（R88.2），正在录音的那场跳过
    func moveToTrash(_ ids: [Int64]) {
        let recording = recorder.isRecording ? recorder.meetingId : nil
        if let recording, ids.contains(recording) {
            errorMessage = ids.count == 1 ? String(localized: "这场会议还在录音，请先停止录音再移到垃圾桶")
                                          : String(localized: "还在录音的那场会议没有移到垃圾桶，请先停止录音")
        }
        // 已经在垃圾桶里就不再处理，不然 30 天的期限会重新计算
        let targets = ids.filter { $0 != recording && (try? db.meeting($0))?.deletedAt == nil }
        guard !targets.isEmpty else { return }
        let order = meetingGroups.flatMap(\.rows).map(\.id)
        targets.forEach { runner.cancel(meetingId: $0) }
        perform { for id in targets { try db.setTrashed(id, true) } }
        selectedMeetings = []
        // 正在看的那场移走了：停止播放、改选侧栏的下一场（R9.3）
        if let current = selection, targets.contains(current) {
            player.unload()
            selection = MeetingNeighbor.after(current, in: order, removing: Set(targets))
        }
        noticeMessage = targets.count == 1 ? String(localized: "已移到垃圾桶，30 天内都可以还原")
                                           : String(localized: "已把 \(targets.count) 场会议移到垃圾桶，30 天内都可以还原")
    }

    func restore(_ id: Int64) { restore([id]) }

    /// 还原（多选时一起，R88）：回到会议列表，选中还原的那几场
    func restore(_ ids: [Int64]) {
        guard let first = ids.first else { return }
        perform { for id in ids { try db.setTrashed(id, false) } }
        showTrash = false
        selection = first
        if ids.count > 1 { selectedMeetings = Set(ids) }
    }

    func deletePermanently(_ id: Int64) { deletePermanently([id]) }

    /// 永久删除（垃圾桶里的「永久删除」，多选时一起，R88）
    func deletePermanently(_ ids: [Int64]) {
        let meetings = ids.compactMap { try? db.meeting($0) }.filter { !(recorder.isRecording && recorder.meetingId == $0.id) }
        guard !meetings.isEmpty else { return }
        for meeting in meetings {
            runner.cancel(meetingId: meeting.id!)
            if selection == meeting.id { player.unload() }
        }
        perform {
            for meeting in meetings {
                try db.deleteMeeting(meeting.id!)
                if meeting.hasAudio { try? FileManager.default.removeItem(at: meeting.audioURL) }
                TranscriptTranslation.removeCache(meetingId: meeting.id!)
            }
            purgeExpiredEdits()
        }
        selectedMeetings = []
    }

    /// 清空垃圾桶（R88.3）
    func emptyTrash() {
        deletePermanently(trash.map(\.id))
    }

    private func purgeExpiredTrash() {
        for meeting in (try? db.expiredTrash(olderThan: 30)) ?? [] {
            try? db.deleteMeeting(meeting.id!)
            if meeting.hasAudio { try? FileManager.default.removeItem(at: meeting.audioURL) }
            TranscriptTranslation.removeCache(meetingId: meeting.id!)
        }
    }

    func cancelJobs() {
        guard let id = selection else { return }
        runner.cancel(meetingId: id)
    }

    // MARK: 先转录这场（design §96.2、R122）

    /// 这场会议排在转录队伍的第几个（0 是下一个；不算正在转的那场）；没有在排队等转录是 nil
    func queuePosition(_ meetingId: Int64) -> Int? { transcribeQueue.firstIndex(of: meetingId) }

    /// 选到的会议里排队等转录的那几场；它们已经是队伍最前面那几场（按了也不会变）时是空的
    func prioritizeTargets(_ ids: [Int64]) -> [Int64] {
        let wanted = Set(ids)
        let targets = transcribeQueue.filter { wanted.contains($0) }
        return Set(transcribeQueue.prefix(targets.count)) == Set(targets) ? [] : targets
    }

    /// 菜单、多选画面的按钮上的字（design §96.3）；不能做（没有排队的、已经在最前面）是 nil
    func prioritizeTitle(_ ids: [Int64]) -> String? {
        let targets = prioritizeTargets(ids)
        if targets.isEmpty { return nil }
        if ids.count == 1 { return String(localized: "先转录这场") }
        return targets.count == ids.count ? String(localized: "先转录这 \(targets.count) 场") : String(localized: "先转录其中排队的 \(targets.count) 场")
    }

    /// 选到的会议排队中的转录排到最前面：目前正在转的不中断，转完接着转这几场。announce：菜单来的才提示（会议页那一条本身会变）
    func prioritizeTranscription(_ ids: [Int64], announce: Bool) {
        let targets = prioritizeTargets(ids)
        guard !targets.isEmpty else { return }
        do {
            try db.prioritizeTranscription(targets)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        reload()
        runner.wake()
        guard announce else { return }
        if targets.count == 1, let meeting = meetings.first(where: { $0.id == targets[0] })?.meeting {
            noticeMessage = String(localized: "「\(meeting.displayTitle)」排在下一个转录")
        } else {
            noticeMessage = String(localized: "这 \(targets.count) 场排到最前面，接着转录")
        }
    }

    func retry() {
        guard let id = selection, let job = detail?.latestJob, job.status == .failed || job.status == .cancelled else { return }
        // 整理工具还没准备好时重试也一样会失败（R46.2）：说原因
        if job.kind.usesSummarizer, let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        perform { try db.enqueue(id, kind: job.kind, payload: job.payload) }
        runner.wake()
    }

    /// 重新转录、刷新、检查听错的字、复原上一版之前再挡一次：工具列和菜单的禁用状态可能没有更新，
    /// 不挡的话会在处理中重复排工作（多花整理工具的额度），或替垃圾桶里的会议跑
    private func readyForAction(_ id: Int64) -> Bool {
        if detail?.meeting.deletedAt != nil {
            noticeMessage = String(localized: "垃圾桶里的会议要先还原才能操作")
            return false
        }
        if recorder.isRecording && recorder.meetingId == id {
            noticeMessage = String(localized: "这场会议还在录音")
            return false
        }
        if detailStatus?.isActive == true {
            noticeMessage = String(localized: "这场会议还在处理中，完成后再试一次")
            return false
        }
        return true
    }

    func retranscribe() {
        guard let id = selection, readyForAction(id) else { return }
        guard detail?.meeting.hasAudio == true else {
            noticeMessage = String(localized: "这场会议没有录音，没办法重新转录")
            return
        }
        perform { try db.enqueue(id, kind: .transcribe) }
        runner.wake()
    }

    /// 「更多 → 重新识别说话者…」（design §23.4）：按下时检查能不能做（R22.4），可以才打开选人数的窗口
    func requestRediarize() {
        guard let id = selection, readyForAction(id) else { return }
        if let problem = rediarizeProblem(id) {
            noticeMessage = problem
            return
        }
        rediarizeMeetingId = id
        showRediarizeSheet = true
    }

    private func rediarizeProblem(_ id: Int64) -> String? {
        guard let detail, detail.meeting.id == id else { return nil }
        if !detail.meeting.hasAudio { return String(localized: "这场会议没有录音，没办法重新识别说话者") }
        if !detail.segments.contains(where: { $0.kind == "final" }) { return String(localized: "还没有正式逐字稿，转录完成后再试一次") }
        if detail.segments.contains(where: { $0.channel != nil }) { return String(localized: "这场会议是分声道转录的，请用「重新转录」") }
        if (try? db.hasActiveJob(id, kind: .rediarize)) == true { return String(localized: "已经在重新识别说话者了") }
        return nil
    }

    /// 选人数的窗口按「开始」（DEBUG 的 rediarize 也用这个）：记住人数（R22.3），排重新识别的工作
    func rediarize(meetingId: Int64, minSpeakers: Int?) {
        perform { try db.setMinSpeakers(meetingId, minSpeakers); try db.enqueue(meetingId, kind: .rediarize) }
        runner.wake()
    }

    // MARK: 说话者的修正（design §24、R23）

    /// 转录或重新识别说话者时不能改：完成时会整份写回段落的说话者
    private func speakerEditProblem(_ id: Int64, transcript: Bool = false) -> String? {
        if detail?.meeting.deletedAt != nil { return String(localized: "垃圾桶里的会议要先还原才能操作") }
        if detailStatus?.isActive == true || (try? db.hasActiveJob(id, kind: .rediarize)) == true {
            return transcript ? String(localized: "正在处理这场会议，完成后才能修改逐字稿") : String(localized: "正在处理这场会议，完成后才能改说话者")
        }
        return nil
    }

    /// 从某一句分成两场（R90、design §64）：走编辑会议的套用（整场保留、在这句切开），所以一样能还原（D180）
    func splitMeeting(at segmentId: Int64) {
        guard let id = selection, let detail, let segment = detail.segments.first(where: { $0.id == segmentId }) else { return }
        let cut = (segment.start * 100).rounded() / 100
        guard cut > 0 else { return }
        let end = max(Double(detail.meeting.durationSeconds ?? 0), player.duration,
                      detail.segments.map(\.end).max() ?? 0, ((try? db.segments(id, kind: "live")) ?? []).map(\.end).max() ?? 0)
        applyMeetingEdit(id, plan: EditPlan(pieces: [.init(meetingId: id, start: 0, end: end)]), cut: cut)
    }

    /// 「删除这句」（R89、design §63）：不用确认，跟说话者的调整共用「复原」
    func deleteSegment(_ segmentId: Int64) {
        guard let id = selection, let segment = detail?.segments.first(where: { $0.id == segmentId }) else { return }
        if let problem = speakerEditProblem(id, transcript: true) {
            noticeMessage = problem
            return
        }
        let preview = segment.text.count > 12 ? String(segment.text.prefix(12)) + "…" : segment.text
        perform(.detail([.speakers, .segments, .corrections])) {
            if try db.deleteSegment(id, id: segmentId, label: String(localized: "删除一句「\(preview)」")) {
                noticeMessage = String(localized: "已删除这句。要复原的话，在逐字稿按右键选「复原」。")
            }
        }
    }

    /// 「合并到…」（R23.1）：from 说的话全部算 into 的；会议记录里的名字跟着换
    func mergeSpeaker(_ from: Int, into: Int) {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        guard let fromName = detail?.speakerName(from), let intoName = detail?.speakerName(into) else { return }
        let source = detail?.speakerSources[into]
        perform(.detail([.speakers, .segments, .meeting])) {
            guard try db.mergeSpeakers(id, from: from, into: into,
                                       label: String(localized: "把「\(fromName)」合并到「\(intoName)」")) != nil else { return }
            // 用户取的名字：用合并后的声纹重新学（自动带入的名字不学，design §21.4）
            if AppSettings.voiceprints, source == "manual" || source == "suggestion" {
                try db.learnVoiceprint(id, idx: into, name: intoName, source: source ?? "manual")
            }
            noticeMessage = String(localized: "已把「\(fromName)」合并到「\(intoName)」。要复原的话，点说话者的名字选「复原」。")
        }
    }

    /// 「这句是谁说的」（R23.2）：to 是 nil 时添加一位说话者
    func reassignSegments(_ ids: [Int64], to idx: Int?) {
        guard let id = selection, !ids.isEmpty else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        let target = idx.flatMap { detail?.speakerName($0) } ?? String(localized: "新的说话者")
        let label = ids.count == 1 ? String(localized: "把一句改成「\(target)」说的")
                                   : String(localized: "把 \(ids.count) 句改成「\(target)」说的")
        perform(.detail([.speakers, .segments])) {
            try db.reassignSegments(id, ids: ids, to: idx, label: label)
        }
    }

    /// 「拆成两句…」（R70、design §46）：at 是 UTF-16 的位置，to 是后半句的说话者（nil 是新的说话者）
    func splitSegment(_ segmentId: Int64, at: Int, to idx: Int?) {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        let target = idx.flatMap { detail?.speakerName($0) } ?? String(localized: "新的说话者")
        perform(.detail([.speakers, .segments, .corrections])) {
            if try db.splitSegment(id, id: segmentId, at: at, to: idx, label: String(localized: "把一句拆成两句（后半句是「\(target)」说的）")) != nil {
                noticeMessage = String(localized: "已拆成两句。要复原的话，在逐字稿按右键选「复原」。")
            }
        }
    }

    /// 「复原说话者的调整」（改名小窗口、逐字稿右键菜单）：只复原最近一次合并或改句子
    func undoSpeakerEdit() {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        guard let label = try? db.speakerUndoLabel(id) else {
            noticeMessage = String(localized: "没有可以复原的说话者调整（改名、重新识别说话者之后就不能复原之前的调整）")
            return
        }
        perform(.detail([.speakers, .segments, .meeting, .corrections])) {
            if try db.undoSpeakerEdit(id) { noticeMessage = String(localized: "已复原：\(label)") }
        }
    }

    /// 说话者可能分得不够的提示（design §24.5）
    func dismissSpeakerHint() {
        guard let id = selection else { return }
        perform(.detail([.meeting])) { try db.dismissSpeakerHint(id) }
    }

    func resummarize() {
        guard let id = selection, readyForAction(id) else { return }
        if let detail, detail.segments.isEmpty && detail.meeting.userNotes.isEmpty {
            noticeMessage = String(localized: "还没有逐字稿或笔记可以整理")
            return
        }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        // 没登录、没有 key…：不排，说原因（R45.4、design §34.2）
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        documentsChanged.remove(id)
        screensChanged.remove(id)
        perform { try db.enqueue(id, kind: .summarize) }
        runner.wake()
    }

    /// 逐字稿「精简」的「产生精简版」（R96、design §70）：在辅助线跑，不发通知
    func generateCleanTranscript() {
        guard let id = selection, readyForAction(id) else { return }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        if (try? db.hasActiveJob(id, kind: .clean)) == true { return }
        perform { try db.enqueue(id, kind: .clean) }
        runner.wake()
    }

    /// 正在产生这场会议的精简版：进度（0～1，还没开始是 nil）
    func cleaningProgress(_ meetingId: Int64) -> Double?? {
        if let running = runner.running[.assist], running.job.kind == .clean, running.job.meetingId == meetingId { return .some(running.progress) }
        if (try? db.hasActiveJob(meetingId, kind: .clean)) == true { return .some(nil) }
        return nil
    }

    /// 「人物」的「产生每个人的重点」（R92、design §66）：只补上这一段，摘要、决议、待办这些段落不动
    func generatePeopleNotes() {
        guard let id = selection, readyForAction(id) else { return }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(people: true))) ?? Data(), as: UTF8.self)
        perform { try db.enqueue(id, kind: .summarize, payload: payload) }
        runner.wake()
    }

    /// 「再找不确定的地方」（R114、design §88）：整理工具再找一次要确认的地方，只加待确认，其他段落不动
    func findMoreReview() {
        guard let id = selection, readyForAction(id) else { return }
        guard detail?.notes != nil else {
            noticeMessage = String(localized: "还没有会议记录，整理完才能再找不确定的地方")
            return
        }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        reviewFinished.remove(id)
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(review: true))) ?? Data(), as: UTF8.self)
        perform { try db.enqueue(id, kind: .summarize, payload: payload) }
        runner.wake()
    }

    // MARK: 版本记录（R115、design §89）

    /// 「版本记录」菜单：目前的在最上面，再来由新到旧；正在看的那一版打勾
    func notesVersionMenu() -> [MenuEntry] {
        guard let id = selection else { return [] }
        return ((try? db.notesHistory(id)) ?? []).map { entry in
            let shown = viewingNotes.map { $0.versionId == entry.versionId } ?? entry.isCurrent
            let label = entry.isCurrent ? String(localized: "\(notesVersionLabel(entry))（目前）") : notesVersionLabel(entry)
            return MenuEntry.action(label, icon: shown ? "checkmark" : nil, shortcut: notesVersionTime(entry)) { [weak self] in
                self?.viewingNotes = entry.isCurrent ? nil : entry
            }
        }
    }

    /// 一版的說明：用的範本（知道的話）・怎麼來的（最舊的一版寫「第一版」）。
    /// 怎么来的是存档当时的文字（数据库里的原因）：简体界面转成简体（design §48.2）
    func notesVersionLabel(_ entry: NotesHistoryEntry) -> String {
        let template = entry.templateId.map { id in templates.first { $0.id == id }?.displayName ?? String(localized: "已删除的模板") }
        let origin = entry.origin.map { MeetingLanguage.simplifiedInterface ? ChineseScript.toSimplifiedUI($0) : $0 } ?? String(localized: "第一版")
        return [template, origin].compactMap { $0 }.joined(separator: "・")
    }

    /// 一版是什么时候的：「11月24日 下午3:30」这类（系统的格式），最旧的一版不知道
    func notesVersionTime(_ entry: NotesHistoryEntry) -> String? {
        entry.time.flatMap { try? Date($0, strategy: .iso8601) }?.formatted(.dateTime.month().day().hour().minute())
    }

    /// 「改用这一版」（R115.3）：那一版变成目前的记录，原本的留成一版
    func useViewedNotesVersion() {
        guard let id = selection, let versionId = viewingNotes?.versionId, readyForAction(id) else { return }
        viewingNotes = nil
        perform {
            if try db.useNotesVersion(id, versionId: versionId) { noticeMessage = String(localized: "已改用这一版，原本的版本留在版本记录里") }
        }
    }

    func undoNotes() {
        guard let id = selection, readyForAction(id) else { return }
        perform {
            if try !db.undoNotes(id) { noticeMessage = String(localized: "没有上一版可以复原") }
        }
    }

    /// 手动编辑会议记录（R6.6）
    /// 编辑器按「完成」或关掉时存档。编辑期间会议记录被别的工作改过的话提醒一下：旧的那一版还在版本记录里
    func finishNotesEdit(_ draft: MeetingNotes, base: MeetingNotes?, meetingId: Int64, automatically: Bool = false) {
        guard draft != base else { return }
        if let base, let current = try? db.meeting(meetingId)?.decodedNotes, current != base {
            noticeMessage = String(localized: "编辑期间会议记录有更新，已用你改的版本存档；按「编辑」旁的「复原上一版」可以找回更新的内容")
        } else if automatically {
            noticeMessage = String(localized: "已保存刚才编辑的会议记录")
        }
        saveEditedNotes(draft, meetingId: meetingId)
    }

    /// meetingId 要明确给：编辑器关掉时（切到别场会议、录音停止后自动跳到那场），selection 可能已经是别场
    func saveEditedNotes(_ notes: MeetingNotes, meetingId: Int64) {
        guard let current = try? db.meeting(meetingId)?.decodedNotes, notes != current else { return }
        perform { try db.saveNotes(meetingId, notes: notes, by: nil, reason: String(localized: "手动编辑")) }
    }

    /// 回传是否送出成功；失败时画面上的回答要留着
    @discardableResult
    func submitReview(answers: [Int: String], dismissed: Set<Int>) -> Bool {
        guard let id = selection, let detail, let notes = detail.notes, readyForAction(id) else { return false }
        let language = detail.meeting.meetingLanguage
        // 回答分三类（design §31.3）：确认（是非题回答「是」、没填答案）和略过直接从记录移除，不送整理工具（R41.4、D103）；
        // 只有要改内容的回答（打字的、「不是」）才送整理工具依回答修正
        var confirmed: Set<Int> = []
        var dismissed = dismissed
        var modified: [(Int, ReviewAnswer)] = []
        for (index, text) in answers {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !dismissed.contains(index), notes.reviewItems.indices.contains(index) else { continue }
            let item = notes.reviewItems[index]
            if let choice = YesNoAnswer(trimmed, language: language), choice.isYes == true {
                confirmed.insert(index)
            } else if let choice = YesNoAnswer(trimmed, language: language), choice.isYes == false, choice.correction.isEmpty {
                dismissed.insert(index)   // 「不是」没填答案：有问题但不知道对的是什么，跟略过一样（R41.4）
            } else {
                modified.append((index, ReviewAnswer(time: item.time, question: item.question, answer: trimmed)))
            }
        }
        let answered = modified.sorted { $0.0 < $1.0 }.map(\.1)
        if !answered.isEmpty && AppSettings.provider == .none {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，没办法依回答修正。请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，没办法依回答修正。请先到设置改成 Claude、Codex 或 API")
            return false
        }
        if !answered.isEmpty, let problem = AppSettings.summarizerProblem {
            errorMessage = problem.message
            return false
        }
        perform {
            if !confirmed.isEmpty || !dismissed.isEmpty { try db.resolveReviewItems(id, confirmed: confirmed, dismissed: dismissed) }
            if !answered.isEmpty {
                let payload = String(decoding: try JSONEncoder().encode(RevisePayload(answers: answered)), as: UTF8.self)
                try db.enqueue(id, kind: .revise, payload: payload)
            }
        }
        runner.wake()
        // 题目都处理完时记录顶部可以接着再找（R114.5）；还有题目、校稿还没好时画面不显示
        reviewFinished.insert(id)
        // 匿名统计（R41.7）：只记题数
        UsageStats.shared.reviewed(answered: answered.count, confirmed: confirmed.count,
                                   skipped: dismissed.filter { notes.reviewItems.indices.contains($0) }.count)
        return true
    }

    func updateSegment(_ segmentId: Int64, text: String) {
        perform(.segments([segmentId])) { try db.updateSegmentText(segmentId, text: text) }
    }

    // MARK: 逐字稿校正（design §17.4）

    /// 手动检查可能听错的字（「更多」菜单）
    func checkTranscript() {
        guard let id = selection, readyForAction(id) else { return }
        if detail?.segments.isEmpty != false {
            noticeMessage = String(localized: "还没有逐字稿可以检查")
            return
        }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        perform { try db.enqueue(id, kind: .correct) }
        runner.wake()
    }

    /// 这几则校正改到的段落（只重读这几段，design §21.12）
    private func segmentIds(ofCorrections ids: [Int64]) -> [Int64] {
        let wanted = Set(ids)
        return Array(Set(detail?.corrections.filter { $0.id.map(wanted.contains) ?? false }.map(\.segmentId) ?? []))
    }

    func acceptCorrection(_ id: Int64) {
        perform(.segments(segmentIds(ofCorrections: [id]), [.corrections])) {
            if try !db.acceptCorrection(id) {
                noticeMessage = String(localized: "这一段已经改过，找不到建议要改的文字")
            }
        }
    }

    func rejectCorrection(_ id: Int64) {
        perform(.detail([.corrections])) { try db.rejectCorrection(id) }
    }

    func revertCorrection(_ id: Int64) {
        perform(.segments(segmentIds(ofCorrections: [id]), [.corrections])) {
            if try !db.revertCorrection(id) {
                noticeMessage = String(localized: "这一段已经改过，没办法还原")
            }
        }
    }

    func acceptAllCorrections() {
        guard let pending = detail?.corrections.filter({ $0.status == "pending" }) else { return }
        acceptCorrections(pending.compactMap(\.id))
    }

    func rejectAllCorrections() {
        guard let pending = detail?.corrections.filter({ $0.status == "pending" }) else { return }
        rejectCorrections(pending.compactMap(\.id))
    }

    /// 同一个词的每一处一起接受或忽略（design §21.11、R20.2）
    func acceptCorrections(_ ids: [Int64]) {
        perform(.segments(segmentIds(ofCorrections: ids), [.corrections])) {
            let failed = try db.acceptCorrections(ids)
            if failed > 0 { noticeMessage = String(localized: "有 \(failed) 则建议的段落已经改过，没有套用") }
        }
    }

    func rejectCorrections(_ ids: [Int64]) {
        perform(.detail([.corrections])) { try db.rejectCorrections(ids) }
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

    /// source：manual（用户改名）或 suggestion（套用 AI 猜的名字，design §21.5）。
    /// learnVoice：要不要用这段声音认他（R130.1）；nil 照这位说话者上次的选择（套用建议、待确认传 true，R130.3）
    func renameSpeaker(_ idx: Int, to name: String, source: String = "manual", learnVoice: Bool? = nil) {
        guard let id = selection else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 清空就回到默认名称，用会议语言（会带进会议记录和导出），不是界面语言
        let language = detail?.meeting.meetingLanguage ?? .zh
        let fallback = language.defaultSpeaker(idx)  // l10n-skip
        let name = trimmed.isEmpty ? fallback : trimmed
        let old = detail?.speakers[idx]
        perform(.detail([.speakers, .meeting])) {
            try db.renameSpeaker(id, idx: idx, name: name)
            // 记住这个人的声音（design §21.4）；改回默认名称就忘掉这场会议的这一份
            if AppSettings.voiceprints {
                try db.learnVoiceprint(id, idx: idx, name: name, source: source, learn: learnVoice ?? (detail?.speakerVoice[idx]?.learn ?? true))
            }
            try db.clearSpeakerSuggestion(id, idx: idx)
            // 会议记录里的旧名字换成新名字（design §21.6）
            if let old { try db.replaceSpeakerNameInNotes(id, from: old, to: name) }
        }
    }

    /// 「不是他」：声纹自动带入的名字不对，回到默认名称（design §21.4）；会议记录里的名字也换回去
    func rejectVoiceprintMatch(_ idx: Int) {
        guard let id = selection else { return }
        let language = detail?.meeting.meetingLanguage ?? .zh
        let fallback = language.defaultSpeaker(idx)  // l10n-skip
        let old = detail?.speakers[idx]
        perform(.detail([.speakers, .meeting])) {
            try db.rejectVoiceprintMatch(id, idx: idx, defaultName: fallback)
            if let old { try db.replaceSpeakerNameInNotes(id, from: old, to: fallback) }
        }
    }

    // MARK: 猜说话者的建议（design §21.5、R19.2）

    func applySpeakerSuggestion(_ idx: Int) {
        guard let suggestion = detail?.speakerSuggestions[idx] else { return }
        renameSpeaker(idx, to: suggestion.name, source: "suggestion", learnVoice: true)
    }

    func applyAllSpeakerSuggestions() {
        for idx in (detail?.speakerSuggestions.keys.sorted() ?? []) { applySpeakerSuggestion(idx) }
    }

    func dismissSpeakerSuggestion(_ idx: Int) {
        guard let id = selection else { return }
        perform(.detail([.speakers])) { try db.clearSpeakerSuggestion(id, idx: idx) }
    }

    /// 待确认的说话者题目送出（R33.2、design §27）：回答是 YesNoAnswer 的文字（依会议语言）。
    /// 是 = 套用建议；不是而且有名字 = 改成那个名字；不是没填、略过 = 清掉建议；还没选的不动
    func answerSpeakerQuestions(_ answers: [Int: String], skipped: Set<Int>) {
        guard let detail else { return }
        let language = detail.meeting.meetingLanguage
        for idx in detail.speakerSuggestions.keys.sorted() {
            if skipped.contains(idx) {
                dismissSpeakerSuggestion(idx)
                continue
            }
            guard let choice = YesNoAnswer(answers[idx] ?? "", language: language), let yes = choice.isYes else { continue }
            let name = choice.correction.trimmingCharacters(in: .whitespacesAndNewlines)
            if yes {
                applySpeakerSuggestion(idx)
            } else if !name.isEmpty {
                renameSpeaker(idx, to: name, learnVoice: true)   // 待确认回答的照旧会学（R130.3）
            } else {
                dismissSpeakerSuggestion(idx)
            }
        }
    }

    // MARK: 检测在线会议（design §21.7、R19.4）

    @ObservationIgnored let meetingDetector = MeetingDetector()

    /// 有通知权限就发通知（带按钮），没有就用不抢焦点的浮动窗口
    func showMeetingPrompt(_ prompt: MeetingDetector.Prompt) {
        // 会议好像结束了：倒数完自动停止录音（R95、design §69）
        if case .stop = prompt, AppSettings.autoStopOnMeetingEnd { startMeetingEndCountdown() }
        // 录音岛打开时由岛显示，取代右上角的浮动窗口和通知（design §57.2、R81.3）
        if RecordingIsland.isEnabled {
            showMeetingPanel(prompt, island: true)
            return
        }
        Task {
            if await notifier.isAuthorized() {
                notifier.meetingPrompt(prompt)
            } else {
                showMeetingPanel(prompt)
            }
        }
    }

    private func showMeetingPanel(_ prompt: MeetingDetector.Prompt, island: Bool = false) {
        let show: (MeetingDetector.Prompt, [(id: String, title: String, action: () -> Void)], String) -> Void = island
            ? { RecordingIsland.shared.showPrompt($0, actions: $1, message: $2) }
            : { MeetingPromptPanel.shared.show($0, actions: $1, message: $2) }
        switch prompt {
        case .start(let app):
            show(prompt, [
                ("later", String(localized: "这次不用"), {}),
                // 名称长的 app（Microsoft Teams）放进按钮会被截掉；消息里已经有 app 的名字
                ("mute", String(localized: "不要再提醒这个 app"), { MeetingDetector.mute(app.bundleID) }),
                ("start", String(localized: "开始录音"), { [weak self] in self?.startRecording() }),
            ], String(localized: "\(app.name) 正在开会，要开始录音吗？"))
        case .stop:
            let actions: [(id: String, title: String, action: () -> Void)] = [
                ("continue", String(localized: "继续录"), { [weak self] in self?.cancelMeetingEndCountdown() }),
                ("stop", String(localized: "停止并转录"), { [weak self] in self?.cancelMeetingEndCountdown(); self?.recorder.stop() }),
            ]
            if let deadline = meetingEndDeadline {
                let countdown: (Int) -> String = { String(localized: "会议好像结束了，\($0) 秒后自动停止录音") }
                if island {
                    RecordingIsland.shared.showPrompt(prompt, actions: actions, message: countdown(AppSettings.meetingEndCountdown),
                                                      deadline: deadline, countdown: countdown)
                } else {
                    MeetingPromptPanel.shared.show(prompt, actions: actions, message: countdown(AppSettings.meetingEndCountdown))
                }
            } else {
                show(prompt, actions, String(localized: "会议好像结束了，要停止录音吗？"))
            }
        }
    }

    /// 会议结束的倒数（R95）：时间到时还在录同一场、会议 app 没有又开始用麦克风，就停止并转录
    @ObservationIgnored private var meetingEndTask: Task<Void, Never>?
    private(set) var meetingEndDeadline: Date?

    private func startMeetingEndCountdown() {
        meetingEndTask?.cancel()
        let seconds = AppSettings.meetingEndCountdown
        let meetingId = recorder.meetingId
        meetingEndDeadline = Date().addingTimeInterval(TimeInterval(seconds))
        meetingEndTask = Task { [weak self] in
            // 每秒看一次：录音已经停了（按了停止、别的原因）就收起倒数
            for _ in 0..<seconds {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if !self.recorder.isRecording || self.recorder.meetingId != meetingId { break }
            }
            guard !Task.isCancelled, let self else { return }
            self.meetingEndDeadline = nil
            RecordingIsland.shared.closePrompt()
            MeetingPromptPanel.shared.close()
            guard self.recorder.isRecording, self.recorder.meetingId == meetingId, !self.meetingDetector.meetingAppActive,
                  let id = meetingId else { return }
            let title = (try? self.db.meeting(id))?.displayTitle ?? ""
            log.info("meeting ended, auto-stopping the recording after \(seconds)s")
            self.recorder.stop()
            self.notifier.meetingEndStopped(meetingId: id, title: title)
        }
    }

    private func cancelMeetingEndCountdown() {
        meetingEndTask?.cancel()
        meetingEndTask = nil
        meetingEndDeadline = nil
    }

    /// 通知上的按钮
    func handleMeetingAction(_ action: String, bundle: String) {
        switch action {
        case "start": startRecording()
        case "mute": MeetingDetector.mute(bundle)
        case "stop": cancelMeetingEndCountdown(); recorder.stop()
        case "continue": cancelMeetingEndCountdown()
        default: break
        }
    }

    // MARK: 对会议提问的状态（design §21.8；流程在 Asking.swift）

    /// 正在问哪里：一场会议或所有会议
    var asking: AskTarget?
    var askRequest: AskRequest?
    /// 问所有会议问到哪一步（R133.2、design §107）：想要找什么、找到几场正在回答
    var askPhase: AskPhase?
    /// 目前会议的问答记录、问所有会议的问答记录
    var meetingQuestions: [QuestionRecord] = []
    var allQuestions: [QuestionRecord] = []
    @ObservationIgnored var askTask: Task<Void, Never>?
    @ObservationIgnored var askProcess: Subprocess?

    // MARK: 认识的人（设置页，design §21.4）

    var people: [PersonSummary] = []
    /// 侧栏是会议还是人物、选了哪个人、人物列表（design §60.2）。不记在设置：每次打开拾音都从会议开始
    var sidebarMode: SidebarMode = .meetings
    var selectedPerson: Int64?
    var peopleOverview: [PersonOverview] = []
    /// 移除一个人的确认（R85.7、design §60.2）
    var confirmRemovePerson: Int64?
    /// 每一种东西都能直接改、删（R100、design §74）：删除文件夹的确认、正在就地改的那一条记录
    var confirmDeleteFolder: Int64?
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
        perform { added = try db.addTerms(terms, group: group) }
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
        perform { added = try db.addTerms(terms, group: group) }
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

    // MARK: 导入其他格式（R3.3～R3.5）

    /// 解开封包、复制录音在背景做（design §21.13、R20.4）
    func importPackage(_ url: URL) {
        let (db, folder) = (db, currentFolder)
        importingCount += 1
        Task {
            defer { importingCount -= 1 }
            do {
                let meeting = try await Task.detached(priority: .userInitiated) {
                    try MeetingPackage.importPackage(url, db: db, folder: folder)
                }.value
                reload()
                showTrash = false
                selection = meeting.id
                noticeMessage = String(localized: "已导入「\(meeting.displayTitle)」")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func importTranscript(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .utf16)) else {
            errorMessage = String(localized: "读不到「\(url.lastPathComponent)」")
            return
        }
        let parsed = TranscriptImporter.parse(text, ext: url.pathExtension.lowercased())
        guard !parsed.segments.isEmpty else {
            errorMessage = String(localized: "「\(url.lastPathComponent)」里没有可以用的逐字稿内容")
            return
        }
        do {
            let meeting = try db.insertMeeting(Meeting(
                meetingDate: Importer.inferDate(filename: url.lastPathComponent, modified: Importer.modificationDate(url)),
                sourceFilename: url.lastPathComponent, templateId: AppSettings.defaultTemplate, source: "transcript",
                folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                audioExtension: nil)
            let id = meeting.id!
            try db.saveTranscript(id, segments: parsed.segments.enumerated().map { i, s in
                Segment(meetingId: id, seq: i, start: s.start, end: s.end, text: s.text, lowConfidence: false, speaker: nil, kind: "final")
            }, duration: Int(parsed.segments.last?.end ?? 0), speakerCount: 0)
            if AppSettings.autoSummarize && AppSettings.summarizerReady { try db.enqueue(id, kind: .summarize) }
            runner.wake()
            reload()
            showTrash = false
            selection = id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Markdown 当成用户笔记：有选会议就加到那场，没有就建一场新的（R3.5）
    func importMarkdownNotes(_ urls: [URL]) {
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let id = selection, let meeting = try? db.meeting(id) {
                let merged = meeting.userNotes.isEmpty ? text : meeting.userNotes + "\n\n" + text
                perform { try db.updateUserNotes(id, merged) }
                tab = .transcript
                userNotesExpanded = true
            } else if let meeting = try? db.insertMeeting(Meeting(
                meetingDate: DateText.string(Date()), sourceFilename: url.lastPathComponent, userNotes: text, source: "transcript",
                folderId: currentFolder, language: AppSettings.defaultMeetingLanguage.rawValue),
                audioExtension: nil) {
                perform { try db.updateUserNotes(meeting.id!, text) }
                selection = meeting.id
                tab = .transcript
                userNotesExpanded = true
            }
        }
    }

    // MARK: 导出（R7）

    func openExportSheet() {
        exportMeetingId = selection
        showExportSheet = true
    }

    /// 依会议 id 从数据库读要导出的资料；会议已经被永久删除时丢出错误（design §20.9）
    func exportBundle(meetingId: Int64) throws -> ExportBundle {
        guard let meeting = try db.meeting(meetingId) else { throw ExportError.meetingGone }
        return ExportBundle(meeting: meeting, segments: try db.segments(meetingId),
                            speakers: Dictionary(uniqueKeysWithValues: try db.speakers(meetingId).map { ($0.idx, $0.name) }),
                            bookmarks: try db.bookmarks(meetingId), notes: meeting.decodedNotes, documents: try db.documents(meetingId),
                            screens: try db.screens(meetingId), folderName: folderName(meeting.folderId))
    }

    func exportBundle() -> ExportBundle? {
        guard let d = detail else { return nil }
        return ExportBundle(meeting: d.meeting, segments: d.segments, speakers: d.speakers, bookmarks: d.bookmarks, notes: d.notes,
                            documents: d.documents, screens: d.screens, folderName: folderName(d.meeting.folderId))
    }

    /// 写出文件。
    /// progress：完成的比例（R120、design §94），只有录音、封包会回报，在背景的线程调用。
    /// 取消（Task.cancel）时删掉写到一半的文件（md 连同旁边的画面文件夹），丢 CancellationError
    /// translations：逐字稿附上翻译（R132.10，原文 → 译文）；nil 时输出不变
    func export(_ item: ExportItem, format: String, times: Bool, speakers: Bool, meetingId: Int64, to url: URL,
                translations: [String: String]? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let b = try exportBundle(meetingId: meetingId)
        let before = ExportFileStamp(url)
        do {
            try await exportItem(item, b, format: format, times: times, speakers: speakers, translations: translations, to: url,
                                 progress: progress)
            try Task.checkCancellation()
        } catch {
            if error is CancellationError || Task.isCancelled {
                // 这次写的才删：存档时选了取代的原本那份还没被换掉就留着，连同它旁边的画面文件夹（图片的文件名跟这次的一样）
                if ExportFileStamp(url) != before {
                    try? FileManager.default.removeItem(at: url)
                    if format == "md" && (item == .notes || item == .transcript) {
                        ScreenExport.removeFolder(b.screens, next: url, language: b.meeting.meetingLanguage)
                    }
                }
                throw CancellationError()
            }
            throw error
        }
    }

    private func exportItem(_ item: ExportItem, _ b: ExportBundle, format: String, times: Bool, speakers: Bool,
                            translations: [String: String]?, to url: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        switch item {
        case .notes:
            // 会议中的画面（design §83.6）：最后一节；没有画面时跟以前一字不差
            switch format {
            case "pdf": try await HTML.pdf(ScreenExport.inlineImages(ExportScript.html(NotesExporter.html(b, screens: true), b), b.screens), to: url)
            case "docx": try await Self.docxWithScreens(ExportScript.html(NotesExporter.html(b, screens: true), b), b.screens).write(to: url)
            default:
                let folder = ScreenExport.folderName(for: url, language: b.meeting.meetingLanguage)
                try ExportScript.text(NotesExporter.markdown(b, screenFolder: folder), b).write(to: url, atomically: true, encoding: .utf8)
                try ScreenExport.writeFolder(b.screens, next: url, language: b.meeting.meetingLanguage)
            }
        case .mindMap:
            // 心智图（design §42.4）：段落名称跟着会议语言，同其他导出
            guard let layout = MindMapExport.layout(b) else { throw ExportError.noNotes }
            let language = b.meeting.meetingLanguage
            switch format {
            case "svg": try MindMap.svg(layout, language: language).write(to: url, atomically: true, encoding: .utf8)
            case "pdf": try MindMapExport.pdf(layout, language: language, to: url)
            default:
                guard let data = MindMapExport.png(layout, language: language) else { throw ExportError.noNotes }
                try data.write(to: url)
            }
        case .transcript:
            if format == "docx" {
                try await Self.docxWithScreens(ExportScript.html(TranscriptExporter.html(b, times: times, speakers: speakers, screens: true,
                                                                                         translations: translations), b), b.screens)
                    .write(to: url)
            } else {
                // 文字格式、封包在背景写，长会议不卡住画面（design §21.13）；Word、PDF 用异步的 HTML 转换。
                // md 在时间点插画面、图片放旁边的文件夹（design §83.6）；txt、srt、vtt 不放
                let folder = format == "md" ? ScreenExport.folderName(for: url, language: b.meeting.meetingLanguage) : nil
                try await Task.detached(priority: .userInitiated) {
                    try ExportScript.text(TranscriptExporter.text(b, format: format, times: times, speakers: speakers, screenFolder: folder,
                                                                  translations: translations), b)
                        .write(to: url, atomically: true, encoding: .utf8)
                    if folder != nil { try ScreenExport.writeFolder(b.screens, next: url, language: b.meeting.meetingLanguage) }
                }.value
            }
        case .audio:
            try await AudioExporter.export(b, format: format, to: url, progress: progress)
        case .package:
            // 在背景的 Task 里做：外面取消时把取消传进去（ditto 会被停掉）
            let work = Task.detached(priority: .userInitiated) { try MeetingPackage.export(b, to: url, progress: progress) }
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
    }

    /// 文件的修改时间和大小：导出取消时分得出是不是这次写的（R120.2）
    private struct ExportFileStamp: Equatable {
        let date: Date?
        let size: Int64?
        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            date = attributes[.modificationDate] as? Date
            size = (attributes[.size] as? NSNumber)?.int64Value
        }
    }

    /// Word：照常转，有画面时再把位置标记换成图片（DocxImages，design §83.6）
    private static func docxWithScreens(_ html: String, _ screens: [MeetingDocument]) async throws -> Data {
        let data = try await HTML.docx(html)
        guard !screens.isEmpty else { return data }
        let markers = screens.indices.map(ScreenExport.marker)
        return try await Task.detached(priority: .userInitiated) {
            try DocxImages.embed(data, markers: markers, images: screens.map { (try? Data(contentsOf: $0.fileURL)) ?? Data() })
        }.value
    }

    func suggestedFilename(_ item: ExportItem, format: String, meeting: Meeting?) -> String {
        guard let m = meeting else { return String(localized: "会议.\(format)") }
        let base = "\(m.meetingDate) \(m.displayTitle)".replacingOccurrences(of: "/", with: "／").replacingOccurrences(of: ":", with: "：")  // l10n-skip
        switch item {
        case .transcript: return String(localized: "\(base)（逐字稿）.\(format)")
        case .mindMap: return String(localized: "\(base)（心智图）.\(format)")
        case .audio: return "\(base).\(format)"
        default: return "\(base).\(format)"
        }
    }

    enum ExportError: LocalizedError {
        case meetingGone, noNotes
        var errorDescription: String? {
            switch self {
            case .meetingGone: return String(localized: "这场会议已经被删除，没办法导出")
            case .noNotes: return String(localized: "这场会议还没有会议记录，画不出心智图")
            }
        }
    }

    enum CopyStyle { case plain, markdown, rich }

    func copyNotes(_ style: CopyStyle) {
        guard let b = exportBundle() else { return }
        guard b.notes != nil else {
            noticeMessage = String(localized: "还没有会议记录可以复制")
            return
        }
        switch style {
        case .plain:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ExportScript.text(NotesExporter.plain(b), b), forType: .string)
        case .markdown:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ExportScript.text(NotesExporter.markdown(b), b), forType: .string)
        case .rich:
            HTML.copy(plain: ExportScript.text(NotesExporter.plain(b), b), html: ExportScript.html(NotesExporter.html(b), b))
        }
        noticeMessage = String(localized: "已复制会议记录")
    }

    /// 复制心智图（design §42.4）：PNG 放进剪贴板，贴到聊天软件、演示文稿
    func copyMindMap() {
        guard let b = exportBundle() else { return }
        guard let layout = MindMapExport.layout(b), let png = MindMapExport.png(layout, language: b.meeting.meetingLanguage) else {
            noticeMessage = String(localized: "还没有会议记录可以画成心智图")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
        noticeMessage = String(localized: "已复制心智图")
    }

    // MARK: 搜索（R9.1）

    private func runSearch() {
        searchResults = (try? db.search(searchQuery)) ?? []
    }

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

    func deleteLegacyItems() {
        for url in Paths.legacyItems { try? FileManager.default.removeItem(at: url) }
        legacyBytes = 0
        noticeMessage = String(localized: "已删除第二版的 Python 环境和旧模型")
    }

    static func directorySize(_ url: URL) -> Int64 {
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

    func perform(_ scope: ReloadScope = .all, _ work: () throws -> Void) {
        #if DEBUG
        let started = Date()
        defer { DebugMetrics.recordPerform(Date().timeIntervalSince(started) * 1000) }
        #endif
        do { try work() } catch { errorMessage = error.localizedDescription }
        switch scope {
        case .all: reload()
        case .detail(let parts): reloadDetail(parts)
        case .segments(let ids, let parts): reloadDetail(parts, segmentIds: ids)
        }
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
            updated.cleanLines = (try? db.cleanLines(id)) ?? [:]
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
        let problem = AppSettings.summarizerProblem
        if problem != summarizerProblem { summarizerProblem = problem }
    }
}

extension Notification.Name {
    /// 拾音要结束了：画面上还开着的编辑器马上存草稿（design §21.15）
    static let flushDrafts = Notification.Name("com.weiwei.shiyin.flushDrafts")
    /// 整理工具的登录状态、key、暂停变了（design §34.1）
    static let summarizerStateChanged = Notification.Name("com.weiwei.shiyin.summarizerStateChanged")
}
