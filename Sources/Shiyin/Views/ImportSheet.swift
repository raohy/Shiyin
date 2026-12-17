import SwiftUI
import UniformTypeIdentifiers

// 导入对话框（从 MainWindow.swift 分出来，2026-12-01）

/// 从窗口导入时的对话框
struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let urls: [URL]
    @State private var title = ""
    @State private var date = Date()
    @State private var participants = ""
    @State private var templateId = AppSettings.defaultTemplate
    @State private var language = AppSettings.defaultMeetingLanguage
    @State private var speakerCount = 0

    var body: some View {
        // 同其他弹窗的样子（R106、design §80）
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(title: urls.count == 1 ? String(localized: "导入录音") : String(localized: "导入 \(urls.count) 个录音档"),
                        onClose: { model.pendingImport = []; dismiss() })
            VStack(alignment: .leading, spacing: 4) {
                ForEach(urls, id: \.self) { url in
                    Label(url.lastPathComponent, systemImage: "waveform").lineLimit(1).truncationMode(.middle)
                }
            }
            .foregroundStyle(.secondary)
            if urls.count == 1 {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "标题"))
                    SheetTextField(placeholder: String(localized: "选填，没填就由整理时命名"), text: $title)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "会议日期"))
                    if urls.count == 1 {
                        SheetDateField(label: String(localized: "会议日期"), date: $date)
                    } else {
                        Text("依各文件的文件名或修改日期").font(.system(size: 15)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .sheetFieldBox()
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "大约几个人"))
                    // 先填人数（design §26.2）
                    SheetMenuField(options: [(0, String(localized: "自动判断"))] + (2...12).map { ($0, String(localized: "\($0) 人")) },
                                   selection: $speakerCount, name: String(localized: "大约几个人"))
                        .help("人多、吵杂或手机放在桌上录音时，先告诉拾音大约几个人，说话者会分得比较准")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "与会者"))
                SheetTextField(placeholder: String(localized: "选填，用逗号分隔"), text: $participants)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "模板"))
                    SheetMenuField(options: model.templates.map { ($0.id, $0.displayName) }, selection: $templateId)
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "会议语言"))
                    SheetMenuField(options: MeetingLanguage.allCases.map { ($0, $0.name) }, selection: $language)
                        .help("决定转录和会议记录用的语言")
                }
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    model.pendingImport = []
                    dismiss()
                }
                .buttonStyle(SheetPillButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)
                Button("导入并开始转录") {
                    model.confirmImport(ImportOptions(title: title, date: urls.count == 1 ? DateText.string(date) : nil,
                                                      participants: participants, templateId: templateId, language: language,
                                                      minSpeakers: speakerCount == 0 ? nil : speakerCount))
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .sheetChrome(width: 480)
        .onAppear {
            if let first = urls.first,
               let inferred = DateText.date(Importer.inferDate(filename: first.lastPathComponent, modified: Importer.modificationDate(first))) {
                date = inferred
            }
        }
    }
}
