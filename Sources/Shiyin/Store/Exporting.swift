import AppKit
import Foundation
import GRDB
import os

/// 导出、复制（R7；AppModel 照功能分档，2026-12-01）
extension AppModel {
    // MARK: 导出（R7）

    func openExportSheet() {
        exportMeetingId = selection
        showExportSheet = true
    }

    /// 依会议 id 从数据库读要导出的资料；会议已经被永久删除时丢出错误（design §20.9）
    func exportBundle(meetingId: Int64) throws -> ExportBundle {
        guard let meeting = try db.meeting(meetingId) else { throw ExportError.meetingGone }
        return ExportBundle(meeting: meeting, segments: try db.segments(meetingId),
                            speakers: Dictionary(uniqueKeysWithValues: try db.speakers(meetingId).map { ($0.idx, $0.name) }),
                            bookmarks: try db.bookmarks(meetingId), notes: meeting.decodedNotes, documents: try db.documents(meetingId),
                            screens: try db.screens(meetingId), folderName: folderName(meeting.folderId), folderPath: folderTree.path(meeting.folderId))
    }

    func exportBundle() -> ExportBundle? {
        guard let d = detail else { return nil }
        return ExportBundle(meeting: d.meeting, segments: d.segments, speakers: d.speakers, bookmarks: d.bookmarks, notes: d.notes,
                            documents: d.documents, screens: d.screens, folderName: folderName(d.meeting.folderId), folderPath: folderTree.path(d.meeting.folderId))
    }

    /// 写出文件。
    /// progress：完成的比例（R120、design §94），只有录音、封包会回报，在背景的线程调用。
    /// 取消（Task.cancel）时删掉写到一半的文件（md 连同旁边的画面文件夹），丢 CancellationError
    /// translations：逐字稿附上翻译（R132.10，原文 → 译文）；nil 时输出不变
    func export(_ item: ExportItem, format: String, times: Bool, speakers: Bool, meetingId: Int64, to url: URL,
                translations: [String: String]? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let b = try exportBundle(meetingId: meetingId)
        let before = ExportFileStamp(url)
        do {
            try await exportItem(item, b, format: format, times: times, speakers: speakers, translations: translations, to: url,
                                 progress: progress)
            try Task.checkCancellation()
        } catch {
            if error is CancellationError || Task.isCancelled {
                // 这次写的才删：存档时选了取代的原本那份还没被换掉就留着，连同它旁边的画面文件夹（图片的文件名跟这次的一样）
                if ExportFileStamp(url) != before {
                    try? FileManager.default.removeItem(at: url)
                    if format == "md" && (item == .notes || item == .transcript) {
                        ScreenExport.removeFolder(b.screens, next: url, language: b.meeting.meetingLanguage)
                    }
                }
                throw CancellationError()
            }
            throw error
        }
    }

    private func exportItem(_ item: ExportItem, _ b: ExportBundle, format: String, times: Bool, speakers: Bool,
                            translations: [String: String]?, to url: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        // 导出浮水印（R142.4、design §114.4）：公司没打开时是 nil，文件跟原本一字不差
        let mark = ["pdf", "docx"].contains(format) ? CompanyPolicy.watermark() : nil
        switch item {
        case .notes:
            // 会议中的画面（design §83.6）：最后一节；没有画面时跟以前一字不差
            switch format {
            case "pdf":
                try await HTML.pdf(ScreenExport.inlineImages(ExportScript.html(NotesExporter.html(b, screens: true), b), b.screens), to: url)
                if let mark { try PDFWatermark.apply(url, mark: mark) }
            case "docx":
                let data = try await Self.docxWithScreens(ExportScript.html(NotesExporter.html(b, screens: true), b), b.screens)
                try (mark.map { try DocxWatermark.apply(data, mark: $0) } ?? data).write(to: url)
            default:
                let folder = ScreenExport.folderName(for: url, language: b.meeting.meetingLanguage)
                try ExportScript.text(NotesExporter.markdown(b, screenFolder: folder), b).write(to: url, atomically: true, encoding: .utf8)
                try ScreenExport.writeFolder(b.screens, next: url, language: b.meeting.meetingLanguage)
            }
        case .mindMap:
            // 心智图（design §42.4）：段落名称跟着会议语言，同其他导出
            guard let layout = MindMapExport.layout(b) else { throw ExportError.noNotes }
            let language = b.meeting.meetingLanguage
            switch format {
            case "svg": try MindMap.svg(layout, language: language).write(to: url, atomically: true, encoding: .utf8)
            case "pdf": try MindMapExport.pdf(layout, language: language, to: url)
            default:
                guard let data = MindMapExport.png(layout, language: language) else { throw ExportError.noNotes }
                try data.write(to: url)
            }
        case .transcript:
            if format == "docx" {
                let data = try await Self.docxWithScreens(ExportScript.html(TranscriptExporter.html(b, times: times, speakers: speakers, screens: true,
                                                                                                    translations: translations), b), b.screens)
                try (mark.map { try DocxWatermark.apply(data, mark: $0) } ?? data).write(to: url)
            } else {
                // 文字格式、封包在背景写，长会议不卡住画面（design §21.13）；Word、PDF 用异步的 HTML 转换。
                // md 在时间点插画面、图片放旁边的文件夹（design §83.6）；txt、srt、vtt 不放
                let folder = format == "md" ? ScreenExport.folderName(for: url, language: b.meeting.meetingLanguage) : nil
                try await Task.detached(priority: .userInitiated) {
                    try ExportScript.text(TranscriptExporter.text(b, format: format, times: times, speakers: speakers, screenFolder: folder,
                                                                  translations: translations), b)
                        .write(to: url, atomically: true, encoding: .utf8)
                    if folder != nil { try ScreenExport.writeFolder(b.screens, next: url, language: b.meeting.meetingLanguage) }
                }.value
            }
        case .audio:
            try await AudioExporter.export(b, format: format, to: url, progress: progress)
        case .package:
            // 在背景的 Task 里做：外面取消时把取消传进去（ditto 会被停掉）
            let work = Task.detached(priority: .userInitiated) { try MeetingPackage.export(b, to: url, progress: progress) }
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
    }

    /// 文件的修改时间和大小：导出取消时分得出是不是这次写的（R120.2）
    private struct ExportFileStamp: Equatable {
        let date: Date?
        let size: Int64?
        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            date = attributes[.modificationDate] as? Date
            size = (attributes[.size] as? NSNumber)?.int64Value
        }
    }

    /// Word：照常转，有画面时再把位置标记换成图片（DocxImages，design §83.6）
    private static func docxWithScreens(_ html: String, _ screens: [MeetingDocument]) async throws -> Data {
        let data = try await HTML.docx(html)
        guard !screens.isEmpty else { return data }
        let markers = screens.indices.map(ScreenExport.marker)
        return try await Task.detached(priority: .userInitiated) {
            try DocxImages.embed(data, markers: markers, images: screens.map { (try? Data(contentsOf: $0.fileURL)) ?? Data() })
        }.value
    }

    func suggestedFilename(_ item: ExportItem, format: String, meeting: Meeting?) -> String {
        guard let m = meeting else { return String(localized: "会议.\(format)") }
        let base = "\(m.meetingDate) \(m.displayTitle)".replacingOccurrences(of: "/", with: "／").replacingOccurrences(of: ":", with: "：")  // l10n-skip
        switch item {
        case .transcript: return String(localized: "\(base)（逐字稿）.\(format)")
        case .mindMap: return String(localized: "\(base)（心智图）.\(format)")
        case .audio: return "\(base).\(format)"
        default: return "\(base).\(format)"
        }
    }

    enum ExportError: LocalizedError {
        case meetingGone, noNotes
        var errorDescription: String? {
            switch self {
            case .meetingGone: return String(localized: "这场会议已经被删除，没办法导出")
            case .noNotes: return String(localized: "这场会议还没有会议记录，画不出心智图")
            }
        }
    }

    enum CopyStyle { case plain, markdown, rich }

    func copyNotes(_ style: CopyStyle) {
        guard let b = exportBundle() else { return }
        guard b.notes != nil else {
            noticeMessage = String(localized: "还没有会议记录可以复制")
            return
        }
        switch style {
        case .plain:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ExportScript.text(NotesExporter.plain(b), b), forType: .string)
        case .markdown:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ExportScript.text(NotesExporter.markdown(b), b), forType: .string)
        case .rich:
            HTML.copy(plain: ExportScript.text(NotesExporter.plain(b), b), html: ExportScript.html(NotesExporter.html(b), b))
        }
        noticeMessage = String(localized: "已复制会议记录")
    }

    /// 复制心智图（design §42.4）：PNG 放进剪贴板，贴到聊天软件、演示文稿
    func copyMindMap() {
        guard let b = exportBundle() else { return }
        guard let layout = MindMapExport.layout(b), let png = MindMapExport.png(layout, language: b.meeting.meetingLanguage) else {
            noticeMessage = String(localized: "还没有会议记录可以画成心智图")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
        noticeMessage = String(localized: "已复制心智图")
    }
}
