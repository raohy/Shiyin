import Foundation
import Observation
import Translation

/// 实时逐字稿翻译（R132、design §106、D219）：每一句定稿的实时逐字稿用 macOS 内置的翻译翻成界面语言，
/// 在这台 Mac 上翻、只显示，不写数据库也不写 log
@MainActor
@Observable
final class LiveTranslator {
    enum Status: Equatable {
        /// 这组语言不翻（同一种语言、系统不支持）
        case unavailable
        /// 系统支持但语言还没下载：打开开关时跳出系统的下载确认
        case needsDownload
        case ready
        case failed(String)
    }

    /// LiveLine.id → 译文；一句翻完改一次（不是一直在变的值，design §21.12）
    private(set) var translations: [UUID: String] = [:]
    /// 识别中那一行的译文（R132.4、design §106.3）：source 是翻的那一份原文；最多每 0.6 秒改一次
    struct Volatile: Equatable { var source: String; var text: String }
    private(set) var volatile: Volatile?
    private(set) var status: Status = .unavailable
    /// 要下载语言时给录音画面的 translationTask（design §106.2）
    private(set) var downloadConfiguration: TranslationSession.Configuration?

    @ObservationIgnored private var session: TranslationSession?
    @ObservationIgnored private var pair: (source: Locale.Language, target: Locale.Language)?
    @ObservationIgnored private var queue: [(id: UUID, text: String)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// 已经排进来过的句子（只翻一次）
    @ObservationIgnored private var queued: Set<UUID> = []
    @ObservationIgnored private var enabled = false
    /// 识别中那一行最多每 0.8 秒翻一次最新的那一份（一直在说话时字一直变，等不到停下来）；队列里定稿的句子优先
    @ObservationIgnored private var volatileRequest: String?
    @ObservationIgnored private var volatileLatest = ""
    @ObservationIgnored private var volatileWait: Task<Void, Never>?
    @ObservationIgnored private var volatileLastSent = Date.distantPast
    static let volatileInterval: TimeInterval = 0.8
    /// 新的一句定稿就加一：翻完时识别中的那一行已经定稿了就丢掉
    @ObservationIgnored private var lineGeneration = 0
    /// 每开一个翻译工作、每次停下来就加一：被取消的旧工作不改状态、结束时不清掉新开的工作
    @ObservationIgnored private var workerGeneration = 0

    /// 同时最多排几句：说得很快、翻不完时丢掉最旧的（那几句就没有翻译），不挡录音（R132.5）
    static let maxQueue = 30

    #if DEBUG
    /// -debugFakeTranslation YES：不叫系统，译文是「[译] 原文」（design §106.4）
    static var fake: Bool { UserDefaults.standard.bool(forKey: "debugFakeTranslation") }
    #endif

    /// 翻成界面语言（R132.4）：简体界面翻成简体
    nonisolated static var target: Locale.Language {
        if MeetingLanguage.interface == .en { return Locale.Language(identifier: "en") }
        return Locale.Language(identifier: MeetingLanguage.simplifiedInterface ? "zh-Hans" : "zh-Hant")
    }

    /// 这场会议的语言翻不翻：语言档没写（粤语）或跟界面同一种语言时不翻
    nonisolated static func pair(for language: MeetingLanguage) -> (source: Locale.Language, target: Locale.Language)? {
        guard var code = language.profile.translation else { return nil }
        if AppSettings.simplifiedChinese(for: language) { code = "zh-Hans" }   // 中文会议用简体时（R71）
        let source = Locale.Language(identifier: code), target = Self.target
        guard source.languageCode != target.languageCode else { return nil }
        return (source, target)
    }

    /// 开关旁边的名字：「翻成中文」「Translate to English」
    static var targetName: String { MeetingLanguage.ui(zh: "中文", en: "English") }

    /// 录音开始、开关打开、会议语言换了（R16）：看这组语言能不能翻
    /// keepTranslations：录音中换了会议语言（R16），已经翻好的句子留着，不重翻也不清掉
    func start(language: MeetingLanguage, enabled: Bool, keepTranslations: Bool = false) async {
        stop(keepTranslations: keepTranslations)
        self.enabled = enabled
        guard let pair = Self.pair(for: language) else { status = .unavailable; return }
        self.pair = pair
        #if DEBUG
        if Self.fake { status = .ready; return }
        #endif
        switch await LanguageAvailability().status(from: pair.source, to: pair.target) {
        case .installed:
            session = TranslationSession(installedSource: pair.source, target: pair.target)
            status = .ready
        case .supported:
            status = .needsDownload
            if enabled { downloadConfiguration = TranslationSession.Configuration(source: pair.source, target: pair.target) }
        default:
            status = .unavailable
        }
    }

    /// 开关换了：打开时语言还没下载就要下载
    func setEnabled(_ on: Bool) {
        enabled = on
        if !on {
            worker?.cancel()
            worker = nil
            workerGeneration += 1
            queue = []
            downloadConfiguration = nil
            clearVolatile()
        } else if status == .needsDownload, let pair {
            downloadConfiguration = TranslationSession.Configuration(source: pair.source, target: pair.target)
        }
    }

    /// 系统的下载确认结束（design §106.2）：translationTask 给的 session 只在画面活着时能用，下载好之后自己开一个
    func downloadFinished(_ ok: Bool) {
        downloadConfiguration = nil
        guard ok, let pair else {
            enabled = false
            AppSettings.setLiveTranslation(false)   // 用户取消就把开关关掉
            return
        }
        session = TranslationSession(installedSource: pair.source, target: pair.target)
        status = .ready
    }

    /// 实时逐字稿多了几句：没排过的丢进队列。刚打开时只补最后 3 句，不翻整场
    func enqueue(_ lines: [LiveTranscriptDisplay.Line]) {
        guard enabled, status == .ready else { return }
        let fresh = lines.filter { !queued.contains($0.id) }
        if !fresh.isEmpty {
            lineGeneration += 1
            volatile = nil
        }
        let wanted = queued.isEmpty ? Array(fresh.suffix(3)) : fresh
        for line in fresh { queued.insert(line.id) }
        queue.append(contentsOf: wanted.map { ($0.id, $0.text) })
        if queue.count > Self.maxQueue { queue.removeFirst(queue.count - Self.maxQueue) }
        startWorker()
    }

    /// 识别中的那一行变了（R132.4）：离上次送出满 0.8 秒就翻最新的那一份
    func noteVolatile(_ text: String) {
        volatileLatest = text
        guard enabled, status == .ready, !text.isEmpty else {
            volatileWait?.cancel()
            volatileWait = nil
            volatileRequest = nil
            if text.isEmpty && volatile != nil { volatile = nil }
            return
        }
        guard volatileWait == nil else { return }
        let wait = max(0, Self.volatileInterval - Date().timeIntervalSince(volatileLastSent))
        volatileWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.volatileWait = nil
            guard !self.volatileLatest.isEmpty, self.volatileLatest != self.volatile?.source else { return }
            self.volatileLastSent = Date()
            self.volatileRequest = self.volatileLatest
            self.startWorker()
        }
    }

    private func clearVolatile() {
        volatileWait?.cancel()
        volatileWait = nil
        volatileRequest = nil
        volatileLatest = ""
        volatile = nil
    }

    /// 照顺序一句一句翻；定稿的都翻完了才翻识别中的那一行
    private func startWorker() {
        guard worker == nil else { return }
        workerGeneration += 1
        let generation = workerGeneration
        worker = Task { await drain(generation) }
    }

    private func drain(_ generation: Int) async {
        // 被取消、或已经换了新的工作（stop、换语言）：不再碰状态
        func current() -> Bool { !Task.isCancelled && generation == workerGeneration }
        while current() {
            do {
                if !queue.isEmpty {
                    let item = queue.removeFirst()
                    let text = try await translate(item.text)
                    guard current() else { break }
                    translations[item.id] = text
                } else if let source = volatileRequest {
                    volatileRequest = nil
                    let line = lineGeneration
                    let text = try await translate(source)
                    guard current() else { break }
                    if line == lineGeneration { volatile = Volatile(source: source, text: text) }
                } else {
                    break
                }
            } catch is CancellationError {
                break
            } catch {
                // 旧的工作被取消后 session 放掉了，丢的不一定是 CancellationError：不算失败
                guard current() else { break }
                status = .failed(error.localizedDescription)
                queue = []
                volatileRequest = nil
                break
            }
        }
        if generation == workerGeneration { worker = nil }
    }

    private func translate(_ text: String) async throws -> String {
        #if DEBUG
        if Self.fake {
            try await Task.sleep(for: .milliseconds(150))
            return "[譯] " + text   // l10n-skip
        }
        #endif
        guard let session else { throw CancellationError() }
        return try await session.translate(text).targetText
    }

    /// 录音结束：清掉，不留译文。keepTranslations：换了会议语言，翻好的句子和「排过了」留着
    func stop(keepTranslations: Bool = false) {
        worker?.cancel()
        worker = nil
        workerGeneration += 1
        queue = []
        if !keepTranslations {
            queued = []
            translations = [:]
        }
        clearVolatile()
        session = nil
        pair = nil
        downloadConfiguration = nil
        status = .unavailable
    }

    #if DEBUG
    var pendingCount: Int { queue.count }
    #endif
}
