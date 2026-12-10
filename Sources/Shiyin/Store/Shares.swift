import AppKit
import CryptoKit
import Foundation

/// 分享窗口开着的会议（design §99.4）
struct ShareTarget: Identifiable, Equatable {
    var meetingId: Int64
    /// 直接打开「用 email 寄出」那一页（DEBUG 的 shareopensheet … email）
    var email = false
    var id: Int64 { meetingId }
}

/// 通过企业服务器分享会议（R125、design §99.4）：分享、名单、链接、期限、更新内容、停止分享；与我分享、导入、shiyin://share
extension AppModel {
    /// 公司的服务器有开分享、登录了（R125.7）；否则分享窗口只有「用文件分享…」
    var sharing: EnterpriseShares.Sharing? {
        let server = EnterpriseServer.shared
        guard server.isSignedIn, let sharing = server.account?.sharing, sharing.enabled else { return nil }
        return sharing
    }

    /// meeting_shares 的 server 字段：目前登录的服务器
    private var shareServer: String? { EnterpriseServer.shared.savedURL?.absoluteString }

    /// 这场在目前的服务器分享过的 id（新的在前）
    func shareId(_ meetingId: Int64) -> String? {
        guard let server = shareServer else { return nil }
        return (try? db.shareIds(meetingId, server: server))?.first
    }

    // MARK: 分享者

    /// 会议页、分享窗口打开时问一次服务器（D212）：过期、被撤销（not_found）就忘掉这一列
    func loadShareDetail(_ meetingId: Int64) async {
        guard sharing != nil, let server = shareServer, let id = shareId(meetingId) else {
            shareDetails[meetingId] = nil
            return
        }
        do {
            shareDetails[meetingId] = try await EnterpriseShares.detail(id)
        } catch EnterpriseServer.Failure.server(kind: "not_found", _) {
            try? db.forgetShare(server: server, shareId: id)
            shareDetails[meetingId] = nil
        } catch {
            log.error("share detail failed: \(error.localizedDescription)")
        }
    }

    /// 要带的内容（R125.2）：不带录音时没有 audio、不带我的笔记时 userNotes 是空的、不带文件时没有参考文件和画面
    nonisolated static func apply(_ contents: EnterpriseShares.Contents, to bundle: ExportBundle) -> ExportBundle {
        var b = bundle
        if !contents.audio { b.meeting.audioFile = "" }
        if !contents.userNotes { b.meeting.userNotes = "" }
        if !contents.documents {
            b.documents = []
            b.screens = []
        }
        return b
    }

    /// 打包（背景）：tmp 里的 .shiyin、大小、SHA-256
    private func sharePackage(_ meetingId: Int64, contents: EnterpriseShares.Contents) async throws -> (URL, Int64, String) {
        let bundle = Self.apply(contents, to: try exportBundle(meetingId: meetingId))
        let url = Paths.tmpDir.appendingPathComponent("share-\(UUID().uuidString).shiyin")
        return try await Task.detached(priority: .userInitiated) {
            try MeetingPackage.export(bundle, to: url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            var bytes: Int64 = 0
            while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                hash.update(data: chunk)
                bytes += Int64(chunk.count)
            }
            return (url, bytes, hash.finalize().map { String(format: "%02x", $0) }.joined())
        }.value
    }

    private func shareMeetingInfo(_ meetingId: Int64) throws -> EnterpriseShares.MeetingInfo {
        guard let m = try db.meeting(meetingId) else { throw ExportError.meetingGone }
        return EnterpriseShares.MeetingInfo(title: m.displayTitle, meetingDate: m.meetingDate, durationSeconds: m.durationSeconds, language: m.language)
    }

    /// 「分享」（R125.2）：打包、上传、记下来，再加名单、建链接。回传没加进名单的邮箱（放回字段让人改）；
    /// 没传完（取消、失败）的分享请服务器删掉，不留半套
    /// password：链接是「知道链接和密码的人」时的密码；viewOnly：只能看，不能下载或导入（R137）
    func shareMeeting(_ meetingId: Int64, emails: [String], link: String?, password: String? = nil, days: Int?, contents: EnterpriseShares.Contents,
                      viewOnly: Bool = false) async -> [String] {
        guard sharing != nil, let server = shareServer, !shareBusy else { return emails }
        shareBusy = true
        shareProgress = 0
        defer { shareBusy = false; shareProgress = nil }
        var created: String?
        let id: String
        do {
            let (file, bytes, sha) = try await sharePackage(meetingId, contents: contents)
            defer { try? FileManager.default.removeItem(at: file) }
            if let max = sharing?.maxBytes, bytes > max {
                let size = ByteCountFormatter.string(fromByteCount: max, countStyle: .file)
                errorMessage = EnterpriseServer.named(String(localized: "这场会议超过公司的服务器一场的上限（\(size)），可以不带录音再试"),
                                                      cloud: String(localized: "这场会议超过拾音云端一场的上限（\(size)），可以不带录音再试"))
                return emails
            }
            try Task.checkCancellation()
            let body = EnterpriseShares.createBody(meeting: try shareMeetingInfo(meetingId), contents: contents, bytes: bytes, sha256: sha, expiresInDays: days,
                                                   viewOnly: viewOnly)
            id = try await EnterpriseShares.create(body)
            created = id
            try await EnterpriseShares.upload(id, file: file, bytes: bytes) { [weak self] value in Task { @MainActor in self?.shareProgress = value } }
            try db.recordShare(meetingId, server: server, shareId: id)
            UsageStats.shared.shareEvent("shared")
        } catch {
            if let created { Task { try? await EnterpriseShares.stop(created) } }
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
            return emails
        }
        var back: [String] = []
        if !emails.isEmpty {
            do { _ = try await EnterpriseShares.addRecipients(id, emails: emails) } catch {
                errorMessage = error.localizedDescription
                back = emails
            }
        }
        if let link {
            do { _ = try await EnterpriseShares.setLink(id, access: link, password: link == "password" ? password : nil) } catch { errorMessage = error.localizedDescription }
        }
        await loadShareDetail(meetingId)
        return back
    }

    /// 「更新分享的内容」（R125.4）：照原本带的内容重新打包上传，名单、链接不变
    func updateShareContents(_ meetingId: Int64) async {
        guard let id = shareId(meetingId), let detail = shareDetails[meetingId], !shareBusy else { return }
        shareBusy = true
        shareProgress = 0
        defer { shareBusy = false; shareProgress = nil }
        do {
            let (file, bytes, sha) = try await sharePackage(meetingId, contents: detail.contents)
            defer { try? FileManager.default.removeItem(at: file) }
            let body = EnterpriseShares.createBody(meeting: try shareMeetingInfo(meetingId), contents: detail.contents, bytes: bytes, sha256: sha, expiresInDays: nil)
            try await EnterpriseShares.startVersion(id, body: body)
            try await EnterpriseShares.upload(id, file: file, bytes: bytes) { [weak self] value in Task { @MainActor in self?.shareProgress = value } }
            noticeMessage = String(localized: "已更新分享的内容")
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        await loadShareDetail(meetingId)
    }

    /// 回传没加进去的邮箱（服务器拒绝时放回字段）
    func addShareRecipients(_ meetingId: Int64, emails: [String]) async -> [String] {
        guard let id = shareId(meetingId), !emails.isEmpty else { return emails }
        var back: [String] = []
        do { _ = try await EnterpriseShares.addRecipients(id, emails: emails) } catch {
            errorMessage = error.localizedDescription
            back = emails
        }
        await loadShareDetail(meetingId)
        return back
    }

    func removeShareRecipient(_ meetingId: Int64, email: String) async {
        guard let id = shareId(meetingId) else { return }
        do { try await EnterpriseShares.removeRecipient(id, email: email) } catch { errorMessage = error.localizedDescription }
        await loadShareDetail(meetingId)
    }

    /// access 是 nil 时停止链接
    /// password：换成密码链接、改密码时带（R137.1）
    func setShareLink(_ meetingId: Int64, access: String?, password: String? = nil) async {
        guard let id = shareId(meetingId) else { return }
        do {
            if let access { _ = try await EnterpriseShares.setLink(id, access: access, password: password) } else { try await EnterpriseShares.deleteLink(id) }
            if password != nil { noticeMessage = String(localized: "已设置链接的密码") }
        } catch { errorMessage = error.localizedDescription }
        await loadShareDetail(meetingId)
    }

    /// 只能看，不能下载或导入（R137.2）
    func setShareViewOnly(_ meetingId: Int64, _ on: Bool) async {
        guard let id = shareId(meetingId) else { return }
        do { shareDetails[meetingId] = try await EnterpriseShares.setViewOnly(id, on) } catch { errorMessage = error.localizedDescription }
    }

    func setShareExpiry(_ meetingId: Int64, days: Int?) async {
        guard let id = shareId(meetingId) else { return }
        do { shareDetails[meetingId] = try await EnterpriseShares.setExpiry(id, days: days) } catch { errorMessage = error.localizedDescription }
    }

    /// 「停止分享…」（R125.4）：服务器删掉这场，别人已经导入的不受影响
    func stopSharing(_ meetingId: Int64) async {
        guard let server = shareServer, let id = shareId(meetingId) else { return }
        do {
            try await EnterpriseShares.stop(id)
        } catch EnterpriseServer.Failure.server(kind: "not_found", _) {
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        try? db.forgetShare(server: server, shareId: id)
        UsageStats.shared.shareEvent("stopped")
        shareDetails[meetingId] = nil
        noticeMessage = String(localized: "已停止分享")
    }

    // MARK: 收到的人（R125.5）

    /// 看过的分享：id → 版本（新的、更新过的才通知）
    private var seenShares: [String: Int] {
        get { (UserDefaults.standard.dictionary(forKey: AppSettings.seenSharesKey) as? [String: Int]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: AppSettings.seenSharesKey) }
    }

    /// 查新的分享（启动、回到前景、每 15 分钟）；新的或更新过的送通知
    func refreshSharedWithMe(notify: Bool = true) async {
        guard sharing != nil else {
            sharedWithMe = []
            return
        }
        do {
            let items = try await EnterpriseShares.sharedWithMe()
            var seen = seenShares
            for item in items where seen[item.id].map({ item.version > $0 }) ?? true {
                if notify && item.isNew { notifier.sharedMeeting(item) }
                seen[item.id] = item.version
            }
            seenShares = seen.filter { id, _ in items.contains { $0.id == id } }
            sharedWithMe = items
            if let selected = selectedShared, !items.contains(where: { $0.id == selected }) { selectedShared = nil }
        } catch {
            log.error("shared-with-me failed: \(error.localizedDescription)")
        }
    }

    /// 查新的分享的时机（design §99.4）：启动、回到前景、每 15 分钟
    func startSharePolling() {
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshSharedWithMe()
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshSharedWithMe() }
        }
        notifier.onOpenShare = { [weak self] id in
            guard let self else { return }
            Task {
                await self.refreshSharedWithMe(notify: false)
                self.openWindowById?("main")
                self.selection = nil
                self.selectedShared = id
            }
        }
    }

    /// 「导入」：下载、导入成自己的一份、记下是谁分享的、回报服务器
    /// 「导入」「再导入一次」：replace 是 nil 时，之前导入的那份还在就先问（DEBUG 的 shareimport 直接指定）
    func importShared(_ item: EnterpriseShares.SharedItem, replace: Bool? = nil) async {
        guard let server = EnterpriseServer.shared.savedURL, !shareIsBusy() else { return }
        if item.viewOnly { openSharedOnWeb(item); return }
        let previous = (try? db.meetingsFromShare(item.id)) ?? []
        var replacing = false
        if !previous.isEmpty {
            guard let choice = replace ?? askReimport(String(localized: "再导入「\(item.title)」？"), detail: nil) else { return }
            replacing = choice
        }
        await importShare(EnterpriseShares.ShareLink(server: server, id: item.id, token: nil), from: item.from.display, bytes: item.bytes,
                          version: item.version, replacing: replacing ? previous : [], viaLink: false)
        await refreshSharedWithMe(notify: false)
    }

    /// 正在分享、更新或导入另一场时不开始（先说，不要等用户选完才没反应）
    private func shareIsBusy() -> Bool {
        guard shareBusy else { return false }
        errorMessage = String(localized: "正在传另一场会议，等它完成再试一次")
        return true
    }

    /// 之前导入的那份还在（R125.5）：取代（true，旧的移到垃圾桶）、另存一份（false）、取消（nil）
    private func askReimport(_ message: String, detail: String?) -> Bool? {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = [detail, String(localized: "之前导入的那份还在。取代的话，旧的那份会移到垃圾桶，30 天内可以还原；你在那份改过的地方不会带过来。")]
            .compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "取代之前导入的那份"))
        alert.addButton(withTitle: String(localized: "另存一份"))
        alert.addButton(withTitle: String(localized: "取消"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    func hideShared(_ id: String) async {
        do { try await EnterpriseShares.hide(id) } catch { errorMessage = error.localizedDescription }
        if selectedShared == id { selectedShared = nil }
        await refreshSharedWithMe(notify: false)
    }

    /// 下载、导入；replacing 是要换掉的旧的那几场（新的导入成功后才移到垃圾桶）。暂存档名带版本：下载到一半的文件只接同一版；
    /// 下载失败时留着（再按一次接着下载），封包读不出来时删掉（坏掉的文件不能一直接下去）
    private func importShare(_ link: EnterpriseShares.ShareLink, from: String, bytes: Int64, version: Int, replacing: [Int64], viaLink: Bool) async {
        guard !shareIsBusy() else { return }
        shareBusy = true
        shareProgress = 0
        defer { shareBusy = false; shareProgress = nil }
        let prefix = "shared-\(link.id)-v"
        let file = Paths.tmpDir.appendingPathComponent("\(prefix)\(version).shiyin")
        for old in (try? FileManager.default.contentsOfDirectory(atPath: Paths.tmpDir.path)) ?? [] where old.hasPrefix(prefix) && old != file.lastPathComponent {
            try? FileManager.default.removeItem(at: Paths.tmpDir.appendingPathComponent(old))
        }
        let downloaded: Int
        do {
            downloaded = try await EnterpriseShares.download(link, to: file, bytes: bytes, version: version) { [weak self] value in Task { @MainActor in self?.shareProgress = value } }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let meeting: Meeting
        do {
            let (db, folder) = (db, currentFolder)
            meeting = try await Task.detached(priority: .userInitiated) {
                try MeetingPackage.importPackage(file, db: db, folder: folder, shared: (from: from, id: link.id))
            }.value
        } catch {
            try? FileManager.default.removeItem(at: file)
            errorMessage = error.localizedDescription
            return
        }
        try? FileManager.default.removeItem(at: file)
        await EnterpriseShares.imported(link, version: downloaded)
        UsageStats.shared.shareEvent(viaLink ? "linkImported" : "imported")
        if !replacing.isEmpty { moveToTrash(replacing) }
        reload()
        showTrash = false
        selectedShared = nil
        selection = meeting.id
        noticeMessage = replacing.isEmpty ? String(localized: "已导入「\(meeting.displayTitle)」")
                                          : String(localized: "已导入「\(meeting.displayTitle)」，之前导入的那份移到垃圾桶了")
    }

    /// shiyin://share（网页的「用拾音打开」，R125.6）：先拿标题、分享者，问过再导入
    func openShareLink(_ url: URL) async {
        start()
        guard let link = EnterpriseShares.parseShareLink(url) else {
            errorMessage = String(localized: "这个分享的链接不对")
            return
        }
        guard !shareIsBusy() else { return }
        NSApp.activate()
        do {
            let summary = try await EnterpriseShares.summary(link)
            // 只能看（R137.2）：不导入，改开「从网址导入」，那里的按钮是「在网页上看」
            if summary.viewOnly { showLinkImport(url.absoluteString); return }
            if ((try? db.meetingsFromShare(link.id)) ?? []).isEmpty {
                let alert = NSAlert()
                alert.messageText = Self.linkImportQuestion(summary)
                alert.informativeText = String(localized: "来自 \(EnterpriseServer.displayHost(link.server))。导入后是你自己的一份，可以编辑、刷新。")
                alert.addButton(withTitle: String(localized: "导入"))
                alert.addButton(withTitle: String(localized: "取消"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            await importFromLink(link, summary: summary)
        } catch EnterpriseServer.Failure.server(let kind, _) where kind == "password_required" || kind == "wrong_password" {
            // 密码链接（R137.1）：改开「从网址导入」，在那里输入密码
            showLinkImport(url.absoluteString)
        } catch EnterpriseServer.Failure.loginExpired {
            errorMessage = String(localized: "要先在「设置 → 账号」登录 \(EnterpriseServer.displayHost(link.server))，才打得开这个分享")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 「在网页上看」（R137.2）：名单上的人的网页版（要登录）
    func openSharedOnWeb(_ item: EnterpriseShares.SharedItem) {
        guard let server = EnterpriseServer.shared.savedURL else { return }
        NSWorkspace.shared.open(EnterpriseShares.ShareLink(server: server, id: item.id, token: nil).webURL)
    }

    /// 打开「从网址导入」（R135）；主窗口关着时先打开
    func showLinkImport(_ text: String = "") {
        openMainWindow?()
        linkImport = LinkImport(text: text)
    }

    /// 链接的分享确认要导入之后（shiyin://share 问过、「从网址导入」的预览按了「导入」）：之前导入的那份还在时问取代或另存（R125.5）
    func importFromLink(_ link: EnterpriseShares.ShareLink, summary: EnterpriseShares.Summary) async {
        guard !shareIsBusy() else { return }
        let previous = (try? db.meetingsFromShare(link.id)) ?? []
        var replacing: [Int64] = []
        if !previous.isEmpty {
            guard let choice = askReimport(Self.linkImportQuestion(summary),
                                           detail: String(localized: "来自 \(EnterpriseServer.displayHost(link.server))。")) else { return }
            if choice { replacing = previous }
        }
        await importShare(link, from: summary.from.display, bytes: summary.bytes, version: summary.version, replacing: replacing, viaLink: true)
    }

    /// 「导入王小明分享的「周会」？」
    static func linkImportQuestion(_ summary: EnterpriseShares.Summary) -> String {
        String(localized: "导入\(summary.from.display)分享的「\(summary.title)」？")
    }
}

extension AppModel {
    /// 侧栏点「与我分享」的一场：右边换成预览
    func selectShared(_ id: String) {
        selection = nil
        listSelection = []
        selectedShared = id
    }

    /// 「与我分享」的右键和「⋯」（R125.5）
    func sharedMenu(_ item: EnterpriseShares.SharedItem) -> [MenuEntry] {
        // 只能看的分享（R137.2）：第一项换成「在网页上看」
        [item.viewOnly ? .action(String(localized: "在网页上看"), icon: "safari") { self.openSharedOnWeb(item) }
                       : .action(item.importedVersion == nil ? String(localized: "导入") : String(localized: "再导入一次"), icon: "square.and.arrow.down") {
            Task { await self.importShared(item) }
         },
         .divider,
         .action(String(localized: "从清单移除"), icon: "minus.circle") { Task { await self.hideShared(item.id) } }]
    }
}

// MARK: 用 email 寄出（R125.11、design §99.4、D225）

/// 附件的种类：会议记录 PDF、Word，整场会议 .shiyin
enum EmailAttachment: String, CaseIterable, Identifiable {
    case pdf, docx, shiyin
    var id: String { rawValue }
    var needsNotes: Bool { self != .shiyin }

    /// 上次勾的（AppSettings.emailShareItems），没存过是只有 PDF
    static var saved: Set<EmailAttachment> {
        get {
            guard let raw = UserDefaults.standard.stringArray(forKey: AppSettings.emailShareItems) else { return [.pdf] }
            return Set(raw.compactMap(EmailAttachment.init(rawValue:)))
        }
        set { UserDefaults.standard.set(allCases.filter(newValue.contains).map(\.rawValue), forKey: AppSettings.emailShareItems) }
    }
}

/// 邮件的主旨、内文（跟着界面语言；Windows 的 EmailDraft 一样的字）
enum EmailDraft {
    static let siteURL = "https://shiyin.weibuilds.com"   // l10n-skip

    static func subject(_ meeting: Meeting) -> String { meeting.displayTitle }

    static func body(_ meeting: Meeting, package: Bool) -> String {
        var text = String(localized: "附件是「\(meeting.displayTitle)」（\(meeting.meetingDate)）的会议记录。")
        if package {
            text += "\n\n" + String(localized: ".shiyin 用拾音打开可以导入整场会议（逐字稿、录音、说话者）。还没有拾音：\(siteURL)")
        }
        return text
    }

    /// 附件太大的提醒（很多邮箱收不了超过 20 MB 的信）
    static let warnBytes: Int64 = 20 * 1_000_000
}

extension AppModel {
    /// 做附件：tmp/email-<uuid>/ 里用导出的文件名；会议记录 PDF、Word、封包都同导出
    func emailAttachments(_ meetingId: Int64, items: Set<EmailAttachment>, progress: (@Sendable (Double) -> Void)? = nil) async throws -> [URL] {
        guard let meeting = try db.meeting(meetingId) else { throw ExportError.meetingGone }
        let dir = Paths.tmpDir.appendingPathComponent("email-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ordered = EmailAttachment.allCases.filter(items.contains)
        var files: [URL] = []
        for (index, item) in ordered.enumerated() {
            let (exportItem, format): (ExportItem, String) = switch item {
            case .pdf: (.notes, "pdf")
            case .docx: (.notes, "docx")
            case .shiyin: (.package, "shiyin")
            }
            let url = dir.appendingPathComponent(suggestedFilename(exportItem, format: format, meeting: meeting))
            let base = Double(index) / Double(ordered.count), span = 1 / Double(ordered.count)
            try await export(exportItem, format: format, times: true, speakers: true, meetingId: meetingId, to: url) { value in progress?(base + span * value) }
            files.append(url)
        }
        progress?(1)
        return files
    }

    /// 「写 email…」：做附件、太大先问，打开邮件 app 的新邮件；回传有没有打开（取消、失败是 false）
    @discardableResult
    func emailShare(_ meetingId: Int64, items: Set<EmailAttachment>) async -> Bool {
        guard !shareIsBusy(), !items.isEmpty, let meeting = try? db.meeting(meetingId) else { return false }
        shareBusy = true
        shareProgress = 0
        defer { shareBusy = false; shareProgress = nil }
        let files: [URL]
        do {
            files = try await emailAttachments(meetingId, items: items) { [weak self] value in Task { @MainActor in self?.shareProgress = value } }
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        // 做附件时关掉了分享窗口（取消、✕、Esc）：不问、不开邮件 app
        if Task.isCancelled { return false }
        let bytes = files.reduce(Int64(0)) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? NSNumber)?.int64Value ?? 0) }
        if bytes > EmailDraft.warnBytes {
            let alert = NSAlert()
            alert.messageText = String(localized: "附件有 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))，很多邮箱收不了超过 20 MB 的信")
            alert.informativeText = String(localized: "可以不附 .shiyin（录音在里面），或用公司的服务器分享。")
            alert.addButton(withTitle: String(localized: "照样写 email"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        let body = EmailDraft.body(meeting, package: items.contains(.shiyin))
        let payload: [Any] = [body] + files
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: payload) {
            service.subject = EmailDraft.subject(meeting)
            service.perform(withItems: payload)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(files)
            noticeMessage = String(localized: "找不到邮件 app，附件在这个文件夹，可以拖进邮件里")
        }
        return true
    }
}
