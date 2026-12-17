import AVFoundation
import Foundation
import os

/// 辅助线的工作：猜说话者、逐字稿校正、精简逐字稿（JobRunner 照工作的种类分档，2026-12-01）
extension JobRunner {
    // MARK: 猜说话者（design §21.5、R19.2）

    /// 从对话内容猜还没有名字的说话者，存成建议。辅助功能：失败只记 log
    func nameSpeakers(_ job: Job, lane: JobLane) async {
        do {
            guard let meeting = try db.meeting(job.meetingId) else { return }
            let provider = AppSettings.provider
            guard provider != .none else { return }
            let speakers = try db.speakers(job.meetingId)
            let unnamed = speakers.filter { $0.nameSource == "default" }.map(\.idx)
            let segments = try db.segments(job.meetingId)
            guard !unnamed.isEmpty, !segments.isEmpty else { return }
            running[lane]?.provider = provider
            running[lane]?.stage = String(localized: "猜说话者")
            let names = Dictionary(uniqueKeysWithValues: speakers.map { ($0.idx, $0.name) })
            let language = meeting.meetingLanguage
            let context = SpeakerNaming.Context(
                language: language, meetingDate: meeting.meetingDate, title: meeting.title, participants: meeting.participantList,
                knownPeople: try db.peopleNames(), glossary: try glossaryTerms(), unnamed: unnamed,
                speakerName: { names[$0] ?? language.defaultSpeaker($0) },
                segments: segments.map { ($0.start, $0.speaker, $0.text) })
            var suggestions = try await callLLM(lane, use: LLMUse(meeting: job.meetingId, purpose: "names")) { onStart in
                try await SpeakerNaming.suggest(context, provider: provider, model: AppSettings.model, thinkingEffort: AppSettings.thinkingEffort, onStart: onStart)
            }
            guard isStillRunning(job) else { return }
            // 中文会议用简体时，原因、名字转成简体（design §47.2）
            if AppSettings.simplifiedChinese(for: language) {
                suggestions = suggestions.map { s in
                    var s = s
                    s.name = ChineseScript.toSimplified(s.name)
                    s.reason = ChineseScript.toSimplified(s.reason)
                    return s
                }
            }
            try db.saveSpeakerSuggestions(job.meetingId, suggestions)
            log.info("speaker names suggested: \(suggestions.count)")
        } catch {
            log.error("speaker naming failed: \(error.logSummary, privacy: .public)")
        }
    }

    // MARK: 逐字稿校正（design §17.4）

    /// 找出可能听错的字，存成待确认的建议。这是辅助功能：失败只记 log，不影响整理会议记录
    func correct(_ job: Job, lane: JobLane) async {
        do {
            guard let meeting = try db.meeting(job.meetingId) else { return }
            let provider = AppSettings.provider
            guard provider != .none else { return }
            let segments = try db.segments(job.meetingId)
            guard !segments.isEmpty else { return }
            running[lane]?.provider = provider
            running[lane]?.stage = String(localized: "检查可能听错的字")
            let language = meeting.meetingLanguage
            let names = Dictionary(uniqueKeysWithValues: try db.speakers(job.meetingId).map { ($0.idx, $0.name) })
            let speakerName = { (idx: Int?) -> String? in
                idx.map { names[$0] ?? language.defaultSpeaker($0) }
            }
            let context = TranscriptCorrection.Context(
                language: language, title: meeting.title, participants: meeting.participantList,
                speakerNames: Array(Set(names.values)).sorted(), glossary: try glossaryTerms(),
                segments: segments.map { ($0.text, speakerName($0.speaker)) })
            let suggestions = try await callLLM(lane, use: LLMUse(meeting: job.meetingId, purpose: "correct")) { onStart in
                try await TranscriptCorrection.suggest(
                    context, provider: provider, model: AppSettings.model, thinkingEffort: AppSettings.thinkingEffort, onStart: onStart,
                    onProgress: { [weak self] value in self?.setProgress(value, lane: lane) })
            }
            guard isStillRunning(job) else { return }
            // 中文会议用简体时，建议和原因转成简体（原文照逐字稿，已经对过，design §47.2）
            let script = { (text: String) in AppSettings.script(text, for: language) }
            let corrections = suggestions.compactMap { s in
                segments[s.segment].id.map {
                    Correction(meetingId: job.meetingId, segmentId: $0, original: s.original, suggestion: script(s.suggestion), reason: script(s.reason))
                }
            }
            try db.saveCorrections(job.meetingId, corrections)
            onCorrected?(job.meetingId, .success(corrections.count))
        } catch {
            log.error("transcript correction failed: \(error.logSummary, privacy: .public)")
            // 辅助工作不发通知，但正在看这场时要说（GitHub #60：失败了画面上什么都没有，「没有反应」）
            // 按了取消、结束 app 时（工作已经不是执行中）不说：CLI 被结束时丢的是一般的失败，不是 CancellationError（design §17.4「取消的不说」）
            if !(error is CancellationError), isStillRunning(job) { onCorrected?(job.meetingId, .failure(error)) }
        }
    }

    // MARK: 精简逐字稿（R96、design §70）

    /// 每一句都存：整理工具改过的用改过的，没改的存原文（有没有产生过看有没有这份）；中文会议用简体时转成简体
    func clean(_ job: Job, lane: JobLane) async throws {
        guard let meeting = try db.meeting(job.meetingId) else { return }
        let provider = AppSettings.provider
        guard provider != .none else { throw LLMError.notConfigured(String(localized: "还没设置整理工具，请到设置选择 Claude、Codex 或 API")) }
        let segments = try db.segments(job.meetingId)
        guard !segments.isEmpty else { return }
        running[lane]?.provider = provider
        running[lane]?.stage = String(localized: "产生精简版")
        let language = meeting.meetingLanguage
        let context = TranscriptCleanup.Context(language: language, segments: segments.map(\.text),
                                                simplified: AppSettings.simplifiedChinese(for: language))
        let changed = try await callLLM(lane, use: LLMUse(meeting: job.meetingId, purpose: "cleanup")) { onStart in
            try await TranscriptCleanup.clean(context, provider: provider, model: AppSettings.model, thinkingEffort: AppSettings.thinkingEffort, onStart: onStart,
                                              onProgress: { [weak self] value in self?.setProgress(value, lane: lane) })
        }
        guard isStillRunning(job) else { return }
        var lines: [Int64: String] = [:]
        for (index, segment) in segments.enumerated() {
            guard let id = segment.id else { continue }
            lines[id] = changed[index].map { AppSettings.script($0, for: language) } ?? segment.text
        }
        try db.saveCleanLines(job.meetingId, lines)
    }
}
