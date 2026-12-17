import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 导出对话框（R7）：选项目、格式、选项，再存档或分享
struct ExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var item: ExportItem = .notes
    @State private var appliedInitial = false
    @State private var format = "md"
    @State private var times = true
    @State private var speakers = true
    /// 附上翻译（R132.10、design §106.7）：默认照翻译的开关
    @State private var withTranslation = AppSettings.liveTranslation
    /// 导出前先翻译中（进度那一行写「正在翻译」）
    @State private var translating = false
    @State private var working = false
    /// 导出的进度（R120、design §94）：录音、封包才有百分比
    @State private var meter = ExportMeter()
    /// 进行中的导出：「取消导出」、Esc 停下来留在对话框；✕、其他方式关掉对话框时也停下来（onDisappear）
    @State private var exportTask: Task<Void, Never>?
    /// 按了「取消导出」、还在收尾（停掉转档、删掉写到一半的文件）
    @State private var cancelling = false
    /// 「分享…」的位置：分享菜单（Mail、AirDrop、消息；R7.5）从按钮下面打开
    @State private var shareAnchor = MenuAnchorBox()
    /// 打开时那一场会议的资料（design §20.9）：对话框开着时选中的会议换了也不变
    @State private var bundle: ExportBundle?
    /// 分享菜单的 delegate（邮件预先填好，R134）：picker 的 delegate 是 weak，要留着
    @State private var mailPrefill: MailPrefillDelegate?

    var body: some View {
        // 同其他弹窗的样子（R106、design §80）
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(title: bundle.map { String(localized: "导出「\($0.meeting.displayTitle)」") } ?? String(localized: "导出"))
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "项目"))
                    SheetMenuField(options: ExportItem.allCases.map { ($0, $0.label) }, selection: $item, name: String(localized: "项目")) { item in
                        item == .audio && bundle?.meeting.hasAudio != true || item == .mindMap && !hasMindMap
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "格式"))
                    SheetMenuField(options: item.formats.map { ($0, formatLabel($0)) }, selection: $format, name: String(localized: "格式"))
                        .disabled(item.formats.count == 1)
                }
            }
            .disabled(working)
            // 录音只在云端（R152.3）：「录音」是灰的，写原因、可以先下载
            if let meeting = bundle?.meeting, !meeting.hasAudio, let id = meeting.id, model.detail?.meeting.id == id, model.detail?.audioInCloud == true {
                HStack(spacing: 8) {
                    Text("这场的录音在云端，下载回来才能导出录音").font(.callout).foregroundStyle(.secondary)
                    Button("下载") { model.downloadCloudAudio([id]) }.controlSize(.small)
                }
            }
            if item == .transcript {
                HStack(spacing: 18) {
                    Toggle("包含时间点", isOn: $times).disabled(format == "srt" || format == "vtt")
                        .help(format == "srt" || format == "vtt" ? String(localized: "字幕格式一定有时间点") : "")
                    Toggle("包含说话者", isOn: $speakers)
                    if canTranslate {
                        Toggle("附上翻译", isOn: $withTranslation)
                            .help("每段后面接\(LiveTranslator.targetName)的翻译（在这台 Mac 上翻）；字幕档是双语字幕")
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(working)
            }
            // 导出中：说明这一行换成进度（自己一行，在按钮上面）。说明照样排版、只是看不到，进度叠在上面（overlay 不占位置），
            // 对话框不会变高、跳动
            Text(hint)
                .font(.callout)
                .foregroundStyle(item == .notes && !hasNotes ? Color.signal : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(working ? 0 : 1)
                .accessibilityHidden(working)
                .overlay(alignment: .leading) { if working { progressRow } }
            HStack {
                Button("分享…") { exportTask = Task { await share() } }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .background(MenuAnchor(box: shareAnchor))
                    .disabled(working)
                Spacer()
                // 导出中只有一个取消：停下来、删掉写到一半的文件，留在对话框里可以重来（R120.2）
                if working {
                    Button("取消导出") { cancelExport() }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                        .disabled(cancelling)
                } else {
                    Button("取消") { dismiss() }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                }
                Button("存档…") { exportTask = Task { await save() } }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            }
        }
        .sheetChrome(width: 480)
        .onChange(of: item) { _, newValue in
            format = newValue.formats[0]
            #if DEBUG
            if let (debugItem, debugFormat) = Self.debugChoice, debugItem == newValue { format = debugFormat }
            #endif
        }
        // 还没有会议记录（整理中或整理失败）时，默认改导出逐字稿（用户回报：导出的会议记录只有标题）
        .onAppear {
            bundle = model.exportMeetingId.flatMap { try? model.exportBundle(meetingId: $0) }
            if !hasNotes { item = .transcript }
            // 分享窗口的「用文件分享…」：直接选封包（design §99.4）
            if let initial = model.exportInitialItem {
                item = initial
                model.exportInitialItem = nil
            }
            #if DEBUG
            if let (debugItem, debugFormat) = Self.debugChoice { item = debugItem; format = debugFormat }
            #endif
        }
        // 导出中关掉对话框（✕ 或其他方式，design §94）：先取消，不在看不到的地方继续写
        .onDisappear { exportTask?.cancel() }
    }

    /// 进度：录音、封包有百分比和进度条，其他项目是不定进度（通常一两秒）
    private var progressRow: some View {
        HStack(spacing: 12) {
            Group {
                if cancelling {
                    Text("正在取消…")
                } else if translating {
                    Text("正在翻译… \(Int(((meter.value ?? 0) * 100).rounded(.down)))%")
                } else if let value = meter.value {
                    Text("正在导出… \(Int((value * 100).rounded(.down)))%")
                } else {
                    Text("正在导出…")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            if let value = meter.value, !cancelling {
                ProgressView(value: value).tint(.signal)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func cancelExport() {
        cancelling = true
        meter.stop()
        exportTask?.cancel()
    }

    private var hasNotes: Bool { bundle?.notes != nil }
    /// 这场的会议语言能翻成界面语言（R132.10）
    private var canTranslate: Bool { bundle.map { LiveTranslator.pair(for: $0.meeting.meetingLanguage) != nil } ?? false }

    /// 逐字稿附上翻译：还没翻完的先翻（进度条是翻译的比例，可以取消）
    private func translationsForExport() async throws -> [String: String]? {
        guard item == .transcript, withTranslation, canTranslate else { return nil }
        translating = true
        defer { translating = false }
        return try await model.exportTranslations(meetingId: try meetingId(), progress: meter.start())
    }
    /// 心智图要有内容（design §42.4）
    private var hasMindMap: Bool { bundle?.notes.map { !$0.isEmpty } ?? false }

    private var hint: String {
        // 公司打开导出浮水印时（R142.4），PDF、Word 的说明换成这一句
        if (item == .notes && hasNotes || item == .transcript) && ["pdf", "docx"].contains(format) && CompanyPolicy.watermark() != nil {
            return String(localized: "会加上公司的浮水印（每一页写着你的名字和导出时间）。")
        }
        switch item {
        case .notes:
            if !hasNotes {
                return String(localized: "这场会议还没有会议记录（还在整理或整理失败），导出的会议记录只会有标题和基本资料。要留下内容，请改导出逐字稿。")
            }
            return String(localized: "PDF 和 docx 的段落标题使用宋体；Markdown 适合贴到 Notion、GitHub。")
        case .mindMap: return String(localized: "依会议记录画成心智图。PNG 适合贴到聊天软件、演示文稿；SVG 可以再用其他软件编辑。")
        case .transcript: return String(localized: "srt、vtt 是字幕格式，可以搭配录音或视频在播放器里显示。")
        case .audio: return String(localized: "m4a 文件小、适合分享；wav 是 16 kHz 单声道，适合给其他转录工具使用。")
        case .package: return String(localized: "包含录音、逐字稿、说话者、会议记录、笔记和重点标记。传给同事后，对方双击就能导入拾音。")
        }
    }

    private func meetingId() throws -> Int64 {
        guard let id = model.exportMeetingId else { throw AppModel.ExportError.meetingGone }
        return id
    }

    private func formatLabel(_ format: String) -> String {
        ["md": "Markdown", "pdf": "PDF", "png": String(localized: "PNG 图片"), "svg": "SVG", "docx": String(localized: "Word（docx）"), "txt": String(localized: "纯文字（txt）"), "srt": String(localized: "字幕（srt）"),
         "vtt": String(localized: "字幕（vtt）"), "m4a": "m4a", "wav": "wav", "shiyin": String(localized: ".shiyin 封包")][format] ?? format
    }

    private func save() async {
        guard let url = pickDestination() else { return }
        working = true
        defer { working = false; cancelling = false; exportTask = nil }
        do {
            let translations = try await translationsForExport()
            try await model.export(item, format: format, times: times, speakers: speakers, meetingId: try meetingId(), to: url,
                                   translations: translations, progress: meter.start())
            model.noticeMessage = String(localized: "已导出 \(url.lastPathComponent)")
            dismiss()
        } catch is CancellationError {
            // 取消了：不是错误，什么都不显示
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    /// 存档面板（DEBUG 的 exportsheet 给了路径时不开面板）
    private func pickDestination() -> URL? {
        #if DEBUG
        if let url = Self.debugSaveURL { return url }
        #endif
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.suggestedFilename(item, format: format, meeting: bundle?.meeting)
        if let type = UTType(filenameExtension: format) { panel.allowedContentTypes = [type] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func share() async {
        guard let url = await exportToTemp(), let view = shareAnchor.view else { return }
        let picker = NSSharingServicePicker(items: [url])
        // 选邮件时预先填好标题和内文（R134、design §108）
        if let meeting = bundle?.meeting {
            let delegate = MailPrefillDelegate(subject: ShareMailText.subject(meeting: meeting), body: ShareMailText.body(item: item, meeting: meeting))
            mailPrefill = delegate
            picker.delegate = delegate
        }
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private func exportToTemp() async -> URL? {
        guard let dir = try? Paths.makeTempDirectory() else { return nil }
        let url = dir.appendingPathComponent(model.suggestedFilename(item, format: format, meeting: bundle?.meeting))
        working = true
        defer { working = false; cancelling = false; exportTask = nil }
        do {
            let translations = try await translationsForExport()
            try await model.export(item, format: format, times: times, speakers: speakers, meetingId: try meetingId(), to: url,
                                   translations: translations, progress: meter.start())
            return url
        } catch is CancellationError {
            return nil
        } catch {
            model.errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// 导出的进度（R120、design §94）：背景回报的比例换到主线程，变了 1% 以上、或离上次超过 0.2 秒才更新画面；只往前。
/// 每一次导出有自己的编号：上一次（取消了、做完了）晚到的回报不会动到这一次的进度条
@MainActor
@Observable
final class ExportMeter {
    private(set) var value: Double?
    @ObservationIgnored private var updated = Date.distantPast
    @ObservationIgnored private var generation = 0

    /// 开始新的一次：归零，回传给这一次导出用的回报（任何线程都可以调用）
    func start() -> @Sendable (Double) -> Void {
        generation += 1
        value = nil
        updated = .distantPast
        let current = generation
        return { [weak self] p in Task { @MainActor in self?.report(p, generation: current) } }
    }

    /// 取消了：之后才到的回报都不算
    func stop() {
        generation += 1
    }

    private func report(_ p: Double, generation: Int) {
        guard generation == self.generation else { return }
        let p = min(1, max(value ?? 0, p))
        guard value.map({ p - $0 >= 0.01 || Date().timeIntervalSince(updated) >= 0.2 }) ?? true else { return }
        value = p
        updated = Date()
    }
}

#if DEBUG
extension ExportSheet {
    /// DEBUG（exportsheet）：打开时选好的项目、格式；存档不开存档面板、直接写到这里（截导出中的画面、验 ✕ 取消用）
    nonisolated(unsafe) static var debugChoice: (ExportItem, String)?
    nonisolated(unsafe) static var debugSaveURL: URL?
}
#endif

/// 分享菜单里的「邮件」换成同样名称和图标、但预先填好标题和内文的版本（R134、design §108）。
/// 其他服务原封不动：AirDrop 多带一段文字会不能用
final class MailPrefillDelegate: NSObject, NSSharingServicePickerDelegate {
    let subject: String
    let body: String

    init(subject: String, body: String) {
        self.subject = subject
        self.body = body
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                              proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
        guard let mailTitle = NSSharingService(named: .composeEmail)?.title else { return proposed }
        return proposed.map { service in
            guard service.title == mailTitle else { return service }
            return NSSharingService(title: service.title, image: service.image, alternateImage: service.alternateImage) { [subject, body] in
                guard let mail = NSSharingService(named: .composeEmail) else { return }
                mail.subject = subject
                mail.perform(withItems: [body] + items)
            }
        }
    }
}
