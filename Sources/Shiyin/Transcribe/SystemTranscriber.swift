import AVFoundation
import Foundation
import Speech

/// 正式转录改用 macOS 内置识别（design §6.2.1、D11）：不需要 Breeze 模型，速度快很多，但没有词汇提示
enum SystemTranscriber {
    /// iPhone 的内置识别做法（design-ios §7、§8）：段落和实时逐字稿切细（D88）。
    /// Mac 照旧；Mac 的 DEBUG 版可以用 -debugPhoneTranscription YES 打开，用同一份程序验证。
    /// 依句子切段（R14.7）、繁体字依词改正（R14.8）两边都做
    static var phoneStyle: Bool {
        #if os(iOS)
        true
        #elseif DEBUG
        UserDefaults.standard.bool(forKey: "debugPhoneTranscription")
        #else
        false
        #endif
    }

    /// 繁体字依词改正（R14.8、design §6.2.2），再套语言档的 scriptFixes（粤语的「系」→「系」，D201）：
    /// 一个字换一个字，每个字的时间不变。中文没有 scriptFixes，只做依词改正
    static func fixVariants(_ text: AttributedString, profile: LanguageProfile) -> AttributedString {
        ChineseVariants.fix(text, then: profile.fixScript)
    }

    static func transcribe(samples: [Float], language: MeetingLanguage,
                           onProgress: @escaping @Sendable (Double) -> Void) async throws -> [TranscribedSegment] {
        let duration = Double(samples.count) / AudioDecoder.sampleRate
        // 解码后的 16 kHz 单声道写成暂存 WAV，格式转换交给 SpeechAnalyzer 处理
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.wav")
        try AudioDecoder.writeWAV(samples, to: url)

        // 跟实时逐字稿共用系统的识别模型，还没有就先下载
        try await LiveTranscriber.ensureAssets(language)
        let transcriber = SpeechTranscriber(locale: language.speechLocale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let profile = language.profile
        let traditional = profile.transcription.traditional
        let collector = Task { () -> [TranscribedSegment] in
            var segments: [TranscribedSegment] = []
            for try await result in transcriber.results where result.isFinal {
                // 繁体字依词改正（R14.8）、套语言档的 scriptFixes（D201），再依句子切段、留每个字的时间（R14.7）
                segments += sentences(of: traditional ? fixVariants(result.text, profile: profile) : result.text)
                if duration > 0 { onProgress(min(1, result.range.end.seconds / duration)) }
            }
            return segments
        }
        let file = try AVAudioFile(forReading: url)
        try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            _ = try await collector.value
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
        try Task.checkCancellation()
        return try await collector.value
    }

    /// 一个定稿结果常常有好几句、跨过换人说话的地方（平均 12 秒）。用每个字的时间在句尾切开，
    /// 说话者识别才标得准（R14.7、design §6.2.1）。每段留着每个字的时间，iPhone 再切细（Segmenting、design-ios D88）
    static func sentences(of text: AttributedString) -> [TranscribedSegment] {
        var segments: [TranscribedSegment] = []
        var piece = "", start: Double?, end: Double?
        var words: [TranscribedWord] = []
        var untimed = ""   // 还没有字之前、没有时间的文字（空白、标点），并进下一个字
        func close() {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let start, let end {
                segments.append(TranscribedSegment(start: start, end: end, text: trimmed, lowConfidence: false, words: words))
            } else if !trimmed.isEmpty, var last = segments.popLast() {
                // 没有时间的尾巴（标点）并进前一句
                last.text += trimmed
                if !last.words.isEmpty { last.words[last.words.count - 1].text += trimmed }
                segments.append(last)
            }
            piece = ""; start = nil; end = nil; words = []; untimed = ""
        }
        for run in text.runs {
            let part = String(text[run.range].characters)
            if let range = run.audioTimeRange {
                if start == nil { start = range.start.seconds }
                end = range.end.seconds
                words.append(TranscribedWord(start: range.start.seconds, end: range.end.seconds, text: untimed + part))
                untimed = ""
            } else if !words.isEmpty {
                // 没有时间的标点、空白跟着前一个字
                words[words.count - 1].text += part
            } else {
                untimed += part
            }
            piece += part
            if let last = part.trimmingCharacters(in: .whitespaces).last, "。？！?!.".contains(last) { close() }  // l10n-skip：句尾标点
        }
        close()
        return segments
    }
}
