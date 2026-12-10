import Foundation
import os

/// 「从网址导入」的弹窗（R135、design §99.4）：字改了 0.4 秒后解析网址、问服务器是哪一场（再改就取消上一次）。
/// 不是拾音分享的网址当成视频、音档的网址（R156、design §131）：先同意使用说明、需要时下载 yt-dlp，再读信息预览
@MainActor @Observable
final class LinkImport: Identifiable {
    enum Status: Equatable {
        /// 没有字
        case empty
        /// 刚改过字，等 0.4 秒
        case waiting
        /// 找不到网址
        case invalid
        /// 正在问服务器
        case loading(host: String)
        case ready(EnterpriseShares.ShareLink, EnterpriseShares.Summary)
        case failed(String)
        /// 密码链接（R137.1）：wrong 是刚才输入的不对
        case needsPassword(host: String, wrong: Bool)
        /// 视频、音档的网址，还没同意使用说明（R156.3）
        case needsConsent(MediaLink)
        /// 第一次用：正在下载 yt-dlp（R156.4）。total 是 0 时还不知道大小
        case installingTool(received: Int64, total: Int64)
        /// 正在读视频、音档的信息
        case loadingMedia(host: String)
        /// 读到了，可以导入（R156.5）
        case media(MediaLink, MediaInfo)
    }

    var text: String { didSet { if text != oldValue { password = ""; refresh(after: .milliseconds(400)) } } }
    private(set) var status: Status = .empty
    /// 密码链接的密码：只在这个弹窗，不存
    var password = ""
    /// 使用说明的「我了解并同意」（R156.3）
    var consentChecked = false
    /// 视频、音档的导入选项（同导入录音）：网站默认「课堂／演讲」，直接的链接照设置的默认模板
    var templateId = AppSettings.defaultTemplate
    var language = AppSettings.defaultMeetingLanguage
    /// 撤回同意后按「重新下载」打开的（R156.3）：按「导入」重新下载这一场，不另外建一场
    let retrying: Int64?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// 带着字打开（DEBUG 的 importlink、拖网址进来、重新下载）时马上解析。
    /// 重新下载时模板、语言从那一场原本的开始（不换成网站默认的「课堂／演讲」，5.8.0 发版前的 code review）
    init(text: String = "", retrying: Meeting? = nil) {
        self.text = text
        self.retrying = retrying?.id
        if let retrying {
            templateId = retrying.templateId
            language = retrying.meetingLanguage
        }
        refresh(after: .zero)
    }

    var ready: (link: EnterpriseShares.ShareLink, summary: EnterpriseShares.Summary)? {
        if case .ready(let link, let summary) = status { return (link, summary) }
        return nil
    }

    var media: (link: MediaLink, info: MediaInfo)? {
        if case .media(let link, let info) = status { return (link, info) }
        return nil
    }

    /// 「同意并继续」（R156.3）：记下同意的版本、时间，接着往下
    func acceptConsent() {
        guard consentChecked, case .needsConsent = status else { return }
        AppSettings.setMediaImportConsent(true)
        log.info("media import consent accepted")
        refresh(after: .zero)
    }

    /// 输入密码后再查一次
    func submitPassword() {
        guard !password.isEmpty else { return }
        refresh(after: .zero, password: password)
    }

    private func refresh(after delay: Duration, password: String? = nil) {
        task?.cancel()
        let value = text
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { status = .empty; return }
        status = .waiting
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            guard let pasted = EnterpriseShares.parsePastedLink(value) else {
                // 看起来是分享的网址却认不得（复制不完整、服务器不是 https）：说明，不当成视频网址交给 yt-dlp
                if EnterpriseShares.looksLikeShareLink(value) { status = .failed(EnterpriseShares.incompleteShareLinkMessage); return }
                guard let media = MediaLink.parse(value) else { status = .invalid; return }
                await resolveMedia(media)
                return
            }
            let host = EnterpriseServer.displayHost(pasted.server)
            status = .loading(host: host)
            do {
                let (link, summary) = try await EnterpriseShares.resolve(pasted, password: password)
                guard !Task.isCancelled else { return }
                status = .ready(link, summary)
            } catch EnterpriseServer.Failure.server(let kind, _) where kind == "password_required" || kind == "wrong_password" {
                guard !Task.isCancelled else { return }
                status = .needsPassword(host: host, wrong: kind == "wrong_password" && password != nil)
            } catch EnterpriseServer.Failure.loginExpired {
                guard !Task.isCancelled else { return }
                status = .failed(String(localized: "要先在「设置 → 账号」登录 \(host)，才打得开这个分享"))
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled, !(error is CancellationError) else { return }
                status = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() { task?.cancel() }

    /// 视频、音档的网址（design §131.2～§131.4）：同意 → 需要时下载 yt-dlp → 读信息
    private func resolveMedia(_ media: MediaLink) async {
        guard AppSettings.mediaImportConsented else { status = .needsConsent(media); return }
        let site = MediaLink.siteName(media.url)
        do {
            let info: MediaInfo
            switch media {
            case .direct(let url):
                status = .loadingMedia(host: site)
                info = await Self.directInfo(url)
            case .site(let url):
                status = MediaTool.isInstalled ? .loadingMedia(host: site) : .installingTool(received: 0, total: 0)
                // 百分比变了才回主线程（URLSession 的回呼很密）
                let last = OSAllocatedUnfairLock(initialState: -1)
                try await MediaTool.ensureReady { received, total in
                    let percent = total > 0 ? Int(received * 100 / total) : -2
                    guard last.withLock({ old in
                        guard old != percent else { return false }
                        old = percent
                        return true
                    }) else { return }
                    Task { @MainActor [weak self] in self?.toolProgress(received, total) }
                }
                guard !Task.isCancelled else { return }
                status = .loadingMedia(host: site)
                info = try await MediaTool.probe(url)
            }
            guard !Task.isCancelled else { return }
            if info.isPlaylist { status = .failed(String(localized: "这是播放清单或频道：请贴其中一支视频的网址")); return }
            if info.isLive { status = .failed(String(localized: "直播中、还没开始的视频不能导入")); return }
            if retrying == nil { templateId = media.isDirect ? AppSettings.defaultTemplate : "lecture" }
            status = .media(media, info)
        } catch {
            guard !Task.isCancelled, (error as? URLError)?.code != .cancelled, !(error is CancellationError) else { return }
            status = .failed(MediaTool.describe(error))
        }
    }

    /// 下载 yt-dlp 的进度：百分比变了才设（值真的变了才设，CLAUDE.md 的坑）
    private func toolProgress(_ received: Int64, _ total: Int64) {
        switch status {
        case .installingTool(let old, let oldTotal):
            guard total == 0 || oldTotal == 0 || received * 100 / max(total, 1) != old * 100 / max(oldTotal, 1) else { return }
        case .loadingMedia: break   // 每天检查新版时换新版：也显示进度
        default: return
        }
        status = .installingTool(received: received, total: total)
    }

    /// 直接的链接：不先连接（是网页的话下载时才知道，说「这个网址是网页」）；标题用文件名
    private static func directInfo(_ url: URL) async -> MediaInfo {
        let name = (url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.deletingPathExtension().lastPathComponent)
        return MediaInfo(title: name.isEmpty ? MediaLink.siteName(url) : name, site: MediaLink.siteName(url))
    }
}
