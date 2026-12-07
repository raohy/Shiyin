import AppKit
import CryptoKit
import Foundation

/// 会议中的画面（design §83、R109）：录音中截屏、粘贴、拖进来；回看时放大、改时间、删除
extension AppModel {
    // MARK: 加入

    /// ⌃⌥⌘S、录音岛、录音画面的「截屏」、⌘⇧S：时间是按下去那一刻的录音时间（design §83.2）
    func captureScreen() {
        guard recorder.isRecording, let meetingId = recorder.meetingId else { return }
        let at = recorder.elapsed
        Task {
            do {
                let image = try await ScreenShot.capture()
                screenshotProblem = nil
                addScreens([image], at: at, to: meetingId, captured: true)
            } catch let failure as ScreenShot.Failure {
                screenshotProblem = failure
                RecordingIsland.shared.showScreenshotProblem()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 粘贴（⌘V）、拖进录音画面：录音中那场用当下的录音时间，会后用播放的位置（R109.2）。回传有没有接手
    @discardableResult
    func addScreensHere(_ images: [CGImage]) -> Bool {
        guard !images.isEmpty, let target = screenTarget else { return false }
        addScreens(images, at: target.at, to: target.meetingId)
        return true
    }

    /// 现在加画面会加到哪一场、哪个时间：录音中、正在看录音的那场时是录音时间；
    /// 其他时候是选中的会议（逐字稿、会议记录标签页）的播放位置。垃圾桶里的、正在看别的标签页时不加
    var screenTarget: (meetingId: Int64, at: Double)? {
        if recorder.isRecording, let id = recorder.meetingId, selection == id { return (id, recorder.elapsed) }
        guard let detail, let id = detail.meeting.id, detail.meeting.deletedAt == nil,
              tab == .transcript || tab == .summary else { return nil }
        return (id, player.isLoaded ? player.currentTime : 0)
    }

    /// 一张一张存（JPEG、documents/<id>/screen.jpg），存好就显示；文字识别在背景做，完成后补上文字和搜索索引
    func addScreens(_ images: [CGImage], at: Double, to meetingId: Int64, captured: Bool = false) {
        guard !images.isEmpty, let meeting = try? db.meeting(meetingId) else { return }
        let language = meeting.meetingLanguage
        let db = db
        Task {
            var added = 0
            for image in images {
                let box = ImageBox(image)
                let screen: MeetingDocument
                do {
                    screen = try await Task.detached(priority: .userInitiated) {
                        try ScreenStore.save(box.image, at: at, meetingId: meetingId, db: db)
                    }.value
                } catch ScreenStore.Failure.duplicate {
                    noticeMessage = String(localized: "这张画面已经加过了")
                    continue
                } catch {
                    errorMessage = String(localized: "没办法存这张画面：\(error.localizedDescription)")
                    continue
                }
                added += 1
                guard let id = screen.id else { continue }
                readingScreens.insert(id)
                if selection == meetingId { reloadDetail(.documents) }
                if captured { screenCaptured(box.image, at: at) }
                Task {
                    let text = await Task.detached(priority: .utility) {
                        (try? DocumentReader.recognize(box.image, orientation: .up, language: language)).map(DocumentReader.normalize) ?? ""
                    }.value
                    try? db.setScreenText(id, text: text)
                    readingScreens.remove(id)
                    if selection == meetingId { reloadDetail(.documents) }
                }
            }
            guard added > 0 else { return }
            if !captured {
                noticeMessage = added == 1 ? String(localized: "已加入 \(TimeFormat.string(at)) 的画面")
                                           : String(localized: "已加入 \(added) 张画面")
            }
            markScreensChanged(meetingId)
        }
    }

    /// 截屏的反馈：菜单列图标换成相机 1 秒、录音岛展开显示缩略图（design §83.2）。不出声：用喇叭时提示音会被录进去（GitHub #47、D243）
    private func screenCaptured(_ image: CGImage, at: Double) {
        screenFlash = true
        RecordingIsland.shared.flashScreen(NSImage(cgImage: image, size: .zero), at: at)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            screenFlash = false
        }
    }

    // MARK: 回看（design §83.4）

    /// 放大：Quick Look，← → 看同一场的其他张；录音跳到那个时间
    func previewScreen(_ screen: MeetingDocument) {
        guard let detail, let at = screen.at else { return }
        let items = ScreenPreviewFiles.links(for: detail.screens, title: detail.meeting.displayTitle)
        guard let index = detail.screens.firstIndex(where: { $0.id == screen.id }), items.indices.contains(index) else { return }
        if player.isLoaded { player.seek(to: at, play: false) }
        screenPreviewItems = items
        screenPreview = items[index]
    }

    /// 用预览程序打开：文件名是「<会议> 12-34.jpg」的链接，不是 screen.jpg
    func openScreen(_ screen: MeetingDocument) {
        guard let detail else { return }
        let items = ScreenPreviewFiles.links(for: detail.screens, title: detail.meeting.displayTitle)
        guard let index = detail.screens.firstIndex(where: { $0.id == screen.id }), items.indices.contains(index) else {
            errorMessage = String(localized: "找不到这张画面的文件")
            return
        }
        NSWorkspace.shared.open(items[index])
    }

    func copyScreenImage(_ screen: MeetingDocument) {
        guard let image = NSImage(contentsOf: screen.fileURL) else {
            errorMessage = String(localized: "找不到这张画面的文件")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        noticeMessage = String(localized: "已复制 \(TimeFormat.string(screen.at ?? 0)) 的画面")
    }

    /// 改时间（共用的弹窗，design §80）
    func moveScreen(_ id: Int64, to seconds: Double) {
        guard let meetingId = detail?.meeting.id else { return }
        guard perform(.detail([.documents]), { try db.setScreenTime(id, at: seconds) }) else { return }
        noticeMessage = String(localized: "已改到 \(TimeFormat.string(seconds))")
        markScreensChanged(meetingId)
    }

    func deleteScreen(_ id: Int64) {
        guard let screen = detail?.screens.first(where: { $0.id == id }) else { return }
        guard perform(.detail([.documents]), { try db.deleteDocument(id) }) else { return }
        noticeMessage = String(localized: "已删除 \(TimeFormat.string(screen.at ?? 0)) 的画面")
        markScreensChanged(screen.meetingId)
    }

    /// 「⋯」和右键同一份（R105）
    func screenMenu(_ screen: MeetingDocument) -> [MenuEntry] {
        guard let id = screen.id, let at = screen.at else { return [] }
        var entries: [MenuEntry] = [
            .action(String(localized: "放大"), icon: "arrow.up.left.and.arrow.down.right", shortcut: "↩") { self.previewScreen(screen) },
        ]
        if player.isLoaded {
            entries.append(.action(String(localized: "从这里播放"), icon: "play") { self.player.seek(to: at, play: true) })
        }
        entries += [
            .action(String(localized: "用预览程序打开"), icon: "photo") { self.openScreen(screen) },
            .action(String(localized: "复制图片"), icon: "doc.on.doc", shortcut: "⌘C") { self.copyScreenImage(screen) },
            .divider,
            .action(String(localized: "改时间…"), icon: "clock") { self.movingScreen = id },
            .action(String(localized: "删除…"), icon: "trash", shortcut: "⌫", destructive: true) { self.confirmDeleteScreen = id },
        ]
        return entries
    }

    /// 卷到那张、亮一下（搜索结果）
    func flashScreen(_ id: Int64) {
        highlightScreen = nil
        Task { @MainActor in
            highlightScreen = id
            try? await Task.sleep(for: .seconds(6))
            if highlightScreen == id { highlightScreen = nil }
        }
    }

    /// 已经有会议记录（含草稿）时，记录标签页顶部提示刷新（同参考文件，design §83.4）
    func markScreensChanged(_ meetingId: Int64) {
        if (try? db.meeting(meetingId))?.notes != nil { screensChanged.insert(meetingId) }
    }

    // MARK: ⌘V

    /// ⌘V：剪贴板只有图片（没有文字）时加成画面（R109.2）。在「我的笔记」里也一样（笔记是纯文字，图片本来贴不进去）。
    /// 菜单的「编辑 → 粘贴」照旧交给输入框；回传 nil 表示接手了
    func handlePasteKey(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v",
              let window = event.window, window.identifier?.rawValue.hasPrefix("main") == true, window.attachedSheet == nil
        else { return event }
        let pasteboard = NSPasteboard.general
        guard pasteboard.string(forType: .string) == nil, screenTarget != nil else { return event }
        let images = ScreenImages.read(pasteboard)
        guard !images.isEmpty else { return event }
        addScreensHere(images)
        return nil
    }
}

/// CGImage 跨 Task 传（CGImage 不会再被改）
struct ImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// 存画面（design §83.1）
enum ScreenStore {
    enum Failure: Error { case duplicate, unreadable }

    static func save(_ image: CGImage, at: Double, meetingId: Int64, db: AppDatabase) throws -> MeetingDocument {
        guard let jpeg = ScreenImages.jpeg(image) else { throw Failure.unreadable }
        // 同一场、同一张（内容一样）不再加
        let hash = SHA256.hash(data: jpeg)
        for existing in try db.screens(meetingId) {
            if let data = try? Data(contentsOf: existing.fileURL), SHA256.hash(data: data) == hash { throw Failure.duplicate }
        }
        let screen = try db.addScreen(meetingId, at: at)
        do {
            let url = Paths.documentsDir.appendingPathComponent(screen.file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try jpeg.write(to: url, options: .atomic)
        } catch {
            _ = try? db.deleteDocument(screen.id!)
            throw error
        }
        return screen
    }
}

/// 放大、用预览程序打开时给的文件：暂存文件夹里的硬链接，文件名是「<会议> 12-34.jpg」（Quick Look、预览程序的标题）
enum ScreenPreviewFiles {
    static func links(for screens: [MeetingDocument], title: String) -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShiyinScreens", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = DocumentStore.safeName(title).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var used = Set<String>()
        return screens.map { screen in
            let time = TimeFormat.string(screen.at ?? 0).replacingOccurrences(of: ":", with: "-")
            var name = "\(base) \(time)"
            var n = 2
            while used.contains(name) { name = "\(base) \(time)-\(n)"; n += 1 }
            used.insert(name)
            let link = folder.appendingPathComponent(name + ".jpg")
            if (try? FileManager.default.linkItem(at: screen.fileURL, to: link)) == nil {
                try? FileManager.default.copyItem(at: screen.fileURL, to: link)
            }
            return link
        }
    }
}
