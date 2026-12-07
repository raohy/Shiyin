import AVFoundation
import Foundation
import os

/// 压缩录音（JobRunner 照工作的种类分档，2026-12-01）
extension JobRunner {
    // MARK: 压缩（design §6.4）

    func compress(_ job: Job, lane: JobLane) async throws {
        guard let meeting = try db.meeting(job.meetingId), meeting.hasAudio,
              meeting.audioURL.pathExtension.lowercased() == "wav" else { return }
        let output = Paths.audioDir.appendingPathComponent("\(job.meetingId).m4a")
        try? FileManager.default.removeItem(at: output)
        let source = AVURLAsset(url: meeting.audioURL)
        guard let export = AVAssetExportSession(asset: source, presetName: AVAssetExportPresetAppleM4A)
        else { throw LLMError.failed(String(localized: "无法建立压缩工作")) }
        running[lane]?.cancelAction = { export.cancelExport() }
        do { try await export.export(to: output, as: .m4a) } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        // 压缩的时候工作被取消、会议被永久删除了：不能留下没有会议的 m4a（用户以为录音已经删掉）
        guard isStillRunning(job) else {
            try? FileManager.default.removeItem(at: output)
            return
        }
        // 删掉唯一的原始录音之前，确认压好的文件长度对得上
        let (original, compressed) = (try await source.load(.duration).seconds, try await AVURLAsset(url: output).load(.duration).seconds)
        guard compressed.isFinite, abs(compressed - original) <= max(1, original * 0.01) else {
            try? FileManager.default.removeItem(at: output)
            log.error("compress: length mismatch (\(Int(original))s → \(Int(compressed))s), keeping the original")
            throw LLMError.failed(String(localized: "无法建立压缩工作"))
        }
        try db.setAudioFile(job.meetingId, output.lastPathComponent)
        do { try FileManager.default.removeItem(at: meeting.audioURL) } catch {
            log.error("compress: could not remove the original recording: \(error.logSummary, privacy: .public)")
        }
        onAudioReplaced?(job.meetingId)
    }
}
