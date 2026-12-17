import AVFoundation
import Foundation
import os

/// 转录（JobRunner 照工作的种类分档，2026-12-01）
extension JobRunner {
    // MARK: 转录（design §6）

    func transcribe(_ job: Job, lane: JobLane) async throws {
        guard let meeting = try db.meeting(job.meetingId) else { return }
        let startedAt = Date()
        let payload = (try? JSONDecoder().decode(TranscribePayload.self, from: Data((job.payload ?? "{}").utf8))) ?? TranscribePayload()
        let glossary = try await transcriptionGlossary(job.meetingId)
        func makePipeline(local: Bool) throws -> TranscriptionPipeline {
            var pipeline = TranscriptionPipeline(options: .current(language: meeting.meetingLanguage,
                                                                    glossary: glossary,
                                                                    channels: meeting.channels, minSpeakers: meeting.minSpeakers, local: local,
                                                                    uploaded: payload.remoteId != nil))
            pipeline.stage = { [weak self] in self?.running[lane]?.stage = $0 }
            pipeline.progress = { [weak self] value in Task { @MainActor in self?.setProgress(value, lane: lane) } }
            pipeline.setCancel = { [weak self] in self?.running[lane]?.cancelAction = $0 }
            pipeline.shouldContinue = { [weak self] in self?.isStillRunning(job) ?? false }
            // 企业服务器（design §36.3）：记下服务器上的工作，app 重开时接着传；等服务器时画面可以改在这台 Mac 转
            pipeline.remoteId = payload.remoteId
            pipeline.onRemoteId = { [weak self] remoteId in
                var updated = payload
                updated.remoteId = remoteId
                if let id = job.id, let data = try? JSONEncoder().encode(updated) {
                    try? self?.db.setJobPayload(id, String(decoding: data, as: UTF8.self))
                }
            }
            pipeline.onServer = { [weak self] note in
                guard let self else { return }
                let old = running[lane]?.server
                if old != note { running[lane]?.server = note }
                // 排完队、等完服务器开始转：剩余时间从这时候算
                // 先读出来再写：写 running[lane]?. 的同时又读 running 会被当成同时访问，app 直接结束
                if let old, old.queued || old.waiting, note.map({ !$0.queued && !$0.waiting }) ?? true {
                    let from = (date: Date(), progress: running[lane]?.progress ?? 0)
                    running[lane]?.estimateFrom = from
                }
                keepAwake(lane, note?.waiting != true)
            }
            pipeline.switchToLocal = { [weak self] in job.id.map { self?.localJobs.contains($0) ?? false } ?? false }
            return pipeline
        }
        var pipeline = try makePipeline(local: false)
        if pipeline.options.engine == .system && !AppSettings.useSystemTranscriber {
            log.info("transcription model not ready, using the system recognizer")
        }
        // 没人说话太久而自动停止的录音：只转录到最后说话后 15 秒，录音档不动（design §35.3、R48.3）
        let until = payload.until
        let trimmed = try until.flatMap { try AudioTrim.prefix(of: meeting.audioURL, seconds: $0) }
        defer { if let trimmed { try? FileManager.default.removeItem(at: trimmed.deletingLastPathComponent()) } }
        if let until, trimmed != nil { log.info("transcribing only the first \(Int(until))s (idle auto-stop)") }
        let result: TranscriptionResult
        do {
            guard let value = try await pipeline.run(trimmed ?? meeting.audioURL) else { return }
            result = value
        } catch let switched as ServerTranscriber.SwitchToLocal {
            // 改在这台 Mac 转（R50.5）：用本机的引擎，模型还没下载好就先下载、先用 macOS 内置（同 D35）；
            // 连不上太久自动改的（R93）发通知
            running[lane]?.server = nil
            if switched.automatic { onServerFallback?(meeting) }
            pipeline = try makePipeline(local: true)
            if !AppSettings.useSystemTranscriber { onModelNeeded?(meeting.meetingLanguage) }
            guard let value = try await pipeline.run(trimmed ?? meeting.audioURL) else { return }
            result = value
        }
        if let id = job.id { localJobs.remove(id) }
        // 最后一段（说话者识别、短句再确认）跑的时候被取消、会议被丢掉：不存逐字稿、不排后面的整理（每个引擎都经过这里）
        guard isStillRunning(job) else { await ServerTranscriber.remove(result.serverJob); return }
        let transcribedWith = result.transcribedWith ?? pipeline.options.transcribedWith
        let (transcribed, speakers, duration) = (result.segments, result.speakers, result.duration)
        // 只转录前段时，会议长度维持整个录音（播放、信息列用）
        let savedDuration = trimmed != nil ? max(Double(meeting.durationSeconds ?? 0), duration) : duration
        // 中文会议用简体时，存档前才转（design §47.2、D154）
        let simplified = AppSettings.simplifiedChinese(for: meeting.meetingLanguage)
        let segments = transcribed.enumerated().map { i, s in
            Segment(meetingId: job.meetingId, seq: i, start: s.start, end: s.end, text: simplified ? ChineseScript.toSimplified(s.text) : s.text,
                    lowConfidence: s.lowConfidence, speaker: speakers[i], kind: "final", channel: result.channels[i])
        }
        // 几千段的逐字稿连搜索索引一起写要几十到上百毫秒，在背景写（design §118.3）
        let db = self.db
        try await Task.detached(priority: .userInitiated) {
            try db.saveTranscript(job.meetingId, segments: segments, duration: Int(savedDuration.rounded()),
                                  speakerCount: speakers.compactMap { $0 }.max() ?? 0, voices: result.voices,
                                  transcribedWith: transcribedWith)
        }.value
        // 服务器上那份（录音、结果）存好了才删（design §36.3）：之前结束 app 的话，下次直接再拿结果、不用重传重转
        if let serverJob = result.serverJob { Task { await ServerTranscriber.remove(serverJob) } }
        // 匿名使用统计（design §30.1）：语音长度、实际花的时间、引擎；说话者识别跟 pipeline 的条件一样
        UsageStats.shared.transcribed(seconds: duration, wallSeconds: Date().timeIntervalSince(startedAt),
                                      engine: pipeline.options.engine == .server ? "server" : transcribedWith, language: meeting.meetingLanguage,
                                      imported: ["import", "url"].contains(meeting.source), diarized: pipeline.options.diarize && duration > 5)
        // 说话者识别的碰撞率（design §24.3）：可能把人并在一起时，逐字稿标签页会提示
        try db.setSpeakerCheck(job.meetingId, result.diarizationQuality?.mergeRisk)
        // 声纹比对（design §21.4）：在整理之前，会议记录里就会是名字
        if AppSettings.voiceprints {
            let matched = try db.matchVoiceprints(job.meetingId)
            if matched > 0 { log.info("voiceprints matched \(matched) speakers") }
        }
        // 说话者对到人物之后：照文件夹的条件放（design §72）
        if let filed = try db.autoFile(job.meetingId) { onOrganized?(job.meetingId, filed) }
        if AppSettings.compressAudio && meeting.audioURL.pathExtension.lowercased() == "wav" {
            try db.enqueue(job.meetingId, kind: .compress)
        }
        // 校正在辅助线、整理在整理线，两个同时开始（design §21.2、R20.1）。
        // 整理工具还没准备好（没登录、没有 key…）就都不排，不会「整理失败」（R45.4、§34.2）
        let summarizerReady = AppSettings.summarizerReady
        if !summarizerReady { log.info("summarizer not ready, skip auto jobs") }
        if AppSettings.correctTranscript && summarizerReady {
            try db.enqueue(job.meetingId, kind: .correct)
        }
        if AppSettings.autoSummarize && summarizerReady {
            try db.enqueue(job.meetingId, kind: .summarize)
            // 还有默认名称的说话者就猜名字（design §21.5）：在辅助线、校正后面，不挡整理
            if try db.speakers(job.meetingId).contains(where: { $0.nameSource == "default" }) {
                try db.enqueue(job.meetingId, kind: .nameSpeakers)
            }
        }
        wake()
    }
}
