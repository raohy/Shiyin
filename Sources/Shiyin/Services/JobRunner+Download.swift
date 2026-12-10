import Foundation
import os

/// 从网址导入的下载工作（R156.7、design §131.5）：下载声音、确认读得了，接上这场会议再排转录
extension JobRunner {
    func download(_ job: Job, lane: JobLane) async throws {
        let payload = try JSONDecoder().decode(MediaImport.Payload.self, from: Data((job.payload ?? "{}").utf8))
        guard let url = URL(string: payload.url) else { throw MediaImport.Failure.message(String(localized: "网址不对，没办法下载")) }
        // 撤回同意后（R156.3）：排着的、重开 app 再排的都不下载
        guard AppSettings.mediaImportConsented else { throw MediaImport.Failure.message(MediaImport.withdrawnMessage) }
        let meetingId = job.meetingId
        log.info("download \(job.id ?? 0) from \(MediaLink.siteName(url), privacy: .public)")
        // 侧栏、会议页显示「下载中 45%」（同转录的进度）；「下载」的英文是按钮的 Download，这里要 Downloading
        running[lane]?.stage = MeetingLanguage.ui(zh: "下载", en: "Downloading")
        running[lane]?.progress = 0   // 一开始就显示「下载中 0%」（yt-dlp 读网页的几秒还没有进度）
        let work = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: work) }

        // 整段（装、检查 yt-dlp，下载，更新后再试）放在一个 Task：按「取消」停在哪一步都有用（design §131.5）
        let fetch = Task { @MainActor in
            payload.direct ? try await self.downloadDirect(url, into: work, lane: lane)
                           : try await self.downloadFromSite(url, job: job, into: work, lane: lane)
        }
        running[lane]?.cancelAction = { fetch.cancel() }
        let file = try await fetch.value
        guard isStillRunning(job) else { return }
        guard await MediaImport.isReadable(file) else {
            throw MediaImport.Failure.message(String(localized: "这个网址没有拾音读得了的声音格式"))
        }
        guard isStillRunning(job), let meeting = try db.meeting(meetingId) else { return }
        let ext = file.pathExtension.lowercased().isEmpty ? "m4a" : file.pathExtension.lowercased()
        let filename = "\(meetingId).\(ext)"
        try Paths.ensureDirectories()
        let target = Paths.audioDir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: file, to: target)
        try db.setAudioFile(meetingId, filename)
        try db.enqueue(meetingId, kind: .transcribe)
        UsageStats.shared.imported()
        onAudioReplaced?(meeting.id!)
        wake()
    }

    /// 网站：先确定 yt-dlp 在、够新，再下载；可能是 yt-dlp 太旧的错误强制检查一次新版，有新版就换上再试（design §131.3）
    private func downloadFromSite(_ url: URL, job: Job, into work: URL, lane: JobLane) async throws -> URL {
        do {
            try await MediaTool.ensureReady()
        } catch {
            throw MediaImport.Failure.message(MediaTool.describe(error))
        }
        try Task.checkCancellation()
        do {
            return try await downloadWithTool(url, into: work, lane: lane)
        } catch let failure as MediaTool.ToolFailure where failure.retryable && isStillRunning(job) {
            guard (try? await MediaTool.ensureReady(force: true)) == true else { throw failure }
            try Task.checkCancellation()
            log.info("download \(job.id ?? 0): retry with updated yt-dlp")
            return try await downloadWithTool(url, into: work, lane: lane)
        }
    }

    /// 直接的音档、视频链接：URLSession 下载（不用 yt-dlp）
    private func downloadDirect(_ url: URL, into work: URL, lane: JobLane) async throws -> URL {
        let ext = url.pathExtension.lowercased()
        let file = work.appendingPathComponent("media.\(ext.isEmpty ? "m4a" : ext)")
        let progress = progressReporter(lane)
        let response: FileDownloader.Response
        do {
            response = try await FileDownloader(destination: file) { received, total in
                if total > 0 { progress(Double(received) / Double(total)) }
            }.run(url)
        } catch {
            throw MediaImport.Failure.message(MediaTool.describe(error))
        }
        guard (200..<300).contains(response.status) else {
            throw MediaImport.Failure.message(response.status == 404 || response.status == 410
                                              ? String(localized: "找不到这个文件（网址可能失效了）")
                                              : String(localized: "下载失败（HTTP \(response.status)）"))
        }
        if let type = response.mimeType, type.hasPrefix("text/") {
            throw MediaImport.Failure.message(String(localized: "这个网址是网页，不是音档或视频"))
        }
        return file
    }

    /// yt-dlp 只下载声音，标准输出一行一行读进度和文件（design §131.5）。取消调用的 Task 就结束程序（Subprocess）
    private func downloadWithTool(_ url: URL, into work: URL, lane: JobLane) async throws -> URL {
        let path = OSAllocatedUnfairLock<String?>(initialState: nil)
        let progress = progressReporter(lane)
        let result = try await Subprocess(MediaTool.executable, MediaTool.downloadArguments(url, into: work))
            .run(timeout: 6 * 3600) { line in
                switch MediaTool.parseLine(line) {
                case .progress(let value)?: progress(value)
                case .file(let file)?: path.withLock { $0 = file }
                case nil: break
                }
            }
        guard result.succeeded else { throw MediaTool.failure(result.stderr) }
        // 没印出路径时（旧版 yt-dlp），找暂存文件夹里的 media.*
        if let file = path.withLock({ $0 }), FileManager.default.fileExists(atPath: file) { return URL(fileURLWithPath: file) }
        if let file = try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasPrefix("media.") && $0.pathExtension != "part" }) { return file }
        throw MediaImport.Failure.message(String(localized: "下载失败：找不到下载的文件"))
    }

    /// 背景回呼的进度：整数百分比变了才回主线程（URLSession、yt-dlp 的回呼比 1% 密得多，design §131.5）
    private func progressReporter(_ lane: JobLane) -> @Sendable (Double) -> Void {
        let last = OSAllocatedUnfairLock(initialState: -1)
        return { [weak self] value in
            let percent = Int(value * 100)
            guard last.withLock({ old in
                guard old != percent else { return false }
                old = percent
                return true
            }) else { return }
            Task { @MainActor in self?.setProgress(value, lane: lane) }
        }
    }
}
