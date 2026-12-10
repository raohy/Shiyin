import AVFoundation
import Foundation

/// 从网址导入视频、音档（R156、design §131）
enum MediaImport {
    /// 使用说明的版本（R156.3）：说明改了就加一，用户要重新同意
    static let consentVersion = 1

    enum Failure: LocalizedError, Equatable {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }

    /// 撤回同意后，排着的下载、「重新下载」都不跑（R156.3）
    static var withdrawnMessage: String { String(localized: "已撤回从网址导入的同意：要下载的话，按「重新下载」再同意一次") }

    /// 下载工作的内容（design §131.5）
    struct Payload: Codable, Equatable {
        var url: String
        var direct: Bool
    }

    /// 下载下来的文件拾音读得了（有音轨、长度大于 0）才收（design §131.5）
    static func isReadable(_ file: URL) async -> Bool {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              let duration = try? await asset.load(.duration) else { return false }
        return duration.seconds.isFinite && duration.seconds > 0
    }
}

/// 粘贴的网址：直接的音档、视频链接，或交给 yt-dlp 的网站（design §131.1）
enum MediaLink: Equatable {
    case direct(URL)
    case site(URL)

    var url: URL {
        switch self {
        case .direct(let url), .site(let url): return url
        }
    }

    var isDirect: Bool { if case .direct = self { return true }; return false }

    /// 拾音读得了的扩展名：网址结尾是这些就直接下载；导入文件读不到类型时（`AppModel.isMedia`）也用这份
    nonisolated static let directExtensions: Set<String> = ["mp3", "m4a", "wav", "aac", "flac", "mp4", "mov", "m4v", "caf", "aif", "aiff"]

    /// 文字里第一个 http、https 网址（取法同分享网址，R135.4）；拾音分享的网址先由 `EnterpriseShares.parsePastedLink` 认
    nonisolated static func parse(_ text: String) -> MediaLink? {
        for candidate in EnterpriseShares.urlCandidates(text) where !candidate.lowercased().hasPrefix("shiyin://") {
            guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host(percentEncoded: false), !host.isEmpty else { continue }
            return directExtensions.contains(url.pathExtension.lowercased()) ? .direct(url) : .site(url)
        }
        return nil
    }

    /// 显示、log 用的网站名称：主机去掉 www.、m.（log 只写这个，不写完整网址，R156.10）
    nonisolated static func siteName(_ url: URL) -> String {
        var host = (url.host(percentEncoded: false) ?? "").lowercased()
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        return host
    }
}

/// 预览看到的信息（design §131.4）
struct MediaInfo: Equatable, Sendable {
    var title: String
    var duration: Double?
    var uploader: String?
    /// yyyy-MM-dd
    var uploadDate: String?
    var site: String
    var isPlaylist = false
    var isLive = false

    /// `yt-dlp -J` 的输出
    nonisolated static func decode(_ data: Data, url: URL) -> MediaInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let type = object["_type"] as? String
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var date: String?
        if let raw = object["upload_date"] as? String, raw.count == 8, raw.allSatisfy(\.isNumber) {
            date = "\(raw.prefix(4))-\(raw.dropFirst(4).prefix(2))-\(raw.suffix(2))"
        }
        let uploader = ((object["uploader"] as? String) ?? (object["channel"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let live = object["live_status"] as? String
        return MediaInfo(title: title.isEmpty ? MediaLink.siteName(url) : title,
                         duration: (object["duration"] as? NSNumber)?.doubleValue,
                         uploader: uploader?.isEmpty == false ? uploader : nil,
                         uploadDate: date,
                         site: MediaLink.siteName(url),
                         isPlaylist: type == "playlist" || type == "multi_video",
                         isLive: live == "is_live" || live == "is_upcoming" || (object["is_live"] as? Bool) == true)
    }
}

/// yt-dlp：同意后第一次用到时在 app 里下载官方发布档、比对 SHA-256，每天最多检查一次新版（R156.4、design §131.3）
enum MediaTool {
    nonisolated static let assetName = "yt-dlp_macos"
    nonisolated static let releasesURL = "https://github.com/yt-dlp/yt-dlp/releases"

    nonisolated static var directory: URL { Paths.home.appendingPathComponent("tools", isDirectory: true) }

    nonisolated static var executable: URL {
        #if DEBUG
        // -debugToolDirectory 里有 yt-dlp 时用那一个（假的，测错误，design §131.7）
        if let debugDir = UserDefaults.standard.string(forKey: "debugToolDirectory"), !debugDir.isEmpty {
            let path = (debugDir as NSString).appendingPathComponent("yt-dlp")
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        #endif
        return directory.appendingPathComponent("yt-dlp")
    }

    nonisolated static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    /// 设置「模型与空间」显示的大小
    nonisolated static var installedSize: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: executable.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// `SHA2-256SUMS` 里那个文件名的 SHA-256（小写）
    nonisolated static func expectedHash(_ sums: String, asset: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let name = parts.last!.hasPrefix("*") ? parts.last!.dropFirst() : parts.last!
            if name == asset { return parts[0].lowercased() }
        }
        return nil
    }

    /// 最新版的版本号：`releases/latest` 转址到 `…/tag/<版本>`（不用 API，没有次数限制）
    static func latestVersion() async throws -> String {
        var request = URLRequest(url: URL(string: "\(releasesURL)/latest")!)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 20
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let final = response.url, final.pathComponents.contains("tag"), let tag = final.pathComponents.last, !tag.isEmpty, tag != "tag" else {
            throw MediaImport.Failure.message(String(localized: "读不到 yt-dlp 的最新版本，请稍后再试"))
        }
        return tag
    }

    private static var cachedVersion: (path: String, modified: Date, version: String)?

    /// 装的版本（`yt-dlp --version`）：记在内存，文件换了才再跑（design §131.3；每次启动要解开约 30 MB）
    static func installedVersion() async -> String? {
        guard isInstalled else { return nil }
        let path = executable.path
        let modified = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
        if let cached = cachedVersion, cached.path == path, cached.modified == modified { return cached.version }
        let result = try? await Subprocess(executable, ["--version"]).run(timeout: 30)
        guard let result, result.succeeded else { return nil }
        let text = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        cachedVersion = (path, modified, text)
        return text
    }

    /// 下载这一版、比对官方的 SHA-256，对了才换上去（design §131.3）
    static func install(version: String, onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let base = "\(releasesURL)/download/\(version)/"
        let work = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: work) }
        let sumsFile = work.appendingPathComponent("SHA2-256SUMS")
        let sums = try await FileDownloader(destination: sumsFile) { _, _ in }.run(URL(string: base + "SHA2-256SUMS")!)
        guard sums.status == 200, let text = try? String(contentsOf: sumsFile, encoding: .utf8),
              let expected = expectedHash(text, asset: assetName) else {
            throw MediaImport.Failure.message(String(localized: "下载 yt-dlp 失败：读不到官方的检查码"))
        }
        let file = work.appendingPathComponent(assetName)
        let response = try await FileDownloader(destination: file, onProgress: onProgress).run(URL(string: base + assetName)!)
        guard response.status == 200 else { throw MediaImport.Failure.message(String(localized: "下载 yt-dlp 失败（HTTP \(response.status)）")) }
        let hash = try await Task.detached { try ModelStore.sha256(file) }.value
        guard hash == expected else { throw MediaImport.Failure.message(String(localized: "下载的 yt-dlp 跟官方的检查码不符，没有使用")) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("yt-dlp")
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: file)
        } else {
            try FileManager.default.moveItem(at: file, to: target)
        }
        UserDefaults.standard.set(Date(), forKey: AppSettings.mediaToolCheckedAtKey)
        log.info("yt-dlp \(version, privacy: .public) installed")
    }

    /// 没装就装最新版；装了就每天最多检查一次新版（force：下载失败后强制检查）。回传有没有换新版。
    /// 新版下载失败照用旧的（已经装了的话）
    @discardableResult
    static func ensureReady(force: Bool = false, onProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "debugToolDirectory").map({ FileManager.default.isExecutableFile(atPath: ($0 as NSString).appendingPathComponent("yt-dlp")) }) == true {
            return false
        }
        #endif
        guard isInstalled else {
            try await install(version: try await latestVersion(), onProgress: onProgress)
            return true
        }
        let last = UserDefaults.standard.object(forKey: AppSettings.mediaToolCheckedAtKey) as? Date ?? .distantPast
        guard force || Date().timeIntervalSince(last) > 24 * 3600 else { return false }
        do {
            let latest = try await latestVersion()
            UserDefaults.standard.set(Date(), forKey: AppSettings.mediaToolCheckedAtKey)
            guard await installedVersion() != latest else { return false }
            try await install(version: latest, onProgress: onProgress)
            return true
        } catch {
            log.error("yt-dlp update check failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func remove() {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("yt-dlp"))
        UserDefaults.standard.removeObject(forKey: AppSettings.mediaToolCheckedAtKey)
    }

    /// 预览（design §131.4）：`-J`，播放清单只列不展开
    static func probe(_ url: URL) async throws -> MediaInfo {
        let result = try await Subprocess(executable, ["--no-config", "--no-warnings", "-J", "--no-playlist", "--flat-playlist", url.absoluteString])
            .run(timeout: 90)
        guard result.succeeded, let info = MediaInfo.decode(result.stdout, url: url) else {
            throw MediaImport.Failure.message(explain(result.stderr))
        }
        return info
    }

    /// 只下载声音、双声道以内（design §131.5；2026-12-08 实测只写 m4a 会挑到 5.1 声道）；Podcast 这类只有 mp3 的也收，
    /// 都没有才下载小的视频。webm、opus 拾音读不了，不选
    nonisolated static let formatSelector =
        "bestaudio[ext=m4a][audio_channels<=2]/bestaudio[acodec^=mp4a][audio_channels<=2]/bestaudio[ext=m4a]"
        + "/bestaudio[ext=mp3]/bestaudio[ext=aac]/bestaudio[ext=flac]/bestaudio[ext=wav]/best[ext=mp4][height<=480]/best[ext=mp4]"

    nonisolated static func downloadArguments(_ url: URL, into directory: URL) -> [String] {
        ["--no-config", "--no-warnings", "--no-playlist", "-f", formatSelector,
         "-o", directory.appendingPathComponent("media.%(ext)s").path,
         "--newline", "--progress",
         "--progress-template", "download:SHIYIN %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s",
         "--print", "after_move:FILE %(filepath)s", "--no-simulate", "--no-mtime", url.absoluteString]
    }

    enum OutputLine: Equatable {
        case progress(Double)
        case file(String)
    }

    /// 下载时标准输出的一行：`SHIYIN 已下载 总数 估计`（NA 跳过）、`FILE 路径`
    nonisolated static func parseLine(_ line: String) -> OutputLine? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("FILE ") { return .file(String(text.dropFirst(5))) }
        guard text.hasPrefix("SHIYIN ") else { return nil }
        let parts = text.split(separator: " ").dropFirst().map { Double($0) }
        guard parts.count == 3, let received = parts[0], let total = parts[1] ?? parts[2], total > 0 else { return nil }
        return .progress(min(1, max(0, received / total)))
    }

    /// yt-dlp 下载失败：retryable 是可能 yt-dlp 太旧（网站改了），值得强制检查一次新版再试；
    /// 网址本身的问题（要登录、地区、直播、不存在）和网络断线换新版也没用（design §131.3）
    struct ToolFailure: LocalizedError, Equatable {
        var message: String
        var retryable: Bool
        var errorDescription: String? { message }
    }

    nonisolated static func failure(_ stderr: String) -> ToolFailure {
        let (message, retryable) = classify(stderr)
        return ToolFailure(message: message, retryable: retryable)
    }

    /// yt-dlp 的错误说成人话（R156.9、design §131.4）：看最后一行 `ERROR:`
    nonisolated static func explain(_ stderr: String) -> String { classify(stderr).message }

    private nonisolated static func classify(_ stderr: String) -> (message: String, retryable: Bool) {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let error = lines.last { $0.hasPrefix("ERROR:") } ?? lines.last ?? ""
        let lower = error.lowercased()
        func has(_ words: String...) -> Bool { words.contains { lower.contains($0) } }
        // 新开的网站、改版的网站：新版的 yt-dlp 可能就支持了
        if has("unsupported url") { return (String(localized: "拾音不支持这个网站的网址"), true) }
        if has("sign in", "login", "log in", "members", "cookies", "age-restricted", "confirm your age") {
            return (String(localized: "这部视频要登录才看得到，拾音没办法下载"), false)
        }
        // 地区限制的消息常常也有 unavailable，要先看
        if has("not available in your country", "geo-restricted", "geo restricted", "your region") {
            return (String(localized: "这部视频在这个地区看不到"), false)
        }
        if has("live event", "is live", "premieres", "live stream") { return (String(localized: "直播中、还没开始的视频不能导入"), false) }
        if has("private video", "unavailable", "does not exist", "removed", "not found", "http error 404") {
            return (String(localized: "视频不存在、被删除或不公开"), false)
        }
        if has("requested format is not available", "no video formats") { return (String(localized: "这个网址没有拾音读得了的声音格式"), true) }
        // 连不上网络（DNS、逾时）换新版没用；其他「下载不到」（例如网站回 403）常常是 yt-dlp 太旧
        if has("getaddrinfo", "nodename nor servname", "name or service not known", "timed out", "network is unreachable",
               "connection refused", "connection reset", "no route to host") {
            return (String(localized: "网络连不上，请确认网络再试一次"), false)
        }
        var detail = error.hasPrefix("ERROR:") ? String(error.dropFirst(6)).trimmingCharacters(in: .whitespaces) : error
        if detail.hasPrefix("["), let close = detail.firstIndex(of: "]") {
            detail = String(detail[detail.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if detail.isEmpty { return (String(localized: "下载失败"), true) }
        return (String(localized: "下载失败：\(String(detail.prefix(200)))"), true)
    }

    /// 下载工具、直接链接的错误说成人话：网络的错误（没有网络、连不上 GitHub）一律是「网络连不上」（R156.9）
    nonisolated static func describe(_ error: Error) -> String {
        if let failure = error as? MediaImport.Failure, case .message(let text) = failure { return text }
        if let failure = error as? ToolFailure { return failure.message }
        if error is CancellationError { return String(localized: "已取消") }
        if let url = error as? URLError {
            return url.code == .cancelled ? String(localized: "已取消") : String(localized: "网络连不上，请确认网络再试一次")
        }
        return error.localizedDescription
    }
}
