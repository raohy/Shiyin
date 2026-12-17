import SwiftUI

// 寻找与取代（从 TranscriptTab.swift 分出来，2026-12-01）

/// 全文取代（R4.5、design §6.4）
struct ReplaceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let initialFind: String
    /// 「一起改…」带好的正确写法（R163.2）；逐字稿标签页打开时是空的
    var initialReplacement = ""
    @State private var find = ""
    @State private var replacement = ""
    @State private var addToGlossary = true
    @State private var result: ReplaceResult?
    /// 会改到的：逐字稿几段、会议记录有没有（输入后 0.2 秒查数据库，同 replace 的规则，design §135.4）
    @State private var preview: (segments: Int, notes: Bool, isEmpty: Bool)?

    var body: some View {
        // 同其他弹窗的样子（R106、design §80）
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(title: String(localized: "用词修正"),
                        subtitle: String(localized: "把逐字稿里的错字换成正确写法，会议记录里同样的字也会一起改。区分大小写。"))
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "错误写法"))
                    SheetTextField(placeholder: String(localized: "错误写法"), text: $find, focusOnAppear: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "正确写法"))
                    SheetTextField(placeholder: String(localized: "正确写法"), text: $replacement)
                }
            }
            Toggle("把正确写法加进词汇表，之后转录比较容易一次转对", isOn: $addToGlossary)
                .toggleStyle(.checkbox)
            // 按之前就知道会改几处（R160.11）：同 replace 的比对（区分大小写）
            if result == nil, let preview {
                Text(previewText(preview))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let result {
                Text(resultText(result))
                    .font(.callout)
                    .foregroundStyle(Color.celadon)
            }
            HStack(spacing: 10) {
                Spacer()
                Button(result == nil ? "取消" : "完成") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("全部取代") {
                    result = model.replace(find: find, with: replacement, addToGlossary: addToGlossary)
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(find.isEmpty || find == replacement || preview?.isEmpty == true)
                // 禁用时写原因（R160.7）
                .help(find.isEmpty ? String(localized: "先填错误写法") : find == replacement ? String(localized: "错误写法和正确写法一样")
                      : preview?.isEmpty == true ? String(localized: "这场会议里没有「\(find)」") : "")
            }
        }
        .sheetChrome(width: 480)
        .onAppear {
            find = initialFind
            replacement = initialReplacement
        }
        .task(id: find) {
            guard !find.isEmpty, let id = model.detail?.meeting.id else { preview = nil; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let found = try? model.db.countOccurrences(id, find: find) else { return }
            preview = (found.segmentsChanged, found.notesChanged, found.segmentsChanged == 0 && !found.notesChanged)
        }
    }

    private func previewText(_ p: (segments: Int, notes: Bool, isEmpty: Bool)) -> String {
        if p.isEmpty { return String(localized: "这场会议里没有「\(find)」。") }
        if p.segments > 0 && p.notes { return String(localized: "找到：逐字稿 \(p.segments) 段，会议记录也有。") }
        if p.segments > 0 { return String(localized: "找到：逐字稿 \(p.segments) 段。") }
        return String(localized: "找到：只有会议记录里有。")
    }

    private func resultText(_ r: ReplaceResult) -> String {
        if r.segmentsChanged == 0 && !r.notesChanged { return String(localized: "没有找到「\(find)」。") }
        var parts: [String] = []
        if r.segmentsChanged > 0 { parts.append(String(localized: "逐字稿改了 \(r.segmentsChanged) 段")) }
        if r.notesChanged { parts.append(String(localized: "会议记录也一起改了（按「编辑」旁的「复原上一版」可以还原）")) }
        return parts.joined(separator: String(localized: "，")) + String(localized: "。")
    }
}
