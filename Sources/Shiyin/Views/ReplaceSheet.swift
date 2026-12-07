import SwiftUI

// 寻找与取代（从 TranscriptTab.swift 分出来，2026-12-01）

/// 全文取代（R4.5、design §6.4）
struct ReplaceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let initialFind: String
    @State private var find = ""
    @State private var replacement = ""
    @State private var addToGlossary = true
    @State private var result: ReplaceResult?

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
                .disabled(find.isEmpty || find == replacement)
            }
        }
        .sheetChrome(width: 480)
        .onAppear { find = initialFind }
    }

    private func resultText(_ r: ReplaceResult) -> String {
        if r.segmentsChanged == 0 && !r.notesChanged { return String(localized: "没有找到「\(find)」。") }
        var parts: [String] = []
        if r.segmentsChanged > 0 { parts.append(String(localized: "逐字稿改了 \(r.segmentsChanged) 段")) }
        if r.notesChanged { parts.append(String(localized: "会议记录也一起改了（按「编辑」旁的「复原上一版」可以还原）")) }
        return parts.joined(separator: String(localized: "，")) + String(localized: "。")
    }
}
