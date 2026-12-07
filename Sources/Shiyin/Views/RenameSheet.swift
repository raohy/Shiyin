import SwiftUI

/// 重命名的弹窗（R102、design §76）：标题、一行说明、带目前名字的输入框、取消／保存。
/// 会议、文件夹、新文件夹、人物、标记、词汇表的群组都用这一个
struct RenameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: RenameTarget
    @State private var name = ""
    @State private var original = ""

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 「+」建空的文件夹时，同名的已经有就不能建（R104）
        let canSave = !trimmed.isEmpty && (isNew || trimmed != original) && !(isEmptyNew && model.renameConflict(for: target, name: trimmed) != nil)
            && model.renameBlocked(for: target, name: trimmed) == nil
        // 共用的弹窗组件（design §80）
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: title, subtitle: hint(trimmed))
            SheetTextField(placeholder: placeholder, text: $name, focusOnAppear: true) { if canSave { save() } }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(isEmptyNew ? String(localized: "建立") : isNewGlossaryGroup ? String(localized: "建立并加入")
                       : isNew ? String(localized: "建立并移入") : String(localized: "保存")) { save() }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .sheetChrome()
        .onAppear {
            original = model.currentName(for: target)
            name = original
        }
    }

    /// 新文件夹、新群组：建立后把会议移进去、把词加进去（空的就是只建立）
    private var isNew: Bool { switch target { case .newFolder, .newSubfolder, .newGlossaryGroup: true; default: false } }
    private var isNewGlossaryGroup: Bool { if case .newGlossaryGroup = target { true } else { false } }
    private var isEmptyNew: Bool {
        switch target {
        case .newFolder(let ids), .newGlossaryGroup(let ids): ids.isEmpty
        case .newSubfolder: true
        default: false
        }
    }

    private func save() {
        model.commitRename(target, to: name)
        dismiss()
    }

    private var title: String {
        switch target {
        case .meeting: String(localized: "重命名会议")
        case .folder: String(localized: "重命名文件夹")
        case .newFolder: String(localized: "新文件夹")
        case .newSubfolder: String(localized: "添加子文件夹")
        case .person: String(localized: "重命名这个人")
        case .bookmark: String(localized: "重命名标记")
        case .glossaryGroup: String(localized: "重命名群组")
        case .newGlossaryGroup: String(localized: "添加群组")
        }
    }

    private var placeholder: String {
        switch target {
        case .folder, .newFolder, .newSubfolder: String(localized: "文件夹名称")
        case .person: String(localized: "名字")
        case .glossaryGroup, .newGlossaryGroup: String(localized: "群组名称")
        default: String(localized: "名称")
        }
    }

    /// 说明；改成会合并的名字时换成提醒
    private func hint(_ name: String) -> String {
        if let blocked = model.renameBlocked(for: target, name: name) { return blocked }
        if let other = model.renameConflict(for: target, name: name) {
            switch target {
            case .newFolder(let ids) where ids.isEmpty: return String(localized: "已经有「\(other)」。")
            case .newSubfolder: return String(localized: "已经有「\(other)」。")
            case .newFolder: return String(localized: "已经有「\(other)」，会议会移进那个文件夹。")
            case .newGlossaryGroup(let ids) where ids.isEmpty: return String(localized: "已经有「\(other)」。")
            case .newGlossaryGroup: return String(localized: "已经有「\(other)」，词汇会加进那一组。")
            default: return String(localized: "已经有「\(other)」，保存后会合并成一个。")
            }
        }
        switch target {
        case .meeting: return String(localized: "保持简短、容易识别。日期和与会者在会议页的「编辑」改。")
        case .folder(let id) where model.folderSharing(id) == 1: return String(localized: "共用文件夹的成员看到的名称也会跟着改。")
        case .folder: return String(localized: "文件夹里的会议都会跟着改。")
        case .newFolder(let ids) where ids.isEmpty: return String(localized: "例如项目名称或客户名称。")
        case .newSubfolder(let parent): return String(localized: "放在「\(model.folderPathText(parent))」里")
        case .newFolder(let ids):
            return ids.count > 1 ? String(localized: "例如项目名称或客户名称。这 \(ids.count) 场会议会移进新文件夹。")
                                 : String(localized: "例如项目名称或客户名称。这场会议会移进新文件夹。")
        case .person: return String(localized: "所有会议里的这个人都会跟着改。")
        case .glossaryGroup, .newGlossaryGroup(_): return String(localized: "例如项目、客户或部门。一个词可以在好几个群组。")
        case .bookmark(let id):
            let time = model.detail?.bookmarks.first { $0.id == id }?.time ?? 0
            return String(localized: "\(TimeFormat.string(time)) 的标记")
        }
    }
}
