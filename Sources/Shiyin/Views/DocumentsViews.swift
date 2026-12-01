import SwiftUI

/// 会议的参考文档（design §39.4、R61.1、R61.4）：会议标题下信息列的菜单，放在会议语言之后
struct DocumentsMenu: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail

    var body: some View {
        let reading = model.readingDocuments[detail.meeting.id ?? 0] ?? []
        // 自己画的菜单（R105.5、design §79）：每份文件一个子菜单（打开、移除）
        FloatingMenuDropdown(label(reading: !reading.isEmpty), systemImage: "paperclip",
                             help: String(localized: "会议中一起讨论的文件（演示文稿、规格书、报价单…）。整理会议记录、提问时会一起参考；也可以把文件拖进窗口")) {
            var items: [MenuEntry] = detail.documents.map { document in
                .submenu(title(document), icon: "doc", [
                    .action(String(localized: "打开"), icon: "arrow.up.right.square") { model.openDocument(document) },
                    .action(String(localized: "移除"), icon: "minus.circle") { model.removeDocument(document) },
                ])
            }
            items += reading.map { name in .action(String(localized: "正在读取「\(name)」…"), enabled: false) {} }
            if !items.isEmpty { items.append(.divider) }
            items.append(.action(String(localized: "加入文件…"), icon: "plus") { model.chooseDocuments() })
            return items
        }
    }

    private func label(reading: Bool) -> String {
        if reading { return String(localized: "正在读取文档…") }
        return detail.documents.isEmpty ? String(localized: "加入文档") : String(localized: "\(detail.documents.count) 份文档")
    }

    /// 「报价单.pdf（3 页）」；照长度分配后被截掉的接「，太长，只用前 N 页」（design §39.3）
    private func title(_ document: MeetingDocument) -> String {
        let use = detail.documentUse[document.id ?? 0]
        let pages = use?.document.pages.count ?? 0
        var text: String
        switch document.documentKind {
        case .pdf: text = String(localized: "\(document.name)（\(pages) 页）")
        case .pptx: text = String(localized: "\(document.name)（\(pages) 张幻灯片）")
        case .docx, .text, .image: text = document.name
        }
        if let use, use.truncated {
            switch use.cutByPages ? document.documentKind : .text {
            case .pdf: text += String(localized: "，太长，只用前 \(use.includedPages) 页")
            case .pptx: text += String(localized: "，太长，只用前 \(use.includedPages) 张")
            case .docx, .text, .image: text += String(localized: "，太长，只用前面的部分")
            }
        }
        return text
    }
}

/// 已经有会议记录、之后才加入或移除文档（R61.8）：记录标签页顶部提示刷新
struct DocumentsBanner: View {
    @Environment(AppModel.self) private var model

    /// 文件、会议中的画面（design §83.4）哪一种有变动
    private var message: String {
        let id = model.detail?.meeting.id ?? -1
        switch (model.documentsChanged.contains(id), model.screensChanged.contains(id)) {
        case (true, true): return String(localized: "文件和画面有变动，会议记录还没用上。")
        case (false, true): return String(localized: "画面有变动，会议记录还没用上。")
        default: return String(localized: "文件有变动，会议记录还没用上。")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Label(message, systemImage: "paperclip")
            Spacer()
            Button("不用") { model.dismissDocumentsChanged() }
            Button("刷新会议记录") { model.resummarize() }
                .buttonStyle(.borderedProminent)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.celadon.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
