import AVFoundation
import Foundation
import Observation
import os

/// 工作队列：转录线、整理线各跑一个循环，互不等待（沿用 v2 §4）
@MainActor
@Observable
final class JobRunner {
    struct Running {
        var job: Job
        var startedAt = Date()
        var stage = ""                 // 目前阶段，显示用
        var progress: Double?
        /// 转录交给企业服务器时的状态：有值就显示「改在这台电脑转录」（R50.3、R50.5）
        var server: ServerNote?
        var provider: LLMProvider?
        @ObservationIgnored var cancelAction: (() -> Void)?
        /// 算剩余时间的起点（时间、当时的进度）：服务器排完队、等完开始转的时候，排队、等的时间不算进去；nil 是工作开始时、0
        var estimateFrom: (date: Date, progress: Double)?

        /// 画面上的进度：在服务器上排队时进度不会动，不显示百分比
        var shownProgress: Double? { server?.queued == true ? nil : progress }

        /// 预估剩余秒数：从起点到现在的时间 ÷ 这段走了多少进度 × 还没走的；在服务器上排队、等服务器时没有
        var remaining: TimeInterval? {
            guard let progress, server?.queued != true, server?.waiting != true else { return nil }
            let from = estimateFrom ?? (startedAt, 0)
            guard progress - from.progress > 0.03 else { return nil }
            return Date().timeIntervalSince(from.date) / (progress - from.progress) * (1 - progress)
        }
    }

    /// 只有 JobRunner 自己（含 JobRunner+*.swift）改；别的地方只读
    var running: [JobLane: Running] = [:]
    @ObservationIgnored let db: AppDatabase
    @ObservationIgnored private var sleepers: [JobLane: Task<Void, Never>] = [:]
    /// 正在结束 app：不再领工作（terminateAll 刚放回排队的不能被下一圈又领走）
    @ObservationIgnored private var terminating = false
    /// 挡住系统睡眠的 activity（每条线一个）：工作在跑时拿着，等企业服务器（连不上、登录失效、额度用完）时放掉，
    /// 不然笔记本电脑会为了一个只是在等的工作整晚不睡（design §20.14）
    @ObservationIgnored private var activities: [JobLane: NSObjectProtocol] = [:]
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onFinished: ((Job, Error?) -> Void)?
    /// Qwen 实时录音优先使用 GPU；录音停止后，尾句全部写入再开始正式转录。
    @ObservationIgnored var canStartTranscription: () -> Bool = { true }
    /// 自动放进文件夹了（design §72）：会议 id、文件夹
    @ObservationIgnored var onOrganized: ((Int64, Int64?) -> Void)?
    @ObservationIgnored var onAudioReplaced: ((Int64) -> Void)?
    /// 正式版取代了用户改过的草稿（design §21.3）
    @ObservationIgnored var onEditedDraftReplaced: ((Int64) -> Void)?
    /// 重新识别说话者做完（分出几位）或失败（design §23.3）
    @ObservationIgnored var onRediarized: ((Int64, Result<Int, Error>) -> Void)?
    /// 检查可能听错的字做完（找到几处）或失败（GitHub #60）
    @ObservationIgnored var onCorrected: ((Int64, Result<Int, Error>) -> Void)?
    /// 再找不确定的地方做完：会议 id、多找到几题（design §88）
    @ObservationIgnored var onMoreReview: ((Int64, Int) -> Void)?
    /// 有这个语言的会议要转录、模型还没下载：开始下载（这一场先用 macOS 内置，design §21.17）。AppModel 接到 ModelStore
    @ObservationIgnored var onModelNeeded: ((MeetingLanguage) -> Void)?
    /// 连不上企业服务器太久，自动改在这台电脑转录了（R93）：AppModel 发通知
    @ObservationIgnored var onServerFallback: ((Meeting) -> Void)?

    /// 用户按了「改在这台电脑转录」的工作（R50.5）：只在内存，app 重开后照设置
    @ObservationIgnored var localJobs: Set<Int64> = []

    init(db: AppDatabase) {
        self.db = db
    }

    /// 这场会议正在等企业服务器的转录改在这台 Mac 转（R50.5）
    func transcribeLocally(meetingId: Int64) {
        guard let job = running[.transcribe]?.job, job.meetingId == meetingId, let id = job.id else { return }
        localJobs.insert(id)
        log.info("job \(id) switched to local transcription")
    }

    func start() {
        do { try db.requeueRunning() } catch { log.error("requeue failed: \(error.localizedDescription)") }
        for lane in JobLane.allCases {
            Task { await loop(lane) }
        }
    }

    func wake() {
        sleepers.values.forEach { $0.cancel() }
    }

    var isBusy: Bool { !running.isEmpty }

    /// 画面上显示的执行中工作：转录优先，其次是整理（用户在等的）；背景的辅助工作（压缩、校正、猜说话者）不算
    func runningJob(for meetingId: Int64) -> Running? {
        JobLane.allCases.lazy.compactMap { self.running[$0] }
            .first { $0.job.meetingId == meetingId && !$0.job.kind.isAuxiliary }
    }

    func cancel(meetingId: Int64) {
        do {
            let ids = try db.cancelJobs(meetingId)
            for state in running.values where ids.contains(state.job.id ?? -1) {
                state.cancelAction?()
            }
        } catch {
            log.error("cancel failed: \(error.localizedDescription)")
        }
        onChange?()
    }

    /// 结束 app 时：执行中的工作先改回排队（不算意外结束，design §20.5），再停止，下次打开会从头重跑
    func terminateAll() {
        terminating = true
        do { try db.releaseRunning() } catch { log.error("release running jobs failed: \(error.localizedDescription)") }
        running.values.forEach { $0.cancelAction?() }
    }

    private func loop(_ lane: JobLane) async {
        while !Task.isCancelled && !terminating {
            let job: Job?
            // 模型还没下载好的语言先用 macOS 内置识别转录（design §21.17），模型在背景下载；
            // 日文模型在日文会议第一次要转录时才下载（design §18.2）
            if lane == .transcribe && !AppSettings.useSystemTranscriber && !AppSettings.usesEnterpriseTranscription {
                for language in MeetingLanguage.allCases where !ModelStore.hasTranscriptionModel(for: language)
                    && (try? db.hasQueuedTranscribe(language: language)) == true {
                    onModelNeeded?(language)
                }
            }
            do { job = lane == .transcribe && !canStartTranscription() ? nil : try db.claimNext(lane: lane) } catch {
                log.error("claim failed: \(error.localizedDescription)")
                job = nil
            }
            if let job {
                await execute(job, lane: lane)
                continue
            }
            let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(2)) }
            sleepers[lane] = sleeper
            await sleeper.value
            sleepers[lane] = nil
        }
    }

    func keepAwake(_ lane: JobLane, _ awake: Bool) {
        if awake, activities[lane] == nil {
            activities[lane] = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated], reason: String(localized: "拾音正在转录或整理会议记录"))
        } else if !awake, let activity = activities.removeValue(forKey: lane) {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private func execute(_ job: Job, lane: JobLane) async {
        running[lane] = Running(job: job)
        keepAwake(lane, true)
        onChange?()
        log.info("job \(job.id ?? 0) \(job.kind.rawValue) started")
        var failure: Error?
        var notify = true
        do {
            switch job.kind {
            case .transcribe: try await transcribe(job, lane: lane)
            case .summarize:
                let payload = (try? JSONDecoder().decode(SummarizePayload.self, from: Data((job.payload ?? "{}").utf8))) ?? SummarizePayload()
                notify = try await summarize(job, lane: lane, answers: nil, draft: payload.draft, peopleOnly: payload.people, review: payload.review)
            case .revise:
                let payload = try JSONDecoder().decode(RevisePayload.self, from: Data((job.payload ?? "{}").utf8))
                notify = try await summarize(job, lane: lane, answers: payload.answers)
            case .compress: try await compress(job, lane: lane)
            case .correct: await correct(job, lane: lane)
            case .clean: try await clean(job, lane: lane)
            case .nameSpeakers: await nameSpeakers(job, lane: lane)
            case .rediarize: try await rediarize(job, lane: lane)
            case .download: try await download(job, lane: lane)
            }
        } catch {
            failure = error
        }
        keepAwake(lane, false)
        // 这个工作用的整理工具：跑的这段时间用户可能已经换了一家，暂停和统计要记在当时用的那家
        let provider = running[lane]?.provider ?? AppSettings.provider
        running[lane] = nil

        let jobId = job.id!
        if (try? db.jobStatus(jobId)) == .running {
            do {
                if let failure {
                    try db.finish(jobId, status: .failed, error: failure.localizedDescription, errorKind: failure.logSummary)
                    log.error("job \(jobId) failed: \(failure.logSummary, privacy: .public)")
                    // 设置问题（没登录、key 错误…）：暂停自动整理，设置改了、登录了、测试成功才再排（R46.3、design §34.4）
                    if job.kind == .summarize || job.kind == .revise, (failure as? LLMError)?.isSetupProblem == true,
                       provider != .none {
                        SummarizerPause.pause(provider, message: failure.localizedDescription)
                        log.info("summarizer paused after setup problem")
                    }
                } else {
                    try db.finish(jobId, status: .done)
                    log.info("job \(jobId) done")
                    if job.kind == .summarize || job.kind == .revise { SummarizerPause.clear() }
                }
                countUsage(job, failure: failure, provider: provider)
            } catch {
                log.error("finish failed: \(error.localizedDescription)")
            }
            // 压缩、逐字稿校正是背景的辅助工作，不发通知；有草稿时正式版不再发（design §21.3）
            if !job.kind.isAuxiliary && (notify || failure != nil) { onFinished?(job, failure) }
        }
        onChange?()
    }

    func isStillRunning(_ job: Job) -> Bool { (try? db.jobStatus(job.id!)) == .running }

    /// 进度：整数的百分比变了才设。running 每改一次，读工作状态的画面（侧栏每一列、逐字稿、会议页、菜单列）都跟着重算，
    /// 引擎的回呼比 1% 密得多（值真的变了才设，CLAUDE.md 的坑）
    func setProgress(_ value: Double, lane: JobLane) {
        guard let current = running[lane] else { return }
        if let old = current.progress, Int(old * 100) == Int(value * 100) { return }
        running[lane]?.progress = value
    }

    /// 匿名使用统计（design §30.1）：只算真的跑完的工作（取消的不算）；转录成功在 transcribe 里算（要用到长度）
    private func countUsage(_ job: Job, failure: Error?, provider: LLMProvider) {
        switch (job.kind, failure) {
        case (.transcribe, .some): UsageStats.shared.failed(.transcribe)
        case (.rediarize, .none): UsageStats.shared.rediarized()
        case (.rediarize, .some): UsageStats.shared.failed(.diarize)
        case (.summarize, .none), (.revise, .none): UsageStats.shared.summarized(with: provider)
        case (.summarize, .some(let error)), (.revise, .some(let error)):
            // 种类、整理工具、是不是草稿另外记（R47、design §34.5）
            let draft = job.kind == .summarize
                && ((try? JSONDecoder().decode(SummarizePayload.self, from: Data((job.payload ?? "{}").utf8)))?.draft ?? false)
            UsageStats.shared.summarizeFailed(error, provider: provider, draft: draft)
        default: break
        }
    }

    /// 调用整理工具，按「取消」时 CLI 结束子程序、API 取消请求（design §21.14、R20.5）
    /// use：哪一场会议的哪一种工作（送到云端时带在标头，LLMUse）
    func callLLM<T>(_ lane: JobLane, use: LLMUse, _ work: @escaping @MainActor (_ onStart: @escaping (Subprocess) -> Void) async throws -> T) async throws -> T {
        var process: Subprocess?
        let task = Task { @MainActor in try await LLMUse.$current.withValue(use) { try await work { process = $0 } } }
        running[lane]?.cancelAction = { process?.terminate(); task.cancel() }
        return try await task.value
    }

    /// 自己的词＋公司的词（R53.2）：转录、猜说话者、校正、整理共用
    func glossaryTerms() throws -> [String] { CompanyGlossary.merged(try db.glossary().map(\.term)) }

    /// 转录用的词汇表（R124、design §98.3）：跟这场有关的词排前面，提示放不下的才是不相关的词。
    /// 要读之前十几场的逐字稿、逐词比对，在背景做；log 不写词
    func transcriptionGlossary(_ meetingId: Int64) async throws -> [String] {
        let terms = try glossaryTerms()
        guard terms.count > 1 else { return terms }
        let db = self.db, started = Date()
        let ranked = try await Task.detached(priority: .userInitiated) {
            GlossaryOrder.rank(terms, try db.glossaryContext(meetingId), groups: try db.glossaryGroups(of: terms))
        }.value
        log.info("transcribe glossary: \(terms.count) terms, \(ranked.related) related, \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        return ranked.terms
    }
}
